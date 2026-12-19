import Foundation

/// Opt-in wall-time instrumentation. Disabled during normal playback.
public final class RenderMetrics: @unchecked Sendable {
  public static let shared = RenderMetrics()
  private let lock = NSLock()
  private var enabled = false, values: [Double] = []
  private init() {}
  public func begin() {
    lock.withLock {
      values = []
      enabled = true
    }
  }
  public func end() -> [Double] {
    lock.withLock {
      enabled = false
      return values
    }
  }
  public var measuring: Bool { lock.withLock { enabled } }
  public func record(_ duration: Duration) {
    lock.withLock {
      if enabled {
        values.append(
          Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds)
            / 1e15)
      }
    }
  }
}
