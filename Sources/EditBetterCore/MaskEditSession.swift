import Foundation

/// WO-07 S0-B hook K4 (Core per foreman ruling, the `MotionEditSession` lifecycle, MotionPreview.swift): one mask or keyer
/// drag. begin → preview(op)… → commit (ONE undo step through `keyerApply`) or cancel (none). It binds the document
/// (generation, `Editor.revision`, sequence path) at begin; a commit against a changed document is rejected. The host
/// cancels it at every ME-03b site; its own commit is marked `isCommitting` so that cancel is bypassed.
@MainActor public final class MaskEditSession {
  public enum Outcome: Equatable, Sendable { case committed, unchanged, cancelled, rejectedStale, failed(String) }
  public static let staleMessage = "Mask change not applied: the project changed."
  public let items: Set<UUID>
  public let effectID: UUID?
  public let document: DocumentBinding
  /// The committed project at begin; every preview is computed on a copy of it.
  public let baseline: Project
  public private(set) var pending: EditOperation?
  public private(set) var finished = false
  public private(set) var isCommitting = false
  public private(set) var outcome: Outcome?
  public var onFinish: ((Outcome) -> Void)?
  public private(set) weak var host: KeyerHost?
  private let store: ColorPreviewStore
  /// Every (item, effect) this session wrote to the store; cleared on every end.
  private var written: Set<ColorPreviewStore.Key> = []

  private init(host: KeyerHost, items: Set<UUID>, effectID: UUID?, store: ColorPreviewStore) {
    self.host = host; self.items = items; self.effectID = effectID; self.store = store
    document = host.keyerDocument; baseline = host.keyerProject
  }
  /// nil when the host's gate is closed or the host refuses the session.
  public static func begin(host: KeyerHost, items: Set<UUID>, effectID: UUID?, store: ColorPreviewStore = .shared) -> MaskEditSession? {
    guard host.keyerPreviewGateOpen else { return nil }
    let session = MaskEditSession(host: host, items: items, effectID: effectID, store: store)
    guard host.keyerBeginMaskSession(session) else { return nil }
    return session
  }
  public var isActive: Bool { !finished }
  /// Computes `op` on a copy of the baseline and writes each target's resulting `Effect` to the preview store (the
  /// session's effect, or, with no effect id, every effect the op changed or added), then `keyerPreviewChanged()`.
  /// Never touches the editor or its history.
  @discardableResult public func preview(_ op: EditOperation) throws -> Project {
    guard !finished, let host else { throw EditError.invalid("The mask drag has ended") }
    var editor = try Editor(baseline)
    try editor.apply(op)
    let before = try Editor.current(baseline), after = try Editor.current(editor.project)
    var entries: [(ColorPreviewStore.Key, Effect)] = []
    for id in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item = TimelineAccess.item(id, in: after) else { continue }
      let old = TimelineAccess.item(id, in: before)?.effects ?? []
      for effect in item.effects {
        if let effectID { guard effect.id == effectID else { continue } }
        else if old.contains(effect) { continue }
        entries.append((ColorPreviewStore.Key(itemID: id, effectID: effect.id), effect))
      }
    }
    let delay = KeyerFaults.dragDelayMS()
    for (key, effect) in entries {
      if delay > 0 { Thread.sleep(forTimeInterval: Double(delay) / 1000) }
      store.set(effect, itemID: key.itemID, effectID: key.effectID); written.insert(key)
    }
    pending = op
    host.keyerPreviewChanged()
    return editor.project
  }
  /// Applies the pending operation ONCE through the host (one undo step), or nothing when stale. A repeated release is
  /// silent (no host call at all).
  @discardableResult public func commit() -> Outcome {
    guard !finished else { return outcome ?? .cancelled }
    guard let host else { finished = true; outcome = .cancelled; clearStore(); return .cancelled }
    guard let op = pending else { end(.unchanged, host: host, rerender: true); return .unchanged }
    guard document.mismatch(live: host.keyerDocument) == nil else {
      end(.rejectedStale, host: host, rerender: true, message: Self.staleMessage); return .rejectedStale
    }
    isCommitting = true
    let before = host.keyerDocument.revision
    do {
      try host.keyerApply(op)
    } catch {
      isCommitting = false
      let message = String(describing: error)
      end(.failed(message), host: host, rerender: true, message: message)
      return .failed(message)
    }
    isCommitting = false
    let result: Outcome = host.keyerDocument.revision != before ? .committed : .unchanged
    end(result, host: host, rerender: false)
    return result
  }
  /// Esc (no message) or an outside change. Clears the store, no step.
  public func cancel(reason: String? = nil) {
    guard !finished, !isCommitting else { return }
    guard let host else { finished = true; outcome = .cancelled; clearStore(); return }
    end(.cancelled, host: host, rerender: true, message: reason)
  }
  private func clearStore() {
    for key in written { store.remove(itemID: key.itemID, effectID: key.effectID) }
    written.removeAll()
  }
  private func end(_ result: Outcome, host: KeyerHost, rerender: Bool, message: String? = nil) {
    finished = true; outcome = result
    clearStore()
    host.keyerEndMaskSession(self)
    if rerender { host.keyerPreviewChanged() }
    if let message { host.keyerStatus(message) }
    onFinish?(result)
  }
}
