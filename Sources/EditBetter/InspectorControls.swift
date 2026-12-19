import AppKit
import EditBetterCore

@MainActor private var inspectorActionStateKey: UInt8 = 0

/// Flat inspector action chrome on the existing native button/pop-up. Menus and tracking stay AppKit's.
@MainActor func styleInspectorAction(_ button: NSButton, background: CGColor = Night.panel) {
  button.isBordered=false
  button.contentTintColor=NSColor(cgColor:Night.blueLight)!
  button.wantsLayer=true
  button.layer?.backgroundColor=background
  button.layer?.borderColor=Night.hairlineStrong
  button.layer?.borderWidth=1;button.layer?.cornerRadius=3
  guard !(button is NSPopUpButton), let cell=button.cell else { return }
  // Native clicks and programmatic button/cell state changes share this setter.
  let observation=cell.observe(\.state,options:[.initial,.new]) { [weak button] cell,_ in
    MainActor.assumeIsolated {
      let on=cell.state == .on
      button?.layer?.backgroundColor=on ? Night.raised : background
      button?.layer?.borderColor=on ? Night.gold : Night.hairlineStrong
      button?.layer?.borderWidth=on ? 1.5 : 1
    }
  }
  objc_setAssociatedObject(button,&inspectorActionStateKey,observation,.OBJC_ASSOCIATION_RETAIN_NONATOMIC)
}

/// Presentation-only cell. The existing slider still owns relative tracking, reset and commit.
@MainActor final class InspectorSliderCell: NSSliderCell {
  var defaultValue: Double = 0
  var trackColor = InspectorStyle.track
  var dial = false
  var dialCounterclockwise = false, dialZeroAtRight = false
  /// 89 pt at the standard 107 pt slider; a narrower slider (narrow inspector motion rows) keeps the
  /// same 9 pt ends, matching ColorPreviewSlider's own travel (bounds.width - 18).
  var trackWidth: CGFloat { max(1,(controlView?.bounds.width ?? 107)-18) }
  var trackForProof: NSRect { NSRect(x: 9, y: 10, width: trackWidth, height: 2) }
  func position(_ value: Double) -> CGFloat {
    CGFloat(min(1,max(0,(value-minValue)/max(0.000001,maxValue-minValue)))) * trackWidth + 9
  }
  var fillForProof: NSRect {
    let a = position(defaultValue), b = position(doubleValue)
    return NSRect(x: min(a,b),y: 10,width: abs(a-b),height: 2)
  }
  override func barRect(flipped: Bool) -> NSRect { trackForProof }
  override func knobRect(flipped: Bool) -> NSRect { NSRect(x: position(doubleValue)-4,y: 7,width: 8,height: 8) }
  override func drawBar(inside rect: NSRect, flipped: Bool) {
    if dial {
      InspectorStyle.dim.setFill(); NSBezierPath(ovalIn:NSRect(x:83,y:3,width:15,height:15)).fill()
      let a = doubleValue * .pi/180
      let dot:CGPoint
      if dialZeroAtRight { dot=CGPoint(x:90.5+CGFloat(cos(a))*4,y:10.5-CGFloat(sin(a))*4) }
      else if dialCounterclockwise { dot=CGPoint(x:90.5-CGFloat(sin(a))*4,y:10.5-CGFloat(cos(a))*4) }
      else { dot=CGPoint(x:90.5+CGFloat(sin(a))*4,y:10.5-CGFloat(cos(a))*4) }
      NSColor(cgColor:Night.ground)!.setFill();NSBezierPath(ovalIn:NSRect(x:dot.x-1.5,y:dot.y-1.5,width:3,height:3)).fill()
    } else {
      trackColor.setFill();trackForProof.fill()
      InspectorStyle.accent.setFill();fillForProof.fill()
    }
  }
  override func drawKnob(_ knobRect: NSRect) {
    guard !dial else { return }
    InspectorStyle.dim.setFill()
    let flipped=controlView?.isFlipped == true
    let base=flipped ? knobRect.minY : knobRect.maxY, shoulder=flipped ? knobRect.minY+4 : knobRect.maxY-4, tip=flipped ? knobRect.maxY : knobRect.minY
    let path=NSBezierPath();path.move(to:CGPoint(x:knobRect.minX,y:base))
    path.line(to:CGPoint(x:knobRect.maxX,y:base));path.line(to:CGPoint(x:knobRect.maxX,y:shoulder))
    path.line(to:CGPoint(x:knobRect.midX,y:tip));path.line(to:CGPoint(x:knobRect.minX,y:shoulder));path.close();path.fill()
  }
  static func install(on slider: NSSlider, defaultValue: Double, dial: Bool = false) {
    let lo=slider.minValue, hi=slider.maxValue, value=slider.doubleValue
    let cell=InspectorSliderCell();cell.minValue=lo;cell.maxValue=hi;cell.doubleValue=value
    cell.defaultValue=defaultValue;cell.dial=dial;cell.isContinuous=true
    let target=slider.target, action=slider.action, enabled=slider.isEnabled
    slider.cell=cell;slider.minValue=lo;slider.maxValue=hi;slider.doubleValue=value
    slider.target=target;slider.action=action;slider.isEnabled=enabled;slider.isContinuous=true
  }
}

/// Compose final colour classes; never replace their gesture or edit gate.
@MainActor final class InspectorColorControl: NSView, NSTextFieldDelegate {
  let slider: ColorPreviewSlider, field: ColorNumberField
  let label: NSTextField
  private let unit=NSTextField(labelWithString:"")
  // The existing motion field owns pointer hiding and Escape; the colour field stays the live text box.
  private let scrubber=MotionNumberField(frame:.zero)
  private var scrubStart=0.0
  private var fieldTracking=false
  var scrubCursorOperationsForProof:MotionNumberField.CursorOperations {
    get { scrubber.cursorOperations }
    set { scrubber.cursorOperations=newValue }
  }
  func cancelFieldScrub() { scrubber.cancelOperation(nil);fieldTracking=false }
  override func hitTest(_ point:NSPoint) -> NSView? {
    let hit=super.hitTest(point)
    if hit === field && field.currentEditor() == nil && field.isEnabled { return self }
    return hit
  }
  override func mouseDown(with event:NSEvent) {
    fieldTracking=true;scrubStart=slider.actualValue;scrubber.mouseDown(with:event)
  }
  override func mouseDragged(with event:NSEvent) { if fieldTracking { scrubber.mouseDragged(with:event) } }
  override func mouseUp(with event:NSEvent) {
    guard fieldTracking else { return };fieldTracking=false
    if scrubber.isScrubbing { scrubber.mouseUp(with:event) }
    else { scrubber.scrubCancelled();window?.makeFirstResponder(field);field.currentEditor()?.selectAll(nil) }
  }
  override func cancelOperation(_ sender:Any?) { cancelFieldScrub() }
  override var isFlipped: Bool { true }
  init(title: String, slider: ColorPreviewSlider, field: ColorNumberField, defaultValue: Double, dial: Bool = false) {
    self.slider=slider;self.field=field;label=NSTextField(labelWithString:title)
    super.init(frame:.zero);InspectorStyle.label(label);InspectorStyle.field(field)
    field.delegate=self
    unit.stringValue=title == "Temperature" ? "K" : ["Hue","Angle"].contains(title) ? "°" : title == "Mix" ? "%" : title == "Exposure" ? "stops" : ""
    InspectorSliderCell.install(on:slider,defaultValue:defaultValue,dial:dial)
    if title == "Angle" { (slider.cell as? InspectorSliderCell)?.dialZeroAtRight=true }
    // Night hairlineStrong retains the painted track/card contrast floor.
    addSubview(scrubber);scrubber.alphaValue=0
    scrubber.isEditable=false;scrubber.isSelectable=false
    InspectorStyle.label(unit);unit.textColor=InspectorStyle.unit
    for v in [label,slider,field,unit] as [NSView] { addSubview(v) }
    scrubber.scrubBegan={ [weak self] _ in
      guard let self,self.field.isEnabled else { return false }
      self.slider.began?();return true
    }
    scrubber.scrubMoved={ [weak self] _,dx,flags in
      guard let self else { return }
      let delta=dx*(self.slider.maxValue-self.slider.minValue)/89*(flags.contains(.shift) ? 10 : 1)
      let next=ColorWheelGeometry.relativeScalar(initial:self.scrubStart,delta:delta,range:self.slider.minValue...self.slider.maxValue,fine:flags.contains(.option),pinStart:false)
      self.slider.actualValue=next;self.slider.doubleValue=next;self.field.stringValue=ColorControlValue.text(next)
      self.slider.changed?(next)
    }
    scrubber.scrubEnded={ [weak self] _,commit in
      guard let self else { return }
      if !commit { self.slider.actualValue=self.scrubStart;self.slider.doubleValue=self.scrubStart;self.field.stringValue=ColorControlValue.text(self.scrubStart) }
      self.slider.ended?(commit)
    }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic colour row") }
  // Keep the final colour field's didChange gate while routing Tab from the visible box.
  func controlTextDidBeginEditing(_ notification:Notification) { field.controlTextDidBeginEditing(notification) }
  func controlTextDidChange(_ notification:Notification) { field.controlTextDidChange(notification) }
  func control(_ control:NSControl,textView:NSTextView,doCommandBy selector:Selector) -> Bool {
    let backwards=selector == #selector(NSResponder.insertBacktab(_:))
    guard backwards || selector == #selector(NSResponder.insertTab(_:)) else { return false }
    _=field.sendAction(field.action,to:field.target)
    if let next=backwards ? field.previousValidKeyView : field.nextValidKeyView { window?.makeFirstResponder(next) }
    return true
  }
  override func layout() {
    super.layout()
    let x=max(94,(bounds.width+15)*0.344-6)
    label.frame=NSRect(x:21,y:3,width:x-23,height:18)
    slider.frame=NSRect(x:x-9,y:0,width:107,height:22)
    // Reserve the complete numeric text and its separate unit, preserving a 4 pt track gap.
    let fieldX=x+93
    let unitWidth=unit.stringValue.isEmpty ? 0 : ceil(unit.cell?.cellSize.width ?? (unit.stringValue as NSString).size(withAttributes:[.font:unit.font!]).width+4)
    let fieldWidth=max(54,min(90,bounds.width-fieldX-(unitWidth == 0 ? 6 : unitWidth+8)))
    field.frame=NSRect(x:fieldX,y:1,width:fieldWidth,height:20)
    unit.frame=NSRect(x:field.frame.maxX+3,y:3,width:unitWidth,height:18)
    scrubber.frame=field.frame
  }
  var unitForProof:NSTextField { unit }
}

/// Holds the same live MotionNumberField and a relative slider using its existing scrub session.
@MainActor final class InspectorMotionControl: NSView {
  let slider: ColorPreviewSlider, field: MotionNumberField
  private var rotationDial:InspectorRotationDial?
  func endDialTracking() { rotationDial?.endTracking() }
  override var isFlipped: Bool { true }
  init(field: MotionNumberField, range: ClosedRange<Double>, defaultValue: Double, dial: Bool = false) {
    self.field=field;slider=ColorPreviewSlider(value:defaultValue,minValue:range.lowerBound,maxValue:range.upperBound,target:nil,action:nil)
    slider.actualValue=defaultValue
    super.init(frame:.zero);InspectorStyle.field(field)
    InspectorSliderCell.install(on:slider,defaultValue:defaultValue,dial:dial)
    if dial { (slider.cell as? InspectorSliderCell)?.dialCounterclockwise=true }
    addSubview(slider);addSubview(field)
    if dial { let view=InspectorRotationDial(slider:slider);rotationDial=view;addSubview(view) }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic motion row") }
  override func hitTest(_ point:NSPoint) -> NSView? {
    let hit=super.hitTest(point)
    // Only the painted dial claims a rotation gesture; its surrounding row stays inert.
    if rotationDial != nil && hit === slider { return self }
    return hit
  }
  override func layout() {
    super.layout()
    if bounds.width>=166 {
      // Unchanged standard geometry (330/372 inspectors): it already fits.
      let narrow=bounds.width<180,fieldX:CGFloat=narrow ? 98 : 102
      slider.isHidden=false;rotationDial?.isHidden=false
      slider.frame=NSRect(x:narrow ? -4 : 0,y:0,width:107,height:22)
      field.frame=NSRect(x:fieldX,y:1,width:max(68,min(80,bounds.width-fieldX)),height:20)
    } else {
      // Narrow inspector (~200-260 pt): the box keeps its full value and never runs under the
      // keyframe buttons; the slider takes what is left (its travel shrinks with it).
      let fieldWidth=min(bounds.width,min(68,max(52,bounds.width*0.48))), fieldX=bounds.width-fieldWidth
      field.frame=NSRect(x:fieldX,y:1,width:fieldWidth,height:20)
      // Under ~38 pt of room (inspector near its 200 pt floor) the slider/dial steps aside; the box still edits.
      if rotationDial != nil { slider.frame=NSRect(x:fieldX-100,y:0,width:107,height:22);slider.isHidden=fieldX<19 } // dial disc at 83...98
      else { slider.frame=NSRect(x:0,y:0,width:max(36,fieldX-2),height:22);slider.isHidden=fieldX-2<36 }
      rotationDial?.isHidden=slider.isHidden
    }
    rotationDial?.frame=slider.frame
  }
}

@MainActor final class InspectorKeyButton: NSButton {
  private var hovered=false, area:NSTrackingArea?
  private var rowHovered=false
  private var scrollObserver:NSObjectProtocol?
  /// Window-coordinate pointer; checks inject one (a hidden window has no real pointer).
  static var pointerForChecks:(() -> NSPoint?)?
  var showsHoverForProof:Bool { hovered || rowHovered }
  /// AppKit sends no exit when content scrolls away under a still pointer, so the '+' stayed lit.
  /// Re-derive both hover flags from where the pointer really is (button, or its 22 pt row band).
  func resyncHover() {
    guard let window, let superview else { return }
    let point=Self.pointerForChecks?() ?? window.mouseLocationOutsideOfEventStream
    let visible=superview.visibleRect
    let inRow=superview.convert(point,from:nil)
    let mine=convert(point,from:nil)
    let showing=visible.contains(inRow) && !isHiddenOrHasHiddenAncestor
    let nextHovered=showing && bounds.contains(mine)
    let nextRow=showing && inRow.y>=frame.minY-1 && inRow.y<frame.minY+21 && inRow.x>=0 && inRow.x<=superview.bounds.width
    if nextHovered != hovered || nextRow != rowHovered { hovered=nextHovered;rowHovered=nextRow;needsDisplay=true }
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver);self.scrollObserver=nil }
    guard window != nil, let clip=enclosingScrollView?.contentView else { return }
    clip.postsBoundsChangedNotifications=true
    scrollObserver=NotificationCenter.default.addObserver(forName:NSView.boundsDidChangeNotification,object:clip,queue:.main) { [weak self] _ in
      MainActor.assumeIsolated { self?.resyncHover() }
    }
  }
  override func updateTrackingAreas() {
    super.updateTrackingAreas();if let area { removeTrackingArea(area) }
    let next=NSTrackingArea(rect:bounds,options:[.mouseEnteredAndExited,.activeAlways,.inVisibleRect],owner:self)
    addTrackingArea(next);area=next
  }
  override func mouseEntered(with event:NSEvent) {
    if event.trackingArea?.userInfo?["row"] as? Bool == true { rowHovered=true } else { hovered=true }
    needsDisplay=true
  }
  override func mouseExited(with event:NSEvent) {
    if event.trackingArea?.userInfo?["row"] as? Bool == true { rowHovered=false } else { hovered=false }
    needsDisplay=true
  }
  override func draw(_ dirtyRect:NSRect) {
    let c=CGPoint(x:bounds.midX,y:bounds.midY), p=NSBezierPath()
    p.move(to:CGPoint(x:c.x,y:c.y-5));p.line(to:CGPoint(x:c.x+5,y:c.y))
    p.line(to:CGPoint(x:c.x,y:c.y+5));p.line(to:CGPoint(x:c.x-5,y:c.y));p.close()
    let activeHover=hovered || rowHovered
    let ink=isEnabled ? (title == "◇" ? (activeHover ? InspectorStyle.label : InspectorStyle.panel) : InspectorStyle.dim) : InspectorStyle.track
    ink.setStroke();p.lineWidth=1;p.stroke()
    InspectorStyle.dim.setFill()
    if title == "◆" { p.fill() }
    else if title == "◈" {
      NSGraphicsContext.saveGraphicsState();p.addClip()
      NSRect(x:c.x-5,y:c.y-5,width:5,height:10).fill()
      NSGraphicsContext.restoreGraphicsState()
    }
    if activeHover && isEnabled && title == "◇" {
      let plus=NSBezierPath();plus.move(to:CGPoint(x:c.x-2,y:c.y));plus.line(to:CGPoint(x:c.x+2,y:c.y))
      plus.move(to:CGPoint(x:c.x,y:c.y-2));plus.line(to:CGPoint(x:c.x,y:c.y+2));plus.stroke()
    }
  }
}

/// Displays the full stored title with a tail ellipsis; the menu's chosen name stays intact.
@MainActor final class InspectorLUTPopup: NSPopUpButton {
  override func draw(_ dirtyRect:NSRect) {
    InspectorStyle.panel.setFill()
    let outline=NSBezierPath(roundedRect:bounds.insetBy(dx:1,dy:2),xRadius:4,yRadius:4)
    outline.fill();InspectorStyle.track.setStroke();outline.lineWidth=1;outline.stroke()
    let style=NSMutableParagraphStyle();style.lineBreakMode = .byTruncatingTail
    ((titleOfSelectedItem ?? "") as NSString).draw(in:NSRect(x:7,y:4,width:max(1,bounds.width-31),height:18),withAttributes:[.font:NSFont.systemFont(ofSize:12),.foregroundColor:NSColor(cgColor:Night.blueLight)!, .paragraphStyle:style])
    ("⌄" as NSString).draw(at:CGPoint(x:bounds.width-16,y:3),withAttributes:[.font:NSFont.systemFont(ofSize:12),.foregroundColor:NSColor(cgColor:Night.blueLight)!])
  }
}

@MainActor final class InspectorCorrectionPopup: NSPopUpButton {
  var displayedTitle="Add Correction"
  var menuAnchorForProof:CGPoint { CGPoint(x:0,y:isFlipped ? bounds.maxY : bounds.minY) }
  override func mouseDown(with event:NSEvent) {
    guard isEnabled,let menu else { return }
    // An unpositioned menu drops below the control and measures its own item text.
    menu.popUp(positioning:nil,at:menuAnchorForProof,in:self)
  }
  override func draw(_ dirtyRect:NSRect) {
    InspectorStyle.track.setStroke()
    let outline=NSBezierPath(roundedRect:bounds.insetBy(dx:0.5,dy:1.5),xRadius:3,yRadius:3)
    outline.lineWidth=1;outline.stroke()
    let style=NSMutableParagraphStyle();style.lineBreakMode = .byTruncatingTail
    ((displayedTitle+" ⌄") as NSString).draw(in:NSRect(x:2,y:3,width:bounds.width-6,height:18),withAttributes:[.font:NSFont.systemFont(ofSize:12),.foregroundColor:NSColor(cgColor:Night.blueLight)!, .paragraphStyle:style])
  }
}

/// Field formatting is untouched. Only the displayed suffix and focus treatment differ.
@MainActor final class InspectorValueCell: NSTextFieldCell {
  private(set) var drawnTextForProof=""
  private(set) var drawnWidthForProof:CGFloat=0
  private(set) var textRectForProof=NSRect.zero
  override func draw(withFrame rect:NSRect,in controlView:NSView) {
    if let field=controlView as? NSTextField,field.currentEditor() != nil {
      NSColor(cgColor:Night.ground)!.setFill();NSBezierPath(roundedRect:rect.insetBy(dx:1,dy:1),xRadius:2,yRadius:2).fill()
      InspectorStyle.accent.setStroke();let border=NSBezierPath(roundedRect:rect.insetBy(dx:1,dy:1),xRadius:2,yRadius:2);border.lineWidth=2;border.stroke()
      super.draw(withFrame:rect,in:controlView)
      return
    }
    // Normal values fit in full. Retain an explicit overflow marker for the uncapped
    // hundreds-of-digits colour inputs that cannot fit at the specification's font size.
    let style=NSMutableParagraphStyle();style.alignment = .right;style.lineBreakMode = .byTruncatingTail
    let placeholder=stringValue.isEmpty ? placeholderString : nil
    let displayed=placeholder ?? stringValue
    let text=NSMutableAttributedString(string:displayed,attributes:[.font:font ?? NSFont.systemFont(ofSize:12),.foregroundColor:placeholder != nil ? InspectorStyle.unit : isEnabled ? ((controlView as? NSTextField)?.textColor ?? InspectorStyle.value) : InspectorStyle.dim,.paragraphStyle:style])
    if let space=stringValue.range(of:" ",options:.backwards) {
      text.addAttribute(.foregroundColor,value:InspectorStyle.unit,range:NSRange(space.lowerBound..<stringValue.endIndex,in:stringValue))
    }
    drawnTextForProof=displayed;drawnWidthForProof=text.size().width;textRectForProof=rect.insetBy(dx:2,dy:2)
    text.draw(in:textRectForProof)
  }
}

@MainActor final class InspectorCheckbox: NSButton {
  override func draw(_ dirtyRect:NSRect) {
    let rect=NSRect(x:2,y:(bounds.height-11)/2,width:11,height:11)
    let box=NSBezierPath(roundedRect:rect,xRadius:2,yRadius:2)
    if state != .off {
      (isEnabled ? InspectorStyle.accent : InspectorStyle.dim).setFill();box.fill();NSColor(cgColor:Night.onGold)!.setStroke()
      let mark=NSBezierPath();mark.lineWidth=1.3
      if state == .mixed { mark.move(to:CGPoint(x:rect.minX+2,y:rect.midY));mark.line(to:CGPoint(x:rect.maxX-2,y:rect.midY)) }
      else {
        let low=isFlipped ? rect.maxY-2 : rect.minY+2, high=isFlipped ? rect.minY+2 : rect.maxY-2
        mark.move(to:CGPoint(x:rect.minX+2,y:rect.midY));mark.line(to:CGPoint(x:rect.minX+4,y:low));mark.line(to:CGPoint(x:rect.maxX-2,y:high))
      }
      mark.stroke()
    } else { InspectorStyle.dim.setStroke();box.lineWidth=1;box.stroke() }
    if !title.isEmpty { (title as NSString).draw(in:NSRect(x:18,y:(bounds.height-17)/2,width:bounds.width-18,height:17),withAttributes:[.font:NSFont.systemFont(ofSize:12),.foregroundColor:InspectorStyle.label]) }
  }
}

/// The rotation dial composes the live slider/session, but tracks pointer angle rather than x travel.
@MainActor final class InspectorRotationDial: NSView {
  private let slider:ColorPreviewSlider
  private var previousAngle:Double?, accumulated=0.0, start=0.0, started=false, resetOnRelease=false
  private var center:CGPoint { CGPoint(x:90.5,y:10.5) }
  override var isFlipped:Bool { true }
  override var acceptsFirstResponder:Bool { true }
  init(slider:ColorPreviewSlider) { self.slider=slider;super.init(frame:.zero) }
  required init?(coder:NSCoder) { fatalError("Programmatic rotation dial") }
  override func hitTest(_ point:NSPoint) -> NSView? {
    let p=convert(point,from:superview)
    return slider.isEnabled && hypot(p.x-center.x,p.y-center.y)<=10 ? self : nil
  }
  private func angle(_ point:CGPoint) -> Double? {
    guard hypot(point.x-center.x,point.y-center.y)>0.5 else { return nil }
    return atan2(Double(center.x-point.x),Double(center.y-point.y))*180 / .pi
  }
  override func mouseDown(with event:NSEvent) {
    guard slider.isEnabled else { return }
    cancelOperation(nil);previousAngle=angle(convert(event.locationInWindow,from:nil))
    start=slider.actualValue;accumulated=0;resetOnRelease=event.clickCount>=2
    window?.makeFirstResponder(self)
  }
  private func update(_ event:NSEvent) {
    guard !resetOnRelease,let previous=previousAngle,let next=angle(convert(event.locationInWindow,from:nil)) else { return }
    var delta=next-previous
    if delta>180 { delta-=360 };if delta < -180 { delta+=360 }
    previousAngle=next;accumulated+=delta
    guard abs(accumulated)>0.000001 || started else { return }
    if !started { started=true;slider.began?() }
    slider.actualValue=start+accumulated;slider.doubleValue=slider.actualValue
    slider.changed?(slider.actualValue);slider.needsDisplay=true
  }
  func endTracking() { previousAngle=nil;resetOnRelease=false;started=false }
  override func mouseDragged(with event:NSEvent) { update(event) }
  override func mouseUp(with event:NSEvent) {
    guard previousAngle != nil else { return }
    if resetOnRelease { previousAngle=nil;resetOnRelease=false;slider.reset?();return }
    update(event);previousAngle=nil
    if started { started=false;slider.ended?(true) }
  }
  override func cancelOperation(_ sender:Any?) {
    previousAngle=nil;resetOnRelease=false
    if started { started=false;slider.actualValue=start;slider.doubleValue=start;slider.ended?(false);slider.needsDisplay=true }
  }
  override func viewWillMove(toWindow newWindow:NSWindow?) {
    if window !== newWindow { cancelOperation(nil) };super.viewWillMove(toWindow:newWindow)
  }
}
