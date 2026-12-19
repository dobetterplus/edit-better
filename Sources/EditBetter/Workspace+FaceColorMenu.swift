import AppKit
import EditBetterCore

// TI1027-C: saved reader-mode note; deliberately separate from TI1027-A's footer.
extension FaceColorMenu {
  static func teethReaderNote(items: [TimelineItem],project: Project) -> String? {
    for item in items {
      for effect in item.effects where effect.enabled {
        if case .skinSmooth(let p)=effect.payload,let note=FinalCutAutoMask.note(media:p.target.media,region:.skin) {return note}
        for mask in effect.masks?.masks ?? [] where mask.enabled {
          if case .face(let p)=mask.shape,let note=FinalCutAutoMask.note(media:p.target.media,region:p.region) {return note}
        }
      }
      for demand in FacePrerequisites.ranges(for:item,project:project) {
        guard case .teeth=demand.key else {continue}
        if let note=FaceAnalysisQueue.shared.statusNote(key:demand.key),note == FinalCutTeethModel.fallbackNote {return note}
      }
    }
    return nil
  }
}

/// WO-09 L4a: the hand doors into the face colour planner. Every control (Clip menu, "+ Add", the row menu) builds ONE
/// `ColorPlanIntent` on the main actor and hands that frozen value to `host.facePlan`; nothing here builds an edit. The
/// outcome becomes one status line. WO-09 L4b adds the Night-B commands (Remove Blemish, Smooth Skin, Match Color…,
/// Balance), the arm doors and the one outcome table every Night-B control uses.
@MainActor enum FaceColorMenu {
  /// SELFTEST HOOK: WO09L4SelfTest. Called with each intent right BEFORE `facePlan` (never instead of it); nil in production.
  static var planSinkForChecks: (@MainActor (ColorPlanIntent) -> Void)?
  /// SELFTEST HOOK: WO09L4SelfTest. Called with `armDescription` right BEFORE each real arm (never instead of it); nil in production.
  static var armSinkForChecks: (@MainActor (String) -> Void)?
  /// The face commands the Clip menu and "+ Add" offer in Night A (Save as LUT is Clip-menu only).
  static let planCommands: [EditorCommand] = [.whitenTeeth, .brightenEyes]
  /// L4b: "+ Add"'s Face group (Night A's two, then Remove Blemish / Smooth Skin) and its Color group; the Clip menu lists
  /// both groups in this order, then Save as LUT….
  static let faceAddCommands: [EditorCommand] = planCommands + [.removeBlemish, .smoothSkin]
  static let colorAddCommands: [EditorCommand] = [.matchColor, .balance]
  static var clipCommands: [EditorCommand] { faceAddCommands + colorAddCommands + [.saveAsLUT] }
  static func title(_ command: EditorCommand) -> String {
    switch command {
    case .whitenTeeth: return "Whiten Teeth"
    case .brightenEyes: return "Brighten Eyes"
    case .removeBlemish: return "Remove Blemish"
    case .smoothSkin: return "Smooth Skin"
    case .matchColor: return "Match Color…"
    case .balance: return "Balance"
    case .saveAsLUT: return "Save as LUT…"
    default: return command.rawValue
    }
  }
  /// The selected items of the current sequence, in a stable order.
  static func selectedItems(_ host: any FaceColorHost) -> [TimelineItem] {
    guard let sequence = try? Editor.current(host.faceProject) else { return [] }
    return host.faceSelection.compactMap { TimelineAccess.item($0, in: sequence) }.sorted { $0.id.uuidString < $1.id.uuidString }
  }
  /// Asset clips with a picture (titles, compounds, gaps and audio-only clips are not footage).
  static func footage(_ items: [TimelineItem], project: Project) -> [TimelineItem] {
    items.filter { item in if case .asset = item.content { return item.hasVideo(in: project) }; return false }
  }
  /// Clip menu and "+ Add" (byte-identical for the same command): the selected footage, the playhead in TIMELINE time
  /// (PL-L4-25), the menu title as the undo name, no pick, no entry. Nil when there is no footage to send.
  /// L4b (NB4-21): Smooth Skin and Balance send the playhead only when it is inside EVERY selected clip; otherwise nil,
  /// so each clip resolves at its own time (the planner's default) instead of refusing the whole request.
  /// B13a (Chris 10/18: Whiten Teeth on 38 selected pieces did nothing): Whiten Teeth and Brighten Eyes follow the same rule
  /// (the playhead sat in 1 of 38 pieces, so the planner refused all 38 with time_outside_item); Claude's router already did.
  static func faceIntent(for command: EditorCommand, host: any FaceColorHost) -> ColorPlanIntent? {
    let kind: ColorPlanIntent.Kind
    switch command {
    case .whitenTeeth: kind = .whitenTeeth(nil)
    case .brightenEyes: kind = .brightenEyes(nil)
    case .smoothSkin: kind = .smoothSkin(nil)
    case .balance: kind = .balance(L4BFault.on("add-balance-true"))
    default: return nil
    }
    let items = footage(selectedItems(host), project: host.faceProject)
    guard !items.isEmpty else { return nil }
    let undo = command == .balance ? "Balance" : title(command)
    let time: Time? = playheadInside(items, host: host) ? host.facePlayhead : nil
    return ColorPlanIntent(kind: kind, items: Set(items.map(\.id)), requestedTime: time, undoName: undo)
  }
  /// True when the playhead is inside every one of `items` in the current sequence.
  static func playheadInside(_ items: [TimelineItem], host: any FaceColorHost) -> Bool {
    guard let sequence = try? Editor.current(host.faceProject) else { return false }
    return items.allSatisfy { MotionTime.placement(of: $0.id, in: sequence)?.contains(host.facePlayhead) == true }
  }
  /// The row menu's "Add Face Mask ▸ <region>": that row's entry and target items, default settings, no pick.
  static func faceMaskIntent(region: FaceRegionKind, effectID: UUID, items: Set<UUID>, host: any FaceColorHost) -> ColorPlanIntent {
    ColorPlanIntent(kind: .addFaceMask(region, FaceMaskSettings(), nil), items: items, effectID: effectID, requestedTime: host.facePlayhead)
  }
  static func regionTitle(_ region: FaceRegionKind) -> String { region.title }
  /// L4b PL-L4B-9: the ONE outcome table (punctuation exact). `label` is the request's undo name. Every face control,
  /// the overlay and the menu call this once per outcome and write its line once; nil = no line.
  static let updatedNames: Set<String> = ["Match Color Region", "Re-match Color", "Change Match Reference"]
  /// A spot row shows its own change, so these write no status line.
  static let silentNames: Set<String> = ["Adjust Blemish", "Delete Spot"]
  /// `clips` = how many clips the request covered: more than one says so ("Whiten Teeth added to 38 clips", B13a).
  static func statusText(_ outcome: ColorPlanOutcome, label: String, clips: Int = 1) -> String? {
    switch outcome {
    case .applied(let note):
      if silentNames.contains(label) { return nil }
      let text = updatedNames.contains(label) ? "Match Color updated" : "\(label) added" + (clips > 1 ? " to \(clips) clips" : "")
      return note.map { "\(text)\(L4BFault.on("out-note-space") ? " " : ". ")\($0)" } ?? text
    case .unchanged(let message): return message.map { plainText($0) } ?? "Nothing to change."
    case .cancelled: return ColorPlanning.cancelledText
    case .refused(let code, let message): return L4BFault.on("out-refused-added") ? "\(label) added" : plainText(message, code: code)
    }
  }
  /// Landed source coverage: roughly one quarter face reading, three quarters teeth reading.
  /// The source ranges stay tied to the request, even when Chris selects something else.
  static func teethProgressLine(_ intent: ColorPlanIntent, host: any FaceColorHost) -> String {
    let project=host.faceProject,queue=FaceAnalysisQueue.shared
    guard let sequence=try? Editor.current(project) else { return ColorPlanning.cancelledText }
    var fractions=[Double](),complete=true
    for id in intent.items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item=TimelineAccess.item(id,in:sequence),let key=FacePrerequisites.frameKey(item:item,project:project),
        let bounds=try? MotionTime.contentBounds(of:item) else { return ColorPlanning.cancelledText }
      let range=FaceRange(start:max(.zero,bounds.lowerBound),end:min(key.media.duration,bounds.upperBound))
      for demand in queue.demandedKeys {
        if case .teeth(let teeth)=demand,teeth.target.frames == key,case .failed(let reason)=queue.status(key:demand) {
          return FaceInspectorStatus.line(.failed(reason))!
        }
      }
      let teeth=queue.teethCoverage(frames:key,range:range) ?? 0
      complete = complete && teeth >= 1
      let total=MotionTime.seconds(range.end,minus:range.start)
      let covered=(FaceStoreRegistry.current as? FaceCacheStore)?.coverage(.frames(key)) ?? []
      let face=total > 0 ? FacePrerequisites.merged(covered).reduce(0.0) { sum,r in
        sum+max(0,MotionTime.seconds(min(range.end,r.end),minus:max(range.start,r.start)))
      }/total : 0
      // Normal FCP route: no face reading at all, so the footer is the saved teeth coverage alone.
      fractions.append(FinalCutTeeth.available ? teeth : 0.25*min(1,face)+0.75*teeth)
    }
    if complete && !fractions.isEmpty { return FaceInspectorStatus.line(.done)! }
    return FaceInspectorStatus.teethLine(fractions.isEmpty ? 0 : fractions.reduce(0,+)/Double(fractions.count))
  }
  /// Written once before a measuring request's plan is awaited (Balance, Region, Re-match).
  static let measuringText = "Measuring…"
  static let blemishPrompt = "Click the blemish in the viewer (drag to size it). Esc to stop."
  static let blemishNotBuiltText = "The blemish tool isn't in this build yet."
  static let referencePrompt = "Click a frame in the viewer to match to. Esc to cancel."

  // MARK: plain English for refusal codes (fix 1 F5, Sol H-4)
  /// Every refusal code the face controls, the face mask rows, the face view's Retry and the Save as LUT sheet can meet.
  static let plainTexts: [String: String] = L4BFault.on("text-drop-row") ? plainTable.filter { $0.key != "left_alone" } : plainTable
  private static let plainTable: [String: String] = [
    "not_built": "That isn't available yet in this version of Edit Better.",
    "read_only": "This project is open read-only, so nothing was changed.",
    "busy": "Edit Better is busy with another change. Try again in a moment.",
    "face_needs_footage": "Select a video clip first: titles, compound clips and sound clips have no face to fix.",
    "no_face_at_time": "No face found at the playhead. Move to a frame where the face shows and try again.",
    "face_not_confirmed": "The face isn't confirmed here. Click the face in the viewer, then try again.",
    "other_media": "This face fix was made on another clip. Click a face in this clip to use it here.",
    "time_outside_item": "The playhead isn't over that clip. Move it onto the clip and try again.",
    "analysis_incomplete": "Edit Better is still reading the faces in this clip. Try again when it's done.",
    "out_of_bounds": "That value is outside what this control allows, so nothing was changed.",
    "unknown_item": "That clip changed before this finished, so nothing was changed. Try again.",
    "unknown_effect": "That effect changed before this finished, so nothing was changed. Try again.",
    "unknown_mask": "That mask changed before this finished, so nothing was changed. Try again.",
    "bad_path": "That setting doesn't apply here, so nothing was changed.",
    "path_not_allowed": "Edit Better can't save the LUT there. Choose another folder and try again.",
    "unsupported_profile": "This clip's color setup can't be saved as a LUT.",
    "file_exists": "A file with that name already exists there, so nothing was replaced.",
    // L4b (F-L4a-4): the codes the Night-B controls can meet.
    "left_alone": "Strong color left alone: it looks intentional. Use Color Wheels if it isn't.",
    "already_balanced": "Already balanced: nothing to change.",
    "unknown_spot": "That spot changed before this finished, so nothing was changed. Try again.",
    "correction_on_reference": "That frame is where the spot was first marked, so it can't be corrected there.",
    "analyzing_frame": "Finish or cancel the click in the viewer first (Esc cancels).",
    "measuring": "Edit Better is still measuring. Try again when it's done.",
    "bad_request": "Nothing to change.",
  ]
  static let genericText = "That didn't work, so nothing was changed."
  /// Where an unknown code goes (the log only, never the status line). SELFTEST HOOK: WO09L4SelfTest swaps it, then restores.
  static var log: (String) -> Void = { print($0); fflush(nil) }
  /// A message that IS a code ("not_built") or starts with one ("path_not_allowed: write failed") becomes its plain
  /// sentence; a message that is already a sentence ("No open mouth found near here") passes through unchanged; an
  /// unknown code becomes `genericText` and goes to the log.
  static func plainText(_ message: String, code: String? = nil) -> String {
    let lead = String(message.prefix { $0.isLowercase || $0.isNumber || $0 == "_" })
    let rest = message.dropFirst(lead.count)
    guard !lead.isEmpty, rest.isEmpty || rest.hasPrefix(":") else { return message }
    if let text = plainTexts[lead] ?? code.flatMap({ plainTexts[$0] }) { return text }
    log("FACE REFUSAL code \(code ?? lead): \(message)")
    return genericText
  }
  /// Sends the already-built intent; the task never reads the selection or the playhead again (L4A-ADD-C2). A measuring
  /// request writes "Measuring…" first; the outcome then writes exactly one more line (or none).
  @discardableResult static func send(_ intent: ColorPlanIntent, label: String, host: any FaceColorHost, measuring: Bool = false) -> Task<Void, Never> {
    if measuring { host.faceStatus(measuringText) }
    return Task { @MainActor in
      planSinkForChecks?(intent)
      let outcome = await host.facePlan(intent)
      if L4BFault.on("out-note-twice"), let note = outcome.note { host.faceStatus(note) }
      if L4BFault.on("out-alert"), case .refused = outcome, let text = statusText(outcome, label: label) {
        let alert = NSAlert(); alert.messageText = text; L4BFault.alertsForChecks += 1; _ = alert; return
      }
      if let text = statusText(outcome, label: label, clips: intent.items.count) { host.faceStatus(text) }
    }
  }

  // MARK: L4b arm doors (PL-L4B-6 / -7, r1 HIGH 3): prompts only AFTER the viewer accepted the arm
  /// The canonical arm text the check sink records (L5b reuses it): `blemish(item:<id>,effect:<id|nil>,spot:<id|nil>)`,
  /// `reference(items:[<ids sorted>],effect:<id|nil>)`, `face(item:<id>,effect:<id>,mask:<id|nil>)`.
  static func armDescription(_ mode: FacePickMode) -> String {
    func id(_ u: UUID?) -> String { u?.uuidString ?? "nil" }
    switch mode {
    case .reference(let items, let effect): return "reference(items:[\(items.map(\.uuidString).sorted().joined(separator: ","))],effect:\(id(effect)))"
    case .face(let i, let e, let m): return "face(item:\(i.uuidString),effect:\(e.uuidString),mask:\(id(m)))"
    case .continueFace(let i, let e, let m): return "continueFace(item:\(i.uuidString),effect:\(e.uuidString),mask:\(id(m)))"
    case .white(let i, let e): return "white(item:\(i.uuidString),effect:\(e.uuidString))"
    case .hue(let i, let e, let c): return "hue(item:\(i.uuidString),effect:\(e.uuidString),curve:\(c))"
    case .colorMask(let i, let e, let m): return "colorMask(item:\(i.uuidString),effect:\(e.uuidString),mask:\(id(m)))"
    }
  }
  static func blemishDescription(item: UUID, effectID: UUID?, spotID: UUID?) -> String {
    "blemish(item:\(item.uuidString),effect:\(effectID?.uuidString ?? "nil"),spot:\(spotID?.uuidString ?? "nil"))"
  }
  /// Arms the blemish click and writes the prompt only when the viewer accepted it; otherwise says the tool isn't built.
  @discardableResult static func armBlemish(item: UUID, effectID: UUID?, spotID: UUID?, host: any FaceColorHost) -> Bool {
    armSinkForChecks?(blemishDescription(item: item, effectID: effectID, spotID: spotID))
    if L4BFault.on("arm-prompt-always") { host.faceStatus(blemishPrompt) }
    let ok = host.faceArmBlemish(item: item, effectID: effectID, spotID: spotID)
    if !L4BFault.on("arm-prompt-always") { host.faceStatus(ok ? blemishPrompt : blemishNotBuiltText) }
    return ok
  }
  /// Arms a viewer pick. `accepted` tells whether the host now holds exactly this mode (the workspace stores a mode
  /// only when the overlay accepted it); the reference prompt is written only then, else the overlay's own refusal stays.
  static func armPick(_ mode: FacePickMode, host: any FaceColorHost, accepted: () -> Bool) {
    armSinkForChecks?(armDescription(mode))
    host.faceArmPick(mode)
    if case .reference = mode, accepted() || L4BFault.on("arm-prompt-always") { host.faceStatus(referencePrompt) }
  }
  /// PL-L4B-6: the selected "+ Add" row's entry if it is a Blemish Fix on `item`, else nil (a new entry).
  static func blemishEntry(selected: Effect?, item: TimelineItem) -> UUID? {
    guard let selected, case .heal = selected.payload, L4BFault.on("arm-any-heal") || item.effects.contains(where: { $0.id == selected.id }) else { return nil }
    return selected.id
  }

  // MARK: L4b Match Color freshness (PL-L4B-12)
  /// SELFTEST HOOK: WO09L4SelfTest drives the three answers; production = `ColorMatchAnalysis.isStale`.
  static var staleProvider: (UUID, TimelineItem, Project) throws -> Bool = { try ColorMatchAnalysis.isStale(effectID: $0, item: $1, project: $2) }
  static let staleText = "The grade changed: Re-match"
  static let staleUnknownText = "Can't tell if Match Color is current yet"
  /// The badge line: stale → the Re-match line; fresh → nil; a throw → the loud "can't tell" line (never silent).
  static func staleBadge(effectID: UUID, item: TimelineItem, project: Project) -> String? {
    do { return try staleProvider(effectID, item, project) ? staleText : nil } catch { return L4BFault.on("match-throw-fresh") ? nil : staleUnknownText }
  }
}

extension Workspace {
  /// L4A-MENU-C1 / L4B-MENU-C1 rule table. Whiten Teeth / Brighten Eyes / Smooth Skin / Match Color… / Balance: edits
  /// allowed and ≥ 1 selected footage clip; Remove Blemish: edits allowed and exactly ONE selected footage clip (a blemish
  /// is a click on one clip); Save as LUT: exactly one footage clip selected (read-only allowed: it never touches the
  /// project); every other face command (deferred) stays off.
  func faceColorMenuEnabled(_ command: EditorCommand) -> Bool {
    switch command {
    case .whitenTeeth, .brightenEyes, .smoothSkin, .matchColor, .balance:
      // Opening the Clip menu warms Final Cut's model off the main thread (once), before Whiten Teeth is chosen.
      if command == .whitenTeeth { FinalCutTeeth.warm() }
      if command == .smoothSkin, L4BFault.on("menu-skin-title"), mutationsAllowed, !FaceColorMenu.selectedItems(self).isEmpty { return true }
      return mutationsAllowed && !FaceColorMenu.footage(FaceColorMenu.selectedItems(self), project: project).isEmpty
    case .removeBlemish:
      return mutationsAllowed && (L4BFault.on("menu-blemish-two") ? !FaceColorMenu.footage(FaceColorMenu.selectedItems(self), project: project).isEmpty
        : FaceColorMenu.footage(FaceColorMenu.selectedItems(self), project: project).count == 1)
    case .saveAsLUT:
      let items = FaceColorMenu.selectedItems(self)
      return items.count == 1 && FaceColorMenu.footage(items, project: project).count == 1
    default:
      return false
    }
  }
  /// A face fix that added an entry opens its editor, like the keyer and colour-correction adds; only while one of its
  /// clips is still selected (the inspector shows the selection). Called by `facePlan` after an applied plan; kept out of
  /// Workspace+FaceColor.swift so the WO09 no-window app probes, which compile that file against a stub Workspace, need
  /// only a one-line stub (pair-3 full set, 10/17).
  func faceOpenAddedEditor(items: Set<UUID>, before: Project) {
    guard !items.isDisjoint(with: selection), !L4BFault.on("open-no-select"),
      let id = Self.keyerNewEffects(before: before, after: editor.project, items: items).first else { return }
    let inspector=root.inspector
    guard let sequence=try? Editor.current(editor.project),
      let effect=items.compactMap({ TimelineAccess.item($0,in:sequence)?.effects.first(where: { $0.id == id }) }).first else { return }
    if ColorEffectEditors.opensEditor(effect.payload) { inspector.selectEffect(id) }
    else { inspector.showTab(.video);inspector.effectStack.select(id) }
  }
  /// The request owns the footer through the whole clip, including after its first plan lands.
  func faceTeethProgressChanged(force: Bool = false) {
    guard let intent=faceTeethRequest else { return }
    // Once its row has landed, the request lives only while one of its clips still has a Whiten Teeth row: Undo or a
    // deleted clip ends it, so the footer is not left reading and a new Clip > Whiten Teeth adds a row again.
    if !faceTeethAwaitingOutcome {
      let sequence=try? Editor.current(faceProject)
      let hasRow=intent.items.contains { id in
        sequence.flatMap { TimelineAccess.item(id,in:$0) }?.effects.contains { if case .whitenTeeth=$0.payload { return true };return false } == true
      }
      if !hasRow { faceTeethRequest=nil;motionStatus(ColorPlanning.cancelledText);return }
    }
    var line=FaceColorMenu.teethProgressLine(intent,host:self)
    if line == FaceInspectorStatus.line(.done),faceTeethAwaitingOutcome { line=FaceInspectorStatus.teethLine(0.999) }
    if line.hasPrefix("Reading teeth…"),let previous=faceTeethLine,
      let old=Int(previous.split(separator:" ").dropLast().last ?? ""),
      let next=Int(line.split(separator:" ").dropLast().last ?? ""),next < old { line=previous }
    let reading=line.hasPrefix("Reading teeth…")
    // A refused hand action gets its normal five seconds even while read-ahead advances.
    if reading, faceTeethLine != nil, hasActiveNotice, noticeState.text != faceTeethLine { return }
    guard force || line != faceTeethLine || !reading else { return }
    faceTeethLine=line
    if !reading { faceTeethRequest=nil }
    motionStatus(line)
    if reading { noticeState.until = .infinity }
  }
  func faceColorMenuCommand(_ command: EditorCommand) {
    switch command {
    case .whitenTeeth, .brightenEyes, .smoothSkin, .balance:
      // Built here, before the task starts: a later click elsewhere never retargets it.
      guard let intent = FaceColorMenu.faceIntent(for: command, host: self) else { faceStatus(FaceColorMenu.plainText("face_needs_footage")); return }
      // W6: the request's own log line (selected footage clips), so a drive can prove the click reached a clip.
      if command == .whitenTeeth { FaceColorMenu.log("FACE TEETH REQUEST items=\(intent.items.count)") }
      // W6: a repeated IDENTICAL Whiten Teeth click while its request is pending is that same request: no second plan,
      // no second row, no "Cancelled: the project changed." (an actual project edit still cancels it truthfully).
      if command == .whitenTeeth, let pending = faceTeethRequest, pending == intent {
        FaceColorMenu.log("FACE TEETH REQUEST ACKNOWLEDGED (already reading)"); faceTeethProgressChanged(force:true); return
      }
      // Use the existing notice line immediately ("Reading teeth… N %", N = the clip's real teeth coverage); send replaces
      // it with the committed outcome or the existing refusal words.
      if command == .whitenTeeth, ProcessInfo.processInfo.environment["EB_FAULT_WT_STATUS"] != "1" {
        faceTeethRequest = intent; faceTeethProgressChanged(force: true)
      }
      FaceColorMenu.send(intent, label: intent.undoName ?? FaceColorMenu.title(command), host: self, measuring: command == .balance)
    case .removeBlemish:
      let clips = FaceColorMenu.footage(FaceColorMenu.selectedItems(self), project: project)
      guard clips.count == 1, let item = clips.first else { faceStatus(FaceColorMenu.plainText("face_needs_footage")); return }
      let entry = FaceColorMenu.blemishEntry(selected: root.inspector.effectStack.selectedEffectForProof, item: item)
      FaceColorMenu.armBlemish(item: item.id, effectID: entry, spotID: nil, host: self)
    case .matchColor:
      let clips = FaceColorMenu.footage(FaceColorMenu.selectedItems(self), project: project)
      guard !clips.isEmpty else { faceStatus(FaceColorMenu.plainText("face_needs_footage")); return }
      var ids = Set(clips.map(\.id))
      if L4BFault.on("add-match-playhead-item"), let sequence = try? Editor.current(project),
        let under = sequence.items.first(where: { MotionTime.placement(of: $0.id, in: sequence)?.contains(playhead) == true }) { ids = [under.id] }
      let mode = FacePickMode.reference(items: ids, effect: nil)
      FaceColorMenu.armPick(mode, host: self) { faceArmedPick == mode }
    case .saveAsLUT:
      let items = FaceColorMenu.selectedItems(self)
      guard items.count == 1, let item = FaceColorMenu.footage(items, project: project).first else { faceStatus(FaceColorMenu.plainText("face_needs_footage")); return }
      LUTSheets.SaveLUTSheet.present(item: item, host: self, window: window, catalogue: root.inspector.editors.lut)
    default:
      faceStatus(FaceColorMenu.plainText("not_built"))
    }
  }
}
