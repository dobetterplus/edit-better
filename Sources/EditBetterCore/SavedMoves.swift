import Darwin
import Foundation

// WO-05 STEP 0 (SM-01, SM-02, hook M9). Complete in step 0, frozen after.

/// SM-02 static values, stored units, raw. JSON keys are the MotionPath names.
public struct SavedMoveValues: Codable, Equatable, Sendable {
  public var positionX: Double, positionY: Double, scaleX: Double, scaleY: Double, rotation: Double
  private enum CodingKeys: String, CodingKey {
    case positionX = "position.x", positionY = "position.y", scaleX = "scale.x", scaleY = "scale.y", rotation
  }
  public init(positionX: Double = 0, positionY: Double = 0, scaleX: Double = 1, scaleY: Double = 1, rotation: Double = 0) {
    self.positionX = positionX; self.positionY = positionY; self.scaleX = scaleX; self.scaleY = scaleY; self.rotation = rotation
  }
  /// The value for one of `SavedMove.paths`; other paths read their Transform default.
  public subscript(path: MotionPath) -> Double {
    switch path {
    case .positionX: return positionX
    case .positionY: return positionY
    case .scaleX: return scaleX
    case .scaleY: return scaleY
    case .rotation: return rotation
    default: return path.get(Transform())
    }
  }
}
/// SM-02. App-wide (D11): position, scale, rotation (static values and tracks) plus the focus point;
/// not crop, not opacity. Track key times are exact and RELATIVE to the donor's visible content start.
public struct SavedMove: Codable, Equatable, Identifiable, Sendable {
  public static let paths: [MotionPath] = [.positionX, .positionY, .scaleX, .scaleY, .rotation]
  public var id: UUID
  public var name: String
  public var created: Date
  /// [W, H] of the donor project's canvas.
  public var donorCanvas: [Int]
  /// [pw, ph] of the donor's fitted picture.
  public var donorPicture: [Double]
  public var values: SavedMoveValues
  public var tracks: [KeyTrack]
  public var focus: FocusPoint?
  private enum CodingKeys: String, CodingKey {
    case id, name, created, donorCanvas, donorPicture, values = "static", tracks, focus
  }
  public init(id: UUID = UUID(), name: String, created: Date = Date(), donorCanvas: [Int], donorPicture: [Double],
    values: SavedMoveValues, tracks: [KeyTrack] = [], focus: FocusPoint? = nil)
  {
    self.id = id; self.name = name; self.created = created; self.donorCanvas = donorCanvas
    self.donorPicture = donorPicture; self.values = values; self.tracks = tracks; self.focus = focus
  }
}

public enum SavedMoveStoreError: Error, Equatable, CustomStringConvertible {
  case newerFormat(Int), duplicateName(String), noSuchMove(String), outsideFolder(String), writeFailed(String)
  /// Fix round 2 (WO05-I1-01): the moves file is there but can't be read right now (permissions,
  /// a disk error, a link to an unplugged drive). The reason is plain English.
  case unreadable(String)
  public var description: String {
    switch self {
    case .newerFormat(let v): return "Your saved moves were saved by a newer Edit Better (moves format \(v)), so this copy can't read or change them. The file was left untouched."
    case .unreadable(let reason): return "Your saved moves file couldn't be read (\(reason)). Saving, renaming, deleting and applying saved moves are paused until it can be read again. The file was left untouched."
    case .duplicateName(let name): return "A saved move named \(name) already exists"
    case .noSuchMove(let what): return "No saved move \(what)"
    case .outsideFolder(let path): return "Refused to write outside the Moves folder: \(path)"
    case .writeFailed(let message): return "Saving moves failed: \(message)"
    }
  }
}

/// SM-01. `~/Library/Application Support/Edit Better/Moves/moves.json`, `{"v": 1, "moves": [...]}`,
/// written by atomic replace (a temporary file in the same folder, flushed, then renamed); never
/// writes anywhere else. A file that was read but fails to parse is renamed
/// `moves.json.corrupt-<timestamp>` before anything new is written, and `lastNotice` says so.
/// Library actions are not project edits and are not undoable. `EDITBETTER_MOVES_FOLDER` overrides
/// the folder for isolated test runs.
///
/// Fix round 2 (WO05-I1-01, data loss): the library is empty ONLY when the file is confirmed missing
/// (nothing at its path, and the Moves folder is a real folder or not there at all). A file that is
/// there but can't be read (no permission, a disk error, a folder in its place, a link to an unplugged
/// drive) makes every read AND every change throw `.unreadable`: `load`, `move(id:)`, `move(named:)`,
/// `save`, `rename`, `delete`. The file is never renamed, replaced or written in that state, and the
/// next call simply tries again, so everything works the moment it can be read. Apply-saved must fetch
/// its move through `move(id:)` / `move(named:)` at apply time (never from a list kept earlier), so an
/// unreadable library refuses it with the same message.
public final class SavedMoveStore: @unchecked Sendable {
  public static let fileName = "moves.json"
  public static let format = 1
  public static var defaultFolder: URL {
    if let override = ProcessInfo.processInfo.environment["EDITBETTER_MOVES_FOLDER"], !override.isEmpty {
      return URL(fileURLWithPath: override, isDirectory: true)
    }
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
    return support.appendingPathComponent("Edit Better/Moves", isDirectory: true)
  }
  public static let shared = SavedMoveStore()
  public let folder: URL
  private let lock = NSLock()
  private var notice: String?
  /// Test hook (SM-C4): runs after the temporary file is complete and before the rename. Throwing
  /// simulates a kill mid-write: the old file stays intact and the temporary file stays behind.
  public var beforeReplace: ((URL) throws -> Void)?
  public init(folder: URL? = nil) { self.folder = folder ?? Self.defaultFolder }
  public var fileURL: URL { folder.appendingPathComponent(Self.fileName) }
  /// The last status-bar message (corrupt file kept aside), cleared when read.
  public func takeNotice() -> String? { lock.withLock { defer { notice = nil }; return notice } }

  private struct Envelope: Codable { var v: Int; var moves: [SavedMove] }
  /// D-18 (fix round 1): the format number alone, read before anything else.
  private struct Header: Decodable { var v: Int }

  public func load() throws -> [SavedMove] { try transaction(absent: { [] }) { try loadLocked() } }
  public func move(id: UUID) throws -> SavedMove? { try load().first { $0.id == id } }
  public func move(named name: String) throws -> SavedMove? {
    let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return try load().first { $0.name.lowercased() == wanted }
  }
  /// Saves a new move. A move with the same name (case-insensitive) is refused unless `replacing`.
  @discardableResult public func save(_ move: SavedMove, replacing: Bool = false) throws -> [SavedMove] {
    try transaction(absent: nil) {
      var moves = try loadLocked()
      if let existing = moves.firstIndex(where: { $0.name.lowercased() == move.name.lowercased() && $0.id != move.id }) {
        guard replacing else { throw SavedMoveStoreError.duplicateName(move.name) }
        moves.remove(at: existing)
      }
      if let same = moves.firstIndex(where: { $0.id == move.id }) { moves[same] = move } else { moves.append(move) }
      try writeLocked(moves)
      return moves
    }
  }
  @discardableResult public func rename(_ id: UUID, to name: String) throws -> [SavedMove] {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw SavedMoveStoreError.noSuchMove("with an empty name") }
    return try transaction(absent: { throw SavedMoveStoreError.noSuchMove(id.uuidString) }) {
      var moves = try loadLocked()
      guard let index = moves.firstIndex(where: { $0.id == id }) else { throw SavedMoveStoreError.noSuchMove(id.uuidString) }
      if moves.contains(where: { $0.id != id && $0.name.lowercased() == trimmed.lowercased() }) {
        throw SavedMoveStoreError.duplicateName(trimmed)
      }
      moves[index].name = trimmed
      try writeLocked(moves)
      return moves
    }
  }
  /// The caller asks for confirmation first (SM-01); this is not undoable.
  @discardableResult public func delete(_ id: UUID) throws -> [SavedMove] {
    try transaction(absent: { throw SavedMoveStoreError.noSuchMove(id.uuidString) }) {
      var moves = try loadLocked()
      guard let index = moves.firstIndex(where: { $0.id == id }) else { throw SavedMoveStoreError.noSuchMove(id.uuidString) }
      moves.remove(at: index)
      try writeLocked(moves)
      return moves
    }
  }

  private var canonicalFolder: URL { folder.resolvingSymlinksInPath().standardizedFileURL }
  /// WO05-I2-01 (foreman fix): the stable sidecar every reader and writer locks, in this copy of the
  /// app or any other: a hidden file inside the canonical Moves folder (SM-C5: nothing is written
  /// outside it), never moves.json itself (the rename replaces its inode). Same pattern as
  /// `ProxyPolicy.registryTransaction`.
  public static let coordinationName = ".moves.coordination"
  public var coordinationURL: URL { canonicalFolder.appendingPathComponent(Self.coordinationName) }
  /// Test hook (WO05-I2-01): runs right after the Moves folder was looked for (true = confirmed
  /// missing), before anything else, so a check can create the library in that window.
  public var afterFolderProbe: ((Bool) throws -> Void)?
  /// The whole read-modify-replace (including keeping a corrupt file aside) runs under the
  /// in-process lock AND the cross-process flock, so two writers can never both read [A] and
  /// replace each other's change; no body ever runs without the flock. A Moves folder confirmed
  /// missing (nothing there, every folder above it real) has nothing to protect: a save
  /// (`absent == nil`) creates it and then locks; anything else answers `absent` (an empty list,
  /// or no such move) without reading or writing. Anything else (a link to an unplugged drive,
  /// no permission): the lock is tried and, when the sidecar can't be made or locked, nothing is
  /// changed: the same plain refusal a load gives (unreadable / unavailable), else the lock's reason.
  private func transaction<T>(absent: (() throws -> T)?, _ body: () throws -> T) throws -> T {
    try lock.withLock {
      var info = stat()
      let missing = lstat(folder.path, &info) != 0 && errno == ENOENT
        && confirmedMissing(folder.appendingPathComponent(Self.fileName))
      try afterFolderProbe?(missing)
      if missing {
        if let absent { return try absent() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      }
      var entered = false
      do {
        return try StableFileLock.withLock(coordinationURL) { entered = true; return try body() }
      } catch {
        guard !entered else { throw error }
        let ns = error as NSError
        guard ns.domain == NSPOSIXErrorDomain else { throw error }
        _ = try readExisting(canonicalFolder.appendingPathComponent(Self.fileName))
        throw SavedMoveStoreError.unreadable(Self.plainReason(Int32(ns.code)))
      }
    }
  }
  private func loadLocked() throws -> [SavedMove] {
    let file = canonicalFolder.appendingPathComponent(Self.fileName)
    guard let data = try readExisting(file) else { return [] }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .deferredToDate
    // D-18: a newer Edit Better may store moves in a shape this copy can't decode. Its file is
    // refused by its format number alone and never renamed, rewritten or otherwise touched.
    if let header = try? decoder.decode(Header.self, from: data), header.v > Self.format {
      throw SavedMoveStoreError.newerFormat(header.v)
    }
    if let envelope = try? decoder.decode(Envelope.self, from: data), envelope.v == Self.format { return envelope.moves }
    // Unreadable: keep it aside (renamed inside the same folder) before anything new is written.
    let stamp: String = {
      let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
      return f.string(from: Date())
    }()
    var aside = canonicalFolder.appendingPathComponent("\(Self.fileName).corrupt-\(stamp)")
    var n = 1
    while FileManager.default.fileExists(atPath: aside.path) {
      n += 1; aside = canonicalFolder.appendingPathComponent("\(Self.fileName).corrupt-\(stamp)-\(n)")
    }
    guard Darwin.rename(file.path, aside.path) == 0 else {
      throw SavedMoveStoreError.writeFailed("could not set aside the unreadable moves file (errno \(errno))")
    }
    notice = "Your saved moves file could not be read; it was kept as \(aside.lastPathComponent) and a new list was started."
    return []
  }
  /// WO05-I1-01: the file's bytes; nil ONLY when it is confirmed missing. Anything else that stops
  /// the read throws `.unreadable` and leaves the file exactly as it is.
  private func readExisting(_ file: URL) throws -> Data? {
    let fd = Darwin.open(file.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
    if fd < 0 {
      let code = errno
      if code == ENOENT {
        if confirmedMissing(file) { return nil }
        throw SavedMoveStoreError.unreadable("it, or its Moves folder, points to a place that isn't available right now; is a drive unplugged?")
      }
      throw SavedMoveStoreError.unreadable(Self.plainReason(code))
    }
    defer { Darwin.close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw SavedMoveStoreError.unreadable(Self.plainReason(errno)) }
    guard (info.st_mode & S_IFMT) == S_IFREG else {
      throw SavedMoveStoreError.unreadable((info.st_mode & S_IFMT) == S_IFDIR
        ? "there is a folder where the file should be" : "it isn't an ordinary file")
    }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
      let (count, code): (Int, Int32) = buffer.withUnsafeMutableBytes { raw in
        let n = Darwin.read(fd, raw.baseAddress, raw.count)
        return (n, n < 0 ? errno : 0)
      }
      if count > 0 { data.append(contentsOf: buffer[0..<count]); continue }
      if count == 0 { return data }
      if code == EINTR { continue }
      throw SavedMoveStoreError.unreadable(Self.plainReason(code))
    }
  }
  /// Nothing at the file's path (not even a link), and the Moves folder is a real folder (possibly
  /// reached through a link) or not there at all. A dangling link anywhere on the way, or a probe that
  /// itself fails, is NOT a confirmed missing file.
  private func confirmedMissing(_ file: URL) -> Bool {
    var info = stat()
    guard lstat(file.path, &info) != 0, errno == ENOENT else { return false }
    var probe = folder.standardizedFileURL
    while true {
      if lstat(probe.path, &info) == 0 {
        // fileExists follows links: a link to somewhere that isn't there is not a folder.
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: probe.path, isDirectory: &isFolder) && isFolder.boolValue
      }
      guard errno == ENOENT else { return false }
      let parent = probe.deletingLastPathComponent()
      guard parent.path != probe.path else { return false }
      probe = parent
    }
  }
  static func plainReason(_ code: Int32) -> String {
    switch code {
    case EACCES, EPERM: return "Edit Better isn't allowed to open it; check its permissions"
    case EIO: return "the disk reported a read error"
    case EISDIR: return "there is a folder where the file should be"
    case ENOTDIR: return "part of its folder path isn't a folder"
    default: return "the Mac said: \(String(cString: strerror(code)))"
    }
  }
  private func writeLocked(_ moves: [SavedMove]) throws {
    // fileExists follows a linked Moves folder; only a missing folder is created.
    if !FileManager.default.fileExists(atPath: folder.path) {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let root = canonicalFolder
    let target = root.appendingPathComponent(Self.fileName)
    let temp = root.appendingPathComponent(".\(Self.fileName).tmp-\(UUID().uuidString)")
    // Containment (SM-C5): both paths are fixed names directly inside the canonical folder.
    for url in [target, temp] where url.deletingLastPathComponent().standardizedFileURL.path != root.path {
      throw SavedMoveStoreError.outsideFolder(url.path)
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .deferredToDate
    let data = try encoder.encode(Envelope(v: Self.format, moves: moves))
    guard FileManager.default.createFile(atPath: temp.path, contents: nil) else {
      throw SavedMoveStoreError.writeFailed("could not create a temporary file in \(root.path)")
    }
    do {
      let handle = try FileHandle(forWritingTo: temp)
      defer { try? handle.close() }
      try handle.write(contentsOf: data)
      try handle.synchronize()
    } catch {
      try? FileManager.default.removeItem(at: temp)
      throw SavedMoveStoreError.writeFailed(String(describing: error))
    }
    try beforeReplace?(temp)
    guard Darwin.rename(temp.path, target.path) == 0 else {
      let code = errno
      try? FileManager.default.removeItem(at: temp)
      throw SavedMoveStoreError.writeFailed("rename failed (errno \(code))")
    }
  }
}
