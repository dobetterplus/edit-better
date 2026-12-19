import AppKit
import EditBetterCore

/// Geometry effects share the Effects cards, without a Color-editor disclosure.
@MainActor final class MoveRowView: NSView, NSTextFieldDelegate {
  weak var stack: EffectStackView?
  var itemID: UUID!
  private(set) var row: MoveRow!
  let name = InspectorNameField(frame: .zero)
  let enabled = InspectorCheckbox(checkboxWithTitle: "", target: nil, action: nil)
  let amount = NSTextField(), seconds = NSTextField(), duration = NSPopUpButton(), ease = NSPopUpButton()
  private let amountLabel = NSTextField(labelWithString: "Zoom amount"), durationLabel = NSTextField(labelWithString: "How long"), easeLabel = NSTextField(labelWithString: "Motion")
  private let warning = NSTextField(wrappingLabelWithString: ""), offset = NSTextField(labelWithString: "")
  private let hide = InspectorDisclosure(frame: .zero)
  private var hoverArea: NSTrackingArea?
  private var hasDuration = false, hasEase = false, hasAmount = false, whole = true, dragging = false
  var contentHeight: CGFloat {
    24 + (collapsed ? 0 : (hasAmount ? 24 : 0) + (hasDuration ? 24 : 0) + (hasEase ? 24 : 0)
      + (offset.stringValue.isEmpty ? 0 : 20) + (warning.stringValue.isEmpty ? 0 : 36))
  }
  private var collapsed: Bool { row.map { stack?.isCollapsed($0.id) == true } ?? false }
  override var isFlipped: Bool { true }
  override init(frame: NSRect) {
    super.init(frame: frame)
    InspectorStyle.card(self)
    enabled.target = self; enabled.action = #selector(toggle)
    hide.target = self; hide.action = #selector(toggleCollapse)
    name.committed = { [weak self] value in self?.change { $0.name = value } }
    for field in [amount, seconds] {
      InspectorStyle.field(field); field.delegate = self; field.target = self; field.action = #selector(commitNumber(_:))
    }
    amount.identifier = NSUserInterfaceItemIdentifier("move.amount")
    seconds.identifier = NSUserInterfaceItemIdentifier("move.seconds")
    duration.identifier = NSUserInterfaceItemIdentifier("move.duration"); ease.identifier = NSUserInterfaceItemIdentifier("move.ease")
    styleInspectorAction(duration);styleInspectorAction(ease)
    duration.addItems(withTitles: ["Whole clip", "Seconds"]); duration.target = self; duration.action = #selector(changeDuration)
    ease.target = self; ease.action = #selector(changeEase)
    for label in [amountLabel, durationLabel, easeLabel, offset, warning] { InspectorStyle.label(label) }
    warning.textColor = .systemYellow; warning.font = .systemFont(ofSize: 10)
    offset.font = .systemFont(ofSize: 10)
    for view in [name, enabled, hide, amount, seconds, duration, ease, amountLabel, durationLabel, easeLabel, warning, offset] { addSubview(view) }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic move row") }
  func show(_ value: MoveRow, item: UUID, warning message: String) {
    row = value; itemID = item; name.stringValue = value.name; enabled.state = value.enabled ? .on : .off
    hasAmount = false; hasDuration = false; hasEase = false
    if case .move(let request) = value.spec {
      hasAmount = true; hasDuration = request.kind != .punchIn && request.kind != .blurPunchIn; hasEase = request.kind == .pushIn || request.kind == .pan
      amountLabel.stringValue = request.kind == .pan ? "Amount" : "Zoom amount"
      amount.doubleValue = request.amount ?? (request.kind == .punchIn ? 116 : request.kind == .snapZoom ? 30 : request.kind == .pan ? 4 : request.kind == .blurPunchIn ? BlurPunchIn.defaultAmount : 10)
      let rate = stack?.workspace?.project.settings.frameRate ?? .ntsc
      switch request.duration {
      case .seconds(let n): whole = false; seconds.doubleValue = n
      case .wholeClip: whole = true
      case nil: whole = request.kind != .snapZoom; seconds.doubleValue = 6 * Double(rate.denominator) / Double(rate.numerator)
      }
      duration.selectItem(at: whole ? 0 : 1)
      let current = request.ease ?? .smooth
      ease.removeAllItems(); ease.addItems(withTitles: ["Smooth", "Snap"] + (current == .linear ? ["Linear"] : []))
      ease.selectItem(withTitle: current == .linear ? "Linear" : current == .easeOut ? "Snap" : "Smooth")
    }
    offset.stringValue = value.offset == .zero ? "" : "Starts \(Timecode.format(value.offset, rate: stack?.workspace?.project.settings.frameRate ?? .ntsc)) in"
    warning.stringValue = message
    let writable = stack?.workspace?.mutationsAllowed == true
    for control in [enabled, amount, seconds, duration, ease] as [NSControl] { control.isEnabled = writable }
    hide.expanded = !collapsed
    needsLayout = true
  }
  override func layout() {
    super.layout()
    enabled.frame = NSRect(x: 5, y: 1, width: 18, height: 20)
    name.frame = NSRect(x: 25, y: 2, width: max(30, bounds.width - 95), height: 18)
    hide.frame = NSRect(x: bounds.width - 67, y: 0, width: 65, height: 22)
    amountLabel.isHidden = collapsed || !hasAmount; amount.isHidden = amountLabel.isHidden
    durationLabel.isHidden = collapsed || !hasDuration; duration.isHidden = durationLabel.isHidden; seconds.isHidden = duration.isHidden || whole
    easeLabel.isHidden = collapsed || !hasEase; ease.isHidden = easeLabel.isHidden
    warning.isHidden = collapsed || warning.stringValue.isEmpty; offset.isHidden = collapsed || offset.stringValue.isEmpty
    var y: CGFloat = 24
    if hasAmount { amountLabel.frame = NSRect(x: 25, y: y + 3, width: 105, height: 18); amount.frame = NSRect(x: 136, y: y + 2, width: max(40, bounds.width - 150), height: 20); y += 24 }
    if hasDuration {
      durationLabel.frame = NSRect(x: 25, y: y + 3, width: 105, height: 18)
      duration.frame = NSRect(x: 132, y: y, width: max(70, bounds.width - 208), height: 24)
      seconds.frame = NSRect(x: bounds.width - 71, y: y + 2, width: 57, height: 20); y += 24
    }
    if hasEase { easeLabel.frame = NSRect(x: 25, y: y + 3, width: 105, height: 18); ease.frame = NSRect(x: 132, y: y, width: max(60, bounds.width - 146), height: 24); y += 24 }
    if !offset.stringValue.isEmpty { offset.frame = NSRect(x: 25, y: y, width: max(1, bounds.width - 39), height: 20); y += 20 }
    warning.frame = NSRect(x: 25, y: y, width: max(1, bounds.width - 39), height: 36)
  }
  override func draw(_ dirtyRect: NSRect) {
    InspectorStyle.row.setFill()
    NSRect(x:0,y:0,width:bounds.width,height:22).fill()
  }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let hoverArea { removeTrackingArea(hoverArea) }
    let area = NSTrackingArea(rect: NSRect(x: 0, y: 0, width: bounds.width, height: 22), options: [.mouseEnteredAndExited, .activeAlways], owner: hide)
    addTrackingArea(area); hoverArea = area
  }
  private func change(_ edit: (inout MoveRow) -> Void) {
    guard let w = stack?.workspace, var value = row, w.mutationsAllowed else { return }
    edit(&value)
    do { if let op = try MotionEdits.setMoveRow(value, items: [itemID], project: w.project) { try w.applyReporting(op) } }
    catch { w.motionRefused(error); stack?.refresh() }
  }
  private func request(_ edit: (inout MoveRequest) -> Void) {
    change { row in guard case .move(var value) = row.spec else { return }; edit(&value); row.spec = .move(value) }
  }
  @objc private func toggle() { change { $0.enabled = enabled.state == .on } }
  @objc private func toggleCollapse() { stack?.toggleCollapsed(row.id) }
  @objc private func commitNumber(_ sender: NSTextField) {
    guard let value = Double(sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)), value.isFinite else {
      stack?.workspace?.motionStatus("Enter a finite number for this move"); stack?.refresh(); return
    }
    if sender === amount { request { $0.amount = value } }
    else { request { $0.duration = .seconds(value) } }
  }
  func controlTextDidEndEditing(_ notification: Notification) { if let field = notification.object as? NSTextField { commitNumber(field) } }
  @objc private func changeDuration() {
    if duration.indexOfSelectedItem == 0 { request { $0.duration = .wholeClip } }
    else { request { $0.duration = .seconds(seconds.doubleValue > 0 ? seconds.doubleValue : 1) } }
  }
  @objc private func changeEase() { request { $0.ease = ease.titleOfSelectedItem == "Snap" ? .easeOut : ease.titleOfSelectedItem == "Linear" ? .linear : .smooth } }
  override func menu(for event: NSEvent) -> NSMenu? {
    let menu = NSMenu()
    for (title, action) in [("Reset", #selector(reset)), ("Remove", #selector(remove))] {
      let item = menu.addItem(withTitle: title, action: action, keyEquivalent: ""); item.target = self
      item.isEnabled = stack?.workspace?.mutationsAllowed == true
    }
    return menu
  }
  @objc private func reset() { change { $0 = $0.reset } }
  @objc private func remove() {
    guard let w = stack?.workspace else { return }
    do { if let op = try MotionEdits.removeMoveRow(row.id, items: [itemID], project: w.project) { try w.applyReporting(op) } }
    catch { w.motionRefused(error) }
  }
  override func mouseDown(with event: NSEvent) { dragging = false }
  override func mouseDragged(with event: NSEvent) { dragging = true }
  override func mouseUp(with event: NSEvent) {
    guard dragging, let stack, let w = stack.workspace else { return }; dragging = false
    let point = stack.convert(event.locationInWindow, from: nil)
    let target = stack.moveCardsForProof.first { point.y < $0.frame.midY }?.row.id
    do { if let op = try MotionEdits.reorderMoveRow(row.id, before: target, items: [itemID], project: w.project) { try w.applyReporting(op) } }
    catch { w.motionRefused(error) }
  }
}
