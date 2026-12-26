import AppKit
import EditBetterCore

@MainActor final class EffectStackView: NSView {
  weak var workspace: Workspace?
  var selectedID: UUID? {
    get { workspace?.root.inspector.targetedCorrectionID }
    set { workspace?.root.inspector.targetedCorrectionID=newValue }
  }
  var selectionChanged: ((Effect?) -> Void)?
  private var effects: [Effect] = [], items: [TimelineItem] = [], rows: [EffectRowView] = []
  private var moveRows: [MoveRowView] = []
  var moveCardsForProof: [MoveRowView] { moveRows }
  private let heading = NSTextField(labelWithString: "Effects"), note = NSTextField(wrappingLabelWithString: "")
  private let add = NSPopUpButton()
  /// WO-07 L2-A: the keyer sample in flight (Add disabled, spinner beside it; cleared on every outcome).
  private let samplingSpinner = NSProgressIndicator()
  private(set) var sampling = false
  var addPopupForProof: NSPopUpButton { add }
  var samplingSpinnerForProof: NSProgressIndicator { samplingSpinner }
  private let hideEffects=InspectorDisclosure(frame:.zero)
  private let addLUT = NSButton(title:"Add LUT…",target:nil,action:nil)
  weak var colorLUTAnchor: NSView?
  var lutMenuAnchor: NSView {
    guard let inspector=workspace?.root.inspector else { return add }
    switch inspector.selectedTab { case .color:return colorLUTAnchor ?? add;case .audio:return inspector.colorTabAnchor;case .video:return addLUT.isHidden ? add : addLUT }
  }
  var selectedEffectForProof: Effect? { effects.first { $0.id == selectedID } }
  var effectsForProof: [Effect] { effects }
  var cardsForProof:[EffectRowView] { rows }
  var cardFramesForProof: [NSRect] { rows.map(\.frame) }
  var afterLastCardForProof: CGPoint { layoutSubtreeIfNeeded(); return CGPoint(x:20,y:rows.last?.frame.maxY ?? 30) }
  private var cardsStart:CGFloat { note.stringValue.isEmpty ? 28 : 76 }
  func isCollapsed(_ id:UUID) -> Bool { workspace?.root.inspector.collapsedEffects.contains(id) == true }
  func toggleCollapsed(_ id:UUID) {
    guard let inspector=workspace?.root.inspector else { return }
    if !inspector.collapsedEffects.insert(id).inserted { inspector.collapsedEffects.remove(id) }
    refresh();inspector.needsLayout=true
  }
  func openColor(_ id:UUID) { workspace?.root.inspector.selectEffect(id) }
  var messageForProof: String { note.stringValue }
  /// WO-05 lane 2 (VI-01): the built-in rows are Final Cut's Compositing, Transform and Crop block.
  let video = VideoInspectorSection(frame: .zero)
  private var effectsHoverArea:NSTrackingArea?
  private var dropIndex: Int?
  var contentHeight: CGFloat { cardsStart + (workspace?.root.inspector.effectsCollapsed == true ? 0 : rows.reduce(0) { $0 + $1.contentHeight + 3 } + moveRows.reduce(0) { $0 + $1.contentHeight + 3 }) + 8 + video.contentHeight + 8 }
  override var isFlipped: Bool { true }
  override init(frame: NSRect) {
    super.init(frame: frame)
    InspectorStyle.label(heading,heading:true); InspectorStyle.label(note)
    add.addItems(withTitles: ["+ Add Correction", "Color Wheels", "Hue/Saturation Curves", "Color Curves", "Custom LUT…", "Edit Better Conversion"]); add.autoenablesItems = false
    styleInspectorAction(add);styleInspectorAction(addLUT)
    add.target = self; add.action = #selector(addCorrection)
    // WO-07 L2-A (IN-01): Final Cut's names after a separator; indexes 0-5 unchanged (WO05H1 picks 4).
    add.menu?.addItem(.separator())
    add.addItems(withTitles: ["Keyer", "Shape Mask", "Draw Mask"])
    // 12/26 (Chris only knew Shape Mask and Draw Mask): the masks that find the person by themselves sit right beside them.
    for region in FaceRegionKind.allCases where region.modelOnly {
      add.addItem(withTitle: region.title + " Mask"); add.lastItem?.representedObject = region
    }
    // WO-09 L4a (PL-L4-15): the Face group APPENDED after Draw Mask (indexes 0-9 keep their actions); each item carries
    // its EditorCommand raw value, which `addCorrection` reads first. L4b appends after these.
    add.menu?.addItem(.separator())
    add.addItem(withTitle: "Face"); add.lastItem?.isEnabled = false
    for command in FaceColorMenu.planCommands {
      add.addItem(withTitle: FaceColorMenu.title(command)); add.lastItem?.representedObject = command.rawValue
    }
    // WO-09 L4b: the Night-B face items continue the Face group, then a Color group (Match Color…, Balance); the same
    // `representedObject` branch dispatches them, the index switch below is unchanged.
    for command in FaceColorMenu.faceAddCommands where !FaceColorMenu.planCommands.contains(command) {
      add.addItem(withTitle: FaceColorMenu.title(command)); add.lastItem?.representedObject = command.rawValue
    }
    add.menu?.addItem(.separator())
    add.addItem(withTitle: "Color"); add.lastItem?.isEnabled = false
    for command in FaceColorMenu.colorAddCommands {
      add.addItem(withTitle: FaceColorMenu.title(command)); add.lastItem?.representedObject = command.rawValue
    }
    samplingSpinner.style = .spinning; samplingSpinner.controlSize = .small; samplingSpinner.isDisplayedWhenStopped = false
    samplingSpinner.isHidden = true; addSubview(samplingSpinner)
    addLUT.bezelStyle = .inline; addLUT.target=self;addLUT.action=#selector(openLUT)
    hideEffects.target=self;hideEffects.action=#selector(toggleEffects)
    for view in [heading, note, add, addLUT, video, hideEffects] { addSubview(view) }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic effects") }
  func refresh() {
    guard let w = workspace else { return }
    video.workspace = w; video.refresh()
    items = ColorInspectorActions.items(project: w.project, selection: w.selection)
    effects = ColorInspectorActions.displayedEffects(items)
    if !effects.contains(where: { $0.id == selectedID }) { selectedID = effects.first?.id }
    let previous=Dictionary(uniqueKeysWithValues:rows.map { ($0.effect.id,$0) })
    let ids=Set(effects.map(\.id))
    for row in rows where !ids.contains(row.effect.id) { row.removeFromSuperview() }
    rows=[]
    for effect in effects {
      let row=previous[effect.id] ?? EffectRowView(frame:.zero)
      row.stack=self; row.effect=effect; row.warning.stringValue=""; row.domain.toolTip=nil
      row.name.stringValue = effect.name
      let flags=ColorInspectorActions.targets(effect:effect,items:items).compactMap { itemID,effectID in
        items.first { $0.id == itemID }?.effects.first { $0.id == effectID }.map(ColorControlValue.combinedEnabled)
      }
      row.enabled.state = flags.allSatisfy({ $0 }) ? .on : flags.allSatisfy({ !$0 }) ? .off : .mixed
      row.enabled.isEnabled = w.mutationsAllowed
      let domains = items.compactMap { item -> ColorDomain? in
        guard ColorDomains.showsTags(profile: item.effectiveInputProfile(in: w.project)),
          let target = ColorInspectorActions.targets(effect: effect, items: [item]).first,
          let index = item.effects.firstIndex(where: { $0.id == target.1 }) else { return nil }
        return ColorDomains.topLevelDomain(row: index, in: item.effects, profile: item.effectiveInputProfile(in: w.project), looks: w.project.looks)
      }
      if let domain = domains.first, domains.allSatisfy({ $0 == domain }), domains.count == items.count {
        switch domain {
        case .log: row.domain.stringValue = "Log"; row.domain.toolTip = "Works on the camera log picture in the wide working space"
        case .conversion: row.domain.stringValue = "Conversion"; row.domain.toolTip = "Turns the log picture into normal video. Everything above works on log; everything below on normal video"
        case .display: row.domain.stringValue = "709"; row.domain.toolTip = "Works on the normal video picture after the conversion"
        }
      } else { row.domain.stringValue = domains.isEmpty ? "" : "Mixed domain" }
      let notes=items.compactMap { item -> String? in
        guard let target=ColorInspectorActions.targets(effect:effect,items:[item]).first else { return nil }
        return ColorInspectorActions.warningNotes(effects:item.effects,
          profile:item.effectiveInputProfile(in:w.project),looks:w.project.looks)[target.1]
      }
      let note=Array(Set(notes)).sorted().joined(separator:" · ")
      row.warning.stringValue=note; row.warning.toolTip=note.isEmpty ? nil : note
      row.lut.workspace=w;row.lut.catalogueSource=w.root.inspector.editors.lut;row.lut.selectedEffect=effect
      row.lut.isHidden = !["custom_lut","conversion"].contains(effect.payload.kind) || isCollapsed(effect.id)
      if !row.lut.isHidden { row.lut.refresh() }
      // WO-07 L2-A (IN-03): an entry's shapes as indented rows under it (the same mask ids on every target). L2-B: EVERY
      // entry that can carry masks (Looks never: `mask_on_look`); the conversion row keeps showing masks it kept (its badge
      // says they don't apply). The row menu offers Add Shape / Draw Mask only where `MaskEdits.add` would accept it.
      row.setMasks(effect.payload.kind != "look" && !isCollapsed(effect.id) ? ColorInspectorActions.commonMasks(effect: effect, items: items) : [],
        writable: w.mutationsAllowed, selected: w.root.inspector.editors.maskSection.selectedMaskID)
      row.maskable = effect.payload.kind != "look" && !items.contains { item in
        guard let target = ColorInspectorActions.targets(effect: effect, items: [item]).first,
          let index = item.effects.firstIndex(where: { $0.id == target.1 }) else { return false }
        return ColorDomains.topLevelDomain(row: index, in: item.effects, profile: item.effectiveInputProfile(in: w.project), looks: w.project.looks) == .conversion
      }
      row.selected = selectedID == effect.id; rows.append(row); if row.superview == nil { addSubview(row) }; row.needsDisplay=true;row.needsLayout=true
    }
    let previousMoves = Dictionary(uniqueKeysWithValues: moveRows.compactMap { view in view.row.map { ($0.id, view) } })
    let moves = items.count == 1 ? items[0].moves : []
    let moveIDs = Set(moves.map(\.id))
    for view in moveRows where !moveIDs.contains(view.row.id) { view.removeFromSuperview() }
    moveRows = []
    if let item = items.first, items.count == 1 {
      let warnings = MoveRows.resolved(item, project: w.project).notes
      for move in moves {
        let view = previousMoves[move.id] ?? MoveRowView(frame: .zero)
        view.stack = self; view.show(move, item: item.id, warning: warnings[move.id] ?? "")
        if view.superview == nil { addSubview(view) }; moveRows.append(view)
      }
    }
    var messages: [String] = []
    if items.contains(where: { $0.legacyEffectOrder == true }) { messages.append("Older effect order (Final Cut order applies when you change this list).") }
    let flat=items.contains(where: { $0.effectiveInputProfile(in: w.project).isLog && ColorDomains.boundary($0.effects, profile: $0.effectiveInputProfile(in: w.project), looks: w.project.looks) == nil })
    if flat { messages.append("Flat: no conversion yet") }
    addLUT.isHidden = !flat;addLUT.isEnabled=w.mutationsAllowed
    if items.count > 1 { messages.append("Select one clip to change its moves") }
    if effects.isEmpty && moves.isEmpty { messages.append(items.isEmpty ? "Select a video clip." : items.count == 1 ? "No effects on this clip yet. Use Add Correction to add one." : "No shared effects. Pick one clip, or add a correction to all of them.") }
    note.stringValue = messages.joined(separator: "\n")
    add.isEnabled = !items.isEmpty && w.mutationsAllowed && !sampling
    for item in add.itemArray { if let raw = item.representedObject as? String, let command = EditorCommand(rawValue: raw) { item.isEnabled = w.faceColorMenuEnabled(command) } }
    selectionChanged?(effects.first { $0.id == selectedID }); needsLayout = true; needsDisplay = true
  }
  override func layout() {
    super.layout()
    heading.frame = NSRect(x: 0, y: 0, width: 70, height: 22)
    add.frame = NSRect(x:74,y:0,width:max(100,bounds.width-140),height:22)
    samplingSpinner.frame = NSRect(x:add.frame.maxX+2,y:3,width:16,height:16)
    hideEffects.frame=NSRect(x:bounds.width-65,y:0,width:65,height:22)
    hideEffects.expanded=workspace?.root.inspector.effectsCollapsed != true
    note.frame = NSRect(x: 0, y: 28, width: max(1,bounds.width-(addLUT.isHidden ? 0 : 76)), height: 44)
    addLUT.frame=NSRect(x:bounds.width-76,y:27,width:76,height:22)
    var y=cardsStart
    for row in rows { row.isHidden=workspace?.root.inspector.effectsCollapsed == true;row.frame=NSRect(x:0,y:y,width:bounds.width,height:row.contentHeight);if !row.isHidden { y+=row.contentHeight+3 } }
    for row in moveRows { row.isHidden = workspace?.root.inspector.effectsCollapsed == true; row.frame = NSRect(x: 0, y: y, width: bounds.width, height: row.contentHeight); if !row.isHidden { y += row.contentHeight + 3 } }
    video.frame=NSRect(x:0,y:y+8,width:bounds.width,height:video.contentHeight)
  }
  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    if let dropIndex {
      let y=dropIndex < rows.count ? rows[dropIndex].frame.minY : rows.last?.frame.maxY ?? cardsStart
      InspectorStyle.accent.setFill();NSRect(x:0,y:y,width:bounds.width,height:2).fill()
    }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas();if let effectsHoverArea { removeTrackingArea(effectsHoverArea) }
    let area=NSTrackingArea(rect:NSRect(x:0,y:0,width:bounds.width,height:22),options:[.mouseEnteredAndExited,.activeAlways],owner:hideEffects)
    addTrackingArea(area);effectsHoverArea=area
  }
  func select(_ id: UUID) {
    workspace?.colorSession?.cancel(); selectedID=id
    for row in rows { row.selected=row.effect.id == id; row.needsDisplay=true;row.needsLayout=true }
    selectionChanged?(effects.first { $0.id == id })
  }
  func cancelDrag() { dropIndex=nil; needsDisplay=true }
  func setEnabled(_ effect: Effect, _ value: Bool) { workspace?.setColor(effect: effect, items: items, values: ["enabled": .bool(value)]) }
  func rename(_ effect: Effect, name: String) { workspace?.setColor(effect: effect, items: items, values: ["name": .string(name)]) }
  func reset(_ effect: Effect) {
    guard let w = workspace else { return }
    do { w.apply(.named("Reset " + effect.name, .batch(try ColorInspectorActions.targets(effect: effect, items: items).map { try ColorEdits.reset(items: [$0.0], effectID: $0.1, project: w.project) }))) }
    catch { w.notice(error) }
  }
  func remove(_ effect: Effect) {
    workspace?.apply(.named("Delete " + effect.name, .batch(ColorInspectorActions.targets(effect: effect, items: items).map { ColorEdits.remove(items: [$0.0], effectID: $0.1) })))
  }
  func drag(_ effect: Effect, point: CGPoint, ended: Bool) {
    guard workspace?.mutationsAllowed == true else { return }
    layoutSubtreeIfNeeded()
    let index=rows.firstIndex(where: { point.y < $0.frame.midY }) ?? rows.count
    dropIndex = point.y >= cardsStart-2 && point.y <= (rows.last?.frame.maxY ?? cardsStart)+6 ? index : nil
    needsDisplay = true
    guard ended else { return }
    defer { dropIndex = nil; needsDisplay = true }
    guard let insertion = dropIndex, let old = effects.firstIndex(where: { $0.id == effect.id }) else { return }
    let destination = max(0,insertion-(old < insertion ? 1 : 0))
    guard destination != old, let w = workspace else { return }
    let targetEffect = effects[min(destination,effects.count-1)]
    let ops = ColorInspectorActions.targets(effect: effect, items: items).map { itemID, effectID -> EditOperation in
      let item = items.first { $0.id == itemID }!
      let target = ColorInspectorActions.targets(effect: targetEffect, items: [item]).first?.1
      let realIndex = item.effects.firstIndex { $0.id == target } ?? destination
      return ColorEdits.move(items: [itemID], effectID: effectID, toIndex: realIndex)
    }
    w.apply(.named("Move " + effect.name, .batch(ops)))
  }
  /// The 12/26 hidden test's two doors: the menu's titles in order, and a region picked exactly as a click picks it.
  var addMenuForTest: [String] { add.itemArray.map { $0.isSeparatorItem ? "-" : $0.title } }
  func chooseRegionForTest(_ region: FaceRegionKind) {
    guard let index = add.itemArray.firstIndex(where: { ($0.representedObject as? FaceRegionKind) == region }) else { return }
    add.selectItem(at: index); addCorrection()
  }
  func chooseCorrectionForChecks(_ index:Int) { add.selectItem(at:index);addCorrection() }
  /// WO-09 L4a: picks a Face group item by its command, exactly as a click on it does.
  func chooseFaceAddForChecks(_ command: EditorCommand) {
    guard let index = add.itemArray.firstIndex(where: { ($0.representedObject as? String) == command.rawValue }) else { return }
    add.selectItem(at: index); addCorrection()
  }
  /// WO-09 L4a: the row menu's "Add Face Mask ▸ <region>" (PL-L4-16): one intent for that row's entry and targets.
  func addFaceMask(_ effect: Effect, region: FaceRegionKind) {
    guard let w = workspace else { return }
    let ids = Set(ColorInspectorActions.targets(effect: effect, items: items).map(\.0))
    let intent = FaceColorMenu.faceMaskIntent(region: region, effectID: effect.id, items: ids, host: w)
    let task=FaceColorMenu.send(intent, label: FaceColorMenu.regionTitle(region) + " mask", host: w)
    // Receipt from the real row-menu action, after the real plan lands. No internal select/open shortcut.
    if region == .person,ProcessInfo.processInfo.environment["EB_FCPL_MENU_RECEIPT"] == "1" {
      Task { @MainActor in
        await task.value
        let sequence=try? Editor.current(w.project)
        let applied=ids.allSatisfy {id in
          guard let sequence,let item=TimelineAccess.item(id,in:sequence),let row=item.effects.first(where:{$0.id == effect.id}) else {return false}
          return row.masks?.masks.contains {mask in if case .face(let p)=mask.shape {return p.region == .person};return false} == true
        }
        print(applied ? "FCPL-MENU PERSON APPLIED through effect row menu" : "FCPL-MENU PERSON FAILED to land on its row")
        fflush(nil)
      }
    }
  }
  // MARK: WO-07 L2-A (keyer sampling, matte mask rows)
  func setSampling(_ on: Bool) {
    sampling = on
    if on { samplingSpinner.isHidden = false; samplingSpinner.startAnimation(nil) } else { samplingSpinner.stopAnimation(nil); samplingSpinner.isHidden = true }
    add.isEnabled = !on && !items.isEmpty && workspace?.mutationsAllowed == true
  }
  var itemIDs: Set<UUID> { Set(items.map(\.id)) }
  /// Selecting a mask row selects that mask for `MaskSection` and opens its entry's editor.
  func selectMask(effect: UUID, mask: UUID) {
    workspace?.root.inspector.editors.maskSection.selectedMaskID = mask
    for row in rows { for m in row.maskRows { m.selected = m.mask.id == mask && row.effect.id == effect; m.needsDisplay = true } }
    openColor(effect)
  }
  /// The row menu's Add Shape Mask / Add Draw Mask on ANY maskable entry (L2-B; was the matte-only `addMaskToMatte`).
  /// A committed shape add selects the new mask (the one mask id on the entry after the step and absent before); Draw
  /// Mask enters L3's overlay draw mode, whose close commits `addMask` on this entry (PL-7 (a)).
  func addMask(_ effect: Effect, draw: Bool) {
    guard let w = workspace else { return }
    let ids = itemIDs
    if draw { w.keyerAddDrawMaskToMatte(effect: effect.id, items: ids); return }
    let before = w.project, depth = w.editor.undoDepth
    w.keyerAddMaskToMatte(kind: "rectangle", effect: effect.id, items: ids)
    guard w.editor.undoDepth != depth, let mask = Workspace.keyerNewMasks(before: before, after: w.project, effect: effect.id, items: ids).first else { return }
    refresh(); selectMask(effect: effect.id, mask: mask)
  }
  @objc private func toggleEffects() { guard let inspector=workspace?.root.inspector else { return };inspector.effectsCollapsed.toggle();refresh();inspector.needsLayout=true }
  @objc private func openLUT() { workspace?.addCustomLUT() }
  @objc private func addCorrection() {
    if let region = add.selectedItem?.representedObject as? FaceRegionKind {
      workspace?.keyerAddRegionMask(region); add.selectItem(at: 0); return
    }
    if let raw = add.selectedItem?.representedObject as? String, let command = EditorCommand(rawValue: raw) {
      workspace?.faceColorMenuCommand(command); add.selectItem(at: 0); return
    }
    switch add.indexOfSelectedItem {
    case 1:workspace?.addColorWheels()
    case 2:workspace?.addColorCorrection(kind:"hue_sat_curves")
    case 3:workspace?.addColorCorrection(kind:"color_curves")
    case 4:workspace?.addCustomLUT()
    case 5:workspace?.addColorCorrection(kind:"conversion")
    case 7:if let w=workspace { Task { await w.keyerAddKeyer() } }
    case 8:workspace?.keyerAddShapeMask("rectangle")
    case 9:workspace?.keyerAddDrawMask()
    default:break
    }
    add.selectItem(at:0)
  }
}

@MainActor final class EffectRowView: NSView {
  weak var stack: EffectStackView?
  var effect: Effect!, selected = false
  let name = InspectorNameField(frame:.zero), domain = NSTextField(labelWithString: ""), warning = NSTextField(labelWithString: "")
  let enabled = InspectorCheckbox(checkboxWithTitle: "", target: nil, action: nil), disclosure = InspectorTabButton(title: "", target: nil, action: nil)
  let lut = CustomLUTSection(frame:.zero)
  private let hide = InspectorDisclosure(frame:.zero)
  var contentHeight:CGFloat { 22 + (lut.isHidden ? 0 : lut.contentHeight) + CGFloat(maskRows.count)*22 }
  private(set) var maskRows: [MaskRowView] = []
  /// L2-B: the row menu offers Add Shape Mask / Add Draw Mask (not a Look, not the conversion boundary row).
  var maskable = false
  /// WO-07 L2-A: one indented row per shape of a matte entry (reused by mask id).
  func setMasks(_ masks: [EffectMask], writable: Bool, selected: UUID?) {
    let previous = Dictionary(uniqueKeysWithValues: maskRows.map { ($0.mask.id, $0) })
    let ids = Set(masks.map(\.id))
    for row in maskRows where !ids.contains(row.mask.id) { row.removeFromSuperview() }
    maskRows = masks.enumerated().map { index, mask in
      let row = previous[mask.id] ?? MaskRowView(frame: .zero)
      row.owner = self; row.show(mask, first: index == 0, writable: writable); row.selected = mask.id == selected
      if row.superview == nil { addSubview(row) }
      row.needsLayout = true; row.needsDisplay = true
      return row
    }
  }
  private var hoverArea:NSTrackingArea?
  private var dragging = false
  override var isFlipped: Bool { true }
  override init(frame: NSRect) {
    super.init(frame: frame)
    enabled.allowsMixedState = true; enabled.target = self; enabled.action = #selector(toggle)
    disclosure.target = self; disclosure.action = #selector(open)
    disclosure.title="";disclosure.isBordered=false;disclosure.colorTab=true;disclosure.selected=true
    disclosure.image=NSImage(systemSymbolName:"triangle.fill",accessibilityDescription:"Open color correction")
    disclosure.contentTintColor=InspectorStyle.accent
    hide.target=self;hide.action=#selector(toggleCollapse)
    name.committed={ [weak self] text in guard let self else { return };self.stack?.rename(self.effect,name:text) }
    InspectorStyle.label(name); domain.font = .systemFont(ofSize: 10); domain.textColor = InspectorStyle.unit
    warning.font = .systemFont(ofSize: 9); warning.textColor = .systemYellow
    warning.lineBreakMode = .byTruncatingTail
    for v in [enabled, disclosure, name, domain, warning, hide, lut] { addSubview(v) }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic effect row") }
  override var needsDisplay: Bool { get { super.needsDisplay } set { LayoutSideEffects.noteDisplay(); super.needsDisplay = newValue } }
  override func layout() { LayoutSideEffects.during { layoutRow() } }
  private func layoutRow() {
    super.layout()
    enabled.frame=NSRect(x:5,y:1,width:18,height:20)
    name.frame=NSRect(x:25,y:2,width:max(30,bounds.width-118),height:18)
    disclosure.frame=NSRect(x:bounds.width-91,y:0,width:22,height:22)
    disclosure.isHidden = !(effect.map { ColorEffectEditors.opensEditor($0.payload) } ?? false) && maskRows.isEmpty
    hide.frame=NSRect(x:bounds.width-67,y:0,width:65,height:22)
    hide.expanded=stack?.isCollapsed(effect.id) != true
    domain.isHidden=true;warning.isHidden=true
    name.toolTip=[domain.stringValue,warning.stringValue].filter { !$0.isEmpty }.joined(separator:" · ")
    lut.frame=NSRect(x:0,y:22,width:bounds.width,height:lut.contentHeight)
    var maskY:CGFloat=22+(lut.isHidden ? 0 : lut.contentHeight)
    for row in maskRows { row.frame=NSRect(x:0,y:maskY,width:bounds.width,height:22);maskY+=22 }
    InspectorStyle.card(self,selected:selected)
  }
  override func draw(_ dirtyRect: NSRect) {
    InspectorStyle.panel.setFill();NSRect(x:0,y:0,width:bounds.width,height:22).fill()
  }
  override func updateTrackingAreas() {
    super.updateTrackingAreas();if let hoverArea { removeTrackingArea(hoverArea) }
    let area=NSTrackingArea(rect:NSRect(x:0,y:0,width:bounds.width,height:22),options:[.mouseEnteredAndExited,.activeAlways],owner:hide)
    addTrackingArea(area);hoverArea=area
  }
  @objc private func toggleCollapse() { stack?.toggleCollapsed(effect.id) }
  @objc private func toggle() { stack?.setEnabled(effect, enabled.state != .off) }
  @objc private func open() { stack?.openColor(effect.id) }
  override func mouseDown(with event: NSEvent) { dragging = false; stack?.select(effect.id); if event.clickCount == 2 { name.beginRename() } }
  override func mouseDragged(with event: NSEvent) { guard let stack else { return }; dragging = true; stack.drag(effect, point: stack.convert(event.locationInWindow, from: nil), ended: false) }
  override func cancelOperation(_ sender: Any?) { dragging=false; stack?.cancelDrag() }
  override func mouseUp(with event: NSEvent) { if dragging, let stack { stack.drag(effect, point: stack.convert(event.locationInWindow, from: nil), ended: true) }; dragging = false }
  override func menu(for event: NSEvent) -> NSMenu? {
    let menu = NSMenu()
    for (title, selector) in [("Rename…", #selector(rename)), ("Reset", #selector(reset)), ("Delete", #selector(remove))] {
      let item = menu.addItem(withTitle: title, action: selector, keyEquivalent: ""); item.target = self
    }
    // WO-07 L2-A: another shape in the same matte (rank 2/3). L2-B: on every maskable entry (IN-03).
    if maskable {
      menu.addItem(.separator())
      for (title, selector) in [("Add Shape Mask", #selector(addShapeMask)), ("Add Draw Mask", #selector(addDrawMask))] {
        let item = menu.addItem(withTitle: title, action: selector, keyEquivalent: ""); item.target = self
      }
      // PERSON-MATTE S3: face masks go on colour entries AND mattes (Person = the cut-out of Chris); never on a keyer, whose
      // render refuses them (the old item there was a dead end).
      if effect.payload.kind != (L4BFault.on("pmatte-old-menu") ? "matte" : "keyer") { menu.addItem(faceMaskMenuItem()) }
    }
    return menu
  }
  /// All face and whole-frame model masks share this row-menu door (Left Eye = the person's own left).
  func faceMaskMenuItem() -> NSMenuItem {
    let item = NSMenuItem(title: "Add Face Mask", action: nil, keyEquivalent: ""), sub = NSMenu(title: "Add Face Mask")
    sub.autoenablesItems = false
    let writable = stack?.workspace?.mutationsAllowed == true
    for region in FaceRegionKind.allCases {
      if region == .person,ProcessInfo.processInfo.environment["EB_FCPL_MENU_RECEIPT"] == "1",ProcessInfo.processInfo.environment["EB_FAULT_FCPL"] == "menu" {continue}
      let r = sub.addItem(withTitle: FaceColorMenu.regionTitle(region), action: #selector(faceMaskChosen(_:)), keyEquivalent: "")
      r.target = self; r.representedObject = region.rawValue; r.isEnabled = writable
    }
    item.submenu = sub
    return item
  }
  @objc func faceMaskChosen(_ sender: NSMenuItem) {
    guard let raw = sender.representedObject as? String, let region = FaceRegionKind(rawValue: raw) else { return }
    stack?.addFaceMask(effect, region: region)
  }

  @objc private func rename() {
    name.beginRename()
  }
  @objc private func reset() { stack?.reset(effect) }
  @objc private func remove() { stack?.remove(effect) }
  @objc func addShapeMask() { stack?.addMask(effect, draw: false) }
  @objc func addDrawMask() { stack?.addMask(effect, draw: true) }
}

/// WO-07 L2-A (IN-03): one shape of a matte entry: enable, name, combine (the first row shows Add, disabled), Invert,
/// delete. Every control calls the §1 committing action (one step).
@MainActor final class MaskRowView: NSView {
  weak var owner: EffectRowView?
  private(set) var mask: EffectMask!
  var selected = false { didSet { needsLayout = true } }
  let enabled = InspectorCheckbox(checkboxWithTitle: "", target: nil, action: nil)
  let name = NSTextField(labelWithString: "")
  let combine = NSPopUpButton()
  let invert = InspectorCheckbox(checkboxWithTitle: "Invert", target: nil, action: nil)
  let delete = NSButton(title: "", target: nil, action: nil)
  override var isFlipped: Bool { true }
  override init(frame: NSRect) {
    super.init(frame: frame)
    combine.addItems(withTitles: ["Add", "Subtract", "Intersect"]); combine.controlSize = .small; combine.font = .systemFont(ofSize: 11)
    enabled.target = self; enabled.action = #selector(toggleEnabled)
    styleInspectorAction(combine)
    combine.target = self; combine.action = #selector(combineChanged)
    invert.target = self; invert.action = #selector(toggleInvert)
    delete.bezelStyle = .inline; delete.isBordered = false
    delete.image = NSImage(systemSymbolName: "minus.circle", accessibilityDescription: "Delete shape")
    delete.target = self; delete.action = #selector(remove); delete.toolTip = "Delete this shape"
    InspectorStyle.label(name); name.lineBreakMode = .byTruncatingTail
    for v in [enabled, name, combine, invert, delete] as [NSView] { addSubview(v) }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic mask row") }
  func show(_ mask: EffectMask, first: Bool, writable: Bool) {
    self.mask = mask
    enabled.state = mask.enabled ? .on : .off; name.stringValue = mask.name
    combine.selectItem(at: first ? 0 : ["add", "subtract", "intersect"].firstIndex(of: mask.combine.rawValue) ?? 0)
    combine.isEnabled = writable && !first
    invert.state = mask.invert ? .on : .off
    for c in [enabled, invert, delete] as [NSControl] { c.isEnabled = writable }
  }
  /// Every named control, for the layout proofs.
  var controlsForProof: [(String, NSView)] { [("mask enable", enabled), ("mask name", name), ("mask combine", combine), ("mask invert", invert), ("mask delete", delete)] }
  override func layout() {
    super.layout()
    InspectorStyle.card(self,selected:selected)
    let w = bounds.width
    enabled.frame = NSRect(x: 22, y: 1, width: 18, height: 20)
    delete.frame = NSRect(x: w - 26, y: 1, width: 22, height: 20)
    invert.frame = NSRect(x: w - 88, y: 1, width: 60, height: 20)
    combine.frame = NSRect(x: w - 176, y: 1, width: 86, height: 20)
    name.frame = NSRect(x: 42, y: 3, width: max(20, w - 176 - 44), height: 16)
  }
  override func draw(_ dirtyRect: NSRect) {
    InspectorStyle.panel.setFill();bounds.fill()
  }
  private var context: (Workspace, UUID, Set<UUID>)? {
    guard let row = owner, let stack = row.stack, let w = stack.workspace, let effect = row.effect else { return nil }
    return (w, effect.id, stack.itemIDs)
  }
  override func mouseDown(with event: NSEvent) { if let row = owner, let effect = row.effect { row.stack?.selectMask(effect: effect.id, mask: mask.id) } }
  @objc func toggleEnabled() { if let (w, e, items) = context { w.keyerSetMaskEnabled(enabled.state != .off, effect: e, mask: mask.id, items: items) } }
  @objc func combineChanged() {
    if let (w, e, items) = context { w.keyerSetMaskCombine(["add", "subtract", "intersect"][max(0, combine.indexOfSelectedItem)], effect: e, mask: mask.id, items: items) }
  }
  @objc func toggleInvert() { if let (w, e, items) = context { w.keyerSetMaskInvert(invert.state != .off, effect: e, mask: mask.id, items: items) } }
  @objc func remove() { if let (w, e, items) = context { w.keyerRemoveMask(effect: e, mask: mask.id, items: items) } }
}
