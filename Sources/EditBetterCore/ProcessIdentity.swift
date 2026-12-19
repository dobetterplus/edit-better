import Darwin
import Foundation

public enum ProcessIdentity {
  public static let appInstance = UUID()
  public static let host: String = {
    var bytes = UUID().uuid, timeout = timespec(tv_sec: 1, tv_nsec: 0)
    let result = withUnsafeMutableBytes(of: &bytes) {
      gethostuuid($0.baseAddress!.assumingMemoryBound(to: UInt8.self), &timeout)
    }
    return result == 0 ? UUID(uuid: bytes).uuidString : "host-id-unavailable"
  }()
  public static var bootTime: Date {
    var value = timeval(), size = MemoryLayout<timeval>.size
    guard sysctlbyname("kern.boottime", &value, &size, nil, 0) == 0 else {
      // If the sandbox refuses this query, keep a live PID conservatively rather
      // than silently stealing a possibly active document. Explicit takeover is
      // the remedy; the host verifies the real boot-time test.
      return .distantPast
    }
    return Date(timeIntervalSince1970: Double(value.tv_sec) + Double(value.tv_usec) / 1_000_000)
  }
}
