import AppKit
import EditBetterCore

@MainActor final class BreadcrumbView: NSView {
  weak var workspace: Workspace?
  private let scroll = NSScrollView(), row = NSView()
  override init(frame: NSRect) {
    super.init(frame: frame)
    scroll.scrollerStyle = .overlay
    scroll.drawsBackground = false
    scroll.hasHorizontalScroller = true
    scroll.autohidesScrollers = true
    scroll.documentView = row
    addSubview(scroll)
  }
  required init?(coder: NSCoder) { fatalError("Programmatic breadcrumb") }
  override func layout() {
    super.layout()
    scroll.frame = bounds
  }
  func refresh() {
    for view in row.subviews { view.removeFromSuperview() }
    guard let w = workspace, let path = try? Breadcrumbs.path(w.project) else { return }
    var x: CGFloat = 0
    for segment in path {
      if segment.depth > 0 {
        let arrow = NSTextField(labelWithString: "›")
        arrow.frame = CGRect(x: x, y: 4, width: 12, height: 18)
        row.addSubview(arrow)
        x += 14
      }
      let button = NSButton(title: segment.name, target: self, action: #selector(navigate(_:)))
      button.tag = segment.depth
      button.bezelStyle = .inline
      button.font = .systemFont(ofSize: 11)
      button.sizeToFit()
      button.frame = CGRect(x: x, y: 2, width: button.frame.width, height: 22)
      row.addSubview(button)
      x += button.frame.width + 3
    }
    row.frame = CGRect(x: 0, y: 0, width: x, height: 26)
  }
  @objc func navigate(_ sender: NSButton) {
    guard let w = workspace else { return }
    do {
      if let op = try Breadcrumbs.back(project: w.project, to: sender.tag) {
        w.apply(op, navigation: true)
      }
    } catch { w.notice(error) }
  }
}
@MainActor final class StableSplitView: NSSplitView {
  override var dividerColor: NSColor { NSColor(cgColor: Night.hairline)! }
  var enforceFrames: (() -> Void)?
  override func adjustSubviews() {
    // Chris 12/12: dragging the WINDOW's edge is also a mouse drag; only a divider drag may resize panes.
    if NSApp.currentEvent?.type == .leftMouseDragged, window?.inLiveResize != true {
      super.adjustSubviews()
      return
    }
    if let enforceFrames { enforceFrames() } else { super.adjustSubviews() }
  }
  override func layout() {
    super.layout()
    enforceFrames?()
  }
}
