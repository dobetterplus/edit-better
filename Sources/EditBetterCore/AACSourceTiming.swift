import Foundation
import Darwin

/// ISO MP4 edit lists describe the presented AAC samples. Without roll groups,
/// AVFoundation instead assumes QuickTime's implicit 2112-sample encoder delay.
/// Make that existing edit explicit on a private clone; never rewrite source media.
internal enum AACSourceTiming {
  private struct Entry { let stamp: SourceFileStamp; let url: URL }
  private final class State: @unchecked Sendable {
    let lock = NSLock()
    var entries: [String: Entry] = [:]
    var folders: Set<URL> = []
    var swept: Set<URL> = []
  }
  private static let state: State = {
    let value = State()
    atexit { for folder in AACSourceTiming.state.folders { try? FileManager.default.removeItem(at: folder) } }
    return value
  }()

  static func url(_ original: URL) -> URL {
    if ProcessInfo.processInfo.environment["EB_FAULT_AAC_IMPLICIT"] == "1" { return original }
    // MP3, PCM and non-movie inputs keep their native opening path.
    guard ["mp4", "m4v", "m4a", "mov"].contains(original.pathExtension.lowercased()) else { return original }
    do { return try state.lock.withLock {
      let stamp = try SourceFileStamp.read(original)
      if let entry = state.entries[original.path], entry.stamp == stamp,
        FileManager.default.fileExists(atPath: entry.url.path) { return entry.url }
      let input = try FileHandle(forReadingFrom: original)
      defer { try? input.close() }
      let total = try input.seekToEnd()
      var offset: UInt64 = 0, metadata: Data?, iso = false
      while offset + 8 <= total {
        try input.seek(toOffset: offset)
        guard let header = try input.read(upToCount: 16), header.count >= 8 else { break }
        let first = MovieAperture.integer(header, 0, 4)
        let wide = first == 1
        let size = first == 0 ? total - offset : wide ? MovieAperture.integer(header, 8, 8) : first
        let prefix = wide ? 16 : 8
        guard size >= prefix, size <= total - offset else { break }
        let type = String(data: header[4..<8], encoding: .ascii)
        if type == "ftyp", size <= 4096 {
          try input.seek(toOffset: offset + UInt64(prefix))
          let brands = try input.read(upToCount: Int(size) - prefix) ?? Data()
          // Legacy QuickTime files intentionally use implicit delay. ISO MP4 uses explicit edits.
          let major = String(data: brands.prefix(4), encoding: .ascii) ?? ""
          iso = ["isom", "iso2", "mp41", "mp42", "avc1", "M4V ", "M4A "].contains(major)
        }
        if type == "moov", size <= 64 * 1024 * 1024 {
          try input.seek(toOffset: offset)
          metadata = try input.read(upToCount: Int(size))
        }
        offset += size
      }
      guard iso, let metadata else { state.entries[original.path] = Entry(stamp: stamp, url: original); return original }
      var changes = 0
      let updated = try rewrite(metadata, changes: &changes)
      guard changes > 0 else { state.entries[original.path] = Entry(stamp: stamp, url: original); return original }
      // Keep the private copy on the source volume: cloning a 30-minute 6K source into
      // the system temp folder would cross volumes and copy every encoded video byte.
      let temporary = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
        appropriateFor: original, create: true)
      let parent = temporary.deletingLastPathComponent()
      sweep(parent)
      let folder = parent.appendingPathComponent("EditBetter-AAC-" + UUID().uuidString, isDirectory: true)
      do { try FileManager.default.moveItem(at: temporary, to: folder) }
      catch { try? FileManager.default.removeItem(at: temporary); throw error }
      state.folders.insert(folder)
      var keep = false
      defer { if !keep { try? FileManager.default.removeItem(at: folder); state.folders.remove(folder) } }
      try Data("EditBetter AAC clone v1\n\(getpid())\n".utf8).write(to: folder.appendingPathComponent(".editbetter-aac-owner"))
      let copy = folder.appendingPathComponent("AAC." + original.pathExtension)
      guard ProcessInfo.processInfo.environment["EB_FAULT_AAC_CLONE"] != "1",
        clonefile(original.path, copy.path, 0) == 0 else {
        throw EditError.invalid("AAC timing clone unavailable (errno \(errno)); original retained")
      }
      try MovieAperture.rewriteFile(copy) { _ in updated }
      guard try SourceFileStamp.read(original) == stamp else { throw EditError.invalid("Source changed while preparing AAC timing") }
      state.entries[original.path] = Entry(stamp: stamp, url: copy); keep = true
      return copy
    } } catch {
      // Timing normalization is optional. Read-only/full/non-cloning media must still open.
      NSLog("Edit Better AAC timing: original retained at %@: %@", original.path, String(describing: error))
      return original
    }
  }

  /// Called under the state lock, once for each source volume's private temporary parent.
  private static func sweep(_ parent: URL) {
    guard state.swept.insert(parent).inserted else { return }
    let fm = FileManager.default
    guard let folders = try? fm.contentsOfDirectory(at: parent,
      includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return }
    // Legacy folders have no PID marker. Preserve them while another app/check with
    // that executable name is alive, because it may still be reading its clone.
    var legacyInUse: Set<String> = []
    let count = proc_listallpids(nil, 0)
    if count > 0 {
      var pids = [pid_t](repeating: 0, count: Int(count) + 64)
      let found = pids.withUnsafeMutableBufferPointer { proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size)) }
      for pid in pids.prefix(Int(max(0, found))) where pid > 0 && pid != getpid() {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        if proc_pidpath(pid, &path, UInt32(path.count)) > 0 {
          legacyInUse.insert(URL(fileURLWithPath: String(cString: path)).lastPathComponent)
        }
      }
    } else { legacyInUse = ["EditBetter", "ebcheck"] }
    for folder in folders where !state.folders.contains(folder) {
      guard let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
        values.isDirectory == true, values.isSymbolicLink != true else { continue }
      let name = folder.lastPathComponent
      if name.hasPrefix("EditBetter-AAC-") {
        guard let marker = try? String(contentsOf: folder.appendingPathComponent(".editbetter-aac-owner"), encoding: .utf8) else { continue }
        let lines = marker.split(separator: "\n")
        guard lines.count == 2, lines[0] == "EditBetter AAC clone v1", let pid = Int32(lines[1]), pid > 0 else { continue }
        // Signal 0 only queries existence; preserve clones owned by another live app/check.
        guard kill(pid, 0) != 0, errno == ESRCH else { continue }
      } else {
        // Previous releases used Foundation's generic folder name and one literal AAC file.
        // Only this exact app/check folder + payload shape is ours; never sweep other items.
        let owner = name.hasPrefix("NSIRD_EditBetter_") ? "EditBetter" : "ebcheck"
        guard name.hasPrefix("NSIRD_EditBetter_") || name.hasPrefix("NSIRD_ebcheck_"),
          !legacyInUse.contains(owner),
          let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
          files.count == 1, let file = files.first,
          ["AAC.mp4", "AAC.m4v", "AAC.m4a", "AAC.mov"].contains(file.lastPathComponent),
          let fileValues = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
          fileValues.isRegularFile == true, fileValues.isSymbolicLink != true else { continue }
      }
      do { try fm.removeItem(at: folder) }
      catch { NSLog("Edit Better AAC timing: could not remove old clone %@: %@", folder.path, String(describing: error)) }
    }
  }

  private static func rewrite(_ data: Data, changes: inout Int) throws -> Data {
    let root = try MovieAperture.atoms(data, from: 0)
    guard root.count == 1, root[0].type == "moov" else { return data }
    let atom = root[0]
    var body = Data()
    for child in try MovieAperture.atoms(data, from: atom.header) {
      let bytes = Data(data[child.start..<child.end])
      body += child.type == "trak" ? try track(bytes, changes: &changes) : bytes
    }
    return try MovieAperture.box("moov", body)
  }

  private static func track(_ data: Data, changes: inout Int) throws -> Data {
    // Only a normal, explicit AAC edit is eligible. All other track metadata stays byte-for-byte.
    func child(_ data: Data, _ type: String) throws -> Data? {
      guard let atom = try MovieAperture.atoms(data, from: 8).first(where: { $0.type == type }) else { return nil }
      return Data(data[atom.start..<atom.end])
    }
    guard let mdia = try child(data, "mdia"), let hdlr = try child(mdia, "hdlr"), hdlr.count >= 20,
      String(data: hdlr[16..<20], encoding: .ascii) == "soun",
      let edts = try child(data, "edts"), let elst = try child(edts, "elst"), elst.count >= 28,
      MovieAperture.integer(elst, 12, 4) == 1 else { return data }
    let wide = elst[8] == 1
    let width = wide ? 8 : 4, mediaAt = 16 + width
    guard elst.count == 16 + width * 2 + 4, elst[8] <= 1,
      MovieAperture.integer(elst, mediaAt, width) < (UInt64(1) << (width * 8 - 1)),
      MovieAperture.integer(elst, mediaAt + width, 4) == 0x00010000,
      let minf = try child(mdia, "minf"), let stbl = try child(minf, "stbl"),
      let stsd = try child(stbl, "stsd"), stsd.count >= 24,
      MovieAperture.integer(stsd, 12, 4) == 1,
      String(data: stsd[20..<24], encoding: .ascii) == "mp4a",
      let stsz = try child(stbl, "stsz"), stsz.count >= 20 else { return data }
    // A complete existing roll mapping (including iPhone/Blackmagic) is already authoritative.
    let entries = try MovieAperture.atoms(stbl, from: 8)
    guard !entries.contains(where: { ["sgpd", "sbgp"].contains($0.type) }) else { return data }
    let packets = MovieAperture.integer(stsz, 16, 4)
    guard packets > 0 else { return data }
    let description = try MovieAperture.box("sgpd", Data([1, 0, 0, 0]) + Data("roll".utf8)
      + MovieAperture.put(2, 4) + MovieAperture.put(1, 4) + MovieAperture.put(0xffff, 2))
    let mapping = try MovieAperture.box("sbgp", Data(repeating: 0, count: 4) + Data("roll".utf8)
      + MovieAperture.put(1, 4) + MovieAperture.put(packets, 4) + MovieAperture.put(1, 4))
    let table = try MovieAperture.box("stbl", Data(stbl.dropFirst(8)) + description + mapping)
    func replacing(_ parent: Data, _ type: String, _ replacement: Data) throws -> Data {
      var body = Data()
      for atom in try MovieAperture.atoms(parent, from: 8) {
        body += atom.type == type ? replacement : Data(parent[atom.start..<atom.end])
      }
      return try MovieAperture.box(String(data: parent[4..<8], encoding: .ascii)!, body)
    }
    changes += 1
    return try replacing(data, "mdia", replacing(mdia, "minf", replacing(minf, "stbl", table)))
  }
}
