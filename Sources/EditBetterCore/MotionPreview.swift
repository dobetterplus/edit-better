import CoreGraphics
import Foundation

// WO-05 STEP 0 (ME-03, ME-03b, hooks M1 and M3). Complete in step 0, frozen after.

/// M1. Lock-protected live drag previews: itemID → MotionState. The generation bumps on EVERY write
/// (set, replace, remove, clear). Written only by `MotionEditSession`; read by the renderer ONLY
/// when `instruction.previewPolicy == .allowLivePreview` (the live player item and ViewerSettle),
/// never for export, PNG, headless renders, `measure`, proxies or thumbnails (ME-C4).
public final class MotionPreviewStore: @unchecked Sendable {
  public static let shared = MotionPreviewStore()
  public struct Snapshot: Sendable {
    public let states: [UUID: MotionState]
    public let generation: UInt64
  }
  private let lock = NSLock()
  private var states: [UUID: MotionState] = [:]
  private var counter: UInt64 = 0
  public init() {}
  public var generation: UInt64 { lock.withLock { counter } }
  public var isEmpty: Bool { lock.withLock { states.isEmpty } }
  public func state(itemID: UUID) -> MotionState? { lock.withLock { states[itemID] } }
  public func set(_ state: MotionState, itemID: UUID) { lock.withLock { states[itemID] = state; counter &+= 1 } }
  /// Replaces every entry in one write (one generation bump).
  public func replace(_ next: [UUID: MotionState]) { lock.withLock { states = next; counter &+= 1 } }
  public func remove(itemID: UUID) { lock.withLock { states.removeValue(forKey: itemID); counter &+= 1 } }
  public func clear() { lock.withLock { states.removeAll(); counter &+= 1 } }
  public func snapshot() -> Snapshot { if self === Self.shared, let bound = PreviewFrameSnapshot.current { return bound.motion }; return lock.withLock { Snapshot(states: states, generation: counter) } }
}

/// M3. The only door from the motion views (lanes 2 and 3) into the app. Declared in Core (not in
/// `Sources/EditBetter`) so ebcheck, which links only EditBetterCore, can drive a fake host (ME-C6).
/// `Workspace` conforms in `Sources/EditBetter/MotionHost.swift`.
@MainActor public protocol MotionHost: AnyObject {
  /// The committed project, never a preview.
  var motionProject: Project { get }
  var motionSelection: Set<UUID> { get }
  /// Current sequence basis.
  var motionPlayhead: Time { get }
  var motionSequencePath: [UUID] { get }
  /// The canvas inside the viewer, in viewer view coordinates (y up; videoLayer.videoRect).
  var viewerPictureRect: CGRect { get }
  /// TimelineView.layoutSnapshot.
  var timelineLayout: TimelineLayout? { get }
  /// Mutations allowed and no volume, color or motion preview active.
  var motionPreviewGateOpen: Bool { get }
  /// R1-01 binding.
  var documentGeneration: UInt64 { get }
  /// R1-01 binding: Editor.revision.
  var editRevision: UInt64 { get }
  /// false when the gate is closed.
  func beginMotionSession(_ s: MotionEditSession) -> Bool
  /// Commit or cancel finished; clears the store.
  func endMotionSession(_ s: MotionEditSession)
  /// = applyReporting: one undo step.
  func motionApply(_ op: EditOperation) throws
  /// Hook M4 (lane 2 fills): re-render the paused frame and scopes; cheap; no undo step.
  func motionPreviewChanged()
  func motionStatus(_ message: String)
  /// ◀ ▶ and curve-editor clicks.
  func motionSeek(_ t: Time)
}

/// ME-03 / ME-03b. begin → preview(op)… → commit (ONE undo step) or cancel (none).
/// A session binds the document generation, `Editor.revision` and the sequence path at begin; a
/// release commits only if all three still match. The host cancels it next to every volume-preview
/// cancel (configure, applyReporting, undo, redo, save/open paths) and on compound navigation; its
/// own commit is marked `isCommitting` so that cancel is bypassed.
@MainActor public final class MotionEditSession {
  public enum Outcome: Equatable, Sendable { case committed, unchanged, cancelled, rejectedStale, failed(String) }
  public static let cancelledMessage = "Drag cancelled: the project changed."
  public static let staleMessage = "Drag not applied: the project changed."
  public let items: Set<UUID>
  public let documentGeneration: UInt64, editRevision: UInt64, sequencePath: [UUID]
  /// The committed project at begin; every preview is computed on a copy of it.
  public let baseline: Project
  public private(set) var pending: EditOperation?
  public private(set) var isFinished = false
  public private(set) var isCommitting = false
  public private(set) var outcome: Outcome?
  /// Called once when the session ends (commit, cancel, rejection), so a control can reset its drag state.
  public var onFinish: ((Outcome) -> Void)?
  public private(set) weak var host: MotionHost?
  private let store: MotionPreviewStore

  private init(host: MotionHost, items: Set<UUID>, store: MotionPreviewStore) {
    self.host = host; self.items = items; self.store = store
    documentGeneration = host.documentGeneration; editRevision = host.editRevision
    sequencePath = host.motionSequencePath; baseline = host.motionProject
  }
  /// nil when the host's shared gate is closed (another preview, a sheet, read-only, a pending replacement).
  public static func begin(host: MotionHost, items: Set<UUID>, store: MotionPreviewStore = .shared) -> MotionEditSession? {
    guard host.motionPreviewGateOpen else { return nil }
    let session = MotionEditSession(host: host, items: items, store: store)
    guard host.beginMotionSession(session) else { return nil }
    return session
  }
  public var isActive: Bool { !isFinished }
  /// The project changed under the drag (document, edit revision or sequence path).
  public var isStale: Bool {
    guard let host else { return true }
    return host.documentGeneration != documentGeneration || host.editRevision != editRevision || host.motionSequencePath != sequencePath
  }
  /// Computes `op` on a copy of the baseline, writes each target's resulting MotionState to the
  /// store and calls `motionPreviewChanged()`. Never touches the editor or its history.
  @discardableResult public func preview(_ op: EditOperation) throws -> Project {
    guard !isFinished, let host else { throw MotionEditError.invalid("The drag has ended") }
    guard !isStale else {
      cancel(reason: Self.cancelledMessage)
      throw MotionEditError.invalid(Self.cancelledMessage)
    }
    var editor = try Editor(baseline)
    try editor.apply(op)
    var states: [UUID: MotionState] = [:]
    for id in items {
      if let item = MotionModel.find(id, in: editor.project.root) { states[id] = MotionModel.state(of: item) }
    }
    pending = op
    store.replace(states)
    host.motionPreviewChanged()
    return editor.project
  }
  /// Applies the pending operation ONCE through the host (one undo step), or nothing when stale.
  @discardableResult public func commit() -> Outcome {
    guard !isFinished else { return outcome ?? .cancelled }
    guard let host else { isFinished = true; outcome = .cancelled; store.clear(); return .cancelled }
    guard let op = pending else { end(.unchanged, host: host, rerender: true); return .unchanged }
    guard !isStale else { end(.rejectedStale, host: host, rerender: true, message: Self.staleMessage); return .rejectedStale }
    isCommitting = true
    let before = host.editRevision
    do {
      try host.motionApply(op)
    } catch {
      isCommitting = false
      let message = String(describing: error)
      end(.failed(message), host: host, rerender: true, message: message)
      return .failed(message)
    }
    isCommitting = false
    // The store held exactly the committed values while the host rebuilt, so nothing flashes back.
    let result: Outcome = host.editRevision != before ? .committed : .unchanged
    end(result, host: host, rerender: false)
    return result
  }
  /// Esc (no message) or an outside change (the host passes the message). Clears the store, no step.
  public func cancel(reason: String? = nil) {
    guard !isFinished, !isCommitting else { return }
    guard let host else { isFinished = true; outcome = .cancelled; store.clear(); return }
    end(.cancelled, host: host, rerender: true, message: reason)
  }
  private func end(_ result: Outcome, host: MotionHost, rerender: Bool, message: String? = nil) {
    isFinished = true; outcome = result
    store.clear()
    host.endMotionSession(self)
    if rerender { host.motionPreviewChanged() }
    if let message { host.motionStatus(message) }
    onFinish?(result)
  }
}
