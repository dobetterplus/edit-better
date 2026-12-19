import AppKit
import EditBetterCore

@MainActor final class ScopeRegionOverlay:NSView {
  var pictureRect:() -> CGRect = { .zero }
  private var start=CGPoint.zero
  private var initial:ScopeRegion?
  private enum Drag { case create, move, corner(Int) }
  private var drag=Drag.create
  /// Foreman 10/4 (inspections L2-I2-01, L3I2-03): only a press that landed on the picture starts a drag; a rejected
  /// press never builds a box from a stale start point.
  private var armed=false
  override var isFlipped:Bool { true }
  override var acceptsFirstResponder:Bool { true }
  override func hitTest(_ point:NSPoint) -> NSView? {
    // Chris 12/12: while Match Color (or another face tool) waits for its click, the picture click is that tool's.
    if (superview as? ViewerView)?.faceOverlay.isArmed == true { return nil }
    return ScopeRegionStore.shared.enabled ? super.hitTest(point) : nil
  }
  private func normalized(_ point:CGPoint) -> CGPoint {
    let r=pictureRect()
    return CGPoint(x:min(1,max(0,(point.x-r.minX)/max(1,r.width))),y:min(1,max(0,(point.y-r.minY)/max(1,r.height))))
  }
  private func rect(_ box:ScopeRegion) -> CGRect {
    let r=pictureRect(); return CGRect(x:r.minX+box.x0*r.width,y:r.minY+box.y0*r.height,width:(box.x1-box.x0)*r.width,height:(box.y1-box.y0)*r.height)
  }
  override func mouseDown(with event:NSEvent) {
    ScopeProjectBinding.synchronize()
    window?.makeFirstResponder(self)
    armed=false
    let point=convert(event.locationInWindow,from:nil)
    // A press up to 24 pt outside the picture (e.g. in the letterbox just above a tightly framed forehead) starts the
    // box at the nearest picture edge (normalized() clamps); farther away it does nothing.
    guard pictureRect().insetBy(dx:-24,dy:-24).contains(point), !pictureRect().isEmpty else { return }
    start=normalized(point); initial=ScopeRegionStore.shared.region; drag = .create; armed=true
    // A stored box is MOVED only when it is small enough to aim at (under half the picture); otherwise a press inside it
    // draws a NEW box, so a leftover large box can never hijack Chris's forehead drag.
    // Corners always resize (Codex COORD-I3-01); Shift always draws a new box.
    if let box=initial, !event.modifierFlags.contains(.shift) {
      let r=rect(box), corners=[CGPoint(x:r.minX,y:r.minY),CGPoint(x:r.maxX,y:r.minY),CGPoint(x:r.maxX,y:r.maxY),CGPoint(x:r.minX,y:r.maxY)]
      if let corner=corners.firstIndex(where:{ hypot($0.x-point.x,$0.y-point.y) <= 10 }) { drag = .corner(corner) }
      else if r.contains(point), (box.x1-box.x0)*(box.y1-box.y0) < 0.5 { drag = .move }
    }
  }
  override func mouseUp(with event:NSEvent) { armed=false }
  override func mouseDragged(with event:NSEvent) {
    guard armed else { return }
    let p=normalized(convert(event.locationInWindow,from:nil)), dx=p.x-start.x,dy=p.y-start.y
    var a=start,b=p
    switch drag {
    case .create:break
    case .move:
      guard let box=initial else { return }
      let x=min(1-box.x1,max(-box.x0,dx)),y=min(1-box.y1,max(-box.y0,dy))
      a=CGPoint(x:box.x0+x,y:box.y0+y); b=CGPoint(x:box.x1+x,y:box.y1+y)
    case .corner(let n):
      guard let box=initial else { return }
      a=CGPoint(x:n == 0 || n == 3 ? box.x1 : box.x0,y:n < 2 ? box.y1 : box.y0); b=p
    }
    guard abs(a.x-b.x) > 0.001,abs(a.y-b.y) > 0.001 else { return }
    ScopeRegionStore.shared.set(ScopeRegion(x0:min(a.x,b.x),y0:min(a.y,b.y),x1:max(a.x,b.x),y1:max(a.y,b.y)))
    needsDisplay=true
  }
  override func keyDown(with event:NSEvent) {
    if event.keyCode == 53 { ScopeRegionStore.shared.setEnabled(false); needsDisplay=true } else { super.keyDown(with:event) }
  }
  override func draw(_ dirtyRect:NSRect) {
    ScopeProjectBinding.synchronize()
    guard ScopeRegionStore.shared.enabled,let box=ScopeRegionStore.shared.region else { return }
    let r=rect(box); NSColor.black.withAlphaComponent(0.7).setStroke(); let p=NSBezierPath(rect:r); p.lineWidth=3; p.stroke()
    NSColor.systemYellow.setStroke(); p.lineWidth=1; p.stroke()
    NSColor.systemYellow.setFill()
    for x in [r.minX,r.maxX] { for y in [r.minY,r.maxY] { CGRect(x:x-3,y:y-3,width:6,height:6).fill() } }
  }
}
