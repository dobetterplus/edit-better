@preconcurrency import AVFoundation
import Darwin
import Foundation

// Transcription (TR-01..07): MLX large-v3-turbo text + WhisperX alignment, or legacy WhisperX, under P6 as a
// JobCenter job: the clip's encoded dialogue tracks get a stable v2 fingerprint, then are decoded once,
// summed to mono and resampled to 16 kHz 16-bit WAV in
// `<Library>/Caches/Transcribe/<job>/`, transcribed, parsed (TR-03), run through the vocabulary replace table (P6),
// and committed HISTORYLESS with its media verification (`.verifyTranscriptMedia` + `.transcript`, one batch) through
// `JobCenter.commit` with the job's binding (R1-003). The job folder is deleted afterwards, pass, fail or cancel.
//
// Launch: `ToolSandbox.run` (frozen, S0-B) returns only after exit and can't be cancelled, and TR-01 needs live
// progress and a cancel that kills the whole process group. So the launch here uses ToolSandbox's OWN generators
// verbatim (`ToolSandbox.sandboxExec`, `.profile(for:)`, `.environment(for:)`, cwd = the job folder), spawned with
// posix_spawn in a new process group at utility QoS; there is no unsandboxed path (HOOK request in STATUS: move this
// launcher into ToolSandbox as `runStreaming`).

/// One row of the vocabulary REPLACE pass (P6: large-v3 writes "Do Better" even with the prompt). Matching is
/// word-by-word and IGNORES CAPITALS (Chris 11/2: turbo writes "do better"; every spoken "do better" becomes DoBetter),
/// ignoring punctuation around each word; the replaced word keeps the first word's leading and the last word's trailing marks.
public struct CaptionReplacement: Codable, Sendable, Equatable, Hashable {
  public var from: String, to: String
  public init(from: String, to: String) { self.from = from; self.to = to }
  public var fromWords: [String] { from.split(whereSeparator: \.isWhitespace).map(String.init) }
  /// Seeded from TR-04's vocabulary: every one-word term with an inner capital ("DoBetter", "HyperFrames", "CapCut")
  /// gets the split spelling the recognizer writes ("Do Better" → "DoBetter").
  public static func seeded(from vocabulary: [String]) -> [CaptionReplacement] {
    var rows: [CaptionReplacement] = []
    for term in vocabulary where !term.contains(where: \.isWhitespace) {
      var parts: [String] = [], current = ""
      var previous: Character?
      for c in term {
        if c.isUppercase, let p = previous, p.isLowercase { parts.append(current); current = "" }
        current.append(c); previous = c
      }
      parts.append(current)
      if parts.count > 1 { rows.append(CaptionReplacement(from: parts.joined(separator: " "), to: term)) }
    }
    for term in vocabulary { rows += (misheard[term] ?? []).map { CaptionReplacement(from: $0, to: term) } }
    return rows
  }
  /// How the recognizer writes a vocabulary term it gets wrong (Chris 11/2: captions must say "Claude Peer"). The term
  /// itself is listed so a lowercase "claude peer" gets its capitals.
  static let misheard = ["Claude Peer": ["Clawed Pier", "Claude Pier", "Clawed Peer", "Claude Peer"]]
}

public struct TranscriptionSettings: Sendable, Equatable {
  public static let defaultVocabulary = ["Edit Better", "Claude", "HyperFrames", "Final Cut", "CapCut", "LUT", "V-Log"]
  /// TRANSCRIBE-FAST: turbo text on Metal, then the existing WhisperX word aligner.
  public static let defaultModel = "large-v3-turbo"
  public static let models = [defaultModel, "large-v3", "small.en"]
  /// P6 bake-off: large-v3 peaked at 9.4 GB (job tree, run 1) and 8.7 GB (run 2). A transcription starts only when at
  /// least this much memory is available (free + inactive + purgeable + speculative): 9.4 GB + 0.6 GB.
  public static let defaultMemoryNeeded: UInt64 = 10_000_000_000
  public static let vocabularyKey = "EditBetterCaptionsVocabulary", replaceKey = "EditBetterCaptionsReplace"
  public static let pathKey = "EditBetterWhisperXPath", modelKey = "EditBetterWhisperXModel"
  /// Optional: "builtin" or "whisper" names the captions engine outright (a setting, or `EDITBETTER_CAPTIONS_ENGINE` in test runs).
  public static let engineKey = "EditBetterCaptionsEngine"

  public var executable: String
  public var mlxExecutable: String
  public var model: String
  public var vocabulary: [String]
  public var replacements: [CaptionReplacement]
  /// `<Library>/Caches/Transcribe`
  public var cacheRoot: URL
  public var home: String
  public var memoryNeeded: UInt64
  public var timeout: Double
  /// nil = pick automatically (`usesBuiltIn`).
  public var engine: String?
  /// Captions engine (12/19/2026): the Whisper transcriber wherever it is installed, otherwise the Mac's built-in speech,
  /// so captions work with nothing to install. A named engine wins.
  public var usesBuiltIn: Bool {
    switch engine {
    case "builtin": return true
    case "whisper": return false
    default: return !FileManager.default.isExecutableFile(atPath: executable) && BuiltInTranscriber.isAvailable
    }
  }
  public init(executable: String, model: String = defaultModel, vocabulary: [String] = defaultVocabulary, replacements: [CaptionReplacement]? = nil,
    cacheRoot: URL, home: String = NSHomeDirectory(), memoryNeeded: UInt64 = defaultMemoryNeeded, timeout: Double = 3 * 3600,
    mlxExecutable: String? = nil, engine: String? = nil) {
    self.executable = executable; self.model = model; self.vocabulary = vocabulary; self.engine = engine
    self.mlxExecutable = mlxExecutable ?? Self.transcriberFolder(home: home) + "/.venv-mlx/bin/mlx_whisper"
    self.replacements = replacements ?? CaptionReplacement.seeded(from: vocabulary)
    self.cacheRoot = cacheRoot; self.home = home; self.memoryNeeded = memoryNeeded; self.timeout = timeout
  }
  /// Where the transcriber installs live: `~/Library/Application Support/Edit Better/Transcriber` (tools/install-captions.sh).
  /// An earlier install kept them in ~/Projects/Video Editor/scripts; that folder is still used when present.
  public static func earlierTranscriberFolder(home: String) -> String { home + "/Projects/Video Editor/scripts" }
  public static func transcriberFolder(home: String = NSHomeDirectory()) -> String {
    let earlier = earlierTranscriberFolder(home: home)
    return FileManager.default.fileExists(atPath: earlier + "/.venv-mlx") || FileManager.default.fileExists(atPath: earlier + "/.venv") ? earlier
      : home + "/Library/Application Support/Edit Better/Transcriber"
  }
  /// tools/install-captions.sh puts both programs in one environment (`.venv-mlx`); the earlier install kept WhisperX in its own (`.venv`).
  public static func defaultExecutable(home: String = NSHomeDirectory()) -> String {
    let folder = transcriberFolder(home: home)
    return folder + (folder == earlierTranscriberFolder(home: home) ? "/.venv/bin/whisperx" : "/.venv-mlx/bin/whisperx")
  }
  /// The app's settings: preferences (TR-01 `EditBetterWhisperXPath`, TR-04 vocabulary + replace table), and the
  /// test-only `EDITBETTER_WHISPERX_PATH` (checks and drives point the app at `Fixtures/whisperx-fake.sh`).
  public static func current(library: URL?, defaults: UserDefaults = .standard, environment: [String: String] = ProcessInfo.processInfo.environment) -> TranscriptionSettings {
    let home = NSHomeDirectory()
    let path = environment["EDITBETTER_WHISPERX_PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? defaults.string(forKey: pathKey) ?? defaultExecutable(home: home)
    let model = defaults.string(forKey: modelKey).flatMap { models.contains($0) ? $0 : nil } ?? defaultModel
    let vocabulary = (defaults.array(forKey: vocabularyKey) as? [String]).map { $0.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty } } ?? defaultVocabulary
    let rows = (defaults.array(forKey: replaceKey) as? [[String]])?.compactMap { $0.count == 2 && !$0[0].isEmpty ? CaptionReplacement(from: $0[0], to: $0[1]) : nil }
    let root = (library ?? URL(fileURLWithPath: NSTemporaryDirectory())).appendingPathComponent("Caches/Transcribe")
    return TranscriptionSettings(executable: path, model: model, vocabulary: vocabulary, replacements: rows, cacheRoot: root, home: home,
      mlxExecutable: environment["EDITBETTER_MLX_PATH"].flatMap { $0.isEmpty ? nil : $0 },
      engine: (environment["EDITBETTER_CAPTIONS_ENGINE"] ?? defaults.string(forKey: engineKey)).flatMap { ["builtin", "whisper"].contains($0) ? $0 : nil })
  }
  /// The sandbox tool for a run: the recorded P6 install for the default path; any other WhisperX (or the check fake)
  /// gets the same profile with ITS folder as the readable install (venv = the executable's `bin/..`, or its folder).
  public func tool(wav: String, executable path: String? = nil) -> SandboxedTool.WhisperX {
    let executable = path ?? self.executable
    if executable == Self.earlierTranscriberFolder(home: home) + "/.venv/bin/whisperx" { return .p6(home: home, wav: wav) }
    // The sandbox matches REAL paths (/private/var/…): resolve with realpath, never resolvingSymlinksInPath.
    let exe = URL(fileURLWithPath: PathPolicy.real(executable) ?? executable)
    let folder = exe.deletingLastPathComponent()
    let venv = folder.lastPathComponent == "bin" ? folder.deletingLastPathComponent() : folder
    let python = (try? FileManager.default.destinationOfSymbolicLink(atPath: venv.appendingPathComponent("bin/python3").path))
      .map { URL(fileURLWithPath: $0, relativeTo: venv.appendingPathComponent("bin")).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().path } ?? venv.path
    return SandboxedTool.WhisperX(executable: exe.path, venv: venv.path, python: python, wav: wav)
  }
  /// Use an already downloaded snapshot, so transcription never tries the network.
  public var turboModelPath: String? {
    let cache = home + "/.cache/huggingface/hub/models--mlx-community--whisper-large-v3-turbo"
    guard let revision = try? String(contentsOfFile: cache + "/refs/main", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
      !revision.isEmpty, revision.allSatisfy(\.isHexDigit) else { return nil }
    let path = cache + "/snapshots/" + revision
    guard ["config.json", "weights.safetensors"].allSatisfy({ FileManager.default.isReadableFile(atPath: path + "/" + $0) }) else { return nil }
    return path
  }
}

/// A transcription request failed before or while running, in Chris's words (TR-06). `code` is the command error.
public struct TranscriptionFailure: Error, CustomStringConvertible, Equatable {
  public var code: String, message: String
  public init(_ code: String, _ message: String) { self.code = code; self.message = message }
  public var description: String { message }
}

// MARK: - pure pieces (TR-01 arguments, TR-03 parse, P6 replace)

public enum TranscriptionEngine {
  /// TR-01, exactly.
  public static func arguments(wav: String, model: String, outputDir: String, vocabulary: [String]) -> [String] {
    [wav, "--model", model == TranscriptionSettings.defaultModel ? "large-v3" : model, "--device", "cpu", "--compute_type", "int8", "--language", "en", "--output_format", "json",
     "--output_dir", outputDir, "--suppress_numerals", "--initial_prompt", vocabulary.joined(separator: ", "), "--print_progress", "True"]
  }
  public static func turboArguments(wav: String, modelPath: String, outputDir: String, vocabulary: [String]) -> [String] {
    [wav, "--model", modelPath, "--language", "en", "--word-timestamps", "True", "--condition-on-previous-text", "False", "--output-format", "json", "--output-dir", outputDir,
      "--initial-prompt", vocabulary.joined(separator: ", "), "--verbose", "False"]
  }
  /// Same alignment as the CH probe, using today's install and word-timestamp JSON shape.
  public static let alignScript = """
  import sys, json, whisperx
  audio = whisperx.load_audio(sys.argv[1])
  with open(sys.argv[2]) as f: segments = json.load(f)["segments"]
  model, meta = whisperx.load_align_model(language_code="en", device="cpu")
  print("Progress: 0", flush=True)
  result = whisperx.align([{"start":s["start"], "end":s["end"], "text":s["text"]} for s in segments], model, meta, audio, "cpu", return_char_alignments=False, print_progress=True)
  with open(sys.argv[3], "w") as f: json.dump({"segments":result["segments"]}, f)
  """
  public static func missingMessage(_ path: String) -> String { "Captions need WhisperX, which wasn't found at \(path). Locate…" }

  struct Raw { var text: String; var start: Int64?; var end: Int64?; var score: Double? }
  static func ms(_ value: Any?) -> Int64? {
    guard let n = value as? NSNumber, !(n is Bool) || CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    let s = n.doubleValue
    guard s.isFinite, s >= 0, s < 1e9 else { return nil }
    return Int64((s * 1000).rounded(.toNearestOrAwayFromZero))
  }
  /// TR-03: `segments[].words[] {word, start, end, score}`; empty words dropped; ids 0..n−1; untimed words get times
  /// interpolated between their timed neighbours BY CHARACTER COUNT (`timed: false`); times at 1/1000 s. Then the
  /// replace pass, then ids. Starts are made strictly increasing (+1 ms) and ends clamped to the media's duration, so
  /// the result always validates (SM-01).
  public static func parse(_ data: Data, duration: Time, replacements: [CaptionReplacement]) throws -> [TranscriptWord] {
    guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], let segments = root["segments"] as? [[String: Any]] else {
      throw TranscriptionFailure("bad_output", "WhisperX wrote a result Edit Better can't read.")
    }
    var raw: [Raw] = [], segmentBounds: [(Int, Int64?, Int64?)] = []   // (first raw index, segment start, end)
    for segment in segments {
      segmentBounds.append((raw.count, ms(segment["start"]), ms(segment["end"])))
      for w in (segment["words"] as? [[String: Any]]) ?? [] {
        let text = ((w["word"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { continue }
        var start = ms(w["start"]), end = ms(w["end"])
        if start == nil || end == nil { start = nil; end = nil }
        let score = (w["score"] as? NSNumber)?.doubleValue
        raw.append(Raw(text: text, start: start, end: end, score: score.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }))
      }
    }
    func segment(of index: Int) -> (Int64?, Int64?) {
      var found: (Int64?, Int64?) = (nil, nil)
      for b in segmentBounds where b.0 <= index { found = (b.1, b.2) }
      return found
    }
    var timed = raw.map { $0.start != nil }
    var i = 0
    while i < raw.count {
      guard raw[i].start == nil else { i += 1; continue }
      var j = i; while j < raw.count && raw[j].start == nil { j += 1 }
      let left = i > 0 ? raw[i - 1].end! : (segment(of: i).0 ?? 0)
      var right = j < raw.count ? raw[j].start! : (segment(of: j - 1).1 ?? left)
      if right < left { right = left }
      let counts = raw[i..<j].map { Int64(max(1, $0.text.count)) }
      let total = counts.reduce(0, +)
      var cumulative: Int64 = 0
      for k in i..<j {
        let a = left + (right - left) * cumulative / total
        cumulative += counts[k - i]
        let b = left + (right - left) * cumulative / total
        raw[k].start = a; raw[k].end = b; timed[k] = false
      }
      i = j
    }
    var words: [(Raw, Bool)] = Array(zip(raw, timed))
    words = replace(words, replacements)
    let limit = Int64((duration.cmTime.seconds * 1000).rounded(.down))
    var out: [TranscriptWord] = [], lastStart: Int64 = -1
    for (w, isTimed) in words {
      var a = w.start!, b = w.end!
      if a <= lastStart { a = lastStart + 1 }
      b = min(max(a, b), limit)
      guard a <= limit else { continue }
      lastStart = a
      out.append(TranscriptWord(id: out.count, text: w.text, start: try Time(a, 1000), end: try Time(b, 1000), confidence: w.score, timed: isTimed))
    }
    return out
  }
  /// The built-in engine's words through the same door as WhisperX's (`parse`): the replace pass, ids, strictly
  /// increasing starts, ends inside the media. The vocabulary's own spellings are added to the replace rows, because
  /// the built-in recognizer can't be told what to expect and writes "final cut" and "V-log".
  public static func words(builtIn words: [BuiltInTranscriber.Word], duration: Time, vocabulary: [String], replacements: [CaptionReplacement]) throws -> [TranscriptWord] {
    let rows: [[String: Any]] = words.map { ["word": $0.text, "start": $0.start, "end": $0.end] }
    let segment: [String: Any] = ["start": words.first?.start ?? 0, "end": words.last?.end ?? 0, "words": rows]
    let data = try JSONSerialization.data(withJSONObject: ["segments": [segment]])
    let spellings = vocabulary.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { CaptionReplacement(from: $0, to: $0) }
    return try parse(data, duration: duration, replacements: replacements + spellings)
  }
  static func core(_ text: String) -> (lead: String, core: String, trail: String) {
    let scalars = Array(text)
    var a = 0, b = scalars.count
    while a < b && !(scalars[a].isLetter || scalars[a].isNumber) { a += 1 }
    while b > a && !(scalars[b - 1].isLetter || scalars[b - 1].isNumber) { b -= 1 }
    return (String(scalars[0..<a]), String(scalars[a..<b]), String(scalars[b..<scalars.count]))
  }
  /// The P6 replace pass over parsed words (longest row first at each position).
  static func replace(_ words: [(Raw, Bool)], _ rows: [CaptionReplacement]) -> [(Raw, Bool)] {
    let table = rows.map { ($0.fromWords, $0.to) }.filter { !$0.0.isEmpty && !$0.1.isEmpty }.sorted { $0.0.count > $1.0.count }
    guard !table.isEmpty else { return words }
    var out: [(Raw, Bool)] = [], i = 0
    while i < words.count {
      var matched = false
      for (from, to) in table where i + from.count <= words.count {
        guard zip(from, words[i..<(i + from.count)]).allSatisfy({ core($1.0.text).core.caseInsensitiveCompare($0) == .orderedSame }) else { continue }
        let first = words[i].0, last = words[i + from.count - 1].0
        let scores = words[i..<(i + from.count)].compactMap(\.0.score)
        out.append((Raw(text: core(first.text).lead + to + core(last.text).trail, start: first.start, end: last.end, score: scores.min()),
          words[i..<(i + from.count)].allSatisfy(\.1)))
        i += from.count; matched = true; break
      }
      if !matched { out.append(words[i]); i += 1 }
    }
    return out
  }
  /// Version of the WhisperX package in the install (`whisperx-<v>.dist-info`), or "unknown".
  public static func engineVersion(venv: String) -> String {
    let fm = FileManager.default
    for lib in (try? fm.contentsOfDirectory(atPath: venv + "/lib")) ?? [] where lib.hasPrefix("python") {
      for entry in (try? fm.contentsOfDirectory(atPath: venv + "/lib/" + lib + "/site-packages")) ?? [] where entry.hasPrefix("whisperx-") && entry.hasSuffix(".dist-info") {
        return String(entry.dropFirst("whisperx-".count).dropLast(".dist-info".count))
      }
    }
    return "unknown"
  }
  /// Progress over the whole job: extract 0-0.05, transcribe 0.05-0.80, align 0.80-0.98, parse to 1.
  public static func progress(line: String, aligning: inout Bool, last: inout Double) -> Double? {
    let percent: Double?
    if let r = line.range(of: "Progress: ") { percent = Double(line[r.upperBound...].prefix { $0.isNumber || $0 == "." }) }
    else if let r = line.range(of: "%|") { percent = Double(line[..<r.lowerBound].trimmingCharacters(in: .whitespaces)) }
    else { return nil }
    guard let pct = percent else { return nil }
    let f = min(100, max(0, pct)) / 100
    if !aligning && f + 0.2 < last { aligning = true }
    last = f
    return aligning ? 0.80 + 0.18 * f : 0.05 + 0.75 * f
  }

  // MARK: memory caution (P6: ~9 GB peak)
  public static func availableMemory() -> UInt64 {
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &stats) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) } }
    guard kr == KERN_SUCCESS else { return 0 }
    let pages = UInt64(stats.free_count) + UInt64(stats.inactive_count) + UInt64(stats.purgeable_count) + UInt64(stats.speculative_count)
    return pages * UInt64(getpagesize())
  }

  // MARK: TR-02 audio: the fingerprint decode, summed to mono, 16 kHz 16-bit WAV
  /// Fingerprints the encoded tracks in one passthrough read, then decodes those same tracks once,
  /// sums every channel of every track to mono, resamples to 16 kHz and writes 16-bit PCM WAV. A sum that would
  /// clip is scaled down to peak 0.999 (never clipped). Returns the transcript key (stamp + fingerprint).
  public static func extractWAV(asset: Asset, tracks: [Int], to wav: URL) async throws -> TranscriptKey {
    let folder = wav.deletingLastPathComponent()
    let sum = folder.appendingPathComponent("mono16k.f32")
    guard FileManager.default.createFile(atPath: sum.path, contents: nil) else { throw TranscriptionFailure("audio", "Edit Better couldn't write the audio for transcription.") }
    let rates = Dictionary(asset.audioTracks.map { ($0.index, $0.sampleRate) }, uniquingKeysWith: { a, _ in a })
    let first = SendableFlag()
    let key = try await MediaFingerprint.compute(asset: asset, tracks: tracks) { id, channels in
      try addTrack(channels: channels, rate: rates[id] ?? 48000, into: sum, overwrite: !first.testAndSet())
    }
    try writeWAV(from: sum, to: wav)
    try? FileManager.default.removeItem(at: sum)
    return key
  }
  final class SendableFlag: @unchecked Sendable {
    private let lock = NSLock(); private var set = false
    func testAndSet() -> Bool { lock.withLock { let was = set; set = true; return was } }
  }
  /// One track: its planar channel files summed, resampled to 16 kHz (AVAudioConverter), added into `sum`.
  static func addTrack(channels: [URL], rate: Double, into sum: URL, overwrite: Bool) throws {
    guard !channels.isEmpty, rate > 0 else { throw TranscriptionFailure("audio", "The clip's audio track is empty.") }
    let handles = try channels.map { try FileHandle(forReadingFrom: $0) }
    defer { for h in handles { try? h.close() } }
    let chunk = 65536
    let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    guard let converter = AVAudioConverter(from: inFormat, to: outFormat) else { throw TranscriptionFailure("audio", "Edit Better couldn't resample the audio.") }
    converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
    // Measured 10/7 (L2-B STATUS): .normal = zero lag and the exact length (48k→16k sine: lag 0, 80080 of 80080);
    // .none lags +16 samples, .pre leads −16. Word times are SOURCE times, so the WAV must not shift.
    converter.primeMethod = .normal
    var ended = false
    func nextInput() throws -> AVAudioPCMBuffer? {
      let blocks = try handles.map { try $0.read(upToCount: chunk * 4) ?? Data() }
      let frames = blocks.map { $0.count / 4 }.min() ?? 0
      guard frames > 0 else { return nil }
      let buffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(frames))!
      buffer.frameLength = AVAudioFrameCount(frames)
      let dst = buffer.floatChannelData![0]
      for i in 0..<frames { dst[i] = 0 }
      for block in blocks { block.withUnsafeBytes { raw in let src = raw.bindMemory(to: Float.self); for i in 0..<frames { dst[i] += src[i] } } }
      return buffer
    }
    let out = try FileHandle(forUpdating: sum)
    defer { try? out.close() }
    if overwrite { try out.truncate(atOffset: 0) }
    var offset: UInt64 = 0
    var pending: Error?
    while true {
      let buffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: 16384)!
      var error: NSError?
      let status = converter.convert(to: buffer, error: &error) { _, inputStatus in
        if ended { inputStatus.pointee = .endOfStream; return nil }
        do {
          if let b = try nextInput() { inputStatus.pointee = .haveData; return b }
        } catch { pending = error }
        ended = true; inputStatus.pointee = .endOfStream; return nil
      }
      if let pending { throw pending }
      if status == .error { throw error ?? TranscriptionFailure("audio", "Edit Better couldn't resample the audio.") }
      let n = Int(buffer.frameLength)
      if n > 0 {
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: n)
        var mixed = Array(samples)
        if !overwrite {
          try out.seek(toOffset: offset)
          let existing = try out.read(upToCount: n * 4) ?? Data()
          existing.withUnsafeBytes { raw in let e = raw.bindMemory(to: Float.self); for i in 0..<min(n, e.count) { mixed[i] += e[i] } }
        }
        try out.seek(toOffset: offset)
        try out.write(contentsOf: mixed.withUnsafeBufferPointer { Data(buffer: $0) })
        offset += UInt64(n * 4)
      }
      if status == .endOfStream || (status == .inputRanDry && ended) { break }
    }
  }
  static func writeWAV(from sum: URL, to wav: URL) throws {
    let input = try FileHandle(forReadingFrom: sum)
    defer { try? input.close() }
    var peak: Float = 0, count = 0
    while let block = try input.read(upToCount: 1 << 20), !block.isEmpty {
      block.withUnsafeBytes { raw in for v in raw.bindMemory(to: Float.self) { peak = max(peak, abs(v)) } }
      count += block.count / 4
    }
    let scale: Float = peak > 1 ? 0.999 / peak : 1
    guard FileManager.default.createFile(atPath: wav.path, contents: nil) else { throw TranscriptionFailure("audio", "Edit Better couldn't write the audio for transcription.") }
    let out = try FileHandle(forWritingTo: wav)
    defer { try? out.close() }
    var header = Data()
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { header.append(contentsOf: $0) } }
    func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { header.append(contentsOf: $0) } }
    let bytes = UInt32(count * 2)
    header.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes); header.append(contentsOf: Array("WAVEfmt ".utf8))
    u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
    header.append(contentsOf: Array("data".utf8)); u32(bytes)
    try out.write(contentsOf: header)
    try input.seek(toOffset: 0)
    while let block = try input.read(upToCount: 1 << 20), !block.isEmpty {
      var samples = [Int16](repeating: 0, count: block.count / 4)
      block.withUnsafeBytes { raw in
        for (i, v) in raw.bindMemory(to: Float.self).enumerated() { samples[i] = Int16(clamping: Int((v * scale * 32767).rounded(.toNearestOrAwayFromZero))) }
      }
      try out.write(contentsOf: samples.withUnsafeBufferPointer { Data(buffer: $0) })
    }
  }
}

// MARK: - the sandboxed, streaming, process-group launch

/// One running sandboxed tool: its own process group (cancel kills every child), stdout+stderr streamed line by line.
public final class SandboxedRun: @unchecked Sendable {
  public let pid: pid_t
  /// What posix_spawn was ACTUALLY given (read back from the C strings it received), for the launch check.
  public struct Launch: Equatable, Sendable { public let argv: [String]; public let env: [String: String]; public let cwd: String }
  public let launched: Launch
  private let lock = NSLock()
  private let drained = DispatchSemaphore(value: 0)
  private var lines: [String] = [], finished = false
  private var exitStatus: Int32 = 0
  private var waiters: [CheckedContinuation<Int32, Never>] = []

  /// The exact launch: `ToolSandbox.sandboxExec -p <ToolSandbox.profile> <executable> <arguments>`, environment =
  /// `ToolSandbox.environment` (+ the WhisperX PATH prefix below), cwd = the job folder (the P6 launch requirements).
  /// The check reads `launched` (what the process really started with), never a separately computed plan.
  public static func launch(tool: SandboxedTool, executable: String, arguments: [String], jobFolder: URL, home: String = NSHomeDirectory(),
    onLine: @escaping @Sendable (String) -> Void) throws -> SandboxedRun {
    guard executable.hasPrefix("/") else { throw TranscriptionFailure("whisperx_missing", TranscriptionEngine.missingMessage(executable)) }
    try FileManager.default.createDirectory(at: jobFolder.appendingPathComponent("tmp"), withIntermediateDirectories: true)
    let profile = ToolSandbox.profile(for: tool, jobFolder: jobFolder, home: home)
    let env = environment(for: tool, jobFolder: jobFolder, home: home)
    return try spawn(argv: [ToolSandbox.sandboxExec, "-p", profile, executable] + arguments, env: env, cwd: jobFolder.path, onLine: onLine)
  }
  /// WhisperX reads the WAV by running `ffmpeg` from PATH (whisperx/audio.py `load_audio`); P6 ran with Homebrew on PATH
  /// and its profile already allows reading and running /opt/homebrew. ToolSandbox's PATH is /usr/bin:/bin, so the
  /// 10/7 real host gate failed with "No such file or directory: 'ffmpeg'". The ONE difference from ToolSandbox's
  /// environment: /opt/homebrew/bin first on PATH, WhisperX only (HOOK request: fold into ToolSandbox.environment).
  public static let whisperXPathPrefix = "/opt/homebrew/bin"
  public static func environment(for tool: SandboxedTool, jobFolder: URL, home: String) -> [String: String] {
    var env = ToolSandbox.environment(for: tool, jobFolder: jobFolder, home: home, extra: [:])
    if case .whisperX = tool { env["PATH"] = whisperXPathPrefix + ":" + (env["PATH"] ?? "/usr/bin:/bin") }
    return env
  }

  static func spawn(argv: [String], env: [String: String], cwd: String, onLine: @escaping @Sendable (String) -> Void) throws -> SandboxedRun {
    var fds: [Int32] = [0, 0]
    guard pipe(&fds) == 0 else { throw TranscriptionFailure("launch", "Edit Better couldn't start WhisperX (pipe).") }
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions); defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_adddup2(&actions, fds[1], 1)
    posix_spawn_file_actions_adddup2(&actions, fds[1], 2)
    posix_spawn_file_actions_addchdir_np(&actions, cwd)
    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr); defer { posix_spawnattr_destroy(&attr) }
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
    posix_spawnattr_setpgroup(&attr, 0)
    posix_spawnattr_set_qos_class_np(&attr, QOS_CLASS_UTILITY)
    let cArgs = argv.map { strdup($0) } + [nil]
    let cEnv = env.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { for p in cArgs { free(p) }; for p in cEnv { free(p) } }
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, argv[0], &actions, &attr, cArgs, cEnv)
    close(fds[1])
    guard rc == 0 else { close(fds[0]); throw TranscriptionFailure("launch", "Edit Better couldn't start WhisperX (\(String(cString: strerror(rc)))).") }
    func strings(_ c: [UnsafeMutablePointer<CChar>?]) -> [String] { c.compactMap { $0.map { String(cString: $0) } } }
    let launchedEnv = Dictionary(strings(cEnv).map { e -> (String, String) in let i = e.firstIndex(of: "=")!; return (String(e[..<i]), String(e[e.index(after: i)...])) }, uniquingKeysWith: { a, _ in a })
    let run = SandboxedRun(pid: pid, launched: Launch(argv: strings(cArgs), env: launchedEnv, cwd: cwd))
    let readFD = fds[0]
    Thread.detachNewThread {
      var pending = Data(), buffer = [UInt8](repeating: 0, count: 65536)
      func emit(_ data: Data) {
        let line = String(decoding: data, as: UTF8.self)
        run.lock.withLock { run.lines.append(line); if run.lines.count > 400 { run.lines.removeFirst(run.lines.count - 400) } }
        onLine(line)
      }
      while true {
        let n = read(readFD, &buffer, buffer.count)
        if n <= 0 { if n < 0 && errno == EINTR { continue }; break }
        pending.append(contentsOf: buffer[0..<n])
        while let cut = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) {
          let line = pending[pending.startIndex..<cut]; pending.removeSubrange(pending.startIndex...cut)
          if !line.isEmpty { emit(Data(line)) }
        }
      }
      if !pending.isEmpty { emit(pending) }
      close(readFD)
      run.drained.signal()
    }
    Thread.detachNewThread {
      var status: Int32 = 0
      while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
      let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
      // Stragglers of the group (a child that outlived the tool) never outlive the run.
      kill(-pid, SIGKILL)
      // Fix round 1 (Sol MED): the run completes only after its output is DRAINED too (the last log lines can still be
      // in the pipe at exit). Bounded: a process that left the group and keeps the pipe open can't hold the job forever.
      _ = run.drained.wait(timeout: .now() + SandboxedRun.drainLimit)
      let waiting: [CheckedContinuation<Int32, Never>] = run.lock.withLock { run.finished = true; run.exitStatus = code; let w = run.waiters; run.waiters = []; return w }
      for w in waiting { w.resume(returning: code) }
    }
    return run
  }
  /// How long a finished run waits for its output to drain (design bound; a normal run drains in microseconds).
  public static let drainLimit: DispatchTimeInterval = .seconds(2)
  init(pid: pid_t, launched: Launch) { self.pid = pid; self.launched = launched }
  public func wait() async -> Int32 {
    await withCheckedContinuation { c in
      let done: Int32? = lock.withLock { if finished { return exitStatus }; waiters.append(c); return nil }
      if let done { c.resume(returning: done) }
    }
  }
  public var isFinished: Bool { lock.withLock { finished } }
  public func lastLines(_ n: Int) -> [String] { lock.withLock { Array(lines.suffix(n)) } }
  /// SIGTERM to the WHOLE process group, SIGKILL 1.5 s later if anything of it is left.
  public func terminateGroup() {
    let group = pid
    kill(-group, SIGTERM)
    DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { if kill(-group, 0) == 0 { kill(-group, SIGKILL) } }
  }
  /// True while any process of the group is alive.
  public static func groupAlive(_ pgid: pid_t) -> Bool { kill(-pgid, 0) == 0 || errno == EPERM }
}

// MARK: - the job (TR-02..07) and the fingerprint-only jobs (S0-C hook)

@MainActor final class JobRef { var id: JobID? }
/// Fix round 2 (Sol HIGH): when a job's WORK actually ends (its tool's run is over, its folder deleted). JobCenter marks
/// a cancelled job `.cancelled` at once, while a tool that ignores SIGTERM still waits for its delayed SIGKILL, so the
/// job stays tracked (process group + folder, which `stopAllForQuit` reads) until this says the work is over.
@MainActor final class JobLife {
  private(set) var began = false, ended = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  func begin() { began = true }
  func end() { ended = true; let w = waiters; waiters = []; for c in w { c.resume() } }
  /// Returns at once when the work never began (cancelled before it ran: it then never touches anything).
  func untilEnded() async { if !began || ended { return }; await withCheckedContinuation { waiters.append($0) } }
}

@MainActor public enum TranscriptionService {
  public enum Phase: String, Sendable { case queued, extracting = "extracting audio", waitingMemory = "waiting for memory", transcribing, aligning, finishing }
  struct Running { var assetID: UUID; var tracks: [Int]; var phase: Phase; var pgid: pid_t?; var folder: URL?; var fallback: String? }
  static var running: [JobID: Running] = [:]
  /// The last runs' actual launches (check-only accessor `launchRecord`), at most 16.
  static var launches: [(JobID, SandboxedRun.Launch)] = []
  public static func launchRecord(_ id: JobID) -> SandboxedRun.Launch? { launches.last { $0.0 == id }?.1 }

  /// Fix round 1 (Sol HIGH): a CONFIRMED quit stops every transcription BEFORE the app exits. The asynchronous cleanup
  /// (the job's folder deletion, the delayed SIGKILL) never runs after `.terminateNow`, so this waits, bounded by
  /// `limit`: SIGTERM to every tool's whole process group, SIGKILL at 1.5 s to whatever ignores it, then deletes every
  /// job folder. Runs on the main actor from the confirmed-quit path (Workspace.quitDecided). Returns what is left
  /// (both 0 unless the limit ran out) and prints one QUIT line for the log.
  @discardableResult public static func stopAllForQuit(limit: Duration = .seconds(5)) -> (groupsAlive: Int, foldersLeft: Int) {
    handQueue = []
    let t0 = ContinuousClock.now
    let groups = running.values.compactMap(\.pgid), folders = running.values.compactMap(\.folder)
    for g in groups { kill(-g, SIGTERM) }
    var killed = false
    while true {
      let alive = groups.filter { SandboxedRun.groupAlive($0) }
      if alive.isEmpty { break }
      let elapsed = ContinuousClock.now - t0
      if !killed && elapsed >= .milliseconds(1500) { for g in alive { kill(-g, SIGKILL) }; killed = true }
      if elapsed >= limit { break }
      usleep(5_000)
    }
    for f in folders { try? FileManager.default.removeItem(at: f) }
    let alive = groups.filter { SandboxedRun.groupAlive($0) }.count, left = folders.filter { FileManager.default.fileExists(atPath: $0.path) }.count
    print("QUIT transcription cleanup groups=\(groups.count) folders=\(folders.count) alive=\(alive) left=\(left) sigkill=\(killed) ms=\(Int((ContinuousClock.now - t0).components.attoseconds / 1_000_000_000_000_000 + (ContinuousClock.now - t0).components.seconds * 1000))")
    fflush(nil)
    return (alive, left)
  }
  static var queued: [(UUID, [Int], JobSource, ObjectIdentifier)] = []
  static var fingerprintKeys: [JobID: (keys: [TranscriptKey], migrations: [TranscriptKey: Time])] = [:]
  /// Check-only: the process group of the job's tool while it runs (TR-C2 proves the whole group dies on cancel).
  public static func processGroup(_ id: JobID) -> pid_t? { running[id]?.pgid }
  /// Check-only: the job's folder while it runs (the quit proof checks it is gone after the app exits).
  public static func jobFolder(_ id: JobID) -> URL? { running[id]?.folder }
  public static func phase(_ id: JobID) -> Phase? { running[id]?.phase }
  /// The job running (or queued by JobCenter) for exactly this asset + track selection.
  public static func activeJob(asset: UUID, tracks: [Int], jobs: JobCenter) -> JobID? {
    running.first { $0.value.assetID == asset && $0.value.tracks == tracks.sorted() && jobs.status($0.key).map { [.queued, .running, .completed].contains($0.state) } == true }?.key
  }

  /// TR-05 (one (asset, track selection)): checks the request, then a `.transcription` job whose result commits
  /// historyless with the R1-003 binding. `onFinish` runs on the main actor with the final job state.
  /// `requestedIn`: a DEFERRED request's document generation and media identity at the time it was asked for; the
  /// job starts (and binds) only while both still hold (fix round 1, Sol HIGH), else `stale_request`.
  @discardableResult public static func start(asset assetID: UUID, tracks requested: [Int], host: JobCommitHost, jobs: JobCenter, source: JobSource,
    settings: TranscriptionSettings, requestedIn: (generation: UInt64, identity: MediaIdentity)? = nil, onFinish: (@MainActor (JobID, JobState) -> Void)? = nil) throws -> JobID {
    let project = host.jobProject
    guard let asset = project.assets.first(where: { $0.id == assetID }) else { throw TranscriptionFailure("unknown_asset", "That clip's media isn't in this project.") }
    if let requestedIn, requestedIn.generation != host.jobDocumentGeneration || requestedIn.identity != asset.identity {
      throw TranscriptionFailure("stale_request", "A waiting transcription was dropped: \(requestedIn.generation != host.jobDocumentGeneration ? "another project was opened" : "the clip's media changed") since it was asked for.")
    }
    let tracks = requested.sorted()
    guard !tracks.isEmpty, Set(tracks).count == tracks.count, tracks.allSatisfy({ t in asset.audioTracks.contains { $0.index == t } }) else {
      throw TranscriptionFailure("bad_track", "That clip has no audio track to transcribe.")
    }
    guard settings.usesBuiltIn || FileManager.default.isExecutableFile(atPath: settings.executable) else { throw TranscriptionFailure("whisperx_missing", TranscriptionEngine.missingMessage(settings.executable)) }
    if activeJob(asset: assetID, tracks: tracks, jobs: jobs) != nil { throw TranscriptionFailure("transcribing", "That clip is already being transcribed.") }
    // JobCenter supersedes a same-asset same-kind job; a second track selection of one asset waits for the first.
    if running.contains(where: { $0.value.assetID == assetID && jobs.status($0.key).map { [.queued, .running].contains($0.state) } == true }) {
      throw TranscriptionFailure("transcribing", "Another microphone track of that clip is being transcribed; try again when it finishes.")
    }
    let identity = asset.identity
    let binding = JobBinding(documentGeneration: host.jobDocumentGeneration, source: source, assetID: assetID, identity: identity,
      expected: .transcript(TranscriptKey(media: MediaStamp(asset: asset), tracks: tracks)))
    let token = UUID()
    let ref = JobRef(), life = JobLife()
    let id = jobs.start(kind: .transcription, label: "Transcribe \(URL(fileURLWithPath: asset.path).lastPathComponent)", binding: binding) { progress in
      // Cancelled before the work ran (JobCenter cancels the task): nothing is created or launched, nothing to wait for.
      try Task.checkCancellation()
      life.begin()
      defer { life.end() }   // declared first, so it runs LAST: after the folder is deleted and the run has ended
      let me = ref.id
      let folder = settings.cacheRoot.appendingPathComponent(token.uuidString)
      @MainActor func set(_ phase: Phase) { if let me { running[me]?.phase = phase } }
      defer { try? FileManager.default.removeItem(at: folder) }
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      set(.extracting); progress(0.01)
      let wav = folder.appendingPathComponent("audio.wav")
      let key = try await TranscriptionEngine.extractWAV(asset: asset, tracks: tracks, to: wav)
      try Task.checkCancellation()
      progress(0.05)
      let builtIn = settings.usesBuiltIn
      if !builtIn {   // the memory wait is for Whisper's models; the Mac's own speech runs in a system service
        set(.waitingMemory)
        while TranscriptionEngine.availableMemory() < settings.memoryNeeded { try await Task.sleep(for: .seconds(2)) }
      }
      set(.transcribing)
      let tool = settings.tool(wav: wav.path)
      var lastProgress = 0.05
      let advance: @MainActor @Sendable (Double) -> Void = { value in lastProgress = max(lastProgress, value); progress(lastProgress) }
      if builtIn {
        let heard = try await BuiltInTranscriber.transcribe(wav: wav, vocabulary: settings.vocabulary) { fraction in
          Task { @MainActor in advance(0.05 + 0.93 * fraction) }
        }
        try Task.checkCancellation()
        set(.finishing)
        let words = try TranscriptionEngine.words(builtIn: heard.words, duration: asset.duration, vocabulary: settings.vocabulary, replacements: settings.replacements)
        let transcript = Transcript(key: key, engine: BuiltInTranscriber.engine, engineVersion: BuiltInTranscriber.version + "; word times: " + heard.timing,
          model: "speech-transcriber " + heard.locale, language: "en", vocabulary: settings.vocabulary, words: words)
        return JobResult(transcript: transcript, message: "\(words.count) words")
      }
      @MainActor func execute(_ tool: SandboxedTool.WhisperX, _ args: [String], aligned: Bool = false) async throws -> SandboxedRun {
        let sink = ProgressSink(aligning: aligned)
        try Task.checkCancellation()   // a quit cancels first: nothing launches after it
        let run = try SandboxedRun.launch(tool: .whisperX(tool), executable: tool.executable, arguments: args, jobFolder: folder, home: settings.home) { line in
          if let p = sink.update(line) { Task { @MainActor in
            advance(p.0)
            if p.1, let me { running[me]?.phase = .aligning }
          } }
        }
        if let me { running[me]?.pgid = run.pid; launches.append((me, run.launched)); if launches.count > 16 { launches.removeFirst(launches.count - 16) } }
        let timeout = Task.detached { try await Task.sleep(for: .seconds(settings.timeout)); run.terminateGroup() }
        let status = await withTaskCancellationHandler { await run.wait() } onCancel: { run.terminateGroup() }
        timeout.cancel()
        try Task.checkCancellation()
        guard status == 0 else {
          throw TranscriptionFailure("whisperx_failed", "WhisperX stopped (exit \(status)):\n" + run.lastLines(20).joined(separator: "\n"))
        }
        return run
      }
      let json = folder.appendingPathComponent("audio.json")
      var engine = "whisperx", model = settings.model, words: [TranscriptWord]?
      if settings.model == TranscriptionSettings.defaultModel {
        var reason: String?
        let mlx = settings.tool(wav: wav.path, executable: settings.mlxExecutable)
        let modelPath = settings.turboModelPath
        let python = tool.venv + "/bin/python"
        if !FileManager.default.isExecutableFile(atPath: mlx.executable) { reason = "the faster transcriber is not installed" }
        else if modelPath == nil { reason = "the turbo model is not installed" }
        else if !FileManager.default.isExecutableFile(atPath: python) { reason = "the word aligner is not installed" }
        else {
          do {
            let textFolder = folder.appendingPathComponent("turbo")
            try FileManager.default.createDirectory(at: textFolder, withIntermediateDirectories: true)
            _ = try await execute(mlx, TranscriptionEngine.turboArguments(wav: wav.path, modelPath: modelPath!, outputDir: textFolder.path, vocabulary: settings.vocabulary))
            set(.aligning); advance(0.80)
            var aligner = tool; aligner.executable = python
            _ = try await execute(aligner, ["-u", "-c", TranscriptionEngine.alignScript, wav.path, textFolder.appendingPathComponent("audio.json").path, json.path], aligned: true)
            words = try TranscriptionEngine.parse(Data(contentsOf: json), duration: asset.duration, replacements: settings.replacements)
            engine = "mlx+whisperx-align"
          } catch {
            try Task.checkCancellation()   // Stop never starts the fallback.
            print("TRANSCRIBE-FAST faster route failed: \(error)")
            reason = "the faster transcriber could not finish"
          }
        }
        if let reason {
          let env = ProcessInfo.processInfo.environment
          let testing = ProcessInfo.processInfo.processName == "ebcheck" || (env["EDITBETTER_TF_SELFTEST"] == "1" && env["EDITBETTER_LIBRARY"]?.contains("TEST") == true)
          if testing && (env["EB_FAULT"] ?? "").split(separator: "+").contains("TF-no-fallback") { throw TranscriptionFailure("tf_no_fallback", "Fallback disabled for TF-FALLBACK fail-first.") }
          let message = "Using the slower transcriber: " + reason
          (host as? StepThreeHost)?.s3Status(message)
          if let me { running[me]?.fallback = message }
          model = "large-v3"
        }
      }
      if words == nil {
        set(.transcribing)
        let run = try await execute(tool, TranscriptionEngine.arguments(wav: wav.path, model: model, outputDir: folder.path, vocabulary: settings.vocabulary))
        guard let data = try? Data(contentsOf: json) else { throw TranscriptionFailure("bad_output", "WhisperX finished but wrote no result:\n" + run.lastLines(20).joined(separator: "\n")) }
        words = try TranscriptionEngine.parse(data, duration: asset.duration, replacements: settings.replacements)
      }
      set(.finishing)
      guard let words else { throw TranscriptionFailure("bad_output", "The transcriber wrote no words.") }
      let transcript = Transcript(key: key, engine: engine,
        engineVersion: (engine == "whisperx" ? "" : "mlx-whisper 0.4.3; whisperx ") + TranscriptionEngine.engineVersion(venv: tool.venv), model: model, language: "en",
        vocabulary: settings.vocabulary, words: words)
      return JobResult(transcript: transcript, message: "\(words.count) words")
    }
    ref.id = id
    running[id] = Running(assetID: assetID, tracks: tracks, phase: .queued, pgid: nil, folder: settings.cacheRoot.appendingPathComponent(token.uuidString))
    Task { @MainActor in
      let state = await settle(id, jobs: jobs) { status in
        guard let t = status.result?.transcript else { return nil }
        return .batch([.verifyTranscriptMedia(assetID: assetID, identity: identity, keys: [t.key]), .transcript(assetID: assetID, t)])
      }
      // Fix round 2 (Sol HIGH): `.cancelled` arrives at once; the job stays tracked until its work has ACTUALLY ended
      // (run over, folder deleted) and its process group is gone (bounded 5 s), so a quit meanwhile still finds both.
      await life.untilEnded()
      let gone = ContinuousClock.now + .seconds(5)
      while let g = running[id]?.pgid, SandboxedRun.groupAlive(g), ContinuousClock.now < gone { try? await Task.sleep(for: .milliseconds(20)) }
      running[id] = nil
      onFinish?(id, state)
      startQueued(jobs: jobs)
    }
    return id
  }

  /// Waits for the job and commits its result through `JobCenter.commit` (the binding re-check, no await between it and
  /// the apply). Returns the final state.
  static func settle(_ id: JobID, jobs: JobCenter, operation: (JobStatus) -> EditOperation?) async -> JobState {
    while true {
      guard let status = try? await jobs.wait(id, seconds: 600) else { return .dropped }
      switch status.state {
      case .queued, .running, .waiting: continue
      case .completed:
        guard let op = operation(status) else { return .dropped }
        do { return try jobs.commit(id, op) } catch { return .dropped }
      default: return status.state
      }
    }
  }
  final class ProgressSink: @unchecked Sendable {
    private let lock = NSLock(); private var aligning = false, last = 0.0
    init(aligning: Bool = false) { self.aligning = aligning }
    func update(_ line: String) -> (Double, Bool)? {
      lock.withLock {
        let before = aligning
        guard let p = TranscriptionEngine.progress(line: line, aligning: &aligning, last: &last) else { return nil }
        return (p, aligning && !before)
      }
    }
  }

  /// A hand request waiting for its asset's running job (JobCenter keys supersession on the asset alone). It carries
  /// the document generation and the asset's media identity of the moment it was asked for (fix round 1, Sol HIGH):
  /// after another project opens, or the clip's media changes, it is discarded with a status line, never started.
  struct Deferred {
    var asset: UUID, tracks: [Int], generation: UInt64, identity: MediaIdentity
    var host: () -> (JobCommitHost, JobCenter, TranscriptionSettings, (@MainActor (JobID, JobState) -> Void)?)?
    var onDiscard: (@MainActor (String) -> Void)?
  }
  static var handQueue: [Deferred] = []
  /// Check-only: how many hand requests are waiting.
  public static var deferredCount: Int { handQueue.count }
  /// Starts every (asset, tracks) pair: one job per asset now, the rest when that asset's job finishes. Returns the
  /// failures (in Chris's words) of the ones that could not start. `onDiscard` gets the status line of a waiting
  /// request dropped because the document or the media changed.
  @discardableResult public static func startAll(_ pairs: [(UUID, [Int])], host: JobCommitHost, jobs: JobCenter, source: JobSource,
    settings: TranscriptionSettings, onDiscard: (@MainActor (String) -> Void)? = nil, onFinish: (@MainActor (JobID, JobState) -> Void)? = nil) -> (started: [JobID], failures: [String]) {
    var started: [JobID] = [], failures: [String] = [], busyAssets: Set<UUID> = []
    for (asset, tracks) in pairs {
      if busyAssets.contains(asset), let a = host.jobProject.assets.first(where: { $0.id == asset }) {
        handQueue.append(Deferred(asset: asset, tracks: tracks, generation: host.jobDocumentGeneration, identity: a.identity,
          host: { [weak host] in host.map { ($0, jobs, settings, onFinish) } }, onDiscard: onDiscard)); continue
      }
      do { started.append(try start(asset: asset, tracks: tracks, host: host, jobs: jobs, source: source, settings: settings, onFinish: onFinish)); busyAssets.insert(asset) }
      catch { failures.append(String(describing: error)) }
    }
    return (started, failures)
  }
  static func startQueued(jobs: JobCenter) {
    guard !handQueue.isEmpty else { return }
    var remaining: [Deferred] = []
    var startedAssets: Set<UUID> = []
    for entry in handQueue {
      guard let (host, center, settings, finish) = entry.host() else { continue }
      if startedAssets.contains(entry.asset) || running.values.contains(where: { $0.assetID == entry.asset }) { remaining.append(entry); continue }
      do {
        _ = try start(asset: entry.asset, tracks: entry.tracks, host: host, jobs: center, source: .hand, settings: settings,
          requestedIn: (entry.generation, entry.identity), onFinish: finish)
        startedAssets.insert(entry.asset)
      } catch let e as TranscriptionFailure where e.code == "stale_request" { entry.onDiscard?(e.message) }
      catch {}
    }
    handQueue = remaining
  }

  /// Plain status of one (asset, tracks): the job phase while transcribing, else the transcript status (SM-01).
  public static func status(asset: Asset, tracks: [Int], jobs: JobCenter) -> String? {
    if let id = activeJob(asset: asset.id, tracks: tracks, jobs: jobs) {
      let pct = Int(((jobs.status(id)?.progress ?? 0) * 100).rounded())
      return (running[id]?.fallback).map { $0 + " (\(pct) %)" } ?? "Transcribing (\(running[id]?.phase.rawValue ?? "queued"), \(pct) %)"
    }
    return TranscriptMedia.status(asset: asset, tracks: tracks.sorted())
  }

  /// S0-C hook (S0-B places the calls): assets whose media may have changed identity (project open incl. its media
  /// confirmations, single and folder relink, paste). For each asset that has transcripts, fixes or breaks, a
  /// fingerprint-only job hashes the current file's audio per track selection and commits the historyless
  /// `.verifyTranscriptMedia` (so a transcript becomes CURRENT only on proven-identical audio).
  public static func mediaChanged(_ assets: [UUID], host: StepThreeHost) {
    guard let commit = host as? JobCommitHost else { return }
    startFingerprints(assets, host: commit, jobs: host.s3Jobs) { _, _ in host.s3CaptionsChanged() }
  }
  @discardableResult public static func startFingerprints(_ assets: [UUID], host: JobCommitHost, jobs: JobCenter, onFinish: (@MainActor (JobID, JobState) -> Void)? = nil) -> [JobID] {
    let project = host.jobProject
    var ids: [JobID] = []
    for assetID in Set(assets) {
      guard let asset = project.assets.first(where: { $0.id == assetID }) else { continue }
      let selections = Set(asset.transcripts.map(\.key.tracks) + project.wordFixes.filter { $0.assetID == assetID }.map(\.tracks)
        + project.captionBreaks.filter { $0.assetID == assetID }.map(\.tracks)).filter { t in t.allSatisfy { i in asset.audioTracks.contains { $0.index == i } } }
      guard !selections.isEmpty else { continue }
      let identity = asset.identity
      let binding = JobBinding(documentGeneration: host.jobDocumentGeneration, source: .hand, assetID: assetID, identity: identity)
      let ref = JobRef()
      let id = jobs.start(kind: .fingerprint, label: "Check \(URL(fileURLWithPath: asset.path).lastPathComponent)", binding: binding) { progress in
        var keys: [TranscriptKey] = [], migrations: [TranscriptKey: Time] = [:]
        for (n, tracks) in selections.sorted(by: { $0.lexicographicallyPrecedes($1) }).enumerated() {
          let key = try await MediaFingerprint.compute(asset: asset, tracks: tracks)
          keys.append(key)
          migrations.merge(try await MediaFingerprint.legacyMigrations(asset: asset, key: key)) { first, _ in first }
          progress(Double(n + 1) / Double(selections.count))
        }
        if let me = ref.id { fingerprintKeys[me] = (keys, migrations) }
        return JobResult(message: "\(keys.count) checked")
      }
      ref.id = id; ids.append(id)
      try? host.jobApply(.verifyTranscriptMedia(assetID: assetID, identity: identity, keys: [], check: .checking(id)), source: .hand)
      Task { @MainActor in
        let state = await settle(id, jobs: jobs) { _ in fingerprintKeys[id].map { .verifyTranscriptMedia(assetID: assetID, identity: identity, keys: $0.keys, migrations: $0.migrations) } }
        fingerprintKeys[id] = nil
        if state != .committed, host.jobDocumentGeneration == binding.documentGeneration,
          let current = host.jobProject.assets.first(where: { $0.id == assetID }), current.identity == identity,
          current.verifiedMedia.check == .checking(id) {
          let message = jobs.status(id)?.message ?? ""
          let reason: String
          if message.contains("Source changed") || message == "source_changed" { reason = "file changed during check" }
          else if message == "stale_job" { reason = "clip changed during check" }
          else if state == .cancelled { reason = "check stopped" }
          else if !FileManager.default.fileExists(atPath: current.path) { reason = "file unavailable" }
          else { reason = "audio couldn't be read" }
          try? host.jobApply(.verifyTranscriptMedia(assetID: assetID, identity: identity, keys: [], check: .failed(reason)), source: .hand)
        }
        onFinish?(id, state)
      }
    }
    return ids
  }
}
