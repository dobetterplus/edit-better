import AppKit
import EditBetterCore

// WO-06 Night B lane 2 (amendment section 4.1): the Effects pane. A plain list of what Edit Better can already put on a
// clip. Double-click a row = EXACTLY the matching Moves-menu action on the current selection: same undo
// step, same refusal text. No new edit path. Dragging a row onto a clip in the timeline (B4, Chris 10/18) selects that clip
// and runs the same action on it: the row rides the kit pasteboard type with kind "move:…", and the timeline's existing drop
// handler calls `perform` (one undo step).
// Color tools are NOT here (Chris 10/18, D2): like Final Cut they live only under the inspector's + Add Correction.

enum EffectAction: Equatable {
  case move(MoveKind), pan(PanDirection), saved(UUID)
  /// The drag's pasteboard kind ("move:punchIn", "move:pan:left", "move:saved:<id>"), read back by `init?(dragKind:)`.
  var dragKind: String {
    switch self {
    case .move(let kind): return "move:" + kind.rawValue
    case .pan(let direction): return "move:pan:" + direction.rawValue
    case .saved(let id): return "move:saved:" + id.uuidString
    }
  }
  init?(dragKind: String) {
    let parts = dragKind.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    guard parts.first == "move" else { return nil }
    if parts.count == 3, parts[1] == "pan", let d = PanDirection(rawValue: parts[2]) { self = .pan(d) }
    else if parts.count == 3, parts[1] == "saved", let id = UUID(uuidString: parts[2]) { self = .saved(id) }
    else if parts.count == 2, let k = MoveKind(rawValue: parts[1]) { self = .move(k) }
    else { return nil }
  }
}

@MainActor final class EffectsListView: NSView, NSDraggingSource {
  enum Row { case header(String), item(title: String, symbol: String, action: EffectAction), note(String), info(String) }
  private(set) var rows: [Row] = []
  private var selected: Int?
  weak var workspace: Workspace?
  var willInteract: (() -> Bool)?
  /// What the last build of "My Moves" showed (self-test evidence), as with the Moves menu.
  private(set) var listedMoves: [UUID] = [], listedRefusal: String?
  static let rowHeight: CGFloat = 26
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { false }
  override var mouseDownCanMoveWindow: Bool { false }

  func rebuild() {
    var list: [Row] = [
      .header("Moves"),
      .item(title: "Punch In", symbol: "plus.magnifyingglass", action: .move(.punchIn)),
      .item(title: "Push In", symbol: "arrow.down.right.and.arrow.up.left", action: .move(.pushIn)),
      .item(title: "Snap Zoom", symbol: "bolt", action: .move(.snapZoom)),
    ]
    for (name, symbol, direction) in [("Pan Left", "arrow.left", PanDirection.left), ("Pan Right", "arrow.right", .right), ("Pan Up", "arrow.up", .up), ("Pan Down", "arrow.down", .down)] {
      list.append(.item(title: name, symbol: symbol, action: .pan(direction)))
    }
    list.append(.header("My Moves"))
    // FX-PUNCH: his measured 18% move lives with his other measured moves. Its blur and color split are drawn by
    // the renderer, so it is a built-in move row (apply_move blur_punch_in), not a saved transform-only move.
    // SELFTEST HOOK (LP-C9 fail-first): EB_FAULT_FXP_NOROW=1 drops the row; unset in production.
    if ProcessInfo.processInfo.environment["EB_FAULT_FXP_NOROW"] != "1" {
      list.append(.item(title: "Blur punch-in", symbol: "camera.aperture", action: .move(.blurPunchIn)))
    }
    listedMoves = []; listedRefusal = nil
    do {
      guard let store = workspace?.movesStore else { throw MotionEditError.invalid("Saved moves aren't available here") }
      let saved = try store.load()
      if saved.isEmpty { list.append(.info("No saved moves yet")) }
      for move in saved { list.append(.item(title: move.name, symbol: "star", action: .saved(move.id))); listedMoves.append(move.id) }
    } catch {
      listedRefusal = String(describing: error)
      list.append(.info(listedRefusal ?? "Saved moves unavailable"))
    }
    list.append(.note("More effects come later, built with Claude."))
    rows = list
    if let s = selected, !rows.indices.contains(s) { selected = nil }
    resize()
  }
  /// Fits the list to its scroll view (no store read).
  func resize() {
    let height = rows.reduce(CGFloat(8)) { $0 + Self.height(of: $1) } + 8
    setFrameSize(NSSize(width: superview?.bounds.width ?? frame.width, height: max(superview?.bounds.height ?? 0, height)))
    needsDisplay = true
  }
  static func height(of row: Row) -> CGFloat {
    switch row { case .header: return 24; case .item: return rowHeight; case .note, .info: return 24 }
  }
  /// y of each row, top to bottom.
  private func frames() -> [CGRect] {
    var y: CGFloat = 8
    return rows.map { row in defer { y += Self.height(of: row) }; return CGRect(x: 0, y: y, width: bounds.width, height: Self.height(of: row)) }
  }
  override func draw(_ dirtyRect: NSRect) {
    NSColor(cgColor:Night.panel)!.setFill(); dirtyRect.fill()
    let labelAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor(cgColor:Night.text)!]
    let dim: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(cgColor:Night.textSecondary)!]
    let head: [NSAttributedString.Key: Any] = [.font: Night.labelFont(size:Night.labelSize) as NSFont, .kern:Night.labelTracking, .foregroundColor: NSColor(cgColor:Night.textSecondary)!]
    for (index, frame) in frames().enumerated() where frame.intersects(dirtyRect) {
      switch rows[index] {
      case .header(let title): (title.uppercased() as NSString).draw(in: CGRect(x: 14, y: frame.minY + 6, width: frame.width - 28, height: 16), withAttributes: head)
      case .note(let text), .info(let text): (text as NSString).draw(in: CGRect(x: 14, y: frame.minY + 4, width: frame.width - 28, height: 18), withAttributes: dim)
      case .item(let title, let symbol, _):
        if selected == index {
          NSColor(cgColor:Night.raised)!.setFill(); frame.fill()
          NSColor(cgColor:Night.gold)!.setFill()
          NSRect(x:frame.minX,y:frame.minY,width:1.5,height:frame.height).fill()
        }
        let image = RailIcons.symbol(symbol, fallback: "circle", label: title, size: 13)
        let tint = NSColor(cgColor:Night.textSecondary)!
        let icon = NSRect(x: 16, y: frame.minY + 5, width: 16, height: 16)
        image.lockFocus(); tint.set(); NSRect(origin: .zero, size: image.size).fill(using: .sourceAtop); image.unlockFocus()
        image.draw(in: icon)
        (title as NSString).draw(in: CGRect(x: 42, y: frame.minY + 5, width: frame.width - 56, height: 17), withAttributes: labelAttrs)
      }
    }
  }
  private var pressed: (index: Int, point: CGPoint)?
  override func mouseDown(with event: NSEvent) {
    pressed = nil
    guard willInteract?() ?? true else { return }
    let point = convert(event.locationInWindow, from: nil)
    guard let index = frames().firstIndex(where: { $0.contains(point) }), case .item(_, _, let action) = rows[index] else { return }
    selected = index; needsDisplay = true
    if event.clickCount == 2 { perform(action) } else { pressed = (index, point) }
  }
  /// B4: a press on a row that moves more than 5 pt starts a drag of that row (the Transitions grid's pattern).
  override func mouseDragged(with event: NSEvent) {
    guard let (index, start) = pressed, rows.indices.contains(index), case .item(let title, let symbol, let action) = rows[index] else { return }
    let point = convert(event.locationInWindow, from: nil)
    guard abs(point.x - start.x) + abs(point.y - start.y) > 5 else { return }
    pressed = nil
    guard let data = try? JSONEncoder().encode(KitPasteboardPayload(kind: action.dragKind)) else { return }
    let item = NSPasteboardItem()
    item.setData(data, forType: NSPasteboard.PasteboardType(KitPasteboardPayload.pasteboardType))
    if let sink = Self.proofDragSink { sink(item); return }
    let dragging = NSDraggingItem(pasteboardWriter: item)
    let image = RailIcons.symbol(symbol, fallback: "circle", label: title, size: 18)
    dragging.setDraggingFrame(CGRect(x: point.x - 12, y: point.y - 12, width: 24, height: 24), contents: image)
    beginDraggingSession(with: [dragging], event: event, source: self)
  }
  override func mouseUp(with event: NSEvent) { pressed = nil }
  func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
  /// Proof only (TWK-MOVE-DROP): set, a row drag hands its pasteboard item here instead of starting a system drag session,
  /// which a hidden check window can't run.
  static var proofDragSink: ((NSPasteboardItem) -> Void)?
  /// Exactly the menu action, on the current selection.
  func perform(_ action: EffectAction) { workspace?.applyEffect(action) }
  /// Proof access: the centre of the row with this title, in this view's coordinates.
  func proofCentre(of title: String) -> CGPoint? {
    guard let i = rows.firstIndex(where: { if case .item(let t, _, _) = $0 { return t == title }; return false }) else { return nil }
    let f = frames()[i]; return CGPoint(x: f.midX, y: f.midY)
  }
  var proofRowTitles: [String] { rows.map { switch $0 { case .header(let t), .note(let t), .info(let t): return t; case .item(let t, _, _): return t } } }
  var proofItemActions: [(String, EffectAction)] { rows.compactMap { if case .item(let t, _, let a) = $0 { return (t, a) }; return nil } }
}

@MainActor final class EffectsBrowserView: NSView {
  let scroll = NSScrollView(), list = EffectsListView(frame: .zero)
  weak var workspace: Workspace? { didSet { list.workspace = workspace } }
  var willInteract: (() -> Bool)? { didSet { list.willInteract = willInteract } }
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { false }
  override init(frame: NSRect) {
    super.init(frame: frame)
    scroll.documentView = list; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
    scroll.borderType = .noBorder; scroll.drawsBackground = true; scroll.backgroundColor = NSColor(cgColor:Night.panel)!
    addSubview(scroll)
  }
  required init?(coder: NSCoder) { fatalError("Programmatic effects") }
  func refresh() { list.rebuild() }
  override func layout() { super.layout(); scroll.frame = bounds; if list.rows.isEmpty { list.rebuild() } else { list.resize() } }
}

extension Workspace {
  /// An Effects row's action on the current selection: exactly the Moves-menu action (double-click, and B4's drop on a clip).
  func applyEffect(_ action: EffectAction) {
    switch action {
    case .move(let kind): applyMove(moveDefaults.request(kind))
    case .pan(let direction): applyMove(moveDefaults.request(.pan, direction: direction))
    case .saved(let id): applySavedMove(id: id)
    }
  }
}
