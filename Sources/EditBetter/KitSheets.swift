import AppKit
import EditBetterCore

// WO-06 lane 2 (CT-03, CT-04, K5): the "not enough extra footage" sheet and the Workspace entry points the
// menus and keys call. Cmd+T and the Edit/Clip menu items all end in `KitEdits` builders, so a hand move and a
// Claude move are the same edit (KC-C1). The sheet is NEVER shown for Claude (his `overlap` choice is explicit).

@MainActor enum KitSheets {
  /// Proof hook (hidden-app checks answer the sheet without a window). nil in the real app.
  // SELFTEST HOOK: WO06L2SelfTest
  static var testChooser: ((TransitionPlan, @escaping (TransitionPlan.Choice?) -> Void) -> Void)?
  // SELFTEST HOOK: WO06L2SelfTest
  private(set) static var presented = 0

  /// CT-03: "Overlap Clips" / "Use Available Footage" / "Cancel". Completion runs once, on the main actor.
  static func presentOverlap(_ w: Workspace, plan: TransitionPlan, completion: @escaping (TransitionPlan.Choice?) -> Void) {
    presented += 1
    if let testChooser { testChooser(plan, completion); return }
    let text = OverlapSheetPlan.make(plan: plan, rate: plan.project.settings.frameRate)
    guard !w.snapshotMode, w.window.attachedSheet == nil else { completion(nil); return }
    let alert = NSAlert()
    alert.messageText = text.message
    alert.informativeText = text.detail
    var choices: [TransitionPlan.Choice?] = []
    if text.overlapEnabled { alert.addButton(withTitle: "Overlap Clips"); choices.append(.trim) }
    if text.shorterEnabled { alert.addButton(withTitle: "Use Available Footage"); choices.append(.shorter) }
    alert.addButton(withTitle: "Cancel"); choices.append(nil)
    alert.beginSheetModal(for: w.window) { response in
      let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
      completion(choices.indices.contains(index) ? choices[index] : nil)
    }
  }
}

extension Workspace {
  /// The transition the timeline has selected, if any (lane 3 sets `edge`).
  var kitSelectedTransitionID: UUID? { KitSelection.transitionID(edge) }

  /// Typed-but-uncommitted inspector text or colour becomes its one undo step BEFORE anything that cancels kit previews
  /// (Save, Save As, save-before-open, Quit): otherwise the cancel throws the typing away.
  func kitCommitInspectorEdits() {
    root.viewer.transformOverlay.settleTitleEdit()   // a title typed in the viewer box (integration 12)
    root.inspector.titlePanel.settleForSave()
  }

  func kitFail(_ error: Error) { kitStatus(KitInspectorText.plain(error)) }

  /// Cmd+T and Edit > Add Transition: CT-01 targets, CT-02 plan, CT-03 sheet when footage is short.
  func kitAddTransition(_ choice: KitTransitionChoice = .crossDissolve) {
    guard mutationsAllowed else { return }
    // Integration 15: Cross Dissolve and the two Dips are Transitions-pane tiles; one flow serves both entry points.
    if let tile = TransitionTile.all.first(where: { $0.title == choice.title }) { kitAddTransition(preset: tile); return }
    do {
      let rate = project.settings.frameRate
      let targets = try KitEdits.transitionTargets(context: editContext())
      let kind: TransitionKind = choice == .crossDissolve ? .crossDissolve : .dipToColor
      let color: [Double]? = choice == .dipToBlack ? [0, 0, 0] : choice == .dipToWhite ? [1, 1, 1] : nil
      let plan = try KitEdits.addTransitions(targets, kind: kind, duration: KitPreferences.defaultTransitionDuration(rate: rate),
        color: color, project: project)
      guard !plan.requests.isEmpty else { kitStatus("That edit already has \(choice.title)."); return }
      if plan.short.isEmpty {
        if let op = try plan.operation(.no) { apply(op) }
        return
      }
      kitChooseOverlap(plan) { [weak self] picked in
        guard let self, let picked else { return }
        do {
          if let op = try plan.operation(picked) { self.apply(op) }
          else { self.kitStatus("No transition fits there.") }
        } catch { self.kitFail(error) }
      }
    } catch { kitFail(error) }
  }

  /// Ctrl-T, Shift-Ctrl-T and the Title Card menu item: connect a title at the edit target time and select it.
  func kitConnectTitle(_ template: TitleTemplate) {
    guard mutationsAllowed else { return }
    do {
      let (op, id) = try KitEdits.addTitle(template: template, at: editTime, project: project)
      try applyReporting(op)
      selection = [id]; edge = .empty; root.refresh()  // the new title is THE selection: no transition stays selected behind it
    } catch { kitFail(error) }
  }

  /// Option-T: crossfade the two selected overlapping clips.
  func kitCrossfadeSelection() {
    guard mutationsAllowed else { return }
    do {
      if let op = try KitEdits.crossfade(items: selection, shape: KitPreferences.defaultFadeShape(), project: project) { apply(op) }
    } catch { kitFail(error) }
  }

  /// Clip > Fade Audio In / Out.
  func kitFadeAudio(edge: FadeEdge) {
    guard mutationsAllowed else { return }
    let ids = KitFadeEdits.targets(project: project, selection: selection)
    guard !ids.isEmpty else { kitStatus("Select a clip with audio first."); return }
    do { if let op = try KitFadeEdits.addDefault(project: project, ids: ids, edge: edge) { apply(op) } } catch { kitFail(error) }
  }

  /// Delete with a transition selected removes it (one undo step). false = nothing to do here.
  func kitRemoveSelectedTransition() -> Bool {
    guard let id = kitSelectedTransitionID else { return false }
    guard mutationsAllowed else { return true }
    do {
      if let op = try KitEdits.removeTransitions([id], project: project) { apply(op) }
      edge = .empty; root.refresh()
    } catch { kitFail(error) }
    return true
  }

  func kitMenu(_ action: KitMenuAction) {
    switch action {
    case .addDipToBlack: kitAddTransition(.dipToBlack)
    case .addDipToWhite: kitAddTransition(.dipToWhite)
    case .connectTitleCard: kitConnectTitle(.card)
    case .fadeAudioIn: kitFadeAudio(edge: .in)
    case .fadeAudioOut: kitFadeAudio(edge: .out)
    }
  }

  /// K10: what the last edit's reconcile changed ("Transition shortened to 0:18: not enough media").
  func kitShowNotes(_ notes: [String]) {
    guard !notes.isEmpty else { return }
    kitStatus(notes.prefix(2).joined(separator: " · ") + (notes.count > 2 ? " · and \(notes.count - 2) more" : ""))
  }
}

extension TitleContent {
  @MainActor static func of(_ p: Project, _ id: UUID) throws -> TitleContent { try KitTitleEdits.titleContent(project: p, id: id) }
  @MainActor static func text(of p: Project, _ id: UUID) throws -> String { try of(p, id).lines[0].text }
  @MainActor static func size(of p: Project, _ id: UUID) throws -> Double { try of(p, id).lines[0].size }
}
