import Darwin
import Foundation

public struct ProjectBackup: Sendable {
  public let url: URL, date: Date, bytes: Int64, tag: String
  public var readable = true, issue: String?
}
public struct BackupClock: Sendable {
  public var lastBackup: Date
  public var savedSinceBackup = false
  public let interval: TimeInterval
  public init(now: Date = Date(), interval: TimeInterval = 900) { lastBackup = now; self.interval = interval }
  public mutating func saved() { savedSinceBackup = true }
  public func due(now: Date, dirty: Bool) -> Bool {
    (dirty || savedSinceBackup) && now.timeIntervalSince(lastBackup) >= interval
  }
  public mutating func backedUp(now: Date) { lastBackup = now; savedSinceBackup = false }
}
public enum SafeTrash {
  @discardableResult public static func item(_ url: URL) throws -> URL? {
    try MediaProtection.shared.withExclusion {
      try MediaProtection.shared.validate([url])
      var resulting: NSURL?
      try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
      return resulting as URL?
    }
  }
}
public enum ProjectBackups {
  private static func formatter() -> DateFormatter {
    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(secondsFromGMT: 0); f.dateFormat = "yyyy-MM-dd HH.mm.ss"
    return f
  }
  public static func folder(_ project: Project) throws -> URL {
    var name = project.name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
    name = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
    name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    while name.hasPrefix(".") { name.removeFirst() }
    if name.isEmpty { name = "Project" }
    name = String(name.prefix(100))
    // APFS limits a component to 255 UTF-8 bytes. Only names which cannot fit
    // with the mandatory nine-byte UUID suffix are shortened.
    while name.utf8.count > 246 { name.removeLast() }
    return try LibraryLocator.shared.resolve("Backups/\(name)-\(project.id.uuidString.prefix(8))")
  }
  private static let tagKey = "com.dobetter.editbetter.backup-tag"
  private static func setTag(_ tag: String, at url: URL) throws {
    let data = Data(tag.utf8)
    let result = data.withUnsafeBytes { setxattr(url.path, tagKey, $0.baseAddress, $0.count, 0, 0) }
    guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
  }
  private static func tag(at url: URL) -> String {
    let count = getxattr(url.path, tagKey, nil, 0, 0, 0)
    guard count > 0 else { return "timed" }
    var data = Data(count: count)
    let result = data.withUnsafeMutableBytes { getxattr(url.path, tagKey, $0.baseAddress, count, 0, 0) }
    return result >= 0 ? String(decoding: data, as: UTF8.self) : "timed"
  }
  public static func size(_ url: URL) throws -> Int64 {
    let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey])
    if values.isSymbolicLink == true { return Int64(values.fileSize ?? 0) }
    if values.isDirectory != true { return Int64(values.fileSize ?? 0) }
    return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
      .reduce(0) { try $0 + size($1) }
  }
  /// Search by UUID too: renaming a project does not hide its older backups.
  public static func list(_ project: Project) throws -> [ProjectBackup] {
    let root = try LibraryLocator.shared.resolve("Backups")
    guard FileManager.default.fileExists(atPath: root.path) else { return [] }
    let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
      .filter { $0.lastPathComponent.hasSuffix("-" + project.id.uuidString.prefix(8)) }
    var result: [ProjectBackup] = []
    for folder in folders {
      for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
      where file.pathExtension == "editbetter-backup" {
        let date = formatter().date(from: file.deletingPathExtension().lastPathComponent)
          ?? (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
        do {
          let stored = try ProjectStore.decode(Data(contentsOf: file.appendingPathComponent("project.json")))
          guard stored.id == project.id else { continue }
          result.append(try ProjectBackup(url: file, date: date, bytes: size(file), tag: tag(at: file)))
        } catch {
          result.append(ProjectBackup(url: file, date: date, bytes: (try? size(file)) ?? 0,
            tag: "unreadable", readable: false, issue: String(describing: error)))
        }
      }
    }
    return result.sorted { $0.date > $1.date }
  }
  @discardableResult public static func write(_ project: Project, source: URL?, tag: String,
    now: Date = Date(), exactDiskBytes: Bool = false, bookmarks: [UUID: Data] = [:]) throws -> URL {
    let ticket = try LibraryAvailability.shared.ticket()
    let bytes = try exactDiskBytes && source != nil
      ? Data(contentsOf: source!.appendingPathComponent("project.json")) : ProjectStore.encoded(project)
    let all = try list(project).filter(\.readable)
    let digest = sha256(bytes)
    if let identical = all.first(where: {
      (try? sha256(Data(contentsOf: $0.url.appendingPathComponent("project.json")))) == digest
    }) {
      // No duplicate JSON snapshots. A required safety point can re-tag an existing
      // identical snapshot; it still contains every byte being protected.
      if tag != "timed" { try setTag(tag, at: identical.url) }
      return identical.url
    }
    let root = try folder(project)
    return try LibraryAvailability.shared.install(ticket) {
      let protection = MediaProtection.shared.pin(project.assets.map { URL(fileURLWithPath: $0.path) })
      defer { protection.release() }
      try MediaProtection.shared.validate([root])
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      var date = now
      var target = root.appendingPathComponent(formatter().string(from: date) + ".editbetter-backup")
      while FileManager.default.fileExists(atPath: target.path) {
        date = date.addingTimeInterval(1)
        target = root.appendingPathComponent(formatter().string(from: date) + ".editbetter-backup")
      }
      let stage = root.appendingPathComponent(".backup-stage-\(UUID())")
      try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
      defer { FileReplacementTransaction.cleanup(stage) }
      let fresh = stage.appendingPathComponent("snapshot")
      if let source { try ProjectStore.copyDurable(from: source, to: fresh) }
      else { try ProjectStore.save(project, to: fresh) }
      try bytes.write(to: fresh.appendingPathComponent("project.json"), options: .atomic)
      try ProjectStore.installBookmarks(bookmarks, in: fresh)
      try setTag(tag, at: fresh)
      try FileReplacementTransaction.install([(fresh, target)], stage: stage, replace: false)
      return target
    }
  }
  public static func expired(_ project: Project, now: Date = Date()) throws -> [ProjectBackup] {
    try list(project).filter(\.readable).enumerated().compactMap { i, b in
      i >= 20 && now.timeIntervalSince(b.date) > 3 * 86400 ? b : nil
    }
  }
  @discardableResult public static func prune(_ project: Project, now: Date = Date()) throws -> String? {
    let originals: [URL]
    do { originals = try LibraryMigration.inventory(LibraryMigration.knownPackagesStrict()) }
    catch { let reason = "Backup retention skipped: \(error)"; print(reason); return reason }
    let lease = MediaProtection.shared.pin(originals); defer { lease.release() }
    for backup in try expired(project, now: now) { try SafeTrash.item(backup.url) }
    return nil
  }
  /// Replace only durable files. In particular, project.coordination never moves.
  public static func restore(_ backup: URL, current: Project, package: URL, bookmarks: [UUID: Data] = [:]) throws {
    let bytes = try Data(contentsOf: backup.appendingPathComponent("project.json"))
    let restored = try ProjectStore.decode(bytes)
    guard restored.id == current.id else { throw EditError.invalid("Backup belongs to another project") }
    _ = try write(current, source: package, tag: "before restore", bookmarks: bookmarks)
    try ProjectStore.installDurable(from: backup, to: package)
  }
}
