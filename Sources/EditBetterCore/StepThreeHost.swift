import CoreGraphics
import Foundation

/// WO-08 H1 (S0-B, frozen after merge): the ONLY door from step-3 routers and lane views into the app. The app's
/// `Workspace+StepThree.swift` conforms; the dispatcher reaches it with `host as? StepThreeHost` (a host that doesn't
/// conform answers `not_available` to step-3 commands). No AppKit types: Core stays headless.
@MainActor public protocol StepThreeHost: CommandHost {
  /// The committed project, never a preview.
  var s3Project: Project { get }
  var s3Package: URL? { get }
  var s3Library: URL? { get }
  var s3Selection: Set<UUID> { get }
  var s3Playhead: Time { get }
  var s3SequencePath: [UUID] { get }
  var s3Jobs: JobCenter { get }
  /// One edit through the turn gate (TU-01/02): `.panel(session)` of the OPEN turn = the turn owner (first change takes
  /// the baseline and the lock); `.external` = a hand edit (refused with `claude_turn` while a turn holds the lock).
  func s3Apply(_ op: EditOperation, source: CommandSource) throws
  /// Historyless (`.transcript` and friends): no step, allowed during a lock.
  func s3ApplyAnalysis(_ op: EditOperation) throws
  /// `PathPolicy` + `MediaImporter`; no step (the caller places the asset with an `.apply` route).
  func s3Import(_ url: URL, purpose: PathPurpose) async throws -> Asset
  /// The committed frame through the `measure` render path, long edge `maxEdge`.
  func s3Render(project: Project, at: Time, maxEdge: Int, captions: Bool) async throws -> CGImage
  /// Chris sent a message: a turn opens for that conversation (no lock until its first change, D4).
  func s3TurnBegin(session: UUID, request: String) throws
  /// Claude's `result` (stopped == false) or Stop / error / quit (stopped == true): waits for (result) or cancels (stop)
  /// the turn's mutating jobs, then `closeTurn`. Returns the step title, or nil when the turn netted nothing.
  @discardableResult func s3TurnEnd(session: UUID, stopped: Bool) async -> String?
  /// The open turn's conversation id, if any.
  var s3TurnSession: UUID? { get }
  /// True from the turn's first change to its close (the lock is held).
  var s3TurnHoldsGate: Bool { get }
  /// TU-04 undo/redo from the panel: only above the baseline / only the turn's own undone steps, else `outside_turn`.
  func s3TurnHistory(redo: Bool, session: UUID) throws -> String?
  /// Delta §3.5: an ordinary undo of the conversation's last closed step, only when eligible; else `cant_take_back`.
  func s3TakeBack(session: UUID) throws -> String?
  func s3CaptionsChanged()
  func s3NotesChanged()
  /// NoteOverlay one-click mode (lane 4 fills the overlay's `arm()`).
  func s3ArmNote()
  func s3Status(_ message: String)
  /// Opens the Claude pane and focuses its input (delta §2 C2 path (a)); `items` are the clips referenced.
  func s3OpenPanel(referencing items: Set<UUID>?)
}
