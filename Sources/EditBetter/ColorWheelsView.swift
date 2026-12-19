import AppKit
import EditBetterCore

@MainActor final class ColorWheelsView: NSView {
  weak var workspace: Workspace?
  var effect: Effect?, items: [TimelineItem] = []
  private var wheels: [ColorWheelControl] = []
  private var fields: [String: NSTextField] = [:], sliders: [String: ColorPreviewSlider] = [:]
  private var labels: [String: NSTextField] = [:]
  private var shownText: [String:String] = [:]
  private let extras = ["temperature", "tint", "hue", "exposure", "mix"]
  private var groupTiles:[NSRect]=[]
  private var controls:[String:InspectorColorControl]=[:], groups:[String:NSButton]=[:], resets:[String:NSButton]=[:]
  var contentHeight:CGFloat { wheelAreaHeight + 88 + 4*28 + CGFloat(workspace?.root.inspector.expandedWheelGroups.count ?? 0)*88 + 22 }
  private var singleColumn:Bool { bounds.width < 244 } // Two 110 pt wheels, 8 pt outer insets and an 8 pt gap.
  private var wheelAreaHeight:CGFloat { CGFloat(singleColumn ? 4 : 3) * 146 }
  func toggleGroup(_ zone:String) {
    guard let inspector=workspace?.root.inspector else { return }
    if !inspector.expandedWheelGroups.insert(zone).inserted { inspector.expandedWheelGroups.remove(zone) }
    needsLayout=true;inspector.editors.updateWheelsHeight();inspector.needsLayout=true
  }
  @objc private func groupChanged(_ sender:NSButton) { if let zone=sender.identifier?.rawValue { toggleGroup(zone) } }
  @objc private func groupReset(_ sender:NSButton) { if let zone=sender.identifier?.rawValue { reset(zone+".*") } }
  var wheelDiametersForProof:[CGFloat] { wheels.map(\.discDiameterForProof) }
  var wheelFramesForProof:[NSRect] { wheels.map(\.frame) }
  override var isFlipped: Bool { true }
  override init(frame: NSRect) {
    super.init(frame: frame)
    for zone in ["global", "shadows", "midtones", "highlights"] {
      let wheel = ColorWheelControl(frame: .zero); wheel.zone = zone
      wheel.begin = { [weak self] in self?.begin() }
      wheel.change = { [weak self] values in self?.preview(values) }
      wheel.end = { [weak self] commit in self?.finishInteraction(commit: commit) }
      wheel.reset = { [weak self] path in self?.reset(path) }
      wheels.append(wheel); addSubview(wheel)
      let group=NSButton(title:zone.capitalized,target:self,action:#selector(groupChanged(_:)))
      group.isBordered=false;group.alignment = .left;group.font = Night.labelFont(size:Night.labelSize) as NSFont;group.contentTintColor=InspectorStyle.title
      group.identifier=NSUserInterfaceItemIdentifier(zone);groups[zone]=group;addSubview(group)
      let resetButton=NSButton(title:"↺",target:self,action:#selector(groupReset(_:)))
      resetButton.identifier=group.identifier;resetButton.isBordered=false;resetButton.contentTintColor=InspectorStyle.dim;resets[zone]=resetButton;addSubview(resetButton)
      for suffix in ["brightness", "angle", "amount", "saturation"] {
        let path=zone+"."+suffix;field(path,title:suffix.capitalized)
        let range:ClosedRange<Double> = suffix == "brightness" ? -1...1 : suffix == "angle" ? -180...180 : suffix == "amount" ? 0...0.15 : 0...2
        let slider=ColorPreviewSlider(value:suffix == "saturation" ? 1 : 0,minValue:range.lowerBound,maxValue:range.upperBound,target:nil,action:nil)
        slider.began={ [weak self] in self?.begin() };slider.changed={ [weak self] value in self?.preview([path:.number(value)]) }
        slider.ended={ [weak self] commit in self?.finishInteraction(commit:commit) };slider.reset={ [weak self] in self?.reset(path) }
        sliders[path]=slider
        let control=InspectorColorControl(title:suffix.capitalized,slider:slider,field:fields[path] as! ColorNumberField,defaultValue:suffix == "saturation" ? WheelZone().saturation : 0,dial:suffix == "angle")
        labels[path]?.removeFromSuperview();controls[path]=control;addSubview(control)
      }
    }
    for path in extras {
      field(path, title: ["exposure": "Exposure", "temperature": "Temperature", "tint": "Tint", "hue": "Hue", "mix": "Mix"][path]!)
      let range: (Double, Double)
      switch path { case "exposure": range = (-4, 4); case "temperature": range = (2000, 15000); case "tint": range = (-100, 100); case "hue": range = (-180, 180); default: range = (0, 100) }
      let slider = ColorPreviewSlider(value: 0, minValue: range.0, maxValue: range.1, target: nil, action: nil)
      slider.isContinuous = true
      slider.began = { [weak self] in self?.begin() }
      slider.changed = { [weak self] value in self?.fields[path]?.stringValue = ColorControlValue.text(value); self?.preview([path: .number(value)]) }
      slider.ended = { [weak self] commit in self?.finishInteraction(commit: commit) }
      slider.reset = { [weak self] in self?.reset(path) }
      sliders[path] = slider
      let row=InspectorColorControl(title:labels[path]!.stringValue,slider:slider,field:fields[path] as! ColorNumberField,
        defaultValue:path == "temperature" ? WheelsParams().temperature : path == "mix" ? WheelsParams().mix : 0,dial:path == "hue")
      labels[path]?.removeFromSuperview();controls[path]=row;addSubview(row)
    }
    let order=["temperature","tint","hue","exposure"] + ["global","shadows","midtones","highlights"].flatMap { zone in
      ["brightness","angle","amount","saturation"].map { zone+"."+$0 }
    } + ["mix"]
    for (i,path) in order.enumerated() { fields[path]?.nextKeyView=fields[order[(i+1)%order.count]] }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic wheels") }
  private func field(_ path: String, title: String) {
    let label = NSTextField(labelWithString: title); label.font = .systemFont(ofSize: 10)
    let value = ColorNumberField(); InspectorStyle.field(value);InspectorStyle.label(label)
    value.target = self; value.action = #selector(numberChanged(_:)); value.identifier = NSUserInterfaceItemIdentifier(path)
    fields[path] = value; labels[path] = label; addSubview(label); addSubview(value)
  }
  func refresh(effect: Effect, items: [TimelineItem]) {
    if let session = workspace?.colorSession, session.effect.id == effect.id,
      Set(session.items.map(\.id)) == Set(items.map(\.id)) { return }
    self.effect = effect; self.items = items
    for (path, field) in fields {
      let value = ColorInspectorActions.value(effect: effect, items: items, path: path)
      if case .number(let number) = value { field.stringValue = ColorControlValue.text(number); sliders[path]?.actualValue = number; sliders[path]?.doubleValue = number }
      else {
        field.stringValue=""; field.placeholderString="Mixed"
        if case .number(let representative) = try? EffectPath.get(effect,path:path) {
          sliders[path]?.actualValue=representative; sliders[path]?.doubleValue=representative
        }
      }
      shownText[path] = field.stringValue
      (field as? ColorNumberField)?.resetEditTracking()
      field.isEnabled = workspace?.mutationsAllowed == true
      sliders[path]?.isEnabled = field.isEnabled
    }
    if case .colorWheels(let p) = effect.payload {
      for (wheel, zone) in zip(wheels, [p.global, p.shadows, p.midtones, p.highlights]) { wheel.value = zone; wheel.needsDisplay = true }
    }
  }
  override func layout() {
    super.layout()
    InspectorStyle.card(self)
    let size=max(110,(bounds.width-24)/2), pitch:CGFloat=146
    let positions:[CGPoint]=singleColumn
      ? (0..<4).map { CGPoint(x:(bounds.width-size)/2,y:CGFloat($0)*pitch) }
      : [CGPoint(x:(bounds.width-size)/2,y:0),CGPoint(x:8,y:pitch),CGPoint(x:(bounds.width-size)/2,y:2*pitch),CGPoint(x:bounds.width-size-8,y:pitch)]
    for (wheel,p) in zip(wheels,positions) { wheel.frame=NSRect(x:p.x,y:p.y,width:size,height:146) }
    var y=wheelAreaHeight;groupTiles=[]
    for path in extras where path != "mix" {
      controls[path]?.frame=NSRect(x:0,y:y,width:bounds.width,height:22);y+=22
    }
    for zone in ["global","shadows","midtones","highlights"] {
      let expanded=workspace?.root.inspector.expandedWheelGroups.contains(zone) == true
      groups[zone]?.attributedTitle=NSAttributedString(string:(expanded ? "⌄ " : "› ")+zone.uppercased(),attributes:[.font:Night.labelFont(size:Night.labelSize) as NSFont,.kern:Night.labelTracking,.foregroundColor:InspectorStyle.title])
      groups[zone]?.frame=NSRect(x:8,y:y+3,width:bounds.width-42,height:22)
      resets[zone]?.frame=NSRect(x:bounds.width-29,y:y+3,width:22,height:22)
      groupTiles.append(NSRect(x:0,y:y+3,width:bounds.width,height:22))
      y+=28
      for suffix in ["brightness","angle","amount","saturation"] {
        let path=zone+"."+suffix
        controls[path]?.isHidden = !expanded;fields[path]?.isHidden = !expanded
        controls[path]?.frame=NSRect(x:0,y:y,width:bounds.width,height:22)
        if expanded { y+=22 }
      }
    }
    controls["mix"]?.frame=NSRect(x:0,y:y,width:bounds.width,height:22)
  }
  override func draw(_ dirtyRect:NSRect) {
    super.draw(dirtyRect);NSColor(cgColor:Night.hairline)!.setFill()
    for rect in groupTiles { NSRect(x:rect.minX,y:rect.maxY-1,width:rect.width,height:1).fill() }
  }
  private func finishInteraction(commit: Bool) {
    if let session = workspace?.colorSession { session.finish(commit: commit) }
    else { workspace?.root.inspector.refreshLUTSection() }
  }
  func cancelInteraction() {
    for control in controls.values { control.cancelFieldScrub() }
    for wheel in wheels { wheel.cancelOperation(nil) }
    for slider in sliders.values { slider.cancelTracking() }
  }
  private func begin() { if let w = workspace, let effect { w.beginColor(effect: effect, items: items) } }
  func preview(_ values: [String: ParamValue]) {
    let pfk4 = PFK4Trace.enabled ? PFK4Trace.begin() : nil   // Night A I-3 check-only trace (off: one Bool test)
    workspace?.colorSession?.preview(values)
    if let pfk4 { PFK4Trace.wrote(pfk4, kind: .wheels) }
    for (path, value) in values {
      if case .number(let number) = value {
        fields[path]?.stringValue=ColorControlValue.text(number)
        shownText[path]=fields[path]?.stringValue
      }
    }
  }
  func fieldForProof(_ path: String) -> NSTextField? { fields[path] }
  /// The same hand action is callable by parity drives without synthesizing mouse events.
  func setValue(path: String, value: Double) {
    guard let effect else { return }
    workspace?.setColor(effect: effect, items: items, values: [path: .number(value)])
  }
  @objc private func numberChanged(_ sender: NSTextField) {
    guard let path = sender.identifier?.rawValue else { return }
    let current: Double?
    if let effect, case .number(let number) = ColorInspectorActions.value(effect: effect, items: items, path: path) { current=number }
    else { current=nil }
    guard let value = ColorControlValue.editedNumber(sender.stringValue,
      displayed: shownText[path] ?? "", current: current,didChange:(sender as? ColorNumberField)?.consumeEdit() == true) else { sender.stringValue=shownText[path] ?? ""; return }
    if path.hasSuffix("saturation"), value < 0 { sender.stringValue=shownText[path] ?? ""; workspace?.notice(EditError.invalid("Saturation must be zero or greater")); return }
    setValue(path: path, value: value)
  }
  private func reset(_ path: String) {
    guard let effect else { return }
    if path.hasSuffix(".puck") {
      let prefix = String(path.dropLast(4))
      workspace?.setColor(effect: effect, items: items, values: [prefix+"angle": .number(0), prefix+"amount": .number(0)])
    } else if path.hasSuffix(".*") {
      let prefix = String(path.dropLast(1))
      workspace?.setColor(effect: effect, items: items, values: [prefix+"brightness": .number(0), prefix+"angle": .number(0), prefix+"amount": .number(0), prefix+"saturation": .number(1)])
    } else {
      let value: Double = path == "temperature" ? 6504 : path == "mix" ? 100 : path.hasSuffix("saturation") ? 1 : 0
      setValue(path: path, value: value)
    }
  }
}

@MainActor final class ColorWheelControl: NSView {
  var zone = "global", value = WheelZone()
  var begin: (() -> Void)?, change: (([String: ParamValue]) -> Void)?, end: ((Bool) -> Void)?, reset: ((String) -> Void)?
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { true }
  /// B3 (Chris 10/18): the wheel grows with the inspector only up to its designed 166.5 pt size (radius 54). Wider, the disc
  /// and side arcs used to climb over the zone title (centre y 79 is fixed in a 146 pt tall wheel) and past the wheel's own
  /// bottom; at radius 54 the arcs end at y 18, below the title (y 2-15), and the drawing stays inside the 146 pt.
  private var radius: CGFloat { max(8,min((bounds.width-34)/2,min(bounds.width,166.5)*54/166.5)) }
  var discDiameterForProof:CGFloat { radius*2 }
  private var center: CGPoint { CGPoint(x: bounds.midX, y: 79) }
  private var part = "", start = CGPoint.zero, initial = WheelZone(), tracking = false, started = false
  private var gesture: ColorPointerGesture?, resetOnRelease: String?
  var arcLabelRects: [NSRect] {
    [NSRect(x:4,y:15,width:max(1,min(58,bounds.width/2-8)),height:2),NSRect(x:bounds.midX+4,y:15,width:max(1,min(58,bounds.width/2-8)),height:2)]
  }
  func arcPointForProof(side: Double, fraction: Double) -> CGPoint {
    let theta = -Double.pi/3 + fraction*2*Double.pi/3
    return CGPoint(x:center.x+CGFloat(side*cos(theta))*(radius+12),y:center.y-CGFloat(sin(theta))*(radius+12))
  }
  var dotRectsForProof: [NSRect] {
    let a=ColorWheelGeometry.periodicAngle(value.angle)*Double.pi/180
    let r=ColorWheelGeometry.displayAmount(value.amount)/0.15*Double(radius)
    var result=[NSRect(x:center.x+CGFloat(cos(a)*r)-4,y:center.y-CGFloat(sin(a)*r)-4,width:8,height:8)]
    for (side, fraction) in [(-1.0,min(2,max(0,value.saturation))/2),(1.0,(min(1,max(-1,value.brightness))+1)/2)] {
      let point=arcPointForProof(side:side,fraction:fraction)
      result.append(NSRect(x:point.x-4,y:point.y-4,width:8,height:8))
    }
    return result
  }
  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    let title=NSAttributedString(string:zone.uppercased(),attributes:[.font:Night.labelFont(size:Night.labelSize) as NSFont,.kern:Night.labelTracking,.foregroundColor:InspectorStyle.unit])
    title.draw(at:CGPoint(x:max(0,center.x-title.size().width/2),y:2))
    ("↺" as NSString).draw(at: CGPoint(x: bounds.width - 18, y: 124), withAttributes: [.foregroundColor: InspectorStyle.label])
    for n in 0..<120 {
      let a = CGFloat(n)*2 * .pi/120, b = CGFloat(n+1)*2 * .pi/120
      let wedge = NSBezierPath(); wedge.move(to: center)
      wedge.line(to: CGPoint(x: center.x+radius*cos(a), y: center.y-radius*sin(a)))
      wedge.line(to: CGPoint(x: center.x+radius*cos(b), y: center.y-radius*sin(b))); wedge.close()
      // The painted hue follows the same +Cb/right, +Cr/up direction as
      // the puck parameters; a conventional HSV wheel would rotate the labels.
      let r = 1.5748*sin(Double(a)), blue = 1.8556*cos(Double(a))
      let g = -(0.2126*r+0.0722*blue)/0.7152
      let low = min(r,g,blue), span = max(r,g,blue)-low
      NSColor(calibratedRed: CGFloat((r-low)/span)*0.72,
        green: CGFloat((g-low)/span)*0.72, blue: CGFloat((blue-low)/span)*0.72, alpha: 1).setFill(); wedge.fill()
    }
    let disc=NSBezierPath(ovalIn:NSRect(x:center.x-radius,y:center.y-radius,width:radius*2,height:radius*2))
    NSGradient(starting:NSColor.black.withAlphaComponent(0.9),ending:NSColor.clear)?.draw(in:disc,relativeCenterPosition:.zero)
    NSColor(calibratedWhite: 0.22, alpha: 0.8).setFill(); NSBezierPath(ovalIn: NSRect(x: center.x-radius*0.3, y: center.y-radius*0.3, width: radius*0.6, height: radius*0.6)).fill()
    let a = ColorWheelGeometry.periodicAngle(value.angle) * .pi/180, r = ColorWheelGeometry.displayAmount(value.amount)/0.15 * Double(radius)
    NSColor.white.setFill(); NSBezierPath(ovalIn: NSRect(x: center.x+CGFloat(cos(a)*r)-4, y: center.y-CGFloat(sin(a)*r)-4, width: 8, height: 8)).fill()
    for (side, amount) in [(-1.0, min(2,max(0,value.saturation))/2), (1.0, (min(1,max(-1,value.brightness))+1)/2)] {
      let arc = NSBezierPath()
      for n in 0...40 {
        let point = arcPointForProof(side:side,fraction:Double(n)/40)
        if n == 0 { arc.move(to: point) } else { arc.line(to: point) }
      }
      arc.lineWidth = 3; (side < 0 ? InspectorStyle.accent : InspectorStyle.dim).setStroke(); arc.stroke()
      let point=arcPointForProof(side:side,fraction:min(1,max(0,amount)))
      NSColor.white.setFill()
      let x=point.x, y=point.y
      let triangle=NSBezierPath();triangle.move(to:CGPoint(x:x+CGFloat(side)*4,y:y-4));triangle.line(to:CGPoint(x:x-CGFloat(side)*4,y:y));triangle.line(to:CGPoint(x:x+CGFloat(side)*4,y:y+4));triangle.close();triangle.fill()
    }
    let labelAttributes: [NSAttributedString.Key: Any] = [.font:NSFont.systemFont(ofSize:9), .foregroundColor:InspectorStyle.unit]
    if started && part != "puck" {
      let number=ColorControlValue.text(part == "brightness" ? value.brightness : value.saturation)
      (number as NSString).draw(in:NSRect(x:center.x-22,y:dotRectsForProof[part == "brightness" ? 2 : 1].midY-6,width:44,height:12),withAttributes:labelAttributes)
    }
    toolTip = "Brightness \(ColorControlValue.text(value.brightness)) · Saturation \(ColorControlValue.text(value.saturation)) · \(ColorControlValue.text(value.angle))° / \(ColorControlValue.text(value.amount))"
  }
  override func mouseDown(with event: NSEvent) {
    let p = convert(event.locationInWindow, from: nil)
    resetOnRelease=nil; started=false; tracking=false
    if p.y >= 122 && p.x >= bounds.width-24 { resetOnRelease=zone+".*";return }
    let titleSize=(zone.uppercased() as NSString).size(withAttributes:[.font:NSFont.boldSystemFont(ofSize:10)])
    if NSRect(x:max(0,center.x-titleSize.width/2),y:2,width:titleSize.width,height:titleSize.height).contains(p) { return }
    let dx=Double(p.x-center.x), dy=Double(center.y-p.y), d=hypot(dx,dy), arc=Double(radius+12)
    if abs(atan2(dy,abs(dx))) <= .pi/3 + 6/arc && d >= arc-6 { part = dx < 0 ? "saturation" : "brightness" }
    else if d <= Double(radius)+6 { part = "puck" }
    else { return }
    if event.clickCount >= 2 { resetOnRelease=zone+(part == "puck" ? ".puck" : "."+part); return }
    window?.makeFirstResponder(self); start=p; initial=value; tracking=true
    let kind: ColorPointerGesture.Kind
    if part == "puck" { kind = .puck(angle:value.angle,amount:value.amount,radius:Double(radius)) }
    else if part == "brightness" { kind = .scalar(initial:value.brightness,unitsPerPoint:(event.modifierFlags.contains(.option) ? 0.25 : 1)*2/Double(radius*2),range:-1...1,pinned:true) }
    else { kind = .scalar(initial:value.saturation,unitsPerPoint:2/Double(radius*2),range:0...2,pinned:true) }
    gesture=ColorPointerGesture(origin:p,kind:kind,fine:event.modifierFlags.contains(.option) && part != "brightness")
    // A press is inert, including Mixed selections and typed out-of-arc values.
  }
  override func mouseDragged(with event: NSEvent) {
    if tracking { update(convert(event.locationInWindow,from:nil)) }
  }
  override func mouseUp(with event: NSEvent) {
    if let path=resetOnRelease { resetOnRelease=nil; reset?(path); return }
    guard tracking else { return }
    update(convert(event.locationInWindow,from:nil))
    let commit=gesture?.changed == true
    tracking=false; gesture=nil
    if started { started=false; end?(commit) }
  }
  override func cancelOperation(_ sender: Any?) {
    resetOnRelease=nil
    guard tracking else { return }
    tracking=false; gesture=nil; value=initial
    if started { started=false; end?(false) }
    needsDisplay=true
  }
  private func update(_ point: CGPoint) {
    guard var gesture else { return }
    let gesturePoint = part == "puck" ? point : CGPoint(x:start.x+start.y-point.y,y:start.y)
    guard let next=gesture.update(gesturePoint) else { return }
    self.gesture=gesture
    guard gesture.changed || started else { return }
    if !started { started=true; begin?() }
    if part == "puck", let angle=next["angle"], let amount=next["amount"] {
      value.angle=angle; value.amount=amount
      change?([zone+".angle":.number(angle),zone+".amount":.number(amount)])
    } else if let next=next["value"] {
      if part == "brightness" { value.brightness=next } else { value.saturation=next }
      change?([zone+"."+part:.number(next)])
    }
    needsDisplay=true
  }
}
