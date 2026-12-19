import AppKit
import EditBetterCore

extension Notification.Name {
  /// WO-05: posted after the timeline's zoom, scroll or layout refresh (the Video Animation strip follows it).
  static let editBetterTimelineViewportChanged = Notification.Name("EditBetterTimelineViewportChanged")
}
@MainActor final class TimelineView: NSView {
  override var isFlipped: Bool { true }
  weak var workspace: Workspace?
  var lutIssues:[LUTIssue]=[] { didSet { needsDisplay=true } }
  private let painter = TimelinePainter()
  private var raster: CGImage?, rasterRect = CGRect.zero, renderGeneration: UInt64 = 0
  private var renderState = TimelineRenderState(), overlayDamage = TimelineOverlayDamage()
  private var renderTask: Task<Void, Never>?
  var hasRaster: Bool { raster != nil }
  var geometry: TimelineLayout?
  /// WO-05 (hook M6 input): the layout this view last drew.
  var layoutSnapshot: TimelineLayout? { geometry }
  var marquee: CGRect?, dragPreview: CGRect?
  private var movingPicture: TimelineDragPicture?, pictureTask: Task<Void, Never>?,
    feedback: TimelineDropFeedback?
  private var trimFeedback: TrimFeedback?
  private var volumeDrag: (VolumeGeometry, Double)?
  private var volumeDragTargets = Set<UUID>()
  /// WO-06 lane 3: an audio fade handle or a transition edge being dragged. Audio and transition edits are
  /// commit-only (KP-01): while dragging, only this view's drawing previews; release commits ONE step via the session.
  private enum KitGesture {
    case fade(id: UUID, head: Bool, start: Fade?, duration: Time)
    case transition(id: UUID, leading: Bool)
    /// AF-04: one volume key (vertical = dB, horizontal = frames).
    case volumeKey(id: UUID, index: Int)
    /// AF-04: the keyed line between two keys (moves both) or past the end keys (moves that one).
    case volumeLine(id: UUID, startX: CGFloat)
    /// AF-04: Option pressed on the line. A click adds a key; a drag becomes a line drag (keyed) or the static volume drag.
    case keyPress(id: UUID)
  }
  /// AF-04: the selected volume key, remembered by its stored time so an edit that shifts indices never retargets Delete.
  private var selectedKey: (id: UUID, content: Time)?
  /// 9.3: where a browser drop would land (an edit's x, or a title's drop time x) while the pointer is over the timeline.
  private var kitDropMark: (x: CGFloat, minY: CGFloat, maxY: CGFloat)?
  private var kitGesture: KitGesture?, kitSession: KitEditSession?, kitPreview: KitTimelinePreview?
  private var kitReadout: (CGPoint, String, Bool)?
  /// WO10-P2: a Hold end being dragged (clip, Hold piece, press x, the Hold's frames at the press) and its live length readout.
  private var holdDrag: (id: UUID, piece: Int, startX: CGFloat, frames: Int64)?
  private var holdReadout: (CGPoint, String)?
  /// WO10-P2: the unretimed clip whose Normal (100%) bar shows while Custom Speed is open on it (RetimePopoverController).
  var retimeForced: UUID? { didSet { if oldValue != retimeForced { needsDisplay = true } } }
  /// SELFTEST read (WO10P2SelfTest RC-C4): the live Hold length readout while a Hold end is dragged.
  var holdReadoutText: String? { holdReadout?.1 }
  private var reserveOrigin: CGPoint?, gestureOrigin: CGPoint?
  var gestureActive: Bool { startPoint != nil || trimFeedback != nil || volumeDrag != nil || kitGesture != nil || holdDrag != nil }
  var gestureClean: Bool {
    startPoint == nil && dragID == nil && trimFeedback == nil && volumeDrag == nil && kitGesture == nil && kitSession == nil
      && marquee == nil && dragPreview == nil && movingPicture == nil
      && pictureTask == nil && feedback == nil && reserveOrigin == nil && gestureOrigin == nil
      && holdDrag == nil && holdReadout == nil
  }
  private var volumeTooltip: (CGPoint, String)?, volumeTooltipTask: Task<Void, Never>?
  func showVolume(_ value: Double, at point: CGPoint, mixed: Bool = false, expires: Bool = false) {
    volumeTooltipTask?.cancel()
    volumeTooltip = (point, mixed ? "Mixed · " + VolumeGeometry.format(value) : VolumeGeometry.format(value))
    needsDisplay = true
    if expires {
      volumeTooltipTask = Task {
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled else { return }
        volumeTooltip = nil
        needsDisplay = true
      }
    }
  }
  func showVolumeForSelection() {
    guard let w = workspace, let clip = geometry?.clips.first(where: { w.selection.contains($0.id) && !$0.audioTracks.isEmpty }) else { return }
    showVolume(clip.volumeDB, at: CGPoint(x: clip.rect.midX, y: clip.rect.minY), expires: true)
  }
  private func expandDropReserve() {
    guard let w = workspace, !w.expandingDropReserve, let old = geometry,
      let expanded = try? TimelineLayout.make(w.project, zoom: w.zoom,
        size: enclosingScrollView?.contentSize ?? bounds.size, fitted: w.fitMode, expandedReserve: true),
      let plan = TimelineNavigation.reserveExpansion(compact: old, expanded: expanded, visible: visibleRect)
    else { return } // Short pane: stay compact; lane(at:) still permits lifting up.
    reserveOrigin = gestureOrigin ?? visibleRect.origin
    let beforeExpansionOrigin = visibleRect.origin
    w.expandingDropReserve = true
    refresh()
    guard let new = geometry else { return }
    let shift = new.band.minY - old.band.minY
    if let start = startPoint {
      var actual = plan
      actual.shift = shift
      startPoint = actual.rebased(start)
    }
    w.scrollTimeline(plan.origin)
    pictureTask?.cancel()
    pictureTask = nil
    movingPicture = nil
    feedback = nil
    if ProcessInfo.processInfo.environment["EDITBETTER_NAV_TRACE"] == "1" {
      print("DRIVE RESERVE layoutShift=\(shift) actualScrollShift=\(visibleRect.minY - beforeExpansionOrigin.y) startRebased=true")
    }
  }
  private func endGesture() {
    workspace?.finishVolume(commit: false)
    if let session = kitSession, session.isActive { session.cancel() }
    kitSession = nil; kitGesture = nil; kitPreview = nil; kitReadout = nil; kitDropMark = nil
    holdDrag = nil; holdReadout = nil
    if trimFeedback != nil { workspace?.endTrim() }
    trimFeedback = nil
    startPoint = nil
    startHit = .empty
    pendingOpen = false
    dragID = nil
    marquee = nil
    dragPreview = nil
    pictureTask?.cancel()
    pictureTask = nil
    movingPicture = nil
    feedback = nil
    volumeDrag = nil
    volumeDragTargets = []
    volumeTooltip = nil
    volumeTooltipTask?.cancel()
    if let w = workspace, w.expandingDropReserve {
      w.expandingDropReserve = false
      refresh()
      if let origin = reserveOrigin { w.scrollTimeline(origin) }
      w.revealStoryline(reason: "gesture end")
    }
    reserveOrigin = nil
    gestureOrigin = nil
    needsDisplay = true
  }
  override func cancelOperation(_ sender: Any?) {
    workspace?.finishVolume(commit: false)
    endGesture()
  }
  var clickFlash = false
  private var hoverID: UUID?
  private var hoverPoint: CGPoint?, pendingOpen = false
  private var duplicate = false, duplicateSelection: Set<UUID> = []
  private var startPoint: CGPoint?, startHit: TimelineHit = .empty, dragID: UUID?,
    baselineSelection: Set<UUID> = [], tracking: NSTrackingArea?
  override init(frame: NSRect) {
    super.init(frame: frame)
    registerForDraggedTypes([.fileURL, NSPasteboard.PasteboardType("EditBetter.asset"), NSPasteboard.PasteboardType(KitPasteboardPayload.pasteboardType)])
  }
  required init?(coder: NSCoder) { fatalError("Programmatic timeline") }
  override var acceptsFirstResponder: Bool { true }
  func refresh() {
    guard let w = workspace else { return }
    do {
      let size = enclosingScrollView?.contentSize ?? bounds.size
      let g = try w.viewportLayout(size)
      geometry = g
      syncSelectedKey(g)
      if ProcessInfo.processInfo.environment["EDITBETTER_NAV_TRACE"] == "1" {
        let top = convert(CGPoint(x: 0, y: g.band.minY + 5), to: w.root).y
        let center = top + g.clipHeight / 2
        let values: [String: Any] = [
          "storylineTop": top, "storylineCenter": center,
          "clips": g.clips.map { clip -> [String: Any] in
            let band = clip.appearance.regions(clip.rect).waveform
            let geometry = VolumeGeometry(band: band, waveformScale: clip.appearance.waveformScale)
            let grabY = min(clip.rect.maxY - 0.5, geometry.lineY(clip.volumeDB))
            let line = convert(CGPoint(x: clip.rect.midX, y: grabY), to: w.root)
            let lower = convert(CGPoint(x: clip.rect.midX, y: geometry.lineY(-12)), to: w.root)
            let drag = convert(CGPoint(x: clip.rect.midX,
              y: grabY + geometry.dragDelta(to: -12, from: clip.volumeDB)), to: w.root)
            let body = convert(CGPoint(x: clip.rect.midX, y: clip.rect.minY + 6), to: w.root)
            return ["id": clip.id.uuidString, "line": [line.x, line.y], "minus12Line": [lower.x, lower.y], "minus12Drag": [drag.x, drag.y],
              "zeroToMinus12Travel": abs(geometry.lineY(-12) - geometry.lineY(0)),
              "zeroToPlus12Travel": abs(geometry.lineY(12) - geometry.lineY(0)),
              "body": [body.x, body.y], "hasAudio": !clip.audioTracks.isEmpty,
              "visible": visibleRect.contains(CGPoint(x: clip.rect.midX, y: clip.rect.midY))]
          },
          "edits": g.edits.map { convert(CGPoint(x: $0.rect.midX, y: 0), to: w.root).x },
        ]
        if let data = try? JSONSerialization.data(withJSONObject: values, options: .sortedKeys) {
          print("DRIVE GEOMETRY " + String(decoding: data, as: UTF8.self))
          fflush(nil)
        }
      }
      window?.invalidateCursorRects(for: self)
      // Tool commands already reach refresh(). Update a stationary pointer here, outside AppKit's cursor callback.
      flushPointerOverlay()
      // D2: a fade handle hidden because its edge carries a transition explains itself in a tooltip.
      removeAllToolTips()
      if !g.transitions.isEmpty {
        for clip in g.clips { for handle in clip.fadeHandles() where handle.suspended {
          addToolTip(handle.hit, owner: TimelineFadeHandle.suspendedMessage as NSString, userData: nil)
        } }
      }
      if frame.size != g.contentSize { setFrameSize(g.contentSize) }
      invalidate(.layout)
      w.root.ruler.needsDisplay = true
      w.warmCaches()
      NotificationCenter.default.post(name: .editBetterTimelineViewportChanged, object: self)
    } catch { w.notice(error) }
  }
  func receive(_ event: TimelineChange) {
    if event == .transport { overlayChanged() } else { invalidate(event) }
  }
  func overlayChanged() {
    _ = renderState.update(.transport, visible: visibleRect, content: frame.size)
    guard let w = workspace, let g = geometry else { return }
    w.root.ruler.needsDisplay = true
    let dirty = overlayDamage.changed(
      g, visible: visibleRect, playhead: w.playhead, skimmer: w.skimmer, range: w.timelineRange)
    if !dirty.isNull { setNeedsDisplay(dirty) }
  }
  func scrollChanged() {
    window?.invalidateCursorRects(for: self)
    invalidate(.scroll)
    NotificationCenter.default.post(name: .editBetterTimelineViewportChanged, object: self)
  }
  func invalidate(_ change: TimelineChange = .selection) {
    guard let w = workspace, let g = geometry else { return }
    let decision = renderState.update(change, visible: visibleRect, content: g.contentSize)
    guard decision.raster else {
      needsDisplay = true
      return
    }
    renderGeneration &+= 1
    let generation = renderGeneration
    let rect = decision.rect
    let scale = max(1, convertToBacking(CGRect(x: 0, y: 0, width: 1, height: 1)).width)
    let previews = w.previews
    let selection = w.selection
    let edge = w.edge
    let painter = painter
    renderTask?.cancel()
    renderTask = Task {
      let worker = Task.detached(priority: .userInitiated) {
        TimelineRaster.image(
          g, visible: rect, scale: scale, previews: previews,
          selection: selection, edit: edge, painter: painter, staticContent: true)
      }
      let image = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }
      guard !Task.isCancelled, generation == renderGeneration else { return }
      raster = image
      rasterRect = rect
      renderState.completed(rect)
      needsDisplay = true
    }
  }
  func renderSnapshot() async {
    invalidate()
    await renderTask?.value
  }
  private var loggedContext = false
  override func draw(_ dirtyRect: NSRect) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    if !loggedContext {
      print("LIVE CTM timeline \(context.ctm) textMatrix=\(context.textMatrix)")
      loggedContext = true
    }
    context.clip(to: dirtyRect)
    if let w = workspace, let g = geometry {
      painter.drawViewport(
        g, in: context, visible: visibleRect, raster: raster, rasterRect: rasterRect,
        playhead: w.playhead, skimmer: w.skimmer, range: w.timelineRange, dirty: dirtyRect,
        flipped: isFlipped, proxyProgress: w.proxyProgress, flash: clickFlash, edit: w.edge, kit: kitPreview)
      if let sequence = try? Editor.current(w.project) {
        context.saveGState()
        let clips = Dictionary(uniqueKeysWithValues: g.clips.map { ($0.id, $0) })
        for i in sequence.items.indices where ThroughEdit.isThroughEdit(in: sequence, at: i) {
          guard let clip = clips[sequence.items[i].id], clip.rect.intersects(visibleRect) else { continue }
          // Cover the ordinary boundary, then show the recoverable cut as a dotted seam.
          let x = clip.rect.maxX
          context.setStrokeColor(Night.hairlineStrong)
          context.setLineWidth(4)
          context.move(to: CGPoint(x: x, y: clip.rect.minY + 2))
          context.addLine(to: CGPoint(x: x, y: clip.rect.maxY - 2))
          context.strokePath()
          context.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
          context.setLineWidth(1)
          context.setLineDash(phase: 0, lengths: [2, 3])
          context.move(to: CGPoint(x: x, y: clip.rect.minY + 2))
          context.addLine(to: CGPoint(x: x, y: clip.rect.maxY - 2))
          context.strokePath()
          context.setLineDash(phase: 0, lengths: [])
        }
        context.restoreGState()
      }
    }
    if let g=geometry {
      for issue in lutIssues {
        guard let clip=g.clips.first(where:{$0.id == issue.itemID}),clip.rect.intersects(visibleRect) else { continue }
        let rect=ClipLabel.visible(CGRect(x:clip.rect.minX,y:clip.rect.minY+24,width:clip.rect.width,height:18),viewport:visibleRect)
        context.saveGState();context.clip(to:clip.rect)
        context.setFillColor(NSColor.systemRed.cgColor);context.fill(rect)
        painter.text(issue.badge,in:rect,context:context,flipped:isFlipped)
        context.restoreGState()
      }
    }
    if let id = hoverID, let rect = geometry?.clips.first(where: { $0.id == id })?.rect,
      workspace?.selection.contains(id) != true
    {
      context.setStrokeColor(Night.blueLight)
      context.setLineWidth(1)
      context.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
    }
    // Lightweight, transient drag feedback only; clip/text/preview rendering is off-main.
    if let marquee {
      context.setFillColor(Night.blue.copy(alpha:0.16)!)
      context.fill(marquee)
      context.setStrokeColor(Night.blueLight)
      context.stroke(marquee)
    }
    if let picture = movingPicture, let preview = dragPreview, startPoint != nil,
      let clip = geometry?.clips.first(where: { $0.id == dragID })
    {
      let delta = CGPoint(x: preview.minX - clip.rect.minX, y: preview.minY - clip.rect.minY)
      if !duplicate {
        context.setFillColor(Night.ground.copy(alpha:0.80)!)
        for rect in picture.sourceRects { context.fill(rect) }
      }
      let target = picture.destination(delta)
      context.saveGState()
      context.setAlpha(1)
      context.setShadow(
        offset: CGSize(width: 0, height: 3), blur: 7, color: CGColor(gray: 0, alpha: 0.6))
      context.translateBy(x: target.minX, y: target.maxY)
      context.scaleBy(x: 1, y: -1)
      context.draw(picture.image, in: CGRect(origin: .zero, size: target.size))
      context.restoreGState()
      context.setStrokeColor(Night.gold)
      context.setLineWidth(2)
      context.stroke(preview)
      if let w = workspace, let g = geometry, let c = g.clips.first(where: { $0.id == dragID }) {
        let shifted = (try? g.time(at: preview.minX)) ?? c.start
        let offset = (try? shifted - c.start) ?? .zero
        let magnitude = (try? max(offset, .zero - offset)) ?? .zero
        let label =
          (offset < .zero ? "−" : "+")
          + Timecode.format(magnitude, rate: w.project.settings.frameRate)
        let pill = CGRect(x: preview.midX - 62, y: preview.minY - 27, width: 124, height: 22)
        context.setFillColor(Night.ground.copy(alpha:0.95)!)
        context.fill(pill)
        painter.text(label, in: pill, context: context, flipped: isFlipped)
      }
      if let x = feedback?.insertionX, let g = geometry {
        context.setStrokeColor(Night.gold)
        context.setLineWidth(3)
        context.move(to: CGPoint(x: x, y: g.band.minY))
        context.addLine(to: CGPoint(x: x, y: g.band.maxY))
        context.strokePath()
      }
    }
    if let mark = kitDropMark {
      context.setStrokeColor(Night.gold)
      context.setLineWidth(3)
      context.move(to: CGPoint(x: mark.x, y: mark.minY)); context.addLine(to: CGPoint(x: mark.x, y: mark.maxY))
      context.strokePath()
    }
    if let (point, text, limited) = kitReadout {
      let pill = CGRect(x: min(visibleRect.maxX - 330, max(visibleRect.minX, point.x - 150)),
        y: max(visibleRect.minY, point.y - 40), width: 320, height: 24)
      context.setFillColor(Night.ground.copy(alpha:0.96)!)
      context.fill(pill)
      if limited { context.setStrokeColor(NSColor.systemRed.cgColor); context.setLineWidth(2); context.stroke(pill) }
      painter.text(text, in: pill, context: context, flipped: isFlipped)
    }
    if let (point, text) = volumeTooltip {
      let pill = CGRect(x: min(visibleRect.maxX - 130, max(visibleRect.minX, point.x + 14)),
        y: max(visibleRect.minY, min(visibleRect.maxY - 24, point.y - 30)), width: 124, height: 24)
      context.setFillColor(Night.ground.copy(alpha:0.96)!)
      context.fill(pill)
      painter.text(text, in: pill, context: context, flipped: isFlipped)
    }
    if let feedback = trimFeedback, let w = workspace, let g = geometry, let preview = dragPreview {
      let x = g.x(feedback.target)
      context.setStrokeColor(feedback.limited ? NSColor.systemRed.cgColor : Night.gold)
      context.setLineWidth(3)
      let direction: CGFloat = {
        if case .leftEdge = startHit { return 1 }
        return -1
      }()
      context.move(to: CGPoint(x: x + direction * 8, y: preview.minY))
      context.addLine(to: CGPoint(x: x, y: preview.minY))
      context.addLine(to: CGPoint(x: x, y: preview.maxY))
      context.addLine(to: CGPoint(x: x + direction * 8, y: preview.maxY))
      context.strokePath()
      let pill = CGRect(
        x: min(visibleRect.maxX - 260, max(visibleRect.minX, x - 125)),
        y: max(visibleRect.minY, preview.minY - 28), width: 250, height: 24)
      context.setFillColor(Night.ground.copy(alpha:0.96)!)
      context.fill(pill)
      painter.text(
        feedback.readout(rate: w.project.settings.frameRate), in: pill, context: context,
        flipped: isFlipped)
    }
    if let id = retimeForced, let g = geometry, let clip = g.clips.first(where: { $0.id == id }), clip.retime == nil {
      painter.drawRetimeBar(clip, layout: g, in: context, forced: true)
    }
    if let (point, text) = holdReadout {
      let pill = CGRect(x: min(visibleRect.maxX - 130, max(visibleRect.minX, point.x - 62)),
        y: max(visibleRect.minY, point.y - 40), width: 124, height: 24)
      context.setFillColor(Night.ground.copy(alpha:0.96)!)
      context.fill(pill)
      painter.text(text, in: pill, context: context, flipped: isFlipped)
    }
    if let preview = dragPreview {
      context.setStrokeColor(NSColor.white.withAlphaComponent(0.7).cgColor)
      context.setLineWidth(2)
      context.stroke(preview)
    }
  }
  override func resetCursorRects() {
    guard let g = geometry, let w = workspace else { return }
    if w.tool == .blade {
      addCursorRect(visibleRect, cursor: TrimCursor.blade)
      return
    }
    for clip in g.clips where clip.rect.width >= 24 {
      let zone = clip.rect.width <= 36 ? clip.rect.width / 3 : 12
      for (rect, cursor) in [
        (
          CGRect(x: clip.rect.minX, y: clip.rect.minY, width: zone, height: clip.rect.height),
          TrimCursor.left
        ),
        (
          CGRect(
            x: clip.rect.maxX - zone, y: clip.rect.minY, width: zone, height: clip.rect.height),
          TrimCursor.right
        ),
      ] {
        let visible = rect.intersection(visibleRect)
        if !visible.isNull { addCursorRect(visible, cursor: cursor) }
      }
    }
    for clip in g.clips where clip.retime != nil {
      for segment in RetimeBar.segments(clip, layout: g) {
        guard let handle = segment.handle else { continue }
        let rect = handle.insetBy(dx: -3, dy: 0).intersection(visibleRect)
        if !rect.isNull { addCursorRect(rect, cursor: .resizeLeftRight) }
      }
    }
    if w.tool == .trim {
      for edit in g.edits {
        let rect = CGRect(
          x: edit.rect.midX - 4, y: edit.rect.minY, width: 8, height: edit.rect.height
        ).intersection(visibleRect)
        if !rect.isNull { addCursorRect(rect, cursor: TrimCursor.roll) }
      }
    }
  }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    tracking = NSTrackingArea(
      rect: .zero,
      options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
      owner: self, userInfo: nil)
    addTrackingArea(tracking!)
  }
  private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }
  private func id(_ hit: TimelineHit) -> UUID? {
    switch hit {
    case .volumeLine(let id), .item(let id), .leftEdge(let id), .rightEdge(let id): return id
    case .editPoint(let id, _): return id
    case .fadeHandle(let id, _, _), .volumeKey(let id, _): return id
    case .transition, .transitionEdge, .empty: return nil
    }
  }
  override func mouseDown(with event: NSEvent) {
    guard let w = workspace else { return }
    w.seamClick = nil
    // WO-08 C7 (LP-11): a click in the timeline takes the keyboard (out of Claude's input) even when edits are refused.
    window?.makeFirstResponder(self)
    guard w.mutationsAllowed, let g = geometry else { return }
    let p = point(event)
    // WO10-P2: the retime bar above a retimed clip: its ▾ menu, or a Hold's end handle (drag = the Hold's length).
    if let bar = RetimeBar.hit(p, layout: g, forced: retimeForced) {
      if bar.handle, let piece = bar.clip.retime?.pieces[bar.segment.piece] {
        startPoint = p
        let frames = TimelineAccess.frames(piece.duration, rate: g.rate)
        holdDrag = (bar.clip.id, bar.segment.piece, p.x, frames)
        holdReadout = (p, holdText(frames, rate: g.rate))
        needsDisplay = true
      } else {
        w.retimeBarClicked(bar.clip.id, segment: bar.segment)
      }
      return
    }
    clickFlash = true
    Task {
      try? await Task.sleep(for: .milliseconds(120))
      clickFlash = false
      needsDisplay = true
      workspace?.root.ruler.needsDisplay = true
    }
    startPoint = p
    gestureOrigin = visibleRect.origin
    // Option is fine volume stepping on the line; it remains duplicate on the body.
    // Option on the line, a key, a fade handle or a transition is a kit gesture, never a clip duplicate.
    duplicate = event.modifierFlags.contains(.option)
      && { let h = g.hit(p, tool: w.tool); if case .volumeLine = h { return false }; return !isKitHit(h) }()
    baselineSelection = w.selection
    dragPreview = nil
    movingPicture = nil
    feedback = nil
    pictureTask?.cancel()
    let click: TimelineClick
    do {
      click = try TimelineClick.plan(
        layout: g, point: p, selection: w.selection,
        command: event.modifierFlags.contains(.command), snapping: w.snapping, playhead: w.playhead,
        tool: w.tool, duplicate: duplicate, selectedEdge: w.edge)
      if case .volumeLine = click.hit {} else if isKitHit(click.hit) {} else if SeekPolicy.clickSeek(count: event.clickCount, time: click.time, playhead: w.playhead) {
        w.setPlayhead(click.time)
      }
    } catch {
      w.notice(error)
      startPoint = nil
      return
    }
    // Chris 12/12: while Match Color waits for its reference, a click on a clip IS the pick (selection untouched).
    if case .reference? = w.faceArmedPick, let picked = id(click.hit), !isKitHit(click.hit),
      w.root.viewer.faceOverlay.pickReference(item: picked, timeline: click.time)
    {
      startPoint = nil
      return
    }
    if beginKitGesture(click.hit, at: p, layout: g, workspace: w, option: event.modifierFlags.contains(.option)) { return }
    if event.modifierFlags.contains(.shift) { w.selection.formUnion(click.selection) }
    let openTarget: UUID? = {
      if case .volumeLine = click.hit { return nil }
      return TimelineClick.compoundOpenTarget(layout: g, point: p, count: event.clickCount)
    }()
    let hit = openTarget.map { TimelineHit.item($0) } ?? click.hit
    startHit = hit
    dragID = id(hit)
    if let id = dragID {
      pendingOpen = openTarget != nil
      if w.tool == .blade && !duplicate {
        do {
          w.setPlayhead(try g.time(at: p.x))
          w.apply(.blade(at: w.playhead, selection: [id]))
        } catch { w.notice(error) }
        startPoint = nil
        return
      }
      w.selection =
        event.modifierFlags.contains(.shift)
        ? baselineSelection.union(click.selection) : (openTarget.map { [$0] } ?? click.selection)
      if case .editPoint = hit {
        w.edge = hit
      } else if case .leftEdge = hit {
        w.edge = hit
      } else if case .rightEdge = hit {
        w.edge = hit
      } else {
        w.edge = .empty
      }
      if event.modifierFlags.contains(.command) { w.edge = .empty }
      if !duplicate, event.clickCount == 1, (w.tool == .select || w.tool == .trim) {
        w.seamClick = g.throughSeam(at: p)
      }
      duplicateSelection = w.selection
      w.refreshSelection()
      if case .volumeLine = hit, let clip = g.clips.first(where: { $0.id == id }) {
        w.edge = .empty
        if event.clickCount == 2 {
          if let seq = try? Editor.current(w.project) {
            w.apply(.batch(AudioVolume.targets(in: seq, selection: [id]).map { .volume([$0.0], byDB: -$0.1) }))
          }
          showVolume(0, at: p, expires: true)
          startPoint = nil
          return
        }
        guard beginStaticVolumeDrag(id: id, clip: clip, at: p, workspace: w) else { endGesture(); return }
      }
      if case .selection = click.intent, openTarget == nil {
        startPoint = nil
        dragID = nil
      }
    } else {
      w.selection =
        event.modifierFlags.contains(.shift)
        ? baselineSelection.union(click.selection) : click.selection
      // Chris 12/12: the click itself keeps the selection; a drawn box replaces it (adds with Shift or Command).
      baselineSelection =
        event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.command) ? click.selection : []
      w.edge = .empty
      marquee = CGRect(origin: p, size: .zero)
      w.refreshSelection()
    }
  }
  /// The static (unkeyed) volume-line drag: today's behaviour, shared by a plain press and an Option press that turned into a drag.
  private func beginStaticVolumeDrag(id: UUID, clip: TimelineClipRect, at p: CGPoint, workspace w: Workspace) -> Bool {
    let chosen = w.selection.contains(id) ? w.selection : [id]
    guard let seq = try? Editor.current(w.project),
      !AudioVolume.targets(in: seq, selection: chosen).isEmpty,
      w.beginVolume(chosen) else { return false }
    w.selection = chosen
    volumeDragTargets = chosen
    volumeDrag = (VolumeGeometry(band: clip.appearance.regions(clip.rect).waveform,
      waveformScale: clip.appearance.waveformScale), clip.volumeDB)
    let targets = AudioVolume.targets(in: seq, selection: volumeDragTargets)
    showVolume(clip.volumeDB, at: p, mixed: Set(targets.map { $0.1 }).count > 1)
    return true
  }
  /// The Hold end drag's frames: whole frames only (sub-frame motion is ignored), at least 1.
  private func holdFrames(_ drag: (id: UUID, piece: Int, startX: CGFloat, frames: Int64), x: CGFloat, zoom: CGFloat) -> Int64 {
    max(1, drag.frames + Int64(((x - drag.startX) / zoom).rounded()))
  }
  private func holdText(_ frames: Int64, rate: FrameRate) -> String {
    "Hold " + ((try? rate.time(frames)).map { Timecode.format($0, rate: rate) } ?? "")
  }
  override func mouseDragged(with event: NSEvent) {
    if let drag = holdDrag, let g = geometry {
      let p = point(event)
      holdReadout = (p, holdText(holdFrames(drag, x: p.x, zoom: g.zoom), rate: g.rate))
      needsDisplay = true
      return
    }
    guard let w = workspace, var g = geometry, var start = startPoint else { return }
    var p = point(event)
    if let gesture = kitGesture {
      if case .keyPress(let id) = gesture {
        // Option pressed on the line: under 3 points it is still a click (a key on release); beyond, it is a drag.
        guard hypot(p.x - start.x, p.y - start.y) > 2 else { return }
        guard let clip = g.clips.first(where: { $0.id == id }) else { return }
        if clip.volumeKeys?.isEmpty == false {
          if let session = KitEditSession.begin(host: w, items: [id]) {
            session.onFinish = { [weak self] _ in self?.kitSessionFinished() }
            kitSession = session
            kitGesture = .volumeLine(id: id, startX: start.x)
            dragKit(.volumeLine(id: id, startX: start.x), from: start, to: p, layout: g, workspace: w, option: true, shift: event.modifierFlags.contains(.shift))
          } else { endGesture() }
          return
        }
        kitGesture = nil
        guard beginStaticVolumeDrag(id: id, clip: clip, at: start, workspace: w) else { endGesture(); return }
      } else {
        dragKit(gesture, from: start, to: p, layout: g, workspace: w, option: event.modifierFlags.contains(.option), shift: event.modifierFlags.contains(.shift))
        return
      }
    }
    if let (geometry, baseline) = volumeDrag {
      let value = geometry.dragged(from: baseline, deltaY: p.y - start.y,
        whole: event.modifierFlags.contains(.shift), fine: event.modifierFlags.contains(.option))
      w.previewVolume(delta: value - baseline)
      let targets = (try? Editor.current(w.project)).map { AudioVolume.targets(in: $0, selection: volumeDragTargets) } ?? []
      showVolume(value, at: p, mixed: Set(targets.map { $0.1 }).count > 1)
      return
    }
    if case .item = startHit, !w.expandingDropReserve,
      p.y < g.band.minY - 5 {
      expandDropReserve()
      if let current = geometry, let rebased = startPoint {
        g = current
        start = rebased
        p = point(event)
      }
    }
    autoscroll(with: event)
    do {
      if let id = dragID, let clip = g.clips.first(where: { $0.id == id }) {
        var dx = p.x - start.x
        if case .item = startHit {
        } else {
          let edge: CGFloat
          if case .leftEdge = startHit { edge = clip.rect.minX } else { edge = clip.rect.maxX }
          let raw = try g.time(at: edge + dx)
          let target =
            try w.snapping ? g.snapped(raw, playhead: w.playhead, excluding: w.selection) : raw
          let feedback = try TrimFeedback.make(
            project: w.project, id: id, hit: startHit, target: target)
          trimFeedback = feedback
          dx = g.x(feedback.target) - edge
          if feedback.graphicLength != nil, case .leftEdge = startHit, clip.lane == 0 {
            // A primary title is magnetic: its start stays and the ghost grows at the end.
            dragPreview = CGRect(x: clip.rect.minX, y: clip.rect.minY,
              width: max(1, g.x(feedback.target) - clip.rect.minX), height: clip.rect.height)
            w.previewTrim(feedback)
            needsDisplay = true
            return
          }
          w.previewTrim(feedback)
        }
        if case .leftEdge = startHit {
          dragPreview = CGRect(
            x: clip.rect.minX + dx, y: clip.rect.minY, width: max(1, clip.rect.width - dx),
            height: clip.rect.height)
        } else if case .rightEdge = startHit {
          dragPreview = CGRect(
            x: clip.rect.minX, y: clip.rect.minY, width: max(1, clip.rect.width + dx),
            height: clip.rect.height)
        } else if case .editPoint = startHit {
          dragPreview = CGRect(
            x: clip.rect.maxX + dx - 1, y: clip.rect.minY, width: 2, height: clip.rect.height)
        } else {
          feedback = try ClipTransfer.feedback(
            project: w.project, layout: g, clicked: id, start: start,
            pointer: p, visible: visibleRect, snapping: w.snapping, playhead: w.playhead,
            selection: duplicateSelection, tool: w.tool)
          dragPreview = clip.rect.offsetBy(dx: dx, dy: p.y - start.y)
          if movingPicture == nil && pictureTask == nil {
            let selection = duplicateSelection.contains(id) ? duplicateSelection : [id]
            let previews = w.previews
            let visible = visibleRect
            let painter = painter
            let scale = max(1, window?.backingScaleFactor ?? 1)
            let pictureLayout = g
            pictureTask = Task {
              let image = await Task.detached(priority: .userInitiated) {
                painter.dragPicture(
                  pictureLayout, selection: selection, visible: visible, previews: previews, scale: scale)
              }.value
              guard !Task.isCancelled, dragID == id, startPoint != nil else { return }
              movingPicture = image
              needsDisplay = true
            }
          }
        }
      } else {
        let rect = CGRect(
          x: min(start.x, p.x), y: min(start.y, p.y), width: abs(p.x - start.x),
          height: abs(p.y - start.y))
        marquee = rect
        // A box under 6 points is a click with a shaky hand, not a box: it leaves the selection alone.
        if max(rect.width, rect.height) >= 6 {
          w.selection = baselineSelection.union(g.marquee(rect))
          w.refreshSelection()
        }
      }
      needsDisplay = true
    } catch { w.notice(error) }
  }
  override func mouseUp(with event: NSEvent) {
    defer { endGesture() }
    guard let w = workspace, let g = geometry, let start = startPoint else { return }
    let p = point(event)
    if let drag = holdDrag {
      let frames = holdFrames(drag, x: p.x, zoom: g.zoom)
      if RetimeCommands.fault("RC_HOLD_UNSNAPPED") {   // FAIL-FIRST (RC-C4): the length handed on without snapping to whole frames
        let exact = Double(drag.frames) + Double((p.x - drag.startX) / g.zoom)
        if let length = try? Time(Int64((exact * 1000).rounded()) * Int64(g.rate.denominator), Int32(1000) * g.rate.numerator) {
          w.apply(RetimeCommands.holdLength(drag.id, piece: drag.piece, length: length))
        }
        return
      }
      if frames != drag.frames { w.applyHoldLength(drag.id, piece: drag.piece, frames: frames) }
      return
    }
    if let gesture = kitGesture { finishKit(gesture, from: start, to: p, layout: g, workspace: w, option: event.modifierFlags.contains(.option), shift: event.modifierFlags.contains(.shift)); return }
    if volumeDrag != nil {
      w.finishVolume(commit: true)
      volumeDrag = nil
      volumeTooltip = nil
      return
    }
    if pendingOpen, abs(p.x - start.x) <= 2, abs(p.y - start.y) <= 2, let id = dragID {
      w.openItem(id)
      return
    }
    guard let id = dragID, abs(p.x - start.x) > 2 || abs(p.y - start.y) > 2,
      let clip = g.clips.first(where: { $0.id == id })
    else { return }
    do {
      let raw: Time
      switch startHit {
      case .leftEdge: raw = try g.time(at: clip.rect.minX + p.x - start.x)
      case .rightEdge, .editPoint: raw = try g.time(at: clip.rect.maxX + p.x - start.x)
      default: raw = try g.time(at: clip.rect.minX + p.x - start.x)
      }
      let target =
        try w.snapping ? g.snapped(raw, playhead: w.playhead, excluding: w.selection) : raw
      guard visibleRect.contains(p) else { return }
      if case .item = startHit {
        guard
          let drop = try ClipTransfer.feedback(
            project: w.project, layout: g, clicked: id, start: start,
            pointer: p, visible: visibleRect, snapping: w.snapping, playhead: w.playhead,
            selection: duplicateSelection, tool: w.tool)
        else { return }
        let plan = try ClipTransfer.plan(
          project: w.project, clicked: id, selection: duplicateSelection,
          at: drop.target, lane: drop.lane, tool: w.tool, duplicate: duplicate)
        w.apply(plan.operation)
        w.selection = plan.copies
        w.refreshSelection()
      } else {
        let feedback = try TrimFeedback.make(
          project: w.project, id: id, hit: startHit, target: target)
        let before = clip.duration
        if let seconds = feedback.graphicLength {
          try MotionGraphics.retime(item: id, to: seconds, host: w, startEdge: feedback.graphicStartEdge)
        } else {
          w.apply(feedback.operation)
          if let message = feedback.graphicStatus { w.motionStatus(message) }
        }
        if ProcessInfo.processInfo.environment["EDITBETTER_NAV_TRACE"] == "1",
          let seq = try? Editor.current(w.project), let after = TimelineAccess.item(id, in: seq)
        {
          let event: [String: Any] = [
            "before": TimelineAccess.frames(before, rate: g.rate),
            "after": TimelineAccess.frames(after.duration, rate: g.rate),
            "delta": TimelineAccess.frames(feedback.delta, rate: g.rate), "pixels": p.x - start.x,
            "zoom": g.zoom, "limited": feedback.limited, "readout": feedback.readout(rate: g.rate),
          ]
          if let data = try? JSONSerialization.data(withJSONObject: event, options: .sortedKeys) {
            print("TRIM PROOF " + String(decoding: data, as: UTF8.self))
            fflush(nil)
          }
        }
      }
    } catch { w.notice(error) }
  }
  override func mouseMoved(with event: NSEvent) {
    guard let w = workspace, let g = geometry else { return }
    hoverPoint = point(event)
    w.queuePointerOverlay()
    guard w.skimming else { return }
    do {
      w.skim(
        try TimelineClick.frame(
          layout: g, x: point(event).x, snapping: w.snapping, playhead: w.playhead),
        received: event.timestamp)
    } catch { w.notice(error) }
  }
  func flushPointerOverlay() {
    guard let point = hoverPoint, let g = geometry, let w = workspace else { return }
    let next = id(g.hit(point, edges: false))
    if next != hoverID {
      hoverID = next
      needsDisplay = true
    }
    let hit = g.hit(point, edges: true, tool: w.tool)
    let cursor = w.tool == .blade ? TrimCursor.blade : TrimCursor.forHit(hit)
    if NSCursor.current !== cursor { cursor.set() }
  }
  override func mouseExited(with event: NSEvent) {
    if let w = workspace,
      w.root.ruler.bounds.contains(w.root.ruler.convert(event.locationInWindow, from: nil))
    {
      return
    }
    NSCursor.arrow.set()
    hoverPoint = nil
    hoverID = nil
    needsDisplay = true
    workspace?.endSkim()
  }
  // MARK: - WO-06 kit gestures (fade handles, transition edges, their menus)
  private func isKitHit(_ hit: TimelineHit) -> Bool {
    switch hit {
    case .fadeHandle, .transition, .transitionEdge, .volumeKey: return true
    default: return false
    }
  }
  /// True when the press belonged to a kit control (so the clip/marquee logic must not run).
  private func beginKitGesture(_ hit: TimelineHit, at p: CGPoint, layout g: TimelineLayout, workspace w: Workspace, option: Bool = false) -> Bool {
    switch hit {
    case .volumeKey(let id, let index):
      guard let clip = g.clips.first(where: { $0.id == id }), let key = clip.volumeKeys?[safe: index] else { return false }
      // The key is THE selection: no clip stays selected behind it, so Delete can only ever mean this key.
      w.selection = []
      w.edge = hit
      selectedKey = (id, key.time)
      w.refreshSelection()
      needsDisplay = true
      guard let session = KitEditSession.begin(host: w, items: [id]) else { endGesture(); return true }
      session.onFinish = { [weak self] _ in self?.kitSessionFinished() }
      kitSession = session
      kitGesture = .volumeKey(id: id, index: index)
      return true
    case .volumeLine(let id):
      guard let clip = g.clips.first(where: { $0.id == id }) else { return false }
      let keyed = clip.volumeKeys?.isEmpty == false
      guard keyed || option else { return false }   // an unkeyed line keeps today's static drag
      if !w.selection.contains(id) { w.selection = [id] }
      w.edge = .empty; selectedKey = nil
      w.refreshSelection()
      if option { kitGesture = .keyPress(id: id); return true }
      guard let session = KitEditSession.begin(host: w, items: [id]) else { endGesture(); return true }
      session.onFinish = { [weak self] _ in self?.kitSessionFinished() }
      kitSession = session
      kitGesture = .volumeLine(id: id, startX: p.x)
      return true
    case .fadeHandle(let id, _, let head):
      guard let clip = g.clips.first(where: { $0.id == id }) else { return false }
      if !w.selection.contains(id) { w.selection = [id] }
      w.edge = .empty
      w.refreshSelection()
      guard let session = KitEditSession.begin(host: w, items: [id]) else { endGesture(); return true }
      session.onFinish = { [weak self] _ in self?.kitSessionFinished() }
      kitSession = session
      kitGesture = .fade(id: id, head: head, start: head ? clip.audioFades?.fadeIn : clip.audioFades?.fadeOut, duration: clip.duration)
      return true
    case .transition(let id), .transitionEdge(let id, _):
      w.selection = []
      w.edge = .transition(id)
      w.refreshSelection()
      if case .transitionEdge(_, let leading) = hit, let session = KitEditSession.begin(host: w, items: [id]) {
        session.onFinish = { [weak self] _ in self?.kitSessionFinished() }
        kitSession = session
        kitGesture = .transition(id: id, leading: leading)
      } else {
        startPoint = nil   // a click on the band only selects it
      }
      return true
    default: return false
    }
  }
  private func kitSessionFinished() {
    kitGesture = nil; kitPreview = nil; kitReadout = nil
    needsDisplay = true
  }
  private func fadePreview(_ start: Fade?, visible: Time?) throws -> Fade? {
    guard let visible else { return nil }
    let hidden = start?.hidden ?? .zero
    return Fade(length: try visible + hidden, hidden: hidden, shape: start?.shape ?? KitTimelineDrag.defaultFadeShape())
  }
  private func dragKit(_ gesture: KitGesture, from start: CGPoint, to p: CGPoint, layout g: TimelineLayout, workspace w: Workspace,
                       option: Bool = false, shift: Bool = false) {
    let rate = w.project.settings.frameRate
    do {
      switch gesture {
      case .keyPress: break
      case .volumeKey(let id, let index):
        let drag = try KitTimelineDrag.volumeKeyDrag(project: w.project, layout: g, id: id, index: index, deltaX: p.x - start.x, deltaY: p.y - start.y, whole: shift, fine: option)
        kitPreview = KitTimelinePreview(volumeItem: id, volumeKeys: drag.keys)
        kitReadout = (p, drag.readout, false)
      case .volumeLine(let id, let startX):
        let drag = try KitTimelineDrag.volumeLineDrag(project: w.project, layout: g, id: id, startX: startX, deltaY: p.y - start.y, whole: shift, fine: option)
        kitPreview = KitTimelinePreview(volumeItem: id, volumeKeys: drag.keys)
        kitReadout = (p, drag.readout, false)
      case .fade(let id, let head, let startFade, let duration):
        let visible = try KitTimelineDrag.draggedVisibleLength(start: startFade, duration: duration, head: head, deltaX: p.x - start.x, zoom: g.zoom, rate: rate)
        kitPreview = KitTimelinePreview(fadeItem: id, fadeHead: head, fade: try fadePreview(startFade, visible: visible))
        kitReadout = (p, (head ? "Fade In " : "Fade Out ") + (visible.map { Timecode.format($0, rate: rate) } ?? "none"), false)
      case .transition(let id, let leading):
        let frames = Int64(((leading ? start.x - p.x : p.x - start.x) / g.zoom).rounded())
        let resize = try KitTimelineDrag.transitionResize(project: w.project, layout: g, id: id, deltaFrames: frames)
        kitPreview = KitTimelinePreview(transitionID: id, transitionRect: resize.rect)
        kitReadout = (p, resize.reason ?? "Transition " + Timecode.format(resize.duration, rate: rate), resize.limited)
      }
      needsDisplay = true
    } catch { w.notice(error) }
  }
  private func finishKit(_ gesture: KitGesture, from start: CGPoint, to p: CGPoint, layout g: TimelineLayout, workspace w: Workspace,
                         option: Bool = false, shift: Bool = false) {
    if case .keyPress(let id) = gesture {
      // Option-click on the line with no drag: ONE key at that time with the line's value.
      guard let session = KitEditSession.begin(host: w, items: [id]) else { return }
      session.onFinish = { [weak self] _ in self?.kitSessionFinished() }
      kitSession = session
      do {
        if let op = try KitTimelineDrag.addVolumeKeyOperation(project: session.baseline, layout: g, id: id, x: start.x) { _ = try session.preview(op) }
        _ = session.commit()
      } catch { session.cancel(); w.notice(error) }
      return
    }
    guard let session = kitSession, session.isActive else { return }
    let rate = w.project.settings.frameRate
    do {
      let op: EditOperation?
      switch gesture {
      case .keyPress: op = nil
      case .volumeKey(let id, let index):
        // A project that changed since the press is refused by the session (stale), so this layout is the pressed project's.
        let drag = try KitTimelineDrag.volumeKeyDrag(project: session.baseline, layout: g, id: id, index: index, deltaX: p.x - start.x, deltaY: p.y - start.y, whole: shift, fine: option)
        op = drag.operation
        if let moved = drag.keys[safe: index] { selectedKey = (id, moved.time) }
      case .volumeLine(let id, let startX):
        op = try KitTimelineDrag.volumeLineDrag(project: session.baseline, layout: g, id: id, startX: startX, deltaY: p.y - start.y, whole: shift, fine: option).operation
      case .fade(let id, let head, let startFade, let duration):
        let visible = try KitTimelineDrag.draggedVisibleLength(start: startFade, duration: duration, head: head, deltaX: p.x - start.x, zoom: g.zoom, rate: rate)
        op = try KitTimelineDrag.fadeOperation(project: session.baseline, items: [id], media: .audio, edge: head ? .in : .out, change: .visibleLength(visible, shape: nil))
      case .transition(let id, let leading):
        let frames = Int64(((leading ? start.x - p.x : p.x - start.x) / g.zoom).rounded())
        let resize = try KitTimelineDrag.transitionResize(project: session.baseline, layout: g, id: id, deltaFrames: frames)
        op = try KitTimelineDrag.transitionOperation(project: session.baseline, id: id, duration: resize.duration)
      }
      if let op { _ = try session.preview(op) }
      _ = session.commit()   // ONE undo step, or nothing when the drag changed nothing
    } catch {
      session.cancel()
      w.notice(error)
    }
  }
  private struct FadeShapeChoice { var id: UUID, head: Bool, shape: FadeShape }
  private struct KeyChoice { var id: UUID, index: Int, interp: KeyInterp?, remove: Bool }
  private func kitMenu(for hit: TimelineHit, layout g: TimelineLayout, workspace w: Workspace) -> NSMenu? {
    switch hit {
    case .volumeKey(let id, let index):
      guard let clip = g.clips.first(where: { $0.id == id }), let key = clip.volumeKeys?[safe: index] else { return nil }
      w.selection = []
      w.edge = hit
      selectedKey = (id, key.time)
      w.refreshSelection()
      let menu = NSMenu()
      for (title, interp) in [("Linear", KeyInterp.linear), ("Smooth", .smooth), ("Hold", .hold)] {
        let item = NSMenuItem(title: title, action: #selector(volumeKeyAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = KeyChoice(id: id, index: index, interp: interp, remove: false)
        item.state = key.interp == interp ? .on : .off
        menu.addItem(item)
      }
      menu.addItem(.separator())
      let delete = NSMenuItem(title: "Delete Keyframe", action: #selector(volumeKeyAction(_:)), keyEquivalent: "")
      delete.target = self
      delete.representedObject = KeyChoice(id: id, index: index, interp: nil, remove: true)
      menu.addItem(delete)
      return menu
    case .fadeHandle(let id, _, let head):
      guard let clip = g.clips.first(where: { $0.id == id }) else { return nil }
      if !w.selection.contains(id) { w.selection = [id]; w.refreshSelection() }
      let current = head ? clip.audioFades?.fadeIn : clip.audioFades?.fadeOut
      let menu = NSMenu()
      let header = NSMenuItem(title: current == nil ? "No fade yet: drag the handle inward" : (head ? "Fade In" : "Fade Out"), action: nil, keyEquivalent: "")
      header.isEnabled = false
      menu.addItem(header)
      for (title, shape) in [("Linear", FadeShape.linear), ("S-Curve", .sCurve), ("+3 dB", .plus3dB), ("−3 dB", .minus3dB)] {
        let item = NSMenuItem(title: title, action: #selector(fadeShapeAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = FadeShapeChoice(id: id, head: head, shape: shape)
        item.isEnabled = current != nil
        item.state = current?.shape == shape ? .on : .off
        menu.addItem(item)
      }
      return menu
    case .transition(let id), .transitionEdge(let id, _):
      w.selection = []
      w.edge = .transition(id)
      w.refreshSelection()
      let menu = NSMenu()
      let item = NSMenuItem(title: "Delete Transition", action: #selector(removeTransitionAction(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = id
      menu.addItem(item)
      return menu
    default: return nil
    }
  }
  @objc private func volumeKeyAction(_ item: NSMenuItem) {
    guard let w = workspace, let g = geometry, let choice = item.representedObject as? KeyChoice else { return }
    do {
      let op = choice.remove
        ? try KitTimelineDrag.removeVolumeKeyOperation(project: w.project, layout: g, id: choice.id, index: choice.index)
        : try KitTimelineDrag.volumeKeyInterpOperation(project: w.project, layout: g, id: choice.id, index: choice.index, interp: choice.interp ?? .linear)
      if let op { try w.kitApply(op) }
      if choice.remove { selectedKey = nil; w.edge = .empty; w.refreshSelection() }
    } catch { w.notice(error) }
  }
  /// Delete with a volume key selected (the Workspace's Delete command calls this first; see the status file's hook).
  /// true = a key was selected, so the Delete was this view's to handle.
  @discardableResult func removeSelectedVolumeKey() -> Bool {
    guard let w = workspace, let (id, content) = selectedKey, case .volumeKey = w.edge else { return false }
    guard w.mutationsAllowed else { return true }
    guard let g = geometry, let index = KitTimelineDrag.volumeKeyIndex(layout: g, id: id, content: content) else {
      selectedKey = nil; w.edge = .empty; w.refreshSelection(); return true
    }
    do {
      if let op = try KitTimelineDrag.removeVolumeKeyOperation(project: w.project, layout: g, id: id, index: index) { try w.kitApply(op) }
    } catch { w.notice(error) }
    selectedKey = nil; w.edge = .empty; w.refreshSelection()
    return true
  }
  /// Proof access (integration 11): select a volume key the way a click on it does, without a pointer.
  func proofSelectVolumeKey(_ id: UUID, index: Int) -> Bool {
    guard let w = workspace, let g = geometry, let key = g.clips.first(where: { $0.id == id })?.volumeKeys?[safe: index] else { return false }
    w.selection = []; w.edge = .volumeKey(id, index: index); selectedKey = (id, key.time); w.refreshSelection()
    return true
  }
  /// True while a volume key is the selection.
  var hasSelectedVolumeKey: Bool { if let w = workspace, selectedKey != nil, case .volumeKey = w.edge { return true }; return false }
  /// After every layout: a selected key follows its stored time (indices shift when keys are added), and goes away with it.
  private func syncSelectedKey(_ g: TimelineLayout) {
    guard let w = workspace else { return }
    guard let (id, content) = selectedKey else {
      if case .volumeKey = w.edge { w.edge = .empty }
      return
    }
    guard case .volumeKey = w.edge else { selectedKey = nil; return }
    if let index = KitTimelineDrag.volumeKeyIndex(layout: g, id: id, content: content) {
      if w.edge != .volumeKey(id, index: index) { w.edge = .volumeKey(id, index: index) }
    } else { selectedKey = nil; w.edge = .empty }
  }
  @objc private func fadeShapeAction(_ item: NSMenuItem) {
    guard let w = workspace, let choice = item.representedObject as? FadeShapeChoice else { return }
    do {
      if let op = try KitTimelineDrag.fadeOperation(project: w.project, items: [choice.id], media: .audio, edge: choice.head ? .in : .out, change: .shape(choice.shape)) {
        try w.kitApply(op)
      }
    } catch { w.notice(error) }
  }
  @objc private func removeTransitionAction(_ item: NSMenuItem) {
    guard let w = workspace, let id = item.representedObject as? UUID else { return }
    do {
      if let op = try KitEdits.removeTransitions([id], project: w.project) { try w.kitApply(op) }
      w.edge = .empty
      w.refreshSelection()
    } catch { w.notice(error) }
  }
  override func menu(for event: NSEvent) -> NSMenu? {
    workspace?.seamClick = nil
    guard let w = workspace, let g = geometry else { return nil }
    window?.makeFirstResponder(self)
    if let kitMenu = kitMenu(for: g.hit(point(event), edges: true, tool: w.tool), layout: g, workspace: w) { return kitMenu }
    if let id = id(g.hit(point(event), edges: false)), !w.selection.contains(id) {
      w.selection = [id]
      w.refreshSelection()
    }
    let menu = NSMenu()
    for (title, command) in [
      ("New Compound Clip", EditorCommand.compound), ("Break Apart Clip Items", .breakApart),
      ("Detach Audio", .detachAudio), ("Enable / Disable", .toggleEnabled), ("Delete", .delete),
    ] {
      let item = NSMenuItem(title: title, action: #selector(contextAction(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = command.rawValue
      item.isEnabled = !w.selection.isEmpty
      menu.addItem(item)
    }
    let roles = NSMenu()
    for role in [AudioRole.dialogue, .music, .effects] {
      let item = NSMenuItem(
        title: role.rawValue.capitalized, action: #selector(roleAction(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = role.rawValue
      roles.addItem(item)
    }
    let item = NSMenuItem(title: "Assign Audio Role", action: nil, keyEquivalent: "")
    item.submenu = roles
    menu.insertItem(item, at: 3)
    return menu
  }
  @objc private func contextAction(_ item: NSMenuItem) {
    if let name = item.representedObject as? String, let command = EditorCommand(rawValue: name) {
      workspace?.command(command)
    }
  }
  @objc private func roleAction(_ item: NSMenuItem) {
    if let value = item.representedObject as? String, let role = AudioRole(rawValue: value) {
      workspace?.assignRole(role)
    }
  }
  // MARK: - WO-06 9.3 / K8: transitions and titles dragged from the browser
  private func kitPayload(_ sender: NSDraggingInfo) -> KitPasteboardPayload? {
    sender.draggingPasteboard.data(forType: NSPasteboard.PasteboardType(KitPasteboardPayload.pasteboardType)).flatMap { KitTimelineDrag.payload(from: $0) }
  }
  /// Where a kit payload would land under the pointer, for the yellow mark and for deciding whether the drop is accepted.
  private func kitDropOperation(_ sender: NSDraggingInfo, payload: KitPasteboardPayload) -> NSDragOperation {
    guard let w = workspace, w.mutationsAllowed, let g = geometry else { kitDropMark = nil; needsDisplay = true; return [] }
    let p = convert(sender.draggingLocation, from: nil)
    defer { needsDisplay = true }
    if EffectAction(dragKind: payload.kind) != nil { kitDropMark = nil; return moveDropTarget(g, p) == nil ? [] : .copy }
    if payload.kind.lowercased().contains("transition") {
      guard let edit = try? KitTimelineDrag.transitionDropEdit(project: w.project, layout: g, point: p) else { kitDropMark = nil; return [] }
      let seq = try? Editor.current(w.project)
      var x: CGFloat?
      if let outgoing = edit.outgoing, let incoming = edit.incoming, let point = g.edits.first(where: { $0.left == outgoing && $0.right == incoming }) { x = point.rect.midX }
      else if let incoming = edit.incoming, let clip = g.clips.first(where: { $0.id == incoming }) { x = clip.rect.minX }
      else if let outgoing = edit.outgoing, let clip = g.clips.first(where: { $0.id == outgoing }) { x = clip.rect.maxX }
      _ = seq
      kitDropMark = x.map { ($0, g.band.minY, g.band.maxY) }
      return x == nil ? [] : .copy
    }
    if payload.kind.lowercased().contains("title") {
      let q = titleDropPoint(g, p)
      let lane = g.lane(at: q.y)
      guard lane > 0, let center = g.laneCenters[lane] ?? g.laneCenters.values.min().map({ $0 - g.lanePitch }) else { kitDropMark = nil; return [] }
      kitDropMark = (p.x, center - g.clipHeight / 2, center + g.clipHeight / 2)
      return .copy
    }
    kitDropMark = nil
    return []
  }
  /// B8a (Chris 10/19: he dropped the title right ON TOP of the clip): a title over a storyline clip's body lands on lane 1 above
  /// it at the same x, exactly as if it were dropped in the space just above it (lane 1, or the nearest lane drawn above when
  /// lane 1 is empty); a gap and anywhere else keep the pointer as it is (a gap still refuses, as before).
  private func titleDropPoint(_ g: TimelineLayout, _ p: CGPoint) -> CGPoint {
    guard g.lane(at: p.y) == 0, g.clips.contains(where: { $0.lane == 0 && $0.kind != .gap && $0.rect.contains(p) }),
      let y = g.laneCenters[1] ?? g.laneCenters[0].map({ $0 - g.lanePitch }) else { return p }
    return CGPoint(x: p.x, y: y)
  }
  /// The picture clip under the pointer, for a dropped move.
  private func moveDropTarget(_ g: TimelineLayout, _ p: CGPoint) -> UUID? {
    guard let w = workspace, let seq = try? Editor.current(w.project) else { return nil }
    let assets = MotionModel.lookup(w.project.assets), index = MotionIndex(seq)
    return g.clips.last { $0.rect.contains(p) && (index.items[$0.id].map { MotionModel.isPicture($0, assets: assets) } ?? false) }?.id
  }
  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    expandDropReserve()
    if SavedTitlePasteboardPayload.read(sender.draggingPasteboard) != nil {
      return kitDropOperation(sender, payload: KitPasteboardPayload(kind: "title"))
    }
    if let payload = kitPayload(sender) { return kitDropOperation(sender, payload: payload) }
    return .copy
  }
  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    expandDropReserve()
    if SavedTitlePasteboardPayload.read(sender.draggingPasteboard) != nil {
      return kitDropOperation(sender, payload: KitPasteboardPayload(kind: "title"))
    }
    if let payload = kitPayload(sender) { return kitDropOperation(sender, payload: payload) }
    return .copy
  }
  private func performKitDrop(_ sender: NSDraggingInfo, payload: KitPasteboardPayload) -> Bool {
    guard let w = workspace, w.mutationsAllowed, let g = geometry else { return false }
    let p = convert(sender.draggingLocation, from: nil)
    // B4: an Effects row dropped on a clip = select that clip, then exactly the row's double-click action (one undo step).
    if let action = EffectAction(dragKind: payload.kind) {
      guard let id = moveDropTarget(g, p) else { w.motionStatus("Drop the move on a video clip."); return false }
      w.selection = [id]; w.edge = .empty; w.refreshSelection()
      w.applyEffect(action)
      return true
    }
    do {
      if payload.kind.lowercased().contains("transition") {
        guard let edit = try KitTimelineDrag.transitionDropEdit(project: w.project, layout: g, point: p) else {
          w.kitStatus("Drop a transition on an edit between two clips, or at the start or end of the timeline.")
          return false
        }
        let plan = try KitTimelineDrag.transitionDropPlan(project: w.project, edit: edit, payload: payload)
        guard !plan.requests.isEmpty else { w.kitStatus("That edit already has that transition."); return true }
        if plan.short.isEmpty {
          if let op = try plan.operation(.no) { w.apply(op) }
          return true
        }
        // CT-03: not enough extra footage: the same sheet Cmd+T shows.
        w.kitChooseOverlap(plan) { [weak w] picked in
          guard let w, let picked else { return }
          do {
            if let op = try plan.operation(picked) { w.apply(op) } else { w.kitStatus("No transition fits there.") }
          } catch { w.kitFail(error) }
        }
        return true
      }
      let (op, id) = try KitTimelineDrag.titleDrop(project: w.project, layout: g, point: titleDropPoint(g, p), payload: payload)
      try w.applyReporting(op)
      w.selection = [id]; w.edge = .empty
      w.refreshSelection()
      return true
    } catch {
      w.kitFail(error)
      return false
    }
  }
  override func draggingExited(_ sender: NSDraggingInfo?) { endGesture() }
  override func concludeDragOperation(_ sender: NSDraggingInfo?) { endGesture() }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    defer { endGesture() }
    if let title = SavedTitlePasteboardPayload.read(sender.draggingPasteboard) {
      guard let w = workspace, w.mutationsAllowed, let g = geometry else { return false }
      let point = titleDropPoint(g, convert(sender.draggingLocation, from: nil))
      guard g.lane(at: point.y) > 0 else { w.kitStatus("Drop the title above or on a picture clip."); return false }
      do {
        let at = try g.time(at: point.x)
        MotionGraphicSection.place(name: title.savedTitle, at: at, workspace: w)
        return true
      } catch { w.kitFail(error); return false }
    }
    if let payload = kitPayload(sender) { return performKitDrop(sender, payload: payload) }
    guard let w = workspace, let g = geometry else { return false }
    let p = convert(sender.draggingLocation, from: nil)
    do {
      let time = try g.time(at: p.x)
      let lane = g.lane(at: p.y)
      if let value = sender.draggingPasteboard.string(
        forType: NSPasteboard.PasteboardType("EditBetter.asset")), let id = UUID(uuidString: value)
      {
        w.dropAsset(id, at: time, lane: lane)
      } else {
        let urls =
          sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        w.importFiles(urls, drop: (time, lane))
      }
      return true
    } catch {
      w.notice(error)
      return false
    }
  }
}

private extension Array {
  subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
