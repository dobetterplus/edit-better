import AppKit
import EditBetterCore

@MainActor final class InspectorView: NSView, NSTextFieldDelegate {
  weak var workspace: Workspace?
  let name = NSTextField(labelWithString: "Inspector"),
    detail = NSTextField(wrappingLabelWithString: "Select a clip to inspect its audio."),
    role = NSPopUpButton(),
    volume = VolumePreviewSlider(value: 0, minValue: -96, maxValue: 12, target: nil, action: nil),
    volumeLabel = NSTextField(labelWithString: "0 dB"),
    volumeNumber = NSTextField(string: "0")
  private var boxes: [NSButton] = []
  enum Tab: Int { case video, color, audio }
  private(set) var selectedTab: Tab = .video
  var collapsedEffects = Set<UUID>(), collapsedSections = Set<MotionSection>(), expandedWheelGroups = Set<String>()
  private let tabs = [InspectorTabButton(), InspectorTabButton(), InspectorTabButton()]
  var targetedCorrectionID:UUID?
  var colorTabAnchor:NSView { tabs[1] }
  var effectsCollapsed=false
  private let duration = NSTextField(labelWithString: "")
  let correctionPopup = InspectorCorrectionPopup(), correctionEnabled = InspectorCheckbox(checkboxWithTitle:"",target:nil,action:nil)
  private let correctionHeader = NSView(), correctionName = InspectorNameField(frame:.zero)
  private let viewPopup = NSPopUpButton()
  private var hasColorSelection = false
  // WO-06 lane 2: the Transition and Title panels and the Audio tab's fade rows.
  enum KitMode { case none, transition, title }
  private(set) var kitMode: KitMode = .none
  let transitionPanel = TransitionInspector(frame: .zero), titlePanel = TitleInspector(frame: .zero), audioKit = AudioKitSection(frame: .zero)
  /// WO-08 H10 (S0-B): lane 2-B's caption editor and lane 3b's motion-graphic section. Each lane's view decides when it
  /// shows (`isHidden`) and how tall it is (`contentHeight`); the inspector stacks the visible ones under its content.
  let captionEditor = CaptionEditorView(frame: .zero), motionGraphicSection = MotionGraphicSection(frame: .zero)
  private var audioKitShown = false
  /// Night B (AF-04): the diamond and arrows under Volume, and what the plan last said.
  let volumeKeys = VolumeKeyRow(frame: .zero)
  private(set) var volumeKeyPlan: VolumeKeyRowPlan?
  private var lastVolumeKeyUpdate = DispatchTime(uptimeNanoseconds: 0)
  /// The knob's value when the mouse went down; nil outside a gesture.
  private var volumeGestureStart: Double?
  func showTab(_ tab: Tab) {
    selectedTab=tab;refresh()
    if tab == .color, !(effectStack.selectedEffectForProof.map { ColorEffectEditors.opensEditor($0.payload) } ?? false) {
      if let correction=effectStack.effectsForProof.first(where:{ ColorEffectEditors.correctionKinds.contains($0.payload.kind) }) { effectStack.select(correction.id) }
      else { targetedCorrectionID=nil;editors.refresh(nil,items:[]);refreshCorrectionHeader() }
    }
    needsLayout=true
  }
  @objc private func tabChanged(_ sender: NSButton) { if let tab=Tab(rawValue:sender.tag) { showTab(tab) } }
  @objc private func correctionChanged(_ sender:Any?) {
    guard let item=(sender as? NSMenuItem) ?? correctionPopup.selectedItem else { return }
    if let id=item.representedObject as? UUID { selectEffect(id) }
    else {
      switch item.tag {
      case 1: workspace?.addColorCorrection(kind:"color_wheels")
      case 2: workspace?.addColorCorrection(kind:"color_curves")
      case 3: workspace?.addColorCorrection(kind:"hue_sat_curves")
      case 4: workspace?.addCustomLUT()
      case 5: workspace?.addColorCorrection(kind:"conversion")
      case 6: beginCorrectionRename()
      default: break
      }
    }
  }
  func beginCorrectionRename() {
    guard let effect=effectStack.selectedEffectForProof else { return }
    correctionName.stringValue=effect.name;correctionName.isHidden=false;correctionPopup.isHidden=true
    correctionName.committed = { [weak self] text in
      self?.effectStack.rename(effect,name:text);self?.correctionName.isHidden=true;self?.correctionPopup.isHidden=false
    }
    correctionName.ended={ [weak self] in self?.correctionName.isHidden=true;self?.correctionPopup.isHidden=false }
    correctionName.beginRename()
  }
  @objc private func enabledChanged() {
    if let effect=effectStack.selectedEffectForProof { effectStack.setEnabled(effect,correctionEnabled.state != .off) }
  }
  func correctionMenu() -> NSMenu {
    let menu=NSMenu();menu.autoenablesItems=false;menu.minimumWidth=187;menu.font = .systemFont(ofSize:12)
    func add(_ title:String,tag:Int=0,id:UUID?=nil,enabled:Bool=true) {
      let item=menu.addItem(withTitle:title,action:#selector(correctionChanged(_:)),keyEquivalent:"")
      item.target=self;item.tag=tag;item.representedObject=id;item.isEnabled=enabled
      if id == effectStack.selectedID && id != nil { item.state = .on }
    }
    let corrections=effectStack.effectsForProof.filter { ColorEffectEditors.correctionKinds.contains($0.payload.kind) }
    if !corrections.isEmpty {
      add("CORRECTIONS",enabled:false)
      for effect in corrections { add(effect.name,id:effect.id) }
      menu.addItem(.separator());add("Rename Correction…",tag:6,enabled:effectStack.selectedEffectForProof != nil)
      menu.addItem(.separator())
    }
    add("ADD CORRECTION",enabled:false)
    let writable=hasColorSelection && workspace?.mutationsAllowed == true
    add("+Color Wheels",tag:1,enabled:writable);add("+Color Curves",tag:2,enabled:writable)
    add("+Hue/Saturation Curves",tag:3,enabled:writable);menu.addItem(.separator())
    add("+Custom LUT…",tag:4,enabled:writable);add("+Edit Better Conversion",tag:5,enabled:writable)
    return menu
  }
  var correctionHeaderForProof:NSView { correctionHeader }
  private func refreshCorrectionHeader() {
    correctionPopup.menu=correctionMenu()
    let effect=effectStack.selectedEffectForProof
    if let effect, let item=correctionPopup.itemArray.first(where: { ($0.representedObject as? UUID) == effect.id }) {
      correctionPopup.select(item)
    } else { correctionPopup.selectItem(withTitle:"ADD CORRECTION") }
    // NSPopUpButton normally checks its selected item, including disabled captions.
    for item in correctionPopup.itemArray {
      item.state = (item.representedObject as? UUID).map { $0 == effect?.id } == true ? .on : .off
    }
    correctionPopup.displayedTitle=effect?.name ?? "Add Correction";correctionPopup.needsDisplay=true
    correctionEnabled.isHidden=effect == nil
    correctionEnabled.state=effect.map { ColorControlValue.combinedEnabled($0) ? .on : .off } ?? .off
    correctionEnabled.isEnabled=workspace?.mutationsAllowed == true
    InspectorStyle.card(correctionHeader,selected:effect != nil,header:true)
    viewPopup.removeAllItems();viewPopup.addItem(withTitle:effect?.payload.kind == "color_wheels" ? "View: All Wheels" : "View: All Curves")
    viewPopup.isHidden=effect == nil || ["custom_lut","conversion"].contains(effect?.payload.kind ?? "")
    effectStack.colorLUTAnchor=correctionPopup
  }
  private let scroll = NSScrollView(), content = FlippedInspectorContent()
  let effectStack = EffectStackView(frame: .zero), editors = ColorEffectEditors(frame: .zero)
  /// WO-09 L4a (PL-L4-27): the face status and prompts, directly below the effects list; height 0 without a face fix.
  let faceView = FaceInspectorStatus(frame: .zero)
  func selectEffect(_ id: UUID) { selectedTab = .color; effectStack.select(id); refresh() }
  func refreshLUTSection() {
    guard let w = workspace else { return }
    effectStack.workspace = w; editors.workspace = w
    editors.lut.workspace=w
    let items = ColorInspectorActions.items(project: w.project, selection: w.selection)
    if items.contains(where: { $0.effectiveInputProfile(in:w.project).isLog && ColorDomains.boundary($0.effects,profile:$0.effectiveInputProfile(in:w.project),looks:w.project.looks) == nil }) { editors.lut.prepareCatalogue() }
    hasColorSelection = !items.isEmpty
    effectStack.selectionChanged = { [weak self] effect in
      guard let self, let w = self.workspace else { return }
      self.editors.refresh(effect, items: ColorInspectorActions.items(project: w.project, selection: w.selection))
      self.refreshCorrectionHeader(); self.needsLayout = true
    }
    effectStack.refresh()
    faceView.host = w; faceView.seek = { [weak w] in w?.setPlayhead($0) }
    faceView.refresh(items: items.map(\.id))
    needsLayout = true
  }
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.backgroundColor = Night.panel
    appearance=NSAppearance(named:.darkAqua)
    InspectorStyle.label(name); name.alignment = .center
    detail.font = .systemFont(ofSize: 11)
    detail.textColor = InspectorStyle.unit
    styleInspectorAction(role);styleInspectorAction(viewPopup)
    role.autoenablesItems = InspectorChoices.roleAutoEnablesItems
    role.addItems(withTitles: ["Dialogue", "Music", "Effects"])
    role.target = self
    role.action = #selector(roleChanged)
    volume.target = self
    volume.action = #selector(volumeChanged)
    volume.isContinuous = true
    volume.began = { [weak self] in
      guard let self, let w = self.workspace else { return }
      self.volumeGestureStart = self.volume.doubleValue
      // With keys present a drag has no live preview: the value lands as a key at the playhead on release (MM-06).
      if self.volumeKeyPlan?.keyed == true { return }
      w.beginVolume(w.selection)
    }
    volume.ended = { [weak self] commit in
      guard let self else { return }
      // A click that never changed the value (same number as when the mouse went down) is an exact no-op: no key, no step.
      let start = self.volumeGestureStart; self.volumeGestureStart = nil
      let commit = commit && !(start != nil && self.volume.doubleValue == start)
      if self.volumeKeyPlan?.keyed == true { if commit { self.commitVolume(self.volume.doubleValue) } else { self.refresh() }; return }
      self.workspace?.finishVolume(commit: commit)
    }
    volumeKeys.configure(target: self, key: #selector(volumeKeyToggled), previous: #selector(volumeKeyPrevious), next: #selector(volumeKeyNext))
    volumeNumber.target = self
    volumeNumber.action = #selector(volumeNumberChanged)
    volumeNumber.delegate = self
    volumeNumber.alignment = .right
    scroll.documentView = content; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.scrollerStyle = .overlay
    addSubview(scroll)
    for (i,button) in tabs.enumerated() {
      button.tag=i;button.target=self;button.action=#selector(tabChanged(_:));button.isBordered=false
      button.title="";button.toolTip=["Video","Color","Audio"][i]
      button.image=NSImage(systemSymbolName:i == 0 ? "film" : "speaker.wave.2",accessibilityDescription:button.toolTip)
      button.colorTab=i == 1;addSubview(button)
    }
    addSubview(name);addSubview(duration);addSubview(correctionHeader)
    correctionPopup.autoenablesItems=false;correctionPopup.isBordered=false;correctionPopup.font = .systemFont(ofSize:12)
    (correctionPopup.cell as? NSPopUpButtonCell)?.altersStateOfSelectedItem=false
    correctionPopup.target=self;correctionPopup.action=#selector(correctionChanged(_:))
    correctionEnabled.target=self;correctionEnabled.action=#selector(enabledChanged)
    correctionName.isHidden=true
    for v in [correctionEnabled,correctionPopup,correctionName] as [NSView] { correctionHeader.addSubview(v) }
    for v in [role,volumeLabel,detail] as [NSView] { if let f=v as? NSTextField { InspectorStyle.label(f) } }
    InspectorStyle.field(volumeNumber);InspectorSliderCell.install(on:volume,defaultValue:0)
    for view in [detail,role,volume,volumeLabel,volumeNumber,volumeKeys,effectStack,editors,viewPopup,transitionPanel,titlePanel,audioKit] as [NSView] { content.addSubview(view) }
    for view in [captionEditor, motionGraphicSection] as [NSView] { view.isHidden = true; content.addSubview(view) }
    content.addSubview(faceView)
    faceView.onHeightChange = { [weak self] in self?.needsLayout = true }   // L4a F1: a face-data event re-runs this layout

  }
  required init?(coder: NSCoder) { fatalError("Programmatic inspector") }
  override var isFlipped: Bool { true }
  override func layout() {
    super.layout()
    let bar:CGFloat=28, colorHeader:CGFloat=selectedTab == .color ? 28 : 0
    for (i,button) in tabs.enumerated() {
      button.frame=NSRect(x:9+CGFloat(i)*22,y:1,width:21,height:25);button.selected=i == selectedTab.rawValue
      button.contentTintColor=button.selected ? InspectorStyle.accent : InspectorStyle.value
    }
    name.frame=NSRect(x:82,y:5,width:max(30,bounds.width-162),height:18)
    duration.frame=NSRect(x:bounds.width-80,y:5,width:74,height:18)
    correctionHeader.isHidden=selectedTab != .color
    correctionHeader.frame=NSRect(x:6,y:30,width:bounds.width-15,height:22)
    correctionEnabled.frame=NSRect(x:6,y:1,width:18,height:20)
    correctionPopup.frame=NSRect(x:24,y:0,width:correctionHeader.bounds.width-30,height:22)
    correctionName.frame=correctionPopup.frame
    scroll.frame=NSRect(x:0,y:bar+colorHeader,width:bounds.width,height:max(0,bounds.height-bar-colorHeader))
    scroll.scrollerStyle = .overlay;scroll.tile()
    let width=max(1,scroll.contentView.bounds.width)
    let tr = kitMode == .transition, ti = kitMode == .title
    let video=selectedTab == .video && !tr, color=selectedTab == .color && !tr, audio=selectedTab == .audio && !tr
    correctionHeader.isHidden = selectedTab != .color || tr
    transitionPanel.isHidden = !tr; titlePanel.isHidden = !(ti && video)
    audioKit.isHidden = !(audio && audioKitShown)
    effectStack.isHidden = !video
    editors.isHidden = !color;viewPopup.isHidden = !color || !ColorEffectEditors.correctionKinds.contains(effectStack.selectedEffectForProof?.payload.kind ?? "")
    detail.isHidden = !audio
    for v in [role,volume,volumeLabel,volumeNumber,volumeKeys] as [NSView] { v.isHidden = !audio || !audioAvailable.contains(ObjectIdentifier(v)) }
    for box in boxes { box.isHidden = !audio }
    let top: CGFloat = ti && video ? titlePanel.contentHeight + 8 : 0
    titlePanel.frame=NSRect(x:0,y:0,width:width,height:titlePanel.contentHeight)
    transitionPanel.frame=NSRect(x:0,y:0,width:width,height:transitionPanel.contentHeight)
    // D1 (Chris 10/18): the inspector opens on Effects + Add Correction; the camera-log block is gone (detection stays automatic).
    effectStack.frame=NSRect(x:6,y:ti ? top : 4,width:width-15,height:effectStack.contentHeight)
    // W6 (Chris: teeth progress stays visible on Color): the same face view sits under the Color editors too.
    let faceShown = (video || color) && faceView.hasFaceFix
    viewPopup.frame=NSRect(x:width-145,y:0,width:135,height:22)
    editors.frame=NSRect(x:6,y:26,width:width-15,height:editors.contentHeight)
    faceView.isHidden = !faceShown
    faceView.frame = faceShown ? NSRect(x:6,y:(video ? effectStack.frame.maxY : editors.frame.maxY)+8,width:width-15,height:faceView.contentHeight) : .zero
    detail.frame=NSRect(x:27,y:8,width:width-36,height:44)
    role.frame=NSRect(x:27,y:56,width:width-36,height:22)
    volumeLabel.frame=NSRect(x:27,y:84,width:90,height:20)
    volume.frame=NSRect(x:119,y:82,width:107,height:22)
    volumeNumber.frame=NSRect(x:230,y:83,width:64,height:20)
    volumeKeys.frame=NSRect(x:27,y:106,width:width-36,height:20)
    for (n,box) in boxes.enumerated() { box.frame=NSRect(x:27,y:134+CGFloat(n)*22,width:width-36,height:22) }
    audioKit.frame=NSRect(x:0,y:140+CGFloat(boxes.count)*22,width:width,height:audioKit.contentHeight)
    let bottom=tr ? transitionPanel.frame.maxY+8 : video ? (faceShown ? faceView.frame.maxY : effectStack.frame.maxY)+8 : color ? (faceShown ? faceView.frame.maxY : editors.frame.maxY)+8
      : audioKitShown ? audioKit.frame.maxY+8 : 164+CGFloat(boxes.count)*22
    // Captions take the top of the inspector while a caption is selected in the strip, or while no clip is selected
    // (Chris 12/12: the caption controls were buried under the clip's sections). With a clip selected they sit below it.
    let captionFocus = !captionEditor.isHidden && !tr && (captionEditor.page != nil || (workspace?.selection.isEmpty ?? true))
    if captionFocus {
      for v in [titlePanel,audioKit,effectStack,editors,viewPopup,detail,faceView,correctionHeader,role,volume,volumeLabel,volumeNumber,volumeKeys] as [NSView] { v.isHidden = true }
      for box in boxes { box.isHidden = true }
    }
    var stacked=captionFocus ? 4 : bottom
    let captionSection:(NSView,CGFloat)? = captionEditor.isHidden ? nil : (captionEditor as NSView, captionEditor.contentHeight)
    let graphicSection:(NSView,CGFloat)? = motionGraphicSection.isHidden ? nil : (motionGraphicSection as NSView, motionGraphicSection.contentHeight)
    for section in (captionFocus ? [captionSection, graphicSection] : [graphicSection, captionSection]).compactMap({ $0 }) {
      section.0.frame=NSRect(x:0,y:stacked,width:width,height:section.1); stacked=section.0.frame.maxY+8
    }
    content.frame=NSRect(x:0,y:0,width:width,height:max(scroll.contentSize.height,stacked))
    if ProcessInfo.processInfo.environment["EDITBETTER_NAV_TRACE"] == "1", let w=workspace,
      !volume.isHidden, let cell=volume.cell as? NSSliderCell {
      let knob=volume.convert(cell.knobRect(flipped:true),to:w.root)
      let receipt:[String:Any]=["knob":[knob.midX,knob.midY],"sliderValue":volume.doubleValue,"min":volume.minValue,"max":volume.maxValue]
      if let data=try? JSONSerialization.data(withJSONObject:receipt,options:.sortedKeys) {
        print("DRIVE VOLUME_GEOMETRY " + String(decoding:data,as:UTF8.self));fflush(nil)
      }
    }
  }
  override func draw(_ dirtyRect:NSRect) {
    InspectorStyle.panel.setFill();bounds.fill()
    NSColor(cgColor:Night.hairline)!.setFill();NSRect(x:0,y:27,width:bounds.width,height:1).fill()
  }
  private var audioAvailable = Set<ObjectIdentifier>()
  func refresh() {
    for box in boxes { box.removeFromSuperview() }
    boxes = []
    role.isHidden = true
    volume.isHidden = true
    volumeLabel.isHidden = true
    volumeNumber.isHidden = true
    volumeKeys.isHidden = true
    volumeKeyPlan = nil
    role.removeAllItems()
    role.addItems(withTitles: ["Dialogue", "Music", "Effects"])
    role.selectItem(at: -1)
    volume.doubleValue = 0
    volumeLabel.stringValue = ""
    kitMode = .none; audioKitShown = false
    guard let w = workspace,
      let plan = try? InspectorPlan.make(project: w.project, selection: w.selection, transition: KitSelection.transitionID(w.edge)),
      let seq = try? Editor.current(w.project)
    else { return }
    transitionPanel.workspace = w; titlePanel.workspace = w; audioKit.workspace = w
    captionEditor.workspace = w; motionGraphicSection.workspace = w
    captionEditor.refresh(); motionGraphicSection.refresh()
    if case .title = plan {} else { titlePanel.settle() }
    switch plan {
    case .transition(let id):
      kitMode = .transition
      transitionPanel.refresh(id: id)
      name.stringValue = transitionPanel.proofHeading
      detail.stringValue = ""
    case .title(let id):
      kitMode = .title
      titlePanel.refresh(id: id)
      name.stringValue = TimelineAccess.item(id, in: seq)?.name ?? "Title"
      detail.stringValue = "Titles carry no audio."
    case .empty:
      name.stringValue = "Inspector"
      detail.stringValue = "Select a clip to inspect its audio."
    case .gap(let title):
      name.stringValue = title
      detail.stringValue = "Gap · Empty storyline space"
    case .container(let title):
      name.stringValue = title
      detail.stringValue = "Open this container to adjust its clips."
      let fadeIDs = KitFadeEdits.targets(project: w.project, selection: w.selection)
      if !fadeIDs.isEmpty { audioKitShown = true; audioKit.refresh(ids: fadeIDs) }
      if let first = AudioVolume.targets(in: seq, selection: w.selection).first {
        volume.isHidden = false
        volumeLabel.isHidden = false
        volumeNumber.isHidden = false
        volume.doubleValue = first.1
        volumeNumber.stringValue = String(format: "%.1f", first.1)
        volumeLabel.stringValue = "Volume  " + VolumeGeometry.format(first.1)
      }
    case .assets(let ids):
      let items = ids.compactMap { TimelineAccess.item($0, in: seq) }
      let clips = items.compactMap { item -> AssetClip? in
        if case .asset(let clip) = item.content { return clip }
        return nil
      }
      guard let first = items.first, let clip = clips.first else { return }
      name.stringValue = ids.count == 1 ? first.name : "\(ids.count) clips"
      detail.stringValue =
        ids.count == 1
        ? "\(w.timecode(first.duration)) · \(first.enabled ? "Enabled" : "Disabled")\n\(w.project.assets.first { $0.id == clip.assetID }?.status == .online ? "Online" : "Media offline")"
        : "Mixed values stay unchanged until you edit that field."
      role.isHidden = false
      volume.isHidden = false
      volumeLabel.isHidden = false
      volumeNumber.isHidden = false
      let choices = InspectorChoices.make(project: w.project, clips: clips)
      role.removeAllItems()
      role.addItems(withTitles: choices.roles)
      role.selectItem(at: choices.selectedRole)
      if choices.roles.count > 3 { role.item(at: 3)?.isEnabled = false }
      let values = Set(clips.map(\.volumeDB))
      volume.doubleValue = clip.volumeDB
      volumeNumber.stringValue = String(format: "%.1f", clip.volumeDB)
      volumeLabel.stringValue = values.count == 1
        ? "Volume  " + VolumeGeometry.format(clip.volumeDB) : "Volume · Mixed"
      let fadeIDs = KitFadeEdits.targets(project: w.project, selection: w.selection)
      if !fadeIDs.isEmpty { audioKitShown = true; audioKit.refresh(ids: fadeIDs) }
      let tracks = Set(
        clips.flatMap { c in
          w.project.assets.first { $0.id == c.assetID }?.audioTracks.map(\.index) ?? []
        })
      for index in tracks.sorted() {
        let eligible = clips.filter { c in
          w.project.assets.first { $0.id == c.assetID }?.audioTracks.contains { $0.index == index }
            == true
        }
        let enabled = eligible.filter { $0.enabledAudioTracks.contains(index) }.count
        let button = NSButton(
          checkboxWithTitle: choices.trackLabels[index] ?? "Track \(index)", target: self,
          action: #selector(trackChanged(_:)))
        button.tag = index
        button.allowsMixedState = true
        button.state = enabled == 0 ? .off : enabled == eligible.count ? .on : .mixed
        content.addSubview(button)
        boxes.append(button)
      }
    }
    refreshLUTSection()
    volumeKeys.isHidden = volume.isHidden
    applyVolumeKeyPlan()
    audioAvailable=Set(([role,volume,volumeLabel,volumeNumber,volumeKeys] as [NSView]).filter { !$0.isHidden }.map(ObjectIdentifier.init))
    if let item=ColorInspectorActions.items(project:w.project,selection:w.selection).first {
      let text=w.timecode(item.duration)
      let attributed=NSMutableAttributedString(string:text,attributes:[.font:NSFont.systemFont(ofSize:11),.foregroundColor:InspectorStyle.label])
      if text.hasPrefix("00:00:") { attributed.addAttribute(.foregroundColor,value:InspectorStyle.unit,range:NSRange(location:0,length:6)) }
      duration.attributedStringValue=attributed;duration.alignment = .right
    } else { duration.stringValue="" }
    refreshCorrectionHeader()
    needsLayout = true
  }
  @objc func roleChanged() {
    guard (0..<3).contains(role.indexOfSelectedItem) else { return }
    workspace?.assignRole([AudioRole.dialogue, .music, .effects][role.indexOfSelectedItem])
  }
  @objc func volumeChanged() {
    guard let w = workspace, let seq = try? Editor.current(w.project) else { return }
    if volume.isMouseTracking && volume.trackingCancelled { refresh(); return }
    let value = volume.doubleValue
    w.volumeReceipt("sliderValue=\(value)")
    guard !AudioVolume.targets(in: seq, selection: w.selection).isEmpty else {
      w.volumeReceipt("notApplied=emptyAudioTargets")
      return
    }
    // Keys present: no live preview; the key lands when the drag is released (see `volume.ended`), or now for a click.
    if volumeKeyPlan?.keyed == true { if !volume.isMouseTracking { commitVolume(value) }; return }
    if volume.isMouseTracking {
      if !w.volumePreviewActive { w.beginVolume(w.selection) }
      w.previewVolume(value: value)
    } else {
      do { w.apply(try InspectorEdits.volume(project: w.project, selection: w.selection, value: value)) }
      catch { w.notice(error) }
    }
  }
  /// Focus leaves the Volume box (a click on a pane, the timeline, anywhere): bad text is replaced by the current value with the reason.
  func controlTextDidEndEditing(_ notification: Notification) {
    guard (notification.object as? NSTextField) === volumeNumber else { return }
    if Double(volumeNumber.stringValue.trimmingCharacters(in: .whitespaces))?.isFinite != true { volumeNumberChanged() }
  }
  @objc func volumeNumberChanged() {
    guard let w = workspace else { return }
    guard let value = Double(volumeNumber.stringValue.trimmingCharacters(in: .whitespaces)), value.isFinite else {
      // Not a number: put the current volume back and say why (never leave the bad text on screen).
      volumeNumber.stringValue = String(format: "%.1f", volume.doubleValue)
      w.kitStatus("Type a volume in dB, like -6 or 0.")
      return
    }
    guard let seq = try? Editor.current(w.project), !AudioVolume.targets(in: seq, selection: w.selection).isEmpty else { return }
    commitVolume(value)
  }
  /// The hand path for a typed or dragged volume: static when there are no keys, a key at the playhead when there are (MM-06).
  func commitVolume(_ value: Double) {
    guard let w = workspace else { return }
    do {
      if let op = try VolumeKeyRowEdits.setValue(project: w.project, selection: w.selection, playhead: w.playhead, db: value) { w.apply(op) }
      else { refresh() }
    } catch { volumeKeyRefused(error) }
  }
  private func volumeKeyRefused(_ error: Error) {
    guard let w = workspace else { return }
    if case EditError.invalid(let m) = error, m.hasPrefix("playhead_outside_item") { w.kitStatus("Move the playhead onto the clip to set a volume keyframe there.") }
    else { w.kitStatus(KitInspectorText.plain(error)) }
    refresh()
  }
  /// The diamond: add or remove a volume key at the playhead (one undo step). Same builder as Claude's set/remove_volume_key.
  @objc func volumeKeyToggled() {
    guard let w = workspace, let plan = VolumeKeyRowPlan.make(project: w.project, selection: w.selection, playhead: w.playhead) else { return }
    do { if let op = try VolumeKeyRowEdits.toggle(project: w.project, plan: plan, playhead: w.playhead) { w.apply(op) } }
    catch { volumeKeyRefused(error) }
  }
  @objc func volumeKeyPrevious() { jumpVolumeKey(forward: false) }
  @objc func volumeKeyNext() { jumpVolumeKey(forward: true) }
  func jumpVolumeKey(forward: Bool) {
    guard let w = workspace, let plan = VolumeKeyRowPlan.make(project: w.project, selection: w.selection, playhead: w.playhead) else { return }
    if let t = forward ? plan.next : plan.previous { w.motionSeek(t) }
    else { Feedback.beep(reason: "no previous or next volume keyframe", snapshot: w.snapshotMode) }
  }
  /// Recomputes the plan and shows it: the diamond, and the value AT THE PLAYHEAD when keyed.
  func applyVolumeKeyPlan() {
    guard let w = workspace, !volume.isHidden else { volumeKeyPlan = nil; return }
    let plan = VolumeKeyRowPlan.make(project: w.project, selection: w.selection, playhead: w.playhead)
    volumeKeyPlan = plan
    volumeKeys.show(plan, writable: w.mutationsAllowed)
    if let plan, plan.keyed, let v = plan.value, !volume.isMouseTracking, volumeNumber.currentEditor() == nil {
      volume.doubleValue = v
      volumeNumber.stringValue = String(format: "%.1f", v)
      volumeLabel.stringValue = plan.mixed ? "Volume · Mixed" : "Volume  " + VolumeGeometry.format(v)
    }
  }
  /// The playhead moved (Workspace.updateStatus): the diamond and the keyed value follow it; at most ten times a second while moving.
  func volumeKeysPlayheadMoved(moving: Bool) {
    guard selectedTab == .audio, kitMode == .none, !volume.isHidden, workspace != nil else { return }
    if moving {
      let now = DispatchTime.now()
      guard now.uptimeNanoseconds - lastVolumeKeyUpdate.uptimeNanoseconds > 100_000_000 else { return }
      lastVolumeKeyUpdate = now
    }
    applyVolumeKeyPlan()
  }
  @objc func trackChanged(_ sender: NSButton) {
    guard let w = workspace else { return }
    do {
      w.apply(
        try InspectorEdits.track(
          project: w.project, selection: w.selection,
          index: sender.tag, on: sender.state != .off))
    } catch { w.notice(error) }
  }
}

/// AppKit owns the tracking loop; all continuous actions preview, the return
/// from that loop commits exactly once, including releases outside the knob.
@MainActor final class VolumePreviewSlider: NSSlider {
  var began: (() -> Void)?, ended: ((Bool) -> Void)?
  private(set) var isMouseTracking = false, trackingCancelled = false
  override func mouseDown(with event: NSEvent) {
    isMouseTracking = true
    trackingCancelled = false
    let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      if event.keyCode == 53 {
        self?.trackingCancelled = true
        self?.ended?(false)
        return nil
      }
      return event
    }
    began?()
    super.mouseDown(with: event)
    // Some cells retrieve only mouse events while tracking. Inspect a queued
    // Escape before release can commit, rather than relying on later routing.
    if let queued = NSApp.nextEvent(matching: .keyDown, until: .distantPast,
      inMode: .eventTracking, dequeue: false), queued.keyCode == 53,
      queued.timestamp >= event.timestamp {
      _ = NSApp.nextEvent(matching: .keyDown, until: .distantPast,
        inMode: .eventTracking, dequeue: true)
      trackingCancelled = true
    }
    if let monitor { NSEvent.removeMonitor(monitor) }
    isMouseTracking = false
    ended?(!trackingCancelled)
  }
}

@MainActor private final class FlippedInspectorContent: NSView { override var isFlipped: Bool { true } }
