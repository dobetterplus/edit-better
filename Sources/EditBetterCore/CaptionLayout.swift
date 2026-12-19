import CoreText
import Foundation

/// Source times are mapped only here. Consumers use this immutable snapshot,
/// never a live project or a second caption clock.
public enum CaptionLayout {
  private struct Snapshot {
    var project: Project, path: [UUID], active: [[TranscriptKey]]
    var result: CaptionLayoutResult
  }
  private static let lock = NSLock()
  nonisolated(unsafe) private static var cached: Snapshot?

  public static func layout(project: Project, sequencePath: [UUID] = []) -> CaptionLayoutResult {
    guard project.captions?.enabled == true else {
      return CaptionLayoutResult(table: CaptionFrameTable(frameRate: project.settings.frameRate))
    }
    // Project equality intentionally ignores verification. Include the actual active
    // keys, so fingerprint completion/invalidation cannot return stale captions.
    let active = project.assets.map { asset in
      asset.transcripts.filter { TranscriptMedia.active($0.key.media, tracks: $0.key.tracks, asset: asset) }.map(\.key)
    }
    return lock.withLock {
      if let old = cached, old.path == sequencePath, old.project == project, old.active == active { return old.result }
      let result: CaptionLayoutResult
      do { result = try make(project, path: sequencePath) }
      catch { result = CaptionLayoutResult(table: CaptionFrameTable(frameRate: project.settings.frameRate), notices: ["Captions could not be laid out: \(error)"]) }
      cached = Snapshot(project: project, path: sequencePath, active: active, result: result)
      return result
    }
  }

  public static func heardWords(project: Project, sequencePath: [UUID] = [], range: ClosedRange<Time>? = nil, items: Set<UUID>? = nil) -> [CaptionHeardWord] {
    guard let words = try? heard(project, path: sequencePath).words else { return [] }
    return words.filter { word in
      (items == nil || items!.contains(word.itemID)) && (range == nil || (word.end > range!.lowerBound && word.start <= range!.upperBound))
    }
  }

  /// The same heard-word mapping over a plan the caller ALREADY built from `project`
  /// (no second `RenderPlan.make`, so it is safe inside plan or render code).
  /// Notices name speech clips with no current transcript; they are never dropped.
  public static func heardWords(plan: RenderPlan, project: Project, sequencePath: [UUID] = []) throws -> (words: [CaptionHeardWord], notices: [String]) {
    let heard = try heard(plan, project: project, path: sequencePath)
    return (heard.words, heard.notices)
  }

  /// Resolve a source anchor through the same mapper used for every heard word.
  /// A continuous run of edited pieces may join; repeated or moved occurrences
  /// cannot be chosen from an asset/track pair alone and are refused.
  public static func timelineSpan(project: Project, assetID: UUID, tracks: [Int], start: Time, end: Time, sequencePath: [UUID] = []) throws -> (Time, Time) {
    guard end > start else { throw EditError.invalid("bad_range") }
    let words = try heard(project, path: sequencePath).words.filter {
      $0.assetID == assetID && $0.key.tracks == tracks.sorted() && $0.word.end > start && $0.word.start < end
    }
    guard !words.isEmpty else { throw EditError.invalid("words_not_heard") }
    guard words.map(\.word.start).min()! <= start, words.map(\.word.end).max()! >= end else { throw EditError.invalid("ambiguous_word_span") }
    let ids = Set(words.map(\.itemID)), plan = try RenderPlan.make(project, sequencePath: sequencePath)
    var pieces: [(a:Time, b:Time, sourceA:Time, sourceB:Time)] = []
    for segment in try captionSegments(plan, project: project, path: sequencePath) where segment.asset.id == assetID && segment.audioTracks.sorted() == tracks.sorted() && ids.contains(segment.itemID) {
      let a = max(start, segment.sourceStart), b = try min(end, segment.mediaTime(at: segment.end))
      guard b > a else { continue }
      let anchor = TranscriptWord(id:0,text:"",start:a,end:b)
      if let span = try timelineSpan(anchor, segment:segment) { pieces.append((span.0,span.1,a,b)) }
    }
    pieces.sort { $0.a == $1.a ? $0.b < $1.b : $0.a < $1.a }
    var runs: [(a:Time, b:Time, sourceA:Time, sourceB:Time)] = []
    for piece in pieces {
      if let last = runs.last, last.b == piece.a, last.sourceB <= piece.sourceA {
        runs[runs.count-1].b = piece.b; runs[runs.count-1].sourceB = piece.sourceB
      } else { runs.append(piece) }
    }
    guard runs.count == 1 else { throw EditError.invalid("ambiguous_word_span") }
    return (runs[0].a,runs[0].b)
  }

  static func timelineSpan(_ word: TranscriptWord, segment: RenderSegment) throws -> (Time, Time)? {
    return try timelineSpan(word, segment: segment, sourceEnd: segment.mediaTime(at: segment.end))
  }

  private static func timelineSpan(_ word: TranscriptWord, segment: RenderSegment, sourceEnd: Time) throws -> (Time, Time)? {
    let midpoint = try word.start + (word.end - word.start).scaled(by: 1, over: 2)
    guard midpoint >= segment.sourceStart, midpoint < sourceEnd else { return nil }
    if RetimeFault.on("EB_FAULT_CAPTION_LINEAR") {
      return try (segment.start + RetimeMap.content(nil, atLocal: max(word.start, segment.sourceStart) - segment.sourceStart),
        segment.start + RetimeMap.content(nil, atLocal: min(word.end, sourceEnd) - segment.sourceStart))
    }
    guard let a = try segment.timelineTime(ofContent: max(word.start, segment.sourceStart)),
      let b = try segment.timelineTime(ofContent: min(word.end, sourceEnd)) else { return nil }
    return b >= a ? (a, b) : nil
  }

  private static func captionSegments(_ plan: RenderPlan, project: Project, path: [UUID]) throws -> [RenderSegment] {
    var items: [UUID: TimelineItem] = [:]
    itemMap(try TimelineAccess.sequence(project, path: path), into: &items)
    var result: [RenderSegment] = []
    for group in Dictionary(grouping: plan.segments, by: \.itemID).values {
      let ordered = group.sorted { $0.start < $1.start }
      guard var segment = ordered.first else { continue }
      if let item = items[segment.itemID], case .asset(let clip) = item.content, let map = clip.retime {
        let fullStart = segment.fullClipStart ?? segment.start
        let end = try ordered.last!.end
        let window = try map.window(from: segment.start - fullStart, duration: end - segment.start)
        segment.duration = try end - segment.start
        segment.sourceIn = try clip.sourceIn + window.sourceAdvance
        segment.retime = window.map
      }
      result.append(segment)
    }
    return result.sorted { $0.order < $1.order }
  }

  private static func itemMap(_ sequence: Sequence, into result: inout [UUID: TimelineItem]) {
    for item in sequence.items {
      result[item.id] = item
      if case .compound(let child) = item.content { itemMap(child, into: &result) }
      if case .storyline(let child) = item.content { itemMap(child, into: &result) }
      for connection in item.connected { itemMap(Sequence(items: [connection.item]), into: &result) }
    }
  }
  private static func priority(_ a: RenderSegment, _ b: RenderSegment) -> Bool {
    if (a.lane == 0) != (b.lane == 0) { return a.lane == 0 }
    if a.lane.magnitude != b.lane.magnitude { return a.lane.magnitude < b.lane.magnitude }
    if a.lane != b.lane { return a.lane > b.lane }
    if a.start != b.start { return a.start < b.start }
    return a.order < b.order
  }
  private static func audible(_ s: RenderSegment, at time: Time) -> Bool {
    s.envelope.isConstant ? s.envelope.volumeDB > -60 : s.envelope.gain(atTimelineTime: time) > 0.001
  }
  private struct Heard { var words: [CaptionHeardWord], notices: [String] }
  private static func heard(_ project: Project, path: [UUID]) throws -> Heard {
    try heard(try RenderPlan.make(project, sequencePath: path), project: project, path: path)
  }
  private static func heard(_ plan: RenderPlan, project: Project, path: [UUID]) throws -> Heard {
    var map: [UUID: TimelineItem] = [:]; itemMap(try TimelineAccess.sequence(project, path: path), into: &map)
    let sources = try captionSegments(plan, project: project, path: path).filter { s in
      guard let item = map[s.itemID], case .asset(let clip) = item.content else { return false }
      return item.enabled && s.components != .videoOnly && !s.audioTracks.isEmpty &&
        (item.captionSource ?? (clip.effectiveRole(in: project) == .dialogue)) &&
        (s.envelope.isConstant ? s.envelope.volumeDB > -60 : true)
    }.sorted(by: priority)
    // Sweep each source's half-open timeline span once. Each interval retains
    // priority order; a word searches only the sources actually overlapping it.
    let spans = try sources.map { (start: $0.start, end: try $0.end, sourceEnd: try $0.mediaTime(at: $0.end)) }
    var events: [Time: [(Int, Bool)]] = [:]
    for i in spans.indices {
      events[spans[i].start, default: []].append((i, true))
      events[spans[i].end, default: []].append((i, false))
    }
    let boundaries = events.keys.sorted()
    var active: Set<Int> = [], candidates: [[Int]] = []
    for boundary in boundaries {
      for (i, entering) in events[boundary]! { if entering { active.insert(i) } else { active.remove(i) } }
      candidates.append(active.sorted())
    }
    func winner(at time: Time) -> Int? {
      var lo = 0, hi = boundaries.count
      while lo < hi { let m = (lo + hi) / 2; if boundaries[m] <= time { lo = m + 1 } else { hi = m } }
      guard lo > 0 else { return nil }
      return candidates[lo - 1].first { audible(sources[$0], at: time) }
    }
    var words: [CaptionHeardWord] = [], notices: [String] = []
    var corrected: [UUID: [TranscriptKey: ([TranscriptWord], [Time])]] = [:]
    for (sourceIndex, segment) in sources.enumerated() {
      let tracks = segment.audioTracks.sorted()
      guard let transcript = TranscriptMedia.current(asset: segment.asset, tracks: tracks) else {
        notices.append("\(segment.asset.path): \(TranscriptMedia.status(asset: segment.asset, tracks: tracks) ?? "transcribe this track selection")"); continue
      }
      let key = transcript.key
      let tokens: [TranscriptWord], ends: [Time]
      if let old = corrected[segment.asset.id]?[key] { tokens = old.0; ends = old.1 }
      else {
        let fixes = project.wordFixes.filter { $0.assetID == segment.asset.id && $0.tracks == tracks && TranscriptMedia.active($0.media, tracks: tracks, asset: segment.asset) }
        var result = fixes.isEmpty ? transcript.words : transcript.words.filter { word in
          let mid = try? word.start + (word.end - word.start).scaled(by: 1, over: 2)
          return !fixes.contains { fix in mid.map { $0 >= fix.start && $0 < fix.end } ?? false }
        }
        for (i, fix) in fixes.enumerated() {
          for (j, token) in fix.tokens.enumerated() {
            result.append(TranscriptWord(id: -1 - i * 100_000 - j, text: token.text, start: token.start, end: token.end))
          }
        }
        tokens = result.sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
        var maximum = Time.zero
        ends = tokens.map { maximum = max(maximum, $0.end); return maximum }
        corrected[segment.asset.id, default: [:]][key] = (tokens, ends)
      }
      let sourceEnd = spans[sourceIndex].sourceEnd
      // Binary-search source end times; a long asset split into many clips must
      // not walk its entire transcript for each cut.
      var lo = 0, hi = tokens.count
      while lo < hi { let m = (lo + hi) / 2; if ends[m] < segment.sourceIn { lo = m + 1 } else { hi = m } }
      for word in tokens.dropFirst(lo) {
        if word.start >= sourceEnd { break }
        guard let (a, b) = try timelineSpan(word, segment: segment, sourceEnd: sourceEnd) else { continue }
        let mid = try a + (b - a).scaled(by: 1, over: 2)
        guard audible(segment, at: mid) else { continue }
        guard winner(at: mid) == sourceIndex else { continue }
        words.append(CaptionHeardWord(assetID: segment.asset.id, itemID: segment.itemID, key: key, word: word, start: a, end: b))
      }
    }
    words.sort { $0.start == $1.start ? ($0.itemID == $1.itemID ? $0.word.id < $1.word.id : $0.itemID.uuidString < $1.itemID.uuidString) : $0.start < $1.start }
    return Heard(words: words, notices: Array(Set(notices)).sorted())
  }

  /// Exact ceiling, including NTSC fractional frames. Shared by SRT and raster.
  static func firstFrame(_ time: Time, rate: FrameRate) throws -> Int64 {
    let n = Int128(time.value) * Int128(rate.numerator), d = Int128(time.timescale) * Int128(rate.denominator)
    guard d > 0, let frame = Int64(exactly: n / d + (n > 0 && n % d != 0 ? 1 : 0)) else { throw EditError.invalid("caption_frame_overflow") }
    return frame
  }
  static func text(_ text: String, style: CaptionStyle) -> String {
    let clean = style.hidePunctuation ? String(text.unicodeScalars.filter { !CharacterSet.punctuationCharacters.contains($0) }) : text
    return style.uppercase ? clean.uppercased() : clean
  }
  static func font(_ style: CaptionStyle, size: CGFloat) throws -> CTFont {
    let line = TitleLine(text: "", fontPostScript: style.font, size: 1)
    return try BundledFonts.font(line, size: size).font
  }
  private struct CaptionOccurrence: Hashable { var item: UUID, start: Time }
  private static func make(_ project: Project, path: [UUID]) throws -> CaptionLayoutResult {
    let heard = try heard(project, path: path), rate = project.settings.frameRate
    let style = project.captions!.style.resolved(width: project.settings.width, height: project.settings.height)
    let font = try font(style, size: CGFloat(min(project.settings.width, project.settings.height)) * style.sizeOfShortSide)
    func styleTime(_ seconds: Double) throws -> Time {
      guard let ticks = Int64(exactly:(seconds * 1_000_000).rounded()) else { throw EditError.invalid("caption_style_time_overflow") }
      return try Time(ticks,1_000_000)
    }
    let pause = try styleTime(style.pauseBreak), hold = try styleTime(style.hold)
    let space = CTLineCreateWithAttributedString(NSAttributedString(string: " ", attributes: [.init(kCTFontAttributeName as String): font]))
    let spaceWidth = CTLineGetTypographicBounds(space, nil, nil, nil)
    var sentenceEnds: Set<CaptionOccurrence> = []
    var widths: [String: Double] = [:], groups: [[CaptionHeardWord]] = [], page: [CaptionHeardWord] = [], width = 0.0
    for var word in heard.words {
      let original = word.word.text
      if [".", "!", "?"].contains(String(original.suffix(1))) { sentenceEnds.insert(CaptionOccurrence(item: word.itemID, start: word.start)) }
      word.word.text = text(original, style: style)
      guard !word.word.text.isEmpty else { continue }
      let w: Double
      if let cached = widths[word.word.text] { w = cached }
      else { w = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(NSAttributedString(string: word.word.text, attributes: [.init(kCTFontAttributeName as String): font])), nil, nil, nil); widths[word.word.text] = w }
      let mode = project.captionBreaks.last { br in
        br.assetID == word.assetID && br.tracks == word.key.tracks && br.at == word.word.start &&
          project.assets.first(where: { $0.id == word.assetID }).map { TranscriptMedia.active(br.media, tracks: br.tracks, asset: $0) } == true
      }?.mode
      if let previous = page.last {
        let sentence = sentenceEnds.contains(CaptionOccurrence(item: previous.itemID, start: previous.start))
        let gap = try word.start - previous.end
        if mode == .break || page.count >= style.maxWords! || width + spaceWidth + w > style.maxWidth! * Double(project.settings.width) ||
          (mode != .join && (gap >= pause || sentence)) {
          groups.append(page); page = []; width = 0
        }
      }
      width += (page.isEmpty ? 0 : spaceWidth) + w; page.append(word)
    }
    if !page.isEmpty { groups.append(page) }
    var pages: [CaptionPage] = [], frames: [CaptionFrame] = [], notices = heard.notices
    for i in groups.indices {
      let words = groups[i], a = words[0].start, first = try firstFrame(a, rate: rate)
      let natural = try words.last!.end + hold
      let minimum = try rate.time(first + 2)
      let next = i + 1 < groups.count ? groups[i + 1][0].start : max(natural, minimum)
      let b = min(max(natural, minimum), next)
      if try firstFrame(b, rate: rate) < first + 2 { notices.append("Caption page \(i + 1) is shorter than two frames because the next page starts sooner.") }
      pages.append(CaptionPage(index: i, start: a, end: b, words: words))
      for j in words.indices {
        let n = try firstFrame(words[j].start, rate: rate)
        if frames.last?.frame == n { frames[frames.count - 1] = CaptionFrame(frame: n, pageIndex: i, litWord: j) }
        else { frames.append(CaptionFrame(frame: n, pageIndex: i, litWord: j)) }
      }
      frames.append(CaptionFrame(frame: try firstFrame(b, rate: rate), pageIndex: -1, litWord: nil))
    }
    // Events, not one object per video frame: a one-hour table scales with words.
    return CaptionLayoutResult(table: CaptionFrameTable(pages: pages, style: style, frameRate: rate, frames: frames), notices: notices)
  }
}
