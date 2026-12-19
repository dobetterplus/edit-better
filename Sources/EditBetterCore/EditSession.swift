import Foundation
import CoreGraphics

/// TIDY T-B: every app-only effect of committing one edit, as the app ran it inside `Workspace.applyReporting`.
/// Each member is exactly the statement(s) `applyReporting` ran at that step; `Workspace` implements them in place.
/// R1-1: the host keeps its stored `Editor`; `sessionApplyEditor` mutates it IN PLACE (its didSet fires exactly
/// as before). R1-5: `@MainActor`, synchronous, no suspension point anywhere.
@MainActor public protocol EditSessionEffects: AnyObject {
  /// `Workspace.project`: the live volume preview's project while one is active, else the editor's.
  var sessionProject: Project { get }
  var sessionVolumePreviewActive: Bool { get }
  var sessionReplacementPending: Bool { get }
  /// `documentSession?.readOnly == true`
  var sessionReadOnly: Bool { get }
  var sessionDirty: Bool { get set }
  var sessionSelection: Set<UUID> { get set }
  var sessionZoom: CGFloat { get }
  /// WO05H1 timing hook (`Workspace.h1Measure`); a no-op unless that self-test is timing.
  func sessionMeasure(_ stage: String, since start: Double)
  func sessionFinishVolumePreview()
  func sessionCancelMotionPreview()
  func sessionCancelKitPreview()
  func sessionCancelMaskPreview()
  func sessionCancelFacePlan()
  func sessionCancelKeySample()
  func sessionVolumeReceipt(_ message: String)
  func sessionUpdateStatus()
  func sessionInvalidateLUTRequests(_ inspected: EditOperation)
  /// `try editor.apply(operation)` on the host's own stored editor.
  func sessionHistoryPermits(_ source: HistorySource) -> Bool
  func sessionApplyEditor(_ operation: EditOperation, source: HistorySource) throws
  func sessionApplyEditor(_ operation: EditOperation) throws
  /// Kit notes alert for `editor.lastNotes`.
  func sessionShowKitNotes()
  func sessionLegacyOrderWasUpdated(from old: Sequence, to new: Sequence) -> Bool
  func sessionShowNotice(_ message: String)
  func sessionBumpLUTRevision()
  /// Audio skimmer reset for the committed project.
  func sessionResetAudioSkimmer()
  /// Stops and forgets a proxy job whose asset left the timeline.
  func sessionCancelProxyJob(_ id: UUID)
  func sessionAlignWorkspaceGrid() throws
  func sessionViewportChanged()
  func sessionFaceDemandChanged(from: Project,to: Project)
  func sessionRefreshViewerColorResources()
  /// Refreshes the view tree.
  func sessionRefreshViews()
  func sessionStartProxies()
  func sessionRevealStoryline()
  func sessionWarmCaches()
  func sessionResetPlayhead()
  func sessionShowTimeline()
  func sessionRebuild(preserve: Bool)
}

/// TIDY T-B: the one door every edit commits through. Its body is `Workspace.applyReporting`'s, moved line for
/// line (sequence recorded in docs/TIDY-STATUS.md R1-2; the TIDY ebcheck pass asserts the effect order against
/// the base implementation). Stateless: it owns no editor and keeps nothing between calls.
@MainActor public enum EditSession {
  public static func commit(_ operation: EditOperation, navigation: Bool = false, source: HistorySource = .hand, effects: EditSessionEffects) throws {
    guard effects.sessionHistoryPermits(source) else { effects.sessionUpdateStatus(); throw EditError.invalid("claude_turn") }
    let h1Start=ProcessInfo.processInfo.systemUptime
    // SELFTEST HOOK: WO05H1SelfTest
    defer { effects.sessionMeasure("applyReporting total", since: h1Start) }
    let inspected = operation.unwrappedForInspection
    let volumeEdit = operation.containsVolume
    let audioEdit = operation.affectsAudio
    if effects.sessionVolumePreviewActive { effects.sessionFinishVolumePreview() }
    // ME-03b(3): any committed edit that is not the motion session's own commit cancels it.
    effects.sessionCancelMotionPreview()
    effects.sessionCancelKitPreview()
    effects.sessionCancelMaskPreview()
    effects.sessionCancelKeySample()
    effects.sessionCancelFacePlan()
    if volumeEdit { effects.sessionVolumeReceipt("operation=\(operation)") }
    let viewOnly: Bool
    if case .appearance = inspected { viewOnly = true } else { viewOnly = navigation }
    guard !effects.sessionReplacementPending && (!effects.sessionReadOnly || viewOnly) else {
      if volumeEdit { effects.sessionVolumeReceipt("notApplied=mutationsAllowed") }
      effects.sessionUpdateStatus()
      throw EditError.invalid(effects.sessionReadOnly ? "read_only" : "busy")
    }
    effects.sessionInvalidateLUTRequests(inspected)
    let old = effects.sessionProject
    let h1Edit=ProcessInfo.processInfo.systemUptime
    try effects.sessionApplyEditor(operation, source: source)
    // SELFTEST HOOK: WO05H1SelfTest
    effects.sessionMeasure("editor.apply incl handler", since: h1Edit)
    effects.sessionShowKitNotes()
    if effects.sessionProject == old { if volumeEdit { effects.sessionVolumeReceipt("notApplied=project==old (empty batch, no audio targets, or clamp)") }; return }
    if old.root != effects.sessionProject.root, effects.sessionLegacyOrderWasUpdated(from: old.root, to: effects.sessionProject.root) {
      effects.sessionShowNotice("Effect order updated: effects now run before Transform.")
    }
    effects.sessionBumpLUTRevision()
    if volumeEdit { effects.sessionVolumeReceipt("applied=true") }
    if audioEdit { effects.sessionResetAudioSkimmer() }
    let before = ProxyUsage.assets(old.root)
    let after = ProxyUsage.assets(effects.sessionProject.root)
    for id in before.subtracting(after) {
      try effects.sessionApplyEditor(.proxyCancelled(id, true))
      effects.sessionCancelProxyJob(id)
    }
    for id in after.subtracting(before) { try effects.sessionApplyEditor(.proxyCancelled(id, false)) }
    if effects.sessionProject.settings.frameRate != old.settings.frameRate { try effects.sessionAlignWorkspaceGrid() }
    if !operation.affectsOnlyColor { effects.sessionViewportChanged() }
    effects.sessionDirty = (!effects.sessionReadOnly && !navigation) || effects.sessionDirty
    let h1Layout=ProcessInfo.processInfo.systemUptime
    if !operation.affectsOnlyColor {
      effects.sessionSelection = effects.sessionSelection.intersection(try TimelineLayout.make(effects.sessionProject, zoom: effects.sessionZoom, size: .zero).clips.map(\.id))
    }
    // SELFTEST HOOK: WO05H1SelfTest
    effects.sessionMeasure("TimelineLayout.make", since: h1Layout)
    effects.sessionRefreshViewerColorResources()
    effects.sessionFaceDemandChanged(from:old,to:effects.sessionProject)
    let h1Refresh=ProcessInfo.processInfo.systemUptime
    effects.sessionRefreshViews()
    // SELFTEST HOOK: WO05H1SelfTest
    effects.sessionMeasure("root.refresh", since: h1Refresh)
    effects.sessionStartProxies()
    if case .appearance = inspected {
      effects.sessionRevealStoryline()
      effects.sessionWarmCaches()
      return
    }
    if navigation { effects.sessionResetPlayhead() }
    effects.sessionShowTimeline()
    effects.sessionRebuild(preserve: !navigation)
  }
}
