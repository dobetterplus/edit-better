import AppKit
import EditBetterCore

/// WO-09 L5a + L5b: the viewer's face overlay (above NoteOverlay, below the zoom controls). Idle it is invisible to clicks.
/// Armed it takes ONE gesture inside the picture and hands one `ColorPlanIntent` to `facePlan` (it never builds an edit):
/// Pick Face / Continue Face (L5a, one click), the blemish tool (L5b: ADD = press, optionally drag to size, release;
/// CORRECTION = one click on the spot's new position) and the Match Color reference pick (L5b: one click on the picture;
/// the reference = the layer under the click). It draws the "Face fix pending" / "Face not confirmed" badge, the armed
/// target face's box, the spot circles of the Blemish Fix the inspector shows (`showSpots`) and the ADD drag preview.
/// Coordinates: view = ViewerView coordinates, y UP (= `faceViewerPictureRect`); canvas and plane = top-left, y down.
/// AppKit display-cycle overrides (`hitTest`, `draw`, `resetCursorRects`, `acceptsFirstResponder`) have NO side effects and
/// no store lookups: everything drawn is computed in `setPresentation` / `showSpots` / the gesture and only READ in `draw`.
@MainActor class FaceOverlay: NSView, ViewerPictureFollower {
  // SELFTEST HOOK: WO09S0BSelfTest; nil in production.
  var skimRenderedForChecks: ((SkimRequest) -> Void)?
  var settleLandingForChecks: ((ViewerSettleKey) -> Void)?
  // SELFTEST HOOK: WO09L5SelfTest. The intent of a click, right after the disarm and BEFORE `facePlan`; nil in production.
  static var planSinkForChecks: (@MainActor (ColorPlanIntent) -> Void)?
  // SELFTEST HOOK: WO09L5SelfTest. Told "disarm", "sink" and "facePlan" in the order a click does them; nil in production.
  static var stepsForChecks: (@MainActor (String) -> Void)?
  // SELFTEST HOOK: WO09L5SelfTest. Told every time the overlay marks itself for display (the hidden check app's
  // `needsDisplay` getter cannot be trusted); nil in production.
  static var displayMarksForChecks: ((FaceOverlay) -> Void)?
  // SELFTEST HOOK: WO09L5SelfTest. The host a self-test drives without a viewer; weak, nil in production.
  weak var explicitHostForChecks: (any FaceColorHost)?
  /// The workspace (the viewer's transform overlay host, MaskOverlay's way), or the check's explicit host.
  var host: (any FaceColorHost)? { explicitHostForChecks ?? ((superview as? ViewerView)?.transformOverlay.host as? any FaceColorHost) }

  /// The blemish tool's arm: spot nil = ADD (a new spot; effect nil = a new Blemish Fix entry), a spot = CORRECTION.
  struct BlemishArm: Equatable { var item: UUID; var effect: UUID?; var spot: UUID? }
  /// ONE local mode slot shared by the picks and the blemish tool (a later accepted arm replaces the earlier one).
  private enum Tool: Equatable { case pick(FacePickMode), blemish(BlemishArm) }
  private var tool: Tool?
  /// The armed pick (nil = idle or the blemish tool): `.face`, `.continueFace`, `.reference`.
  var armedMode: FacePickMode? { if case .pick(let m)? = tool { return m }; return nil }
  /// True while any face tool waits for its click (pick or blemish).
  var isArmed: Bool { tool != nil }
  /// The armed blemish tool (nil = idle or a pick).
  var armedBlemish: BlemishArm? { if case .blemish(let b)? = tool { return b }; return nil }

  /// The last displayed frame's status, and the entry whose spot circles are shown.
  private var shownStatus: FaceFrameStatus?
  private var spotsTarget: (itemID: UUID, effectID: UUID)?
  /// One drawn spot circle: the mapped 64-point plane circle in VIEWER (y-up) points and its stroke appearance.
  struct SpotCircle: Equatable { var spot: UUID; var path: [CGPoint]; var weak: Bool; var thick: Bool }
  /// Everything `draw` paints, computed outside the display cycle (the presentation key, r1 MED 10).
  private struct Presentation: Equatable { var badge: String?; var corners: [CGPoint]?; var circles: [SpotCircle] = []; var drag: [CGPoint]? }
  private var presentation = Presentation()
  /// A pressed blemish gesture, bound at mouse-down (PL-L5B-8): the displayed receipt's time, the playhead, the document,
  /// the item, τ, and the mapping inputs; every plane point of the gesture uses THESE.
  private struct Press { var arm: BlemishArm; var receipt: Time; var playhead: Time; var document: DocumentBinding; var item: TimelineItem; var project: Project
    var tau: Time; var picture: CGRect; var v0: CGPoint; var v1: CGPoint }
  private var press: Press?
  /// Proof: the plan task a click started (WO09L5SelfTest waits for it), and the last mouse-down / mouse-up the overlay
  /// received (the real-window drive's oracle reads the events' own window locations).
  private(set) var planTaskForProof: Task<Void, Never>?
  private(set) var lastEventForProof: NSEvent?
  private(set) var lastUpEventForProof: NSEvent?

  override var isFlipped: Bool { false }
  override var needsDisplay: Bool {
    get { super.needsDisplay }
    set { super.needsDisplay = newValue; if newValue, let f = Self.displayMarksForChecks { f(self) } }
  }

  // MARK: arming

  /// `.face` / `.continueFace` / `.reference` arm (a later accepted mode replaces the earlier one) and return true; every
  /// other mode is refused out loud through the status line and returns false, so the host keeps its previous armed mode.
  /// The reference prompt is the arm door's (FaceColorMenu writes it after acceptance; B14): never written here.
  @discardableResult func armPick(_ mode: FacePickMode) -> Bool {
    switch mode {
    case .face, .continueFace, .reference:
      accept(.pick(mode))
      return true
    case .white: host?.faceStatus("Picking a white point isn't in this version.")
    case .hue: host?.faceStatus("Picking a hue isn't in this version.")
    case .colorMask: host?.faceStatus("Color Mask isn't in this version.")
    }
    return false
  }
  /// The blemish tool (AM-B8): always accepted. A blemish arm that replaces an accepted PICK first clears the host's armed
  /// pick (`faceCancelPlan`), so H11 stops reporting `analyzing_frame` (r1 HIGH 3).
  @discardableResult func armBlemish(item: UUID, effectID: UUID?, spotID: UUID?) -> Bool {
    if L5BFault.on("arm-refuse") { return false }
    if armedMode != nil { tool = nil; if !L5BFault.on("vo3-no-cancel") { (host as? Workspace)?.faceCancelPlan() } }
    accept(.blemish(BlemishArm(item: item, effect: effectID, spot: spotID)))
    return true
  }
  private func accept(_ next: Tool) {
    tool = next; press = nil
    window?.makeFirstResponder(self)
    window?.invalidateCursorRects(for: self)
    refreshPresentation()
  }
  /// The spot circles follow the Blemish Fix the inspector shows (nil = none). Called on EVERY inspector refresh (B17):
  /// the same target returns at once (no redraw, no store read); a changed target refreshes the presentation once.
  func showSpots(_ target: (itemID: UUID, effectID: UUID)?) {
    guard spotsTarget?.itemID != target?.itemID || spotsTarget?.effectID != target?.effectID else { return }
    spotsTarget = target
    refreshPresentation()
  }
  /// Leaves the armed mode. A pick also leaves the host's armed pick (`faceCancelPlan` clears it, S0a Q6); the blemish tool
  /// holds no host state.
  private func disarm() {
    guard let was = tool else { return }
    tool = nil; press = nil
    if case .pick = was { (host as? Workspace)?.faceCancelPlan() }
    window?.invalidateCursorRects(for: self)
    refreshPresentation()
  }

  // MARK: presentation (badge + armed box + spot circles + drag preview)

  /// PL-L5-16: any needed target missing → "Face not confirmed"; else any pending → "Face fix pending"; else none.
  static func badgeText(_ status: FaceFrameStatus?) -> String? {
    guard let items = status?.items else { return nil }
    if items.contains(where: { if case .missing = $0.state { return true }; return false }) { return "Face not confirmed" }
    if items.contains(where: { if case .pending = $0.state { return true }; return false }) { return "Face fix pending" }
    return nil
  }
  /// Called on EVERY accepted frame (Workspace.displayedFrame didSet, equal frames included): returns at once when nothing
  /// drawn would change; otherwise stores the new presentation and asks for ONE redraw.
  func setPresentation(_ status: FaceFrameStatus?) {
    shownStatus = status
    refreshPresentation()
  }
  private func refreshPresentation() {
    // Chris 12/12 ("nothing happens"): while Match Color waits for its click, say so ON the picture until he clicks or
    // presses Esc. The status-line prompt alone is small and gone after 5 seconds.
    var waitingForReference = false
    if case .reference? = armedMode { waitingForReference = true }
    var next = Presentation(badge: waitingForReference ? Self.referenceBadge : Self.badgeText(shownStatus), corners: outlineCorners(), circles: spotCircles())
    if let p = press, p.arm.spot == nil, hypot(p.v1.x - p.v0.x, p.v1.y - p.v0.y) >= 3 { next.drag = Self.viewCircle(centre: p.v0, radius: hypot(p.v1.x - p.v0.x, p.v1.y - p.v0.y)) }
    guard next != presentation else { return }
    presentation = next
    needsDisplay = true
  }
  /// The picture moved (zoom / pan / layout): re-derive the view-space geometry from the new rect, then repaint.
  func pictureRectChanged() { refreshPresentation(); needsDisplay = true }

  /// The armed ids (item, entry, mask?) of a face pick, nil otherwise.
  private var armedIDs: (item: UUID, effect: UUID, mask: UUID?)? {
    switch armedMode { case .face(let i, let e, let m)?, .continueFace(let i, let e, let m)?: return (i, e, m); default: return nil }
  }
  /// The armed item and the content time τ of the playhead (PL-L5-23: τ = placement.content(at: playhead)).
  private func armedContext() -> (item: TimelineItem, tau: Time, host: any FaceColorHost)? {
    guard let ids = armedIDs, let host, let seq = try? Editor.current(host.faceProject), let item = TimelineAccess.item(ids.item, in: seq),
      let tau = MotionTime.placement(of: ids.item, in: seq)?.content(at: host.facePlayhead) else { return nil }
    return (item, tau, host)
  }
  /// The armed target's box (plane px) at τ, when the entry already has a target and the face data has it.
  private func armedBox() -> (box: [Double], item: TimelineItem, tau: Time, host: any FaceColorHost)? {
    guard let ids = armedIDs, let c = armedContext(), let target = try? FaceEdits.target(item: c.item, effectID: ids.effect, maskID: ids.mask),
      case .found(let frame) = c.host.faceResources.faceFrame(itemID: c.item.id, target: target, at: c.tau), frame.box.count == 4 else { return nil }
    return (frame.box, c.item, c.tau, c.host)
  }
  /// Proof: the badge text currently presented (nil = no badge).
  var badgeTextForProof: String? { presentation.badge }
  /// Proof: the spot circles currently presented (what `draw` paints), and the ADD drag preview.
  var spotCirclesForProof: [SpotCircle] { presentation.circles }
  var dragPreviewForProof: [CGPoint]? { presentation.drag }
  /// The four view corners of the armed target's box (top-left, top-right, bottom-right, bottom-left in plane terms),
  /// mapped plane → view ONCE through `MaskOverlay.mapping` (which already includes `PlaneMapping.toCanvas`).
  func outlineCorners() -> [CGPoint]? {
    guard let a = armedBox() else { return nil }
    let picture = a.host.faceViewerPictureRect
    guard let mapping = MaskOverlay.mapping(item: a.item, project: a.host.faceProject, tau: a.tau, picture: picture) else { return nil }
    let b = a.box
    return [CGPoint(x: b[0], y: b[1]), CGPoint(x: b[0] + b[2], y: b[1]), CGPoint(x: b[0] + b[2], y: b[1] + b[3]), CGPoint(x: b[0], y: b[1] + b[3])].map { mapping.view($0) }
  }
  /// The displayed receipt's TIMELINE time (never the live playhead), nil before the first frame.
  private var receiptTime: Time? { (host as? Workspace)?.displayedFrame?.time }
  /// PL-L5B-9: per spot of the shown entry at the DISPLAYED content τ: a found sample with gate > 0 → its circle (white for
  /// tracked / forced, yellow for predicted / held); hidden / gate 0 / missing → none; uncovered → a circle only on a frame
  /// that holds one of the spot's forced anchors (the anchor, radius = the spot's). The CORRECTION-mode spot is thicker.
  /// Each circle is a 64-point plane circle mapped plane → view ONCE through `MaskOverlay.mapping` at τ.
  private func spotCircles() -> [SpotCircle] {
    guard let target = spotsTarget, let host, let time = receiptTime, let seq = try? Editor.current(host.faceProject),
      let item = TimelineAccess.item(target.itemID, in: seq), let place = MotionTime.placement(of: item.id, in: seq), place.contains(time),
      let tau = place.content(at: time), let entry = item.effects.first(where: { $0.id == target.effectID }), case .heal(let heal) = entry.payload,
      let mapping = MaskOverlay.mapping(item: item, project: host.faceProject, tau: tau, picture: host.faceViewerPictureRect) else { return [] }
    let faces = host.faceResources, rate = Self.sourceRate(item, host.faceProject)
    let frame = try? rate.floor(tau)
    let correcting = armedBlemish.flatMap { $0.item == item.id && $0.effect == entry.id ? $0.spot : nil }
    var out: [SpotCircle] = []
    for spot in heal.spots {
      let centre: CGPoint, radius: Double, weak: Bool
      switch faces.spotFrame(itemID: item.id, effectID: entry.id, spotID: spot.id, at: tau) {
      case .found(let f, _):
        guard f.gate > 0, f.state != .hidden else { continue }
        centre = CGPoint(x: f.x, y: f.y); radius = f.radius; weak = f.state == .predicted || f.state == .held
      case .missing: continue
      case .uncovered:
        guard let frame, let anchor = ([spot.reference] + spot.corrections).first(where: { (try? rate.floor($0.time)) == frame }) else { continue }
        centre = CGPoint(x: anchor.x, y: anchor.y); radius = spot.radius; weak = false
      }
      let canvas = MotionModel.canvas(host.faceProject.settings), picture = host.faceViewerPictureRect
      let map: (CGPoint) -> CGPoint = L5BFault.on("vo1-canvas") ? { MaskOverlay.canvasToView($0, canvas: canvas, picture: picture) } : { mapping.view($0) }
      out.append(SpotCircle(spot: spot.id, path: Self.planeCircle(centre: centre, radius: radius).map(map), weak: weak, thick: correcting == spot.id))
    }
    return out
  }
  static func planeCircle(centre: CGPoint, radius: Double, points: Int = 64) -> [CGPoint] {
    (0..<points).map { k in let a = 2 * Double.pi * Double(k) / Double(points); return CGPoint(x: centre.x + radius * cos(a), y: centre.y + radius * sin(a)) }
  }
  static func viewCircle(centre: CGPoint, radius: Double) -> [CGPoint] { planeCircle(centre: centre, radius: radius) }
  static func sourceRate(_ item: TimelineItem, _ project: Project) -> FrameRate {
    if case .asset(let c) = item.content, let a = project.assets.first(where: { $0.id == c.assetID }), let r = a.frameRate { return r }
    return project.settings.frameRate
  }
  static let badgeFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
  static let referenceBadge = "Match Color: click the clip you want to match (or go to a frame and click the picture). Esc cancels."
  /// The badge's rect (this view's coordinates, y up): the picture's top-left, 8 pt in. Pure.
  func badgeRect() -> CGRect? {
    guard let text = presentation.badge, let host else { return nil }
    let picture = viewRect(fromViewer: host.faceViewerPictureRect)
    guard picture.width > 0, picture.height > 0 else { return nil }
    let size = (text as NSString).size(withAttributes: [.font: Self.badgeFont])
    let w = ceil(size.width) + 12, h = ceil(size.height) + 6
    return CGRect(x: picture.minX + 8, y: picture.maxY - 8 - h, width: w, height: h)
  }
  private func polygon(_ points: [CGPoint]) -> NSBezierPath {
    let path = NSBezierPath()
    guard let first = points.first else { return path }
    path.move(to: viewPoint(fromViewer: first))
    for p in points.dropFirst() { path.line(to: viewPoint(fromViewer: p)) }
    path.close()
    return path
  }
  override func draw(_ dirtyRect: NSRect) {
    if L5BFault.on("pure-lookup") { _ = spotCircles() }
    if let corners = presentation.corners, corners.count == 4 {
      let path = polygon(corners); path.lineWidth = 2
      NSColor.systemYellow.setStroke(); path.stroke()
    }
    for c in presentation.circles {
      let path = polygon(c.path), width: CGFloat = c.thick ? 3 : 1.5
      if !c.weak { path.lineWidth = width + 2; NSColor(white: 0, alpha: 0.6).setStroke(); path.stroke() }   // the dark outline
      path.lineWidth = width; (c.weak ? NSColor.systemYellow : NSColor.white).setStroke(); path.stroke()
    }
    if let drag = presentation.drag {
      let path = polygon(drag); path.lineWidth = 1.5; path.setLineDash([4, 3], count: 2, phase: 0)
      NSColor.white.setStroke(); path.stroke()
    }
    if let rect = badgeRect(), let text = presentation.badge {
      NSColor(white: 0, alpha: 0.72).setFill()
      NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
      (text as NSString).draw(at: CGPoint(x: rect.minX + 6, y: rect.minY + 3), withAttributes: [.font: Self.badgeFont, .foregroundColor: NSColor.white])
    }
  }

  // MARK: hit testing and the gestures (VO-06 hit priority: armed region box > armed FaceOverlay > NoteOverlay > …)

  /// nil while idle, nil when the scope region box is armed, `self` only when armed and the point is inside the picture.
  override func hitTest(_ point: NSPoint) -> NSView? {
    // Chris 12/12: an armed tool wins over the scopes Region box (Region stays on for days; it swallowed the Match
    // Color click). ScopeRegionOverlay steps aside while `isArmed`.
    guard tool != nil, frame.contains(point), let host else { return nil }
    // The zoom controls stay clickable while armed (hit priority 1.14; S0b installs them below this view: HOOK H-L5-3).
    if let viewer = superview as? ViewerView, [viewer.zoomPopup, viewer.zoomNavigator].contains(where: { !$0.isHidden && $0.frame.contains(point) }) { return nil }
    return host.faceViewerPictureRect.contains(viewerPoint(fromSuperview: point)) ? self : nil
  }
  override var acceptsFirstResponder: Bool { tool != nil }
  override func resetCursorRects() {
    guard tool != nil, let host else { return }
    addCursorRect(viewRect(fromViewer: host.faceViewerPictureRect), cursor: .crosshair)
  }
  static let staleText = "Wait for the picture to catch up, then click."
  static let changedText = "The picture changed during the click; click again."
  static let noClipText = "No clip under that point"
  override func mouseDown(with event: NSEvent) {
    lastEventForProof = event
    guard let tool, let host, let v = viewerPoint(fromWindow: event.locationInWindow) else { return }
    let picture = host.faceViewerPictureRect
    guard picture.contains(v) else { return }   // outside the picture: nothing, stays armed
    switch tool {
    case .pick(.reference(let items, let effect)): referenceClick(v, items: items, effect: effect, host: host, picture: picture)
    case .pick: facePick(v, host: host, picture: picture)
    case .blemish(let arm): pressBlemish(v, arm: arm, host: host, picture: picture)
    }
  }
  /// L5a: Pick Face / Continue Face (unchanged): the click maps at τ = content(at: playhead) and sends at once.
  private func facePick(_ v: CGPoint, host: any FaceColorHost, picture: CGRect) {
    guard let mode = armedMode, let ids = armedIDs, let c = armedContext() else { return }
    let project = host.faceProject
    let point = PlaneMapping.fromCanvas(MaskOverlay.viewToCanvas(v, canvas: MotionModel.canvas(project.settings), picture: picture), item: c.item, project: project, at: c.tau)
    let continuing: Bool
    if case .continueFace = mode { continuing = true } else { continuing = false }
    let label = continuing ? "Continue Face" : "Pick Face"
    send(ColorPlanIntent(kind: continuing ? .continueFace(point) : .pickFace(point), items: [ids.item], effectID: ids.effect, maskID: ids.mask,
      requestedTime: host.facePlayhead, undoName: label), label: label, host: host)
  }
  /// The displayed receipt time when it is the frame-floored playhead's frame; nil = the picture lags (stale press).
  private func boundReceipt(_ host: any FaceColorHost) -> Time? {
    let rate = host.faceProject.settings.frameRate
    guard let receipt = receiptTime, let a = try? rate.floor(receipt), let b = try? rate.floor(host.facePlayhead), a == b else { return nil }
    return receipt
  }
  /// PL-L5B-8: BIND AT PRESS (receipt time, playhead, document, item, τ, mapping inputs).
  private func pressBlemish(_ v: CGPoint, arm: BlemishArm, host: any FaceColorHost, picture: CGRect) {
    guard let receipt = boundReceipt(host) else { host.faceStatus(Self.staleText); return }
    let project = host.faceProject
    guard let seq = try? Editor.current(project), let item = TimelineAccess.item(arm.item, in: seq), let place = MotionTime.placement(of: arm.item, in: seq),
      place.contains(receipt), let tau = place.content(at: receipt) else { host.faceStatus(Self.staleText); return }
    press = Press(arm: arm, receipt: receipt, playhead: host.facePlayhead, document: host.faceDocument, item: item, project: project, tau: tau, picture: picture, v0: v, v1: v)
  }
  /// A bound press's view point → plane point with the BOUND mapping.
  private func plane(_ v: CGPoint, _ p: Press) -> CGPoint {
    let v = L5BFault.on("vo2-noflip") ? CGPoint(x: v.x, y: (superview?.bounds.height ?? bounds.height) - v.y) : v
    return PlaneMapping.fromCanvas(MaskOverlay.viewToCanvas(v, canvas: MotionModel.canvas(p.project.settings), picture: p.picture), item: p.item, project: p.project, at: p.tau)
  }
  override func mouseDragged(with event: NSEvent) {
    guard press != nil, let v = viewerPoint(fromWindow: event.locationInWindow) else { return }
    press?.v1 = v
    refreshPresentation()
  }
  override func mouseUp(with event: NSEvent) {
    lastUpEventForProof = event
    guard var p = press, let host else { return }
    if let v = viewerPoint(fromWindow: event.locationInWindow) { p.v1 = v }
    press = nil
    // Re-check at release: the picture, the playhead and the document must be the ones bound at press.
    let unchanged = receiptTime == p.receipt && host.facePlayhead == p.playhead && host.faceDocument == p.document
    guard unchanged || L5BFault.on("vo2-no-recheck") else { disarm(); host.faceStatus(Self.changedText); return }
    let p0 = plane(p.v0, p), label: String, kind: ColorPlanIntent.Kind
    if let spot = p.arm.spot { kind = .correctBlemish(spot, p0); label = "Correct Blemish" }
    else {
      let drag = hypot(p.v1.x - p.v0.x, p.v1.y - p.v0.y)
      let p1 = plane(p.v1, p)
      let size = L5BFault.on("vo2-view-radius") ? Double(drag) : Double(hypot(p1.x - p0.x, p1.y - p0.y))
      kind = .addBlemish(L5BFault.on("par-end-centre") ? p1 : p0, drag < 3 ? 0 : size); label = "Remove Blemish"
    }
    send(ColorPlanIntent(kind: kind, items: [p.arm.item], effectID: p.arm.effect, requestedTime: p.receipt, undoName: label), label: label, host: host)
  }
  /// PL-L5B-7 / -23: the reference = the layer under the click at the displayed frame (WO-08's strict anchor). The y-up
  /// view point and the y-up picture rect are both flipped to top-left before `NotePins.normalized`.
  private func referenceClick(_ v: CGPoint, items: Set<UUID>, effect: UUID?, host: any FaceColorHost, picture: CGRect) {
    guard let receipt = boundReceipt(host) else { host.faceStatus(Self.staleText); return }
    let project = host.faceProject, h = superview?.bounds.height ?? bounds.height
    let flip = !L5BFault.on("ref-noflip")
    let pTL = flip ? CGPoint(x: v.x, y: h - v.y) : v, rectTL = flip ? CGRect(x: picture.minX, y: h - picture.maxY, width: picture.width, height: picture.height) : picture
    guard let uv = NotePins.normalized(pTL, picture: rectTL), let hit = NoteCommandRouter.anchor(project, at: receipt, point: uv, strict: !L5BFault.on("ref-nonstrict")),
      let seq = try? Editor.current(project), let refItem = TimelineAccess.item(hit.item, in: seq) else { host.faceStatus(Self.noClipText); return }
    let reference = MatchReference(itemID: hit.item, time: hit.tau, label: FaceColorCommandRouter.referenceLabel(refItem, timeline: receipt))
    let region: MatchRegion
    if let effect, let e = items.compactMap({ id in TimelineAccess.item(id, in: seq)?.effects.first { $0.id == effect } }).first, case .matchColor(let m) = e.payload { region = m.region }
    else { region = .frame }
    let label = effect == nil ? "Match Color" : "Change Match Reference"
    let items = L5BFault.on("ref-selection-items") ? host.faceSelection : items
    send(ColorPlanIntent(kind: .matchColor(reference, region), items: items, effectID: effect, requestedTime: Self.measuredTime(items, seq: seq, playhead: host.facePlayhead),
      undoName: label), label: label, host: host)
  }
  /// Chris 12/12: while Match Color waits, a click on a CLIP in the timeline picks that clip, at the clicked frame, as
  /// the reference (same request as a click on the picture). True = the click was the pick's (taken or refused).
  func pickReference(item id: UUID, timeline time: Time) -> Bool {
    guard case .reference(let items, let effect)? = armedMode, let host else { return false }
    guard !items.contains(id) else { host.faceStatus(Self.sameClipText); return true }
    let project = host.faceProject
    guard let seq = try? Editor.current(project), let refItem = TimelineAccess.item(id, in: seq),
      let place = MotionTime.placement(of: id, in: seq), place.contains(time), let tau = place.content(at: time)
    else { host.faceStatus(Self.noClipText); return true }
    let reference = MatchReference(itemID: id, time: tau, label: FaceColorCommandRouter.referenceLabel(refItem, timeline: time))
    var region = MatchRegion.frame
    if let effect, let e = items.compactMap({ i in TimelineAccess.item(i, in: seq)?.effects.first { $0.id == effect } }).first, case .matchColor(let m) = e.payload { region = m.region }
    let label = effect == nil ? "Match Color" : "Change Match Reference"
    send(ColorPlanIntent(kind: .matchColor(reference, region), items: items, effectID: effect, requestedTime: Self.measuredTime(items, seq: seq, playhead: host.facePlayhead),
      undoName: label), label: label, host: host)
    return true
  }
  static let sameClipText = "That's the clip you're changing. Click the clip you want it to look like."
  /// Esc from anywhere (the timeline has the keys after a playhead click): leaves the armed tool.
  func cancelArmed() { if tool != nil { disarm() } }
  /// PL-L5B-12: the playhead when it is inside every target piece, else nil: the host's `facePlan` keeps nil for Match
  /// (HOOK H1) and B21 measures each piece's middle frame.
  static func measuredTime(_ items: Set<UUID>, seq: EditBetterCore.Sequence, playhead: Time) -> Time? {
    items.allSatisfy { MotionTime.placement(of: $0, in: seq)?.contains(playhead) == true } ? playhead : nil
  }
  /// Disarm FIRST (here and on the host): disarming after `facePlan` would cancel the plan this click just started.
  private func send(_ intent: ColorPlanIntent, label: String, host: any FaceColorHost) {
    disarm(); Self.stepsForChecks?("disarm")
    Self.planSinkForChecks?(intent); Self.stepsForChecks?("sink")
    Self.stepsForChecks?("facePlan")
    planTaskForProof = Task { @MainActor [weak host] in
      guard let host else { return }
      let outcome = await host.facePlan(intent)
      if let text = FaceColorMenu.statusText(outcome, label: label) { host.faceStatus(text) }
    }
  }

  // MARK: keys

  override func keyDown(with event: NSEvent) {
    if event.keyCode == 53 { cancelOperation(nil) } else { super.keyDown(with: event) }
  }
  override func cancelOperation(_ sender: Any?) {
    // Idle: nothing (MaskOverlay's rule). Never `super`: NSResponder's default for an unhandled cancelOperation unwound
    // out of the caller's Swift async frame in the 10/12 self-test run and crashed the app at its next main-actor check.
    if tool != nil { disarm() }
  }

  // MARK: coordinates (MaskOverlay's helpers: the viewer may be flipped; this view is not)

  private func viewerPoint(fromWindow p: NSPoint) -> CGPoint? {
    guard let viewer = superview else { return convert(p, from: nil) }
    let local = viewer.convert(p, from: nil)
    return viewer.isFlipped ? CGPoint(x: local.x, y: viewer.bounds.height - local.y) : local
  }
  private func viewerPoint(fromSuperview p: NSPoint) -> CGPoint {
    guard let viewer = superview else { return p }
    return viewer.isFlipped ? CGPoint(x: p.x, y: viewer.bounds.height - p.y) : p
  }
  /// viewer (y up) → this view's own coordinates, for drawing.
  private func viewPoint(fromViewer p: CGPoint) -> CGPoint {
    guard let viewer = superview else { return p }
    let s = viewer.isFlipped ? CGPoint(x: p.x, y: viewer.bounds.height - p.y) : p
    return convert(s, from: viewer)
  }
  private func viewRect(fromViewer r: CGRect) -> CGRect {
    let a = viewPoint(fromViewer: CGPoint(x: r.minX, y: r.minY)), b = viewPoint(fromViewer: CGPoint(x: r.maxX, y: r.maxY))
    return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
  }
}
