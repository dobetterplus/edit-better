import AppKit
extension Notification.Name {
  /// 12/11: the keyer eyedropper turned on or off (the inspector button shows it).
  static let editBetterKeyPickChanged = Notification.Name("EditBetterKeyPickChanged")
}
import CoreImage
import EditBetterCore
import Metal

// WO-07 S0-B stub (hook K8), filled by lane L3-A (VO-01..VO-05): the mask layer of the viewer, BELOW the note overlay and
// ABOVE the transform overlay (transform < mask < note < zoom navigator < quick-play label < zoom pop-up). Idle it never
// hit-tests, so every click reaches the viewer exactly as before. It adopts VZOOM's `ViewerPictureFollower`: on every zoom
// or pan it re-derives what it keeps from the picture rect in the same turn (never renders).
//
// What it does (Final Cut's way): the selected matte entry's selected mask shows handles on the picture (move, one half
// size per edge, both per corner (Shift keeps the ratio), rotate above the top edge, feather on the right edge's normal);
// Draw Mask clicks out a path (click = corner, click-drag = smooth, click the first point or Return closes, Esc cancels,
// Delete removes the last point); after closing, path points and handles drag, Option breaks the mirror, Option-click
// toggles corner/smooth, a double-click on a segment inserts a point, a selected point deletes; the eyedropper takes one
// click on the picture. EVERY drag is ONE `MaskEditSession` (preview per event, one step on release, Esc = none) whose op
// is built only by S0-C2's builders (`KeyerMaskBuild`, `KeyerEdits`, `ColorInspectorActions`), the same ones Claude's
// commands use (KM-05). It never touches the video layer, `retainedFrame`, `reconcile()` or the other overlays.
//
// Coordinates: view = ViewerView coordinates, y UP (= `keyerViewerPictureRect`); canvas = top-left, y down;
// plane = the mask's stored space (top-left, y down). view ↔ canvas through the picture rect, canvas ↔ plane through
// `PlaneMapping` at τ (content time of the playhead), so handles sit on the rendered mask at any punch-in, rotation,
// keyframed move and on proxies. "On a handle" is decided ONLY by the Core seam `MaskOverlayHit` (§5b).
@MainActor final class MaskOverlay: NSView, ViewerPictureFollower {
  override var isFlipped: Bool { false }
  /// The workspace (the viewer's transform overlay host, set at project open; explicit for self-tests).
  weak var explicitHost: KeyerHost?
  var host: KeyerHost? { explicitHost ?? ((superview as? ViewerView)?.transformOverlay.host as? KeyerHost) }
  /// The picture rect (view coordinates, y up) every stored mapping is derived from; re-derived by `pictureRectChanged`.
  private(set) var pictureRectForProof: CGRect = .zero
  // Mirrored handles are written as `0 - v`, never `-v`: a mirrored zero must stay +0 (−0 encodes as "-0" in the project file
  // and a command sending the same number back reads +0, so the bytes would differ for no visible reason).
  /// Check-only (L3-HITSEAM app half): replaces `MaskOverlayHit.hit` for `hitTest`, the mouse-down handle choice and the
  /// cursor rects. Set only inside `WO07L3SelfTest`, reset in `defer`.
  static var hitSeamForChecks: (([EffectMask], MaskViewMapping, CGPoint) -> MaskHit?)?
  /// Check-only (L3-VO-C5, fix round 2): told every time an overlay marks itself as needing display. AppKit's
  /// `needsDisplay` getter cannot be trusted in the hidden check app (it reads true in a never-displayed window), so the
  /// check counts the marks instead. Set only inside `WO07L3SelfTest`, reset in `defer`.
  static var displayMarksForChecks: ((MaskOverlay) -> Void)?
  // L3-B: counts every SET of true (the getter cannot be trusted in the hidden check app, nor inside a cacheDisplay pass).
  override var needsDisplay: Bool {
    get { super.needsDisplay }
    set { super.needsDisplay = newValue; if newValue, let f = Self.displayMarksForChecks { f(self) } }
  }
  /// Proof: how many times `draw(_:)` ran (L3-NB-PURE: the display pass really exercised the drawing code).
  private(set) var drawsForProof = 0

  // MARK: state

  /// What the inspector's mask section names (Q-S, PL-3): the matte entry, its shown mask ids and the target items.
  private struct Shown: Equatable { let effectID: UUID; let maskIDs: [UUID]; let items: Set<UUID> }
  private var shown: Shown?
  /// The stamp an armed mode is valid for (PL-12: a selection change, a reopen or an Undo disarms).
  private struct Stamp: Equatable { let generation: UInt64; let revision: UInt64; let selection: Set<UUID> }
  private struct Draw { let items: Set<UUID>; let effectID: UUID?; var points: [BezierPoint] = []; var session: MaskEditSession?; let stamp: Stamp }
  private struct Pick { let items: Set<UUID>; let effectID: UUID; let stamp: Stamp }
  private var draw: Draw?
  private var pick: Pick? { didSet { if (pick == nil) != (oldValue == nil) { NotificationCenter.default.post(name: .editBetterKeyPickChanged, object: self) } } }
  /// 12/11: the green box being dragged (viewer points), and a sample in flight (the tool stays armed across it).
  private var pickPress: CGPoint?, pickCurrent: CGPoint?, pickSampling = false
  private var pickBoxShown: Bool { if let a = pickPress, let b = pickCurrent { return hypot(b.x - a.x, b.y - a.y) >= 4 }; return false }
  /// One open drag (shape handle, path point/handle, or a draw-mode click being held).
  private struct Drag {
    let session: MaskEditSession?
    let handle: MaskHandle
    let maskID: UUID
    let item: UUID
    let mask: EffectMask            // the mask at τ when the drag began (geometry source)
    let stored: EffectMask          // the stored mask (path points are edited from it)
    let mapping: MaskViewMapping
    let start: CGPoint              // view px
    let option: Bool
    var moved = false
  }
  private var drag: Drag?
  /// The draw-mode press (view px), for click vs click-drag.
  private var drawPress: CGPoint?
  /// The selected path point (click on a point without moving), for Delete.
  private(set) var selectedPointForProof: Int?
  /// The project the overlay draws from while a drag previews (the session's previewed copy).
  private var previewProject: Project?
  private var viewportObserver: NSObjectProtocol?
  private weak var previousResponder: NSResponder?
  /// WO-07 L3-B (VO-06): the View Masks store's observer (registered ONCE, in init; the overlay only READS the store).
  private var tintObserver: NSObjectProtocol?
  /// WO-07 L3-B (PL-5): the private receipt watch (TransformOverlay's 16 ms pattern), alive ONLY while the shown masks
  /// are animated or View Masks is on.
  private var receiptWatch: Task<Void, Never>?
  private struct WatchKey: Equatable { let playhead: Time; let moving: Bool; let time: Time?; let generation: UInt64?; let preview: UInt64; let tint: UInt64 }
  private var observedWatchKey: WatchKey?
  /// The View Masks tint (VO-06): the combined M of the tinted entry rendered ONCE per (effect value, τ, scale, plane)
  /// through the overlay's own CIContext; drawn through the same mapping as the handles, below them. Never an edit.
  struct Tint: Equatable {
    struct Key: Equatable { let item: UUID; let effect: Effect; let tau: Time; let scale: Double; let plane: CGSize }
    let key: Key
    let width: Int, height: Int
    /// M_t at the render pixel grid, row 0 = plane top (the raster's CI readback, R channel).
    let m: [Float]
    /// The drawn layer: premultiplied sRGB float RGBA = (0.35·M, 0, 0, 0.35·M) (pure red at alpha 0.35·M).
    let rgba: [Float]
    static func == (a: Tint, b: Tint) -> Bool { a.key == b.key }
  }
  private var tint: Tint?
  private var tintImage: CGImage?
  private var tintFailureKey: Tint.Key?
  /// The CIContext the tint renders through (created ONCE, on first use). Check (A) of L3-NB-VM builds its own with
  /// these exact options.
  static let tintContextOptions: [CIContextOption: Any] = [.workingFormat: CIFormat.RGBAf.rawValue, .workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false]
  private static var tintContextStorage: CIContext?
  static var tintContextCreationsForChecks = 0
  static var tintRendersForChecks = 0
  static var receiptWatchStartsForChecks = 0
  private static var tintContext: CIContext {
    if let c = tintContextStorage { return c }
    let c = MTLCreateSystemDefaultDevice().map { CIContext(mtlDevice: $0, options: tintContextOptions) } ?? CIContext(options: tintContextOptions)
    tintContextStorage = c; tintContextCreationsForChecks += 1
    return c
  }
  /// The status line View Masks shows for a Color Mask (WO-09) in the tinted set (the renderer refuses it loudly).
  static let faceMaskTintText = "Use the face correction’s View Masks control to see its mask."
  static let colorMaskTintText = "View Masks can't show a Color Mask yet."
  var tintForProof: Tint? { tint }
  var tintDrawnForProof: Bool { tintImage != nil && !viewerMoving }
  var receiptWatchRunningForProof: Bool { receiptWatch != nil }
  /// How many times the watch saw the clock change and redrew (TransformOverlay's receiptInvalidationCount pattern).
  private(set) var watchRedrawsForProof = 0

  // MARK: proof (self-tests read these; product code never does)

  /// The last mouse-down's handle choice (from the seam).
  private(set) var handleChoiceForProof: MaskHit?
  /// The outline points the overlay last drew (view px, y up), densely sampled.
  private(set) var drawnOutlineForProof: [CGPoint] = []
  /// The mapping the overlay last drew with.
  private(set) var drawnMappingForProof: MaskViewMapping?
  /// The pick in flight (the self-test awaits it).
  private(set) var pickTaskForProof: Task<Void, Never>?
  var isDrawing: Bool { draw != nil }
  var isPicking: Bool { pick != nil }
  /// 12/11: the inspector's eyedropper button, clicked while on, turns the tool off.
  func disarmPick() { if pick != nil { endModes() } }
  var drawPointsForProof: [BezierPoint] { draw?.points ?? [] }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    viewportObserver = NotificationCenter.default.addObserver(forName: .editBetterTimelineViewportChanged, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.refresh() }
    }
    tintObserver = NotificationCenter.default.addObserver(forName: .editBetterMaskTintChanged, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.refresh() }
    }
  }
  convenience init() { self.init(frame: .zero) }
  required init?(coder: NSCoder) { fatalError("Programmatic overlay") }

  // MARK: hooks (K8)

  /// Lane 3: draw mode (a mask drawn on the picture commits one step on close; Esc cancels).
  func beginDraw(itemIDs: Set<UUID>, effectID: UUID?) {
    guard let host, !itemIDs.isEmpty else { return }
    endModes()
    draw = Draw(items: itemIDs, effectID: effectID, stamp: stamp(host))
    takeFocus(); refresh()
  }
  /// Lane 3: pick a key colour from the picture (one step).
  func armPick(itemIDs: Set<UUID>, effectID: UUID) {
    guard let host, !itemIDs.isEmpty else { return }
    endModes()
    pick = Pick(items: itemIDs, effectID: effectID, stamp: stamp(host))
    takeFocus(); refresh()
  }
  /// Lane 3 (PL-3): the selected matte entry's masks as handles. Empty `masks` (or no effect) hides them.
  func showMasks(_ masks: [EffectMask], effectID: UUID?, items: Set<UUID>) {
    let next = effectID.flatMap { id in masks.isEmpty || items.isEmpty ? nil : Shown(effectID: id, maskIDs: masks.map(\.id), items: items) }
    if next?.maskIDs != shown?.maskIDs { selectedPointForProof = nil }
    shown = next
    refresh()
  }

  // MARK: geometry

  private func stamp(_ h: KeyerHost) -> Stamp { Stamp(generation: h.keyerDocument.generation, revision: h.keyerDocument.revision, selection: h.keyerSelection) }
  /// The window → viewer conversion (ViewerView coordinates, y UP), ONE function (TransformOverlay's rule).
  private func viewerPoint(fromWindow p: NSPoint) -> CGPoint? {
    guard let viewer = superview else { return convert(p, from: nil) }
    let local = viewer.convert(p, from: nil)
    return viewer.isFlipped ? CGPoint(x: local.x, y: viewer.bounds.height - local.y) : local
  }
  /// Hidden tests only (EDITBETTER_TEST_KEYBOX): viewer y-up → window point, the inverse of `viewerPoint(fromWindow:)`.
  func windowPointForTest(viewer p: CGPoint) -> NSPoint {
    guard let viewer = superview else { return convert(p, to: nil) }
    return viewer.convert(viewer.isFlipped ? CGPoint(x: p.x, y: viewer.bounds.height - p.y) : p, to: nil)
  }
  var pickBoxShownForTest: Bool { pickBoxShown }
  /// A point in the superview's coordinates (hitTest's argument) → viewer y-up.
  private func viewerPoint(fromSuperview p: NSPoint) -> CGPoint {
    guard let viewer = superview else { return p }
    return viewer.isFlipped ? CGPoint(x: p.x, y: viewer.bounds.height - p.y) : p
  }
  /// The reverse into this overlay's (unflipped) coordinates, for drawing.
  private func overlayPoint(fromViewer p: CGPoint) -> CGPoint {
    guard let viewer = superview else { return p }
    let local = viewer.isFlipped ? CGPoint(x: p.x, y: viewer.bounds.height - p.y) : p
    return convert(local, from: viewer)
  }
  /// The item the mapping follows: the target under the playhead (else none: no handles).
  private func itemUnderPlayhead(_ ids: Set<UUID>, project: Project, playhead: Time) -> (TimelineItem, Time)? {
    guard let seq = try? Editor.current(project) else { return nil }
    for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
      if let tau = MotionTime.contentTime(of: id, at: playhead, in: seq), let item = TimelineAccess.item(id, in: seq) { return (item, tau) }
    }
    return nil
  }
  /// canvas (top-left, y down) → view (y up) through the live picture rect.
  static func canvasToView(_ c: CGPoint, canvas: CGSize, picture: CGRect) -> CGPoint {
    CGPoint(x: picture.minX + c.x * picture.width / canvas.width, y: picture.maxY - c.y * picture.height / canvas.height)
  }
  static func viewToCanvas(_ v: CGPoint, canvas: CGSize, picture: CGRect) -> CGPoint {
    CGPoint(x: (v.x - picture.minX) * canvas.width / picture.width, y: (picture.maxY - v.y) * canvas.height / picture.height)
  }
  /// plane → view at τ: built by mapping the plane points (0,0), (W,0), (0,H) through `PlaneMapping.toCanvas` and the
  /// picture rect (exact: fit and the WO-05 transform are affine).
  static func mapping(item: TimelineItem, project: Project, tau: Time, picture: CGRect) -> MaskViewMapping? {
    let canvas = MotionModel.canvas(project.settings)
    guard picture.width > 0, picture.height > 0, canvas.width > 0, canvas.height > 0 else { return nil }
    let plane = KeyerEdits.plane(item: item, project: project)
    guard plane.width > 0, plane.height > 0 else { return nil }
    func v(_ p: CGPoint) -> CGPoint { canvasToView(PlaneMapping.toCanvas(p, item: item, project: project, at: tau), canvas: canvas, picture: picture) }
    let o = v(.zero), x = v(CGPoint(x: plane.width, y: 0)), y = v(CGPoint(x: 0, y: plane.height))
    let t = CGAffineTransform(a: (x.x - o.x) / plane.width, b: (x.y - o.y) / plane.width, c: (y.x - o.x) / plane.height, d: (y.y - o.y) / plane.height, tx: o.x, ty: o.y)
    return MaskViewMapping(planeToView: t, pictureRect: picture)
  }
  /// The live context for a set of targets: the item under the playhead, τ, the mapping, the project drawn from.
  private func context(_ ids: Set<UUID>, project override: Project? = nil) -> (item: TimelineItem, tau: Time, mapping: MaskViewMapping, project: Project)? {
    guard let host else { return nil }
    let project = override ?? host.keyerProject
    guard let (item, tau) = itemUnderPlayhead(ids, project: project, playhead: host.keyerPlayhead),
      let m = Self.mapping(item: item, project: project, tau: tau, picture: host.keyerViewerPictureRect) else { return nil }
    return (item, tau, m, project)
  }
  /// The shown masks of the item under the playhead, evaluated at τ (the seam's input), and the stored copies.
  private func shownMasks(project override: Project? = nil) -> (item: TimelineItem, tau: Time, mapping: MaskViewMapping, evaluated: [EffectMask], stored: [EffectMask])? {
    // PL-5: while the viewer moves (playback), handles hide; they come back at the settled frame (an open drag keeps them).
    guard let shown, !viewerMoving || drag != nil, let c = context(shown.items, project: override) else { return nil }
    let stored = (c.item.effects.first { $0.id == shown.effectID }?.masks?.masks ?? []).filter { shown.maskIDs.contains($0.id) }
    guard !stored.isEmpty else { return nil }
    return (c.item, c.tau, c.mapping, stored.map { MaskEval.mask($0, at: c.tau) }, stored)
  }
  /// The live mapping (proof).
  func liveMappingForProof() -> MaskViewMapping? { shownMasks()?.mapping ?? (draw.map { context($0.items)?.mapping } ?? nil) ?? (pick.map { context($0.items)?.mapping } ?? nil) }
  private func seam(_ masks: [EffectMask], _ mapping: MaskViewMapping, _ p: CGPoint) -> MaskHit? {
    (Self.hitSeamForChecks ?? MaskOverlayHit.hit)(masks, mapping, p)
  }
  /// THE handle choice at a viewer point (y up): the seam over the shown masks at τ with the live mapping. `hitTest`
  /// and `mouseDown` both decide through it.
  func handleChoice(atViewer v: CGPoint) -> MaskHit? {
    guard let s = shownMasks() else { return nil }
    return seam(s.evaluated, s.mapping, v)
  }
  /// Proof: the shown masks at τ (what the seam sees) and the live mapping.
  func shownForProof() -> (evaluated: [EffectMask], mapping: MaskViewMapping, item: UUID)? {
    shownMasks().map { ($0.evaluated, $0.mapping, $0.item.id) }
  }

  // MARK: modes

  /// Armed modes are valid only for the document, revision and selection they were armed in (PL-12). PURE (fix round 2):
  /// reads state only, so `hitTest` and `resetCursorRects` may ask it inside AppKit's display cycle. A draw that already
  /// has a session is validated too (fix round 3): the coalesced cleanup / `validateModes` ends it and cancels its session.
  private var modeIsStale: Bool {
    guard draw != nil || pick != nil else { return false }
    guard let host else { return true }
    let now = stamp(host)
    if let d = draw, d.stamp != now { return true }
    if let p = pick, p.stamp != now, !pickSampling { return true }
    return false
  }
  /// An armed mode that is still valid (what hit testing and cursor rects treat as armed). PURE.
  private var modeArmed: Bool { (draw != nil || pick != nil) && !modeIsStale }
  /// Ends a stale mode. NEVER called from `hitTest` (fix round 2, the 10/10 crash: hit testing during the display cycle
  /// marked the window dirty every pass, and AppKit threw "more Display Window passes than there are views").
  private func validateModes() { if modeIsStale { endModes() } }
  private var modeCleanupScheduled = false
  /// From hit testing: ONE coalesced main-queue cleanup, scheduled only when a stale mode actually exists.
  private func scheduleModeCleanup() {
    guard !modeCleanupScheduled, modeIsStale else { return }
    modeCleanupScheduled = true
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated { guard let self else { return }; self.modeCleanupScheduled = false; self.validateModes() }
    }
  }
  /// A no-op (no refresh, no focus change) when there is no mode to end.
  private func endModes() {
    guard draw != nil || pick != nil || drawPress != nil else { return }
    if let d = draw { draw = nil; if let s = d.session, s.isActive { s.cancel(reason: nil) } }
    pick = nil; drawPress = nil; pickPress = nil; pickCurrent = nil
    releaseFocus(); refresh()
  }
  private func takeFocus() {
    guard let window else { return }
    if window.firstResponder !== self { previousResponder = window.firstResponder; window.makeFirstResponder(self) }
    window.invalidateCursorRects(for: self)
  }
  private func releaseFocus() {
    guard let window, window.firstResponder === self else { return }
    window.makeFirstResponder(previousResponder ?? window.contentView)
    previousResponder = nil
  }
  override var acceptsFirstResponder: Bool { draw != nil || pick != nil || drag != nil || selectedPointForProof != nil }

  func refresh() {
    pictureRectForProof = host?.keyerViewerPictureRect ?? .zero
    updateTint()
    updateWatch()
    needsDisplay = true
    window?.invalidateCursorRects(for: self)
  }
  func pictureRectChanged() {
    pictureRectForProof = host?.keyerViewerPictureRect ?? .zero
    drawnMappingForProof = shownMasks(project: previewProject)?.mapping
    updateTint()          // re-renders only when the render scale changed (the tint lives in plane space)
    needsDisplay = true
  }

  // MARK: clock (PL-5) — parked = the playhead; moving = hidden, redrawn at the settled frame

  /// PURE: reads the host only.
  var viewerMoving: Bool { host?.commandIsMoving ?? false }
  /// Animated shown masks (a key track or shape keys on any target's copy) or View Masks on.
  private var needsWatch: Bool {
    if MaskTintStore.shared.snapshot().effectID != nil { return true }
    guard let shown, let host, let seq = try? Editor.current(host.keyerProject) else { return false }
    for id in shown.items {
      guard let masks = TimelineAccess.item(id, in: seq)?.effects.first(where: { $0.id == shown.effectID })?.masks?.masks else { continue }
      if masks.contains(where: { m in shown.maskIDs.contains(m.id) && (m.tracks.contains { !$0.keys.isEmpty } || !m.shapeKeys.isEmpty) }) { return true }
    }
    return false
  }
  private func watchKey() -> WatchKey? {
    guard let host else { return nil }
    let context = (host as? CommandViewerContextProviding)?.commandViewerContext
    let tintOn = MaskTintStore.shared.snapshot()
    return WatchKey(playhead: host.keyerPlayhead, moving: host.commandIsMoving, time: context?.time, generation: context?.generation,
      preview: tintOn.effectID == nil ? 0 : ColorPreviewStore.shared.generation, tint: tintOn.generation)
  }
  /// Starts the 16 ms watch when needed, stops it when not (never runs for a static, untinted overlay).
  private func updateWatch() {
    guard window != nil, host != nil, needsWatch else { receiptWatch?.cancel(); receiptWatch = nil; observedWatchKey = nil; return }
    guard receiptWatch == nil else { return }
    observedWatchKey = watchKey()
    Self.receiptWatchStartsForChecks += 1
    receiptWatch = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(16))
        guard !Task.isCancelled, let self else { return }
        let key = self.watchKey()
        if key != self.observedWatchKey {
          // While playing, only the start / stop of the move redraws (everything is hidden in between, PL-5).
          if key?.moving == true && self.observedWatchKey?.moving == true { self.observedWatchKey = key; continue }
          self.observedWatchKey = key
          self.watchRedrawsForProof += 1
          // A parked playhead move (or the settled frame after playback) redraws handles and tint at the new τ.
          self.pictureRectForProof = self.host?.keyerViewerPictureRect ?? .zero
          self.updateTint()
          self.needsDisplay = true
          self.window?.invalidateCursorRects(for: self)
          if !self.needsWatch { self.receiptWatch?.cancel(); self.receiptWatch = nil; self.observedWatchKey = nil; return }
        }
      }
    }
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { receiptWatch?.cancel(); receiptWatch = nil; observedWatchKey = nil }
  }

  // MARK: View Masks tint (VO-06, PL-10, PL-11)

  /// The tinted entry on the item under the playhead (snapshot.effectID, item in snapshot.items, still carrying that
  /// effect), with its live preview substituted, τ and the mapping; nil = no tint.
  private func tintSource() -> (item: TimelineItem, effect: Effect, tau: Time, mapping: MaskViewMapping, project: Project)? {
    let snap = MaskTintStore.shared.snapshot()
    guard let effectID = snap.effectID, !snap.items.isEmpty, let host else { return nil }
    let project = previewProject ?? host.keyerProject
    guard let (item, tau) = itemUnderPlayhead(snap.items, project: project, playhead: host.keyerPlayhead),
      let committed = item.effects.first(where: { $0.id == effectID }),
      let mapping = Self.mapping(item: item, project: project, tau: tau, picture: host.keyerViewerPictureRect) else { return nil }
    let effect = previewProject == nil ? (ColorPreviewStore.shared.effect(itemID: item.id, effectID: effectID) ?? committed) : committed
    return (item, effect, tau, mapping, project)
  }
  /// Render scale = view px per plane px, at most 1 (a whole number of render columns across the plane).
  static func tintScale(_ mapping: MaskViewMapping, plane: CGSize) -> Double {
    let t = mapping.planeToView
    let s0 = min(1, sqrt(abs(Double(t.a * t.d - t.b * t.c))))
    let columns = max(1, (Double(plane.width) * s0).rounded(.down))
    return columns / Double(plane.width)
  }
  /// The ONE tint raster (L3-NB-VM (A) calls it too): M of `set` at τ over the plane at `scale`, read back from the R channel.
  static func tintRaster(_ set: MaskSet, plane: CGSize, tau: Time, scale: Double, context: CIContext) throws -> (m: [Float], width: Int, height: Int) {
    let width = Int((Double(plane.width) * scale).rounded()), height = Int((Double(plane.height) * scale).rounded(.up))
    guard width > 0, height > 0 else { throw EditError.invalid("empty tint") }
    let extent = CGRect(x: 0, y: 0, width: width, height: height)
    let image = try MaskKernel.raster(set, extent: extent, plane: plane, at: tau, spatialScale: scale)
    var values = [Float](repeating: 0, count: width * height * 4)
    values.withUnsafeMutableBytes { context.render(image, toBitmap: $0.baseAddress!, rowBytes: width * 16, bounds: extent, format: .RGBAf, colorSpace: nil) }
    return (stride(from: 0, to: values.count, by: 4).map { values[$0] }, width, height)
  }
  /// Re-renders the tint only when its key changed. Never from `draw` / `hitTest` (it may post a status line).
  private func updateTint() {
    if viewerMoving { return }          // PL-5: no GPU raster per frame during playback; the settled frame re-renders
    guard let src = tintSource(), let set = src.effect.masks, set.masks.contains(where: \.enabled) else {
      tint = nil; tintImage = nil; tintFailureKey = nil; return
    }
    let plane = KeyerEdits.plane(item: src.item, project: src.project)
    guard plane.width > 0, plane.height > 0 else { tint = nil; tintImage = nil; return }
    let scale = Self.tintScale(src.mapping, plane: plane)
    var keyEffect = src.effect; keyEffect.masks = set
    let key = Tint.Key(item: src.item.id, effect: keyEffect, tau: src.tau, scale: scale, plane: plane)
    if tint?.key == key || tintFailureKey == key { return }
    tint = nil; tintImage = nil
    if set.masks.contains(where: { m in m.enabled && { if case .color = m.shape { return true }; return false }() }) {
      tintFailureKey = key; host?.keyerStatus(Self.colorMaskTintText); return
    }
    if set.masks.filter(\.enabled).allSatisfy({ if case .face = $0.shape { return true }; return false }) {
      tintFailureKey = key; host?.keyerStatus(Self.faceMaskTintText); return
    }
    do {
      try MaskKernel.prepare()
      let r = try Self.tintRaster(set, plane: plane, tau: src.tau, scale: scale, context: Self.tintContext)
      Self.tintRendersForChecks += 1
      var rgba = [Float](repeating: 0, count: r.m.count * 4)
      for (i, m) in r.m.enumerated() { let a = 0.35 * min(1, max(0, m)); rgba[i * 4] = a; rgba[i * 4 + 3] = a }
      let next = Tint(key: key, width: r.width, height: r.height, m: r.m, rgba: rgba)
      let data = rgba.withUnsafeBufferPointer { Data(buffer: $0) } as CFData
      guard let provider = CGDataProvider(data: data), let space = CGColorSpace(name: CGColorSpace.sRGB),
        let image = CGImage(width: r.width, height: r.height, bitsPerComponent: 32, bitsPerPixel: 128, bytesPerRow: r.width * 16, space: space,
          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw EditError.invalid("tint image") }
      tint = next; tintImage = image; tintFailureKey = nil
    } catch {
      // A raster failure hides the tint with ONE status line; handles and the viewer are untouched (SELF-INSPECTION 3).
      tintFailureKey = key; host?.keyerStatus("View Masks can't show this mask: \(Workspace.keyerErrorText(error))")
    }
  }

  // MARK: hit testing (VO-05)

  /// nil while idle, nil when the region box is armed, nil off every handle of the selected mask; `self` in draw mode
  /// or armed pick (inside the picture rect) or on a handle (TransformOverlay.hitTest pattern).
  /// FREE OF SIDE EFFECTS (fix round 2): AppKit hit-tests inside its display cycle (cursor updates), so nothing here may
  /// mark the view or window dirty, invalidate cursor rects, change the first responder or cancel a session. A stale
  /// mode is treated as not armed and cleaned up once, after this returns.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !ScopeRegionStore.shared.enabled, frame.contains(point) else { return nil }
    scheduleModeCleanup()
    let v = viewerPoint(fromSuperview: point)
    if modeArmed { return (host?.keyerViewerPictureRect.contains(v) ?? false) ? self : nil }
    if drag != nil { return self }
    guard let s = shownMasks() else { return nil }
    if handleChoice(atViewer: v) != nil { return self }
    if case .path? = s.evaluated.last?.shape, let e = NSApp.currentEvent, e.type == .leftMouseDown, e.clickCount == 2,
      s.evaluated.contains(where: { MaskOverlayHit.segment($0, mapping: s.mapping, point: v) != nil }) { return self }
    return nil
  }
  override func resetCursorRects() {
    if modeArmed { addCursorRect(bounds, cursor: .crosshair); return }
    guard let s = shownMasks() else { return }
    for mask in s.evaluated {
      for (_, at) in MaskOverlayHit.handlePoints(mask, mapping: s.mapping) {
        guard let hit = seam(s.evaluated, s.mapping, at) else { continue }
        let r = MaskOverlayHit.handleRadius, c = overlayPoint(fromViewer: at)
        let cursor: NSCursor
        switch hit.handle { case .rotate, .feather: cursor = .crosshair; case .body: cursor = .openHand; default: cursor = .pointingHand }
        addCursorRect(NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r), cursor: cursor)
      }
    }
  }

  // MARK: mouse

  override func mouseDown(with event: NSEvent) {
    guard let host, let v = viewerPoint(fromWindow: event.locationInWindow) else { return }
    validateModes()
    if pick != nil { pickPress = v; pickCurrent = v; return }
    if draw != nil { drawPress = v; return }
    guard let s = shownMasks(), let shown else { return }
    let option = event.modifierFlags.contains(.option)
    // Double-click on a segment of a path: insert a point there (handles win over segments: the seam says so).
    if event.clickCount == 2 {
      for (stored, evaluated) in zip(s.stored, s.evaluated) {
        if let seg = MaskOverlayHit.segment(evaluated, mapping: s.mapping, point: v), case .path(let pts) = evaluated.shape {
          commitPoints(MaskOverlayHit.inserting(pts, segment: seg.segment, t: seg.t), mask: stored, items: shown.items, effectID: shown.effectID)
          return
        }
      }
    }
    let hit = handleChoice(atViewer: v)
    handleChoiceForProof = hit
    guard let hit, let index = s.evaluated.firstIndex(where: { $0.id == hit.maskID }) else { return }
    if case .point(let i) = hit.handle { selectedPointForProof = i } else { selectedPointForProof = nil }
    // VO-07 (d): a handle that writes an ANIMATED value on a target whose τ is nil (playhead outside it) would make the
    // builder throw `time_outside_item`: refused BEFORE a session opens, with WO-05's message (no preview, no step).
    if let refusal = Self.animatedRefusal(hit.handle, maskID: hit.maskID, effectID: shown.effectID, items: shown.items, project: host.keyerProject, playhead: host.keyerPlayhead) {
      host.keyerStatus(refusal); return
    }
    // Option-click on a point toggles corner/smooth on release (no movement); everything else is a drag session.
    guard let session = MaskEditSession.begin(host: host, items: shown.items, effectID: shown.effectID) else {
      host.keyerStatus(Workspace.keyerBusyText); return
    }
    session.onFinish = { [weak self] _ in self?.dragEnded() }
    drag = Drag(session: session, handle: hit.handle, maskID: hit.maskID, item: s.item.id, mask: s.evaluated[index], stored: s.stored[index],
      mapping: s.mapping, start: v, option: option)
    window?.makeFirstResponder(self)
  }
  override func mouseDragged(with event: NSEvent) {
    let pfk4 = PFK4Trace.enabled ? PFK4Trace.begin() : nil   // Night A I-3 check-only trace (off: one Bool test)
    guard let v = viewerPoint(fromWindow: event.locationInWindow) else { return }
    if draw != nil { return }
    if pick != nil, pickPress != nil { pickCurrent = v; needsDisplay = true; return }
    guard var d = drag, let session = d.session, session.isActive else { return }
    if v != d.start { d.moved = true; drag = d }
    // A refused intermediate position keeps the last valid preview on screen; only the release decides (fix round 1).
    guard d.moved, let op = try? operation(d, to: v, baseline: session.baseline, flags: event.modifierFlags) else { return }
    previewProject = try? session.preview(op)
    if let pfk4 { PFK4Trace.wrote(pfk4, kind: .mask) }
    if MaskTintStore.shared.snapshot().effectID != nil { updateTint() }   // VO-06: the tint follows the previewed mask
    needsDisplay = true
  }
  override func mouseUp(with event: NSEvent) {
    guard let host, let v = viewerPoint(fromWindow: event.locationInWindow) else { return }
    if var d = draw, let press = drawPress { drawClick(&d, press: press, release: v, host: host); return }
    if let p = pick, let press = pickPress {
      let box = pickBoxShown
      pickPress = nil; pickCurrent = nil; needsDisplay = true
      if box { pickBox(p, from: press, to: v, host: host) } else { pickClick(p, at: press, host: host) }
      return
    }
    guard var d = drag, let session = d.session, session.isActive else { drag = nil; return }
    if v != d.start { d.moved = true }
    drag = d
    if !d.moved {
      if d.option, case .point(let i) = d.handle, case .path(let pts) = d.mask.shape {
        // Option-click: corner ↔ smooth, one step.
        var next = pts
        let p = next[i]
        let smooth = (p.inX != 0 || p.inY != 0) && p.outX == -p.inX && p.outY == -p.inY
        if smooth { next[i].inX = 0; next[i].inY = 0; next[i].outX = 0; next[i].outY = 0 }
        else if p.outX != 0 || p.outY != 0 { next[i].inX = 0 - p.outX; next[i].inY = 0 - p.outY }
        else if p.inX != 0 || p.inY != 0 { next[i].outX = 0 - p.inX; next[i].outY = 0 - p.inY }
        else {
          let a = pts[(i + pts.count - 1) % pts.count], b = pts[(i + 1) % pts.count]
          next[i].outX = (b.x - a.x) / 6; next[i].outY = (b.y - a.y) / 6; next[i].inX = 0 - next[i].outX; next[i].inY = 0 - next[i].outY
        }
        do { if let op = try pointsOperation(next, maskID: d.maskID, session: session) { _ = try session.preview(op) } }
        catch { session.cancel(reason: Self.refusedText(error)); return }
      }
      finish(session)
      return
    }
    // The RELEASED geometry is what commits: a refused release cancels the whole drag (no step) with the builder's reason
    // on the status line, never the last valid preview (fix round 1, Sol read MED 3).
    do {
      if let op = try operation(d, to: v, baseline: session.baseline, flags: event.modifierFlags) { previewProject = try session.preview(op) }
    } catch { session.cancel(reason: Self.refusedText(error)); return }
    finish(session)
  }
  /// The paths a handle writes (path masks: the whole point set, "points").
  static func writtenPaths(_ handle: MaskHandle, shape: MaskShape) -> [String] {
    if case .path = shape { return ["points", "feather"].filter { $0 == "points" || handle == .feather } }
    switch handle {
    case .body: return ["cx", "cy"]
    case .edge(1), .edge(3): return ["half_width"]
    case .edge(0), .edge(2): return ["half_height"]
    case .corner: return ["half_width", "half_height"]
    case .rotate: return ["rotation"]
    case .feather: return ["feather"]
    default: return []
    }
  }
  /// WO-05's refusal text when a target the builder would key has no content time at the playhead; nil = allowed.
  static func animatedRefusal(_ handle: MaskHandle, maskID: UUID, effectID: UUID, items: Set<UUID>, project: Project, playhead: Time) -> String? {
    guard let seq = try? Editor.current(project) else { return nil }
    for id in items {
      guard let m = TimelineAccess.item(id, in: seq)?.effects.first(where: { $0.id == effectID })?.masks?.masks.first(where: { $0.id == maskID }) else { continue }
      let paths = writtenPaths(handle, shape: m.shape)
      let animated = paths.contains { p in p == "points" ? !m.shapeKeys.isEmpty : m.tracks.contains { $0.path == p && !$0.keys.isEmpty } }
      if animated, MotionTime.contentTime(of: id, at: playhead, in: seq) == nil { return MotionEditError.playheadOutsideItem.description }
    }
    return nil
  }
  /// A refused Draw Mask close (WHAT 1): the conversion gets the MK-06 badge text; anything else (e.g. mask_on_look) the
  /// keyer's error text.
  static let conversionRefusalText = "Masks don't apply to the conversion."
  static func drawRefusalText(_ error: Error) -> String {
    if case EditError.invalid(let m) = error, m.hasPrefix("mask_on_conversion") { return conversionRefusalText }
    return Workspace.keyerErrorText(error)
  }
  /// The status line of a refused release (MaskEditSession.staleMessage's wording).
  static func refusedText(_ error: Error) -> String {
    let reason = Workspace.keyerErrorText(error)
    return reason.hasPrefix("out_of_bounds") ? "Mask change not applied: that size or value is out of range." : "Mask change not applied: \(reason)"
  }
  private func finish(_ session: MaskEditSession) {
    let outcome = session.commit()
    if case .failed(let m) = outcome { host?.keyerStatus(m) }
  }
  private func dragEnded() {
    drag = nil; previewProject = nil
    refresh()
  }

  // MARK: keys

  override func keyDown(with event: NSEvent) {
    switch event.keyCode {
    case 53: cancelOperation(nil)                                        // Esc
    case 36, 76: if var d = draw, d.points.count >= 3, let host { close(&d, host: host) } else { super.keyDown(with: event) }   // Return
    case 51, 117:                                                         // Delete / Forward Delete
      if var d = draw {
        if !d.points.isEmpty { d.points.removeLast(); draw = d; previewDraw(); needsDisplay = true }
      } else if let i = selectedPointForProof { deletePoint(i) }
      else { super.keyDown(with: event) }
    default: super.keyDown(with: event)
    }
  }
  override func cancelOperation(_ sender: Any?) {
    if let d = drag, let s = d.session, s.isActive { s.cancel(reason: nil); return }
    if pickPress != nil { pickPress = nil; pickCurrent = nil; needsDisplay = true; return }   // Esc drops the box being dragged
    if draw != nil || pick != nil { endModes(); return }
    selectedPointForProof = nil
  }

  // MARK: key pick (VO-04, KY-09 viewer side)

  private func pickClick(_ p: Pick, at v: CGPoint, host: KeyerHost) {
    let picture = host.keyerViewerPictureRect
    guard picture.contains(v) else { return }                     // outside the picture: nothing, stays armed
    let project = host.keyerProject
    guard let (item, tau) = itemUnderPlayhead(p.items, project: project, playhead: host.keyerPlayhead) else { return }
    let canvas = MotionModel.canvas(project.settings)
    let point = PlaneMapping.fromCanvas(Self.viewToCanvas(v, canvas: canvas, picture: picture), item: item, project: project, at: tau)
    let intent = KeySampleIntent(purpose: .pick(point: point), items: p.items, effectID: p.effectID)
    runPick(intent, p, host: host)
  }
  /// 12/11 (Chris): drag a box over darker green (a shadow) to add the greens inside it to the key. The box only says
  /// which colours to learn; it never cuts a rectangle out of the picture.
  private func pickBox(_ p: Pick, from a: CGPoint, to b: CGPoint, host: KeyerHost) {
    let picture = host.keyerViewerPictureRect
    let clampA = CGPoint(x: min(max(a.x, picture.minX), picture.maxX), y: min(max(a.y, picture.minY), picture.maxY))
    let clampB = CGPoint(x: min(max(b.x, picture.minX), picture.maxX), y: min(max(b.y, picture.minY), picture.maxY))
    let project = host.keyerProject
    guard let (item, tau) = itemUnderPlayhead(p.items, project: project, playhead: host.keyerPlayhead) else { return }
    let canvas = MotionModel.canvas(project.settings)
    let corners = [clampA, clampB, CGPoint(x: clampA.x, y: clampB.y), CGPoint(x: clampB.x, y: clampA.y)].map {
      PlaneMapping.fromCanvas(Self.viewToCanvas($0, canvas: canvas, picture: picture), item: item, project: project, at: tau)
    }
    let xs = corners.map(\.x), ys = corners.map(\.y)
    let rect = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
    runPick(KeySampleIntent(purpose: .addSamples(rect: rect), items: p.items, effectID: p.effectID), p, host: host)
  }
  /// Samples, then keeps the eyedropper armed for the next click or box (12/11: no re-arming between samples).
  private func runPick(_ intent: KeySampleIntent, _ p: Pick, host: KeyerHost) {
    pickSampling = true
    pickTaskForProof = Task { @MainActor [weak self, weak host] in
      let outcome = await host?.keyerSample(intent)
      guard let self else { return }
      self.pickSampling = false
      guard let host, self.pick != nil else { return }
      self.pick = Pick(items: p.items, effectID: p.effectID, stamp: self.stamp(host))
      if case .addSamples = intent.purpose, outcome?.message == nil {
        host.keyerStatus("Green added. Drag over more, click to replace the main green, Esc to finish.")
      }
      self.window?.invalidateCursorRects(for: self)
      self.needsDisplay = true
    }
  }

  // MARK: draw mode (VO-03)

  private func drawClick(_ d: inout Draw, press: CGPoint, release: CGPoint, host: KeyerHost) {
    drawPress = nil
    guard let c = context(d.items), let p0 = c.mapping.plane(press), let p1 = c.mapping.plane(release) else { return }
    if d.points.count >= 3 {
      let first = c.mapping.view(CGPoint(x: d.points[0].x, y: d.points[0].y))
      if hypot(first.x - press.x, first.y - press.y) <= MaskOverlayHit.handleRadius { close(&d, host: host); return }
    }
    if d.session == nil {
      guard let s = MaskEditSession.begin(host: host, items: d.items, effectID: d.effectID) else { host.keyerStatus(Workspace.keyerBusyText); endModes(); return }
      s.onFinish = { [weak self] outcome in self?.drawSessionEnded(outcome) }
      d.session = s
    }
    let dragged = hypot(release.x - press.x, release.y - press.y) >= 1
    var point = BezierPoint(x: Double(p0.x), y: Double(p0.y))
    if dragged { point.outX = Double(p1.x - p0.x); point.outY = Double(p1.y - p0.y); point.inX = 0 - point.outX; point.inY = 0 - point.outY }
    d.points.append(point)
    draw = d
    previewDraw()
    needsDisplay = true
  }
  /// The ONE draw construction: a new matte entry (`KeyerEdits.addMatte` with the path) or a new path mask on the given
  /// matte (`ColorInspectorActions.addMask`, = `add_mask` with points).
  static func drawOperation(points: [BezierPoint], items: Set<UUID>, effectID: UUID?, project: Project) throws -> EditOperation {
    if let effectID {
      let targets = ColorInspectorActions.items(project: project, selection: items)
      guard let effect = targets.first?.effects.first(where: { $0.id == effectID }) else { throw EditError.invalid("unknown_effect") }
      return try ColorInspectorActions.addMask(effect: effect, items: targets, shape: .path(points), project: project)
    }
    return try KeyerEdits.addMatte(items: items, project: project, shape: .path(points))
  }
  private func previewDraw() {
    guard let d = draw, let s = d.session, s.isActive, d.points.count >= 3 else { return }
    _ = try? s.preview(Self.drawOperation(points: d.points, items: d.items, effectID: d.effectID, project: s.baseline))
  }
  private func close(_ d: inout Draw, host: KeyerHost) {
    guard let s = d.session, s.isActive, d.points.count >= 3 else { return }
    do { _ = try s.preview(Self.drawOperation(points: d.points, items: d.items, effectID: d.effectID, project: s.baseline)) }
    catch { s.cancel(reason: Self.drawRefusalText(error)); return }
    draw = nil
    finish(s)
    releaseFocus(); refresh()
  }
  private func drawSessionEnded(_ outcome: MaskEditSession.Outcome) {
    // Any outside cancel (Undo, Save, quit, reopen, another commit) ends draw mode; a commit ended it already.
    if draw?.session?.isActive == false { draw = nil; drawPress = nil; releaseFocus() }
    refresh()
  }

  // MARK: edit construction (from the session's baseline only)

  /// The op a drag to `v` builds, or nil when the drag changes nothing it can express. A builder's refusal (e.g. a size
  /// shrunk past zero) THROWS (fix round 1, Sol read MED 3): never a silent nil that would let release commit an older preview.
  private func operation(_ d: Drag, to v: CGPoint, baseline: Project, flags: NSEvent.ModifierFlags) throws -> EditOperation? {
    guard let shown, let p0 = d.mapping.plane(d.start), let p1 = d.mapping.plane(v) else { return nil }
    let delta = CGPoint(x: p1.x - p0.x, y: p1.y - p0.y)
    switch d.mask.shape {
    case .rectangle(let r), .ellipse(let r):
      guard let values = Self.shapeValues(d.handle, rect: r, feather: d.mask.feather, delta: delta, start: d.start, end: v, mapping: d.mapping,
        shift: flags.contains(.shift)) else { return nil }
      return try KeyerMaskBuild.operation(.setValues(values), effect: shown.effectID, mask: d.maskID, items: shown.items, project: baseline, playhead: host?.keyerPlayhead ?? .zero)
    case .path:
      guard case .path(let pts) = d.mask.shape else { return nil }
      var next = pts
      let option = d.option || flags.contains(.option)
      switch d.handle {
      case .point(let i): next[i].x += Double(delta.x); next[i].y += Double(delta.y)
      case .inHandle(let i):
        next[i].inX += Double(delta.x); next[i].inY += Double(delta.y)
        if !option { next[i].outX = 0 - next[i].inX; next[i].outY = 0 - next[i].inY }
      case .outHandle(let i):
        next[i].outX += Double(delta.x); next[i].outY += Double(delta.y)
        if !option { next[i].inX = 0 - next[i].outX; next[i].inY = 0 - next[i].outY }
      case .body: for i in next.indices { next[i].x += Double(delta.x); next[i].y += Double(delta.y) }
      default: return nil
      }
      guard let session = d.session else { return nil }
      return try pointsOperation(next, maskID: d.maskID, session: session)
    case .face: return nil
    case .color: return nil
    }
  }
  /// The committed numbers of a shape drag, in the MASK's local axes (VO-C2's oracle, frozen in the seed):
  /// Δ = the plane delta (= L·d); Δℓ = `MaskMath.local`'s rotation applied to Δ.
  static func shapeValues(_ handle: MaskHandle, rect r: MaskRect, feather: Double, delta: CGPoint, start: CGPoint, end: CGPoint,
    mapping: MaskViewMapping, shift: Bool) -> [String: Double]? {
    let theta = r.rotation * .pi / 180, c = cos(theta), s = sin(theta)
    let dx = Double(delta.x), dy = Double(delta.y)
    let lx = dx * c - dy * s, ly = dx * s + dy * c
    switch handle {
    case .body: return ["cx": r.cx + dx, "cy": r.cy + dy]
    case .edge(1): return ["half_width": max(0, r.halfWidth + lx)]
    case .edge(3): return ["half_width": max(0, r.halfWidth - lx)]
    case .edge(0): return ["half_height": max(0, r.halfHeight - ly)]
    case .edge(2): return ["half_height": max(0, r.halfHeight + ly)]
    case .corner(let j):
      let signs: [(Double, Double)] = [(-1, -1), (1, -1), (1, 1), (-1, 1)]
      guard signs.indices.contains(j) else { return nil }
      let (sx, sy) = signs[j]
      let hw = r.halfWidth + sx * lx, hh = r.halfHeight + sy * ly
      if shift {
        let denominator = r.halfWidth * r.halfWidth + r.halfHeight * r.halfHeight
        guard denominator > 0 else { return nil }
        let k = (hw * r.halfWidth + hh * r.halfHeight) / denominator
        return ["half_width": max(0, k * r.halfWidth), "half_height": max(0, k * r.halfHeight)]
      }
      return ["half_width": max(0, hw), "half_height": max(0, hh)]
    case .rotate:
      // L3-A fix round 1 (Sol read MED 1): the turn is measured in PLANE space (both pointer positions inverse-mapped), so
      // the handle follows the pointer under any clip scale (X 200 % / Y 100 % measured 49.11° for a 30° turn in view
      // angles). Plane is y down: + rotation = counter-clockwise on screen = a DEcreasing plane atan2 (MaskMath.local).
      guard let p0 = mapping.plane(start), let p1 = mapping.plane(end) else { return nil }
      var turn = -(atan2(Double(p1.y) - r.cy, Double(p1.x) - r.cx) - atan2(Double(p0.y) - r.cy, Double(p0.x) - r.cx)) * 180 / .pi
      while turn > 180 { turn -= 360 }
      while turn <= -180 { turn += 360 }
      return ["rotation": r.rotation + turn]
    case .feather:
      // The right edge's outward plane normal = local +x mapped to plane: (cos θ, −sin θ).
      return ["feather": max(0, feather + 2 * (dx * c - dy * s))]
    default: return nil
    }
  }
  private func pointsOperation(_ points: [BezierPoint], maskID: UUID, session: MaskEditSession) throws -> EditOperation? {
    guard let shown, let effect = ColorInspectorActions.items(project: session.baseline, selection: shown.items).first?.effects.first(where: { $0.id == shown.effectID }) else { return nil }
    return try ColorInspectorActions.setMaskPoints(effect: effect, maskID: maskID, items: ColorInspectorActions.items(project: session.baseline, selection: shown.items),
      points: points, project: session.baseline, playhead: host?.keyerPlayhead ?? .zero)
  }
  /// One step for a whole-path change (insert / delete / toggle): its own session (the preview gate + cancel sites).
  private func commitPoints(_ points: [BezierPoint], mask: EffectMask, items: Set<UUID>, effectID: UUID) {
    guard let host else { return }
    guard let session = MaskEditSession.begin(host: host, items: items, effectID: effectID) else { host.keyerStatus(Workspace.keyerBusyText); return }
    let project = session.baseline
    do {
      let targets = ColorInspectorActions.items(project: project, selection: items)
      guard let effect = targets.first?.effects.first(where: { $0.id == effectID }) else { throw EditError.invalid("unknown_effect") }
      let op = try ColorInspectorActions.setMaskPoints(effect: effect, maskID: mask.id, items: targets, points: points, project: project, playhead: host.keyerPlayhead)
      _ = try session.preview(op)
    } catch {
      session.cancel(reason: Workspace.keyerErrorText(error)); return
    }
    finish(session)
    refresh()
  }
  private func deletePoint(_ i: Int) {
    guard let shown, let s = shownMasks(), let stored = s.stored.last, case .path(let pts) = s.evaluated.last?.shape, pts.indices.contains(i) else { return }
    guard pts.count > 3 else { host?.keyerStatus("A Draw Mask needs at least 3 points."); return }
    var next = pts; next.remove(at: i)
    selectedPointForProof = nil
    commitPoints(next, mask: stored, items: shown.items, effectID: shown.effectID)
  }

  // MARK: drawing

  /// Outline samples (view px) of one evaluated mask; `offset` grows a rectangle/ellipse by that many plane px.
  static func outline(_ mask: EffectMask, mapping: MaskViewMapping, offset: Double = 0) -> [CGPoint] {
    switch mask.shape {
    case .rectangle(let r):
      let hw = max(0, r.halfWidth + offset), hh = max(0, r.halfHeight + offset)
      let corners = [(-hw, -hh), (hw, -hh), (hw, hh), (-hw, hh)]
      var out: [CGPoint] = []
      for k in 0..<4 {
        let a = corners[k], b = corners[(k + 1) % 4]
        for j in 0..<64 {
          let t = Double(j) / 64
          out.append(mapping.view(MaskOverlayHit.plane(local: CGPoint(x: a.0 + (b.0 - a.0) * t, y: a.1 + (b.1 - a.1) * t), rect: r)))
        }
      }
      return out
    case .ellipse(let r):
      let hw = max(0, r.halfWidth + offset), hh = max(0, r.halfHeight + offset)
      return (0..<256).map { k in
        let a = Double(k) / 256 * 2 * .pi
        return mapping.view(MaskOverlayHit.plane(local: CGPoint(x: hw * cos(a), y: hh * sin(a)), rect: r))
      }
    case .path(let points):
      return MaskMath.flatten(points).map { mapping.view($0) }
    case .face: return []
    case .color: return []
    }
  }
  override func draw(_ dirtyRect: NSRect) {
    drawsForProof &+= 1
    guard host != nil else { return }
    defer {
      // 12/11: the green box while it is dragged: white line over a dark edge, readable on black and on green.
      if pickBoxShown, let a = pickPress, let b = pickCurrent {
        let pts = [a, CGPoint(x: b.x, y: a.y), b, CGPoint(x: a.x, y: b.y)].map { overlayPoint(fromViewer: $0) }
        let path = NSBezierPath(); path.move(to: pts[0]); for q in pts.dropFirst() { path.line(to: q) }; path.close()
        NSColor.black.withAlphaComponent(0.7).setStroke(); path.lineWidth = 3.5; path.stroke()
        path.setLineDash([6, 4], count: 2, phase: 0)
        NSColor.white.setStroke(); path.lineWidth = 1.5; path.stroke()
      }
    }
    var outline: [CGPoint] = []
    func stroke(_ points: [CGPoint], closed: Bool, dashed: Bool = false, color: NSColor = .white, width: CGFloat = 1.5) {
      guard points.count >= 2 else { return }
      let path = NSBezierPath()
      path.move(to: overlayPoint(fromViewer: points[0]))
      for p in points.dropFirst() { path.line(to: overlayPoint(fromViewer: p)) }
      if closed { path.close() }
      if dashed { path.setLineDash([4, 3], count: 2, phase: 0) }
      NSColor.black.withAlphaComponent(0.6).setStroke(); path.lineWidth = width + 2; path.stroke()
      color.setStroke(); path.lineWidth = width; path.stroke()
    }
    func dot(_ p: CGPoint, square: Bool, filled: Bool = true) {
      let c = overlayPoint(fromViewer: p), r: CGFloat = 4
      let box = NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
      let path = square ? NSBezierPath(rect: box) : NSBezierPath(ovalIn: box)
      (filled ? NSColor.white : NSColor.black.withAlphaComponent(0.4)).setFill(); path.fill()
      NSColor.black.withAlphaComponent(0.8).setStroke(); path.lineWidth = 1; path.stroke()
    }
    // VO-06: the tint first (below every handle), through the SAME mapping as the handles; hidden while moving (PL-5).
    if let image = tintImage, let t = tint, !viewerMoving, let src = tintSource(), let cg = NSGraphicsContext.current?.cgContext {
      let plane = t.key.plane, m = src.mapping.planeToView
      let o = overlayPoint(fromViewer: .zero), ox = overlayPoint(fromViewer: CGPoint(x: 1, y: 0)), oy = overlayPoint(fromViewer: CGPoint(x: 0, y: 1))
      let viewToOverlay = CGAffineTransform(a: ox.x - o.x, b: ox.y - o.y, c: oy.x - o.x, d: oy.y - o.y, tx: o.x, ty: o.y)
      cg.saveGState()
      cg.concatenate(m.concatenating(viewToOverlay))
      // Image row 0 = plane top; CG draws row 0 at the rect's top: flip so local y = H − plane y.
      cg.concatenate(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: plane.height))
      cg.interpolationQuality = .none
      cg.draw(image, in: CGRect(x: 0, y: 0, width: plane.width, height: CGFloat(t.height) / CGFloat(t.key.scale)))
      cg.restoreGState()
    }
    if let s = shownMasks(project: previewProject) {
      drawnMappingForProof = s.mapping
      for mask in s.evaluated {
        let line = Self.outline(mask, mapping: s.mapping)
        outline += line
        stroke(line, closed: true)
        switch mask.shape {
        case .rectangle, .ellipse:
          if mask.feather > 0 {
            stroke(Self.outline(mask, mapping: s.mapping, offset: mask.feather / 2), closed: true, dashed: true, width: 1)
            stroke(Self.outline(mask, mapping: s.mapping, offset: -mask.feather / 2), closed: true, dashed: true, width: 1)
          }
          let handles = MaskOverlayHit.handlePoints(mask, mapping: s.mapping)
          if let top = handles.first(where: { $0.0 == .edge(0) })?.1, let rot = handles.first(where: { $0.0 == .rotate })?.1 { stroke([top, rot], closed: false, width: 1) }
          for (h, at) in handles { dot(at, square: h != .rotate && h != .feather) }
        case .path(let points):
          for (h, at) in MaskOverlayHit.handlePoints(mask, mapping: s.mapping) {
            switch h {
            case .inHandle(let i), .outHandle(let i):
              stroke([s.mapping.view(CGPoint(x: points[i].x, y: points[i].y)), at], closed: false, width: 1)
              dot(at, square: false)
            case .point(let i): dot(at, square: true, filled: selectedPointForProof != i)
            default: break
            }
          }
        case .face: break
        case .color: break
        }
      }
    } else { drawnMappingForProof = nil }
    if let d = draw, let c = context(d.items) {
      let pts = d.points.map { c.mapping.view(CGPoint(x: $0.x, y: $0.y)) }
      if d.points.count >= 2 {
        // The open path so far: each segment as the cubic the closed path will use.
        var open: [CGPoint] = []
        for i in 0..<(d.points.count - 1) {
          let a = d.points[i], b = d.points[i + 1]
          for j in 0...32 {
            let t = Double(j) / 32, u = 1 - t
            let x = u*u*u*a.x + 3*u*u*t*(a.x+a.outX) + 3*u*t*t*(b.x+b.inX) + t*t*t*b.x
            let y = u*u*u*a.y + 3*u*u*t*(a.y+a.outY) + 3*u*t*t*(b.y+b.inY) + t*t*t*b.y
            open.append(c.mapping.view(CGPoint(x: x, y: y)))
          }
        }
        stroke(open, closed: false, color: .systemYellow)
      }
      for (i, p) in pts.enumerated() { dot(p, square: true, filled: i != 0) }
    }
    drawnOutlineForProof = outline
  }
}
