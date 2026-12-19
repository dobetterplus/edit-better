import AppKit
import EditBetterCore
import ObjectiveC

// WO-05 hook M5, filled by LANE 3. Night A: the view ↔ canvas ↔ picture mapping (VC-01, the math is
// `MotionViewerGeometry` in Core so ebcheck can prove it) and the focus pick (VC-02). Night B adds the
// on-screen controls (VC-03) behind `setControls`. Installed by step 0 as ViewerView's top subview.
// It never touches the video layer, `retainedFrame` or `reconcile()` (HANDOFF rule: only
// `ViewerView.reconcile()` writes `retainedFrame.isHidden`). Idle (no pick), `hitTest` returns nil, so
// every click, drag and scroll reaches the viewer and the Region box exactly as before.
//
// Coordinates (foreman M7): `MotionHost.viewerPictureRect` is in ViewerView coordinates, y UP. Clicks
// are converted into ViewerView's own y-up space in ONE function (`viewerPoint(fromWindow:)`), and the
// target is drawn by converting back from ViewerView space with AppKit's `convert(_:from:)`.

enum TransformControls { case off, transform, crop }

@MainActor final class TransformOverlay: NSView {
  weak var host: MotionHost? { didSet { refresh() } }
  /// Optional hook for lane 2 / the foreman (not wired in Night A): false hides the focus target, e.g.
  /// while the inspector's Transform section is closed or a browser clip is in the viewer. The overlay
  /// cannot see either through `MotionHost`, so it shows the target whenever the one selected clip has
  /// a focus point and is under the playhead.
  var focusTargetAllowed = true { didSet { refresh() } }
  /// Night B (VC-03): the on-screen controls. Night A only remembers the mode.
  private(set) var controls: TransformControls = .off

  private struct Pick {
    let item: UUID
    let generation: UInt64
    let viewerGeneration: UInt64
    weak var previousResponder: NSResponder?
  }
  private var pick: Pick?
  var isPickingFocus: Bool { pick != nil }
  private let targetLayer = CAShapeLayer()
  private let targetOutline = CAShapeLayer()
  private var viewportObserver: NSObjectProtocol?
  private let receiptRetry = MotionReceiptRetry()
  private var drawnControls: MotionControlGeometry?
  private struct PreviewDrawn {
    let item: UUID, state: MotionState, document: UInt64, playhead: Time, sequencePath: [UUID]
    var pin: (revision: UInt64, viewer: UInt64, uptime: Double)?
  }
  private var previewDrawn: PreviewDrawn?
  private let bridgeLimit = 1.0
  /// Called by refresh during the synchronous commit, before MotionEditSession clears its store.
  /// This captures the FINAL state even when mouseDragged and mouseUp have no paint between them.
  /// All three release paths go through applyReporting → root.refresh while isCommitting is true.
  private func recordPreview() {
    guard controls != .off, let w = host as? Workspace, let session = w.motionSession,
      session.isActive, let item = selectedPicture(), session.items.contains(item.id),
      let state = MotionPreviewStore.shared.state(itemID: item.id),
      previewGeometry(item: item, state: state, time: w.motionPlayhead) != nil else { return }
    previewDrawn = PreviewDrawn(item: item.id, state: state, document: w.documentGeneration,
      playhead: w.motionPlayhead, sequencePath: w.motionSequencePath)
  }
  private func bridgeTime(for item: UUID) -> Time? {
    guard controls != .off, let w = host as? Workspace, !w.commandIsMoving,
      w.commandViewerContext == nil, w.activeSource == nil, var record = previewDrawn, record.item == item,
      selectedPicture()?.id == item, record.document == w.documentGeneration,
      record.playhead == w.motionPlayhead, record.sequencePath == w.motionSequencePath,
      let current = selectedPicture(), MotionModel.state(of: current) == record.state else {
      previewDrawn = nil; return nil
    }
    if let pin = record.pin {
      guard pin.revision == w.editRevision, pin.viewer == w.viewerContextGeneration,
        ProcessInfo.processInfo.systemUptime - pin.uptime < bridgeLimit else {
        previewDrawn = nil; return nil
      }
    } else {
      record.pin = (w.editRevision, w.viewerContextGeneration, ProcessInfo.processInfo.systemUptime)
      previewDrawn = record
    }
    return w.motionPlayhead
  }
  private var retainedContext: ViewerRenderContext?, retainedItem: UUID?, retainedDocument: UInt64?
  private var receiptWatch: Task<Void, Never>?
  private var observedReceiptTime: Time?, observedReceiptGeneration: UInt64?
  private var receiptInvalidationCount: UInt64 = 0
  // SELFTEST HOOK: MotionSelfTest
  func reviewReceiptInvalidations() -> UInt64 { receiptInvalidationCount }
  private func watchReceipts() {
    guard window != nil, host != nil, controls != .off || (focusTargetAllowed && selectedPicture()?.focus != nil) else {
      receiptWatch?.cancel(); receiptWatch = nil; return
    }
    guard receiptWatch == nil else { return }
    receiptWatch = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(16))
        guard !Task.isCancelled, let self else { return }
        // Moving receipts arrive independently of the timeline's transport callback.
        let context = self.viewerContext
        if context?.time != self.observedReceiptTime || context?.generation != self.observedReceiptGeneration {
          self.observedReceiptTime = context?.time; self.observedReceiptGeneration = context?.generation
          self.receiptInvalidationCount &+= 1
          self.updateTarget()
        }
      }
    }
  }
  /// Display and hit acceptance have different clocks. Drawing follows the delivered frame;
  /// hit testing still requires the exact playhead receipt and never uses retained geometry.
  private func displayTime(for item: UUID) -> Time? {
    guard let host else { return nil }
    if controlDrag != nil || pick != nil { return host.motionPlayhead }
    let moving = (host as? CommandViewerContextProviding)?.commandIsMoving == true
    if let context = viewerContext {
      guard context.kind == .timeline, context.project == host.motionProject,
        context.sequencePath == host.motionSequencePath,
        moving || context.time == host.motionPlayhead,
        let seq = try? Editor.current(context.project),
        MotionTime.contentTime(of: item, at: context.time, in: seq) != nil else {
        retainedContext = nil; retainedItem = nil; return nil
      }
      retainedContext = context; retainedItem = item; retainedDocument = host.documentGeneration
      return context.time
    }
    // A transient missing receipt may keep the last painted frame's geometry during playback.
    // A document/selection/source/sequence change cannot inherit it.
    guard moving, let context = retainedContext, retainedItem == item,
      retainedDocument == host.documentGeneration, context.project == host.motionProject,
      context.sequencePath == host.motionSequencePath,
      (host as? Workspace).map({ $0.activeSource == nil && $0.viewerContextGeneration == context.generation }) ?? false
    else { retainedContext = nil; retainedItem = nil; return nil }
    return context.time
  }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    for (shape, color, width) in [(targetOutline, NSColor.black.withAlphaComponent(0.75), 3.5), (targetLayer, NSColor.white, 1.5)] {
      shape.fillColor = nil
      shape.strokeColor = color.cgColor
      shape.lineWidth = width
      shape.actions = ["path": NSNull(), "position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
      layer?.addSublayer(shape)
    }
    // Backup for lane 2's EditorRoot.refresh → refresh(): the timeline posts this after every refresh
    // (selection, edits, zoom) and scroll (step 0 D-19), so the target follows even before that call.
    viewportObserver = NotificationCenter.default.addObserver(forName: .editBetterTimelineViewportChanged, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.refresh() }
    }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic overlay") }
  override var isFlipped: Bool { false }
  override var acceptsFirstResponder: Bool { pick != nil || controls != .off }
  /// Idle: nil, so the viewer behaves exactly as before. Picking: every point on the overlay is ours.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard frame.contains(point) else { return nil }
    if pick != nil { return self }
    // TT-06: while the title editor is open its box takes its own clicks and any click elsewhere lands here (and commits);
    // a DOUBLE-click on a title opens it. Single clicks and every other event still fall through to the viewer.
    if titleEdit != nil {
      let local = convert(point, from: superview)
      // The box's frame in THIS view is its scroll view's; the text view's own frame starts at zero inside the scroll view.
      if let box = titleEdit?.scroll.frame, KitTitleViewerEdit.boxKeepsEditing(scrollFrame: box, point: local) { return super.hitTest(point) }
      return self
    }
    if let event = NSApp.currentEvent, event.type == .leftMouseDown, event.clickCount == 2, titleAt(viewerPoint: convert(point, from: superview)) != nil { return self }
    let p = convert(point, from: superview)
    if controlHit(p) { return self }
    // B8b: a press on a title's text is ours too (a click selects it, a drag moves it); every other event falls through, and
    // the scope region box keeps its clicks while it is shown (like the mask, note and face overlays).
    if !ScopeRegionStore.shared.enabled, let event = NSApp.currentEvent, event.type == .leftMouseDown, titleAt(viewerPoint: p) != nil { return self }
    return nil
  }
  /// The drawn transform/crop handle under `p` (overlay coordinates), when the controls are showing. Pure: no state changes.
  private func controlHit(_ p: CGPoint) -> Bool {
    guard controls != .off,
      MotionOverlayVisibility.canHit(drawn: drawnControls != nil, receiptAccepted: controlGeometry() != nil),
      let geometry = drawnControls else { return false }
    return geometry.hit(p, crop: controls == .crop) != nil
  }
  override func layout() {
    super.layout()
    CATransaction.begin(); CATransaction.setDisableActions(true)
    targetLayer.frame = bounds; targetOutline.frame = bounds
    CATransaction.commit()
    updateTarget()
  }
  override func resetCursorRects() {
    if pick != nil { addCursorRect(bounds, cursor: .crosshair) }
  }

  // MARK: - Hooks lane 2 calls

  func refresh() {
    if let edit = titleEdit, let host, edit.pending.session?.isStale == true || !KitTitleViewerEdit.titles(project: host.motionProject, playhead: host.motionPlayhead).contains(where: { $0.id == edit.id }) {
      // The title is gone, the playhead left it, or the project changed under the typing: commit what was typed (a stale
      // session refuses it with a status line rather than applying it to a different state).
      endTitleEdit(commit: true)
    }
    if (host as? Workspace)?.motionSession?.isCommitting == true { recordPreview() }
    if controls == .off || selectedPicture()?.id != previewDrawn?.item { previewDrawn = nil }
    if let host, pick != nil, pickedItem(host) == nil {
      endPick(message: "Focus pick cancelled: the picture, selection, playhead or project changed.")
    }
    if selectedPicture() == nil {
      controls = .off
      controlDrag?.session.cancel(reason: "Transform drag cancelled: select one picture clip under the playhead.")
    } else if let drag = controlDrag, let host,
      drag.item != selectedPicture()?.id || drag.playhead != host.motionPlayhead || drag.session.isStale {
      drag.session.cancel(reason: "Transform drag cancelled: the selection, playhead or project changed.")
    }
    updateTarget()
  }
  func setControls(_ mode: TransformControls) {
    controlDrag?.session.cancel()
    if pick != nil { endPick(message: nil) }
    controls = mode
    if mode == .off { previewDrawn = nil }
    if mode != .off && selectedPicture() == nil {
      controls = .off
      host?.motionStatus("Select one picture clip under the playhead to use the controls.")
    }
    updateTarget()
  }

  /// VC-02: "Set Focus Point". Pick mode: crosshair, a status-bar hint; one click on the picture sets
  /// the selected clip's focus (one undo step); Esc cancels; a click outside the picture does nothing.
  func beginFocusPick() {
    guard let host else { return }
    guard host.motionPreviewGateOpen else {
      host.motionStatus("Can't set a focus point right now: finish the current drag or dialog first.")
      return
    }
    let project = host.motionProject
    guard let seq = try? Editor.current(project) else { return }
    let pictures = host.motionSelection.filter { id in MotionModel.find(id, in: seq).map { MotionModel.isPicture($0, in: project) } ?? false }
    guard pictures.count == 1, let id = pictures.first else {
      host.motionStatus("Select one video clip, then choose Set Focus Point.")
      return
    }
    guard MotionTime.contentTime(of: id, at: host.motionPlayhead, in: seq) != nil else {
      host.motionStatus("Move the playhead into the clip, then choose Set Focus Point.")
      return
    }
    guard let context = viewerContext, MotionPickAcceptance.accepts(context: context,
      project: project, item: id, playhead: host.motionPlayhead, sequencePath: host.motionSequencePath,
      allowed: focusTargetAllowed) else {
      host.motionStatus("Wait for the timeline picture at the playhead before setting a focus point.")
      return
    }
    // A second "Set Focus Point" while picking keeps the responder to return to.
    let previous = pick?.previousResponder ?? window?.firstResponder
    pick = Pick(item: id, generation: host.documentGeneration, viewerGeneration: context.generation, previousResponder: previous === self ? nil : previous)
    window?.invalidateCursorRects(for: self)
    window?.makeFirstResponder(self)
    host.motionStatus("Click the picture where the focus point should go. Esc cancels.")
    updateTarget()
  }

  // Hidden self-test seeds a pick from a previous viewer generation, without a live-window drive.
  // SELFTEST HOOK: MotionSelfTest
  func reviewBeginStaleFocusPick() -> Bool {
    guard ProcessInfo.processInfo.environment["EDITBETTER_MOTION_SELFTEST"] == "1",
      let host, let item = selectedPicture() else { return false }
    pick = Pick(item: item.id, generation: host.documentGeneration,
      viewerGeneration: (viewerContext?.generation ?? 0) &- 1, previousResponder: nil)
    return true
  }

  // MARK: - Events (only while picking)

  override func mouseDown(with event: NSEvent) {
    if titleEdit != nil { endTitleEdit(commit: true); return }   // a click outside the box: commit (focus loss)
    if pick == nil, event.clickCount == 2, let id = titleAt(viewerPoint: convert(event.locationInWindow, from: nil)) { beginTitleEdit(id); return }
    if pick == nil, event.clickCount == 1, !controlHit(convert(event.locationInWindow, from: nil)),
      let id = titleAt(viewerPoint: convert(event.locationInWindow, from: nil)) { beginTitleDrag(id, event); return }
    if pick == nil { beginControlDrag(event); return }
    guard let current = pick, let host else { return }
    guard pickedItem(host) == current.item else {
      endPick(message: "Focus point not set: the selection, the playhead or the project changed.")
      return
    }
    guard let point = viewerPoint(fromWindow: event.locationInWindow),
      let focus = Self.focus(atViewer: point, item: current.item, host: host)
    else { return }  // outside the picture: nothing happens, pick mode stays
    endPick(message: nil)
    do {
      let op = try MotionEdits.focus(focus, items: [current.item], project: host.motionProject)
      try host.motionApply(op)
      host.motionStatus(String(format: "Focus point set at %.1f %% across, %.1f %% down.",
        MotionViewerGeometry.focusDisplay(focus.u), MotionViewerGeometry.focusDisplay(focus.v)))
    } catch {
      host.motionStatus("Focus point not set: " + Self.plain(error))
    }
    updateTarget()
  }
  override func keyDown(with event: NSEvent) {
    if titleEdit != nil, event.keyCode == 53 { endTitleEdit(commit: false); return }
    if pick != nil, event.keyCode == 53 { endPick(message: "Focus pick cancelled."); return }
    if controlDrag != nil, event.keyCode == 53 { controlDrag?.session.cancel(); return }
    if titleDrag != nil, event.keyCode == 53 { endTitleDrag(at: nil); return }
    super.keyDown(with: event)
  }
  override func cancelOperation(_ sender: Any?) {
    if titleEdit != nil { endTitleEdit(commit: false); return }
    if pick != nil { endPick(message: "Focus pick cancelled.") }
    controlDrag?.session.cancel()
    endTitleDrag(at: nil)
  }
  /// Clicking anywhere else (timeline, inspector) takes the keyboard away: that ends the pick too.
  override func resignFirstResponder() -> Bool {
    if pick != nil {
      pick = nil
      window?.invalidateCursorRects(for: self)
      host?.motionStatus("Focus pick cancelled.")
      updateTarget()
    }
    controlDrag?.session.cancel()
    return true
  }

  // MARK: - Mapping

  /// THE window → viewer conversion: a point in ViewerView's own coordinates, y UP (the space
  /// `MotionHost.viewerPictureRect` uses). If ViewerView were ever flipped, the flip happens here only.
  private func viewerPoint(fromWindow p: NSPoint) -> CGPoint? {
    guard let viewer = superview else { return nil }
    let local = viewer.convert(p, from: nil)
    return viewer.isFlipped ? CGPoint(x: local.x, y: viewer.bounds.height - local.y) : local
  }
  /// The reverse of `viewerPoint(fromWindow:)` into this overlay's (unflipped) coordinates.
  private func overlayPoint(fromViewer p: CGPoint) -> CGPoint? {
    guard let viewer = superview else { return nil }
    let local = viewer.isFlipped ? CGPoint(x: p.x, y: viewer.bounds.height - p.y) : p
    return convert(local, from: viewer)
  }
  /// A viewer point (y-up) → the focus point of `id` there, through its evaluated Transform at the
  /// playhead; nil outside the canvas or outside the clip's visible picture.
  static func focus(atViewer p: CGPoint, item id: UUID, host: MotionHost) -> FocusPoint? {
    let project = host.motionProject
    guard let seq = try? Editor.current(project), let item = MotionModel.find(id, in: seq),
      let tau = MotionTime.contentTime(of: id, at: host.motionPlayhead, in: seq)
    else { return nil }
    let canvas = MotionModel.canvas(project.settings)
    guard let c = MotionViewerGeometry.canvasPoint(view: p, pictureRect: host.viewerPictureRect, canvas: canvas),
      c.x >= 0, c.x <= canvas.width, c.y >= 0, c.y <= canvas.height
    else { return nil }
    return MotionViewerGeometry.focus(atCanvas: c, transform: MoveRows.shown(item, project: project, at: tau), picture: MotionModel.fittedPicture(item, in: project), canvas: canvas)
  }
  /// The one selected picture clip while it is still the picked one and under the playhead.
  private func pickedItem(_ host: MotionHost) -> UUID? {
    guard let current = pick, host.documentGeneration == current.generation,
      MotionPickAcceptance.accepts(context: viewerContext, project: host.motionProject, item: current.item,
        playhead: host.motionPlayhead, sequencePath: host.motionSequencePath,
        generation: current.viewerGeneration, allowed: focusTargetAllowed) else { return nil }
    let project = host.motionProject
    guard let seq = try? Editor.current(project) else { return nil }
    let pictures = host.motionSelection.filter { id in MotionModel.find(id, in: seq).map { MotionModel.isPicture($0, in: project) } ?? false }
    guard pictures == [current.item], MotionTime.contentTime(of: current.item, at: host.motionPlayhead, in: seq) != nil else { return nil }
    return current.item
  }
  private func endPick(message: String?) {
    guard let current = pick else { return }
    pick = nil
    window?.invalidateCursorRects(for: self)
    if window?.firstResponder === self {
      let previous = current.previousResponder
      let usable = (previous as? NSView)?.window === window ? previous : nil
      window?.makeFirstResponder(usable)
    }
    if let message { host?.motionStatus(message) }
    updateTarget()
  }
  static func plain(_ error: Error) -> String {
    if let e = error as? MotionEditError { return e.description }
    let text = String(describing: error)
    if text.contains("read_only") { return "this project is open read-only" }
    if text.contains("busy") { return "Edit Better is busy; try again" }
    return text
  }

  // MARK: - TT-06 (rank 7): double-click a title in the viewer to type on it
  // The box is an NSTextView laid over the title (position from `TitleRenderer.layout`, or the stand-in when lane 1's layout
  // is not there yet). Same rules as the inspector's text boxes: typing previews through KitPreviewStore (a KitEditSession,
  // no undo step), Return or losing focus commits ONE undo step, Esc puts the old text back. It never touches the video
  // layer, `retainedFrame` or `reconcile()`.
  private struct TitleEdit {
    let id: UUID, original: String, view: NSTextView, scroll: NSScrollView, pending: KitPendingEdit
    var previous: NSResponder?
  }
  private var titleEdit: TitleEdit?
  var isEditingTitle: Bool { titleEdit != nil }
  /// A viewer-space point (this overlay's coordinates, y up) → the canvas point it shows, or nil outside the picture.
  private func canvasPoint(fromOverlay p: CGPoint) -> CGPoint? {
    guard let host, host.viewerPictureRect.width > 0, let viewer = superview else { return nil }
    let v = convert(p, to: viewer)
    let local = viewer.isFlipped ? CGPoint(x: v.x, y: viewer.bounds.height - v.y) : v
    return MotionViewerGeometry.canvasPoint(view: local, pictureRect: host.viewerPictureRect, canvas: MotionModel.canvas(host.motionProject.settings))
  }
  private func titleAt(viewerPoint p: CGPoint) -> UUID? {
    guard let host, let c = canvasPoint(fromOverlay: p) else { return nil }
    return KitTitleViewerEdit.hit(project: host.motionProject, playhead: host.motionPlayhead, canvasPoint: c)
  }
  /// The overlay-space frame of the title's text (y up, the overlay is not flipped).
  private func titleFrame(_ content: TitleContent) -> CGRect? {
    guard let host else { return nil }
    let canvas = MotionModel.canvas(host.motionProject.settings), rect = KitTitleViewerEdit.canvasRect(content, canvas: canvas)
    let a = MotionViewerGeometry.viewPoint(canvas: CGPoint(x: rect.minX, y: rect.minY), pictureRect: host.viewerPictureRect, canvas: canvas)
    let b = MotionViewerGeometry.viewPoint(canvas: CGPoint(x: rect.maxX, y: rect.maxY), pictureRect: host.viewerPictureRect, canvas: canvas)
    guard let p = overlayPoint(fromViewer: a), let q = overlayPoint(fromViewer: b) else { return nil }
    return CGRect(x: min(p.x, q.x), y: min(p.y, q.y), width: abs(q.x - p.x), height: abs(q.y - p.y)).insetBy(dx: -6, dy: -4)
  }
  /// The box's type size: the first line's size as a share of the picture's on-screen height (so it scales with the viewer zoom).
  private func titlePointSize(_ content: TitleContent, host: MotionHost) -> CGFloat {
    max(10, CGFloat(content.lines.first?.size ?? 0.05) * host.viewerPictureRect.height)
  }
  func beginTitleEdit(_ id: UUID) {
    guard let host, let w = host as? Workspace, w.mutationsAllowed, titleEdit == nil else { return }
    guard let seq = try? Editor.current(host.motionProject), let item = MotionModel.find(id, in: seq), case .title(let content) = item.content,
      let frame = titleFrame(content) else { return }
    guard host.motionPreviewGateOpen else { host.motionStatus("Can't edit the title right now: finish the current drag or dialog first."); return }
    w.selection = [id]; w.edge = .empty
    w.refreshSelection()
    let line = content.lines.first
    let pointSize = titlePointSize(content, host: host)
    let font = line.flatMap { NSFont(name: $0.fontPostScript, size: pointSize) } ?? NSFont.systemFont(ofSize: pointSize, weight: .semibold)
    let box = NSTextView(frame: CGRect(origin: .zero, size: frame.size))
    box.isRichText = false; box.allowsUndo = true; box.font = font
    // The app's text-field keyboard policy (Workspace.key, ME-04) applies to FIELD EDITORS only: Cmd-Z / Shift-Cmd-Z undo and redo
    // inside the text, Cmd-A selects all, typing and Space stay in the box. Without this Cmd-Z reached PROJECT undo.
    box.isFieldEditor = true
    box.textColor = NSColor(calibratedRed: CGFloat(line?.color[safeTitle: 0] ?? 1), green: CGFloat(line?.color[safeTitle: 1] ?? 1), blue: CGFloat(line?.color[safeTitle: 2] ?? 1), alpha: 1)
    box.insertionPointColor = .systemYellow
    box.drawsBackground = true; box.backgroundColor = NSColor.black.withAlphaComponent(0.55)
    box.alignment = content.alignment == "left" ? .left : content.alignment == "right" ? .right : .center
    box.isVerticallyResizable = false; box.isHorizontallyResizable = false
    box.textContainerInset = .zero
    box.string = KitTitleViewerEdit.text(content)
    let scroll = NSScrollView(frame: frame)
    scroll.documentView = box; scroll.hasVerticalScroller = false; scroll.drawsBackground = false; scroll.borderType = .noBorder
    box.minSize = frame.size; box.maxSize = CGSize(width: frame.width, height: .greatestFiniteMagnitude)
    box.textContainer?.widthTracksTextView = true
    let delegate = TitleEditDelegate(owner: self)   // also hands the box its OWN undo manager (never the project's)
    box.delegate = delegate
    objc_setAssociatedObject(box, &Self.delegateKey, delegate, .OBJC_ASSOCIATION_RETAIN)
    let pending = KitPendingEdit(); pending.workspace = w
    // Esc reaches Workspace.key first and cancels the live preview; the box then closes and the old text is back.
    pending.onFinish = { [weak self] outcome in
      guard let self, self.titleEdit != nil, !self.titleInternalChange else { return }
      switch outcome { case .committed, .unchanged: return; default: self.endTitleEdit(commit: false) }
    }
    addSubview(scroll)
    titleEdit = TitleEdit(id: id, original: box.string, view: box, scroll: scroll, pending: pending, previous: window?.firstResponder)
    window?.makeFirstResponder(box)
    box.selectAll(nil)
    host.motionStatus("Type to change the title. Return keeps it, Esc puts the old text back.")
  }
  private static var delegateKey = 0
  fileprivate func titleTextChanged() {
    guard let edit = titleEdit, let w = host as? Workspace else { return }
    do {
      // Back to the original text: nothing to preview, and the earlier preview must go (Return would commit it).
      guard let op = try KitTitleViewerEdit.operation(project: w.project, id: edit.id, text: edit.view.string) else {
        titleInternalChange = true; edit.pending.clear(); titleInternalChange = false; return
      }
      if !edit.pending.preview(id: edit.id, op) { w.kitStatus("Another edit is in progress; finish it before typing here.") }
    } catch {
      // Invalid text (too many lines, too long): drop the earlier valid preview too; Return commits only what is typed NOW.
      titleInternalChange = true; edit.pending.clear(); titleInternalChange = false
      w.kitStatus(KitInspectorText.plain(error))
    }
  }
  private var titleInternalChange = false
  fileprivate func titleKeyCommand(_ selector: Selector) -> Bool {
    guard titleEdit != nil else { return false }
    if selector == #selector(NSResponder.insertNewline(_:)) { endTitleEdit(commit: true); return true }
    if selector == #selector(NSResponder.cancelOperation(_:)) { endTitleEdit(commit: false); return true }
    return false
  }
  fileprivate func titleLostFocus() { if titleEdit != nil { endTitleEdit(commit: true) } }
  /// Commit (ONE undo step, or nothing when the text did not change) or put the old text back, then close the box.
  func endTitleEdit(commit: Bool) {
    guard let edit = titleEdit else { return }
    titleEdit = nil   // first, so the focus change below cannot re-enter
    if commit {
      // Validate the text as it is NOW: the original text or an invalid text cancels (no undo step, no leftover preview).
      let final = (host as? Workspace).flatMap { KitTitleViewerEdit.settleOperation(project: $0.project, id: edit.id, text: edit.view.string) }
      edit.pending.settle(final)
    } else {
      edit.pending.cancel()
    }
    edit.view.delegate = nil
    edit.scroll.removeFromSuperview()
    if window?.firstResponder === edit.view || window?.firstResponder == nil || (window?.firstResponder as? NSView)?.isDescendant(of: self) == true {
      let usable = (edit.previous as? NSView)?.window === window ? edit.previous : nil
      window?.makeFirstResponder(usable)
    }
    updateTarget()
    needsDisplay = true
  }
  /// Save / Save As / save-before-open / Quit: finish what is being typed first, so cancelling previews cannot lose it.
  func settleTitleEdit() { if titleEdit != nil { endTitleEdit(commit: true) } }

  // MARK: - The focus target

  /// A small target at the focus point of the one selected clip (white ring and cross, dark outline).
  private var waitingForReceipt: Bool {
    guard let host, let item = selectedPicture(), controlDrag == nil, pick == nil,
      controls != .off || (focusTargetAllowed && item.focus != nil) else { return false }
    return !MotionPickAcceptance.accepts(context: viewerContext, project: host.motionProject,
      item: item.id, playhead: host.motionPlayhead, sequencePath: host.motionSequencePath, allowed: true)
  }
  private func updateTarget(retryReceipt: Bool = true, invalidate: Bool = true) {
    watchReceipts()
    if selectedPicture() == nil || (!focusTargetAllowed && controls == .off) {
      retainedContext = nil; retainedItem = nil
    }
    if retryReceipt {
      receiptRetry.cancel()
      if waitingForReceipt {
        receiptRetry.start { [weak self] in
          guard let self else { return false }
          self.updateTarget(retryReceipt: false)
          return self.waitingForReceipt
        }
      }
    }
    CATransaction.begin(); CATransaction.setDisableActions(true)
    defer { CATransaction.commit(); if invalidate { needsDisplay = true } }
    guard let path = targetPath() else {
      targetLayer.path = nil; targetOutline.path = nil
      return
    }
    targetLayer.path = path; targetOutline.path = path
  }
  private func targetPath() -> CGPath? {
    guard let host, focusTargetAllowed || pick != nil else { return nil }
    let project = host.motionProject
    guard let seq = try? Editor.current(project) else { return nil }
    let pictures = host.motionSelection.filter { id in MotionModel.find(id, in: seq).map { MotionModel.isPicture($0, in: project) } ?? false }
    guard pictures.count == 1, let id = pictures.first, selectedPicture()?.id == id, let item = MotionModel.find(id, in: seq), let focus = item.focus,
      let time = displayTime(for: id),
      let tau = MotionTime.contentTime(of: id, at: time, in: seq)
    else { return nil }
    let canvas = MotionModel.canvas(project.settings), rect = host.viewerPictureRect
    guard rect.width > 0, rect.height > 0 else { return nil }
    let c = MotionViewerGeometry.canvasPoint(of: focus, transform: MoveRows.shown(item, project: project, at: tau), picture: MotionModel.fittedPicture(item, in: project), canvas: canvas)
    guard c.x >= 0, c.x <= canvas.width, c.y >= 0, c.y <= canvas.height,
      let p = overlayPoint(fromViewer: MotionViewerGeometry.viewPoint(canvas: c, pictureRect: rect, canvas: canvas))
    else { return nil }
    let path = CGMutablePath()
    path.addEllipse(in: CGRect(x: p.x - 7, y: p.y - 7, width: 14, height: 14))
    for (a, b) in [((-12.0, 0.0), (-4.0, 0.0)), ((4.0, 0.0), (12.0, 0.0)), ((0.0, -12.0), (0.0, -4.0)), ((0.0, 4.0), (0.0, 12.0))] {
      path.move(to: CGPoint(x: p.x + a.0, y: p.y + a.1)); path.addLine(to: CGPoint(x: p.x + b.0, y: p.y + b.1))
    }
    return path
  }
  // MARK: - Night B controls (read-only context/snapping downcasts; writes only through MotionHost)
  private var viewerContext: ViewerRenderContext? {
    (host as? CommandViewerContextProviding)?.commandViewerContext
  }
  private struct ControlDrag {
    let session: MotionEditSession, item: UUID, geometry: MotionControlGeometry
    let handle: MotionControlHandle, start: CGPoint, crop: Bool, playhead: Time
  }
  private var controlDrag: ControlDrag?
  private func selectedPicture() -> TimelineItem? {
    guard let host, let seq = try? Editor.current(host.motionProject) else { return nil }
    let pictures = host.motionSelection.compactMap { MotionModel.find($0, in: seq) }.filter {
      MotionModel.isPicture($0, in: host.motionProject)
    }
    guard pictures.count == 1, let item = pictures.first,
      MotionTime.contentTime(of: item.id, at: host.motionPlayhead, in: seq) != nil else { return nil }
    return item
  }
  private func controlGeometry(display: Bool = false) -> MotionControlGeometry? {
    guard controls != .off, let host, let item = selectedPicture(), host.viewerPictureRect.width > 0,
      host.viewerPictureRect.height > 0 else { return nil }
    // While dragging, the session owns the preview and its bound frame. Otherwise the displayed
    // receipt must be the committed timeline picture, never browser footage or a stale skim frame.
    if !display && controlDrag == nil && !MotionPickAcceptance.accepts(context: viewerContext, project: host.motionProject,
      item: item.id, playhead: host.motionPlayhead, sequencePath: host.motionSequencePath, allowed: true) { return nil }
    let preview = MotionPreviewStore.shared.state(itemID: item.id)
    // Only controls may bridge. targetPath still uses displayTime's receipt/playback path.
    let time: Time?
    if display {
      time = displayTime(for: item.id) ?? bridgeTime(for: item.id)
      if viewerContext != nil, (host as? Workspace)?.motionSession == nil { previewDrawn = nil }
    } else { time = host.motionPlayhead }
    guard let time, let geometry = previewGeometry(item: item, state: preview, time: time) else { return nil }
    // Clear a settled bridge FIRST; record a newly drawn live preview only AFTER geometry resolves.
    if display, preview != nil { recordPreview() }
    return geometry
  }
  private func previewGeometry(item original: TimelineItem, state: MotionState?, time: Time) -> MotionControlGeometry? {
    guard let host else { return nil }
    var item = original
    if let state { MotionModel.apply(state, to: &item) }
    guard let seq = try? Editor.current(host.motionProject),
      let tau = MotionTime.contentTime(of: item.id, at: time, in: seq) else { return nil }
    let canvas = MotionModel.canvas(host.motionProject.settings), picture = MotionModel.fittedPicture(item, in: host.motionProject)
    let t = MoveRows.shown(item, project: host.motionProject, at: tau, picture: picture)
    guard let a = overlayPoint(fromViewer: host.viewerPictureRect.origin),
      let b = overlayPoint(fromViewer: CGPoint(x: host.viewerPictureRect.maxX, y: host.viewerPictureRect.maxY)) else { return nil }
    return MotionControlGeometry(canvas: canvas, picture: picture,
      rect: CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y), transform: t)
  }
  private func beginControlDrag(_ event: NSEvent) {
    guard let host, let item = selectedPicture(), let geometry = controlGeometry() else {
      host?.motionStatus("Wait for the timeline picture at the playhead before using the controls."); return
    }
    let start = convert(event.locationInWindow, from: nil)
    guard let handle = geometry.hit(start, crop: controls == .crop) else { return }
    guard let session = MotionEditSession.begin(host: host, items: [item.id]) else {
      host.motionStatus("Finish the current drag or dialog first."); return
    }
    window?.makeFirstResponder(self)
    session.onFinish = { [weak self, weak host] outcome in
      if outcome == .unchanged { host?.motionPreviewChanged() }
      self?.controlDrag = nil; self?.refresh()
    }
    controlDrag = ControlDrag(session: session, item: item.id, geometry: geometry,
      handle: handle, start: start, crop: controls == .crop, playhead: host.motionPlayhead)
    needsDisplay = true
  }
  override func mouseDragged(with event: NSEvent) {
    if titleDrag != nil { moveTitleDrag(to: convert(event.locationInWindow, from: nil)); return }
    guard let drag = controlDrag, let host else { return }
    do {
      let op = try drag.geometry.operation(item: drag.item, handle: drag.handle, start: drag.start,
        end: convert(event.locationInWindow, from: nil), crop: drag.crop,
        snapping: (host as? Workspace)?.snapping ?? false,
        project: drag.session.baseline, playhead: drag.playhead)
      _ = try drag.session.preview(op)
      updateTarget()
    } catch { host.motionStatus(Self.plain(error)) }
  }
  override func mouseUp(with event: NSEvent) {
    if titleDrag != nil { endTitleDrag(at: convert(event.locationInWindow, from: nil)); return }
    _ = controlDrag?.session.commit()
  }

  // MARK: - B8b (Chris 10/18): drag a title in the viewer
  // Press on a title's text: it is selected (like FCP). Drag: the title follows the mouse live through KitPreviewStore (a
  // KitEditSession, no undo step), exactly as typing in the inspector previews. Release: ONE "Move Title" undo step that
  // sets Position X/Y through the same KitTitleEdits changes the inspector's fields use. A click with no drag (under 3 pt)
  // and Esc leave the project untouched. Titles are not transforms: this never touches the clip-move controls.
  private struct TitleDrag {
    let id: UUID, start: CGPoint, content: TitleContent, pending: KitPendingEdit
    var moved = false
  }
  private var titleDrag: TitleDrag?
  private func beginTitleDrag(_ id: UUID, _ event: NSEvent) {
    guard let w = host as? Workspace, let content = try? KitTitleEdits.titleContent(project: w.project, id: id),
      let start = canvasPoint(fromOverlay: convert(event.locationInWindow, from: nil)) else { return }
    w.selection = [id]; w.edge = .empty
    w.refreshSelection()
    window?.makeFirstResponder(superview)   // as a plain click on the viewer always did (Space, Esc keep working)
    guard w.mutationsAllowed else { return }
    let pending = KitPendingEdit(); pending.workspace = w
    // Esc (Workspace.key cancels the live preview) or an outside change ends the move FOR GOOD: the drag is disarmed, so more
    // mouse movement cannot start a new preview and the release commits nothing (Sol read 10/19).
    pending.onFinish = { [weak self] outcome in
      if outcome != .committed && outcome != .unchanged { self?.titleDrag = nil }
    }
    titleDrag = TitleDrag(id: id, start: start, content: content, pending: pending)
  }
  /// The edit for the title moved by the drag from its press to `p` (overlay coordinates): Position X/Y in px from the centre,
  /// +Y up, kept inside what the inspector accepts (two picture sizes either way). nil = no change.
  private func titleMove(_ drag: TitleDrag, to p: CGPoint) -> EditOperation? {
    guard let w = host as? Workspace, let c = canvasPoint(fromOverlay: p) else { return nil }
    let width = Double(w.project.settings.width), height = Double(w.project.settings.height)
    let x = min(2 * width, max(-2 * width, drag.content.position[0] * width + Double(c.x - drag.start.x)))
    let y = min(2 * height, max(-2 * height, drag.content.position[1] * height + Double(c.y - drag.start.y)))
    do {
      var next = try KitTitleEdits.content(drag.content, applying: .positionX(String(format: "%.3f", x)), width: Int(width), height: Int(height))
      next = try KitTitleEdits.content(next, applying: .positionY(String(format: "%.3f", y)), width: Int(width), height: Int(height))
      guard next != drag.content, let op = try KitEdits.setTitle(drag.id, content: next, project: w.project) else { return nil }
      if case .named(_, let inner) = op { return .named("Move Title", inner) }
      return .named("Move Title", op)
    } catch { w.kitStatus(KitInspectorText.plain(error)); return nil }
  }
  private func moveTitleDrag(to p: CGPoint) {
    guard var drag = titleDrag, let w = host as? Workspace else { return }
    if !drag.moved {
      let origin = MotionViewerGeometry.viewPoint(canvas: drag.start, pictureRect: w.viewerPictureRect, canvas: MotionModel.canvas(w.project.settings))
      guard let o = overlayPoint(fromViewer: origin), hypot(p.x - o.x, p.y - o.y) >= 3 else { return }
      drag.moved = true; titleDrag = drag
    }
    guard let op = titleMove(drag, to: p) else { drag.pending.clear(); return }
    if !drag.pending.preview(id: drag.id, op) { w.kitStatus("Another edit is in progress; finish it before moving the title.") }
    if titleDrag == nil { drag.pending.cancel() }   // the old preview went stale inside that call: the move ended, drop the new one
  }
  /// Release (`p` = the mouse-up point): commit ONE step from the END point, never from the last preview. nil = Esc / cancel.
  private func endTitleDrag(at p: CGPoint?) {
    guard let drag = titleDrag else { return }
    titleDrag = nil
    if let p, drag.moved { drag.pending.settle(titleMove(drag, to: p)) } else { drag.pending.cancel() }
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      if titleEdit != nil { endTitleEdit(commit: true) }
      controlDrag?.session.cancel(); endPick(message: nil); endTitleDrag(at: nil)
      receiptRetry.cancel(); drawnControls = nil; previewDrawn = nil
      receiptWatch?.cancel(); receiptWatch = nil; retainedContext = nil
    }
  }
  override func draw(_ dirtyRect: NSRect) {
    // A receipt can arrive after invalidation but before AppKit paints. Sample it once
    // on this main-thread turn for BOTH target layers and the outline, without recursively
    // invalidating this draw. Retained geometry never becomes an interaction receipt.
    updateTarget(retryReceipt: false, invalidate: false)
    guard let geometry = controlGeometry(display: true) else { drawnControls = nil; traceControls(nil); return }
    drawnControls = geometry
    let corners = geometry.corners, handles = geometry.handles
    let path = NSBezierPath()
    path.move(to: corners[0]); for p in corners.dropFirst() { path.line(to: p) }; path.close()
    NSColor.black.withAlphaComponent(0.65).setStroke(); path.lineWidth = 3; path.stroke()
    NSColor.white.setStroke(); path.lineWidth = 1; path.stroke()
    let active: [MotionControlHandle] = controls == .crop ? [.left, .right, .top, .bottom] :
      [.bottomLeft, .bottomRight, .topRight, .topLeft, .left, .right, .top, .bottom, .rotation]
    if controls == .transform, let top = handles[.top], let rotation = handles[.rotation] {
      let arm = NSBezierPath(); arm.move(to: top); arm.line(to: rotation); arm.stroke()
    }
    for handle in active {
      guard let p = handles[handle] else { continue }
      let box = CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)
      let shape = handle == .rotation ? NSBezierPath(ovalIn: box) : NSBezierPath(rect: box)
      NSColor.black.setStroke(); shape.lineWidth = 3; shape.stroke()
      (controls == .crop ? NSColor.systemYellow : NSColor.white).setFill(); shape.fill()
    }
    traceControls(geometry)
  }
  // Hidden grabs inspect the exact geometry used by draw(), and the actual target layer.
  // SELFTEST HOOK: MotionSelfTest
  func reviewPaintedGeometry() -> (corners: [CGPoint], focus: CGPoint?) {
    let box = targetLayer.path?.boundingBoxOfPath
    return (drawnControls?.corners ?? [], box.map { CGPoint(x: $0.midX, y: $0.midY) })
  }
  private func traceControls(_ geometry: MotionControlGeometry?) {
    guard ProcessInfo.processInfo.environment["EDITBETTER_NAV_TRACE"] == "1",
      let root = (host as? Workspace)?.root else { return }
    func point(_ p: CGPoint) -> [CGFloat] { let q = convert(p, to: root); return [q.x, q.y] }
    let values: [String: Any] = ["view": "controls", "mode": controls == .off ? "off" : controls == .crop ? "crop" : "transform",
      "item": selectedPicture()?.id.uuidString ?? "", "corners": geometry?.corners.map(point) ?? [],
      "control_handles": geometry?.handles.map { ["handle": $0.key.rawValue, "point": point($0.value)] as [String: Any] } ?? []]
    if let data = try? JSONSerialization.data(withJSONObject: values, options: .sortedKeys) {
      print("MOTION GEOMETRY " + String(decoding: data, as: UTF8.self)); fflush(nil)
    }
  }

}

// MARK: - VZOOM fix round 2: a zoom or pan re-derives the picture-rect state in the same turn
extension TransformOverlay: ViewerPictureFollower {
  /// Called by ViewerView.refreshPictureConsumers on every zoom and pan, before any later event. The controls' hit targets
  /// (`drawnControls`, otherwise refreshed only by draw) are recomputed with draw's own geometry from the new picture rect,
  /// and an open title box moves (and re-sizes its type) onto the title's new place. Nothing is painted or rendered here.
  func pictureRectChanged() {
    if drawnControls != nil { drawnControls = controlGeometry(display: true) }
    if let edit = titleEdit, let host, let seq = try? Editor.current(host.motionProject),
      let item = MotionModel.find(edit.id, in: seq), case .title(let content) = item.content, let frame = titleFrame(content) {
      edit.scroll.frame = frame
      edit.view.minSize = frame.size
      edit.view.maxSize = CGSize(width: frame.width, height: .greatestFiniteMagnitude)
      edit.view.setFrameSize(NSSize(width: frame.width, height: max(frame.height, edit.view.frame.height)))
      let size = titlePointSize(content, host: host)
      if let font = edit.view.font, font.pointSize != size { edit.view.font = NSFont(descriptor: font.fontDescriptor, size: size) ?? font }
    }
    updateTarget(retryReceipt: false)
  }
  /// Self-tests only: the open title box's frame in this overlay (nil when no box is open).
  var titleBoxFrameForProof: CGRect? { titleEdit?.scroll.frame }
}

/// Return, Esc and focus loss for the viewer title box.
@MainActor private final class TitleEditDelegate: NSObject, NSTextViewDelegate {
  weak var owner: TransformOverlay?
  init(owner: TransformOverlay) { self.owner = owner }
  func textDidChange(_ notification: Notification) { owner?.titleTextChanged() }
  func textDidEndEditing(_ notification: Notification) { owner?.titleLostFocus() }
  func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool { owner?.titleKeyCommand(commandSelector) ?? false }
  /// The box's own undo stack: typing undo/redo stays inside the text and never touches the project's history.
  let undo = UndoManager()
  func undoManager(for view: NSTextView) -> UndoManager? { undo }
}
private extension Array where Element == Double {
  subscript(safeTitle index: Int) -> Double? { indices.contains(index) ? self[index] : nil }
}
