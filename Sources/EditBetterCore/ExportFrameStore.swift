import Foundation

/// Nonblocking compositor publication. A bounded reader window limits lookahead;
/// blocking here would prevent AVFoundation from returning its own samples.
public final class ExportFrameStore: @unchecked Sendable {
  private let lock = NSLock(), capacity:Int
  private var frames:[Time:ComposedFrameReceipt] = [:], closed = false, overflow:String?
  private var latest:Time?, published = 0, consumed = 0
  public init(capacity:Int = 10) { self.capacity = max(1,capacity) }
  public func publish(_ frame:ComposedFrameReceipt) {
    lock.withLock {
      guard !closed else { return }
      latest = frame.time; published += 1
      guard frames[frame.time] != nil || frames.count < capacity else {
        overflow = "receipt capacity \(capacity) exceeded at \(frame.time)"; return
      }
      frames[frame.time] = frame
    }
  }
  public func take(at time:Time) throws -> ComposedFrameReceipt {
    try lock.withLock {
      if let overflow { throw EditError.invalid("Export receipt overflow: \(overflow); \(describe())") }
      guard !closed,let frame = frames.removeValue(forKey:time) else {
        throw EditError.invalid("Export has no pre-output receipt at \(time); \(describe())")
      }
      consumed += 1; return frame
    }
  }
  private func describe() -> String { "queueDepth=\(frames.count)/\(capacity) outstanding=\(published-consumed) published=\(published) consumed=\(consumed) lastPTS=\(String(describing:latest)) times=\(frames.keys.sorted())" }
  public var diagnostic:String { lock.withLock { describe() } }
  public func close() { lock.withLock { closed = true; frames.removeAll() } }
  public var count:Int { lock.withLock { frames.count } }
}
