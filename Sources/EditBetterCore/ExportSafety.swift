@preconcurrency import AVFoundation
import Darwin
import Foundation

public struct SourceFileStamp: Equatable, Sendable {
  public let device: Int32, inode: UInt64, size: Int64
  public let modifiedSeconds: Int64, modifiedNanos: Int64, changedSeconds: Int64, changedNanos: Int64
  public static func read(_ url: URL) throws -> SourceFileStamp {
    var s = stat()
    let result = url.withUnsafeFileSystemRepresentation { path in fstatat(AT_FDCWD,path!,&s,0) }
    guard result == 0 else { throw EditError.invalid("Source unavailable: \(url.path) (errno \(errno))") }
    return SourceFileStamp(device:s.st_dev,inode:s.st_ino,size:s.st_size,
      modifiedSeconds:Int64(s.st_mtimespec.tv_sec),modifiedNanos:Int64(s.st_mtimespec.tv_nsec),
      changedSeconds:Int64(s.st_ctimespec.tv_sec),changedNanos:Int64(s.st_ctimespec.tv_nsec))
  }
  func sameFile(_ other: SourceFileStamp) -> Bool { device == other.device && inode == other.inode }
}
/// Pins library/history, pending imports and render/export snapshots. Registration
/// and replacement share one exclusion, so an app import cannot race installation.
public final class MediaProtection: @unchecked Sendable {
  public static let shared = MediaProtection()
  private let lock = NSRecursiveLock()
  private struct Source { let path: String, stamp: SourceFileStamp? }
  private var entries: [UUID:[Source]] = [:]
  public init() {}
  public func pin(_ urls: [URL]) -> MediaProtectionLease {
    let id = UUID()
    lock.withLock { entries[id] = Self.sources(urls) }
    return MediaProtectionLease(owner:self,id:id)
  }
  private static func sources(_ urls:[URL]) -> [Source] {
    urls.map { Source(path:$0.resolvingSymlinksInPath().standardizedFileURL.path,stamp:try? SourceFileStamp.read($0)) }
  }
  fileprivate func replace(_ id:UUID, urls:[URL]) { lock.withLock { if entries[id] != nil { entries[id] = Self.sources(urls) } } }
  fileprivate func release(_ id:UUID) { _ = lock.withLock { entries.removeValue(forKey:id) } }
  public func withExclusion<T>(_ body: () throws -> T) rethrows -> T { try lock.withLock(body) }
  public func validate(_ destinations:[URL]) throws {
    try lock.withLock {
      for url in destinations {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let stamp = try? SourceFileStamp.read(url)
        for source in entries.values.flatMap({$0}) {
          let current = try? SourceFileStamp.read(URL(fileURLWithPath:source.path))
          if path == source.path || source.path.hasPrefix(path+"/")
            || stamp.map({ target in [source.stamp,current].compactMap{$0}.contains { target.sameFile($0) } }) == true {
            throw EditError.invalid("Export destination aliases protected original media: \(url.path) → \(source.path)")
          }
        }
      }
    }
  }
}
public final class MediaProtectionLease: @unchecked Sendable {
  private let owner:MediaProtection, id:UUID
  fileprivate init(owner:MediaProtection,id:UUID) { self.owner = owner; self.id = id }
  public func replace(_ urls:[URL]) { owner.replace(id,urls:urls) }
  public func release() { owner.release(id) }
  deinit { release() }
}
public struct ExportSourceRevisions: Sendable {
  public struct Entry: Sendable { public let url:URL, stamp:SourceFileStamp, duration:Time }
  public let entries:[Entry]
  public static func capture(_ project:Project) async throws -> ExportSourceRevisions {
    let segments = try RenderPlan.make(project).segments
    var entries:[Entry] = []
    for path in Set(segments.map { $0.asset.path }).sorted() {
      let url = URL(fileURLWithPath:path)
      let before = try SourceFileStamp.read(url)
      let duration = try await MediaImporter.duration(at:url)
      let after = try SourceFileStamp.read(url)
      guard before == after else { throw EditError.invalid("Original changed during export revision capture: \(path)") }
      entries.append(Entry(url:url,stamp:after,duration:duration))
    }
    return ExportSourceRevisions(entries:entries)
  }
  public func verifyMetadata() throws {
    for entry in entries {
      guard try SourceFileStamp.read(entry.url) == entry.stamp else {
        throw EditError.invalid("Original media changed during export; restart the export: \(entry.url.path)")
      }
    }
  }
  public func verify() async throws {
    try verifyMetadata()
    for entry in entries {
      let duration = try await MediaImporter.duration(at:entry.url)
      guard duration == entry.duration else { throw EditError.invalid("Original duration changed during export: \(entry.url.path)") }
    }
    try verifyMetadata()
  }
}

public protocol ReplacementFileSystem: Sendable {
  func exists(_ url:URL) -> Bool
  func move(_ source:URL, to destination:URL) throws
  func remove(_ url:URL) throws
}
public struct LocalReplacementFileSystem: ReplacementFileSystem {
  public init() {}
  public func exists(_ url:URL) -> Bool { FileManager.default.fileExists(atPath:url.path) }
  public func move(_ source:URL,to destination:URL) throws { try FileManager.default.moveItem(at:source,to:destination) }
  public func remove(_ url:URL) throws { try FileManager.default.removeItem(at:url) }
}
public struct ReplacementRecoveryError: Error, CustomStringConvertible, Sendable {
  public let stage:URL, details:String
  public var description:String { "Replacement failed; backups retained for recovery at \(stage.path). \(details)" }
}
/// Shared movie/stem and Save As installation. Never delete an unrestored backup.
public enum FileReplacementTransaction {
  public static func cleanup(_ stage:URL) {
    guard !FileManager.default.fileExists(atPath:stage.appendingPathComponent("RECOVERY.txt").path) else { return }
    let backups = (try? FileManager.default.contentsOfDirectory(at:stage,includingPropertiesForKeys:nil))?
      .contains { $0.lastPathComponent.hasPrefix("backup-") } ?? false
    // Even if writing RECOVERY.txt failed, an uncommitted backup is not garbage.
    if backups && !FileManager.default.fileExists(atPath:stage.appendingPathComponent("COMMITTED").path) { return }
    try? FileManager.default.removeItem(at:stage)
  }
  public static func install(_ files:[(URL,URL)],stage:URL,replace:Bool,
    verify:() throws -> Void = {}, fileSystem:any ReplacementFileSystem = LocalReplacementFileSystem()) throws {
    try MediaProtection.shared.withExclusion {
      try MediaProtection.shared.validate(files.flatMap{[$0.0,$0.1]}); try verify()
      var backups:[(URL,URL)] = [], installed:[URL] = []
      do {
        for (_,destination) in files where fileSystem.exists(destination) {
          guard replace else { throw EditError.invalid("Export file appeared before completion") }
          let backup = stage.appendingPathComponent("backup-\(UUID())")
          try fileSystem.move(destination,to:backup); backups.append((backup,destination))
        }
        for (source,destination) in files {
          try MediaProtection.shared.validate([destination]); try verify()
          try fileSystem.move(source,to:destination); installed.append(destination)
        }
        try Data().write(to:stage.appendingPathComponent("COMMITTED"))
      } catch {
        var errors:[String] = []
        for destination in installed {
          do { try fileSystem.remove(destination) } catch { errors.append("Remove \(destination.path): \(error)") }
        }
        for (backup,destination) in backups {
          do { try fileSystem.move(backup,to:destination) }
          catch { errors.append("Restore \(backup.path) → \(destination.path): \(error)") }
        }
        if !errors.isEmpty {
          let details = "Initial error: \(error)\n" + errors.joined(separator:"\n")
          try? Data(details.utf8).write(to:stage.appendingPathComponent("RECOVERY.txt"))
          throw ReplacementRecoveryError(stage:stage,details:details)
        }
        throw error
      }
    }
  }
}
