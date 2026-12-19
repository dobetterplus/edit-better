import AppKit
import EditBetterCore

@MainActor final class TimelineRulerView: NSView {
  weak var workspace: Workspace?
  private let painter = TimelinePainter()
  private var tracking: NSTrackingArea?
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { true }
  private var loggedContext = false
  override func draw(_ dirty: NSRect) {
    guard let w = workspace, let layout = w.root.timeline.geometry,
      let c = NSGraphicsContext.current?.cgContext
    else { return }
    if !loggedContext {
      print("LIVE CTM ruler \(c.ctm) textMatrix=\(c.textMatrix)")
      loggedContext = true
    }
    painter.drawRuler(
      layout, in: c, rect: bounds, horizontalScroll: w.root.timelineScroll.contentView.bounds.minX,
      flipped: isFlipped)
    painter.drawRenderDots(layout, spans: w.renderDotSpans, in: c, rect: bounds, horizontalScroll: w.root.timelineScroll.contentView.bounds.minX, flipped: isFlipped)  // WO10-P4: reads the cache only
    painter.drawRulerOverlays(
      layout, in: c, rect: bounds, horizontalScroll: w.root.timelineScroll.contentView.bounds.minX,
      playhead: w.playhead, skimmer: w.skimmer, range: w.timelineRange,
      flash: w.root.timeline.clickFlash)
    drawNoteMarks(layout, in: c, horizontalScroll: w.root.timelineScroll.contentView.bounds.minX)
  }
  /// WO-08 lane 4 (NT-03): a small mark on the ruler per note in this timeline (open gold, done grey), at the note's
  /// resolved time (`NotePins.timelineTime`), along the ruler's bottom edge. Drawn only; the ruler's clicks are unchanged.
  func noteMarkXs(_ layout: TimelineLayout, horizontalScroll: CGFloat) -> [(x: CGFloat, done: Bool)] {
    guard let w = workspace else { return [] }
    let p = w.project
    return p.notes.compactMap { n in NotePins.timelineTime(n, project: p).map { (bounds.minX + layout.x($0) - horizontalScroll, n.done) } }
  }
  private func drawNoteMarks(_ layout: TimelineLayout, in c: CGContext, horizontalScroll: CGFloat) {
    let marks = noteMarkXs(layout, horizontalScroll: horizontalScroll)
    guard !marks.isEmpty else { return }
    c.saveGState(); defer { c.restoreGState() }
    c.clip(to: bounds)
    let bottom = isFlipped ? bounds.maxY : bounds.minY, up: CGFloat = isFlipped ? -1 : 1
    for m in marks.sorted(by: { $0.done && !$1.done }) {
      c.setFillColor(m.done ? Night.textSecondary : Night.gold)
      c.beginPath()
      c.move(to: CGPoint(x: m.x, y: bottom + up * 7))
      c.addLine(to: CGPoint(x: m.x - 4.5, y: bottom))
      c.addLine(to: CGPoint(x: m.x + 4.5, y: bottom))
      c.closePath(); c.fillPath()
    }
  }
  private func time(_ event: NSEvent) throws -> Time {
    guard let w = workspace else { return .zero }
    let point = convert(event.locationInWindow, from: nil)
    let raw = try TimelineNavigation.rulerTime(
      x: min(max(0, point.x), max(0, w.root.timelineScroll.contentView.bounds.width - 1)),
      horizontalScroll: w.root.timelineScroll.contentView.bounds.minX,
      rate: w.project.settings.frameRate, zoom: w.zoom)
    guard let layout = w.root.timeline.geometry else { return raw }
    return try TimelineClick.frame(
      layout: layout, x: layout.x(raw), snapping: w.snapping, playhead: w.playhead)
  }
  override func mouseDown(with event: NSEvent) {
    guard let w = workspace else { return }
    w.beginRulerGesture()
    window?.makeFirstResponder(w.root.timeline)
    do {
      if event.modifierFlags.contains(.shift) {
        w.beginRange(at: try time(event))
      } else {
        w.setPlayhead(try time(event))
      }
    } catch { w.notice(error) }
  }
  override func mouseDragged(with event: NSEvent) {
    guard let w = workspace else { return }
    let x = convert(event.locationInWindow, from: nil).x
    w.dragRuler(x: x, range: event.modifierFlags.contains(.shift))
  }
  override func mouseUp(with event: NSEvent) { workspace?.endRulerGesture() }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    tracking = NSTrackingArea(
      rect: .zero,
      options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
      owner: self, userInfo: nil)
    addTrackingArea(tracking!)
  }
  override func mouseMoved(with event: NSEvent) {
    guard let w = workspace, w.skimming else { return }
    do { w.skim(try time(event), received: event.timestamp) } catch { w.notice(error) }
  }
  override func mouseExited(with event: NSEvent) {
    if let w = workspace,
      w.root.timeline.visibleRect.contains(
        w.root.timeline.convert(event.locationInWindow, from: nil))
    {
      return
    }
    workspace?.endSkim()
  }
}
