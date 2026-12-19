import Foundation

public typealias JobID = UUID
public enum JobKind: String, Sendable { case transcription, render, fingerprint, other }
public enum JobSource: Hashable, Sendable { case hand, panel(UUID) }
public enum JobExpected: Equatable, Sendable { case generated(GeneratedSource), transcript(TranscriptKey), none }
public struct JobBinding: Equatable, Sendable {
  public var documentGeneration: UInt64, source: JobSource, assetID: UUID, identity: MediaIdentity
  public var expected: JobExpected, supersedes: [JobID]
  public init(documentGeneration: UInt64, source: JobSource, assetID: UUID, identity: MediaIdentity, expected: JobExpected = .none, supersedes: [JobID] = []) {
    self.documentGeneration = documentGeneration; self.source = source; self.assetID = assetID; self.identity = identity; self.expected = expected; self.supersedes = supersedes
  }
}
public struct JobResult: Sendable, Equatable {
  public var file: URL?, asset: Asset?, transcript: Transcript?, message: String
  public init(file: URL? = nil, asset: Asset? = nil, transcript: Transcript? = nil, message: String = "") { self.file = file; self.asset = asset; self.transcript = transcript; self.message = message }
}
public enum JobState: String, Sendable { case queued, running, completed, failed, cancelled, waiting, committed, dropped }
public struct JobStatus: Sendable {
  public let id: JobID, kind: JobKind, label: String, binding: JobBinding?
  public var state: JobState, progress: Double, result: JobResult?, message: String
}
/// S0-B supplies the Workspace adapter. Binding checks and the apply are on the same
/// main-actor stack, with no suspension point between them.
@MainActor public protocol JobCommitHost: AnyObject {
  var jobDocumentGeneration: UInt64 { get }
  var jobProject: Project { get }
  func jobOwner(turn: UUID) -> HistoryOwner?
  func jobHistoryPermits(_ source: HistorySource) -> Bool
  /// Analysis applies directly to Editor; user edits use the owner-aware edit door/turn baseline.
  func jobApply(_ operation: EditOperation, source: HistorySource) throws
}
@MainActor public final class JobCenter {
  public typealias Progress = @MainActor @Sendable (Double) -> Void
  public typealias Work = @MainActor @Sendable (@escaping Progress) async throws -> JobResult
  private weak var host: (any JobCommitHost)?
  private var states: [JobID: JobStatus] = [:], tasks: [JobID: Task<Void, Never>] = [:]
  private var works: [JobID: Work] = [:], order: [JobID] = []
  private var sourceStamps: [JobID: SourceFileStamp] = [:]
  private var active: Set<JobKind> = [], waiting: [JobID: EditOperation] = [:]
  public init(host: (any JobCommitHost)? = nil) { self.host = host }
  public func configure(host: any JobCommitHost) { self.host = host }
  @discardableResult public func start(kind: JobKind, label: String, binding: JobBinding? = nil, work: @escaping Work) -> JobID {
    if let binding {
      let superseded = states.values.filter { status in
        guard let other = status.binding else { return false }
        return other.documentGeneration == binding.documentGeneration && other.assetID == binding.assetID && status.kind == kind && [.queued, .running, .waiting, .completed].contains(status.state)
      }.map(\.id)
      for id in Set(superseded + binding.supersedes) { cancel(id) }
    }
    let id = UUID()
    if let binding, let asset = host?.jobProject.assets.first(where: { $0.id == binding.assetID }) {
      sourceStamps[id] = try? SourceFileStamp.read(URL(fileURLWithPath: asset.path))
    }
    states[id] = JobStatus(id: id, kind: kind, label: label, binding: binding, state: .queued, progress: 0, result: nil, message: "")
    works[id] = work; order.append(id); launchQueued(); return id
  }
  private func launchQueued() {
    for id in order {
      guard let status = states[id], status.state == .queued, !active.contains(status.kind), let work = works.removeValue(forKey: id) else { continue }
      active.insert(status.kind); states[id]?.state = .running
      tasks[id] = Task { [weak self] in
        do {
          let result = try await work { [weak self] progress in
            guard self?.states[id]?.state == .running else { return }
            self?.states[id]?.progress = progress.isFinite ? min(1, max(0, progress)) : 0
          }
          if self?.states[id]?.state == .running {
            self?.states[id]?.result = result; self?.states[id]?.progress = 1; self?.states[id]?.state = .completed
          }
        } catch {
          if self?.states[id]?.state == .running { self?.states[id]?.state = error is CancellationError ? .cancelled : .failed; self?.states[id]?.message = String(describing: error) }
        }
        self?.tasks[id] = nil; self?.active.remove(status.kind); self?.launchQueued()
      }
    }
  }
  public func status(_ id: JobID) -> JobStatus? { states[id] }
  public func pending(turn: UUID) -> [JobID] {
    order.filter { id in guard let s = states[id] else { return false }; return s.binding?.source == .panel(turn) && [.queued, .running, .waiting, .completed].contains(s.state) }
  }
  public func wait(_ id: JobID, seconds: Double) async throws -> JobStatus {
    guard seconds.isFinite && seconds >= 0 && seconds <= 600 else { throw EditError.invalid("bad_wait") }
    let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
    while let status = states[id] {
      if ![.queued, .running, .waiting].contains(status.state) || ContinuousClock.now >= deadline { return status }
      try await Task.sleep(for: .milliseconds(20))
    }
    throw EditError.invalid("unknown_job")
  }
  public func cancel(_ id: JobID) {
    guard let status = states[id], ![.committed, .cancelled, .failed, .dropped].contains(status.state) else { return }
    states[id]?.state = .cancelled; states[id]?.message = "cancelled"; works[id] = nil; waiting[id] = nil; tasks[id]?.cancel()
  }
  public func cancel(turn: UUID) { for id in pending(turn: turn) { cancel(id) } }
  /// WO10-P4 delete barrier: cancels every queued and running job of `kind`, then waits until each running job's own task
  /// has returned (its cleanup done), so nothing of that kind is still writing when this returns. A queued job never starts.
  public func cancelAllAndDrain(kind: JobKind) async {
    let ids = order.filter { states[$0]?.kind == kind }
    let running = ids.compactMap { tasks[$0] }
    for id in ids { cancel(id) }
    for task in running { await task.value }
  }
  public func shutdown() {
    for id in order where states[id].map({ [.queued, .running, .waiting, .completed].contains($0.state) }) == true {
      cancel(id); states[id]?.message = "stopped when Edit Better quit"
    }
  }
  @discardableResult public func commit(_ id: JobID, _ operation: EditOperation) throws -> JobState {
    guard let status = states[id] else { throw EditError.invalid("unknown_job") }
    guard [.completed, .waiting].contains(status.state) else { return status.state }
    guard let host, let binding = status.binding else { return drop(id, "unbound_job") }
    guard binding.documentGeneration == host.jobDocumentGeneration,
      let asset = host.jobProject.assets.first(where: { $0.id == binding.assetID }), asset.identity == binding.identity else { return drop(id, "stale_job") }
    if let before = sourceStamps[id], (try? SourceFileStamp.read(URL(fileURLWithPath: asset.path))) != before { return drop(id, "source_changed") }
    switch binding.expected {
    case .generated(let value): guard asset.generated == value else { return drop(id, "stale_job") }
    case .transcript(let key):
      guard key.media.fileSize == asset.identity.fileSize && key.media.duration == asset.duration && key.media.audioTrackCount == asset.audioTracks.count && key.tracks.allSatisfy({ id in asset.audioTracks.contains { $0.index == id } }) else { return drop(id, "stale_job") }
      if key.media.contentFingerprint != nil {
        guard asset.verifiedMedia.keys.contains(key) || TranscriptMedia.current(asset: asset, tracks: key.tracks)?.key == key else { return drop(id, "stale_job") }
      }
    case .none: break
    }
    let source: HistorySource
    switch binding.source {
    case .hand: source = .hand
    case .panel(let turn): guard let owner = host.jobOwner(turn: turn) else { return drop(id, "closed_turn") }; source = .turn(owner)
    }
    if !operation.historyless && !host.jobHistoryPermits(source) {
      if binding.source == .hand { states[id]?.state = .waiting; waiting[id] = operation; return .waiting }
      return drop(id, "closed_turn")
    }
    // DO NOT add an await here: cancellation/supersession and the entire binding were
    // checked above on the same actor that owns history and document generation.
    do { try host.jobApply(operation, source: source) }
    catch { _ = drop(id, String(describing: error)); throw error }
    states[id]?.state = .committed; waiting[id] = nil; return .committed
  }
  public func resumeWaitingCommits() { for id in order { if let operation = waiting[id] { _ = try? commit(id, operation) } } }
  private func drop(_ id: JobID, _ reason: String) -> JobState {
    states[id]?.state = .dropped; states[id]?.message = reason; waiting[id] = nil
    NSLog("Dropped Edit Better job %@: %@", id.uuidString, reason); return .dropped
  }
}
