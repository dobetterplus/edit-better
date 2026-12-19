import AppKit
import EditBetterCore

// WO-06 Night B lane 2 (amendment section 5, TB-01..TB-05): the Transitions pane. Static drawn diagrams (not skimmer
// previews: that is the "but"), grouped like Final Cut: Dissolves, Movements, Whip. Double-click applies that kind to
// the CT-01 targets through the same KitEdits builder as Cmd+T; dragging puts `com.editbetter.kit-item` on the
// pasteboard (lane 3's drop never knows which pane the drag came from).

struct TransitionTile: Equatable {
  var title: String
  var payload: KitPasteboardPayload
  var group: String
  /// Dip colour, for the drawn diagram and the apply call.
  var color: [Double]? { payload.color }
  static let all: [TransitionTile] = {
    func tile(_ title: String, _ kind: TransitionKind, group: String, color: [Double]? = nil, direction: TransitionDirection? = nil, motion: TransitionMotion? = nil) -> TransitionTile {
      TransitionTile(title: title, payload: KitPasteboardPayload(kind: "transition", transitionKind: kind, direction: direction, color: color, motion: motion), group: group)
    }
    var list = [
      tile("Cross Dissolve", .crossDissolve, group: "Dissolves"),
      tile("Dip to Black", .dipToColor, group: "Dissolves", color: [0, 0, 0]),
      tile("Dip to White", .dipToColor, group: "Dissolves", color: [1, 1, 1]),
    ]
    let directions: [(String, TransitionDirection)] = [("Left", .left), ("Right", .right), ("Up", .up), ("Down", .down)]
    for (name, d) in directions { list.append(tile("Slide " + name, .slide, group: "Movements", direction: d)) }
    for (name, d) in directions { list.append(tile("Push " + name, .push, group: "Movements", direction: d, motion: .smooth)) }
    list.append(tile("Zoom Through", .zoomThrough, group: "Movements"))   // FX-ZOOM E2: the picture rushes forward into the next shot
    for (name, d) in directions { list.append(tile("Whip " + name, .push, group: "Whip", direction: d, motion: .whip)) }
    return list
  }()
}

/// The small drawn diagram for each kind, with its direction arrow. A is the outgoing picture, B the incoming one.
enum TransitionGlyph {
  static func draw(_ tile: TransitionTile, in rect: CGRect) {
    let dark = NSColor(cgColor:Night.ground)!, a = NSColor(calibratedWhite: 0.55, alpha: 1), b = NSColor(calibratedRed: 0.28, green: 0.5, blue: 0.85, alpha: 1)
    dark.setFill(); rect.fill()
    let inner = rect.insetBy(dx: 8, dy: 7)
    let p = tile.payload
    func box(_ color: NSColor, _ r: CGRect) { color.setFill(); r.fill() }
    switch p.transitionKind {
    case .some(.crossDissolve), .none:
      let gradient = NSGradient(starting: a, ending: b)
      gradient?.draw(in: inner, angle: 0)
    case .some(.dipToColor):
      let mid = NSColor(red: CGFloat(p.color?[0] ?? 0), green: CGFloat(p.color?[1] ?? 0), blue: CGFloat(p.color?[2] ?? 0), alpha: 1)
      NSGradient(colors: [a, mid, b], atLocations: [0, 0.5, 1], colorSpace: .deviceRGB)?.draw(in: inner, angle: 0)
    case .some(.zoomThrough):
      // A frame inside a frame with streaks from the centre: the picture rushes toward you.
      box(a, inner)
      let c = NSPoint(x: inner.midX, y: inner.midY)
      let small = CGRect(x: c.x - inner.width * 0.22, y: c.y - inner.height * 0.22, width: inner.width * 0.44, height: inner.height * 0.44)
      box(b, small)
      NSColor.white.withAlphaComponent(0.7).setStroke()
      for (cx, cy) in [(inner.minX, inner.minY), (inner.maxX, inner.minY), (inner.minX, inner.maxY), (inner.maxX, inner.maxY)] {
        let line = NSBezierPath(); line.lineWidth = 1.4
        line.move(to: NSPoint(x: c.x + (cx - c.x) * 0.5, y: c.y + (cy - c.y) * 0.5)); line.line(to: NSPoint(x: c.x + (cx - c.x) * 0.92, y: c.y + (cy - c.y) * 0.92))
        line.stroke()
      }
    case .some(let kind):
      let d = p.direction ?? .left
      let horizontal = d == .left || d == .right
      let half = horizontal ? inner.width / 2 : inner.height / 2
      // Slide: B slides over a still A. Push: both move together.
      var aRect = inner, bRect = inner
      switch d {
      case .left: bRect = CGRect(x: inner.midX, y: inner.minY, width: half, height: inner.height); if kind == .push { aRect = CGRect(x: inner.minX, y: inner.minY, width: half, height: inner.height) }
      case .right: bRect = CGRect(x: inner.minX, y: inner.minY, width: half, height: inner.height); if kind == .push { aRect = CGRect(x: inner.midX, y: inner.minY, width: half, height: inner.height) }
      case .up: bRect = CGRect(x: inner.minX, y: inner.midY, width: inner.width, height: half); if kind == .push { aRect = CGRect(x: inner.minX, y: inner.minY, width: inner.width, height: half) }
      case .down: bRect = CGRect(x: inner.minX, y: inner.minY, width: inner.width, height: half); if kind == .push { aRect = CGRect(x: inner.minX, y: inner.midY, width: inner.width, height: half) }
      }
      box(a, aRect); box(b, bRect)
      // Whip: motion streaks trail the move.
      if p.motion == .whip {
        NSColor.white.withAlphaComponent(0.55).setStroke()
        for i in 0..<4 {
          let t = CGFloat(i + 1) / 5
          let line = NSBezierPath(); line.lineWidth = 1
          if horizontal { let y = inner.minY + inner.height * t; line.move(to: NSPoint(x: inner.minX + 4, y: y)); line.line(to: NSPoint(x: inner.maxX - 4, y: y)) }
          else { let x = inner.minX + inner.width * t; line.move(to: NSPoint(x: x, y: inner.minY + 4)); line.line(to: NSPoint(x: x, y: inner.maxY - 4)) }
          line.stroke()
        }
      }
      // The direction arrow, in the centre.
      let c = NSPoint(x: inner.midX, y: inner.midY)
      let v: (CGFloat, CGFloat) = d == .left ? (-1, 0) : d == .right ? (1, 0) : d == .up ? (0, -1) : (0, 1)  // flipped view: up = -y
      let flipSign: CGFloat = NSGraphicsContext.current?.isFlipped == true ? 1 : -1
      let dx = v.0, dy = v.1 * flipSign
      NSColor.white.setStroke(); NSColor.white.setFill()
      let arrow = NSBezierPath(); arrow.lineWidth = p.motion == .whip ? 2.4 : 1.6
      arrow.move(to: NSPoint(x: c.x - dx * 12, y: c.y - dy * 12)); arrow.line(to: NSPoint(x: c.x + dx * 12, y: c.y + dy * 12)); arrow.stroke()
      let tip = NSPoint(x: c.x + dx * 13, y: c.y + dy * 13)
      let head = NSBezierPath()
      head.move(to: tip)
      head.line(to: NSPoint(x: tip.x - dx * 7 - dy * 4.5, y: tip.y - dy * 7 + dx * 4.5))
      head.line(to: NSPoint(x: tip.x - dx * 7 + dy * 4.5, y: tip.y - dy * 7 - dx * 4.5)); head.close(); head.fill()
    }
    NSColor(cgColor:Night.hairlineStrong)!.setStroke()
    NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
  }
}

@MainActor final class TransitionsGridView: NSView, NSDraggingSource {
  static let cellWidth: CGFloat = 104, glyphSize = CGSize(width: 96, height: 54), cellHeight: CGFloat = 54 + 6 + 16 + 12, headerHeight: CGFloat = 26
  private var selected: Int?, pressed: Int?, pressPoint: CGPoint?
  weak var workspace: Workspace?
  var willInteract: (() -> Bool)?
  let tiles = TransitionTile.all
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { false }
  override var mouseDownCanMoveWindow: Bool { false }
  var columns: Int { max(2, Int((bounds.width - 12) / (Self.cellWidth + 8))) }
  /// Frames of each tile (the glyph + its name) and the group headers, top to bottom.
  func layoutFrames(width: CGFloat) -> (tiles: [CGRect], headers: [(String, CGRect)], height: CGFloat) {
    let cols = max(2, Int((width - 12) / (Self.cellWidth + 8)))
    var y: CGFloat = 4, frames: [CGRect] = [], headers: [(String, CGRect)] = []
    var index = 0
    while index < tiles.count {
      let group = tiles[index].group
      headers.append((group, CGRect(x: 0, y: y, width: width, height: Self.headerHeight))); y += Self.headerHeight
      let members = tiles[index...].prefix { $0.group == group }
      for (n, _) in members.enumerated() {
        let col = n % cols, row = n / cols
        frames.append(CGRect(x: 12 + CGFloat(col) * (Self.cellWidth + 8), y: y + CGFloat(row) * Self.cellHeight, width: Self.cellWidth, height: Self.cellHeight))
      }
      y += CGFloat((members.count + cols - 1) / cols) * Self.cellHeight + 4
      index += members.count
    }
    return (frames, headers, y + 8)
  }
  func resize() {
    // A legacy scroller consumes width. Measure the rows at the SAME width we give the document.
    let width = superview?.bounds.width ?? frame.width
    let height = layoutFrames(width: width).height
    setFrameSize(NSSize(width: width, height: max(superview?.bounds.height ?? 0, height)))
    needsDisplay = true
  }
  override func draw(_ dirtyRect: NSRect) {
    NSColor(cgColor:Night.panel)!.setFill(); dirtyRect.fill()
    let plan = layoutFrames(width: bounds.width)
    let head: [NSAttributedString.Key: Any] = [.font: Night.labelFont(size:Night.labelSize) as NSFont, .kern:Night.labelTracking, .foregroundColor: NSColor(cgColor:Night.textSecondary)!]
    let name: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(cgColor:Night.text)!]
    for (title, frame) in plan.headers where frame.intersects(dirtyRect) { (title.uppercased() as NSString).draw(in: CGRect(x: 14, y: frame.minY + 8, width: frame.width - 28, height: 16), withAttributes: head) }
    for (index, frame) in plan.tiles.enumerated() where frame.intersects(dirtyRect) {
      if selected == index {
          NSColor(cgColor:Night.raised)!.setFill(); frame.fill()
          NSColor(cgColor:Night.gold)!.setFill()
          NSRect(x:frame.minX,y:frame.minY,width:1.5,height:frame.height).fill()
        }
      let glyph = CGRect(x: frame.minX + 4, y: frame.minY + 3, width: Self.glyphSize.width, height: Self.glyphSize.height)
      TransitionGlyph.draw(tiles[index], in: glyph)
      (tiles[index].title as NSString).draw(in: CGRect(x: frame.minX + 4, y: glyph.maxY + 4, width: Self.cellWidth - 8, height: 16), withAttributes: name)
    }
  }
  private func tileIndex(at point: CGPoint) -> Int? { layoutFrames(width: bounds.width).tiles.firstIndex { $0.contains(point) } }
  override func mouseDown(with event: NSEvent) {
    guard willInteract?() ?? true else { return }
    let point = convert(event.locationInWindow, from: nil)
    guard let index = tileIndex(at: point) else { selected = nil; pressed = nil; needsDisplay = true; return }
    selected = index; pressed = index; pressPoint = point; needsDisplay = true
    if event.clickCount == 2 { workspace?.kitAddTransition(preset: tiles[index]) }
  }
  override func mouseDragged(with event: NSEvent) {
    guard let index = pressed, let start = pressPoint else { return }
    let point = convert(event.locationInWindow, from: nil)
    guard abs(point.x - start.x) + abs(point.y - start.y) > 5 else { return }
    pressed = nil; pressPoint = nil
    guard let data = try? JSONEncoder().encode(tiles[index].payload) else { return }
    let item = NSPasteboardItem()
    item.setData(data, forType: NSPasteboard.PasteboardType(KitPasteboardPayload.pasteboardType))
    let dragging = NSDraggingItem(pasteboardWriter: item)
    let image = NSImage(size: Self.glyphSize, flipped: true) { rect in TransitionGlyph.draw(self.tiles[index], in: rect); return true }
    dragging.setDraggingFrame(CGRect(x: point.x - Self.glyphSize.width / 2, y: point.y - Self.glyphSize.height / 2, width: Self.glyphSize.width, height: Self.glyphSize.height), contents: image)
    beginDraggingSession(with: [dragging], event: event, source: self)
  }
  override func mouseUp(with event: NSEvent) { pressed = nil; pressPoint = nil }
  func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
  /// Proof access: the centre of a tile in this view's coordinates.
  func proofCentre(of title: String) -> CGPoint? {
    guard let i = tiles.firstIndex(where: { $0.title == title }) else { return nil }
    let f = layoutFrames(width: bounds.width).tiles[i]
    return CGPoint(x: f.midX, y: f.midY)
  }
  func proofPasteboardItem(_ title: String) -> NSPasteboardItem? {
    guard let tile = tiles.first(where: { $0.title == title }), let data = try? JSONEncoder().encode(tile.payload) else { return nil }
    let item = NSPasteboardItem(); item.setData(data, forType: NSPasteboard.PasteboardType(KitPasteboardPayload.pasteboardType)); return item
  }
}

@MainActor final class TransitionsBrowserView: NSView {
  let scroll = NSScrollView(), grid = TransitionsGridView(frame: .zero)
  weak var workspace: Workspace? { didSet { grid.workspace = workspace } }
  var willInteract: (() -> Bool)? { didSet { grid.willInteract = willInteract } }
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { false }
  override init(frame: NSRect) {
    super.init(frame: frame)
    scroll.documentView = grid; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
    scroll.borderType = .noBorder; scroll.drawsBackground = true; scroll.backgroundColor = NSColor(cgColor:Night.panel)!
    addSubview(scroll)
  }
  required init?(coder: NSCoder) { fatalError("Programmatic transitions") }
  override func layout() { super.layout(); scroll.frame = bounds; scroll.tile(); grid.resize() }
}

extension Workspace {
  /// Double-click in the Transitions pane: the same flow as Cmd+T (CT-01 targets, CT-02 plan, CT-03 sheet when footage is short)
  /// with the tile's kind, direction, motion and colour. One undo step; the shorter-than-needed prompt is the same sheet.
  func kitAddTransition(preset tile: TransitionTile) {
    guard mutationsAllowed else { return }
    let p = tile.payload
    do {
      let rate = project.settings.frameRate
      let targets = try KitEdits.transitionTargets(context: editContext())
      let kind = p.transitionKind ?? .crossDissolve
      let plan = try KitEdits.addTransitions(targets, kind: kind, duration: KitPreferences.defaultTransitionDuration(rate: rate, motion: p.motion ?? .smooth, kind: kind),
        color: p.color, direction: p.direction, motion: p.motion ?? .smooth, project: project)
      guard !plan.requests.isEmpty else { kitStatus("That edit already has \(tile.title)."); return }
      if plan.short.isEmpty {
        if let op = try plan.operation(.no) { apply(op) }
        return
      }
      kitChooseOverlap(plan) { [weak self] picked in
        guard let self, let picked else { return }
        do {
          if let op = try plan.operation(picked) { self.apply(op) } else { self.kitStatus("No transition fits there.") }
        } catch { self.kitFail(error) }
      }
    } catch { kitFail(error) }
  }
}
