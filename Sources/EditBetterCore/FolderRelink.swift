import Foundation

public enum RelinkTier: Int, Sendable { case plausible = 1, verified = 3 }
public struct FolderRelinkCandidate: Sendable {
  public var url: URL, asset: Asset, tier: RelinkTier
}
public struct FolderRelinkResult: Sendable {
  public var candidates: [UUID: [FolderRelinkCandidate]] = [:]
  public var missing: [UUID] = [], rejected: [String] = []
  public var automatic: [Asset] {
    candidates.values.compactMap { choices in
      let verified = choices.filter { $0.tier == .verified }
      return verified.count == 1 ? verified[0].asset : nil
    }
  }
}
public enum FolderRelink {
  public static func tier(_ expected: MediaIdentity, _ candidate: MediaIdentity) -> RelinkTier? {
    guard expected.fileSize == candidate.fileSize, expected.duration == candidate.duration else { return nil }
    if let volume = expected.volumeUUIDString, let inode = expected.fileIdentifier,
      candidate.volumeUUIDString == volume, candidate.fileIdentifier == inode { return .verified }
    // The scan already matched the name (12/26: a drive change alone never asks).
    if expected.sameFileOnAnotherDrive(candidate) { return .verified }
    return .plausible
  }
  public struct FileScan: Sendable { public var files: [URL] = [], rejected: [String] = [] }
  public static func scanFiles(in folder: URL, depth: Int = 0) throws -> FileScan {
    guard depth <= 10 else { return FileScan() }
    try Task.checkCancellation()
    var result = FileScan()
    let entries: [URL]
    do {
      let mode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber
      guard mode.map({ $0.intValue & 0o555 != 0 }) ?? true else { throw EditError.invalid("No directory read/search permission") }
      // Explicit recursion enters packages (no skipsPackageDescendants option).
      entries = try FileManager.default.contentsOfDirectory(at: folder,
        includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [])
    } catch {
      result.rejected.append("Could not read \(folder.path): \(error)")
      return result
    }
    for file in entries {
      try Task.checkCancellation()
      // Hidden system stores can be protected even on an otherwise readable drive.
      guard ![".Trashes", ".Spotlight-V100", ".DocumentRevisions-V100", ".fseventsd", ".TemporaryItems", ".DS_Store"].contains(file.lastPathComponent) else { continue }
      do {
        let values = try file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if values.isDirectory == true {
          guard file.pathExtension != "editbetter", file.pathExtension != "editbetter-backup",
            values.isSymbolicLink != true,
            !(file.lastPathComponent == "Caches" && file.deletingLastPathComponent().lastPathComponent == "Edit Better Library"),
            !(LibraryLocator.shared.location.map { LibraryLocator.contains(file, in: $0.appendingPathComponent("Caches")) } ?? false)
          else { continue }
          let children = try scanFiles(in: file, depth: depth + 1)
          result.files += children.files; result.rejected += children.rejected
        } else { result.files.append(file) }
      } catch is CancellationError { throw CancellationError() }
      catch { result.rejected.append("Could not read \(file.path): \(error)") }
    }
    return result
  }
  public static func files(in folder: URL, depth: Int = 0) throws -> [URL] {
    try scanFiles(in: folder, depth: depth).files
  }
  public static func scan(_ folder: URL, assets: [Asset]) async throws -> FolderRelinkResult {
    let inventory = try scanFiles(in: folder)
    let files = inventory.files
    var result = FolderRelinkResult()
    result.rejected = inventory.rejected
    for old in assets {
      var matches: [FolderRelinkCandidate] = []
      var seen = Set<String>()
      for url in files where url.lastPathComponent == URL(fileURLWithPath: old.path).lastPathComponent {
        guard seen.insert(LibraryLocator.canonicalPath(url)).inserted else { continue }
        do {
          guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) == old.identity.fileSize else { continue }
          var replacement = try await MediaImporter.importAsset(at: url)
          guard let tier = tier(old.identity, replacement.identity) else { continue }
          replacement.id = old.id; replacement.role = old.role
          matches.append(FolderRelinkCandidate(url: url, asset: replacement, tier: tier))
        } catch { result.rejected.append("\(url.path): \(error)") }
      }
      if matches.isEmpty { result.missing.append(old.id) }
      else { result.candidates[old.id] = matches.sorted { $0.tier.rawValue > $1.tier.rawValue } }
    }
    return result
  }
  public static func operation(_ assets: [Asset], in project: Project) throws -> EditOperation {
    let op = EditOperation.batch(assets.map(EditOperation.relinkAsset))
    var trial = try Editor(project); try trial.apply(op)
    return op
  }
}
