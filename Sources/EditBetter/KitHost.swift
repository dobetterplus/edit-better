import AppKit
import EditBetterCore

/// K3: the Core protocol's thin app conformance. K4/K5 bodies remain in Workspace for lane 2.
extension Workspace: KitHost {
  var kitProject: Project { editor.project }
  var kitSelection: Set<UUID> { selection }
  var kitSelectedEdge: TimelineHit { edge }
  var kitEditTarget: Time { commandEditTarget }
  var kitSequencePath: [UUID] { editor.project.timelineHistory }
  var kitPreviewGateOpen: Bool { mutationsAllowed && previewBlockedReason == nil && commandBusyReason == nil && NSApp.modalWindow == nil && previewStartRefusal(.kit) == nil }
  func beginKitSession(_ session: KitEditSession) -> Bool {
    guard kitPreviewGateOpen else { return false }
    kitSession = session
    return true
  }
  func endKitSession(_ session: KitEditSession) {
    if kitSession === session { kitSession = nil }
    KitPreviewStore.shared.clear()
    if session.outcome != .committed && !(session.outcome == .unchanged && session.pending != nil) { kitPreviewEnded() }
  }
  func kitApply(_ operation: EditOperation) throws { try applyReporting(operation) }
  func kitSelect(_ ids: Set<UUID>) { commandSelect(ids) }
}
