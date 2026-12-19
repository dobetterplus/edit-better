import CoreGraphics
import Foundation

// WO-08 step 0 part B (S0-B, frozen after merge): the shapes every step-3 router speaks.
// Routers never touch the app; they get a `StepThreeContext` and return a `StepThreeRoute` the dispatcher executes.

/// Where a dispatcher request came from (BR-04, TU-01). `.external` = the WO-04 socket and self-tests (today's
/// behaviour, unchanged); `.panel(session)` = the Claude panel's private socket for one conversation.
public enum CommandSource: Hashable, Sendable {
  case external
  case panel(UUID)
  public var panelSession: UUID? { if case .panel(let id) = self { return id }; return nil }
}

/// What a step-3 router sees: the committed project and the view state at the request, plus the host when the
/// request came through a host that has the step-3 door (nil for a plain `CommandHost`, e.g. old check probes).
@MainActor public struct StepThreeContext {
  public var project: Project
  public var selection: Set<UUID>
  public var playhead: Time
  public var sequencePath: [UUID]
  public var source: CommandSource
  public weak var host: (any StepThreeHost)?
  public init(project: Project, selection: Set<UUID>, playhead: Time, sequencePath: [UUID], source: CommandSource, host: (any StepThreeHost)?) {
    self.project = project; self.selection = selection; self.playhead = playhead; self.sequencePath = sequencePath
    self.source = source; self.host = host
  }
}

/// One router answer. Only `.apply` may be a `batch` child (others → `not_batchable`).
public enum StepThreeRoute {
  case apply(EditOperation, reply: [String: Any])
  case reply([String: Any])
  case async(@MainActor () async throws -> StepThreeRoute)
  case job(JobID, reply: [String: Any])
  case error(code: String, message: String)
}

/// The error every unfilled step-0 stub returns, so a lane check can detect a missing sibling and SKIP with a reason.
public enum StepThreeStub {
  public static let notBuilt = "not_built"
  public static func route(_ lane: String) -> StepThreeRoute { .error(code: notBuilt, message: "This arrives with \(lane); it isn't built yet.") }
}

/// Shared helper for the step-0 router stubs (each lane replaces its router's body).
public protocol StepThreeRouter {
  @MainActor static var names: Set<String> { get }
  @MainActor static func route(_ q: [String: Any], ctx: StepThreeContext) -> StepThreeRoute
  @MainActor static func state(_ ctx: StepThreeContext) -> [String: Any]
}

/// Every step-3 router, in dispatch order. The dispatcher, `CommandKeys.stepThree` and `ClaudeToolCatalog` read this
/// list, never a typed copy of the names (BR-C2).
@MainActor public enum StepThreeRouters {
  public static let all: [any StepThreeRouter.Type] = [
    ReadCommandRouter.self, CaptionCommandRouter.self, MediaCommandRouter.self, NoteCommandRouter.self, EditCommandRouter.self,
  ]
  public static func router(for cmd: String) -> (any StepThreeRouter.Type)? { all.first { $0.names.contains(cmd) } }
  /// Commands the dispatcher itself answers for step 3 (jobs, take-back).
  public static let dispatcherNames: Set<String> = ["job_wait", "job_status", "job_cancel", "take_back"]
  public static var names: Set<String> { all.reduce(dispatcherNames) { $0.union($1.names) } }
}

// MARK: the turn (TU-01..05), shared by the app and the checks

/// What the turn needs from its document: the live editor (mutated IN PLACE through this property) and the document
/// generation; plus every EditSession effect, so a turn edit runs the exact hand-edit effect order (TIDY).
@MainActor public protocol StepThreeTurnDocument: AnyObject, EditSessionEffects {
  var turnEditor: Editor { get set }
  var turnDocumentGeneration: UInt64 { get }
}

/// One document's Claude turns over S0-C's `ClaudeTurnState` and the `Editor` lock. The owner token never leaves
/// this object (TU-01: the dispatcher maps the OPEN turn's session to it; nothing else can).
@MainActor public final class StepThreeTurns {
  public private(set) var turn: ClaudeTurnState?
  public init() {}
  /// The open turn's conversation id.
  public var session: UUID? { turn.flatMap { $0.open ? $0.session : nil } }
  public func owner(for session: UUID) -> HistoryOwner? { turn.flatMap { $0.open && $0.session == session ? $0.owner : nil } }
  public func begin(session: UUID, request: String) throws {
    guard self.session == nil else { throw EditError.invalid("claude_turn") }
    turn = ClaudeTurnState(session: session, request: request)
  }
  /// One turn edit through `EditSession.commit` (the one door). The editor step is `ClaudeTurnState.apply`: a trial
  /// first (an invalid command or a no-op never takes the lock), then baseline + lock at the first change.
  public func apply(_ op: EditOperation, session: UUID, summary: String = "", document: StepThreeTurnDocument) throws {
    guard let owner = owner(for: session) else { throw EditError.invalid("outside_turn") }
    let effects = TurnCommitEffects(document) { [unowned self] op in
      guard var t = self.turn, t.open else { throw EditError.invalid("outside_turn") }
      defer { self.turn = t }
      try t.apply(op, editor: &document.turnEditor, documentGeneration: document.turnDocumentGeneration, summary: summary)
    }
    try EditSession.commit(op, source: .turn(owner), effects: effects)
  }
  /// TU-03: ONE step "Claude: …" / "Claude (stopped): …", or none. nil = no open turn (or the session differs).
  @discardableResult public func close(session: UUID? = nil, stopped: Bool, document: StepThreeTurnDocument) throws -> TurnOutcome? {
    guard var t = turn, t.open, session == nil || t.session == session else { return nil }
    let outcome = try t.close(editor: &document.turnEditor, stopped: stopped)
    turn = nil
    return outcome
  }
  /// TU-04: undo above the baseline / redo of the turn's own undone steps only; else `outside_turn`.
  public func history(redo: Bool, session: UUID, document: StepThreeTurnDocument) throws -> String? {
    guard let owner = owner(for: session), turn?.firstChange == true else { throw EditError.invalid("outside_turn") }
    let title = redo ? document.turnEditor.redoTitle : document.turnEditor.undoTitle
    let before = document.turnEditor.undoDepth
    if redo { document.turnEditor.redo(source: .turn(owner)) } else { document.turnEditor.undo(source: .turn(owner)) }
    if let refusal = document.turnEditor.lastRefusal { throw EditError.invalid(refusal) }
    guard document.turnEditor.undoDepth != before else { throw EditError.invalid("outside_turn") }
    return title
  }
  /// Delta 3.5: allowed only while the current turn has changed nothing (lock not held); the Editor checks the rest.
  public func takeBack(session: UUID, document: StepThreeTurnDocument) throws -> String? {
    guard document.turnEditor.historyOwner == nil else { throw EditError.invalid("cant_take_back") }
    let title = document.turnEditor.undoTitle
    try document.turnEditor.takeBack(conversation: session)
    return title
  }
}

/// EditSession effects for a turn edit: everything forwards to the document, except the editor step.
@MainActor public final class TurnCommitEffects: EditSessionEffects {
  unowned let d: StepThreeTurnDocument
  let turnApply: (EditOperation) throws -> Void
  public init(_ d: StepThreeTurnDocument, turnApply: @escaping (EditOperation) throws -> Void) { self.d = d; self.turnApply = turnApply }
  public var sessionProject: Project { d.sessionProject }
  public var sessionVolumePreviewActive: Bool { d.sessionVolumePreviewActive }
  public var sessionReplacementPending: Bool { d.sessionReplacementPending }
  public var sessionReadOnly: Bool { d.sessionReadOnly }
  public var sessionDirty: Bool { get { d.sessionDirty } set { d.sessionDirty = newValue } }
  public var sessionSelection: Set<UUID> { get { d.sessionSelection } set { d.sessionSelection = newValue } }
  public var sessionZoom: CGFloat { d.sessionZoom }
  public func sessionMeasure(_ stage: String, since start: Double) { d.sessionMeasure(stage, since: start) }
  public func sessionFinishVolumePreview() { d.sessionFinishVolumePreview() }
  public func sessionCancelMotionPreview() { d.sessionCancelMotionPreview() }
  public func sessionCancelKitPreview() { d.sessionCancelKitPreview() }
  public func sessionCancelMaskPreview() { d.sessionCancelMaskPreview() }
  public func sessionCancelKeySample() { d.sessionCancelKeySample() }
  public func sessionCancelFacePlan() { d.sessionCancelFacePlan() }
  public func sessionVolumeReceipt(_ message: String) { d.sessionVolumeReceipt(message) }
  public func sessionUpdateStatus() { d.sessionUpdateStatus() }
  public func sessionInvalidateLUTRequests(_ inspected: EditOperation) { d.sessionInvalidateLUTRequests(inspected) }
  public func sessionHistoryPermits(_ source: HistorySource) -> Bool { d.sessionHistoryPermits(source) }
  public func sessionApplyEditor(_ operation: EditOperation, source: HistorySource) throws {
    if case .turn = source, !operation.historyless { try turnApply(operation) } else { try d.sessionApplyEditor(operation, source: source) }
  }
  public func sessionApplyEditor(_ operation: EditOperation) throws { try d.sessionApplyEditor(operation) }
  public func sessionShowKitNotes() { d.sessionShowKitNotes() }
  public func sessionLegacyOrderWasUpdated(from old: Sequence, to new: Sequence) -> Bool { d.sessionLegacyOrderWasUpdated(from: old, to: new) }
  public func sessionShowNotice(_ message: String) { d.sessionShowNotice(message) }
  public func sessionBumpLUTRevision() { d.sessionBumpLUTRevision() }
  public func sessionResetAudioSkimmer() { d.sessionResetAudioSkimmer() }
  public func sessionCancelProxyJob(_ id: UUID) { d.sessionCancelProxyJob(id) }
  public func sessionAlignWorkspaceGrid() throws { try d.sessionAlignWorkspaceGrid() }
  public func sessionViewportChanged() { d.sessionViewportChanged() }
  public func sessionRefreshViewerColorResources() { d.sessionRefreshViewerColorResources() }
  public func sessionFaceDemandChanged(from: Project,to: Project) { d.sessionFaceDemandChanged(from:from,to:to) }
  public func sessionRefreshViews() { d.sessionRefreshViews() }
  public func sessionStartProxies() { d.sessionStartProxies() }
  public func sessionRevealStoryline() { d.sessionRevealStoryline() }
  public func sessionWarmCaches() { d.sessionWarmCaches() }
  public func sessionResetPlayhead() { d.sessionResetPlayhead() }
  public func sessionShowTimeline() { d.sessionShowTimeline() }
  public func sessionRebuild(preserve: Bool) { d.sessionRebuild(preserve: preserve) }
}
