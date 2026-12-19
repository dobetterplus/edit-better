@preconcurrency import AVFoundation
import AppKit
import CoreImage
import EditBetterCore
import UniformTypeIdentifiers

// TIDY T-C: the edit door: apply/applyReporting, the EditSessionEffects and CommandHost conformances, motion/moves/layout actions.
// Moved unchanged from Workspace.swift; an extension of the one Workspace class (TIDY order D2).
extension Workspace {
  func apply(_ operation: EditOperation, navigation: Bool = false) {
    do { try applyReporting(operation, navigation: navigation) }
    catch EditError.invalid(let message) where message == "busy" || message == "read_only" { updateStatus() }
    catch { notice(error) }
  }
  func applyReporting(_ operation: EditOperation, navigation: Bool = false) throws {
    // TIDY T-B: the commit sequence moved to EditBetterCore's EditSession, line for line (effects below).
    try EditSession.commit(operation, navigation: navigation, effects: self)
  }
}


// TIDY T-B: EditSession's effects. Each member is the statement(s) applyReporting ran at that step, unchanged
// (TIDY-STATUS R1-2); EditSession calls them in the base order. TIDY T-C moved it here from Workspace.swift unchanged.
// TIDY EFFECTS BEGIN
extension Workspace: EditSessionEffects {
  var sessionProject: Project { project }
  var sessionVolumePreviewActive: Bool { volumePreviewActive }
  var sessionReplacementPending: Bool { replacementRequests.pending }
  var sessionReadOnly: Bool { documentSession?.readOnly == true }
  var sessionDirty: Bool { get { dirty } set { dirty = newValue } }
  var sessionSelection: Set<UUID> { get { selection } set { selection = newValue } }
  var sessionZoom: CGFloat { zoom }
  // SELFTEST HOOK: WO05H1SelfTest
  func sessionMeasure(_ stage: String, since start: Double) { Self.h1Measure(stage, start) }
  func sessionFinishVolumePreview() { finishVolume(commit: false) }
  func sessionCancelMotionPreview() { cancelMotionPreview() }
  func sessionCancelKitPreview() { cancelKitPreview() }
  func sessionCancelMaskPreview() { keyerCancelMaskPreview() }
  func sessionCancelKeySample() { keyerCancelKeySample() }
  func sessionCancelFacePlan() { faceCancelPlan() }
  func sessionVolumeReceipt(_ message: String) { volumeReceipt(message) }
  func sessionUpdateStatus() { updateStatus() }
  func sessionInvalidateLUTRequests(_ inspected: EditOperation) { lutRequests.invalidate(inspected) }
  func sessionHistoryPermits(_ source: HistorySource) -> Bool { editor.permits(source) }
  func sessionApplyEditor(_ operation: EditOperation, source: HistorySource) throws { try editor.apply(operation, source: source) }
  func sessionApplyEditor(_ operation: EditOperation) throws { try sessionApplyEditor(operation, source: .hand) }
  func sessionShowKitNotes() { kitShowNotes(editor.lastNotes) }
  func sessionLegacyOrderWasUpdated(from old: Sequence, to new: Sequence) -> Bool { legacyOrderWasUpdated(from: old, to: new) }
  func sessionShowNotice(_ message: String) { noticeState.show(message, now: ProcessInfo.processInfo.systemUptime) }
  func sessionBumpLUTRevision() { lutRevision &+= 1 }
  func sessionResetAudioSkimmer() { audioSkimmer.configure(project: project, media: motionMedia) }
  func sessionCancelProxyJob(_ id: UUID) {
    proxyJobs[id]?.cancel()
    proxyJobs[id] = nil
    proxyJobState.cancel(id)
    proxyProgress[id] = nil
  }
  func sessionAlignWorkspaceGrid() throws { try alignWorkspaceGrid() }
  func sessionViewportChanged() { viewport.modelOrSizeChanged() }
  func sessionRefreshViewerColorResources() { lutResources=viewerColorResources(project) }
  func sessionFaceDemandChanged(from: Project,to: Project) { faceDemandChanged(from:from,to:to) }
  func sessionRefreshViews() { root.refresh() }
  func sessionStartProxies() { startProxies() }
  func sessionRevealStoryline() { revealStoryline() }
  func sessionWarmCaches() { warmCaches() }
  func sessionResetPlayhead() { playhead = .zero }
  func sessionShowTimeline() { showTimeline(rebuildNow: false) }
  func sessionRebuild(preserve: Bool) { rebuild(preserve: preserve, refreshInspector:false) }
}
// TIDY EFFECTS END
extension Workspace: CommandHost {
  var commandProject: Project { editor.project }
  var commandSelection: Set<UUID> { selection }
  var commandPlayhead: Time { playhead }
  var commandPackage: URL? { package }
  var commandViewerMedia: ViewerMedia { viewerMedia }
  var commandUndoTitle: String? { editor.undoTitle }
  var commandRedoTitle: String? { editor.redoTitle }
  var commandUndoDepth: Int { editor.undoDepth }
  var commandCanUndo: Bool { editor.canUndo }
  var commandCanRedo: Bool { editor.canRedo }
  var commandIsMoving: Bool { viewerIsMoving }
  var commandBusyReason: String? {
    if documentSession?.readOnly == true { return "read_only" }
    if commandSheetAttached || replacementRequests.pending { return "sheet" }
    if let reason = previewBlockedReason { return reason }
    return nil
  }
  var commandSheetAttached: Bool { window.attachedSheet != nil }
  var commandEditTarget: Time { editTime }
  var commandSelectedEdge: TimelineHit { edge }
  var commandViewerTap: DisplayedFrameReceipt? { displayedFrame }
  func commandApply(_ operation: EditOperation) throws {
    if let reason = commandBusyReason { throw EditError.invalid(reason == "read_only" ? "read_only" : "busy: " + reason) }
    try applyReporting(operation)
  }
  func commandLUTReference(digest: String) -> LUTReference? {
    LUTStore.reference(digest: digest, project: editor.project, package: package)
  }
  @discardableResult func commandUndo() -> String? {
    let depth = editor.undoDepth, title = editor.undoTitle
    command(.undo)
    return editor.undoDepth < depth ? title : nil
  }
  @discardableResult func commandRedo() -> String? {
    let depth = editor.undoDepth, title = editor.redoTitle
    command(.redo)
    return editor.undoDepth > depth ? title : nil
  }
  func commandSelect(_ items: Set<UUID>) { selection = items; root.refresh() }
  func commandSeek(_ time: Time) { setPlayhead(time) }
  func commandSetCompare(_ conversion: EffectPayload?) {
    let changed=ColorPreviewStore.shared.compareConversion != conversion
    ColorPreviewStore.shared.compareConversion = conversion
    if changed && !viewerIsMoving {
      // N2-L3-02: the displayed receipt no longer describes the viewer picture. Drop it
      // (viewer-source measure replies busy) and stop any in-flight settle begun before
      // the switch, so the next receipt is rendered with this Compare state. The rest
      // overlay stays on screen (clear:false); no cover is touched.
      cancelViewerSettle(clear:false)
      invalidateDisplayedReceipt()
    }
    colorPreviewChanged()
    root.inspector.refreshLUTSection();updateStatus()
  }
  private func legacyOrderWasUpdated(from old: Sequence, to new: Sequence) -> Bool {
    func flagged(_ sequence: Sequence) -> [UUID: Bool] {
      var ids: [UUID: Bool] = [:]
      func visit(_ item: TimelineItem) {
        ids[item.id] = item.legacyEffectOrder == true
        switch item.content { case .compound(let s), .storyline(let s): s.items.forEach(visit); default: break }
        item.connected.map(\.item).forEach(visit)
      }
      sequence.items.forEach(visit); return ids
    }
    let current = flagged(new)
    return flagged(old).contains { $0.value && current[$0.key] == false }
  }
  func colorPreviewChanged() {
    // A color drag is not picture motion. Re-render the immutable paused context
    // through H9 with live previews; neither undo history nor composition changes.
    guard !viewerIsMoving else { return }
    if settlePending { colorRefreshQueued = true; return }
    scheduleViewerSettle()
  }
  @objc func scopeRegionChanged() {
    guard !scopeRegionRefreshPending else { return }
    scopeRegionRefreshPending = true
    Task { @MainActor [weak self] in
      await Task.yield()
      guard let self else { return }
      self.scopeRegionRefreshPending = false
      self.refreshScope()
    }
  }
}


// MARK: - WO-05 lane 2: motion actions (the hand path)
//
// Every inspector control, Moves menu item and keyframe command calls exactly ONE of these. Each
// calls one frozen `MotionEdits` builder with the selection's picture clips, the committed project and
// the playhead, then applies the result through `applyReporting` (ONE undo step, which also cancels
// any other drag). Claude's handles (lane 3) call the same builders with the same inputs (MC-C1).
extension Workspace {
  /// The selection's picture clips (video, still, compound): what every motion builder receives.
  var motionTargets: Set<UUID> {
    guard !selection.isEmpty, let seq = try? Editor.current(editor.project) else { return [] }
    let assets = MotionModel.lookup(editor.project.assets), index = MotionIndex(seq)  // one pass, any selection size
    return selection.filter { id in index.items[id].map { MotionModel.isPicture($0, assets: assets) } ?? false }
  }
  var moveDefaults: MoveDefaults { MoveDefaults.load(from: moveDefaultsStore) }

  /// A refusal: the plain reason in the status bar (and a beep); read-only and busy just refresh.
  func motionRefused(_ error: Error) {
    if case EditError.invalid(let message) = error, message == "busy" || message == "read_only" { updateStatus(); return }
    notice(error)
  }
  /// Applies one builder result; nil = nothing to change (no undo step, no message).
  @discardableResult private func motionRun(_ build: () throws -> EditOperation?) -> Bool {
    do {
      guard let op = try build() else { return false }
      try applyReporting(op)
      return true
    } catch { motionRefused(error); return false }
  }
  var layoutMenuPlan: MotionLayoutMenuPlan {
    MotionLayoutMenuPlan.make(project: editor.project, selection: selection)
  }
  var layoutMenusWritable: Bool {
    mutationsAllowed && commandBusyReason == nil
  }
  func layoutMenuEnabled(pictureInPicture: Bool) -> Bool {
    layoutMenusWritable && (pictureInPicture ? layoutMenuPlan.pictureInPicture != nil : layoutMenuPlan.split != nil)
  }
  @discardableResult func pictureInPicture() -> Bool {
    motionRun {
      guard let id = layoutMenuPlan.pictureInPicture else { throw MotionEditError.notVideo("Select exactly one video clip") }
      return try PiPLayout.pictureInPicture(id, corner: .bottomRight, scale: 0.35,
        in: editor.project, sequencePath: editor.project.timelineHistory)
    }
  }
  @discardableResult func splitLayout() -> Bool {
    motionRun {
      guard let pair = layoutMenuPlan.split else { throw MotionEditError.notVideo("Select two overlapping video clips on different lanes") }
      return try PiPLayout.split(me: pair.me, screen: pair.screen, in: editor.project,
        sequencePath: editor.project.timelineHistory)
    }
  }
  /// VI-03 typed value (display units): ONE undo step. false = refused (the box reverts; the reason is shown).
  /// `at` = the playhead the box showed when typing began (fix round 1, WO05-L2-IR02); nil = now.
  @discardableResult func motionSetValue(_ name: String, display: Double, at time: Time? = nil) -> Bool {
    let targets = motionTargets, before = editor.project, at = time ?? playhead
    let ok = motionRun { try MotionEdits.set(name, display, items: targets, project: before, playhead: at) }
    if ok, let note = MotionInspectorEdits.skippedNote(name, items: targets, project: before, playhead: at) { motionStatus(note) }
    return ok
  }
  /// VI-02 diamond: add or remove the row's key at the playhead.
  func motionToggleKeyframe(_ name: String) {
    motionRun { try MotionEdits.toggleKeyframe(name, items: motionTargets, project: editor.project, playhead: playhead) }
  }
  /// VI-02 ◀ ▶: the playhead goes to the row's previous / next key.
  func motionStepKey(_ name: String, forward: Bool) {
    let targets = motionTargets
    let time = forward ? MotionEdits.nextKey(items: targets, name: name, project: editor.project, playhead: playhead)
      : MotionEdits.previousKey(items: targets, name: name, project: editor.project, playhead: playhead)
    if let time { motionSeek(time) } else { Feedback.beep(reason:"no previous or next row keyframe",snapshot:snapshotMode) }
  }
  /// The section reset arrow.
  func motionReset(_ section: MotionSection) {
    motionRun { try MotionEdits.reset(section, items: motionTargets, project: editor.project) }
  }
  /// A row's own reset arrow: that row back to its default, one undo step.
  func motionResetRow(_ name: String) {
    motionRun { try MotionEdits.resetRow(name, items: motionTargets, project: editor.project) }
  }
  /// Clear Moves (MV-07).
  func motionClearMoves() {
    do {
      guard let op = try MotionEdits.clearMoves(items: motionTargets, project: editor.project, playhead: playhead) else {
        if !motionTargets.isEmpty { motionStatus("No moves to clear on the selected clips") }
        return
      }
      try applyReporting(op)
    } catch { motionRefused(error) }
  }
  /// Punch-In, Push-In, Snap Zoom, Pan (section 7): ONE named undo step on every selected clip.
  func applyMove(_ request: MoveRequest) {
    do {
      var request = request; request.start = .clip
      let build = try MotionEdits.addMove(request, items: motionTargets, project: editor.project)
      guard let op = build.operation else { return }
      try applyReporting(op)
      if !build.notes.isEmpty { motionStatus(build.notes.joined(separator: " · ")) }
    } catch { motionRefused(error) }
  }
  /// A saved move (SM-03), looked up in the store AT APPLY TIME (never from a list kept earlier), so an
  /// unreadable or newer library refuses it with its plain message and nothing changes.
  func applySavedMove(id: UUID) {
    do {
      guard let move = try movesStore.move(id: id) else { throw SavedMoveStoreError.noSuchMove("in your library any more (it was renamed or deleted)") }
      let build = try MotionEdits.addSavedMove(move, items: motionTargets, project: editor.project)
      takeMovesNotice()
      guard let op = build.operation else { return }
      try applyReporting(op)
      if !build.notes.isEmpty { motionStatus(build.notes.joined(separator: " · ")) }
    } catch { takeMovesNotice(); motionRefused(error) }
  }
  /// Save as My Move (SM-02): the one selected picture clip. Not undoable (a library action).
  func saveMyMove(name: String, replacing: Bool) throws {
    let targets = motionTargets
    guard targets.count == 1, let id = targets.first else { throw MotionEditError.invalid("Select one video clip to save its move") }
    var move = try MotionEdits.savedMove(from: id, name: name, project: editor.project)
    if replacing, let existing = try movesStore.move(named: move.name) { move.id = existing.id }
    defer { takeMovesNotice() }
    try movesStore.save(move, replacing: replacing)
    motionStatus("Saved “\(move.name)” to My Moves")
  }
  func renameMyMove(_ id: UUID, to name: String) throws {
    defer { takeMovesNotice() }
    try movesStore.rename(id, to: name)
  }
  func deleteMyMove(_ id: UUID) throws {
    defer { takeMovesNotice() }
    try movesStore.delete(id)
  }
  /// The store's own status message (a corrupt file kept aside), shown once.
  func takeMovesNotice() { if let notice = movesStore.takeNotice() { motionStatus(notice) } }
  /// Clear Focus Point (nil) or a whole point.
  func setMotionFocus(_ point: FocusPoint?) {
    motionRun { try MotionEdits.focus(point, items: motionTargets, project: editor.project) }
  }
  /// The focus row (VI-04): one coordinate in percent; each clip keeps its other coordinate.
  @discardableResult func setMotionFocusAxis(_ axis: FocusAxis, percent: Double) -> Bool {
    motionRun { try MotionInspectorEdits.focusAxis(axis, percent: percent, items: motionTargets, project: editor.project) }
  }
  /// Set Focus Point (VC-02): the viewer's pick mode (lane 3's overlay: one click sets it, Esc cancels).
  func beginFocusPick() {
    guard !motionTargets.isEmpty else { motionRefused(MotionEditError.notVideo("Select a video, still or compound clip")); return }
    root.viewer.transformOverlay.beginFocusPick()
  }
  /// Option-K: keys on Position, Rotation and Scale at the playhead (Final Cut's viewer Transform keyframe button).
  func toggleTransformKeyframes() {
    motionRun { try MotionInspectorEdits.toggleTransformKeyframes(items: motionTargets, project: editor.project, playhead: playhead) }
  }
  /// Option-; and Option-': the nearest key of any animated value of the selection.
  func stepAnyKeyframe(forward: Bool) {
    if let time = MotionInspectorEdits.stepKey(forward: forward, items: motionTargets, project: editor.project, playhead: playhead) {
      motionSeek(time)
    } else { Feedback.beep(reason:"no previous or next transform keyframe",snapshot:snapshotMode) }
  }
  func showSaveMyMove() { MyMovesPanel.save(workspace: self) }
  func showManageMyMoves() { MyMovesPanel.manage(workspace: self) }
  /// Move Settings… (MV-08), remembered per user.
  func showMoveSettings() {
    let form = MoveSettingsForm(moveDefaults, rate: editor.project.settings.frameRate)
    let alert = NSAlert()
    alert.messageText = "Move Settings"
    alert.informativeText = "Used by Punch-In, Push-In, Snap Zoom and Pan in the Moves menu. Remembered for every project."
    alert.accessoryView = form.view
    alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    form.finish().save(to: moveDefaultsStore)
    if let reason = form.lastRefusal { motionStatus(reason) }
  }
  /// MM-08: what the format upgrade clamped, in the status bar (and every note in the log).
  func showMigrationNotes(_ notes: [String]) {
    guard !notes.isEmpty else { return }
    for note in notes { print("MIGRATION NOTE " + note) }
    let shown = notes.prefix(2).joined(separator: " · ") + (notes.count > 2 ? " · and \(notes.count - 2) more" : "")
    motionStatus("Upgraded this project to the newer format. Adjusted: " + shown)
  }
}
