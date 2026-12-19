import AppKit
import EditBetterCore

/// Recording measurements are points; these tokens are shared by every inspector tab.
@MainActor enum InspectorStyle {
  static func color(_ hex: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255)/255, green: CGFloat((hex >> 8) & 255)/255, blue: CGFloat(hex & 255)/255, alpha: 1)
  }
  static let panel = NSColor(cgColor: Night.panel)!, row = panel, card = panel
  static let label = NSColor(cgColor: Night.textControl)!, value = NSColor(cgColor: Night.text)!, unit = NSColor(cgColor: Night.textSecondary)!
  static let title = unit, dim = unit, accent = NSColor(cgColor: Night.blue)!
  static let gold = NSColor(cgColor: Night.gold)!, track = NSColor(cgColor: Night.hairlineStrong)!
  static let rowHeight: CGFloat = 22, headerHeight: CGFloat = 22
  static func label(_ field: NSTextField, heading: Bool = false) {
    field.font = heading ? Night.labelFont(size: Night.labelSize) as NSFont : .systemFont(ofSize: 12)
    field.textColor = heading ? title : label
    if heading {
      field.attributedStringValue = NSAttributedString(string: field.stringValue.uppercased(), attributes: [
        .font: field.font!, .foregroundColor: title, .kern: Night.labelTracking,
      ])
    }
    field.lineBreakMode = .byTruncatingTail
  }
  static func field(_ field: NSTextField) {
    if !(field.cell is InspectorValueCell) {
      let text=field.stringValue,target=field.target,action=field.action,editable=field.isEditable,selectable=field.isSelectable
      let cell=InspectorValueCell(textCell:text);cell.isEditable=editable;cell.isSelectable=selectable
      cell.isScrollable=true;cell.usesSingleLineMode=true
      field.cell=cell;field.target=target;field.action=action
    }
    field.font = .systemFont(ofSize: 12); field.textColor = value; field.alignment = .right
    field.isBordered = false; field.isBezeled = false; field.drawsBackground = false
    field.focusRingType = .exterior
  }
  static func card(_ view: NSView, selected: Bool = false, header: Bool = false) {
    view.wantsLayer = true
    guard let backing = view.layer else { return }
    backing.backgroundColor = panel.cgColor
    backing.cornerRadius = 0; backing.borderWidth = 0
    // One pair of autoresizing layers: geometry follows the backing layer, never draw().
    let chrome: CALayer
    if let existing = backing.sublayers?.first(where: { $0.name == "Night inspector row" }) {
      chrome = existing
    } else {
      chrome = CALayer(); chrome.name = "Night inspector row"
      chrome.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
      chrome.zPosition = 1
      let rule = CALayer(), edge = CALayer()
      rule.backgroundColor = Night.hairline
      rule.autoresizingMask = [.layerWidthSizable, .layerMaxYMargin]
      edge.backgroundColor = Night.gold
      edge.autoresizingMask = [.layerHeightSizable, .layerMaxXMargin]
      for layer in [chrome, rule, edge] {
        layer.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
      }
      chrome.addSublayer(rule); chrome.addSublayer(edge); backing.addSublayer(chrome)
    }
    chrome.isGeometryFlipped = view.isFlipped
    chrome.frame = backing.bounds
    chrome.sublayers?[0].frame = CGRect(x: 0, y: 0, width: backing.bounds.width, height: 1)
    // A selected effect owns its header, not the child mask rows below it.
    chrome.sublayers?[1].frame = CGRect(x: 0, y: 0, width: 1.5, height: min(headerHeight, backing.bounds.height))
    chrome.sublayers?[1].isHidden = !selected
  }
}

@MainActor final class InspectorNameField: NSTextField, NSTextFieldDelegate {
  var committed: ((String) -> Void)?, ended: (() -> Void)?
  private var original = ""
  override init(frame: NSRect) {
    super.init(frame: frame)
    isEditable = false; isSelectable = false; isBordered = false; drawsBackground = false
    delegate=self;target = self; action = #selector(finish); InspectorStyle.label(self)
  }
  required init?(coder: NSCoder) { fatalError("Programmatic name") }
  func beginRename() {
    original = stringValue; isEditable = true; isSelectable = true
    isBezeled = true; drawsBackground = true
    window?.makeFirstResponder(self); currentEditor()?.selectAll(nil)
  }
  override func mouseDown(with event: NSEvent) {
    if isEditable { super.mouseDown(with:event) } else if event.clickCount == 2 { beginRename() } else { superview?.mouseDown(with:event) }
  }
  override func mouseDragged(with event:NSEvent) { if isEditable { super.mouseDragged(with:event) } else { superview?.mouseDragged(with:event) } }
  override func mouseUp(with event:NSEvent) { if isEditable { super.mouseUp(with:event) } else { superview?.mouseUp(with:event) } }
  func controlTextDidEndEditing(_ notification:Notification) { finish() }
  func control(_ control:NSControl,textView:NSTextView,doCommandBy commandSelector:Selector) -> Bool {
    if commandSelector == #selector(NSResponder.cancelOperation(_:)) { cancelOperation(nil);return true };return false
  }
  @objc private func finish() {
    guard isEditable else { return };defer { ended?() }
    let text = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    isEditable = false; isSelectable = false; isBezeled = false; drawsBackground = false
    if !text.isEmpty && text != original { committed?(text) } else { stringValue = original }
  }
  override func cancelOperation(_ sender: Any?) {
    stringValue = original; isEditable = false; isSelectable = false; isBezeled = false; drawsBackground = false
    window?.makeFirstResponder(nil);ended?()
  }
}

/// A hover-only Hide/Show affordance; the owner stores collapse state in InspectorView.
@MainActor final class InspectorDisclosure: NSButton {
  var expanded = true { didSet { title = expanded ? "Hide ⌄" : "Show ⌄" } }
  private var area: NSTrackingArea?
  override init(frame: NSRect) {
    super.init(frame: frame); isBordered = false; font = .systemFont(ofSize: 11)
    contentTintColor = InspectorStyle.label; alphaValue = 0; title = "Hide ⌄"
  }
  required init?(coder: NSCoder) { fatalError("Programmatic disclosure") }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()

  }
  override func mouseEntered(with event: NSEvent) { alphaValue = 1 }
  override func mouseExited(with event: NSEvent) { alphaValue = 0 }
}

@MainActor final class InspectorTabButton: NSButton {
  var colorTab = false
  var selected = false { didSet { needsDisplay = true } }
  private var hover = false, area: NSTrackingArea?
  override func updateTrackingAreas() {
    super.updateTrackingAreas(); if let area { removeTrackingArea(area) }
    let tracking = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(tracking); area = tracking
  }
  override func mouseEntered(with event: NSEvent) { hover = true; needsDisplay = true }
  override func mouseExited(with event: NSEvent) { hover = false; needsDisplay = true }
  override func draw(_ dirtyRect: NSRect) {
    guard colorTab else { super.draw(dirtyRect); return }
    let center = CGPoint(x: bounds.midX, y: bounds.midY)
    for n in 0..<36 {
      let a = CGFloat(n) * .pi * 2/36, b = CGFloat(n+1) * .pi * 2/36
      let path = NSBezierPath(); path.move(to: center)
      func edge(_ angle: CGFloat) -> CGPoint {
        let vertices = [CGPoint(x: center.x, y: center.y+8),CGPoint(x: center.x-8, y: center.y-6),CGPoint(x: center.x+8,y: center.y-6)]
        let t = (angle / (.pi*2)) * 3, i = min(2,Int(t)), f = t-CGFloat(i)
        return CGPoint(x: vertices[i].x*(1-f)+vertices[(i+1)%3].x*f,y: vertices[i].y*(1-f)+vertices[(i+1)%3].y*f)
      }
      path.line(to: edge(a)); path.line(to: edge(b)); path.close()
      (selected || hover ? NSColor(calibratedHue:CGFloat(n)/36,saturation:0.8,brightness:0.9,alpha:1) : InspectorStyle.label).setFill();path.fill()
    }
  }
}
