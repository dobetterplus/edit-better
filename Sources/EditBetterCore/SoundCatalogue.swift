import AVFoundation
import AudioToolbox
import CryptoKit
import Foundation

// WO-08 lane 3c (L3c): Chris's sound folders (SF-01, foreman notes 10/7), `sounds_search` (SF-02), `place_sound`
// (SF-03, SF-04). Read only: nothing here ever writes, renames, moves or deletes anything inside a sound folder.
// Placement goes through step 0's shared builder `SoundEdits.place` (the hand drop's `.connect` + `.addAssets`), never a
// new edit op.

/// One sound in the catalogue (SF-01): where it is, what it's called, the words of its folders, and its header facts.
public struct SoundEntry: Equatable, Sendable {
  public var id: String, path: String, name: String, root: String
  public var nameWords: [String], folderWords: [String]
  public var seconds: Double, channels: Int, sampleRate: Double
  public var reply: [String: Any] {
    ["id": id, "name": name, "path": path, "folder": root, "seconds": seconds, "channels": channels, "sample_rate": sampleRate]
  }
}

/// One scan of the folders: the entries, the folders that weren't there (drive unplugged) and what it cost.
public struct SoundScan: Sendable {
  public var entries: [SoundEntry], missing: [String], seconds: Double, filesSeen: Int
  /// Fix round 1: entries of folders that were scanned but aren't there NOW (drive unplugged after the scan). Never
  /// searched or placed; kept only so `place_sound` on one of their ids says `sound_offline` instead of `unknown_sound`.
  public var offline: [SoundEntry] = []
  /// The plain status line for folders that aren't connected (nil when every folder was there).
  public var status: String? { SoundCatalogue.status(missing: missing) }
}

public enum SoundCatalogue {
  public static let defaultsKey = "EditBetterSoundFolders"
  public static let extensions: [String] = ["wav", "aif", "aiff", "caf", "m4a", "mp3"]   // twin preference order
  public static let maxSeconds = 60.0

  /// The default folder: `<Library>/Sounds`. More folders are added in Edit Better › Sound Folders… (kept in preferences).
  public static var defaultFolders: [String] {
    LibraryLocator.shared.location.map { [$0.appendingPathComponent("Sounds").path] } ?? []
  }
  /// "on the drive “Name”" for a folder on an external drive that isn't mounted, so the message says what to plug in.
  static func offlineDrive(_ path: String) -> String? {
    let parts = path.split(separator: "/")
    guard path.hasPrefix("/Volumes/"), parts.count >= 2, !FileManager.default.fileExists(atPath: "/Volumes/" + parts[1]) else { return nil }
    return String(parts[1])
  }
  /// The folders the catalogue scans and `PathPolicy(.readSound)` allows: Chris's list once he has edited it in
  /// Edit Better › Sound Folders…, else the defaults. A missing folder stays on the list (never forgotten).
  public static var folders: [String] {
    get { (UserDefaults.standard.array(forKey: defaultsKey) as? [String]) ?? defaultFolders }
    set { UserDefaults.standard.set(newValue, forKey: defaultsKey); invalidate() }
  }

  // MARK: SF-01 scan (header reads only; no decoding at scan time)

  /// Scans `folders` recursively. Never throws: a folder that isn't there is listed in `missing` and skipped.
  public static func scan(_ folders: [String]) -> SoundScan {
    let t0 = Date()
    var entries: [SoundEntry] = [], missing: [String] = [], seen = 0, paths = Set<String>()
    let fm = FileManager.default
    for root in folders {
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue,
        let walker = fm.enumerator(at: URL(fileURLWithPath: root, isDirectory: true), includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey], options: [])
      else { missing.append(root); continue }
      var candidates: [String: [URL]] = [:]   // folder + lowercased stem → files (the .wav/.mp3 twin rule)
      for case let url as URL in walker {
        let name = url.lastPathComponent
        if name == "__MACOSX" { walker.skipDescendants(); continue }
        if name.hasPrefix(".") { if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { walker.skipDescendants() }; continue }
        guard extensions.contains(url.pathExtension.lowercased()), (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
        seen += 1
        let key = url.deletingLastPathComponent().path + "/" + url.deletingPathExtension().lastPathComponent.lowercased()
        candidates[key, default: []].append(url)
      }
      var found: [SoundEntry] = []
      for (_, twins) in candidates {
        let ranked = twins.sorted { a, b in
          let ra = extensions.firstIndex(of: a.pathExtension.lowercased()) ?? 99, rb = extensions.firstIndex(of: b.pathExtension.lowercased()) ?? 99
          return ra == rb ? a.path < b.path : ra < rb
        }
        // The preferred twin wins; if its header can't be read, the next one stands in.
        for url in ranked {
          guard let entry = entry(url, root: root), !paths.contains(entry.path) else { continue }
          paths.insert(entry.path); found.append(entry); break
        }
      }
      entries += found.sorted { $0.path < $1.path }
    }
    return SoundScan(entries: entries, missing: missing, seconds: Date().timeIntervalSince(t0), filesSeen: seen)
  }
  /// Header facts through Core Audio's file reader (format + estimated duration: no decode of the audio data).
  static func entry(_ url: URL, root: String) -> SoundEntry? {
    var file: AudioFileID?
    guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr, let file else { return nil }
    defer { AudioFileClose(file) }
    var format = AudioStreamBasicDescription(), size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    guard AudioFileGetProperty(file, kAudioFilePropertyDataFormat, &size, &format) == noErr else { return nil }
    var duration: Float64 = 0; size = UInt32(MemoryLayout<Float64>.size)
    guard AudioFileGetProperty(file, kAudioFilePropertyEstimatedDuration, &size, &duration) == noErr else { return nil }
    // Compressed files (mp3/m4a) carry a packet table in the header: the exact playable frames without the encoder's
    // priming and padding (measured 10/7: estimated 0.679 s vs 28,574 valid frames = 0.648 s = ffprobe's duration).
    var table = AudioFilePacketTableInfo(); size = UInt32(MemoryLayout<AudioFilePacketTableInfo>.size)
    if AudioFileGetProperty(file, kAudioFilePropertyPacketTableInfo, &size, &table) == noErr, table.mNumberValidFrames > 0 {
      duration = Double(table.mNumberValidFrames) / format.mSampleRate
    }
    guard duration.isFinite, duration > 0, duration <= maxSeconds, format.mChannelsPerFrame > 0, format.mSampleRate > 0 else { return nil }
    let stem = url.deletingPathExtension().lastPathComponent
    let relative = url.deletingLastPathComponent().path.dropFirst(root.count)
    let folderText = URL(fileURLWithPath: root).lastPathComponent + "/" + relative
    return SoundEntry(id: id(url.path), path: url.path, name: stem, root: root, nameWords: words(stem), folderWords: words(folderText),
      seconds: duration, channels: Int(format.mChannelsPerFrame), sampleRate: format.mSampleRate)
  }
  /// A stable catalogue id: the first 16 hex digits of the path's SHA-256.
  public static func id(_ path: String) -> String { SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16).description }
  public static func words(_ text: String) -> [String] {
    text.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
  }
  /// Foreman notes item 2: plain words, never an error.
  /// `<Library>/Sounds` is an optional default that exists only once Chris makes it: absent = quiet (no status line).
  public static var librarySounds: String? { LibraryLocator.shared.location?.appendingPathComponent("Sounds").path }
  public static func status(missing: [String]) -> String? {
    let missing = missing.filter { $0 != librarySounds }
    guard !missing.isEmpty else { return nil }
    return missing.map { folder in
      let name = URL(fileURLWithPath: folder).lastPathComponent
      return offlineDrive(folder).map { "Sound folder “\(name)” is on the drive “\($0)”, which isn't connected" } ?? "Sound folder “\(name)” isn't available"
    }
      .joined(separator: "; ")
  }

  // MARK: the cached scan (fix round 1: ONE shared background scan; a stat per folder per read; never per search)

  /// One folder's last scan. `stale` = the folder was found missing after it was scanned (rescan it when it returns).
  private struct Record { var scan: SoundScan; var stale = false }
  private struct Cache { var folders: [String] = []; var records: [String: Record] = [:]; var epoch: UInt64 = 0 }
  private static let lock = NSLock()
  nonisolated(unsafe) private static var cache = Cache()
  /// The ONE scan in flight (every caller awaits it: warm(), search, placement, the Sound Folders sheet).
  nonisolated(unsafe) private static var inFlight: (id: UUID, task: Task<Void, Never>)?
  /// Check-only seam: replaces the folder walk (so a check can slow it down or count it). Never set by the app.
  nonisolated(unsafe) public static var scannerForChecks: (@Sendable ([String]) -> SoundScan)?

  /// Drops every folder's scan (Sound Folders changed).
  public static func invalidate() { lock.withLock { cache = Cache(epoch: cache.epoch &+ 1); last = nil } }
  /// Is the folder there right now? One stat; never reads any audio (drive unplugged = false).
  static func isFolder(_ path: String) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
  }
  /// The catalogue as of NOW: each folder's cached scan if the folder is there (one stat each), its entries left out
  /// with the plain status if it isn't. Only folders never scanned, or back after being missing, are (re)scanned, in
  /// ONE shared background task. Never blocks the main thread.
  public static func currentAsync() async -> SoundScan {
    // The stats and the wait run off the caller's thread too (a sleeping drive can be slow even to stat).
    let scan = await Task.detached(priority: .userInitiated) { await read() }.value
    lock.withLock { last = (scan.folders, scan.scan) }
    return scan.scan
  }
  private static func read() async -> (folders: [String], scan: SoundScan) {
    while true {
      let list = folders
      let present = Set(list.filter(isFolder))
      enum Next { case ready(([String], SoundScan)), wait(Task<Void, Never>) }
      let next: Next = lock.withLock {
        if cache.folders != list { cache = Cache(folders: list, epoch: cache.epoch &+ 1) }
        for f in list where !present.contains(f) { cache.records[f]?.stale = true }   // gone since its scan
        let need = list.filter { present.contains($0) && (cache.records[$0] == nil || cache.records[$0]!.stale) }
        if need.isEmpty { return .ready((list, compose(list, present: present))) }
        if let f = inFlight { return .wait(f.task) }
        let id = UUID(), epoch = cache.epoch, scanner = scannerForChecks ?? { scan($0) }
        let task = Task.detached(priority: .utility) {
          let fresh = scanner(need)
          lock.withLock {
            if cache.epoch == epoch {
              // A folder that is there but can't be listed is recorded as missing (retried when it comes back).
              for (i, f) in need.enumerated() {   // the scan's cost is carried by its first folder (sums stay right)
                cache.records[f] = Record(scan: SoundScan(entries: fresh.entries.filter { $0.root == f }, missing: fresh.missing.contains(f) ? [f] : [],
                  seconds: i == 0 ? fresh.seconds : 0, filesSeen: i == 0 ? fresh.filesSeen : 0))
              }
            }
            if inFlight?.id == id { inFlight = nil }
          }
        }
        inFlight = (id, task)
        return .wait(task)
      }
      switch next {
      case .ready(let result): return (folders: result.0, scan: result.1)
      case .wait(let task): await task.value   // then read again: the cache now holds what was missing
      }
    }
  }
  nonisolated(unsafe) private static var last: (folders: [String], scan: SoundScan)?
  /// The catalogue as the last read left it, for the current folder list (nil until a read returns). No disk access
  /// at all, so it is safe on the main thread.
  public static func cachedScan() -> SoundScan? {
    let list = folders
    return lock.withLock { last.flatMap { $0.folders == list ? $0.scan : nil } }
  }
  /// Folder order; a path listed by an earlier folder wins (nested folders). Call under `lock`.
  private static func compose(_ list: [String], present: Set<String>) -> SoundScan {
    var out = SoundScan(entries: [], missing: [], seconds: 0, filesSeen: 0), seen = Set<String>()
    for f in list {
      guard let r = cache.records[f], r.scan.missing.isEmpty else { out.missing.append(f); continue }
      if !present.contains(f) { out.missing.append(f); out.offline += r.scan.entries; continue }
      for e in r.scan.entries where !seen.contains(e.path) { seen.insert(e.path); out.entries.append(e) }
      out.seconds += r.scan.seconds; out.filesSeen += r.scan.filesSeen
    }
    return out
  }
  public static func warm() { Task.detached(priority: .utility) { _ = await currentAsync() } }
  /// What Edit Better › Sound Folders… says about each folder: its sound count, or the plain "isn't connected" line.
  public static func lines(_ scan: SoundScan, folders: [String]) -> [String] {
    folders.map { folder in
      if scan.missing.contains(folder) { return folder + "  —  " + (status(missing: [folder]) ?? "not created yet") }
      let n = scan.entries.filter { $0.root == folder }.count
      return folder + "  —  \(n) sound\(n == 1 ? "" : "s")"
    }
  }
  public static let scanningText = "Scanning…"
  /// The Sound Folders sheet's text, returned AT ONCE with no disk access: the last read, else "Scanning…" per
  /// folder. A fresh read (a stat per folder; a scan only if needed, the shared one) runs in the background and
  /// `update` gets its text. Never scans on the caller's (main) thread.
  @MainActor public static func sheetText(update: @escaping @MainActor (String) -> Void) -> String {
    let list = folders
    Task { @MainActor in
      let scan = await currentAsync()
      update(lines(scan, folders: list).joined(separator: "\n"))
    }
    if let scan = cachedScan() { return lines(scan, folders: list).joined(separator: "\n") }
    return list.map { $0 + "  —  " + scanningText }.joined(separator: "\n")
  }

  // MARK: SF-02 search

  /// Synonym groups exactly as SF-02 writes them (pop and click are NOT synonyms).
  public static let synonyms: [Set<String>] = [["whoosh", "swoosh", "swish", "swipe"], ["hit", "impact"]]
  static func expand(_ word: String) -> Set<String> { synonyms.first { $0.contains(word) } ?? [word] }
  /// Entries ranked by word overlap: a query word (or its synonym) in the file name counts 2, in a folder name 1.
  /// Ties: shorter name first, then path. Zero-overlap entries are left out.
  public static func rank(_ query: String, in entries: [SoundEntry], max: Int) -> [(SoundEntry, Int)] {
    let wanted = Array(Set(words(query))).sorted()
    guard !wanted.isEmpty else { return [] }
    let scored: [(SoundEntry, Int)] = entries.map { e in
      let name = Set(e.nameWords), folder = Set(e.folderWords)
      return (e, wanted.reduce(0) { sum, w in let set = expand(w); return sum + (!set.isDisjoint(with: name) ? 2 : !set.isDisjoint(with: folder) ? 1 : 0) })
    }
    return Array(scored.filter { $0.1 > 0 }.sorted { a, b in
      a.1 != b.1 ? a.1 > b.1 : a.0.name.count != b.0.name.count ? a.0.name.count < b.0.name.count : a.0.path < b.0.path
    }.prefix(Swift.max(0, max)))
  }
  /// Step-0 API (kept; fix round 1: awaits the shared scan instead of scanning on the caller's thread).
  public static func search(_ query: String, max: Int) async throws -> [[String: Any]] {
    rank(query, in: await currentAsync().entries, max: max).map { var r = $0.0.reply; r["score"] = $0.1; return r }
  }

  // MARK: SF-03 peak (at placement, never at scan time)

  /// The loudest sample's FIRST occurrence (absolute value, any channel) as a frame index at the file's sample rate.
  public static func peak(_ url: URL) throws -> (frame: Int64, sampleRate: Double) {
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
    let rate = file.processingFormat.sampleRate, channels = Int(file.processingFormat.channelCount)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65536) else { throw EditError.invalid("peak_failed") }
    var best: Float = -1, bestFrame: Int64 = 0, base: Int64 = 0
    while file.framePosition < file.length {
      try file.read(into: buffer, frameCount: AVAudioFrameCount(min(65536, file.length - file.framePosition)))
      let n = Int(buffer.frameLength)
      if n == 0 { break }
      guard let data = buffer.floatChannelData else { throw EditError.invalid("peak_failed") }
      for i in 0..<n {
        var m: Float = 0
        for c in 0..<channels { m = Swift.max(m, abs(data[c][i])) }
        if m > best { best = m; bestFrame = base + Int64(i) }
      }
      base += Int64(n)
    }
    guard best >= 0 else { throw EditError.invalid("peak_failed: the sound is empty") }
    return (bestFrame, rate)
  }
  public static func peakTime(_ url: URL) throws -> Time {
    let p = try peak(url)
    guard p.sampleRate == p.sampleRate.rounded(), p.sampleRate > 0, p.sampleRate <= Double(Int32.max) else { throw EditError.invalid("peak_failed: odd sample rate") }
    return try Time(p.frame, Int32(p.sampleRate))
  }

  // MARK: SF-03 placement

  /// The first free lane BELOW the storyline (lane ≤ −1) where nothing connected overlaps [at, at + duration).
  public static func freeLaneBelow(in sequence: Sequence, at: Time, duration: Time) throws -> Int {
    var busy: [Int: [(Time, Time)]] = [:]
    var start = Time.zero
    for item in sequence.items {
      for c in item.connected where c.lane < 0 {
        let s = try start + c.anchor
        busy[c.lane, default: []].append((s, try s + c.item.duration))
      }
      start = try start + item.duration
    }
    let end = try at + duration
    var lane = -1
    while busy[lane]?.contains(where: { $0.0 < end && at < $0.1 }) == true { lane -= 1 }
    return lane
  }
  public enum Align: String, Sendable { case start, peak }
  /// The ONE placement both hand and Claude reach: `SoundEdits.place` (step 0's builder: `.addAssets` if new +
  /// `.connect`), on the given lane or the first free lane below, role Effects unless the asset already is. `align
  /// .peak` puts the peak (`peak` = its time inside the file) on `at` to the nearest frame: positions and in-points are
  /// whole frames in a project (Model validation), so the peak lands within half a frame of `at` (see STATUS, SF-C2).
  public static func placement(asset: Asset, at: Time, align: Align, peak: Time?, volumeDB: Double, lane: Int?, project: Project) throws -> EditOperation {
    let rate = project.settings.frameRate
    guard asset.kind == .audioOnly else { throw EditError.invalid("not_a_sound: that file has pictures; place_sound takes audio files") }
    var start = try rate.floor(at), trim = Time.zero
    if align == .peak {
      guard let peak else { throw EditError.invalid("peak_failed") }
      let half = try rate.frame.scaled(by: 1, over: 2)
      if peak <= at { start = try rate.floor(try at - peak + half) }
      else { start = .zero; trim = try rate.floor(try peak - at + half) }   // the peak would fall before 0: trim the head
    }
    let full = try TimelineItem.clip(asset, rate: rate)
    guard trim < full.duration else { throw EditError.invalid("out_of_bounds: the sound's peak is too far into the file for that time") }
    let duration = try rate.floor(try asset.duration - trim)
    let seq = try Editor.current(project)
    let resolved = try lane ?? freeLaneBelow(in: seq, at: start, duration: duration)
    guard resolved < 0 else { throw EditError.invalid("out_of_bounds: sounds go below the storyline (lane -1 or lower)") }
    let op = try SoundEdits.place(asset, at: start, lane: resolved, align: .start, volume: volumeDB, project: project)
    guard case .named(let title, .batch(let ops)) = op else { return op }
    return .named(title, .batch(ops.map { child in
      guard case .connect(var item, let t, let l) = child else { return child }
      if case .asset(var clip) = item.content {
        if asset.role != .effects { clip.roleOverride = .effects }
        if trim > .zero { clip.sourceIn = trim; item.duration = duration }
        item.content = .asset(clip)
      }
      return .connect(item, at: t, lane: l)
    }))
  }
}

/// The `sounds_search` / `place_sound` rows of `MediaCommandRouter` (lane 3c).
@MainActor public enum SoundCommands {
  public static let names: Set<String> = ["sounds_search", "place_sound"]
  /// Check-only (fix round 1): runs on the main actor while `place_sound`'s peak decode is in flight (after the
  /// import), like `WorkspaceCommands.measureInFlightHookForChecks`. Never set by the app.
  public static var inFlightHookForChecks: (@MainActor () async -> Void)?

  public static func route(_ q: [String: Any], ctx: StepThreeContext) -> StepThreeRoute {
    let cmd = q["cmd"] as? String ?? ""
    do {
      switch cmd {
      case "sounds_search":
        guard let query = q["query"] as? String, !query.trimmingCharacters(in: .whitespaces).isEmpty else { throw ColorCommandError("bad_request", "query is required") }
        let max = try maxValue(q["max"])
        return .async {
          let scan = await SoundCatalogue.currentAsync()
          let hits = SoundCatalogue.rank(query, in: scan.entries, max: max)
          var reply: [String: Any] = ["sounds": hits.map { var r = $0.0.reply; r["score"] = $0.1; return r }, "count": hits.count, "catalogue": scan.entries.count]
          if let status = scan.status { reply["status"] = status }
          return .reply(reply)
        }
      case "place_sound":
        if let s = q["stretch"], !(s is NSNull) { throw ColorCommandError("stretch_not_available", "Speed changes come in a later round") }
        guard let sound = q["sound"] as? String, !sound.isEmpty else { throw ColorCommandError("bad_request", "sound (a sounds_search id or a file path) is required") }
        let align = try alignValue(q["align"])
        let volume = try volumeValue(q["volume_db"])
        let lane = try laneValue(q["lane"])
        let at = try atTime(q["at"], ctx: ctx)
        guard let host = ctx.host else { return .error(code: "not_available", message: "Sounds need the Edit Better window") }
        // Fix round 1 (Sol HIGH): bind the target BEFORE any await: the document generation + edit revision (the panel's
        // own convention, `CaptionCommandRouter.stamp`, as `fix_words` uses it) and the open timeline's path.
        let bound = CaptionCommandRouter.stamp(host), boundPath = host.s3SequencePath
        return .async {
          let url = try await resolve(sound)
          try PathPolicy.current(project: host.s3Project, package: host.s3Package).check(url, for: .readSound)
          guard FileManager.default.fileExists(atPath: url.path) else {
            throw ColorCommandError("sound_offline", SoundCatalogue.offlineDrive(url.path).map { "That sound is on the drive “\($0)”, which isn't connected" } ?? "That sound file isn't there any more")
          }
          let existing = host.s3Project.assets.first(where: { $0.path == url.path })
          let imported = existing == nil ? try await host.s3Import(url, purpose: .readSound) : nil   // PathPolicy again inside (shared door)
          let decode = align == .peak ? Task.detached(priority: .userInitiated) { try SoundCatalogue.peakTime(url) } : nil
          if let hook = inFlightHookForChecks { await hook() }
          let peak = try await decode?.value
          // Re-check on the main actor with NO suspension before the dispatcher applies (as `fix_words` and
          // `placeWhenRendered` do): another project → `document_changed`; another timeline → `sequence_changed`;
          // nothing is placed anywhere. An edit on the SAME timeline meanwhile → `at` is read again on it (once).
          let now = CaptionCommandRouter.stamp(host)
          if now.generation != bound.generation { return .error(code: "document_changed", message: "Another project was opened while I got the sound ready; nothing was placed.") }
          if host.s3SequencePath != boundPath { return .error(code: "sequence_changed", message: "You switched timelines while I got the sound ready; nothing was placed. Ask again on this timeline.") }
          var target = at
          if now.revision != bound.revision {
            var fresh = ctx; fresh.project = host.s3Project; fresh.sequencePath = host.s3SequencePath
            target = try atTime(q["at"], ctx: fresh)
          }
          let project = host.s3Project
          // The project's asset for that file now (an undo meanwhile may have removed it: then the one we hold, added again).
          guard let asset = project.assets.first(where: { $0.path == url.path }) ?? imported ?? existing else { throw ColorCommandError("edit_refused", "The sound could not be imported. Nothing was changed.") }
          let op = try SoundCatalogue.placement(asset: asset, at: target, align: align, peak: peak, volumeDB: volume, lane: lane, project: project)
          var trial = try Editor(project)
          do { try trial.apply(op) } catch { throw ColorCommandError("edit_refused", "\(error) Nothing was changed.") }
          var r = reply(op, asset: asset, peak: peak, at: target)
          // The lane the clip actually lands on after the Editor's own rules (the reply never says a lane it isn't on).
          if let id = (r["item"] as? String).flatMap(UUID.init(uuidString:)), let placed = SoundCommands.connected(id, in: try Editor.current(trial.project)) { r["lane"] = placed.lane }
          return .apply(op, reply: r)
        }
      default: return .error(code: "bad_request", message: "Unknown sound command")
      }
    } catch let e as ColorCommandError { return .error(code: e.code, message: e.message) }
    catch { return typed(error) }
  }

  static func connected(_ id: UUID, in seq: Sequence) -> ConnectedItem? {
    for item in seq.items { if let c = item.connected.first(where: { $0.item.id == id }) { return c } }
    return nil
  }
  static func typed(_ error: Error) -> StepThreeRoute {
    if let e = error as? ColorCommandError { return .error(code: e.code, message: e.message) }
    if case EditError.invalid(let m) = error {
      let code = m.split(separator: ":").first.map(String.init) ?? "invalid"
      let known: Set<String> = ["path_not_allowed", "not_a_sound", "peak_failed", "out_of_bounds", "unknown_sound", "sound_offline"]
      return .error(code: known.contains(code) ? code : "invalid", message: m)
    }
    return .error(code: "invalid", message: String(describing: error))
  }
  /// A catalogue id (from `sounds_search`) or a file path; a path must pass `PathPolicy(.readSound)` (checked on import).
  static func resolve(_ sound: String) async throws -> URL {
    if sound.hasPrefix("/") || sound.hasPrefix("file:") {
      guard let url = sound.hasPrefix("file:") ? URL(string: sound) : URL(fileURLWithPath: sound), url.isFileURL else { throw ColorCommandError("path_not_allowed", "Not a file path") }
      return url.standardizedFileURL
    }
    let scan = await SoundCatalogue.currentAsync()
    if !scan.entries.contains(where: { $0.id == sound }), let gone = scan.offline.first(where: { $0.id == sound }) {
      throw ColorCommandError("sound_offline", SoundCatalogue.offlineDrive(gone.root).map { "That sound is on the drive “\($0)”, which isn't connected" } ?? "That sound's folder (“\(URL(fileURLWithPath: gone.root).lastPathComponent)”) isn't available")
    }
    guard let entry = scan.entries.first(where: { $0.id == sound }) else {
      throw ColorCommandError("unknown_sound", "No sound with that id\(scan.status.map { " (" + $0 + ")" } ?? ""); use sounds_search")
    }
    return URL(fileURLWithPath: entry.path)
  }
  static func reply(_ op: EditOperation, asset: Asset, peak: Time?, at: Time) -> [String: Any] {
    var r: [String: Any] = ["asset": asset.id.uuidString, "file": asset.path, "role": "effects"]
    if case .named(_, .batch(let ops)) = op {
      for case .connect(let item, let t, let lane) in ops {
        r["item"] = item.id.uuidString; r["at"] = t.cmTime.seconds; r["lane"] = lane; r["seconds"] = item.duration.cmTime.seconds
        if case .asset(let clip) = item.content, clip.sourceIn > .zero { r["trimmed_head"] = clip.sourceIn.cmTime.seconds }
        if let peak, let landed = try? t + peak - ((item.content.assetClip?.sourceIn) ?? .zero) {
          r["peak_in_file"] = peak.cmTime.seconds; r["peak_lands_at"] = landed.cmTime.seconds; r["asked_at"] = at.cmTime.seconds
        }
      }
    }
    return r
  }

  // MARK: values

  static func maxValue(_ value: Any?) throws -> Int {
    guard let value, !(value is NSNull) else { return 20 }
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue == n.doubleValue.rounded(), (1...100).contains(n.intValue) else {
      throw ColorCommandError("out_of_bounds", "max is 1 to 100")
    }
    return n.intValue
  }
  static func alignValue(_ value: Any?) throws -> SoundCatalogue.Align {
    guard let value, !(value is NSNull) else { return .start }
    guard let s = value as? String, let a = SoundCatalogue.Align(rawValue: s) else { throw ColorCommandError("bad_request", "align is \"start\" or \"peak\"") }
    return a
  }
  static func volumeValue(_ value: Any?) throws -> Double {
    guard let value, !(value is NSNull) else { return 0 }
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite, (-96...12).contains(n.doubleValue) else {
      throw ColorCommandError("out_of_bounds", "volume_db is -96 to 12")
    }
    return n.doubleValue
  }
  static func laneValue(_ value: Any?) throws -> Int? {
    guard let value, !(value is NSNull) else { return nil }
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue == n.doubleValue.rounded(), (-99...(-1)).contains(n.intValue) else {
      throw ColorCommandError("out_of_bounds", "lane is -1 to -99 (sounds go below the storyline)")
    }
    return n.intValue
  }
  /// Every SF-03 `at` form: seconds | "playhead" | "HH:MM:SS:FF" | {word, occurrence?} | {item, edge} | {edit: [a, b]}.
  static func atTime(_ value: Any?, ctx: StepThreeContext) throws -> Time {
    return try MotionGraphicActions.atTime(value, ctx: ctx)
  }
}

private extension ItemContent {
  var assetClip: AssetClip? { if case .asset(let c) = self { return c }; return nil }
}
