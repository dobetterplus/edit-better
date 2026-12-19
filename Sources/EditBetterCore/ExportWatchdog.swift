import Foundation

public struct ExportLimits: Sendable {
  public var stallSeconds:Double, totalSeconds:Double?
  public init(stallSeconds:Double = 15,totalSeconds:Double? = nil) {
    self.stallSeconds = max(0.05,stallSeconds); self.totalSeconds = totalSeconds
  }
}
public final class ExportWatchdog: @unchecked Sendable {
  private let lock = NSLock(), limits:ExportLimits
  private let began = ContinuousClock.now
  private var advanced = ContinuousClock.now, stage = "preflight", detail = "", stageExtra:Double = 0, failure:String?
  private var interrupt:(@Sendable () -> Void)?, timer:DispatchSourceTimer?
  public init(_ limits:ExportLimits = ExportLimits()) { self.limits = limits }
  public func touch(_ stage:String,_ detail:String = "", extraSeconds:Double = 0) { lock.withLock { self.stage = stage; self.detail = detail; stageExtra = max(0,extraSeconds); advanced = .now } }
  public func context(_ detail:String) { lock.withLock { self.detail = detail } }
  public func setInterrupt(_ action:(@Sendable () -> Void)?) { lock.withLock { interrupt = action } }
  public func start(onTimeout:@escaping @Sendable (String) -> Void) {
    let timer = DispatchSource.makeTimerSource(queue:DispatchQueue(label:"EditBetter.export-watchdog",qos:.utility))
    lock.withLock { self.timer = timer }; timer.schedule(deadline:.now()+0.1,repeating:0.1)
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      let timeout:(String,(@Sendable () -> Void)?)? = lock.withLock {
        guard failure == nil else { return nil }
        let total = seconds(began.duration(to:.now)), idle = seconds(advanced.duration(to:.now))
        guard idle >= limits.stallSeconds+stageExtra || limits.totalSeconds.map({total >= $0}) == true else { return nil }
        let message = "EXPORT TIMEOUT stage=\(stage) total=\(total)s idle=\(idle)s deadline=\(limits.stallSeconds+stageExtra)s \(detail)"
        failure = message; return (message,interrupt)
      }
      if let (message,action) = timeout {
        try? FileHandle.standardError.write(contentsOf:Data((message+"\n").utf8))
        onTimeout(message)
        action?()
      }
    }
    timer.resume()
  }
  private func seconds(_ d:Duration) -> Double { Double(d.components.seconds)+Double(d.components.attoseconds)/1e18 }
  public func check() throws { try Task.checkCancellation(); try lock.withLock { if let failure { throw EditError.invalid(failure) } } }
  public func stop() {
    let old = lock.withLock { let old = timer; timer = nil; interrupt = nil; return old }
    old?.cancel()
  }
}
final class ExportCompletion: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation:CheckedContinuation<ExportResult,Error>?
  private var result:Result<ExportResult,Error>?, timeout:Error?
  /// After a stall the worker's own unwinding error is replaced by the stall report.
  func timedOut(_ error:Error) { lock.withLock { if timeout == nil { timeout = error } } }
  func abandon(_ error:Error) { settle(.failure(error)) }
  func install(_ continuation:CheckedContinuation<ExportResult,Error>) {
    let ready = lock.withLock { () -> Result<ExportResult,Error>? in
      if let result { return result }; self.continuation = continuation; return nil
    }
    if let ready { continuation.resume(with:ready) }
  }
  func finish(_ result:Result<ExportResult,Error>) {
    settle(lock.withLock { timeout.map { .failure($0) } } ?? result)
  }
  private func settle(_ result:Result<ExportResult,Error>) {
    let pending = lock.withLock { () -> CheckedContinuation<ExportResult,Error>? in
      guard self.result == nil else { return nil }; self.result = result
      let old = continuation; continuation = nil; return old
    }
    pending?.resume(with:result)
  }
}
