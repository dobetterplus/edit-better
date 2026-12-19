import Foundation

// WO-06 KP-01 / K1. Complete store/session contract; renderer reads it in lane 1.

/// K1. Lock-protected live previews: itemID → title and video fades. The generation bumps on EVERY write
/// (set, replace, remove, clear). Written only by `KitEditSession`; read by the renderer ONLY
/// when `instruction.previewPolicy == .allowLivePreview` (the live player item and ViewerSettle),
/// never for export, PNG, headless renders, `measure`, proxies or thumbnails (ME-C4).
public final class KitPreviewStore: @unchecked Sendable {
  public static let shared = KitPreviewStore()
  public struct State: Equatable, Sendable {
    public var title: TitleContent?, videoFades: FadePair?
    public init(title: TitleContent? = nil, videoFades: FadePair? = nil) { self.title = title; self.videoFades = videoFades }
  }
  public struct Snapshot: Sendable {
    public let states: [UUID: State]
    public let generation: UInt64
  }
  private let lock = NSLock()
  private var states: [UUID: State] = [:]
  private var counter: UInt64 = 0
  public init() {}
  public var generation: UInt64 { lock.withLock { counter } }
  public var isEmpty: Bool { lock.withLock { states.isEmpty } }
  public func state(itemID: UUID) -> State? { lock.withLock { states[itemID] } }
  public func set(_ state: State, itemID: UUID) { lock.withLock { states[itemID] = state; counter &+= 1 } }
  public func replace(_ next: [UUID: State]) { lock.withLock { states = next; counter &+= 1 } }
  public func remove(itemID: UUID) { lock.withLock { states.removeValue(forKey: itemID); counter &+= 1 } }
  public func clear() { lock.withLock { states.removeAll(); counter &+= 1 } }
  public func snapshot() -> Snapshot {
    if self === Self.shared, let bound = PreviewFrameSnapshot.current { return bound.kit }
    return lock.withLock { Snapshot(states: states, generation: counter) }
  }
}

/// K3: the committed project and the shared preview gate; Workspace is the app host.
@MainActor public protocol KitHost: AnyObject {
  var kitProject: Project { get }
  var kitSelection: Set<UUID> { get }
  var kitSelectedEdge: TimelineHit { get }
  var kitEditTarget: Time { get }
  var kitSequencePath: [UUID] { get }
  var kitPreviewGateOpen: Bool { get }
  var documentGeneration: UInt64 { get }
  var editRevision: UInt64 { get }
  func beginKitSession(_ session: KitEditSession) -> Bool
  func endKitSession(_ session: KitEditSession)
  func kitApply(_ operation: EditOperation) throws
  func kitPreviewChanged()
  func kitStatus(_ message: String)
  func kitSelect(_ ids: Set<UUID>)
  func kitChooseOverlap(_ plan: TransitionPlan, completion: @escaping (TransitionPlan.Choice?) -> Void)
}

/// KP-01. begin → preview(op)… → commit (ONE undo step) or cancel (none).
/// A session binds the document generation, `Editor.revision` and the sequence path at begin; a
/// release commits only if all three still match. The host cancels it next to every volume-preview
/// cancel (configure, applyReporting, undo, redo, save/open paths) and on compound navigation; its
/// own commit is marked `isCommitting` so that cancel is bypassed.
@MainActor public final class KitEditSession {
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
  public private(set) weak var host: KitHost?
  private let store: KitPreviewStore

  private init(host: KitHost, items: Set<UUID>, store: KitPreviewStore) {
    self.host = host; self.items = items; self.store = store
    documentGeneration = host.documentGeneration; editRevision = host.editRevision
    sequencePath = host.kitSequencePath; baseline = host.kitProject
  }
  /// nil when the host's shared gate is closed (another preview, a sheet, read-only, a pending replacement).
  public static func begin(host: KitHost, items: Set<UUID>, store: KitPreviewStore = .shared) -> KitEditSession? {
    guard host.kitPreviewGateOpen else { return nil }
    let session = KitEditSession(host: host, items: items, store: store)
    guard host.beginKitSession(session) else { return nil }
    return session
  }
  public var isActive: Bool { !isFinished }
  /// The project changed under the drag (document, edit revision or sequence path).
  public var isStale: Bool {
    guard let host else { return true }
    return host.documentGeneration != documentGeneration || host.editRevision != editRevision || host.kitSequencePath != sequencePath
  }
  /// Computes `op` on a copy of the baseline, writes each target's resulting KitPreviewStore.State to the
  /// store and calls `kitPreviewChanged()`. Never touches the editor or its history.
  @discardableResult public func preview(_ op: EditOperation) throws -> Project {
    guard !isFinished, let host else { throw EditError.invalid("The drag has ended") }
    guard !isStale else {
      cancel(reason: Self.cancelledMessage)
      throw EditError.invalid(Self.cancelledMessage)
    }
    var editor = try Editor(baseline)
    try editor.apply(op)
    var states: [UUID: KitPreviewStore.State] = [:]
    for id in items {
      if let item = MotionModel.find(id, in: editor.project.root) {
        var title: TitleContent?
        if case .title(let value) = item.content { title = value }
        states[id] = .init(title: title, videoFades: item.videoFades)
      }
    }
    pending = op
    store.replace(states)
    host.kitPreviewChanged()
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
      try host.kitApply(op)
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
  /// The gesture came back to where it started (a fade handle dragged away and home, typing that restored the old text):
  /// forget the earlier pending edit and show the committed picture again, but keep the session for the rest of the gesture.
  public func clearPending() {
    guard !isFinished, !isCommitting, pending != nil else { return }
    pending = nil
    store.clear()
    host?.kitPreviewChanged()
  }
  /// The ONE way a gesture finishes. `final` is the operation computed from the END state of the gesture (mouse-up point,
  /// the text as it is NOW), never from the last preview: nil (the end state is the baseline, or invalid) cancels with no
  /// undo step and no leftover preview; otherwise it previews that exact operation and commits it.
  @discardableResult public func settle(_ final: EditOperation?) -> Outcome {
    guard !isFinished else { return outcome ?? .cancelled }
    guard let final else { cancel(); return outcome ?? .cancelled }
    do { try preview(final) } catch { cancel(); return outcome ?? .cancelled }
    return commit()
  }
  /// Esc (no message) or an outside change (the host passes the message). Clears the store, no step.
  public func cancel(reason: String? = nil) {
    guard !isFinished, !isCommitting else { return }
    guard let host else { isFinished = true; outcome = .cancelled; store.clear(); return }
    end(.cancelled, host: host, rerender: true, message: reason)
  }
  private func end(_ result: Outcome, host: KitHost, rerender: Bool, message: String? = nil) {
    isFinished = true; outcome = result
    store.clear()
    host.endKitSession(self)
    if rerender { host.kitPreviewChanged() }
    if let message { host.kitStatus(message) }
    onFinish?(result)
  }
}
