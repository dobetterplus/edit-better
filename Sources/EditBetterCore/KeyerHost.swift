import CoreGraphics
import Foundation

/// WO-07 S0-B hook K3 (frozen after S0-B): the only door from the keyer/mask views (lanes 2, 3) and the dispatcher into the
/// app. Core, with no AppKit types, so ebcheck drives a fake host. `Workspace` conforms in `Workspace+Keyer.swift`.
@MainActor public protocol KeyerHost: CommandHost {
  /// The committed project, never a preview.
  var keyerProject: Project { get }
  var keyerSelection: Set<UUID> { get }
  /// Timeline time in the current sequence.
  var keyerPlayhead: Time { get }
  var keyerSequencePath: [UUID] { get }
  /// The live document binding (document generation, `Editor.revision`, sequence path), re-read on every call.
  var keyerDocument: DocumentBinding { get }
  /// Mutations allowed; no sheet, modal, volume/colour/motion/kit/mask preview or sample in flight; no Claude turn lock.
  var keyerPreviewGateOpen: Bool { get }
  /// The canvas inside the viewer in view coordinates (y up), = the motion host's `viewerPictureRect`.
  var keyerViewerPictureRect: CGRect { get }
  /// One undo step (`applyReporting`).
  func keyerApply(_ op: EditOperation) throws
  /// Paused frame + scopes re-render with live previews; no rebuild, no undo step.
  func keyerPreviewChanged()
  func keyerStatus(_ message: String)
  /// The hand path (`.hand`): `KeyerSampleRunner.run` through `keyerCommit`; one undo step or none.
  func keyerSample(_ intent: KeySampleIntent) async -> KeySampleOutcome
  /// `KeySampling.commitCheck` against `keyerDocument` / `keyerProject`, then `keyerApply`; stale → dropped, no step.
  func keyerCommit(_ op: EditOperation, _ request: KeySampleRequest) throws
  /// `KeyerViewStore` + `keyerPreviewChanged()` (viewer only, never an edit).
  func keyerSetView(item: UUID, effect: UUID, _ view: KeyerView)
  /// Hook K8: forward to the viewer's `MaskOverlay` (lane 3 fills).
  func keyerBeginDrawMask(items: Set<UUID>, effectID: UUID?)
  func keyerArmPick(items: Set<UUID>, effectID: UUID)
  /// The open mask drag (joins the preview gate as `preview_drag`). false = refused (gate closed).
  func keyerBeginMaskSession(_ s: MaskEditSession) -> Bool
  func keyerEndMaskSession(_ s: MaskEditSession)
  /// The in-flight sample (joins the preview gate as `sampling`). Ended clears only the same token.
  func keyerSampleBegan(_ token: KeySampleToken)
  func keyerSampleEnded(_ token: KeySampleToken)
  /// What Esc, quit, Undo, Save and every other commit do to a sample in flight: `keySample?.cancel()`.
  func keyerCancelKeySampleForChecks()
}

/// One in-flight key sample. EVERY cancellation (app or check fake) calls `cancel()`; nothing else writes `cancelled`.
public final class KeySampleToken {
  public private(set) var cancelled = false
  public init() {}
  public func cancel() { cancelled = true }
}

/// Every cancel of a sample answers this one error, single command and batch alike (foreman ruling FR-1).
public enum KeySampleCancel {
  public static let message = "Sampling cancelled: the project changed."
  public static var error: ColorCommandError { ColorCommandError("sampling_cancelled", message) }
}

/// The ONE lease a sampling request holds (single commands AND batches). Its `probe` wraps the real probe; the FIRST call
/// (the only suspension point) creates the token and registers it with the host, so a request that never samples never
/// touches the gate. `end()` is idempotent; every holder also `defer`s it.
@MainActor public final class KeySampleLease {
  public private(set) weak var host: KeyerHost?
  public private(set) var token: KeySampleToken?
  private let wrapped: KeySourceProbing
  private var ended = false
  public init(host: KeyerHost, probe: @escaping KeySourceProbing) { self.host = host; wrapped = probe }
  /// Forwards every argument (incl. the AD-8 `KeySourcePosition`) unchanged.
  public var probe: KeySourceProbing {
    { [self] project, item, time, position in
      self.register()
      return try await self.wrapped(project, item, time, position)
    }
  }
  private func register() {
    guard token == nil, !ended else { return }
    let t = KeySampleToken(); token = t
    host?.keyerSampleBegan(t)
  }
  /// Once a sample has started: Esc / quit / another commit cancelled it (the token), or its task was cancelled.
  /// S0-B fix round 1 (P1-b, P1-c): read on EVERY exit, before any error is mapped and right before the commit.
  public var isCancelled: Bool {
    guard let token else { return false }
    return token.cancelled || Task.isCancelled
  }
  /// Throws the cancel error when `isCancelled`.
  public func checkNotCancelled() throws {
    if isCancelled { throw KeySampleCancel.error }
  }
  public func end() {
    guard !ended else { return }
    ended = true
    if let token { host?.keyerSampleEnded(token) }
  }
}

/// Single command (socket `.sample` route) and hand path: lease → plan → cancel check → binding check → lease end → door.
/// The lease ends BEFORE the door so the commit's own `sessionCancelKeySample()` never cancels the sample that commits.
public enum KeyerSampleRunner {
  @MainActor public static func run(_ intent: KeySampleIntent, host: KeyerHost, source: HistorySource,
    door: (EditOperation) throws -> Void, probe: @escaping KeySourceProbing) async throws -> (EditOperation, KeySampleRequest) {
    let lease = KeySampleLease(host: host, probe: probe)
    defer { lease.end() }
    let op: EditOperation, request: KeySampleRequest
    do {
      (op, request) = try await KeySampling.plan(intent, project: host.keyerProject, document: host.keyerDocument, source: source,
        probe: lease.probe, playhead: host.keyerPlayhead)
    } catch {
      // Fix round 1 (P1-b): Esc (or a cancelled task) and THEN a probe error still answers the cancel.
      try lease.checkNotCancelled()
      throw error
    }
    // Fix round 1 (P1-c): token AND task cancellation, with no suspension point between here and the door.
    try lease.checkNotCancelled()
    do { try KeySampling.commitCheck(request, live: host.keyerDocument, project: host.keyerProject) }
    catch EditError.invalid(let m) where m == KeySampleCancel.message { throw KeySampleCancel.error }
    lease.end()
    try door(op)
    return (op, request)
  }
}

/// Q-F: the `swap_delay` fault hook (check-only; inert unless ebcheck sets both flags, C1's `WO07Fault` rule).
public enum KeyerFaults {
  /// Blocks for the injected delay (bare flag = 300 ms; `swap_delay=<ms>`) before the proxy → original swap.
  /// Returns the milliseconds slept (0 when the fault is off, i.e. always in the app).
  @discardableResult public static func swapDelay() -> Int {
    guard let value = WO07Fault.value("swap_delay") else { return 0 }
    let ms = value.isEmpty ? 300 : max(0, Int(value) ?? 300)
    if ms > 0 { Thread.sleep(forTimeInterval: Double(ms) / 1000) }
    return ms
  }
  /// `drag_delay=<ms>`: per mask-preview write (0 when off).
  public static func dragDelayMS() -> Int {
    guard let value = WO07Fault.value("drag_delay") else { return 0 }
    return max(0, Int(value) ?? 0)
  }
}
