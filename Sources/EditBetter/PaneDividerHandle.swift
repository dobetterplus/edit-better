import AppKit
import EditBetterCore

/// The grab strip on the viewer/timeline line (Chris 10/4). EditorRoot adds it as its last subview
/// so it wins hit-testing, but only inside its own frame (`EditorPaneLayout.divider`, 10 pt centred
/// on the line): the viewer picture, the pane controls and the timeline control row keep every
/// click outside it. It draws the same hairline as the split dividers between the panes.
@MainActor final class PaneDividerHandle: NSView {
  /// The split view whose divider colour and thickness the hairline copies.
  weak var styleSource: NSSplitView?
  /// Pointer y in the superview's coordinates (EditorRoot: window-content points, y down).
  var pressed: ((_ pointerY: CGFloat, _ clickCount: Int) -> Void)?
  var dragged: ((_ pointerY: CGFloat) -> Void)?
  var released: (() -> Void)?
  override init(frame: NSRect) {
    super.init(frame: frame)
    addTrackingArea(
      NSTrackingArea(
        rect: .zero, options: [.cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self,
        userInfo: nil))
  }
  required init?(coder: NSCoder) { fatalError("Programmatic divider") }
  override var isFlipped: Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func cursorUpdate(with event: NSEvent) { NSCursor.resizeUpDown.set() }
  override func draw(_ dirtyRect: NSRect) {
    // The line itself is the strip's centre; the hairline sits just under the viewer row, the way
    // the split dividers sit between the panes.
    let thickness = styleSource?.dividerThickness ?? 1
    (styleSource?.dividerColor ?? .separatorColor).setFill()
    backingAlignedRect(
      NSRect(x: bounds.minX, y: bounds.midY, width: bounds.width, height: thickness),
      options: .alignAllEdgesNearest
    ).fill(using: .sourceOver)
  }
  override func mouseDown(with event: NSEvent) {
    NSCursor.resizeUpDown.set()
    pressed?(pointerY(event), event.clickCount)
  }
  override func mouseDragged(with event: NSEvent) {
    NSCursor.resizeUpDown.set()
    dragged?(pointerY(event))
  }
  override func mouseUp(with event: NSEvent) {
    released?()
    // A drag that ended past a clamp leaves the pointer off the strip: hand the cursor back.
    if !bounds.contains(convert(event.locationInWindow, from: nil)) { NSCursor.arrow.set() }
  }
  private func pointerY(_ event: NSEvent) -> CGFloat {
    (superview ?? self).convert(event.locationInWindow, from: nil).y
  }
}
