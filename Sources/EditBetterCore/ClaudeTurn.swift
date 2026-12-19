import Foundation

public struct ClaudeTurnBaseline: Equatable, Sendable {
  public var depth: Int, documentGeneration: UInt64, revision: UInt64, sequencePath: [UUID]
  public init(depth: Int, documentGeneration: UInt64, revision: UInt64, sequencePath: [UUID]) { self.depth = depth; self.documentGeneration = documentGeneration; self.revision = revision; self.sequencePath = sequencePath }
}
/// Pure turn state. App/session wiring owns the active state and keeps the owner token private.
public struct ClaudeTurnState: Sendable {
  public let session: UUID, owner: HistoryOwner
  public let request: String
  public private(set) var baseline: ClaudeTurnBaseline?
  // The baseline stays the pre-turn snapshot; this path follows successful owned applies.
  private var expectedSequencePath: [UUID]?
  public private(set) var summaries: [String] = []
  public private(set) var open = true
  public var firstChange: Bool { baseline != nil }
  public init(session: UUID, request: String, turnID: UUID = UUID()) { self.session = session; self.request = request; self.owner = HistoryOwner(turnID: turnID) }
  /// Trial validation happens before the baseline/lock. An invalid command or no-op cannot
  /// seize the gate. The real apply and baseline installation are synchronous and atomic.
  @discardableResult public mutating func apply(_ operation: EditOperation, editor: inout Editor, documentGeneration: UInt64, summary: String) throws -> Project {
    guard open else { throw EditError.invalid("outside_turn") }
    if let baseline { guard baseline.documentGeneration == documentGeneration && expectedSequencePath == editor.project.timelineHistory else { throw EditError.invalid("stale_turn") } }
    if operation.historyless { return try editor.apply(operation, source: .turn(owner)) }
    if baseline == nil {
      var trial = try Editor(editor.project); try trial.apply(operation)
      guard trial.project != editor.project else { return editor.project }
      let capture = ClaudeTurnBaseline(depth: editor.undoDepth, documentGeneration: documentGeneration, revision: editor.revision, sequencePath: editor.project.timelineHistory)
      try editor.lockHistory(owner: owner)
      do { try editor.apply(operation, source: .turn(owner)) }
      catch { _ = try editor.closeTurn(owner: owner, title: closeTitle(stopped: true), conversation: session); throw error }
      baseline = capture
    } else { try editor.apply(operation, source: .turn(owner)) }
    expectedSequencePath = editor.project.timelineHistory
    summaries.append(summary)
    return editor.project
  }
  public func source(for session: UUID) -> HistorySource { open && session == self.session ? .turn(owner) : .hand }
  public func closeTitle(stopped: Bool = false) -> String { (stopped ? "Claude (stopped): " : "Claude: ") + String(request.prefix(40)) }
  public mutating func close(editor: inout Editor, stopped: Bool = false) throws -> TurnOutcome {
    guard open else { throw EditError.invalid("outside_turn") }
    let outcome: TurnOutcome
    if baseline != nil { outcome = try editor.closeTurn(owner: owner, title: closeTitle(stopped: stopped), conversation: session) }
    else { outcome = .none }
    open = false; return outcome
  }
  public func permitsDocumentChange() -> Bool { !open || baseline == nil }
  public static let workingStatus = "Claude is working on your request. Esc stops it."
  public static let relinkStatus = "Relink waits: Claude is working. Try again when it finishes"
}
