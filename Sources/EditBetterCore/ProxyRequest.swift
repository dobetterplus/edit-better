import Foundation

public struct ProxyRequestKey: Hashable, Sendable {
  public let source: String, revision: String, size: ProxySize, library: UUID?
  public init(_ asset: Asset, size: ProxySize, library: UUID? = LibraryLocator.shared.libraryID) {
    source = ProxyPolicy.key(asset)
    revision =
      "\(asset.identity.fileSize)/\(asset.identity.modificationDate.timeIntervalSinceReferenceDate)/\(asset.identity.duration)"
    self.size = size
    self.library = library
  }
  public func accepts(_ asset: Asset, size: ProxySize, library: UUID?) -> Bool {
    self == ProxyRequestKey(asset, size: size, library: library)
  }
}
public enum ProxyStorage {
  public static func revisionKey(_ asset: Asset) -> String {
    let raw =
      "\(ProxyPolicy.key(asset))/\(asset.identity.fileSize)/\(asset.identity.modificationDate.timeIntervalSinceReferenceDate)/\(asset.identity.duration)"
    var hash: UInt64 = 14_695_981_039_346_656_037
    for byte in raw.utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
    return String(format: "%016llx", hash)
  }
  public static func mayGenerate(_ asset: Asset) -> Bool {
    asset.alpha == nil && asset.status == .online && asset.proxyCancelled != true && asset.proxyFailure == nil
  }
  public static func transient(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    if let library = error as? LibraryError {
      switch library {
      case .unavailable, .changed, .lowSpace: return true
      default: return false
      }
    }
    let e = error as NSError
    if e.domain == NSPOSIXErrorDomain && [ENOSPC, EIO, ENOENT, ENODEV].contains(Int32(e.code)) {
      return true
    }
    return (e.userInfo[NSUnderlyingErrorKey] as? NSError).map(transient) ?? false
  }
  public static func destination(_ asset: Asset, size: ProxySize, estimated: Int64) throws -> (
    URL, LibraryTicket
  ) {
    let ticket = try LibraryAvailability.shared.ticket()
    let url = try LibraryLocator.shared.proxy(source: revisionKey(asset), size: size)
    guard let root = LibraryLocator.shared.location else { throw LibraryError.unavailable }
    let values = try root.resourceValues(forKeys: [
      .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
    ])
    let free =
      values.volumeAvailableCapacityForImportantUsage ?? values.volumeAvailableCapacity.map(
        Int64.init) ?? 0
    guard estimated <= Int64.max / 2 && free >= estimated * 2 else { throw LibraryError.lowSpace }
    return (url, ticket)
  }
  public static func libraryReference(_ old: ProxyReference, at url: URL) -> ProxyReference {
    var ref = old
    ref.libraryId = LibraryLocator.shared.libraryID
    if let root = LibraryLocator.shared.location {
      ref.libraryRelativePath = String(url.path.dropFirst(root.path.count + 1))
      ref.path = ""
    }
    return ref
  }
  public static func adoptOffMain(_ old: ProxyReference, asset: Asset) async throws
    -> ProxyReference
  {
    try await Task.detached(priority: .utility) { try adopt(old, asset: asset) }.value
  }
  public static func adopt(_ old: ProxyReference, asset: Asset) throws -> ProxyReference {
    guard ProxyPolicy.valid(old, asset: asset), let oldURL = old.resolvedURL else {
      throw LibraryError.unsafe("Proxy identity does not match original")
    }
    let ticket = try LibraryAvailability.shared.ticket()
    let final = try LibraryLocator.shared.proxy(source: revisionKey(asset), size: old.size)
    if old.libraryId == ticket.id { return old }
    let temp = final.deletingLastPathComponent().appendingPathComponent(".\(UUID()).mov")
    defer { try? FileManager.default.removeItem(at: temp) }
    try LibraryAvailability.shared.install(ticket) {
      try FileManager.default.createDirectory(
        at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
    }
    try FileManager.default.copyItem(at: oldURL, to: temp)
    let ref = try LibraryAvailability.shared.install(ticket) { libraryReference(old, at: final) }
    guard (try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(old.bytes) else {
      throw LibraryError.unsafe("Proxy copy changed size")
    }
    try LibraryAvailability.shared.install(ticket) {
      try MediaProtection.shared.withExclusion {
        try MediaProtection.shared.validate([final])
        guard rename(temp.path, final.path) == 0 else {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
      }
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      try encoder.encode(ref).write(to: final.appendingPathExtension("json"), options: .atomic)
    }
    // Legacy copies are removed only by migration AFTER project references save.
    return ref
  }
}

/// The 1 Hz volume monitor consumes a scheduled retry, never polls every asset.
public struct ProxyRetryBackoff: Sendable {
  public private(set) var deadline: Double?, delay: Double = 5
  public init() {}
  public mutating func failed(at now: Double) {
    deadline = now + delay
    delay = min(300, delay * 2)
  }
  public mutating func gateChanged() {
    deadline = nil
    delay = 5
  }
  public mutating func takeDue(at now: Double) -> Bool {
    guard let deadline, now >= deadline else { return false }
    self.deadline = nil
    return true
  }
}
public enum LibraryViewingPolicy {
  public static func effective(_ preference: ViewerMedia, connected: Bool) -> ViewerMedia {
    connected ? preference : .original
  }
}
