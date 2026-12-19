import CryptoKit
import Darwin
import Foundation

public enum DocumentSafetyError: Error, CustomStringConvertible {
  case outsideChange, sourceUnavailable, readOnly, ownershipLost
  public var description: String {
    switch self {
    case .outsideChange: return "Project changed outside Edit Better; autosave suspended"
    case .sourceUnavailable: return "Project drive isn't connected · autosave paused"
    case .readOnly: return "Project is read-only. Take over or save a copy."
    case .ownershipLost: return "Another instance took over this project. Save a copy."
    }
  }
}
public enum OutsideChangeChoice: CaseIterable, Sendable { case keepMine, loadTheirs, saveCopy }
public struct ProjectDiskIdentity: Equatable, Sendable {
  public let size: Int64, modifiedSeconds: Int64, modifiedNanos: Int64, digest: String
  public static func read(_ package: URL) throws -> Self {
    let file = package.appendingPathComponent("project.json")
    let before = try SourceFileStamp.read(file)
    let bytes = try Data(contentsOf: file)
    let after = try SourceFileStamp.read(file)
    guard before == after else { throw DocumentSafetyError.outsideChange }
    return Self(size: after.size, modifiedSeconds: after.modifiedSeconds,
      modifiedNanos: after.modifiedNanos, digest: sha256(bytes))
  }
}
public func sha256(_ data: Data) -> String {
  SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// Stable sidecar inodes are essential: locking a file which is atomically replaced
/// would let a second process lock the new inode while the first still owns the old.
public enum StableFileLock {
  public static func withLock<T>(_ url: URL, _ body: () throws -> T) throws -> T {
    try MediaProtection.shared.validate([url])
    let fd = Darwin.open(url.path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW, 0o600)
    var descriptor = fd >= 0 ? fd : (errno == EEXIST ? Darwin.open(url.path, O_RDWR | O_NOFOLLOW) : -1)
    // flock can coordinate a read-only fd. This permits a Save a copy reader
    // on a read-only volume with an existing stable coordination file; ownership
    // writers still fail when they cannot update project.lock.
    if descriptor < 0, errno == EACCES || errno == EPERM {
      descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
    }
    guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { Darwin.close(descriptor) }
    guard flock(descriptor, LOCK_EX) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { flock(descriptor, LOCK_UN) }
    return try body()
  }
}
public struct ProjectLockRecord: Codable, Sendable {
  public var pid: Int32, host: String, started: Date, appInstance: UUID, refreshed: Date
}
public final class ProjectDocumentSession: @unchecked Sendable {
  public let package: URL, appInstance: UUID
  public private(set) var readOnly = false, outsideChanged = false, sourceUnavailable = false
  public private(set) var sourceFailure: String?
  public private(set) var identity: ProjectDiskIdentity?
  private let local = NSRecursiveLock()
  private let now: @Sendable () -> Date
  private let pidAlive: @Sendable (Int32) -> Bool
  private let bootTime: @Sendable () -> Date
  private let host: String
  public init(package: URL, appInstance: UUID = ProcessIdentity.appInstance, now: @escaping @Sendable () -> Date = { Date() },
    bootTime: @escaping @Sendable () -> Date = { ProcessIdentity.bootTime }, host: String = ProcessIdentity.host,
    pidAlive: @escaping @Sendable (Int32) -> Bool = { kill($0, 0) == 0 || errno == EPERM }) {
    self.package = package.resolvingSymlinksInPath().standardizedFileURL
    self.appInstance = appInstance; self.now = now; self.pidAlive = pidAlive; self.bootTime = bootTime; self.host = host
  }
  private var lockFile: URL { package.appendingPathComponent("project.lock") }
  private var coordination: URL { package.appendingPathComponent("project.coordination") }
  private func record() throws -> ProjectLockRecord? {
    guard FileManager.default.fileExists(atPath: lockFile.path) else { return nil }
    return try JSONDecoder().decode(ProjectLockRecord.self, from: Data(contentsOf: lockFile))
  }
  private func writeRecord(replacingCorrupt: Bool = false) throws {
    try MediaProtection.shared.validate([lockFile])
    let prior = replacingCorrupt ? nil : try record()
    let record = ProjectLockRecord(pid: getpid(), host: host,
      started: prior?.appInstance == appInstance ? prior!.started : now(),
      appInstance: appInstance, refreshed: now())
    try JSONEncoder().encode(record).write(to: lockFile, options: .atomic)
  }
  public func acquire(takeOver: Bool = false) throws {
    try local.withLock {
      do {
        try StableFileLock.withLock(coordination) {
          let prior: ProjectLockRecord?
          do { prior = try record() }
          catch {
            guard takeOver else { throw error }
            try writeRecord(replacingCorrupt: true); readOnly = false
            return
          }
          if let prior, prior.appInstance != appInstance, !takeOver {
            let sameHost = host != "host-id-unavailable" && prior.host == host
            // A local live pid keeps ownership through modal tracking and sleep.
            // Remote pid liveness cannot be checked here; its lease uses timeout.
            let live = sameHost ? (pidAlive(prior.pid) && prior.started >= bootTime()) : now().timeIntervalSince(prior.refreshed) < 120
            if live { readOnly = true; return }
          }
          try writeRecord(); readOnly = false
        }
      } catch { readOnly = true; throw error }
      let current = try ProjectDiskIdentity.read(package)
      if identity == nil { identity = current }
      outsideChanged = current != identity
      sourceUnavailable = false; sourceFailure = nil
    }
  }
  private func requireOwner() throws {
    guard !readOnly else { throw DocumentSafetyError.readOnly }
    guard try record()?.appInstance == appInstance else {
      readOnly = true
      throw DocumentSafetyError.ownershipLost
    }
  }
  public func detectOutsideChange() -> Bool {
    local.withLock {
      if let root = LibraryLocator.shared.location, LibraryLocator.contains(package, in: root), !LibraryAvailability.shared.available {
        sourceUnavailable = true; sourceFailure = "Library unavailable: \(root.path)"; outsideChanged = false
        return false
      }
      do {
        let current = try ProjectDiskIdentity.read(package)
        sourceUnavailable = false; sourceFailure = nil; outsideChanged = current != identity
      } catch DocumentSafetyError.outsideChange {
        sourceUnavailable = false; sourceFailure = nil; outsideChanged = true
      } catch {
        sourceUnavailable = true; sourceFailure = "\(package.path): \(error)"; outsideChanged = false
      }
      return outsideChanged
    }
  }
  /// The flock covers verification AND the operation. The hook is used by the
  /// two-process proof to pause after verification without opening a race window.
  public func protectedWrite<T>(allowOutside: Bool = false, sourceOnly: Bool = false,
    expectedBytes: Data? = nil,
    afterVerification: () throws -> Void = {}, _ body: () throws -> T) throws -> T {
    try local.withLock {
      _ = detectOutsideChange()
      guard !sourceUnavailable else { throw DocumentSafetyError.sourceUnavailable }
      guard !readOnly else { throw DocumentSafetyError.readOnly }
      return try StableFileLock.withLock(coordination) {
        try requireOwner()
        let changed = detectOutsideChange()
        guard !sourceUnavailable else { throw DocumentSafetyError.sourceUnavailable }
        if changed && !allowOutside { throw DocumentSafetyError.outsideChange }
        try afterVerification()
        let result = try body()
        if !sourceOnly {
          let written = try ProjectDiskIdentity.read(package)
          if let expectedBytes, written.digest != sha256(expectedBytes) {
            outsideChanged = true
            throw DocumentSafetyError.outsideChange
          }
          identity = written; outsideChanged = false
        }
        return result
      }
    }
  }
  public func refresh() throws {
    try local.withLock {
      _ = detectOutsideChange()
      guard !sourceUnavailable else { throw DocumentSafetyError.sourceUnavailable }
      guard !readOnly else { throw DocumentSafetyError.readOnly }
      try StableFileLock.withLock(coordination) { try requireOwner(); try writeRecord() }
    }
  }
  public func acceptLoadedIdentity(_ loaded: ProjectDiskIdentity) throws {
    try protectedWrite(allowOutside: true) {
      guard try ProjectDiskIdentity.read(package) == loaded else { throw DocumentSafetyError.outsideChange }
    }
  }
  /// Shared decision service used by the sheet and headless proof. Loading is
  /// returned to the caller so its normal configure path clears Undo history.
  public func resolve(_ choice: OutsideChangeChoice, mine: Project, copyTo: URL? = nil, bookmarks: [UUID: Data] = [:]) throws -> Project? {
    switch choice {
    case .keepMine:
      try protectedWrite(allowOutside: true, expectedBytes: ProjectStore.encoded(mine)) { try ProjectStore.save(mine, to: package, bookmarks: bookmarks) }
      return nil
    case .loadTheirs:
      let disk = try ProjectDiskIdentity.read(package)
      let loaded = try ProjectStore.decode(Data(contentsOf: package.appendingPathComponent("project.json")))
      try acceptLoadedIdentity(disk)
      return loaded
    case .saveCopy:
      guard let copyTo else { throw EditError.invalid("A copy destination is required") }
      var copy = mine; copy.id = UUID(); copy.name = LibraryProjects.derivedName(mine.name, suffix: " copy")
      func installReferenced() {
        LUTStore.registerSourcePackage(package)
        for digest in LUTUsage.digests(items: copy.root.items, looks: copy.looks) {
          if (try? LUTStore.resolveAndInstall(digest: digest, into: copyTo)) != true {
            print("Save a Copy: Custom LUT \(digest) unavailable; reference retained")
          }
        }
      }
      _ = detectOutsideChange()
      if sourceUnavailable {
        try ProjectStore.saveAs(copy, from: nil, to: copyTo, bookmarks: bookmarks)
        installReferenced()
        return copy
      }
      let copyBody = {
        let before = try ProjectDiskIdentity.read(self.package)
        try ProjectStore.saveAs(copy, from: self.package, to: copyTo, bookmarks: bookmarks)
        guard try ProjectDiskIdentity.read(self.package) == before else { throw DocumentSafetyError.outsideChange }
      }
      if readOnly, !FileManager.default.fileExists(atPath: coordination.path) {
        // No coordination inode can be created on a read-only volume. Read-only
        // copying uses before/after source identity checks and never writes it.
        try copyBody()
      } else { try StableFileLock.withLock(coordination, copyBody) }
      installReferenced()
      return copy
    }
  }
  public func close() throws {
    if readOnly { return }
    _ = detectOutsideChange()
    if sourceUnavailable { return }
    try local.withLock {
      try StableFileLock.withLock(coordination) {
        // A displaced owner must not remove the successor's lock.
        guard try record()?.appInstance == appInstance else { readOnly = true; return }
        try MediaProtection.shared.validate([lockFile])
        try FileManager.default.removeItem(at: lockFile)
      }
    }
  }
}

/// Watches in-place writes as well as atomic replacement/deletion/recreation.
/// All state is confined to one queue; directory notifications re-arm the file fd.
public final class ProjectFileWatcher: @unchecked Sendable {
  private let queue = DispatchQueue(label: "EditBetter.project-watch")
  private var fileSource: DispatchSourceFileSystemObject?, directorySource: DispatchSourceFileSystemObject?
  private var pending: DispatchWorkItem?, retry: DispatchWorkItem?
  private var stopped = false
  private let package: URL, changed: @Sendable () -> Void
  public init(package: URL, changed: @escaping @Sendable () -> Void) {
    self.package = package; self.changed = changed
    queue.sync { arm() }
  }
  private func source(_ url: URL, handler: @escaping @Sendable () -> Void) -> DispatchSourceFileSystemObject? {
    let fd = Darwin.open(url.path, O_EVTONLY)
    guard fd >= 0 else { return nil }
    let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
      eventMask: [.write, .extend, .delete, .rename], queue: queue)
    source.setEventHandler(handler: handler)
    source.setCancelHandler { Darwin.close(fd) }
    source.resume()
    return source
  }
  private func armFile() {
    fileSource?.cancel()
    fileSource = source(package.appendingPathComponent("project.json")) { [weak self] in self?.event() }
  }
  private func arm() {
    guard !stopped else { return }
    armFile()
    directorySource = source(package) { [weak self] in self?.directoryEvent() }
    if directorySource == nil { retryDirectory() }
  }
  private func directoryEvent() {
    guard !stopped else { return }
    let flags = directorySource?.data ?? []
    if !flags.intersection([.delete, .rename]).isEmpty {
      directorySource?.cancel(); directorySource = nil
      fileSource?.cancel(); fileSource = nil
      arm()
    } else { armFile() }
    event()
  }
  private func retryDirectory() {
    retry?.cancel()
    let item = DispatchWorkItem { [weak self] in
      guard let self, !self.stopped else { return }
      self.arm()
      if self.directorySource != nil { self.event() }
    }
    retry = item
    queue.asyncAfter(deadline: .now() + .milliseconds(200), execute: item)
  }
  private func event() {
    pending?.cancel()
    let item = DispatchWorkItem { [weak self] in self?.changed() }
    pending = item
    queue.asyncAfter(deadline: .now() + .milliseconds(500), execute: item)
  }
  public func stop() { queue.sync { stopped = true; pending?.cancel(); retry?.cancel(); fileSource?.cancel(); directorySource?.cancel(); fileSource = nil; directorySource = nil } }
  deinit { pending?.cancel(); retry?.cancel(); fileSource?.cancel(); directorySource?.cancel() }
}
