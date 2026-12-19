import AppKit
import EditBetterCore

/// Shared Hue/Sat and RGB editor. One gesture publishes one points path.
@MainActor final class CurveEditorView: NSView {
  let title: String, path: String
  let xRange: ClosedRange<Double>, yRange: ClosedRange<Double>, neutral: Double
  let hue: Bool, identity: Bool, skinMarker: Bool
  var points: [CurvePoint] = [] {
    didSet {
      // N2-L3-05: an external refresh (another clip/effect, Undo) keeps the highlight
      // (and Delete's target) only on a knot that still exists in the new curve.
      if !tracking { selected=restingSelection.flatMap { knot in points.firstIndex(of:knot) } }
      needsDisplay=true
    }
  }
  var mixed=false, editable=true
  var began: (() -> Void)?, changed: (([[Double]]) -> Void)?, ended: ((Bool) -> Void)?
  var setPoints: (([[Double]]) -> Void)?
  private var selected: Int?, gesture: CurvePointGesture?, original: [CurvePoint] = []
  private var working: [CurvePoint] = [], tracking=false, started=false, adding=false, deleting=false
  private var pendingReset=false
  private var restingSelection: CurvePoint?, justAdded: CurvePoint?
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { true }
  var graph: CGRect { CGRect(x:12,y:26,width:max(1,bounds.width-24),height:max(1,bounds.height-60)) }
  var axisLabelRectsForProof:[NSRect] {
    let font=NSFont.systemFont(ofSize:9),left=hue ? "0°" : "0",right=hue ? "360°" : "1"
    let a=(left as NSString).size(withAttributes:[.font:font]),b=(right as NSString).size(withAttributes:[.font:font])
    return [NSRect(x:graph.minX,y:bounds.height-16,width:a.width,height:a.height),NSRect(x:graph.maxX-b.width,y:bounds.height-16,width:b.width,height:b.height)]
  }
  init(title:String,path:String,x:ClosedRange<Double>,y:ClosedRange<Double>,neutral:Double,
    hue:Bool=false,identity:Bool=false,skinMarker:Bool=false) {
    self.title=title;self.path=path;self.xRange=x;self.yRange=y;self.neutral=neutral
    self.hue=hue;self.identity=identity;self.skinMarker=skinMarker
    super.init(frame:.zero)
    InspectorStyle.card(self)
    toolTip="Click to add · drag to move · Option for fine · double-click/Delete or drag outside to remove · Esc to cancel"
  }
  required init?(coder:NSCoder) { fatalError("Programmatic curve") }
  private func screen(_ p:CurvePoint) -> CGPoint {
    CGPoint(x:graph.minX+CGFloat((p.x-xRange.lowerBound)/(xRange.upperBound-xRange.lowerBound))*graph.width,
      y:graph.maxY-CGFloat((p.y-yRange.lowerBound)/(yRange.upperBound-yRange.lowerBound))*graph.height)
  }
  private func coordinate(_ p:CGPoint) -> CurvePoint {
    CurvePoint(x:max(xRange.lowerBound,min(xRange.upperBound-(hue ? 0.000001 : 0),xRange.lowerBound+Double((p.x-graph.minX)/graph.width)*(xRange.upperBound-xRange.lowerBound))),
      y:max(yRange.lowerBound,min(yRange.upperBound,yRange.lowerBound+Double((graph.maxY-p.y)/graph.height)*(yRange.upperBound-yRange.lowerBound))))
  }
  override func draw(_ dirtyRect:NSRect) {
    super.draw(dirtyRect)
    let attrs:[NSAttributedString.Key:Any]=[.font:Night.labelFont(size:Night.labelSize) as NSFont,.kern:Night.labelTracking,.foregroundColor:InspectorStyle.unit]
    (title.uppercased()+(mixed ? " · Mixed" : "") as NSString).draw(at:CGPoint(x:12,y:3),withAttributes:attrs)
    ("↺" as NSString).draw(at:CGPoint(x:bounds.width-24,y:2),withAttributes:attrs)
    NSColor(cgColor:Night.ground)!.setFill();graph.fill()
    let grid=NSBezierPath()
    for i in 0...4 {
      let x=graph.minX+CGFloat(i)/4*graph.width,y=graph.minY+CGFloat(i)/4*graph.height
      grid.move(to:CGPoint(x:x,y:graph.minY));grid.line(to:CGPoint(x:x,y:graph.maxY))
      grid.move(to:CGPoint(x:graph.minX,y:y));grid.line(to:CGPoint(x:graph.maxX,y:y))
    }
    NSColor(cgColor:Night.hairline)!.setStroke();grid.stroke()
    if skinMarker {
      let x=screen(CurvePoint(x:123,y:0)).x
      let line=NSBezierPath();line.move(to:CGPoint(x:x,y:graph.minY));line.line(to:CGPoint(x:x,y:graph.maxY))
      NSColor.systemOrange.withAlphaComponent(0.7).setStroke();line.stroke()
      ("Skin 123°" as NSString).draw(at:CGPoint(x:x+3,y:graph.minY+2),withAttributes:[.font:NSFont.systemFont(ofSize:9),.foregroundColor:NSColor.systemOrange])
    }
    let curve=NSBezierPath()
    for i in 0...200 {
      let x=xRange.lowerBound+Double(i)/200*(xRange.upperBound-xRange.lowerBound)
      let p=screen(CurvePoint(x:x,y:displayValue(x)))
      if i==0 { curve.move(to:p) } else { curve.line(to:p) }
    }
    NSGraphicsContext.saveGraphicsState();NSBezierPath(rect:graph).addClip()
    NSColor.controlAccentColor.setStroke();curve.lineWidth=1.5;curve.stroke()
    for (i,knot) in points.enumerated() {
      let p=screen(knot);(i==selected ? NSColor.systemOrange : NSColor.white).setFill()
      NSBezierPath(ovalIn:CGRect(x:p.x-4,y:p.y-4,width:8,height:8)).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    if hue {
      for i in 0..<180 {
        let a=Double(i)*2 * .pi/180,r=1.5748*sin(a),b=1.8556*cos(a),g = -(0.2126*r+0.0722*b)/0.7152
        let low=min(r,g,b),span=max(r,g,b)-low
        NSColor(calibratedRed:(r-low)/span,green:(g-low)/span,blue:(b-low)/span,alpha:0.85).setFill()
        CGRect(x:graph.minX+CGFloat(i)/180*graph.width,y:graph.maxY+4,width:graph.width/180+1,height:7).fill()
      }
    }
    for (label,rect) in zip(hue ? ["0°","360°"] : ["0","1"],axisLabelRectsForProof) {
      (label as NSString).draw(in:rect,withAttributes:[.font:NSFont.systemFont(ofSize:9),.foregroundColor:InspectorStyle.unit])
    }
  }
  // The engine's own spline (cyclic seam tangents, one-knot rules), so the drawn
  // curve is the rendered curve (N2-L3-05).
  private func displayValue(_ x:Double) -> Double {
    CurveEditing.value(points,at:x,hue:hue,identity:identity,neutral:neutral)
  }
  override func mouseDown(with event:NSEvent) {
    guard editable else { return };window?.makeFirstResponder(self)
    let p=convert(event.locationInWindow,from:nil)
    original=points;working=points.sorted { $0.x < $1.x };started=false;adding=false;deleting=false
    pendingReset=p.y<24 && p.x>bounds.width-30;tracking=pendingReset || graph.contains(p)
    let pairedClick=event.clickCount>=2, added=justAdded;justAdded=nil
    guard tracking,!pendingReset else { return }
    selected=working.indices.min { hypot(screen(working[$0]).x-p.x,screen(working[$0]).y-p.y)<hypot(screen(working[$1]).x-p.x,screen(working[$1]).y-p.y) }
    if let index=selected, hypot(screen(working[index]).x-p.x,screen(working[index]).y-p.y)>9 { selected=nil }
    // N2-L3-05: the second press of a double-click on empty graph space is not a
    // second action (it neither adds again nor deletes the point the first press added).
    if pairedClick && (selected == nil || selected.map { working[$0] } == added) { tracking=false;selected=nil;return }
    if selected == nil {
      // N2-I1-03 / N2-L3-01: the new knot sits ON the current curve, so adding changes
      // nothing in the picture; only a drag moves it (relative). Empty RGB curves
      // seed identity endpoints first.
      guard let next=CurveEditing.adding(working,x:coordinate(p).x,hue:hue,identity:identity,neutral:neutral) else { tracking=false;return }
      working=next.points;selected=working.firstIndex(of:next.knot);adding=true
    }
    guard let index=selected else { return }
    deleting=event.clickCount>=2 && !adding
    gesture=CurvePointGesture(origin:p,initial:working[index],graph:graph,xRange:xRange,yRange:yRange,fine:event.modifierFlags.contains(.option))
    needsDisplay=true
  }
  private func update(_ p:CGPoint) {
    guard tracking,!pendingReset,!deleting,let index=selected,var gesture else { return }
    let epsilon=0.000001
    let lower=index>0 ? working[index-1].x+epsilon : xRange.lowerBound
    let upper=index+1<working.count ? working[index+1].x-epsilon : xRange.upperBound-(hue ? epsilon : 0)
    guard let knot=gesture.update(p,lowerX:lower,upperX:upper) else { return }
    self.gesture=gesture;working[index]=knot
    if !started { started=true;began?() }
    points=working;changed?(working.map { [$0.x,$0.y] })
  }
  override func mouseDragged(with event:NSEvent) { update(convert(event.locationInWindow,from:nil)) }
  override func mouseUp(with event:NSEvent) {
    guard tracking else { return }
    let p=convert(event.locationInWindow,from:nil)
    if pendingReset { tracking=false;pendingReset=false;restingSelection=nil;selected=nil;setPoints?([]);return }
    update(p)
    if deleting || (gesture?.crossedThreshold == true && !graph.contains(p)) {
      if let index=selected { working.remove(at:index);selected=nil }
    }
    let next=working.map { [$0.x,$0.y] }
    let commit=working != original
    restingSelection=selected.flatMap { working.indices.contains($0) ? working[$0] : nil }
    justAdded=adding && commit ? restingSelection : nil
    tracking=false;gesture=nil
    if started {
      points=working;changed?(next);ended?(commit)
    } else if commit { setPoints?(next) }
    started=false;adding=false;deleting=false;needsDisplay=true
  }
  override func keyDown(with event:NSEvent) {
    if event.keyCode==53 { cancelOperation(nil) }
    else if event.keyCode==51 || event.keyCode==117 {
      guard editable,!tracking,let index=selected,points.indices.contains(index) else { return }
      var next=points;next.remove(at:index);selected=nil;restingSelection=nil;setPoints?(next.map { [$0.x,$0.y] })
    } else { super.keyDown(with:event) }
  }
  override func cancelOperation(_ sender:Any?) {
    guard tracking else { return }
    tracking=false;gesture=nil;restingSelection=nil;points=original;selected=nil
    if started { started=false;ended?(false) }
    needsDisplay=true
  }
}
