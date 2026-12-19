@preconcurrency import AVFoundation
import Foundation
import Speech

// Captions with nothing to install (12/19/2026): the Mac's own on-device speech (SpeechAnalyzer, macOS 26+), used when
// the Whisper transcriber isn't installed. Whisper stays the engine wherever it is installed.
//
// Why two passes. Measured 12/19 on three clips against the Whisper route (numbers in the commit message):
// SpeechTranscriber writes the better text (punctuation, capitals, fewer wrong words) but its word times sit on a
// 60 ms grid, run 0.1 to 0.25 s early, and glue every pause onto a neighbouring word. DictationTranscriber writes
// worse text but times the same words within about 0.1 s. So the words come from SpeechTranscriber and each word
// takes its time from DictationTranscriber wherever both wrote the same word in the same order; then every word is
// trimmed to where the voice actually sounds. If the dictation pass can't run, the words keep their own times,
// moved later by the measured typical lead. Both models run on this Mac; nothing is sent anywhere.
public enum BuiltInTranscriber {
  public struct Word: Sendable, Equatable {
    public var text: String, start: Double, end: Double
    public init(text: String, start: Double, end: Double) { self.text = text; self.start = start; self.end = end }
  }
  public struct Output: Sendable, Equatable {
    public var words: [Word]
    /// "dictation" when the word times came from the second pass, "shifted" when they are the first pass's own times moved later.
    public var timing: String
    public var locale: String
  }
  /// `Transcript.engine` for captions made here.
  public static let engine = "apple-speech"
  public static var isAvailable: Bool { SpeechTranscriber.isAvailable }
  public static var version: String {
    let v = ProcessInfo.processInfo.operatingSystemVersion
    return "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
  }

  /// Measured leads (12/19): dictation times sit about 40 ms early; SpeechTranscriber's own about 150 ms (starts) and 90 ms (ends).
  static let dictationLead = 0.04, ownStartLead = 0.15, ownEndLead = 0.09

  /// Transcribes a WAV. `progress` gets 0...1. Throws `TranscriptionFailure` in plain words; honours task cancellation.
  public static func transcribe(wav: URL, vocabulary: [String], progress: @escaping @Sendable (Double) -> Void) async throws -> Output {
    guard SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else {
      throw TranscriptionFailure("speech_unavailable", "This Mac's built-in speech recognition isn't available, so captions need the Whisper transcriber (tools/install-captions.sh).")
    }
    let seconds = max(0.001, (try? AVAudioFile(forReading: wav)).map { Double($0.length) / $0.fileFormat.sampleRate } ?? 0.001)
    let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
    do {
      // Already on most Macs. Where it isn't, macOS downloads Apple's English speech model once (about 400 MB), with no prompt.
      if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) { try await request.downloadAndInstall() }
    } catch {
      try Task.checkCancellation()
      throw TranscriptionFailure("speech_model", "Captions need Apple's speech model for English, and this Mac couldn't download it. Check the internet connection and try again.")
    }
    let heard: [Word]
    do {
      heard = try await analyze(transcriber, wav: wav, vocabulary: vocabulary) {
        var pieces: [Piece] = []
        for try await result in transcriber.results {
          pieces += Self.pieces(result.text)
          if let end = pieces.last(where: { $0.end != nil })?.end { progress(min(1, end / seconds) * 0.55) }
        }
        return pieces
      }
    } catch {
      try Task.checkCancellation()
      throw TranscriptionFailure("speech_failed", "The Mac's built-in speech recognition stopped: \(error.localizedDescription)")
    }
    progress(0.55)
    // Second pass, for the word times only. Any failure here just means the first pass's own times are used.
    var timed: [Word] = []
    let dictation = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation], reportingOptions: [], attributeOptions: [.audioTimeRange])
    do {
      if let request = try await AssetInventory.assetInstallationRequest(supporting: [dictation]) { try await request.downloadAndInstall() }
      timed = try await analyze(dictation, wav: wav, vocabulary: []) {
        var pieces: [Piece] = []
        for try await result in dictation.results {
          pieces += Self.pieces(result.text)
          if let end = pieces.last(where: { $0.end != nil })?.end { progress(0.55 + min(1, end / seconds) * 0.40) }
        }
        return pieces
      }
    } catch { try Task.checkCancellation() }
    progress(0.95)
    let voice = Voice(wav: wav)
    let merged = merge(heard: heard, timed: timed)
    let byDictation = !heard.isEmpty && Double(merged.matched) >= 0.5 * Double(heard.count)
    let words = tidy(byDictation ? trim(merged.words, to: voice, startLead: dictationLead, endLead: 0)
      : trim(heard, to: voice, startLead: ownStartLead, endLead: ownEndLead))
    progress(1)
    return Output(words: words, timing: byDictation ? "dictation" : "shifted", locale: locale.identifier)
  }

  // MARK: - one pass over the file

  struct Piece: Sendable { var text: String; var start: Double?; var end: Double? }
  static func pieces(_ text: AttributedString) -> [Piece] {
    text.runs.map { run in
      let range = run.audioTimeRange
      return Piece(text: String(text[run.range].characters), start: range.map { $0.start.seconds }, end: range.map { $0.end.seconds })
    }
  }
  /// Reads the whole file through one module and returns its words. The collector reads the module's results while the file plays in.
  private static func analyze(_ module: any SpeechModule, wav: URL, vocabulary: [String], collect: @escaping @Sendable () async throws -> [Piece]) async throws -> [Word] {
    let file = try AVAudioFile(forReading: wav)
    let analyzer = SpeechAnalyzer(modules: [module])
    let terms = vocabulary.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    if !terms.isEmpty {
      // A hint only: on 12/19 it changed nothing in SpeechTranscriber's text. The replace table is what fixes names.
      let context = AnalysisContext()
      context.contextualStrings[.general] = terms
      try? await analyzer.setContext(context)
    }
    let collector = Task { try await collect() }
    return try await withTaskCancellationHandler {
      do {
        if let last = try await analyzer.analyzeSequence(from: file) { try await analyzer.finalizeAndFinish(through: last) }
        else { await analyzer.cancelAndFinishNow() }
        return words(from: try await collector.value)
      } catch { collector.cancel(); throw error }
    } onCancel: {
      collector.cancel()
      Task { await analyzer.cancelAndFinishNow() }
    }
  }
  /// The recognizer's pieces carry their own spaces; glue them into words, each spanning its timed pieces. A word with no time is dropped.
  static func words(from pieces: [Piece]) -> [Word] {
    var out: [Word] = [], text = "", start: Double?, end: Double?
    func flush() {
      if !text.isEmpty, let start, let end, start.isFinite, end.isFinite, start >= 0 { out.append(Word(text: text, start: start, end: max(start, end))) }
      text = ""; start = nil; end = nil
    }
    for piece in pieces {
      for character in piece.text {
        if character.isWhitespace { flush(); continue }
        text.append(character)
        if let s = piece.start, let e = piece.end { start = min(start ?? s, s); end = max(end ?? e, e) }
      }
    }
    flush()
    return out
  }

  // MARK: - word times from the second pass

  static func key(_ text: String) -> String { String(text.lowercased().filter { $0.isLetter || $0.isNumber }) }
  /// `heard`'s words with `timed`'s times wherever both wrote the same word in the same order.
  static func merge(heard: [Word], timed: [Word]) -> (words: [Word], matched: Int) {
    guard !heard.isEmpty, !timed.isEmpty else { return (heard, 0) }
    let a = heard.map { key($0.text) }, b = timed.map { key($0.text) }
    var onlyA = Set<Int>(), onlyB = Set<Int>()
    for change in b.difference(from: a) {
      switch change {
      case .remove(let offset, _, _): onlyA.insert(offset)
      case .insert(let offset, _, _): onlyB.insert(offset)
      }
    }
    var match = [Int?](repeating: nil, count: heard.count), j = 0
    for i in heard.indices where !onlyA.contains(i) {
      while j < timed.count, onlyB.contains(j) { j += 1 }
      guard j < timed.count else { break }
      match[i] = j; j += 1
    }
    // A match timed nowhere near the word's own span means the two passes disagreed about what was said there: not a match.
    for i in heard.indices {
      guard let m = match[i] else { continue }
      if timed[m].start < heard[i].start - 0.3 || timed[m].start > heard[i].end + 0.4 { match[i] = nil }
    }
    var out = heard, matched = 0
    for i in heard.indices {
      guard let m = match[i] else { continue }
      // The second pass glues a following pause onto a word's end, so a word is never longer than it could be said.
      out[i].start = timed[m].start; out[i].end = min(max(timed[m].end, timed[m].start), timed[m].start + longest(heard[i].text)); matched += 1
    }
    // Each run of words the second pass wrote differently sits between its matched neighbours, keeping its own rhythm.
    var i = 0
    while i < heard.count {
      guard match[i] == nil else { i += 1; continue }
      var j = i
      while j < heard.count, match[j] == nil { j += 1 }
      let low: Double? = i > 0 ? out[i - 1].end : nil, high: Double? = j < heard.count ? out[j].start : nil
      let moves = [i > 0 ? out[i - 1].start - heard[i - 1].start : nil, j < heard.count ? out[j].start - heard[j].start : nil].compactMap { $0 }
      var move = moves.isEmpty ? 0 : moves.reduce(0, +) / Double(moves.count)
      let first = heard[i].start, span = max(0.001, heard[j - 1].end - first)
      if let low, let high, high - low >= 0.03 * Double(j - i), first + move < low || first + span + move > high {
        let room = min(high - low, span)   // never stretched, only squeezed
        let from = min(max(first + move, low), high - room)
        for k in i..<j { out[k].start = from + (heard[k].start - first) / span * room; out[k].end = from + (heard[k].end - first) / span * room }
      } else {
        if let low, first + move < low { move = low - first } else if let high, first + span + move > high { move = high - span - first }
        for k in i..<j { out[k].start = max(0, heard[k].start + move); out[k].end = max(0, heard[k].end + move) }
      }
      // These keep their own times, which can carry a pause at either edge: only a loose limit on length.
      for k in i..<j { out[k].end = min(out[k].end, out[k].start + longest(heard[k].text) + 0.6) }
      i = j
    }
    return (out, matched)
  }
  /// The longest a written word could take to say. Anything with a digit in it ("$3.5", "18%") is said much longer than it is written.
  static func longest(_ text: String) -> Double {
    text.contains(where: \.isNumber) ? 2.0 : 0.35 + 0.09 * Double(max(1, key(text).count))
  }
  /// Starts strictly in order and no word running into the next one.
  static func tidy(_ words: [Word]) -> [Word] {
    var out = words
    for i in out.indices {
      if i > 0 {
        if out[i].start <= out[i - 1].start { out[i].start = out[i - 1].start + 0.01 }
        if out[i - 1].end > out[i].start { out[i - 1].end = out[i].start }
      }
      if out[i].end < out[i].start + 0.03 { out[i].end = out[i].start + 0.03 }
    }
    return out
  }

  // MARK: - trimming each word to the voice

  /// The sound's loudness every 10 ms, and which of those moments have a voice in them.
  struct Voice {
    static let hop = 0.01
    var voiced: [Bool] = []
    /// False when the quiet parts aren't much quieter than the loud ones (music or steady noise under the voice): then nothing is trimmed.
    var usable = false
    init(voiced: [Bool], usable: Bool) { self.voiced = voiced; self.usable = usable }
    init(wav: URL) {
      guard let file = try? AVAudioFile(forReading: wav) else { return }
      let format = file.processingFormat
      let frames = max(1, Int(format.sampleRate * Self.hop)), chunk = AVAudioFrameCount(frames * 512)
      guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return }
      var levels: [Float] = []
      levels.reserveCapacity(Int(file.length) / frames + 1)
      while file.framePosition < file.length {
        guard (try? file.read(into: buffer, frameCount: chunk)) != nil, buffer.frameLength > 0, let data = buffer.floatChannelData else { break }
        let count = Int(buffer.frameLength), samples = data[0]
        var i = 0
        while i + frames <= count {
          var sum: Float = 0
          for k in i..<(i + frames) { sum += samples[k] * samples[k] }
          levels.append(20 * log10((sum / Float(frames)).squareRoot() + 1 / 32768))
          i += frames
        }
      }
      guard levels.count > 20 else { return }
      let sorted = levels.sorted()
      let floor = sorted[sorted.count / 10], top = sorted[sorted.count * 95 / 100]
      usable = top - floor > 25
      let threshold = floor + 0.35 * (top - floor)
      voiced = levels.map { $0 > threshold }
    }
  }
  /// Moves each word later by the measured lead, then pulls a start that sits in silence forward to where the voice
  /// begins and an end that sits in silence back to where it stops. A word with no voice under it at all is left alone.
  static func trim(_ words: [Word], to voice: Voice, startLead: Double, endLead: Double) -> [Word] {
    let hop = Voice.hop, count = voice.voiced.count
    return words.map { word in
      var start = word.start + startLead, end = max(word.end + endLead, word.start + startLead)
      if voice.usable {
        let i = Int(start / hop), j = min(count - 1, Int(end / hop))
        if i >= 0, i < j, voice.voiced[i...j].contains(true) {
          var k = i
          while k < j, !voice.voiced[k] { k += 1 }
          start = max(start, Double(k) * hop)
          k = j
          while k > Int(start / hop), !voice.voiced[k] { k -= 1 }
          end = min(end, Double(k + 1) * hop)
        }
      }
      return Word(text: word.text, start: start, end: max(start + 0.03, end))
    }
  }
}
