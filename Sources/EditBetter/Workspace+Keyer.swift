import AppKit
import EditBetterCore

// WO-07 S0-B: the keyer/mask door (K3) over existing Workspace state, the two cancels C2 pre-declared (called by
// EditSession at every commit and beside every cancelKitPreview), and the KM-09 view-store resets.
extension Workspace {
  /// Cancels an open mask drag (no step). Its OWN commit is never cancelled (`isCommitting`).
  func keyerCancelMaskPreview() {
    guard let session = maskSession, !session.isCommitting else { return }
    session.cancel(reason: nil)
    if maskSession === session { maskSession = nil }
  }
  /// Cancels the sample in flight; the lease/runner drops it after its await (no late commit).
  func keyerCancelKeySample() { keySample?.cancel() }
  /// KM-09: a selection change resets every Matte/Original view to Composite (and View Masks off, Night B F-1). It also
  /// ends an open mask session (fix round 3: a Draw Mask begun on the old selection must never complete against it).
  func keyerSelectionChanged() { KeyerViewStore.shared.clear(); MaskTintStore.shared.clear(); keyerCancelMaskPreview() }
  /// KM-09: a replaced document never shows an old view (or an old View Masks tint, Night B F-1), nor an open mask session.
  func keyerDocumentReplaced() { KeyerViewStore.shared.clear(); MaskTintStore.shared.clear(); keyerCancelMaskPreview() }
}

extension Workspace: KeyerHost {
  var keyerProject: Project { editor.project }
  var keyerSelection: Set<UUID> { selection }
  var keyerPlayhead: Time { playhead }
  var keyerSequencePath: [UUID] { editor.project.timelineHistory }
  var keyerDocument: DocumentBinding {
    DocumentBinding(generation: documentGeneration, revision: editor.revision, sequencePath: editor.project.timelineHistory)
  }
  var keyerPreviewGateOpen: Bool { mutationsAllowed && commandBusyReason == nil && NSApp.modalWindow == nil && previewStartRefusal(.mask) == nil }
  var keyerViewerPictureRect: CGRect { viewerPictureRect }
  func keyerApply(_ op: EditOperation) throws { try applyReporting(op) }
  func keyerPreviewChanged() { colorPreviewChanged() }
  func keyerStatus(_ message: String) { motionStatus(message) }
  func keyerSample(_ intent: KeySampleIntent) async -> KeySampleOutcome {
    let first = intent.items.sorted { $0.uuidString < $1.uuidString }.first ?? UUID()
    do {
      let (_, request) = try await KeyerSampleRunner.run(intent, host: self, source: .hand, door: { [weak self] op in try self?.keyerApply(op) },
        probe: WorkspaceCommands.keyerProbeForChecks ?? KeySourceProbe.frame)
      return request.outcomes.first ?? KeySampleOutcome(itemID: first, key: nil)
    } catch {
      let message = (error as? ColorCommandError)?.message ?? String(describing: error)
      keyerStatus(message)
      return KeySampleOutcome(itemID: first, key: nil, message: message)
    }
  }
  func keyerCommit(_ op: EditOperation, _ request: KeySampleRequest) throws {
    do { try KeySampling.commitCheck(request, live: keyerDocument, project: keyerProject) }
    catch EditError.invalid(let m) where m == KeySampleCancel.message { throw KeySampleCancel.error }
    try keyerApply(op)
  }
  func keyerSetView(item: UUID, effect: UUID, _ view: KeyerView) {
    KeyerViewStore.shared.set(view, itemID: item, effectID: effect)
    keyerPreviewChanged()
  }
  func keyerBeginDrawMask(items: Set<UUID>, effectID: UUID?) { root.viewer.maskOverlay.beginDraw(itemIDs: items, effectID: effectID) }
  func keyerArmPick(items: Set<UUID>, effectID: UUID) { root.viewer.maskOverlay.armPick(itemIDs: items, effectID: effectID) }
  func keyerBeginMaskSession(_ s: MaskEditSession) -> Bool {
    guard keyerPreviewGateOpen else { return false }
    maskSession = s
    return true
  }
  func keyerEndMaskSession(_ s: MaskEditSession) { if maskSession === s { maskSession = nil } }
  func keyerSampleBegan(_ token: KeySampleToken) { keySample = token }
  func keyerSampleEnded(_ token: KeySampleToken) { if keySample === token { keySample = nil } }
  func keyerCancelKeySampleForChecks() { keySample?.cancel() }
}
