import AppKit
import EditBetterCore

// WO-07 lane L2-A (IN-03): a matte entry's editor for ONE of its shapes (the selected mask row, else the first). Shape
// masks: shape popup, Feather, Center X / Y, Width / Height (stored HALF sizes: the box shows 2×, typing W stores W/2),
// Rotation (degrees, + = counter-clockwise, KM-01). Path masks: Feather, the point count, "Edit Points on Viewer". The
// matte's Mix. Typed values and popups commit through the `Workspace+KeyerMenu` actions (one step); a field DRAG runs a
// `MaskEditSession` (hook K4): each event previews the build-only operation from the press value, release commits ONCE,
// Esc cancels (no step).
/// WO-07 L2-B SELF-INSPECTION 7: counts explicit needsDisplay writes made WHILE one of L2-B's layout() overrides runs
/// (MaskSection, ColorEffectEditors, KeyerEditorView, EffectRowView). AppKit's own invalidations do not pass through the
/// property setter, so this counts only the overrides' own side effects. Read by L2B-LAYOUTFX; must stay 0.
@MainActor enum LayoutSideEffects {
  static var marks = 0
  static var depth = 0
  static func during(_ body: () -> Void) { depth += 1; defer { depth -= 1 }; body() }
  static func noteDisplay() { if depth > 0 { marks += 1 } }
}

@MainActor final class MaskSection: NSView {
  weak var workspace: Workspace?
  override var needsDisplay: Bool { get { super.needsDisplay } set { LayoutSideEffects.noteDisplay(); super.needsDisplay = newValue } }
  private(set) var effect: Effect?, items: [TimelineItem] = []
  /// The mask the section edits (set by a mask row); nil = the first.
  var selectedMaskID: UUID?
  private(set) var mask: EffectMask?
  let maskName = NSTextField(labelWithString: "")
  let shapePopup = NSPopUpButton()
  let points = NSTextField(labelWithString: "")
  let editPoints = NSButton(title: "Edit Points on Viewer", target: nil, action: nil)
  /// path → (title, unit, units per dragged point, displayed = stored × scale)
  static let fields: [(path: String, title: String, unit: String, perPoint: Double, scale: Double)] = [
    ("feather", "Feather", "px", 1, 1), ("cx", "Center X", "px", 1, 1), ("cy", "Center Y", "px", 1, 1),
    ("half_width", "Width", "px", 1, 2), ("half_height", "Height", "px", 1, 2), ("rotation", "Rotation", "°", 1, 1)]
  /// WO-09 L4a: a face mask's static values (S0a C11 `.face` paths; never keyed: face masks are not animated).
  static let faceFields: [(path: String, title: String, unit: String, perPoint: Double, scale: Double)] = [
    ("shrink_expand", "Shrink/Expand", "px", 1, 1), ("erode", "Erode", "px", 1, 1), ("blur", "Blur", "px", 1, 1)]
  static var allFields: [(path: String, title: String, unit: String, perPoint: Double, scale: Double)] { fields + faceFields }
  private(set) var rows: [String: (label: NSTextField, field: MotionNumberField, unit: NSTextField)] = [:]
  /// WO-09 L4a face rows: Type and Color Test are read-only in Night A (PL-L4-8); Pick Face arms the viewer pick.
  let faceType = NSTextField(labelWithString: ""), colorTest = NSTextField(labelWithString: "")
  let pickFace = NSButton(title: "Pick Face", target: nil, action: nil)
  private var face: FaceMaskParams? { if case .face(let p)? = mask?.shape { return p }; return nil }
  private let mix = ColorPreviewSlider(value: 100, minValue: 0, maxValue: 100, target: nil, action: nil)
  private let mixNumber = ColorNumberField()
  private(set) var mixControl: InspectorColorControl!
  private var mixShown = ""
  /// WO-07 L2-B (IN-03, VO-06): the entry-level row, shown whenever the entry has a mask: "Mask:" Inside / Outside (a
  /// disabled "Mixed" item when the targets differ, PL-8) and View Masks (viewer only, `MaskTintStore`).
  let sideLabel = NSTextField(labelWithString: "Mask:")
  let sidePopup = NSPopUpButton()
  let viewMasks = InspectorCheckbox(checkboxWithTitle: "View Masks", target: nil, action: nil)
  /// WO-07 L2-B (IN-04): ◀ ◆ ▶ beside every geometry field (and one "points" row for a path's shape keys).
  private(set) var keyButtons: [String: (previous: NSButton, key: NSButton, next: NSButton)] = [:]
  /// Per path: "all" (◆), "none" (◇) or "mixed" (a dimmed ◆): a key at the playhead on every / no / some target.
  private(set) var keyStates: [String: String] = [:]
  private var isMatte: Bool { if case .matte? = effect?.payload { return true }; return false }
  /// The open field drag (one per gesture) and the value at the press.
  private(set) var dragSession: MaskEditSession?
  private var dragStart = 0.0
  /// F83: the (playhead, edit revision) the fields last showed; `playheadMayHaveMoved` skips when unchanged.
  private var shownAt: (playhead: Time, revision: UInt64)?
  /// F83: the last update made while the picture moved (at most ten a second, the Volume row's throttle).
  private var lastMovingUpdate = DispatchTime(uptimeNanoseconds: 0)
  /// F83 proof counter (L2-IN-C7): updates `playheadMayHaveMoved` made.
  private(set) var playheadUpdates = 0
  override var isFlipped: Bool { true }
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    InspectorStyle.card(self)
    InspectorStyle.label(maskName); maskName.font = .boldSystemFont(ofSize: 11); maskName.lineBreakMode = .byTruncatingTail
    InspectorStyle.label(points)
    shapePopup.addItems(withTitles: ["Rectangle", "Ellipse"]); shapePopup.controlSize = .small; shapePopup.font = .systemFont(ofSize: 11)
    for button in [shapePopup,sidePopup,editPoints,pickFace] { styleInspectorAction(button) }
    shapePopup.target = self; shapePopup.action = #selector(shapeChanged)
    editPoints.bezelStyle = .inline; editPoints.controlSize = .small; editPoints.target = self; editPoints.action = #selector(editPointsOnViewer)
    for v in [maskName, shapePopup, points, editPoints] as [NSView] { addSubview(v) }
    InspectorStyle.label(faceType); InspectorStyle.label(colorTest); faceType.alignment = .right
    pickFace.bezelStyle = .inline; pickFace.controlSize = .small; pickFace.target = self; pickFace.action = #selector(pickFaceClicked)
    pickFace.toolTip = "Click the face in the viewer that this mask should follow"
    for v in [faceType, colorTest, pickFace] as [NSView] { v.isHidden = true; addSubview(v) }
    for spec in Self.allFields {
      let label = NSTextField(labelWithString: spec.title), unit = NSTextField(labelWithString: spec.unit), field = MotionNumberField(frame: .zero)
      InspectorStyle.label(label); InspectorStyle.label(unit); unit.textColor = InspectorStyle.unit
      field.name = spec.path; field.identifier = NSUserInterfaceItemIdentifier(spec.path)
      field.target = self; field.action = #selector(typed(_:))
      let path = spec.path
      // F83 fix 1 (the transform fields' VI-03 record): what typing began against, so a moving playhead never
      // retargets it and unchanged text is never an edit.
      field.onBeginEditing = { [weak self] f in self?.beginTyping(f, path: path) }
      field.scrubBegan = { [weak self] _ in self?.beginDrag(path) ?? false }
      field.scrubMoved = { [weak self] _, dx, flags in self?.dragMoved(path, dx: dx, fine: flags.contains(.option)) }
      field.scrubEnded = { [weak self] _, commit in self?.endDrag(commit: commit) }
      rows[spec.path] = (label, field, unit)
      for v in [label, field, unit] as [NSView] { addSubview(v) }
    }
    InspectorStyle.label(sideLabel)
    sidePopup.addItems(withTitles: ["Inside", "Outside", "Mixed"]); sidePopup.autoenablesItems = false
    sidePopup.item(at: 2)?.isEnabled = false; sidePopup.controlSize = .small; sidePopup.font = .systemFont(ofSize: 11)
    sidePopup.target = self; sidePopup.action = #selector(sideChanged)
    viewMasks.target = self; viewMasks.action = #selector(viewMasksChanged); viewMasks.toolTip = "Tint where the masks apply in the viewer (not saved)"
    for v in [sideLabel, sidePopup, viewMasks] as [NSView] { addSubview(v) }
    for path in Self.fields.map(\.path) + ["points"] {
      let previous = Self.keyButton("◀", "Previous keyframe", self, #selector(previousKey(_:)))
      let key = Self.keyButton("◇", "Add or remove a keyframe at the playhead", self, #selector(toggleKey(_:)))
      let next = Self.keyButton("▶", "Next keyframe", self, #selector(nextKey(_:)))
      for b in [previous, key, next] { b.identifier = NSUserInterfaceItemIdentifier(path); addSubview(b) }
      keyButtons[path] = (previous, key, next)
    }
    InspectorSliderCell.install(on: mix, defaultValue: MatteParams().mix)
    mix.began = { [weak self] in self?.beginMix() }
    mix.changed = { [weak self] value in self?.mixNumber.stringValue = ColorControlValue.text(value); self?.workspace?.colorSession?.preview(["mix": .number(value)]) }
    mix.ended = { [weak self] commit in self?.finishMix(commit) }
    mix.reset = { [weak self] in self?.setMix(MatteParams().mix) }
    mixNumber.identifier = NSUserInterfaceItemIdentifier("mix"); mixNumber.target = self; mixNumber.action = #selector(mixTyped(_:))
    mixControl = InspectorColorControl(title: "Mix", slider: mix, field: mixNumber, defaultValue: MatteParams().mix)
    addSubview(mixControl)
  }
  required init?(coder: NSCoder) { fatalError("Programmatic view") }

  private var isPath: Bool { if case .path? = mask?.shape { return true }; return false }
  /// L2-B: the entry row (28 pt) on top whenever there is a mask; then rows from y 32 (24 pt each), then Mix (4 + 22,
  /// matte entries only) and an 8 pt margin.
  private var top: CGFloat { mask == nil ? 0 : 28 }
  var contentHeight: CGFloat { top + (isPath ? 32 + 24 * 2 : face != nil ? 32 + 24 * 4 : 32 + 24 * 6) + (isMatte ? 26 : 0) + 8 }
  private static func keyButton(_ title: String, _ tip: String, _ target: AnyObject, _ action: Selector) -> NSButton {
    let b = NSButton(title: title, target: target, action: action)
    b.isBordered = false; b.font = .systemFont(ofSize: 11); b.toolTip = tip
    return b
  }

  func refresh(effect: Effect, items: [TimelineItem]) {
    if dragSession?.isActive == true { return }
    if let session = workspace?.colorSession, session.effect.id == effect.id, Set(session.items.map(\.id)) == Set(items.map(\.id)) { return }
    self.effect = effect; self.items = items
    let masks = ColorInspectorActions.commonMasks(effect: effect, items: items)
    if let id = selectedMaskID, !masks.contains(where: { $0.id == id }) { selectedMaskID = nil }
    mask = masks.first { $0.id == selectedMaskID } ?? masks.first
    let writable = workspace?.mutationsAllowed == true
    maskName.stringValue = mask?.name ?? "No shapes. Use Add Shape Mask on the row's menu."
    switch mask?.shape {
    case .ellipse?: shapePopup.selectItem(at: 1)
    default: shapePopup.selectItem(at: 0)
    }
    viewMasks.isEnabled = true
    shapePopup.isHidden = mask == nil || isPath || face != nil; shapePopup.isEnabled = writable && face == nil
    editPoints.isEnabled = writable
    if case .path(let p)? = mask?.shape { points.stringValue = "Points: \(p.count)" } else { points.stringValue = "" }
    points.isHidden = !isPath; editPoints.isHidden = !isPath
    let faceNames = Set(Self.faceFields.map(\.path))
    for spec in Self.allFields {
      guard let row = rows[spec.path] else { continue }
      let visible = mask != nil && (face != nil ? faceNames.contains(spec.path) : !faceNames.contains(spec.path) && (spec.path == "feather" || !isPath))
      for v in [row.label, row.field, row.unit] as [NSView] { v.isHidden = !visible }
    }
    // WO-09 L4a: the face rows (FIX2 (1): every editing control follows `writable`; View Masks stays view-only).
    for v in [faceType, colorTest, pickFace] as [NSView] { v.isHidden = face == nil }
    faceType.stringValue = face.map { "Type: " + FaceColorMenu.regionTitle($0.region) } ?? ""
    colorTest.stringValue = face.map { "Color Test: " + ($0.colorTest ? "On" : "Off") } ?? ""
    pickFace.isEnabled = writable
    if case .number(let value)? = ColorInspectorActions.value(effect: effect, items: items, path: "mix") {
      mixNumber.stringValue = ColorControlValue.text(value); mixNumber.placeholderString = nil; mix.actualValue = value; mix.doubleValue = value
    } else { mixNumber.stringValue = ""; mixNumber.placeholderString = "Mixed" }
    mixShown = mixNumber.stringValue; mixNumber.resetEditTracking(); mixNumber.isEnabled = writable; mix.isEnabled = writable
    mixControl.isHidden = !isMatte   // Mix is a MatteParams field (L2-B): other entries keep their own Mix
    refreshEntryRow(writable: writable)
    showValuesAtPlayhead(writable: writable)
    needsLayout = true
    // A face mask has no handles on the viewer overlay (its outline is lane 5's FaceOverlay): clear the overlay.
    if face != nil { workspace?.root.viewer.maskOverlay.showMasks([], effectID: nil, items: []) }
    else { workspace?.root.viewer.maskOverlay.showMasks(mask.map { [$0] } ?? [], effectID: effect.id, items: Set(items.map(\.id))) }
  }
  override func layout() { LayoutSideEffects.during { layoutSection() } }
  private func layoutSection() {
    super.layout()
    let w = bounds.width, t = top
    sideLabel.frame = NSRect(x: 21, y: 7, width: 40, height: 18)
    sidePopup.frame = NSRect(x: 63, y: 4, width: 96, height: 22)
    viewMasks.frame = NSRect(x: 165, y: 5, width: max(20, min(100, w - 171)), height: 20)
    maskName.frame = NSRect(x: 21, y: t + 6, width: max(20, w - 21 - 132), height: 18)
    shapePopup.frame = NSRect(x: w - 126, y: t + 3, width: 120, height: 22)
    faceType.frame = NSRect(x: w - 126, y: t + 6, width: 120, height: 18)
    // ◀ ◆ ▶ right of the unit (x ≥ 225), 18 pt each.
    let kx = max(225, w - 62)
    func keys(_ path: String, _ y: CGFloat) {
      guard let b = keyButtons[path] else { return }
      for (i, button) in [b.previous, b.key, b.next].enumerated() { button.frame = NSRect(x: kx + CGFloat(i) * 19, y: y + 1, width: 18, height: 20) }
    }
    var y: CGFloat = t + 32
    for spec in Self.allFields where !(rows[spec.path]?.field.isHidden ?? true) {
      guard let row = rows[spec.path] else { continue }
      row.label.frame = NSRect(x: 21, y: y + 3, width: 90, height: 18)
      row.field.frame = NSRect(x: 115, y: y + 1, width: 80, height: 20)
      row.unit.frame = NSRect(x: 199, y: y + 3, width: 24, height: 18)
      keys(spec.path, y)
      y += 24
    }
    if face != nil {
      colorTest.frame = NSRect(x: 21, y: y + 3, width: 120, height: 18)
      pickFace.frame = NSRect(x: 145, y: y + 1, width: max(60, min(90, w - 151)), height: 20)
      y += 24
    }
    if isPath {
      points.frame = NSRect(x: 21, y: y + 3, width: 90, height: 18)
      editPoints.frame = NSRect(x: 115, y: y + 1, width: max(60, min(106, kx - 119)), height: 20)
      keys("points", y)
      y += 24
    }
    mixControl.frame = NSRect(x: 0, y: y + 4, width: w, height: 22)
  }
  /// Every visible named control, for the layout proofs (IN-C1).
  var controlsForProof: [(String, NSView)] {
    var list: [(String, NSView)] = mask == nil ? [] : [("mask side label", sideLabel), ("mask side", sidePopup), ("view masks", viewMasks)]
    list.append(("mask name", maskName))
    if !shapePopup.isHidden { list.append(("shape popup", shapePopup)) }
    if face != nil { list.append(("face type", faceType)) }
    for spec in Self.allFields { if let row = rows[spec.path], !row.field.isHidden { list += [(spec.title + " label", row.label), (spec.title, row.field), (spec.title + " unit", row.unit)] } }
    if isPath { list += [("points", points), ("edit points", editPoints)] }
    if face != nil { list += [("color test", colorTest), ("pick face", pickFace)] }
    for path in Self.fields.map(\.path) + ["points"] {
      if let b = keyButtons[path], !b.key.isHidden { list += [(path + " ◀", b.previous), (path + " ◆", b.key), (path + " ▶", b.next)] }
    }
    return mixControl.isHidden ? list : list + [("Mix", mixControl)]
  }
  func cancelInteraction() {
    for row in rows.values where row.field.isScrubbing { row.field.cancelOperation(nil) }
    if let s = dragSession { dragSession = nil; s.cancel(reason: nil) }
    mixControl.cancelFieldScrub(); mix.cancelTracking()
  }

  // MARK: typed values and popups (one step each through the committing actions)
  private var itemIDs: Set<UUID> { Set(items.map(\.id)) }
  static func scale(_ path: String) -> Double { allFields.first { $0.path == path }?.scale ?? 1 }
  /// F83 fix 1: the entry, mask and targets a box's typing began on (with the field's `EditContext`: document, edit
  /// revision, history and the playhead).
  private var typingTargets: [String: (effect: UUID, mask: UUID, items: Set<UUID>)] = [:]
  private func beginTyping(_ field: MotionNumberField, path: String) {
    guard let w = workspace, let effect, let mask else { field.editContext = nil; typingTargets[path] = nil; return }
    field.editContext = MotionNumberField.EditContext(items: items.map(\.id).sorted { $0.uuidString < $1.uuidString }, document: w.documentGeneration,
      revision: w.editor.revision, history: w.editor.project.timelineHistory, playhead: w.keyerPlayhead)
    typingTargets[path] = (effect.id, mask.id, itemIDs)
  }
  /// IN-03 typed value (Return, or leaving the box when it sends its action). Mirrors `VideoInspectorSection.commit`:
  /// unchanged text (against the text when typing BEGAN, since F83 moves `shownText` with the playhead) adds nothing;
  /// a selection / project / clip change while typing refuses with a status line; otherwise the value is written AT
  /// THE PLAYHEAD WHERE TYPING BEGAN. Never retarget a typed value.
  @objc func typed(_ sender: MotionNumberField) {
    guard let path = sender.identifier?.rawValue else { return }
    let started = sender.editStartText, context = sender.editContext, target = typingTargets.removeValue(forKey: path)
    sender.endEditingRecord()
    let text = sender.stringValue.replacingOccurrences(of: "−", with: "-")
    guard let effect, let mask, let w = workspace else { sender.stringValue = sender.shownText; return }
    if sender.stringValue == (started ?? sender.shownText) { sender.stringValue = sender.shownText; return }
    if let context {
      var changed: String?
      if target.map({ $0.effect != effect.id || $0.mask != mask.id || $0.items != itemIDs }) ?? false
        || context.items != items.map(\.id).sorted(by: { $0.uuidString < $1.uuidString }) { changed = "The selection changed while you were typing" }
      else if context.document != w.documentGeneration || context.history != w.editor.project.timelineHistory { changed = "The project changed while you were typing" }
      else if context.revision != w.editor.revision { changed = "The clip was edited while you were typing" }
      if let changed {
        sender.stringValue = sender.shownText
        w.keyerStatus(changed + ", so nothing was changed")
        return
      }
    }
    guard let shownValue = Double(text), shownValue.isFinite else { sender.stringValue = sender.shownText; return }
    let values = [path: shownValue / Self.scale(path)]
    if face != nil {
      // WO-09 L4a F5: keyerSetMask's own door (one step), with a refusal shown in plain English.
      do { try w.keyerApply(w.keyerMaskOperation(.setValues(values), effect: effect.id, mask: mask.id, items: itemIDs, project: w.project, at: context?.playhead)) }
      catch { refused(w, error) }
    } else { w.keyerSetMask(effect: effect.id, mask: mask.id, items: itemIDs, values: values, at: context?.playhead) }
    // The box shows the value at the CURRENT playhead (the commit refreshed `shownText`; a refused value puts it back).
    sender.stringValue = sender.shownText
  }
  @objc func shapeChanged() {
    guard let effect, let mask else { return }
    let shape = shapePopup.indexOfSelectedItem == 1 ? "ellipse" : "rectangle"
    if case .ellipse = mask.shape, shape == "ellipse" { return }
    if case .rectangle = mask.shape, shape == "rectangle" { return }
    workspace?.keyerSetMaskShape(shape, effect: effect.id, mask: mask.id, items: itemIDs)
  }
  @objc func editPointsOnViewer() { if let effect, let mask { workspace?.keyerEditPointsOnViewer(effect: effect.id, mask: mask.id, items: itemIDs) } }

  // MARK: field drags (hook K4): preview the build-only op from the press value, commit ONCE on release
  private func beginDrag(_ path: String) -> Bool {
    guard let w = workspace, let effect, let mask else { return false }
    guard let session = MaskEditSession.begin(host: w, items: itemIDs, effectID: effect.id) else { w.keyerStatus(Workspace.keyerBusyText); return false }
    guard let start = ColorInspectorActions.maskValue(effect: effect, maskID: mask.id, items: items, path: path, project: session.baseline, playhead: w.keyerPlayhead) else {
      session.cancel(reason: nil); return false   // Mixed: a drag needs one start value (typing still writes every target)
    }
    dragSession = session; dragStart = start
    return true
  }
  /// The value a drag of `dx` points from the press gives (absolute from the press, never cumulative).
  static func dragValue(start: Double, path: String, dx: Double, fine: Bool) -> Double {
    let spec = allFields.first { $0.path == path }!
    return start + dx * spec.perPoint * (fine ? 0.1 : 1) / spec.scale
  }
  private func dragMoved(_ path: String, dx: Double, fine: Bool) {
    guard let w = workspace, let s = dragSession, let effect, let mask else { return }
    let value = Self.dragValue(start: dragStart, path: path, dx: dx, fine: fine)
    rows[path]?.field.stringValue = ColorControlValue.text(value * Self.scale(path))
    do { try s.preview(w.keyerMaskOperation(.setValues([path: value]), effect: effect.id, mask: mask.id, items: itemIDs, project: s.baseline)) }
    catch { refused(w, error) }
  }
  /// A refusal's status line: plain English on a face mask row (F5); a shape row keeps WO-07's text.
  private func refused(_ w: Workspace, _ error: Error) {
    let text = Workspace.keyerErrorText(error)
    w.keyerStatus(face != nil ? FaceColorMenu.plainText(text) : text)
  }
  private func endDrag(commit: Bool) {
    guard let s = dragSession else { return }
    dragSession = nil
    if commit, s.pending != nil { s.commit() } else { s.cancel(reason: nil) }
    workspace?.root.inspector.refreshLUTSection()
  }

  // MARK: the matte's Mix (the colour session, like every other Mix)
  private func beginMix() { if let effect { workspace?.beginColor(effect: effect, items: items) } }
  private func finishMix(_ commit: Bool) {
    if let session = workspace?.colorSession { session.finish(commit: commit) } else { workspace?.root.inspector.refreshLUTSection() }
  }
  func setMix(_ value: Double) { if let effect { workspace?.keyerSetValues(effect: effect.id, items: itemIDs, values: ["mix": .number(value)]) } }
  @objc func mixTyped(_ sender: NSTextField) {
    guard let effect else { return }
    var current: Double?
    if case .number(let v)? = ColorInspectorActions.value(effect: effect, items: items, path: "mix") { current = v }
    if let value = ColorControlValue.editedNumber(sender.stringValue, displayed: mixShown, current: current, didChange: (sender as? ColorNumberField)?.consumeEdit() == true) { setMix(value) }
  }

  // MARK: WO-07 L2-B entry row and keyframe buttons
  /// The entry row (side + View Masks) and the ◀ ◆ ▶ buttons from the shown entry, at the playhead.
  private func refreshEntryRow(writable: Bool) {
    let shown = mask != nil
    for v in [sideLabel, sidePopup, viewMasks] as [NSView] { v.isHidden = !shown }
    if let effect, shown {
      switch ColorInspectorActions.maskSide(effect: effect, items: items) {
      case .inside?: sidePopup.selectItem(at: 0); sidePopup.item(at: 2)?.isHidden = true
      case .outside?: sidePopup.selectItem(at: 1); sidePopup.item(at: 2)?.isHidden = true
      case nil: sidePopup.item(at: 2)?.isHidden = false; sidePopup.selectItem(at: 2)
      }
      for (i, item) in sidePopup.itemArray.enumerated() where i < 2 { item.state = sidePopup.indexOfSelectedItem == i ? .on : .off }
      sidePopup.isEnabled = writable
      viewMasks.state = viewMasksOn(effect) ? .on : .off
    }
    for path in Self.fields.map(\.path) + ["points"] {
      guard let b = keyButtons[path] else { continue }
      let visible = shown && (path == "points" ? isPath : !(rows[path]?.field.isHidden ?? true))
      for v in [b.previous, b.key, b.next] { v.isHidden = !visible; v.isEnabled = writable }
    }
  }
  /// F83: the field values and the ◆ glyphs AT THE PLAYHEAD, for the fields and buttons already shown. Shared by
  /// `refresh` and `playheadMayHaveMoved`; never touches visibility, layout or the viewer overlay (it has its own watch).
  /// A keyed value prints orange, like the transform fields.
  private func showValuesAtPlayhead(writable: Bool) {
    keyStates = [:]
    guard let effect, let mask, let w = workspace else { return }
    shownAt = (w.keyerPlayhead, w.editor.revision)
    for spec in Self.allFields {
      guard let row = rows[spec.path], !row.field.isHidden else { continue }
      let value = ColorInspectorActions.maskValue(effect: effect, maskID: mask.id, items: items, path: spec.path, project: w.project, playhead: w.keyerPlayhead)
      row.field.placeholderString = value == nil ? "Mixed" : nil
      row.field.show(value.map { ColorControlValue.text($0 * spec.scale) } ?? "", enabled: writable, tooltip: nil)
      row.field.textColor = isKeyed(spec.path) ? .systemOrange : InspectorStyle.value
    }
    for path in Self.fields.map(\.path) + ["points"] {
      guard let b = keyButtons[path], !b.key.isHidden else { continue }
      let state = keyState(path)
      keyStates[path] = state
      b.key.title = state == "none" ? "◇" : "◆"
      b.key.alphaValue = state == "mixed" ? 0.45 : 1
    }
  }
  /// True when `path` has keys on the shown mask on any target.
  private func isKeyed(_ path: String) -> Bool {
    guard let effect, let mask else { return false }
    return ColorInspectorActions.targets(effect: effect, items: items).contains { itemID, effectID in
      let own = items.first { $0.id == itemID }?.effects.first { $0.id == effectID }?.masks?.masks.first { $0.id == mask.id }
      return own?.tracks.first { $0.path == path }?.keys.isEmpty == false
    }
  }
  /// F83: the playhead moved (Workspace.updateStatus): the values and ◆ follow it; stopped → now, while the picture
  /// moves → at most ten times a second. Skips a hidden section, an open field drag, and an open colour session on this
  /// entry (the same guards as `refresh`).
  func playheadMayHaveMoved(moving: Bool) {
    guard !isHiddenOrHasHiddenAncestor, let w = workspace, let effect, mask != nil, dragSession == nil else { return }
    if let session = w.colorSession, session.effect.id == effect.id, Set(session.items.map(\.id)) == itemIDs { return }
    if let shown = shownAt, shown.playhead == w.keyerPlayhead, shown.revision == w.editor.revision { return }
    if moving {
      let now = DispatchTime.now()
      guard now.uptimeNanoseconds - lastMovingUpdate.uptimeNanoseconds > 100_000_000 else { return }
      lastMovingUpdate = now
    }
    playheadUpdates += 1
    showValuesAtPlayhead(writable: w.mutationsAllowed)
  }
  /// A key at the playhead on every target ("all"), on none ("none"), or on some ("mixed"). A target the playhead is
  /// not over counts as no key there.
  private func keyState(_ path: String) -> String {
    guard let effect, let mask, let w = workspace, let sequence = try? Editor.current(w.project) else { return "none" }
    let flags = ColorInspectorActions.targets(effect: effect, items: items).map { itemID, effectID -> Bool in
      guard let own = items.first(where: { $0.id == itemID })?.effects.first(where: { $0.id == effectID })?.masks?.masks.first(where: { $0.id == mask.id }),
        let tau = MotionTime.contentTime(of: itemID, at: w.keyerPlayhead, in: sequence) else { return false }
      if path == "points" { return own.shapeKeys.contains { $0.time == tau } }
      return own.tracks.first { $0.path == path }?.keys.contains { $0.time == tau } ?? false
    }
    return flags.allSatisfy { $0 } && !flags.isEmpty ? "all" : flags.contains(true) ? "mixed" : "none"
  }
  @objc func sideChanged() {
    guard let effect, sidePopup.indexOfSelectedItem < 2 else { return }
    workspace?.keyerSetMaskSide(sidePopup.indexOfSelectedItem == 1 ? .outside : .inside, effect: effect.id, items: itemIDs)
    workspace?.root.inspector.refreshLUTSection()
  }
  @objc func viewMasksChanged() {
    guard let effect, let w = workspace else { return }
    if face != nil {
      // WO-09 L4a (Q-L4a-4): on a face mask the same checkbox shows the face mask tint (viewer only, never saved).
      for (item, entry) in ColorInspectorActions.targets(effect: effect, items: items) { w.faceSetMaskView(item: item, effect: entry, viewMasks.state == .on) }
    } else { w.keyerSetViewMasks(viewMasks.state == .on, effect: effect.id, items: itemIDs) }
    viewMasks.state = viewMasksOn(effect) ? .on : .off
  }
  private func viewMasksOn(_ effect: Effect) -> Bool {
    if face != nil {
      let targets = ColorInspectorActions.targets(effect: effect, items: items)
      return !targets.isEmpty && targets.allSatisfy { FaceMaskViewStore.shared.value(itemID: $0.0, effectID: $0.1) == .tint }
    }
    return workspace?.keyerViewMasksOn(effect: effect.id, items: itemIDs) == true
  }
  /// WO-09 L4a: arms the viewer pick for exactly this row's mask (the first target piece when several are selected).
  @objc func pickFaceClicked() {
    guard let effect, let mask, face != nil, let w = workspace, w.mutationsAllowed,
      let target = ColorInspectorActions.targets(effect: effect, items: items).sorted(by: { $0.0.uuidString < $1.0.uuidString }).first else { return }
    w.faceArmPick(.face(item: target.0, effect: target.1, mask: mask.id))
    w.faceStatus("Pick Face: click the face in the viewer")
  }
  @objc func toggleKey(_ sender: NSButton) {
    guard let effect, let mask, let path = sender.identifier?.rawValue else { return }
    workspace?.keyerToggleMaskKey(path: path, effect: effect.id, mask: mask.id, items: itemIDs)
  }
  @objc func previousKey(_ sender: NSButton) { step(sender, forward: false) }
  @objc func nextKey(_ sender: NSButton) { step(sender, forward: true) }
  private func step(_ sender: NSButton, forward: Bool) {
    guard let effect, let mask, let path = sender.identifier?.rawValue, let w = workspace else { return }
    w.keyerStepMaskKey(path: path, effect: effect.id, mask: mask.id, items: itemIDs, forward: forward)
    w.root.inspector.refreshLUTSection()
  }
}
