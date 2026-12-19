import AppKit
import EditBetterCore

// WO-06 Night B lane 2 (amendment LP-01..LP-09, LR-02): the rail icons, the lower-right pane that holds Effects,
// Transitions and the Claude placeholder, its grab strip, and the Workspace entry points for opening, closing and
// the focus handoff. The pane never keeps keyboard focus: every click first hands focus to the timeline (LP-07b).

/// The tooltips of the rail and tool icons (LR-02). They carry the old button's key hint.
enum RailTips {
  static let select = "Tools: Select (A)", blade = "Tools: Blade (B)", trim = "Tools: Trim (T)", position = "Tools: Position (P)"
  static let snapping = "Snapping (N)", skimming = "Skimming (S)", fit = "Zoom to Fit (⇧Z)", appearance = "Clip Appearance"
  static let effects = "Effects (⌘5)", transitions = "Transitions (⌃⌘5)", claude = "Claude (⌃⌥C)"
  static let all: [String] = [select, blade, trim, position, snapping, skimming, fit, appearance, effects, transitions, claude]
}

/// Icons: SF Symbols with a listed fallback, the bow-tie drawn in code, and the Claude mark from the app's resources.
enum RailIcons {
  /// (symbol, fallback) per control, from LR-02. Which one actually loaded is reported by `loaded`.
  static let table: [(String, String, String)] = [
    ("select", "cursorarrow", "arrow.up.left"), ("blade", "scissors", "line.diagonal"),
    ("trim", "arrow.left.and.right", "arrow.left.arrow.right"), ("position", "hand.point.up.left", "hand.raised"),
    ("snapping", "arrow.right.and.line.vertical.and.arrow.left", "arrow.right.to.line"),
    ("skimming", "slider.horizontal.below.rectangle", "line.3.horizontal"),
    ("fit", "arrow.down.left.and.arrow.up.right", "arrow.up.left.and.arrow.down.right"),
    ("appearance", "film", "rectangle.grid.1x2"), ("effects", "camera.filters", "sparkles"),
    ("transitions", "rectangle.on.rectangle", "rectangle.on.rectangle"), ("claude", "sparkle", "sparkle"),
  ]
  /// Which symbol name loads on this Mac for each control (never empty: falls back, then to a drawn square).
  static var loaded: [String: String] {
    var result: [String: String] = [:]
    for (key, name, fallback) in table {
      result[key] = NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil ? name
        : NSImage(systemSymbolName: fallback, accessibilityDescription: nil) != nil ? fallback : "drawn"
    }
    return result
  }
  static func symbol(_ name: String, fallback: String, label: String, size: CGFloat = 15) -> NSImage {
    let config = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
    if let image = NSImage(systemSymbolName: name, accessibilityDescription: label)?.withSymbolConfiguration(config) { image.isTemplate = true; return image }
    if let image = NSImage(systemSymbolName: fallback, accessibilityDescription: label)?.withSymbolConfiguration(config) { image.isTemplate = true; return image }
    let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
      NSColor.black.setFill(); NSBezierPath(rect: rect.insetBy(dx: 3, dy: 3)).fill(); return true
    }
    image.isTemplate = true; image.accessibilityDescription = label
    return image
  }
  static func named(_ key: String) -> NSImage {
    let row = table.first { $0.0 == key } ?? (key, "square", "square")
    switch key {
    case "transitions": return bowTie
    case "claude": return claudeMark
    default: return symbol(row.1, fallback: row.2, label: key)
    }
  }
  /// The transition band's bow-tie (WO-06 section 9.2): two triangles meeting in the middle.
  static let bowTie: NSImage = {
    let image = NSImage(size: NSSize(width: 18, height: 14), flipped: false) { r in
      NSColor.black.setFill()
      let path = NSBezierPath()
      path.move(to: NSPoint(x: 0.5, y: 0.5)); path.line(to: NSPoint(x: r.midX, y: r.midY)); path.line(to: NSPoint(x: 0.5, y: r.maxY - 0.5)); path.close()
      path.move(to: NSPoint(x: r.maxX - 0.5, y: 0.5)); path.line(to: NSPoint(x: r.midX, y: r.midY)); path.line(to: NSPoint(x: r.maxX - 0.5, y: r.maxY - 0.5)); path.close()
      path.fill()
      NSBezierPath(rect: NSRect(x: 0, y: 0, width: 18, height: 14)).addClip()
      return true
    }
    image.isTemplate = true; image.accessibilityDescription = "Transitions"
    return image
  }()
  /// The Claude mark (Chris 10/18, D7): the official orange spark, Resources/ClaudePanel/claude-mark.png (64 px copy of the
  /// published mark already on the Mac). NOT a template, so it stays Claude orange whatever tint the rail gives its buttons.
  /// Exact dominant orange in the non-template toolbar mark: Resources/ClaudePanel/claude-mark.png.
  static let claudeOrange = NSColor(srgbRed: 217.0 / 255, green: 119.0 / 255, blue: 87.0 / 255, alpha: 1)
  static let claudeMark: NSImage = {
    let url = ClaudeSession.panelResource("claude-mark.png")
    guard let image = NSImage(contentsOf: url) else {
      NSLog("Edit Better: Claude mark missing at %@; showing the sparkle symbol", url.path)
      return symbol("sparkle", fallback: "sparkle", label: "Claude")
    }
    image.size = NSSize(width: 16, height: 16); image.isTemplate = false; image.accessibilityDescription = "Claude"
    return image
  }()
}

/// The vertical grab strip on the timeline / pane line (10 pt wide, the PaneDividerHandle pattern, rotated).
@MainActor final class LowerPaneDividerHandle: NSView {
  /// Pointer x in the superview's coordinates (EditorRoot: window-content points).
  var pressed: ((_ pointerX: CGFloat, _ clickCount: Int) -> Void)?
  var dragged: ((_ pointerX: CGFloat) -> Void)?
  var released: (() -> Void)?
  override init(frame: NSRect) {
    super.init(frame: frame)
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
  }
  required init?(coder: NSCoder) { fatalError("Programmatic divider") }
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { false }
  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func cursorUpdate(with event: NSEvent) { NSCursor.resizeLeftRight.set() }
  override func draw(_ dirtyRect: NSRect) {
    NSColor(cgColor: Night.hairline)!.setFill()
    backingAlignedRect(NSRect(x: bounds.midX - 0.5, y: bounds.minY, width: 1, height: bounds.height), options: .alignAllEdgesNearest).fill(using: .sourceOver)
  }
  override func mouseDown(with event: NSEvent) { NSCursor.resizeLeftRight.set(); pressed?(pointerX(event), event.clickCount) }
  override func mouseDragged(with event: NSEvent) { NSCursor.resizeLeftRight.set(); dragged?(pointerX(event)) }
  override func mouseUp(with event: NSEvent) {
    released?()
    if !bounds.contains(convert(event.locationInWindow, from: nil)) { NSCursor.arrow.set() }
  }
  private func pointerX(_ event: NSEvent) -> CGFloat { (superview ?? self).convert(event.locationInWindow, from: nil).x }
}

/// LP-H1: the Claude slot. A placeholder today; WO-08 installs its panel view with `install`.
@MainActor final class ClaudeSlotView: NSView {
  private let mark = NSImageView(), line = NSTextField(labelWithString: "Claude arrives in step 3.")
  private(set) var installed: NSView?
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { false }
  var willInteract: (() -> Bool)?
  override init(frame: NSRect) {
    super.init(frame: frame)
    mark.image = RailIcons.claudeMark; mark.contentTintColor = .secondaryLabelColor; mark.imageScaling = .scaleProportionallyUpOrDown
    line.font = .systemFont(ofSize: 12); line.textColor = .secondaryLabelColor; line.alignment = .center
    addSubview(mark); addSubview(line)
  }
  required init?(coder: NSCoder) { fatalError("Programmatic claude slot") }
  var placeholderVisible: Bool { !mark.isHidden }
  var placeholderText: String { line.stringValue }
  /// Replaces the placeholder with WO-08's panel view, pinned to all four edges.
  func install(_ content: NSView) {
    installed?.removeFromSuperview()
    installed = content
    mark.isHidden = true; line.isHidden = true
    content.translatesAutoresizingMaskIntoConstraints = false
    addSubview(content)
    NSLayoutConstraint.activate([
      content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
      content.topAnchor.constraint(equalTo: topAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }
  override func layout() {
    super.layout()
    mark.frame = NSRect(x: bounds.midX - 14, y: max(10, bounds.midY - 38), width: 28, height: 28)
    line.frame = NSRect(x: 12, y: mark.frame.maxY + 8, width: max(10, bounds.width - 24), height: 18)
  }
  /// WO-08 C1: a bare click hands the keyboard to the timeline ONLY while the placeholder shows; once the panel is
  /// installed, a click in the conversation never pulls focus out of Claude's input (the pane header still does).
  override func mouseDown(with event: NSEvent) { if installed == nil { _ = willInteract?() } }
}

/// One container, three children, only the open one shown (LP-07). Dark like the left browser, square, no cards.
@MainActor final class LowerRightPane: NSView {
  static let headerHeight: CGFloat = 28
  let effects = EffectsBrowserView(frame: .zero), transitions = TransitionsBrowserView(frame: .zero), claudeSlot = ClaudeSlotView(frame: .zero)
  private let header = NSTextField(labelWithString: "")
  private let headerBar = NSView(), headerMark = NSImageView()
  private var headerModel: NSPopUpButton?, headerNew: NSButton?
  private(set) var shown: LowerPane?
  /// Called before ANY click in the pane acts (LP-07b). false = a text field refused to let go: do nothing.
  var willInteract: () -> Bool = { true } {
    didSet { effects.willInteract = willInteract; transitions.willInteract = willInteract; claudeSlot.willInteract = willInteract }
  }
  weak var workspace: Workspace? { didSet { effects.workspace = workspace; transitions.workspace = workspace } }
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { false }
  override var mouseDownCanMoveWindow: Bool { false }
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.backgroundColor = Night.panel
    headerMark.image = RailIcons.claudeMark; headerMark.imageScaling = .scaleProportionallyDown
    headerBar.addSubview(headerMark)
    header.font = .boldSystemFont(ofSize: 12); header.textColor = .labelColor
    headerBar.wantsLayer = true
    addSubview(headerBar)
    for v in [header, effects, transitions, claudeSlot] as [NSView] { addSubview(v) }
    isHidden = true
    show(nil)
  }
  required init?(coder: NSCoder) { fatalError("Programmatic pane") }
  func show(_ pane: LowerPane?) {
    shown = pane
    isHidden = pane == nil
    effects.isHidden = pane != .effects; transitions.isHidden = pane != .transitions; claudeSlot.isHidden = pane != .claude
    header.stringValue = pane?.title ?? ""
    header.textColor = pane == .claude ? NSColor(cgColor: Night.text)! : .labelColor
    header.font = pane == .claude ? Night.labelFont(size: 13) as NSFont : .boldSystemFont(ofSize: 12)
    headerBar.layer?.backgroundColor = pane == .claude ? Night.panel : nil
    headerMark.isHidden = pane != .claude
    headerModel?.isHidden = pane != .claude; headerNew?.isHidden = pane != .claude
    if pane == .effects { effects.refresh() }
    needsLayout = true
  }
  /// Adopt the actual panel controls once. LIVEVIEW/foreman owns the single production call.
  func installClaudeHeaderControls(model: NSPopUpButton, new: NSButton) {
    guard headerModel == nil else { return }
    headerModel = model; headerNew = new
    headerBar.addSubview(model); headerBar.addSubview(new)
    model.isHidden = shown != .claude; new.isHidden = shown != .claude
    needsLayout = true
  }
  override func layout() {
    super.layout()
    headerBar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: Self.headerHeight - 1)
    let wordWidth = ceil(header.intrinsicContentSize.width) + 4
    header.frame = shown == .claude
      ? NSRect(x: 34, y: 5, width: wordWidth, height: 20)
      : NSRect(x: 12, y: 6, width: max(10, bounds.width - 24), height: 18)
    headerMark.frame = NSRect(x: 12, y: (headerBar.bounds.height - 16) / 2, width: 16, height: 16)
    if let model = headerModel, let new = headerNew {
      let newWidth = max(44, ceil(new.intrinsicContentSize.width))
      new.frame = NSRect(x: bounds.width - 8 - newWidth, y: (headerBar.bounds.height - 24) / 2, width: newWidth, height: 24)
      let available = max(0, new.frame.minX - 6 - (34 + wordWidth + 8))
      let modelWidth = min(max(90, ceil(model.intrinsicContentSize.width)), available)
      model.frame = NSRect(x: new.frame.minX - 6 - modelWidth, y: (headerBar.bounds.height - 24) / 2, width: modelWidth, height: 24)
    }
    let content = NSRect(x: 0, y: Self.headerHeight, width: bounds.width, height: max(0, bounds.height - Self.headerHeight))
    effects.frame = content; transitions.frame = content; claudeSlot.frame = content
  }
  override func draw(_ dirtyRect: NSRect) {
    NSColor(cgColor: Night.panel)!.setFill(); bounds.fill()
    NSColor(cgColor: Night.hairline)!.setFill()
    NSRect(x: 0, y: Self.headerHeight - 1, width: bounds.width, height: 1).fill()
  }
  override func mouseDown(with event: NSEvent) { _ = willInteract() }
}

extension Workspace {
  /// LP-07b: a click on a pane row, header, divider or any rail / tool / pane icon first hands the keyboard to the timeline,
  /// exactly like a click in the timeline. AppKit then ends a field edit through the existing policy (the field commits ONE
  /// undo step, or an invalid value reverts with its reason). false = the field refused to resign: the caller does nothing.
  @discardableResult func handOffFocusToTimeline() -> Bool {
    guard let responder = window.firstResponder else { return window.makeFirstResponder(root.timeline) }
    if responder === root.timeline { return true }
    return window.makeFirstResponder(root.timeline)
  }
  /// The View menu items and the three pane keys (LP-09): one toggle, after the focus handoff. A refused handoff = no toggle.
  func toggleLowerPane(_ pane: LowerPane) {
    guard handOffFocusToTimeline() else { return }
    root.showLowerPane(LowerPane.toggle(current: root.openLowerPane, pressed: pane))
  }
  /// LP-09, called first thing in `key`: a pane key toggles exactly once per press (key-up and repeats are swallowed).
  func lowerPaneKey(_ event: NSEvent, down: Bool) -> Bool {
    guard let pane = LowerPane.key(for: Self.editorKey(event)) else { return false }
    if down, !event.isARepeat { toggleLowerPane(pane) }
    return true
  }
}
