import AppKit
import EditBetterCore

/// Editors share the same ColorEdits hand actions and live-preview sessions.
@MainActor final class ColorEffectEditors: NSView {
  weak var workspace: Workspace?
  let wheels = ColorWheelsView(frame: .zero), lut = CustomLUTSection(frame: .zero)
  let hueSat = ColorCurvesPanel(hueSat: true), curves = ColorCurvesPanel(hueSat: false)
  /// WO-07 L2-A: the keyer editor (IN-02) and a matte entry's mask section (IN-03).
  let keyerEditor = KeyerEditorView(frame: .zero), maskSection = MaskSection(frame: .zero)
  /// WO-09 L4b: the Night-B face editors (Blemish Fix, Skin Smoothing, Match Color).
  let healEditor = BlemishFixEditorView(frame: .zero), skinEditor = SkinSmoothEditorView(frame: .zero), matchEditor = MatchColorEditorView(frame: .zero)
  let message = NSTextField(wrappingLabelWithString: "Select an effect to edit it.")
  private let reset = NSButton(title: "Reset", target: nil, action: nil)
  private var selected: Effect?, items: [TimelineItem] = []
  var contentHeight: CGFloat = 70
  override var isFlipped: Bool { true }
  override init(frame: NSRect) {
    super.init(frame: frame)
    for v in [wheels, lut, hueSat, curves, keyerEditor, maskSection, healEditor, skinEditor, matchEditor, message, reset] { addSubview(v) }
    InspectorStyle.label(message);styleInspectorAction(reset)
    reset.target = self; reset.action = #selector(resetEntry)
  }
  required init?(coder: NSCoder) { fatalError("Programmatic editor host") }
  /// The ONE list of entries whose editor opens in the Color tab: the effects row shows its open icon and the Color tab
  /// keeps the entry selected (InspectorView.showTab). Every `refresh` arm below that shows an editor answers true here;
  /// the switch has no default, so a new kind cannot compile without a decision. The LUT entries edit inside their own row.
  static func opensEditor(_ payload: EffectPayload) -> Bool {
    switch payload {
    case .colorWheels, .hueSatCurves, .colorCurves, .keyer, .matte, .heal, .skinSmooth, .matchColor: return !(L4BFault.on("open-drop-skin") && payload.kind == "skin_smooth")   // planted bug for L4B-OPEN-C1's fail-first
    case .customLUT, .conversion, .look, .coreImage, .whitenTeeth: return false
    }
  }
  /// The colour corrections the Color tab's picker lists and falls back to.
  static let correctionKinds: Set<String> = ["color_wheels", "color_curves", "hue_sat_curves"]
  func refresh(_ effect: Effect?, items: [TimelineItem]) {
    selected = effect; self.items = items
    if effect.map({ e in if case .matte = e.payload { return false }; return !(maskSection.selectedMaskID.map { id in e.masks?.masks.contains { $0.id == id } ?? false } ?? false) }) ?? true { workspace?.root.viewer.maskOverlay.showMasks([], effectID: nil, items: []) }
    // WO-09 L4b (PL-L4B-5): the viewer's spot circles follow the selected Blemish Fix (its first piece); anything else clears them.
    if !L4BFault.on("show-none") { workspace?.root.viewer.faceOverlay.showSpots(effect.flatMap { e -> (itemID: UUID, effectID: UUID)? in
      let pieces = items.filter { i in i.effects.contains { $0.id == e.id } }
      guard case .heal = e.payload, let item = L4BFault.on("show-last") ? pieces.last : pieces.first else { return nil }
      return (itemID: item.id, effectID: e.id)
    }) }
    wheels.workspace = workspace; lut.workspace = workspace
    hueSat.workspace=workspace;curves.workspace=workspace
    keyerEditor.workspace=workspace;maskSection.workspace=workspace
    healEditor.workspace=workspace;skinEditor.workspace=workspace;matchEditor.workspace=workspace
    healEditor.host=workspace;skinEditor.host=workspace;matchEditor.host=workspace
    healEditor.seek = { [weak w = workspace] in w?.setPlayhead($0) }
    wheels.isHidden = true; lut.isHidden = true; hueSat.isHidden=true; curves.isHidden=true; message.isHidden = false; reset.isHidden = effect == nil
    keyerEditor.isHidden=true;maskSection.isHidden=true
    healEditor.isHidden=true;skinEditor.isHidden=true;matchEditor.isHidden=true
    if effect.map({ if case .heal = $0.payload { return false }; return true }) ?? true { healEditor.teardown() }
    contentHeight = 70
    guard let effect else { message.stringValue = "Select an effect to edit it."; return }
    switch effect.payload {
    case .colorWheels:
      wheels.isHidden = false; message.isHidden = true; contentHeight = wheels.contentHeight+30
      wheels.refresh(effect: effect, items: items)
    case .hueSatCurves:
      hueSat.isHidden=false;message.isHidden=true;contentHeight=hueSat.contentHeight+30
      hueSat.refresh(effect:effect,items:items)
    case .colorCurves:
      curves.isHidden=false;message.isHidden=true;contentHeight=curves.contentHeight+30
      curves.refresh(effect:effect,items:items)
    case .customLUT, .conversion:
      lut.isHidden = false; message.isHidden = true
      lut.selectedEffect = effect; lut.refresh();contentHeight=lut.contentHeight+35
    case .keyer:
      keyerEditor.isHidden=false;message.isHidden=true
      keyerEditor.refresh(effect:effect,items:items);contentHeight=keyerEditor.contentHeight+30
    case .matte:
      maskSection.isHidden=false;message.isHidden=true
      maskSection.refresh(effect:effect,items:items);contentHeight=maskSection.contentHeight+30
    case .heal:
      healEditor.isHidden=false;message.isHidden=true
      healEditor.refresh(effect:effect,items:items);contentHeight=healEditor.contentHeight+30
    case .whitenTeeth:
      message.stringValue="";contentHeight=0 // No editor: the row has its usual toggle and face-reading status.
    case .skinSmooth:
      skinEditor.isHidden=false;message.isHidden=true
      skinEditor.refresh(effect:effect,items:items);contentHeight=skinEditor.contentHeight+30
    case .matchColor:
      matchEditor.isHidden=false;message.isHidden=true
      matchEditor.refresh(effect:effect,items:items);contentHeight=matchEditor.contentHeight+30
    default: message.stringValue = "\(effect.name)\nControls for this effect are not available yet. You can enable, rename, reorder or delete it."
    }
    // WO-07 L2-B (IN-03): a selected mask of a NON-matte entry shows the section directly below that entry's own editor
    // (contentHeight = the editor's + the section's); with no mask selected every frame is L2-A's.
    hostsMask = false
    if let id = maskSection.selectedMaskID, message.isHidden, effect.payload.kind != "matte",
      ColorInspectorActions.commonMasks(effect: effect, items: items).contains(where: { $0.id == id }) {
      hostsMask = true; maskSection.isHidden = false
      maskSection.refresh(effect: effect, items: items); contentHeight += maskSection.contentHeight
    }
    needsLayout = true
  }
  /// True while `maskSection` sits below a non-matte entry's editor (L2-B).
  private(set) var hostsMask = false
  /// The shown editor (non-matte) the hosted section sits under.
  private var hostEditor: NSView? { [wheels, hueSat, curves, lut, keyerEditor, healEditor, skinEditor, matchEditor].first { !$0.isHidden } }
  /// L2-B: a shown editor whose height changes while shown (a wheel group, the single / two-column switch, Matte Tools)
  /// recomputes the host height: editor + 30 (+ 5 for the LUT section) + the hosted section, if any.
  func updateWheelsHeight() { if !wheels.isHidden { setHeight(wheels.contentHeight+30) } }
  func updateKeyerHeight() { if !keyerEditor.isHidden { setHeight(keyerEditor.contentHeight+30) } }
  private func setHeight(_ editor: CGFloat) {
    let height = editor + (hostsMask ? maskSection.contentHeight : 0)
    if contentHeight != height { contentHeight=height;needsLayout=true;workspace?.root.inspector.needsLayout=true }
  }
  override var needsDisplay: Bool { get { super.needsDisplay } set { LayoutSideEffects.noteDisplay(); super.needsDisplay = newValue } }
  override func layout() { LayoutSideEffects.during { layoutEditors() } }
  private func layoutEditors() {
    super.layout()
    reset.frame = NSRect(x: max(0,bounds.width-76), y: 0, width: 76, height: 25)
    wheels.frame = NSRect(x: 0, y: 30, width: bounds.width, height: wheels.contentHeight)
    updateWheelsHeight()
    wheels.frame.size.height=wheels.contentHeight
    lut.frame = NSRect(x: 0, y: 30, width: bounds.width, height: lut.contentHeight)
    hueSat.frame=NSRect(x:0,y:30,width:bounds.width,height:hueSat.contentHeight)
    curves.frame=NSRect(x:0,y:30,width:bounds.width,height:curves.contentHeight)
    keyerEditor.frame=NSRect(x:0,y:30,width:bounds.width,height:keyerEditor.contentHeight)
    if L4BFault.on("layout-shared-y") { wheels.frame.origin.y += 4 }
    healEditor.frame=NSRect(x:0,y:30,width:bounds.width,height:healEditor.contentHeight)
    skinEditor.frame=NSRect(x:0,y:30,width:bounds.width,height:skinEditor.contentHeight)
    matchEditor.frame=NSRect(x:0,y:30,width:bounds.width,height:matchEditor.contentHeight)
    let sectionY = hostsMask ? (hostEditor?.frame.maxY ?? 30) : 30
    maskSection.frame=NSRect(x:0,y:sectionY,width:bounds.width,height:maskSection.contentHeight)
    message.frame = NSRect(x: 0, y: 32, width: bounds.width, height: 65)
  }
  func cancelInteraction() { wheels.cancelInteraction(); lut.cancelInteraction(); hueSat.cancelInteraction(); curves.cancelInteraction(); keyerEditor.cancelInteraction(); maskSection.cancelInteraction(); healEditor.cancelInteraction(); skinEditor.cancelInteraction(); matchEditor.cancelInteraction() }
  @objc private func resetEntry() {
    guard let w = workspace, let effect = selected else { return }
    do { w.apply(.named("Reset " + effect.name, .batch(try ColorInspectorActions.targets(effect: effect, items: items).map { try ColorEdits.reset(items: [$0.0], effectID: $0.1, project: w.project) }))) }
    catch { w.notice(error) }
  }
}


@MainActor final class ColorCurvesPanel: NSView {
  weak var workspace:Workspace?
  private var effect:Effect?, items:[TimelineItem]=[]
  let graphs:[CurveEditorView]
  private let mix=ColorPreviewSlider(value:100,minValue:0,maxValue:100,target:nil,action:nil)
  private let mixLabel=NSTextField(labelWithString:"Mix (%)"), mixNumber=ColorNumberField()
  private let gateLabel=NSTextField(labelWithString:"Chroma gate"), gateNumber=ColorNumberField()
  private var mixControl:InspectorColorControl!, gateControl:InspectorColorControl!
  private var shown:[String:String]=[:]
  let hueSat:Bool
  var contentHeight:CGFloat { CGFloat(graphs.count)*175 + (hueSat ? 44 : 22) }
  override var isFlipped:Bool { true }
  init(hueSat:Bool) {
    self.hueSat=hueSat
    if hueSat {
      graphs=[
        CurveEditorView(title:"Hue vs Hue",path:"hue_vs_hue.points",x:0...360,y:-180...180,neutral:0,hue:true,skinMarker:true),
        CurveEditorView(title:"Hue vs Sat",path:"hue_vs_sat.points",x:0...360,y:0...2,neutral:1,hue:true),
        CurveEditorView(title:"Hue vs Luma",path:"hue_vs_luma.points",x:0...360,y:-0.25...0.25,neutral:0,hue:true),
        CurveEditorView(title:"Luma vs Sat",path:"luma_vs_sat.points",x:0...1,y:0...2,neutral:1),
        CurveEditorView(title:"Sat vs Sat",path:"sat_vs_sat.points",x:0...1,y:0...2,neutral:1)]
    } else {
      graphs=["Luma","Red","Green","Blue"].map { CurveEditorView(title:$0,path:$0.lowercased()+".points",x:0...1,y:0...1,neutral:0,identity:true) }
    }
    super.init(frame:.zero)
    for graph in graphs {
      addSubview(graph)
      graph.began={ [weak self] in self?.begin() }
      let path=graph.path
      graph.changed={ [weak self] points in self?.workspace?.colorSession?.preview([path:.points(points)]) }
      graph.ended={ [weak self] commit in self?.finish(commit) }
      graph.setPoints={ [weak self] points in self?.setPoints(path:path,points:points) }
    }
    InspectorStyle.card(self)
    InspectorStyle.label(mixLabel);InspectorStyle.label(gateLabel)
    InspectorStyle.field(mixNumber);InspectorStyle.field(gateNumber)
    InspectorSliderCell.install(on:mix,defaultValue:CurvesParams().mix)
    mix.began={ [weak self] in self?.begin() }
    mix.changed={ [weak self] value in self?.mixNumber.stringValue=ColorControlValue.text(value);self?.workspace?.colorSession?.preview(["mix":.number(value)]) }
    mix.ended={ [weak self] commit in self?.finish(commit) }
    mix.reset={ [weak self] in self?.setValue(path:"mix",value:100) }
    mixNumber.identifier=NSUserInterfaceItemIdentifier("mix");gateNumber.identifier=NSUserInterfaceItemIdentifier("chroma_gate")
    for field in [mixNumber,gateNumber] { field.target=self;field.action=#selector(numberChanged(_:)) }
    for view in [mix,mixLabel,mixNumber,gateLabel,gateNumber] { addSubview(view) }
    mixControl=InspectorColorControl(title:"Mix",slider:mix,field:mixNumber,defaultValue:CurvesParams().mix)
    mixLabel.removeFromSuperview();addSubview(mixControl)
    let gateSlider=ColorPreviewSlider(value:HueSatParams().chromaGate,minValue:HueSatParams.chromaGateRange.lowerBound,maxValue:HueSatParams.chromaGateRange.upperBound,target:nil,action:nil)
    gateSlider.began={ [weak self] in self?.begin() }
    gateSlider.changed={ [weak self] value in self?.gateNumber.stringValue=ColorControlValue.text(value);self?.workspace?.colorSession?.preview(["chroma_gate":.number(value)]) }
    gateSlider.ended={ [weak self] commit in self?.finish(commit) };gateSlider.reset={ [weak self] in self?.setValue(path:"chroma_gate",value:HueSatParams().chromaGate) }
    gateControl=InspectorColorControl(title:"Chroma gate",slider:gateSlider,field:gateNumber,defaultValue:HueSatParams().chromaGate)
    gateLabel.removeFromSuperview();addSubview(gateControl)
    gateControl.isHidden = !hueSat;gateNumber.isHidden = !hueSat
  }
  required init?(coder:NSCoder) { fatalError("Programmatic curves") }
  func refresh(effect:Effect,items:[TimelineItem]) {
    if let session=workspace?.colorSession,session.effect.id==effect.id,Set(session.items.map(\.id))==Set(items.map(\.id)) { return }
    self.effect=effect;self.items=items
    for graph in graphs {
      let value=ColorInspectorActions.value(effect:effect,items:items,path:graph.path)
      graph.mixed=value == nil
      if case .points(let points)=value ?? (try? EffectPath.get(effect,path:graph.path)) {
        graph.points=points.map { CurvePoint(x:$0[0],y:$0[1]) }.sorted { $0.x<$1.x }
      }
      graph.editable=workspace?.mutationsAllowed == true
    }
    for (path,field) in [("mix",mixNumber),("chroma_gate",gateNumber)] where path=="mix" || hueSat {
      if case .number(let value)=ColorInspectorActions.value(effect:effect,items:items,path:path) { field.stringValue=ColorControlValue.text(value) }
      else { field.stringValue="";field.placeholderString="Mixed" }
      shown[path]=field.stringValue;(field as? ColorNumberField)?.resetEditTracking();field.isEnabled=workspace?.mutationsAllowed == true
    }
    if case .number(let value)=try? EffectPath.get(effect,path:"mix") { mix.actualValue=value;mix.doubleValue=value }
    mix.isEnabled=mixNumber.isEnabled
    if hueSat,case .number(let value)=try? EffectPath.get(effect,path:"chroma_gate") { gateControl.slider.actualValue=value;gateControl.slider.doubleValue=value;gateControl.slider.isEnabled=gateNumber.isEnabled }
  }
  override func layout() {
    super.layout()
    for (i,graph) in graphs.enumerated() { graph.frame=NSRect(x:0,y:CGFloat(i)*175,width:bounds.width,height:170) }
    let y=CGFloat(graphs.count)*175
    mixControl.frame=NSRect(x:0,y:y,width:bounds.width,height:22)
    gateControl.frame=NSRect(x:0,y:y+22,width:bounds.width,height:22)
  }
  private func begin() { if let effect { workspace?.beginColor(effect:effect,items:items) } }
  private func finish(_ commit:Bool) {
    if let session=workspace?.colorSession { session.finish(commit:commit) }
    else { workspace?.root.inspector.refreshLUTSection() }
  }
  func setPoints(path:String,points:[[Double]]) {
    guard let effect else { return };workspace?.setColor(effect:effect,items:items,values:[path:.points(points)])
  }
  func setValue(path:String,value:Double) {
    guard let effect else { return };workspace?.setColor(effect:effect,items:items,values:[path:.number(value)])
  }
  @objc private func numberChanged(_ sender:NSTextField) {
    guard let effect,let path=sender.identifier?.rawValue else { return }
    let current:Double?
    if case .number(let value)=ColorInspectorActions.value(effect:effect,items:items,path:path) { current=value } else { current=nil }
    if let value=ColorControlValue.editedNumber(sender.stringValue,displayed:shown[path] ?? "",current:current,didChange:(sender as? ColorNumberField)?.consumeEdit() == true) { setValue(path:path,value:value) }
  }
  func cancelInteraction() { graphs.forEach { $0.cancelOperation(nil) };mixControl.cancelFieldScrub();gateControl.cancelFieldScrub();mix.cancelTracking();gateControl.slider.cancelTracking() }
}
