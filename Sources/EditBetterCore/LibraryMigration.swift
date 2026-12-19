import Foundation

public struct MigrationPlan: Sendable {
  public let source: URL, destination: URL, project: Project, refusal: String?
  public let sourceJSON: Data, originals: [URL]
}
public enum LibraryMigration {
  public struct OriginalInventory: Sendable {
    public var paths: [URL] = [], issues: [String] = []
  }
  public static func inventoryReport(_ packages: [URL]) -> OriginalInventory {
    var result = OriginalInventory()
    for package in packages {
      do {
        let project = try ProjectStore.decode(Data(contentsOf: package.appendingPathComponent("project.json")))
        for asset in project.assets {
          result.paths.append(URL(fileURLWithPath: asset.path))
          let sidecar = ProjectStore.bookmarkURL(asset.id, package: package)
          guard FileManager.default.fileExists(atPath: sidecar.path) else { continue }
          do {
            let data = try Data(contentsOf: sidecar)
            var stale = false
            result.paths.append(try URL(resolvingBookmarkData: data,
              options: [.withoutUI, .withoutMounting, .withoutImplicitStartAccessing],
              relativeTo: nil, bookmarkDataIsStale: &stale))
          } catch {
            // Plain words (Chris reads this in the refusal dialog): which project, which file, and what to do; no raw error text.
            result.issues.append("Project '\(project.name)' (\(package.path)) uses '\(asset.path)', which can't be found (\((error as NSError).localizedDescription)). Reconnect its drive, or open that project and use File ▸ Relink Media…, before deleting generated files or migrating.")
          }
        }
      } catch { result.issues.append("Cannot read project \(package.path): \(error)") }
    }
    return result
  }
  public static func inventory(_ packages: [URL]) throws -> [URL] {
    let result = inventoryReport(packages)
    let lease = MediaProtection.shared.pin(result.paths); defer { lease.release() }
    guard result.issues.isEmpty else { throw LibraryError.unsafe("Original inventory refused: " + result.issues.joined(separator: "\n")) }
    return result.paths
  }
  public static func unavailableRecents() -> [(LibraryLocation, String)] {
    LibraryLocator.shared.recents.enumerated().compactMap { index, entry in
      let label: String
      switch entry {
      case .libraryRelative(let path): label = "Recent #\(index + 1): \(path)"
      case .external: label = "Recent #\(index + 1): external bookmark"
      }
      do {
        let url = try LibraryLocator.shared.resolve(entry)
        guard FileManager.default.fileExists(atPath: url.appendingPathComponent("project.json").path) else { return (entry, label) }
        return nil
      } catch { return (entry, label + " — " + String(describing: error)) }
    }
  }
  public struct PackageInventory: Sendable {
    public var packages: [URL] = [], issues: [String] = []
  }
  public static func knownPackages() -> [URL] { knownPackageInventory().packages }
  /// Readable packages are useful to non-destructive replacement even when an
  /// unrelated recent is unavailable. Trash/migration use the strict wrapper.
  public static func knownPackageInventory() -> PackageInventory {
    var result = PackageInventory(), found = Set<URL>()
    func issue(_ label: String, _ error: Error) {
      result.issues.append("Could not read \(label): \(error)")
    }
    func add(_ package: URL, label: String, resolutionError: Error? = nil) {
      if package.path.hasPrefix("/Volumes/") {
        let parts = package.pathComponents
        let volume = URL(fileURLWithPath: "/Volumes/" + parts[2])
        let mounts = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) ?? []
        guard mounts.contains(where: { LibraryLocator.sameLocation($0, volume) }) else {
          result.issues.append("\(label) is on an unmounted volume: \(volume.path)")
          return
        }
      }
      let file = package.appendingPathComponent("project.json")
      var status = stat()
      if lstat(file.path, &status) != 0 {
        // ENOENT on a mounted volume is definitively gone. Permissions/I/O are
        // uncertainty and remain a named refusal for destructive operations.
        if errno != ENOENT { issue(label, resolutionError ?? NSError(domain: NSPOSIXErrorDomain, code: Int(errno))) }
        return
      }
      if let resolutionError { issue(label, resolutionError); return }
      do { _ = try ProjectStore.decode(Data(contentsOf: file)) }
      catch { issue(label, error); return }
      if found.insert(package.standardizedFileURL).inserted { result.packages.append(package) }
    }
    func scan(_ folder: URL, backup: Bool = false) {
      do {
        for entry in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
          guard !entry.lastPathComponent.hasPrefix(".") else { continue }
          if backup {
            do {
              for file in try FileManager.default.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil)
              where file.pathExtension == "editbetter-backup" { add(file, label: file.path) }
            } catch { issue(entry.path, error) }
          } else if entry.pathExtension == "editbetter" { add(entry, label: entry.path) }
        }
      } catch { issue(folder.path, error) }
    }
    let documents = ProcessInfo.processInfo.environment["EDITBETTER_INVENTORY_DOCUMENTS"].map { URL(fileURLWithPath: $0) }
      ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    scan(documents)
    if LibraryLocator.shared.location != nil {
      do { scan(try LibraryLocator.shared.resolve("Projects")) } catch { issue("library Projects", error) }
      do {
        let backups = try LibraryLocator.shared.resolve("Backups")
        if FileManager.default.fileExists(atPath: backups.path) { scan(backups, backup: true) }
      } catch { issue("library Backups", error) }
    }
    for (index, recent) in LibraryLocator.shared.recents.enumerated() {
      let label: String
      switch recent {
      case .libraryRelative(let path): label = "recent project #\(index + 1) (\(path))"
      case .external: label = "recent project #\(index + 1) (external bookmark)"
      }
      do { add(try LibraryLocator.shared.resolve(recent), label: label) }
      catch {
        // A stored bookmark path is evidence of absence only; it never replaces
        // a failed resolution for a package that may still contain originals.
        let oldBranch = URL(fileURLWithPath: CommandLine.arguments.first ?? "").lastPathComponent == "ebcheck"
          && ProcessInfo.processInfo.environment["EB_FAULT_W1_GONE_IS_ISSUE"] == "1"
        if !oldBranch, case .external(let encoded) = recent,
          let data = Data(base64Encoded: encoded),
          let values = URL.resourceValues(forKeys: [.pathKey, .volumeURLKey], fromBookmarkData: data),
          let path = values.path, path.hasPrefix("/") {
          add(URL(fileURLWithPath: path), label: label, resolutionError: error)
        } else { issue(label, error) }
      }
    }
    return result
  }
  public static func knownPackagesStrict() throws -> [URL] {
    let result = knownPackageInventory()
    guard result.issues.isEmpty else { throw LibraryError.unsafe("Original inventory refused: " + result.issues.joined(separator: "; ")) }
    return result.packages
  }
  public static func plan(_ packages: [URL]) throws -> [MigrationPlan] {
    let originals = try inventory(Array(Set(packages + knownPackagesStrict())))
    return try packages.map { package in
      let data = try Data(contentsOf: package.appendingPathComponent("project.json"))
      let project = try ProjectStore.decode(data)
      let destination = try LibraryProjects.destination(project.name)
      let held = originals.contains {
        LibraryLocator.contains($0, in: package)
          || LibraryLocator.contains($0, in: destination.appendingPathComponent("cache"))
      }
      return MigrationPlan(
        source: package, destination: destination, project: project,
        refusal: held ? "\(project.name) left in place: it holds original footage" : nil,
        sourceJSON: data, originals: originals)
    }
  }
  public static func install(_ plan: MigrationPlan) throws -> URL {
    if let refusal = plan.refusal { throw LibraryError.unsafe(refusal) }
    let ticket = try LibraryAvailability.shared.ticket()
    guard !FileManager.default.fileExists(atPath: plan.destination.path) else {
      throw LibraryError.exists(plan.project.name)
    }
    guard
      try Data(contentsOf: plan.source.appendingPathComponent("project.json")) == plan.sourceJSON
    else { throw LibraryError.unsafe("Project changed during migration; left in place") }
    let session = ProjectDocumentSession(package: plan.source)
    try session.acquire()
    defer { try? session.close() }
    try session.protectedWrite(sourceOnly: true) {
      _ = try ProjectBackups.write(plan.project, source: plan.source, tag: "before migration", exactDiskBytes: true)
    }
    var installed = false
    let ownedStamp = try LibraryAvailability.shared.install(ticket) {
      guard mkdir(plan.destination.path, 0o755) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      return try SourceFileStamp.read(plan.destination)
    }
    defer {
      if !installed {
        do {
          try LibraryAvailability.shared.install(ticket) {
            try MediaProtection.shared.withExclusion {
              guard try SourceFileStamp.read(plan.destination).sameFile(ownedStamp) else {
                throw LibraryError.unsafe("Migration destination changed; cleanup refused")
              }
              try MediaProtection.shared.validate([plan.destination])
              try FileManager.default.removeItem(at: plan.destination)
            }
          }
        } catch { print("Migration cleanup refused: \(plan.destination.path): \(error)") }
      }
    }
    // Bulk copying must not hold the location gate or block the UI. The captured
    // ticket is revalidated before any metadata/proxy result is installed.
    for file in try FileManager.default.contentsOfDirectory(
      at: plan.source, includingPropertiesForKeys: nil)
    {
      guard !["project.lock", "project.coordination"].contains(file.lastPathComponent) else { continue }
      try Task.checkCancellation()
      try LibraryAvailability.shared.validate(ticket)
      try FileManager.default.copyItem(
        at: file, to: plan.destination.appendingPathComponent(file.lastPathComponent))
    }
    guard
      try Data(contentsOf: plan.source.appendingPathComponent("project.json")) == plan.sourceJSON
    else { throw LibraryError.unsafe("Project changed during migration; both copies retained") }
    var next = plan.project
    next.version = Project.currentVersion
    for i in next.assets.indices {
      let asset = next.assets[i]
      for size in [ProxySize.longEdge1920, .half] {
        if let ref = ProxyPolicy.find(asset, package: plan.source, size: size) {
          let adopted = try ProxyStorage.adopt(ref, asset: asset)
          if asset.proxy?.size == size || next.assets[i].proxy == nil {
            next.assets[i].proxy = adopted
          }
        }
      }
    }
    try ProjectStore.save(next, to: plan.destination)
    guard
      try ProjectStore.decode(
        Data(contentsOf: plan.destination.appendingPathComponent("project.json"))) == next
    else { throw LibraryError.unsafe("Migration save verification failed; both copies retained") }
    let protection = MediaProtection.shared.pin(plan.originals)
    defer { protection.release() }
    let cache = plan.destination.appendingPathComponent("cache")
    try LibraryAvailability.shared.install(ticket) {
      if FileManager.default.fileExists(atPath: cache.path) {
        try MediaProtection.shared.withExclusion {
          try MediaProtection.shared.validate([cache])
          try FileManager.default.removeItem(at: cache)
        }
      }
    }
    try LibraryLocator.shared.addRecent(plan.destination)
    installed = true
    return plan.destination
  }
  public static func installOffMain(_ plan: MigrationPlan) async throws -> URL {
    try await Task.detached(priority: .utility) { try install(plan) }.value
  }
  public static func finish(_ plan: MigrationPlan) throws {
    let ticket = try LibraryAvailability.shared.ticket()
    // Refresh the inventory at the destructive boundary; another closed project
    // may have gained a reference since planning.
    let protection = MediaProtection.shared.pin(try inventory(knownPackagesStrict()) + plan.originals)
    defer { protection.release() }
    let session = ProjectDocumentSession(package: plan.source)
    try session.acquire()
    defer { try? session.close() }
    try session.protectedWrite(sourceOnly: true) { try LibraryAvailability.shared.install(ticket) {
      try MediaProtection.shared.withExclusion {
        guard
          try Data(contentsOf: plan.source.appendingPathComponent("project.json"))
            == plan.sourceJSON
        else {
          throw LibraryError.unsafe("Source changed; installed copy and source both retained")
        }
        try MediaProtection.shared.validate([plan.source])
        try SafeTrash.item(plan.source)
      }
    } }
  }
  public static func migrate(_ plan: MigrationPlan) throws -> URL {
    let result = try install(plan)
    try finish(plan)
    return result
  }
  /// A valid legacy proxy becomes a library file only after the referencing
  /// project saves. Reading snapshots/original references can defer disposal.
  public static func retireLegacy(_ file: URL) throws {
    let originals = try inventory(knownPackagesStrict())
    let protection = MediaProtection.shared.pin(originals)
    defer { protection.release() }
    let ticket = try LibraryAvailability.shared.ticket()
    try LibraryAvailability.shared.install(ticket) {
      try MediaProtection.shared.withExclusion {
        try MediaProtection.shared.validate([file])
        try SafeTrash.item(file)
      }
    }
  }
}
