import Foundation

public enum GeneratedScope: Sendable { case project, library }
public struct GeneratedSelection: Sendable {
  public var proxies: Bool, caches: Bool, oldBackups: Bool, scope: GeneratedScope, legacy: [URL]
  public var safetyBackup: URL?
  /// WO10-P4: Render Files (deleted outright, never the Trash; nil = not selected), and the OPEN project's current render
  /// keys from the workspace's live map (unsaved edits count). Defaults keep every other caller unchanged.
  public var renders: RenderDeletion? = nil
  public var openProjectKeys: Set<RenderKey> = []
  public init(proxies: Bool = true, caches: Bool = true, oldBackups: Bool = false,
    scope: GeneratedScope = .project, legacy: [URL] = []) {
    self.proxies = proxies; self.caches = caches; self.oldBackups = oldBackups
    self.scope = scope; self.legacy = legacy
  }
}
public struct GeneratedDeletionReport: Sendable {
  public var bytes: Int64 = 0, keptShared = 0, trashed = 0
  /// WO10-P4: what Delete Render Files removed (nil = Render Files not selected).
  public var renders: RenderDeletionReport? = nil
  public var renderFiles: Int { renders?.files ?? 0 }
  public var renderBytes: Int64 { renders?.bytes ?? 0 }
  public var summary: String {
    "Moved \(trashed) generated files/folders to Trash · \(bytes) bytes; kept \(keptShared) used by other projects. Disk space is reclaimed when Trash is emptied."
      + (renders.map { " Deleted \($0.files) render files · \($0.bytes) bytes." } ?? "")
  }
}
public enum GeneratedFiles {
  public static func legacyFolders(extraProjects: [Project] = []) throws -> [(URL, Int64)] {
    let packages = try LibraryMigration.knownPackagesStrict()
    let projects = try packages.map {
      try ProjectStore.decode(Data(contentsOf: $0.appendingPathComponent("project.json")))
    } + extraProjects
    var found = Set<URL>()
    for entry in try ProxyPolicy.registrySnapshot().values {
      if let url = entry.reference?.resolvedURL {
        var parent = url.deletingLastPathComponent()
        for _ in 0..<10 {
          if parent.lastPathComponent == "Edit Better Proxies" { found.insert(parent); break }
          let next = parent.deletingLastPathComponent(); if next == parent { break }; parent = next
        }
      }
    }
    let sourcePaths = try LibraryMigration.inventory(packages)
      + projects.flatMap(\.assets).map { URL(fileURLWithPath: $0.path) }
    for source in Set(sourcePaths) {
      let parent = source.deletingLastPathComponent()
      for base in Set([parent, parent.deletingLastPathComponent()]) {
        // Only immediate neighbours of source folders; no whole-volume traversal.
        guard FileManager.default.fileExists(atPath: base.path) else { continue }
        for file in try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
        where file.lastPathComponent == "Edit Better Proxies" { found.insert(file) }
      }
    }
    return try found.sorted { $0.path < $1.path }.map { ($0, try ProjectBackups.size($0)) }
  }
  private static func isShared(_ entry: ProxyIndexEntry, excluding package: URL) throws -> Bool {
    let excluded = LibraryLocator.canonicalPath(package)
    for path in ProxyPolicy.ownerPaths(entry) where path != excluded {
      let owner = URL(fileURLWithPath: path)
      // A removed project is no longer an owner. An unreadable extant owner is
      // uncertainty, not permission to destroy its proxy.
      guard FileManager.default.fileExists(atPath: owner.path) else { continue }
      _ = try ProjectStore.decode(Data(contentsOf: owner.appendingPathComponent("project.json")))
      return true
    }
    return false
  }
  public static func delete(_ selection: GeneratedSelection, project: Project, package: URL,
    historyOriginals: [URL] = [], now: Date = Date()) throws -> GeneratedDeletionReport {
    let ticket = try LibraryAvailability.shared.ticket()
    let packages = try LibraryMigration.knownPackagesStrict()
    // Render Files are deleted only inside RenderStore's own folder and never go to the Trash, so they can't be an original:
    // a render-only delete skips the whole-library originals inventory (a stale project elsewhere pointing at a missing
    // original must not block it). Anything that moves to the Trash keeps the WO-03 inventory refusal.
    let trashes = selection.proxies || selection.caches || selection.oldBackups || !selection.legacy.isEmpty
    let originals = (trashes ? try LibraryMigration.inventory(Array(Set(packages + [package]))) : [])
      + historyOriginals + project.assets.map { URL(fileURLWithPath: $0.path) }
    let lease = MediaProtection.shared.pin(originals); defer { lease.release() }
    // WO10-P4: Render Files resolve (library available) and their inventory BEFORE anything moves; the removal itself runs
    // after the Trash moves succeed, outside the rollback transaction (an outright delete can't be rolled back).
    let renderStore = try selection.renders.map { _ in try RenderStore.library() }
    let inventory = selection.renders.map { renderInventory($0, project: project, package: package, packages: packages, openKeys: selection.openProjectKeys) }
    var moved: [(URL, URL)] = []
    func rollback() throws {
      var recovery: [String] = []
      for (trash, original) in moved.reversed() {
        do {
          guard !FileManager.default.fileExists(atPath: original.path) else { throw EditError.invalid("Destination reappeared") }
          try MediaProtection.shared.validate([original])
          try FileManager.default.moveItem(at: trash, to: original)
        } catch { recovery.append("\(trash.path) → \(original.path): \(error)") }
      }
      if !recovery.isEmpty { throw EditError.invalid("Generated-file deletion failed; recovery files retained in Trash: \(recovery.joined(separator: "; ")).") }
      moved = []
    }
    var result = try ProxyPolicy.registryTransaction(onFailure: rollback) { index in

        var paths = Set(selection.legacy), deletedKeys = Set<String>()
        var report = GeneratedDeletionReport()
        let relevantKeys = Set(project.assets.map(ProxyPolicy.key))
        if selection.proxies {
          for (key, entry) in index where selection.scope == .library || relevantKeys.contains(key) {
            if selection.scope == .project, try isShared(entry, excluding: package) {
              report.keptShared += 1; continue
            }
            if let url = entry.reference?.resolvedURL {
              paths.insert(url); paths.insert(url.appendingPathExtension("json"))
            }
            deletedKeys.insert(key)
          }
          // Include both sizes and revisions held by the project's asset records,
          // not just the last reference recorded for a source in the index.
          for asset in project.assets where selection.scope == .library || relevantKeys.contains(ProxyPolicy.key(asset)) {
            if let entry = index[ProxyPolicy.key(asset)], selection.scope == .project,
              try isShared(entry, excluding: package) { continue }
            if let url = asset.proxy?.resolvedURL { paths.insert(url); paths.insert(url.appendingPathExtension("json")) }
            for size in [ProxySize.half, .longEdge1920] {
              let url = try LibraryLocator.shared.proxy(source: ProxyStorage.revisionKey(asset), size: size)
              paths.insert(url); paths.insert(url.appendingPathExtension("json"))
            }
          }
          if selection.scope == .library {
            let root = try LibraryLocator.shared.resolve("Proxies")
            paths.formUnion(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))
          }
        }
        if selection.caches {
          paths.insert(try LibraryLocator.shared.resolve(selection.scope == .library ? "Caches" : "Caches/\(project.id)"))
          let targets = selection.scope == .library ? packages.filter { $0.pathExtension == "editbetter" } : [package]
          paths.formUnion(targets.map { $0.appendingPathComponent("cache") })
        }
        if selection.oldBackups {
          let projects = selection.scope == .library
            ? try packages.map { try ProjectStore.decode(Data(contentsOf: $0.appendingPathComponent("project.json"))) }
            : [project]
          for p in projects {
            paths.formUnion(try ProjectBackups.list(p).filter { backup in
              now.timeIntervalSince(backup.date) > 3 * 86400
                && !(selection.safetyBackup.map { LibraryLocator.sameLocation($0, backup.url) } ?? false)
            }.map(\.url))
          }
        }
        paths = Set(paths.filter { FileManager.default.fileExists(atPath: $0.path) })
        // A selected ancestor subsumes its children. Preflight EVERY target before
        // moving anything; a closed-project original refuses the entire operation.
        let targets = paths.filter { child in !paths.contains { $0 != child && LibraryLocator.contains(child, in: $0) } }
        try MediaProtection.shared.validate(Array(targets))
        for target in targets {
          let files = FileManager.default.enumerator(at: target, includingPropertiesForKeys: nil)
          while let file = files?.nextObject() as? URL {
            if file.pathExtension == "lock" { throw EditError.invalid("A proxy writer is still running: \(file.path). Retry after it stops.") }
          }
          if FileManager.default.fileExists(atPath: target.path + ".lock") {
            throw EditError.invalid("A proxy writer is still running: \(target.path)")
          }
        }
        for target in targets.sorted(by: { $0.path < $1.path }) {
          try LibraryAvailability.shared.validate(ticket)
          let bytes = try ProjectBackups.size(target)
          guard let trash = try SafeTrash.item(target) else { throw EditError.invalid("Trash did not return a recovery location") }
          moved.append((trash, target)); report.bytes += bytes; report.trashed += 1
        }
        for key in deletedKeys { index.removeValue(forKey: key) }
        // A legacy folder may contain registered files too; prune those entries.
        for (key, entry) in index {
          if let url = entry.reference?.resolvedURL, targets.contains(where: { LibraryLocator.contains(url, in: $0) }) {
            index.removeValue(forKey: key)
          }
        }
        return report
      }
    if let deletion = selection.renders, let renderStore, let inventory {
      do { result.renders = try renderStore.deleteFiles(deletion, inventory: inventory) }
      catch { throw EditError.invalid(result.summary + " Render files were not deleted: \(error)") }
    }
    return result
  }
  /// WO10-P4 (Sol seed review r1 HIGH 2): which render files are in use. The open project counts with its LIVE keys; in
  /// library scope every other project package (never a backup: Sol read r1 HIGH 1) counts with `RenderMap.make(package:)`. A package that exists but can't be
  /// planned keeps ALL its files (`unreadable`); one that can't even be named makes the listing incomplete, so no folder
  /// can be taken for an orphan. `complete` only for library scope, where `packages` is the strict whole-library listing.
  static func renderInventory(_ deletion: RenderDeletion, project: Project, package: URL, packages: [URL], openKeys: Set<RenderKey>) -> RenderInventory {
    // FAIL-FIRST seam (RR-E5): EB_FAULT_RR_NO_LIVE_KEYS=1 forgets the open project's keys. Unset in production.
    let openKeys = ProcessInfo.processInfo.environment["EB_FAULT_RR_NO_LIVE_KEYS"] == "1" ? [] : openKeys
    var current: [UUID: Set<RenderKey>] = [project.id: openKeys], unreadable = Set<UUID>()
    guard deletion.scope == .library else { return RenderInventory(current: current, unreadable: [], complete: false) }
    var complete = true
    let open = LibraryLocator.canonicalPath(package)
    // project packages only: a backup (.editbetter-backup) shares its project's id, and its old keys must not count as current
    for other in packages where other.pathExtension == "editbetter" && LibraryLocator.canonicalPath(other) != open {
      if let map = try? RenderMap.make(package: other) { current[map.projectID, default: []].formUnion(map.keys); continue }
      if let id = try? ProjectStore.decode(Data(contentsOf: other.appendingPathComponent("project.json"))).id { unreadable.insert(id) }
      else { complete = false }
    }
    return RenderInventory(current: current.filter { !unreadable.contains($0.key) }, unreadable: unreadable, complete: complete)
  }
}
