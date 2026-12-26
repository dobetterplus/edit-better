import AppKit
import EditBetterCore

// WO-07 lane L2-A (KC-C1 "the lane 2 control's action method"): every hand-path action the keyer editor, the mask
// section, the effects list's Add popup, the row menus and Clip ▸ Add Keyer / Shape Mask / Draw Mask call. Views never
// build operations themselves. Two kinds, never mixed: BUILD-ONLY (`keyerMaskOperation`: returns an operation, no
// commit, no store write, no status) and COMMITTING (one line each through `keyerApply`: one undo step, or a status
// line and no step).
extension Workspace {
  // MARK: build-only

  /// The ONE mask construction (Core `KeyerMaskBuild`, PL-2 (c)); L3-A's `add_mask` / `set_mask` / `remove_mask`
  /// routes call the same Core function.
  /// `at`: the playhead a value belongs to (F83 fix 1: a typed value is written where typing began); nil = now.
  func keyerMaskOperation(_ change: KeyerMaskChange, effect: UUID, mask: UUID?, items: Set<UUID>, project: Project, at playhead: Time? = nil) throws -> EditOperation {
    try KeyerMaskBuild.operation(change, effect: effect, mask: mask, items: items, project: project, playhead: playhead ?? keyerPlayhead)
  }

  // MARK: committing (one undo step each, or a status line and none)

  func keyerAddMaskToMatte(kind: String, effect: UUID, items: Set<UUID>) { keyerCommitMask(.add(shape: kind), effect: effect, mask: nil, items: items) }
  func keyerSetMask(effect: UUID, mask: UUID, items: Set<UUID>, values: [String: Double], at playhead: Time? = nil) {
    keyerCommitMask(.setValues(values), effect: effect, mask: mask, items: items, at: playhead)
  }
  func keyerRemoveMask(effect: UUID, mask: UUID, items: Set<UUID>) { keyerCommitMask(.remove, effect: effect, mask: mask, items: items) }
  func keyerSetMaskEnabled(_ on: Bool, effect: UUID, mask: UUID, items: Set<UUID>) { keyerCommitMask(.setEnabled(on), effect: effect, mask: mask, items: items) }
  func keyerSetMaskCombine(_ combine: String, effect: UUID, mask: UUID, items: Set<UUID>) { keyerCommitMask(.setCombine(combine), effect: effect, mask: mask, items: items) }
  func keyerSetMaskInvert(_ on: Bool, effect: UUID, mask: UUID, items: Set<UUID>) { keyerCommitMask(.setInvert(on), effect: effect, mask: mask, items: items) }
  func keyerSetMaskShape(_ shape: String, effect: UUID, mask: UUID, items: Set<UUID>) { keyerCommitMask(.setShape(shape), effect: effect, mask: mask, items: items) }
  private func keyerCommitMask(_ change: KeyerMaskChange, effect: UUID, mask: UUID?, items: Set<UUID>, at playhead: Time? = nil) {
    do { try keyerApply(keyerMaskOperation(change, effect: effect, mask: mask, items: items, project: project, at: playhead)) }
    catch { keyerStatus(Self.keyerErrorText(error)) }
  }

  /// Keyer / matte numbers (tolerance, softness, chroma_smoothing, spill_level, mix, invert): the colour hand path
  /// (`setColor` → S0-C2's `ColorInspectorActions.set`), one step.
  func keyerSetValues(effect: UUID, items: Set<UUID>, values: [String: ParamValue]) {
    let targets = ColorInspectorActions.items(project: project, selection: items)
    guard let entry = targets.first?.effects.first(where: { $0.id == effect }) else { return }
    setColor(effect: entry, items: targets, values: values)
  }

  /// IN-01 "Keyer": samples the green at the playhead (KY-08) and adds ONE keyer to every selected video item, placed by
  /// S0-C2's default (directly below the first Custom LUT / conversion, else at the bottom: placement nil here). The
  /// result is read from the project, not the outcome struct (PL-1): revision unchanged = refused (the status
  /// `keyerSample` already showed stays); changed = committed, new id = the one effect present now and absent before.
  func keyerAddKeyer() async {
    guard keyerPreviewGateOpen else { keyerStatus(Self.keyerBusyText); return }
    let targets = ColorInspectorActions.items(project: project, selection: selection)
    guard !targets.isEmpty else { return }
    let before = keyerProject, revision = keyerDocument.revision
    let stack = root.inspector.effectStack
    keyerStatus("Sampling the green…"); stack.setSampling(true)
    _ = await keyerSample(KeySampleIntent(purpose: .add, items: Set(targets.map(\.id))))
    stack.setSampling(false)
    guard keyerDocument.revision != revision else { return }
    let added = Self.keyerNewEffects(before: before, after: keyerProject, items: Set(targets.map(\.id)))
    guard let id = added.first else { return }
    let failed = targets.filter { item in
      guard let entry = (try? Editor.current(keyerProject)).flatMap({ TimelineAccess.item(item.id, in: $0) })?.effects.first(where: { $0.id == id }),
        case .keyer(let p) = entry.payload else { return false }
      return p.key == nil
    }
    if failed.isEmpty { keyerStatus("Keyer added.") }
    else { keyerStatus(Self.keyerNoGreenText(failed.map { keyerDisplayName($0) })) }
    root.inspector.selectEffect(id)
  }
  /// IN-01 "Shape Mask": a new matte entry with one rectangle (or ellipse) at KM-06's per-plane defaults.
  func keyerAddShapeMask(_ kind: String) {
    let targets = Set(ColorInspectorActions.items(project: project, selection: selection).map(\.id))
    guard !targets.isEmpty else { return }
    let before = keyerProject
    do { try keyerApply(KeyerEdits.addMatte(items: targets, project: project, shape: kind)) }
    catch { keyerStatus(Self.keyerErrorText(error)); return }
    if let id = Self.keyerNewEffects(before: before, after: keyerProject, items: targets).first { root.inspector.selectEffect(id) }
  }
  /// "+ Add Correction" ▸ Person / Foreground / Background / Clothes / All Skin Mask: a new cut-out holding that one mask,
  /// one step, the same kind of entry Shape Mask makes.
  func keyerAddRegionMask(_ region: FaceRegionKind) {
    let targets = Set(ColorInspectorActions.items(project: project, selection: selection).map(\.id))
    guard !targets.isEmpty else { return }
    // Without Final Cut's model these masks find nothing, and a cut-out of nothing would black out the clip.
    if let missing = FinalCutAutoMask.note(region: region) { keyerStatus("\(region.title) mask not added. " + missing); return }
    let before = keyerProject
    do { try keyerApply(KeyerEdits.addRegionMatte(items: targets, project: project, region: region, playhead: keyerPlayhead)) }
    catch {
      if case EditError.invalid(let message) = error { keyerStatus(FaceColorMenu.plainText(message)) } else { keyerStatus(Self.keyerErrorText(error)) }
      return
    }
    keyerStatus("\(region.title) mask added" + (targets.count > 1 ? " to \(targets.count) clips" : ""))
    if let id = Self.keyerNewEffects(before: before, after: keyerProject, items: targets).first { root.inspector.selectEffect(id) }
  }
  /// IN-01 "Draw Mask": draw mode in L3's overlay; the step happens when the shape closes (L3-A). Until L3-A the overlay's
  /// `beginDraw` is empty, so this visibly does nothing (PL-8).
  func keyerAddDrawMask() {
    let targets = Set(ColorInspectorActions.items(project: project, selection: selection).map(\.id))
    guard !targets.isEmpty else { return }
    keyerBeginDrawMask(items: targets, effectID: nil)
  }
  func keyerAddDrawMaskToMatte(effect: UUID, items: Set<UUID>) { keyerBeginDrawMask(items: items, effectID: effect) }
  /// The keyer editor's "Sample": re-samples the key at the playhead. A refusal (KY-08 no green) leaves the outcome's
  /// text exactly and no step.
  func keyerResample(effect: UUID, items: Set<UUID>) async {
    guard keyerPreviewGateOpen else { keyerStatus(Self.keyerBusyText); return }
    let revision = keyerDocument.revision, stack = root.inspector.effectStack
    keyerStatus("Sampling the green…"); stack.setSampling(true)
    _ = await keyerSample(KeySampleIntent(purpose: .resample, items: items, effectID: effect))
    stack.setSampling(false)
    if keyerDocument.revision != revision { keyerStatus("Key sampled.") }
  }
  /// The eyedropper: arms L3's overlay for one click (the pick and its step are L3-A's; empty until then, PL-8).
  func keyerArmEyedropper(effect: UUID, items: Set<UUID>) { keyerArmPick(items: items, effectID: effect) }
  /// The View popup (KY-11): the viewer only, never an edit (no undo step, project bytes unchanged).
  func keyerSetView(_ view: KeyerView, effect: UUID, items: Set<UUID>) {
    let targets = ColorInspectorActions.items(project: project, selection: items)
    guard let entry = targets.first?.effects.first(where: { $0.id == effect }) else { return }
    for (item, target) in ColorInspectorActions.targets(effect: entry, items: targets) { keyerSetView(item: item, effect: target, view) }
  }
  /// "Edit Points on Viewer" for a path mask: tells the overlay which mask is being edited (Q-S, PL-3; the overlay's
  /// `showMasks` is empty until L3-A, which may switch this call to its own signature). Not an edit.
  func keyerEditPointsOnViewer(effect: UUID, mask: UUID, items: Set<UUID>) {
    let targets = ColorInspectorActions.items(project: project, selection: items)
    guard let entry = targets.first?.effects.first(where: { $0.id == effect }) else { return }
    root.viewer.maskOverlay.showMasks(ColorInspectorActions.commonMasks(effect: entry, items: targets).filter { $0.id == mask }, effectID: entry.id, items: Set(targets.map(\.id)))
  }

  // MARK: Clip menu (IN-01)

  /// The Clip menu's enablement: the kit precedent's `.toggleEnabled` gate (read-only, history-locked, sheet up) plus
  /// `KeyerMenuAction.enabled` (≥ 1 selected video item, preview gate open). The key-window test stays in the delegate.
  func keyerMenuEnabled(_ action: KeyerMenuAction) -> Bool {
    menuEnabled(.toggleEnabled) && KeyerMenuAction.enabled(action, items: ColorInspectorActions.items(project: project, selection: selection).count,
      gateOpen: keyerPreviewGateOpen)
  }
  func keyerMenu(_ action: KeyerMenuAction) {
    switch action {
    case .addKeyer: Task { await keyerAddKeyer() }
    case .addShapeMask: keyerAddShapeMask("rectangle")
    case .addDrawMask: keyerAddDrawMask()
    }
  }

  // MARK: text and helpers

  static let keyerBusyText = "Finish the current drag first."
  /// KY-10: the status line names every item whose sampling found no green (it got a Keyer with no key).
  static func keyerNoGreenText(_ names: [String]) -> String {
    "No green screen found in " + names.joined(separator: ", ") + ": its Keyer has no key yet. Click the green in the viewer, or Sample."
  }
  static func keyerErrorText(_ error: Error) -> String { (error as? ColorCommandError)?.message ?? String(describing: error) }
  /// PL-6 (b): ClaudeToolCatalog.clipName's rule (asset file name without extension, else the item's name, else its id).
  func keyerDisplayName(_ item: TimelineItem) -> String {
    if case .asset(let clip) = item.content, let asset = project.assets.first(where: { $0.id == clip.assetID }) {
      return URL(fileURLWithPath: asset.path).deletingPathExtension().lastPathComponent
    }
    return item.name.isEmpty ? item.id.uuidString : item.name
  }
  /// Effect ids present on `items` in `after` and absent from every item in `before`, in first-occurrence order.
  static func keyerNewEffects(before: Project, after: Project, items: Set<UUID>) -> [UUID] {
    guard let old = try? Editor.current(before), let new = try? Editor.current(after) else { return [] }
    let known = Set(items.compactMap { TimelineAccess.item($0, in: old) }.flatMap { $0.effects.map(\.id) })
    var found: [UUID] = []
    for id in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      for effect in TimelineAccess.item(id, in: new)?.effects ?? [] where !known.contains(effect.id) && !found.contains(effect.id) { found.append(effect.id) }
    }
    return found
  }
}

// Night B CROSS-SEED CONTRACT r2, F-3: the mask diamond's hand method, FROZEN for lanes L2-B and L3-B (L2-B's ◆ button
// calls it; L3-B's NBD-01/02 hand sides call it). One undo step, or a status line and no step.
extension Workspace {
  func keyerToggleMaskKey(path: String, effect: UUID, mask: UUID, items: Set<UUID>) {
    let targets = ColorInspectorActions.items(project: project, selection: items)
    guard let entry = targets.first?.effects.first(where: { $0.id == effect }) else { keyerStatus(Self.keyerMaskKeyText(EditError.invalid("unknown_effect: selection needs shared effect ids"))); return }
    do { try keyerApply(ColorInspectorActions.toggleMaskKeyframe(effect: entry, maskID: mask, items: targets, path: path, project: project, playhead: keyerPlayhead)) }
    catch { keyerStatus(Self.keyerMaskKeyText(error)) }
  }
  /// The diamond's refusals in plain words; anything else falls through to `keyerErrorText`. Core throws these as
  /// `EditError.invalid(code)` (KeyerEdits.swift `MaskEdits.toggleKeyframe` / `.setMaskValue`); a `ColorCommandError`
  /// with the same code reads the same.
  static func keyerMaskKeyText(_ error: Error) -> String {
    let code: String
    if let e = error as? ColorCommandError { code = e.code }
    else if case EditError.invalid(let s)? = error as? EditError { code = s }
    else { return keyerErrorText(error) }
    switch code {
    case "time_outside_item": return "Move the playhead over every selected clip to set a mask keyframe."
    case "mask_points_animated": return "Points can't be added or removed while the shape is animated."
    default: return keyerErrorText(error)
    }
  }
}

// WO-07 L2-B (Night B): the entry-level mask actions every entry's MaskSection and row menu call. Mask: Inside / Outside
// is ONE step through S0-C2's `setMaskSide` (the builder L3-A's `set_mask_side` route calls); View Masks is viewer-only
// (Night B CROSS C1 F-1 `MaskTintStore`: no edit, no undo step, never dirty, never saved); ◀ ▶ seek the playhead to the
// row's previous / next key (Core `MaskKeyNav`, WO-05's per-row rule) or beep. The ◆ is F-3's `keyerToggleMaskKey`.
extension Workspace {
  /// The entry (on the first target) and the targets of a selection, or nil when the selection does not share it.
  private func keyerEntry(_ effect: UUID, items: Set<UUID>) -> (Effect, [TimelineItem])? {
    let targets = ColorInspectorActions.items(project: project, selection: items)
    guard let entry = targets.first?.effects.first(where: { $0.id == effect }) else { return nil }
    return (entry, targets)
  }
  func keyerSetMaskSide(_ side: MaskSide, effect: UUID, items: Set<UUID>) {
    guard let (entry, targets) = keyerEntry(effect, items: items) else { keyerStatus(Self.keyerErrorText(EditError.invalid("unknown_effect: selection needs shared effect ids"))); return }
    if ColorInspectorActions.maskSide(effect: entry, items: targets) == side { return }   // the side already shown: no step
    do { try keyerApply(ColorInspectorActions.setMaskSide(effect: entry, items: targets, side: side, project: project)) }
    catch { keyerStatus(Self.keyerErrorText(error)) }
  }
  /// The item ids View Masks tints for `effect` (every target of the shown entry).
  func keyerViewMaskTargets(effect: UUID, items: Set<UUID>) -> Set<UUID> {
    guard let (entry, targets) = keyerEntry(effect, items: items) else { return [] }
    return Set(ColorInspectorActions.targets(effect: entry, items: targets).map(\.0))
  }
  func keyerSetViewMasks(_ on: Bool, effect: UUID, items: Set<UUID>) {
    MaskTintStore.shared.set(on, effectID: effect, items: keyerViewMaskTargets(effect: effect, items: items))
  }
  /// The checkbox reads on iff the store tints this entry on EVERY target.
  func keyerViewMasksOn(effect: UUID, items: Set<UUID>) -> Bool {
    let ids = keyerViewMaskTargets(effect: effect, items: items)
    return !ids.isEmpty && ids.allSatisfy { MaskTintStore.shared.isOn(itemID: $0, effectID: effect) }
  }
  func keyerStepMaskKey(path: String, effect: UUID, mask: UUID, items: Set<UUID>, forward: Bool) {
    if let time = MaskKeyNav.step(path: path, effectID: effect, maskID: mask, items: items, project: project, playhead: keyerPlayhead, forward: forward) { motionSeek(time) }
    else { Feedback.beep(reason: "no previous or next mask keyframe", snapshot: snapshotMode) }
  }
  /// Mask ids present on `effect` of `items` in `after` and absent from it in `before` (the mask-id twin of
  /// `keyerNewEffects`), in first-occurrence order.
  static func keyerNewMasks(before: Project, after: Project, effect: UUID, items: Set<UUID>) -> [UUID] {
    guard let old = try? Editor.current(before), let new = try? Editor.current(after) else { return [] }
    let known = Set(items.compactMap { TimelineAccess.item($0, in: old) }.flatMap { $0.effects.first { $0.id == effect }?.masks?.masks.map(\.id) ?? [] })
    var found: [UUID] = []
    for id in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      for mask in TimelineAccess.item(id, in: new)?.effects.first(where: { $0.id == effect })?.masks?.masks ?? [] where !known.contains(mask.id) && !found.contains(mask.id) { found.append(mask.id) }
    }
    return found
  }
}
