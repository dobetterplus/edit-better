import Darwin
import Foundation

/// SM-10 / D3 (S0-B, frozen after merge): the ONE check every path a step-3 command accepts goes through.
public enum PathPurpose: String, Sendable, CaseIterable {
  case importMedia = "import-media"
  case readMedia = "read-media", readSound = "read-sound", readLUT = "read-lut"
  case writeGenerated = "write-generated", writeCaptions = "write-captions"
}

/// Allowed: inside the library, inside the open project package, inside a folder Chris added (Sound Folders for
/// sounds, LUT Folders for LUTs), or exactly the file of an already-imported asset. Symlinks are resolved FIRST (the
/// real path must be allowed), then any `.`/`..` left in a not-yet-existing tail is refused outright; containment is
/// by whole path components, never a string prefix. Anything else is `path_not_allowed`.
public struct PathPolicy: Sendable {
  public var library: URL?, package: URL?
  public var assetPaths: [String], soundFolders: [String], lutFolders: [String]
  public init(library: URL?, package: URL?, assetPaths: [String] = [], soundFolders: [String] = [], lutFolders: [String] = []) {
    self.library = library; self.package = package; self.assetPaths = assetPaths; self.soundFolders = soundFolders; self.lutFolders = lutFolders
  }
  /// The live policy for an open project: the chosen library, the package, the project's assets, Chris's folders.
  public static func current(project: Project, package: URL?) -> PathPolicy {
    PathPolicy(library: LibraryLocator.shared.location, package: package, assetPaths: project.assets.map(\.path),
      soundFolders: SoundCatalogue.folders, lutFolders: LUTCatalogue.folders)
  }
  public func allowed(_ url: URL, for purpose: PathPurpose) -> Bool {
    guard url.isFileURL, let real = Self.real(url.path) else { return false }
    func inside(_ root: String?) -> Bool { root.flatMap(Self.real).map { Self.contains($0, real) } ?? false }
    let isAsset = assetPaths.contains { Self.real($0) == real }
    switch purpose {
    case .importMedia: return FileManager.default.fileExists(atPath: real)
    case .readMedia: return inside(library?.path) || inside(package?.path) || isAsset
    case .readSound: return inside(library?.path) || inside(package?.path) || isAsset || soundFolders.contains(where: inside)
    case .readLUT: return inside(library?.path) || inside(package?.path) || lutFolders.contains(where: inside)
    case .writeGenerated: return inside(library?.appendingPathComponent("Generated").path) || inside(package?.path)
    case .writeCaptions: return inside(package?.path) || inside(library?.path)
    }
  }
  public func check(_ url: URL, for purpose: PathPurpose) throws {
    guard allowed(url, for: purpose) else { throw EditError.invalid("path_not_allowed") }
  }
  /// The real path: `realpath` of the longest existing ancestor (symlinks resolved), plus the not-yet-existing tail.
  /// nil when the tail holds `.`/`..`, or an existing entry can't be resolved (a dangling symlink).
  public static func real(_ path: String) -> String? {
    guard path.hasPrefix("/") else { return nil }
    var components = (path as NSString).pathComponents
    var tail: [String] = []
    while !components.isEmpty {
      let candidate = NSString.path(withComponents: components)
      var info = stat()
      if lstat(candidate, &info) == 0 {
        guard let resolved = realpath(candidate, nil) else { return nil }
        defer { free(resolved) }
        guard !tail.contains(where: { $0 == "." || $0 == ".." || $0.isEmpty }) else { return nil }
        let base = String(cString: resolved)
        return tail.isEmpty ? base : NSString.path(withComponents: [base] + tail.reversed())
      }
      tail.append(components.removeLast())
    }
    return nil
  }
  static func contains(_ root: String, _ path: String) -> Bool {
    let r = (root as NSString).pathComponents, p = (path as NSString).pathComponents
    return p.count >= r.count && Array(p.prefix(r.count)) == r
  }
}
