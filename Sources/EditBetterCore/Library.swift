import Foundation

public enum LibraryLocation: Codable, Equatable, Sendable {
  case libraryRelative(String)
  case external(bookmark: String)
}
public struct LibraryManifest: Codable, Equatable, Sendable {
  public var id: UUID, created: Date, formatRevision = 1
  public var recent: [LibraryLocation] = []
  public var exportFolder: LibraryLocation = .libraryRelative("Exports")
  public init(id: UUID = UUID(), created: Date = Date()) {
    self.id = id
    self.created = created
  }
}
public struct LibraryTicket: Sendable, Equatable { public let generation: UInt64, id: UUID }
public enum LibraryError: Error, CustomStringConvertible {
  case unavailable, changed, lowSpace
  case invalidName(String)
  case exists(String)
  case unsafe(String)
  public var description: String {
    switch self {
    case .unavailable: return "Your library drive isn't connected"
    case .changed: return "Library location changed; unfinished work discarded"
    case .lowSpace: return "Quick-play copies paused: library drive low on space"
    case .invalidName(let why): return why
    case .exists(let name): return "A project named '\(name)' already exists"
    case .unsafe(let why): return why
    }
  }
}
/// One exclusion protects generation checks and filesystem result installation.
public final class LibraryAvailability: @unchecked Sendable {
  public static let shared = LibraryAvailability()
  fileprivate let lock = NSRecursiveLock()
  private var root: URL?, id: UUID?, revision: UInt64 = 0, lastConnected = false
  public init() {}
  public var generation: UInt64 { lock.withLock { revision } }
  public var location: URL? { lock.withLock { root } }
  public func select(_ url: URL?, id: UUID?) {
    lock.withLock {
      revision &+= 1
      root = url
      self.id = id
      lastConnected = connected()
    }
  }
  private func connected() -> Bool {
    guard let root, let id,
      let data = try? Data(contentsOf: root.appendingPathComponent("library.json")),
      let manifest = try? JSONDecoder().decode(LibraryManifest.self, from: data)
    else { return false }
    return manifest.id == id
  }
  public var available: Bool { lock.withLock { lastConnected } }
  public func recheck() -> Bool {
    lock.withLock {
      let state = connected()
      if state != lastConnected {
        revision &+= 1
        lastConnected = state
      }
      return state
    }
  }
  public func ticket() throws -> LibraryTicket {
    try lock.withLock {
      guard lastConnected, let id else { throw LibraryError.unavailable }
      return LibraryTicket(generation: revision, id: id)
    }
  }
  public func validate(_ ticket: LibraryTicket) throws {
    try lock.withLock {
      guard lastConnected else { throw LibraryError.unavailable }
      guard ticket.generation == revision, ticket.id == id else { throw LibraryError.changed }
    }
  }
  public func install<T>(_ ticket: LibraryTicket, _ body: () throws -> T) throws -> T {
    try lock.withLock {
      try validate(ticket)
      return try body()
    }
  }
}
public final class LibraryLocator: @unchecked Sendable {
  public static let shared = LibraryLocator()
  private let lock = LibraryAvailability.shared.lock
  private var root: URL?, manifest: LibraryManifest?
  public init() {}
  public var location: URL? { lock.withLock { root } }
  public var libraryID: UUID? { lock.withLock { manifest?.id } }
  public static func create(at root: URL) throws -> LibraryManifest {
    let file = root.appendingPathComponent("library.json")
    if FileManager.default.fileExists(atPath: file.path) {
      return try JSONDecoder().decode(LibraryManifest.self, from: Data(contentsOf: file))
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for name in ["Projects", "Proxies", "Caches", "Exports", "Media", "Bookmarks", "Backups"] {
      try FileManager.default.createDirectory(
        at: root.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    let manifest = LibraryManifest()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let bytes = try encoder.encode(manifest)
    guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
      throw LibraryError.unsafe("Cannot create library")
    }
    try bytes.write(to: file, options: .atomic)
    return manifest
  }
  public func choose(_ url: URL?) throws {
    try lock.withLock {
      guard let url else {
        root = nil
        manifest = nil
        LibraryAvailability.shared.select(nil, id: nil)
        return
      }
      let next = try JSONDecoder().decode(
        LibraryManifest.self, from: Data(contentsOf: url.appendingPathComponent("library.json")))
      guard next.formatRevision == 1 else {
        throw LibraryError.unsafe("Unsupported library format")
      }
      root = url.standardizedFileURL
      manifest = next
      LibraryAvailability.shared.select(root, id: next.id)
    }
  }
  public func rememberUnavailable(_ url: URL, manifest: LibraryManifest) {
    lock.withLock {
      root = url
      self.manifest = manifest
      LibraryAvailability.shared.select(url, id: manifest.id)
    }
  }
  public var metadata: LibraryManifest? { lock.withLock { manifest } }
  public func resolve(_ relative: String) throws -> URL {
    try lock.withLock {
      guard let root, LibraryAvailability.shared.available else { throw LibraryError.unavailable }
      guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else {
        throw LibraryError.unsafe("Library path escapes its root")
      }
      let url = root.appendingPathComponent(relative).standardizedFileURL
      guard Self.contains(url, in: root) else {
        throw LibraryError.unsafe("Library path resolves outside its root")
      }
      return url
    }
  }
  public static func canonicalPath(_ url: URL) -> String {
    url.resolvingSymlinksInPath().standardizedFileURL.path
  }
  public static func sameLocation(_ first: URL, _ second: URL) -> Bool {
    canonicalPath(first) == canonicalPath(second)
  }
  public static func contains(_ url: URL, in root: URL) -> Bool {
    let a = url.resolvingSymlinksInPath().standardizedFileURL.path
    let b = root.resolvingSymlinksInPath().standardizedFileURL.path
    return a == b || a.hasPrefix(b + "/")
  }
  public func tagged(_ url: URL) throws -> LibraryLocation {
    guard let root else { throw LibraryError.unavailable }
    if Self.contains(url, in: root) {
      let base = root.resolvingSymlinksInPath().standardizedFileURL.path
      let path = url.resolvingSymlinksInPath().standardizedFileURL.path
      return .libraryRelative(path == base ? "" : String(path.dropFirst(base.count + 1)))
    }
    let bookmark = try url.bookmarkData(
      options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
    return .external(bookmark: bookmark.base64EncodedString())
  }
  public func resolve(_ location: LibraryLocation) throws -> URL {
    switch location {
    case .libraryRelative(let path): return try resolve(path)
    case .external(let encoded):
      guard let data = Data(base64Encoded: encoded) else {
        throw LibraryError.unsafe("Invalid external bookmark")
      }
      var stale = false
      return try URL(
        resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting],
        relativeTo: nil, bookmarkDataIsStale: &stale)
    }
  }

  public func cache(project: UUID) -> URL? { try? resolve("Caches/" + project.uuidString) }
  public func proxy(source: String, size: ProxySize) throws -> URL {
    try resolve("Proxies/\(source)/\(size.rawValue).mov")
  }
  public func update(_ change: (inout LibraryManifest) throws -> Void) throws {
    try lock.withLock {
      guard var next = manifest, let root else { throw LibraryError.unavailable }
      let ticket = try LibraryAvailability.shared.ticket()
      try change(&next)
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      let data = try encoder.encode(next)
      try LibraryAvailability.shared.install(ticket) {
        try data.write(to: root.appendingPathComponent("library.json"), options: .atomic)
      }
      manifest = next
    }
  }
  public func addRecent(_ url: URL) throws {
    try lock.withLock {
      let entry = try tagged(url)
      try update {
        $0.recent.removeAll { $0 == entry }
        $0.recent.insert(entry, at: 0)
        $0.recent = Array($0.recent.prefix(10))
      }
    }
  }
  public func removeRecent(_ entry: LibraryLocation) throws { try update { $0.recent.removeAll { $0 == entry } } }
  public var recents: [LibraryLocation] { lock.withLock { manifest?.recent ?? [] } }
  public func exportDirectory() -> URL? {
    lock.withLock { manifest.flatMap { try? resolve($0.exportFolder) } }
  }
  public func rememberExport(_ url: URL) throws {
    try lock.withLock {
      let entry = try tagged(url)
      try update { $0.exportFolder = entry }
    }
  }
}
public enum LibraryProjects {
  public static func derivedName(_ base: String, suffix: String) -> String {
    var prefix = base
    while !prefix.isEmpty && (prefix.count + suffix.count > 100 || (prefix + suffix).utf8.count > 244) { prefix.removeLast() }
    return prefix + suffix
  }
  public static func name(_ raw: String) throws -> String {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, value.count <= 100, value.utf8.count <= 255, !value.hasPrefix("."),
      !value.contains("/"), !value.contains(":"),
      !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    else {
      throw LibraryError.invalidName(
        "Use 1–100 characters (255 UTF-8 bytes); no /, :, leading dot or control characters")
    }
    return value
  }
  public static func destination(_ raw: String) throws -> URL {
    let root = try LibraryLocator.shared.resolve("Projects")
    let url = root.appendingPathComponent(try name(raw) + ".editbetter")
    guard LibraryLocator.contains(url, in: root) else {
      throw LibraryError.unsafe("Project destination leaves Library/Projects")
    }
    return url
  }
  public static func create(_ project: Project) throws -> URL {
    let url = try destination(project.name)
    let ticket = try LibraryAvailability.shared.ticket()
    return try LibraryAvailability.shared.install(ticket) {
      // POSIX mkdir is exclusive; an existing package is never an editable target.
      guard mkdir(url.path, 0o755) == 0 else {
        if errno == EEXIST { throw LibraryError.exists(project.name) }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      do {
        try ProjectStore.save(project, to: url)
        return url
      } catch {
        try? FileManager.default.removeItem(at: url)
        throw error
      }
    }
  }
  public static func collisionName(_ name: String) -> String {
    for n in 2...10000 {
      let suffix = " \(n)"
      let candidate = derivedName(name, suffix: suffix)
      if let url = try? destination(candidate), !FileManager.default.fileExists(atPath: url.path) {
        return candidate
      }
    }
    return name + " " + UUID().uuidString.prefix(8)
  }
}
public struct ReplacementRequests: Sendable {
  public private(set) var generation: UInt64 = 0
  public private(set) var pending: Bool = false
  public init() {}
  public mutating func begin() -> UInt64 {
    generation &+= 1
    pending = true
    return generation
  }
  public func accepts(_ request: UInt64) -> Bool { pending && request == generation }
  public mutating func finish(_ request: UInt64) { if accepts(request) { pending = false } }
  public mutating func cancel() {
    generation &+= 1
    pending = false
  }
}
