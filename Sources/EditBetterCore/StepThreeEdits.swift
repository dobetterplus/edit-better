import Foundation

/// Shared, deterministic builders; routers and hand controls must call these functions.
public enum CaptionEdits {
  public static func displayed(asset: Asset, key: TranscriptKey, project: Project) throws -> [FixToken] {
    guard let transcript = TranscriptMedia.current(asset: asset, tracks: key.tracks), transcript.key.media.contentFingerprint == key.media.contentFingerprint else { throw EditError.invalid("transcript_not_current") }
    let fixes = project.wordFixes.filter { $0.assetID == asset.id && $0.tracks == key.tracks && TranscriptMedia.active($0.media, tracks: key.tracks, asset: asset) }
    var tokens = try transcript.words.filter { w in
      let midpoint = try w.start + (w.end - w.start).scaled(by: 1, over: 2)
      return !fixes.contains { midpoint >= $0.start && midpoint < $0.end }
    }.map { FixToken(text: $0.text, start: $0.start, end: $0.end) }
    tokens += fixes.flatMap(\.tokens)
    return tokens.sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
  }
  public static func fix(project: Project, assetID: UUID, tracks: [Int], start: Time, end: Time, text: String) throws -> EditOperation {
    guard let asset = project.assets.first(where: { $0.id == assetID }), let transcript = TranscriptMedia.current(asset: asset, tracks: tracks) else { throw EditError.invalid("not_transcribed") }
    let media = transcript.key.media
    let displayed = try displayed(asset: asset, key: transcript.key, project: project)
    let selected = try displayed.filter { let m = try $0.start + ($0.end - $0.start).scaled(by: 1, over: 2); return m >= start && m < end }
    let replacement = text.split(whereSeparator: \.isWhitespace).map(String.init)
    let old = selected.map(\.text)
    if old == replacement { return .batch([]) }
    var prefix = 0, suffix = 0
    while prefix < min(old.count, replacement.count), old[prefix] == replacement[prefix] { prefix += 1 }
    while suffix < min(old.count, replacement.count) - prefix, old[old.count - suffix - 1] == replacement[replacement.count - suffix - 1] { suffix += 1 }
    let changed = Array(selected[prefix..<(selected.count - suffix)])
    var lower = changed.first?.start ?? (prefix > 0 ? selected[prefix - 1].end : start)
    var upper = changed.last?.end ?? (suffix > 0 ? selected[selected.count - suffix].start : end)
    let changeStart = lower, changeEnd = upper
    let active = project.wordFixes.filter { $0.assetID == assetID && $0.tracks == tracks && TranscriptMedia.active($0.media, tracks: tracks, asset: asset) }
    // Widen repeatedly: editing any token inside a correction replaces its whole span.
    var covered: [WordFix] = []
    var widened = true
    while widened {
      widened = false
      for fix in active where !covered.contains(fix) {
        let touches = fix.start < upper && fix.end > lower || lower == upper && fix.start <= lower && lower < fix.end
        if touches { covered.append(fix); lower = min(lower, fix.start); upper = max(upper, fix.end); widened = true }
      }
    }
    guard lower >= .zero, upper <= media.duration, lower <= upper else { throw EditError.invalid("bad_fix") }
    let middle = Array(replacement[prefix..<(replacement.count - suffix)])
    let changedTokens = Set(prefix..<(selected.count - suffix))
    let removed = selected.enumerated().filter { changedTokens.contains($0.offset) }.map(\.element)
    let kept = displayed.filter { token in token.start >= lower && token.end <= upper && !removed.contains(token) }
    let leftBoundary = kept.filter { $0.end <= changeStart }.map(\.end).max() ?? lower
    let rightBoundary = kept.filter { $0.start >= changeEnd }.map(\.start).min() ?? upper
    let roomStart = max(lower, leftBoundary), roomEnd = max(roomStart, min(upper, rightBoundary))
    let weights = middle.map { max(1, $0.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count) }
    let total = max(1, weights.reduce(0, +))
    var weight = 0, inserted: [FixToken] = []
    for (token, n) in zip(middle, weights) {
      let a = try roomStart + (roomEnd - roomStart).scaled(by: Int64(weight), over: Int64(total))
      weight += n
      let b = try roomStart + (roomEnd - roomStart).scaled(by: Int64(weight), over: Int64(total))
      inserted.append(FixToken(text: token, start: a, end: b))
    }
    let tokens = (kept + inserted).sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
    var fixes = project.wordFixes.filter { $0.assetID == assetID && $0.tracks == tracks && !covered.contains($0) }
    fixes.append(WordFix(assetID: assetID, tracks: tracks, media: media, start: lower, end: upper, tokens: tokens))
    return .named("Fix Words", .wordFixes(assetID: assetID, tracks: tracks, fixes))
  }
  public static func fix(page: CaptionPage, text: String, project: Project) throws -> EditOperation {
    guard let first = page.words.first, page.words.allSatisfy({ $0.assetID == first.assetID && $0.key == first.key }) else { throw EditError.invalid("span_crosses_clips") }
    return try fix(project: project, assetID: first.assetID, tracks: first.key.tracks, start: page.words.map(\.word.start).min() ?? .zero, end: page.words.map(\.word.end).max() ?? .zero, text: text)
  }
  public static func breakMode(_ value: CaptionBreak, _ mode: CaptionBreakMode) -> EditOperation { .named("Caption Break", .captionBreak(value, mode)) }
  public static func style(_ style: CaptionStyle, project: Project) -> EditOperation { .named("Caption Style", .captions(CaptionTrack(enabled: project.captions?.enabled ?? true, style: style))) }
  public static func source(_ items: Set<UUID>, _ value: Bool?) -> EditOperation { .named("Caption Source", .captionSource(items, value)) }
}
public enum NoteEdits {
  public static func add(_ note: ViewerNote) -> EditOperation { .named("Add Note", .addNote(note)) }
  public static func edit(_ note: ViewerNote) -> EditOperation { .named("Edit Note", .updateNote(note)) }
  public static func done(_ note: ViewerNote, _ done: Bool = true) -> EditOperation { var n = note; n.done = done; return .named("Note Done", .updateNote(n)) }
  public static func remove(_ id: UUID) -> EditOperation { .named("Remove Note", .removeNote(id)) }
}
public enum GeneratedEdits {
  public static func place(_ asset: Asset, at: Time, lane: Int, project: Project) throws -> EditOperation {
    guard asset.generated != nil else { throw EditError.invalid("not_generated") }
    return .named("Place Graphic", .batch((project.assets.contains(where: { $0.id == asset.id }) ? [] : [.addAssets([asset])]) + [.connect(try .clip(asset, rate: project.settings.frameRate), at: try project.settings.frameRate.floor(at), lane: lane)]))
  }
  public static func replace(asset: Asset, render: Asset) throws -> EditOperation {
    guard let expected = asset.generated, let generated = render.generated else { throw EditError.invalid("not_generated") }
    return .named("Change Graphic", .replaceGeneratedMedia(assetID: asset.id, path: render.path, identity: render.identity, duration: render.duration, generated: generated, expected: expected))
  }
}
public enum SoundAlignment: String, Sendable { case start, end, center }
public enum SoundEdits {
  public static func place(_ asset: Asset, at: Time, lane: Int, align: SoundAlignment = .start, volume: Double = 0, project: Project) throws -> EditOperation {
    var item = try TimelineItem.clip(asset, rate: project.settings.frameRate)
    if case .asset(var clip) = item.content { clip.volumeDB = AudioVolume.clamp(volume); item.content = .asset(clip) }
    let offset = align == .end ? item.duration : align == .center ? try item.duration.scaled(by: 1, over: 2) : .zero
    return .named("Place Sound", .batch((project.assets.contains(where: { $0.id == asset.id }) ? [] : [.addAssets([asset])]) + [.connect(item, at: try project.settings.frameRate.floor(max(.zero, at - offset)), lane: lane)]))
  }
}
public enum StepThreeEdits {
  private static func reject(_ condition: Bool, _ code: String) throws { if !condition { throw EditError.invalid(code) } }
  private static func tracks(_ values: [Int], count: Int) throws {
    try reject(!values.isEmpty && values == values.sorted() && Set(values).count == values.count && values.allSatisfy { (1...max(1, count)).contains($0) && $0 <= count }, "bad_track")
  }
  private static func stamp(_ media: MediaStamp) throws {
    try reject(media.fileSize >= 0 && media.duration > .zero && media.audioTrackCount >= 0, "bad_media_stamp")
    if let hash = media.contentFingerprint { try reject(MediaFingerprint.valid(hash), "bad_media_stamp") }
  }
  public static func validate(project: Project) throws {
    let hasData = project.captions != nil || !project.wordFixes.isEmpty || !project.captionBreaks.isEmpty || !project.notes.isEmpty || project.assets.contains { !$0.transcripts.isEmpty || $0.alpha != nil || $0.generated != nil }
    if project.version < 6 && hasData { throw EditError.invalid("Step-three edits need project format 6; reopen after saving the before-upgrade backup") }
    let assets = Dictionary(project.assets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    for asset in project.assets {
      try reject(asset.transcripts.count <= 8 && Set(asset.transcripts.map(\.key)).count == asset.transcripts.count, "bad_transcript")
      for transcript in asset.transcripts {
        try stamp(transcript.key.media); try tracks(transcript.key.tracks, count: transcript.key.media.audioTrackCount)
        let current = TranscriptMedia.active(transcript.key.media, tracks: transcript.key.tracks, asset: asset)
        let limit = current ? asset.duration : transcript.key.media.duration
        if current { try reject(transcript.key.tracks.allSatisfy { id in asset.audioTracks.contains { $0.index == id } }, "bad_track") }
        try reject(transcript.created.isFinite && !transcript.engine.isEmpty && transcript.words.count <= 200_000, "bad_transcript")
        var lastID = -1, lastStart: Time?
        for word in transcript.words {
          try reject(word.id > lastID && (lastStart == nil || word.start > lastStart!) && word.start >= .zero && word.end >= word.start && word.end <= limit && !word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (word.confidence.map { $0.isFinite && (0...1).contains($0) } ?? true), "bad_transcript")
          lastID = word.id; lastStart = word.start
        }
      }
      if let generated = asset.generated { try validate(generated: generated) }
    }
    var groups: [TranscriptKey: [WordFix]] = [:]
    for fix in project.wordFixes {
      try reject(assets[fix.assetID] != nil, "bad_fix")
      try stamp(fix.media); try tracks(fix.tracks, count: fix.media.audioTrackCount)
      try reject(fix.start >= .zero && fix.end >= fix.start && fix.end <= fix.media.duration, "bad_fix")
      var end = fix.start
      for token in fix.tokens {
        try reject(!token.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && token.start >= end && token.end >= token.start && token.end <= fix.end, "bad_fix")
        end = token.end
      }
      // Include asset id in the grouping below; two assets may legitimately have the same key.
      let key = TranscriptKey(media: fix.media, tracks: fix.tracks)
      try reject(!(groups[key] ?? []).contains { $0.assetID == fix.assetID && $0.start < fix.end && fix.start < $0.end }, "overlapping_fixes")
      groups[key, default: []].append(fix)
    }
    for value in project.captionBreaks {
      try reject(assets[value.assetID] != nil && value.at >= .zero && value.at <= value.media.duration && value.mode != .auto, "bad_break")
      try stamp(value.media); try tracks(value.tracks, count: value.media.audioTrackCount)
    }
    try reject(Set(project.captionBreaks.map { "\($0.assetID)|\($0.tracks)|\($0.media)|\($0.at)" }).count == project.captionBreaks.count, "bad_break")
    if let track = project.captions { try validate(style: track.style) }
    try reject(Set(project.notes.map(\.id)).count == project.notes.count, "bad_note")
    for note in project.notes {
      try reject(note.point.count == 2 && note.point.allSatisfy { $0.isFinite && (0...1).contains($0) } && note.time >= .zero && note.created.isFinite && !note.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (note.anchorItem == nil || note.anchorContentTime != nil), "bad_note")
      if let tau = note.anchorContentTime { try reject(tau >= .zero, "bad_note") }
    }
  }
  public static func validate(style s: CaptionStyle) throws {
    let colors = [s.textColor, s.outlineColor, s.highlightColor, s.highlightTextColor] + [s.highlightOutlineColor, s.blockGlow, s.blockRim].compactMap { $0 }
    try reject(!s.font.isEmpty && colors.allSatisfy { $0.count == 4 && $0.allSatisfy { $0.isFinite && (0...1).contains($0) } }, "bad_style")
    try reject(s.sizeOfShortSide.isFinite && s.sizeOfShortSide > 0 && s.sizeOfShortSide <= 1, "bad_style")
    try reject(([s.outlineWidth, s.blockPadX, s.blockPadY, s.blockRadius] + [s.blockClearRim, s.blockClearRimEdge, s.blockGlowWidth, s.blockRimWidth].compactMap { $0 }).allSatisfy { $0.isFinite && (0...1).contains($0) } && [s.pauseBreak, s.hold].allSatisfy { $0.isFinite && $0 >= 0 }, "bad_style")
    try reject(s.maxWords.map { $0 > 0 } ?? true, "bad_style")
    try reject((s.look == nil || s.motion != nil) && (s.popScale.map { $0.isFinite && $0 >= 1 && $0 <= 2 } ?? true), "bad_style")
    try reject([s.maxWidth, s.baselineY].allSatisfy { $0.map { $0.isFinite && $0 > 0 && $0 <= 1 } ?? true }, "bad_style")
  }
  public static func validate(generated g: GeneratedSource) throws {
    let parts = g.folder.split(separator: "/", omittingEmptySubsequences: false)
    if let root = LibraryLocator.shared.location {
      let folder = root.appendingPathComponent(g.folder).resolvingSymlinksInPath()
      try reject(LibraryLocator.contains(folder, in: root), "bad_generated_folder")
    }
    try reject(g.kind == "hyperframes" && !g.folder.hasPrefix("/") && !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." } && !g.folder.contains("\\") && !g.folder.contains(":"), "bad_generated_folder")
    try reject(!g.toolVersion.isEmpty && g.htmlDigest.count == 64 && g.htmlDigest.allSatisfy(\.isHexDigit) && g.width > 0 && g.height > 0 && g.fps.isFinite && g.fps > 0 && g.seconds.isFinite && g.seconds > 0, "bad_generated")
    try reject(Set(g.variables.map(\.id)).count == g.variables.count && g.values.keys.allSatisfy { key in g.variables.contains { $0.id == key } }, "bad_variable")
    for variable in g.variables {
      try reject(!variable.id.isEmpty && !variable.label.isEmpty && (variable.min.map(\.isFinite) ?? true) && (variable.max.map(\.isFinite) ?? true) && (variable.min == nil || variable.max == nil || variable.min! <= variable.max!), "bad_variable")
      for value in [variable.defaultValue, g.values[variable.id]].compactMap({ $0 }) {
        switch (variable.type, value) {
        case (.string, .string): break
        case (.enum, .string(let text)): try reject(variable.options?.contains(where: { $0.value == text }) == true, "bad_variable")
        case (.boolean, .boolean): break
        case (.color, .string(let hex)):
          try reject(hex.hasPrefix("#") && [3, 4, 6, 8].contains(hex.count - 1) && hex.dropFirst().allSatisfy(\.isHexDigit), "bad_variable")
        case (.color, .color(let rgba)): try reject((rgba.count == 3 || rgba.count == 4) && rgba.allSatisfy { $0.isFinite && (0...1).contains($0) }, "bad_variable")
        case (.number, .number(let number)): try reject(number.isFinite && (variable.min.map { number >= $0 } ?? true) && (variable.max.map { number <= $0 } ?? true), "bad_variable")
        default: throw EditError.invalid("bad_variable")
        }
      }
    }
  }
  public static func apply(_ operation: EditOperation, to project: inout Project) throws {
    func index(_ id: UUID) throws -> Int {
      guard let i = project.assets.firstIndex(where: { $0.id == id }) else { throw EditError.invalid("unknown_asset") }; return i
    }
    switch operation {
    case .transcript(let id, let value):
      let i = try index(id)
      project.assets[i].transcripts.removeAll { $0.key == value.key }
      project.assets[i].transcripts.append(value)
      project.assets[i].transcripts.sort { $0.created < $1.created }
      if project.assets[i].transcripts.count > 8 { project.assets[i].transcripts.removeFirst(project.assets[i].transcripts.count - 8) }
    case .removeTranscript(let id, let tracks):
      let i = try index(id); project.assets[i].transcripts.removeAll { $0.key.tracks == tracks }
    case .verifyTranscriptMedia(let id, let identity, let keys, let check, let migrations):
      let i = try index(id)
      guard project.assets[i].identity == identity else { throw EditError.invalid("stale_job") }
      // Empty evidence invalidates a replaced/pasted file before the fingerprint job.
      if keys.isEmpty { project.assets[i].verifiedMedia = MediaVerification() }
      project.assets[i].verifiedMedia.check = check
      for key in keys {
        try stamp(key.media); try tracks(key.tracks, count: project.assets[i].audioTracks.count)
        try reject(key.media.contentFingerprint != nil && key.media.fileSize == identity.fileSize && key.media.duration == project.assets[i].duration, "stale_job")
        project.assets[i].verifiedMedia.keys = project.assets[i].verifiedMedia.keys.filter { $0.tracks != key.tracks }
        project.assets[i].verifiedMedia.keys.insert(key)
      }
      for (old, shift) in migrations {
        guard let key = keys.first(where: { $0.tracks == old.tracks }), MediaFingerprint.isLegacy(old.media.contentFingerprint) else { throw EditError.invalid("stale_job") }
        let fixes = project.wordFixes.indices.filter { project.wordFixes[$0].assetID == id && project.wordFixes[$0].tracks == old.tracks && project.wordFixes[$0].media == old.media }
        let breaks = project.captionBreaks.indices.filter { project.captionBreaks[$0].assetID == id && project.captionBreaks[$0].tracks == old.tracks && project.captionBreaks[$0].media == old.media }
        let transcripts = project.assets[i].transcripts.indices.filter { project.assets[i].transcripts[$0].key == old }
        func fits(_ start: Time, _ end: Time) throws -> Bool { try start + shift >= .zero && end + shift <= key.media.duration }
        let words = transcripts.flatMap { project.assets[i].transcripts[$0].words }
        guard try words.allSatisfy({ try fits($0.start, $0.end) }),
          try fixes.allSatisfy({ try fits(project.wordFixes[$0].start, project.wordFixes[$0].end) }),
          try breaks.allSatisfy({ try fits(project.captionBreaks[$0].at, project.captionBreaks[$0].at) }) else {
          NSLog("Edit Better transcript migration: times outside media; retained old transcript for %@", project.assets[i].path)
          continue
        }
        for t in transcripts {
          project.assets[i].transcripts[t].key = key
          for w in project.assets[i].transcripts[t].words.indices {
            project.assets[i].transcripts[t].words[w].start = try project.assets[i].transcripts[t].words[w].start + shift
            project.assets[i].transcripts[t].words[w].end = try project.assets[i].transcripts[t].words[w].end + shift
          }
        }
        for f in fixes {
          project.wordFixes[f].media = key.media
          project.wordFixes[f].start = try project.wordFixes[f].start + shift
          project.wordFixes[f].end = try project.wordFixes[f].end + shift
          for t in project.wordFixes[f].tokens.indices {
            project.wordFixes[f].tokens[t].start = try project.wordFixes[f].tokens[t].start + shift
            project.wordFixes[f].tokens[t].end = try project.wordFixes[f].tokens[t].end + shift
          }
        }
        for b in breaks {
          project.captionBreaks[b].media = key.media
          project.captionBreaks[b].at = try project.captionBreaks[b].at + shift
        }
      }
      // Historical retranscriptions can now share the same content key. Keep the newest
      // transcript, as a fresh transcription does; never let the old take win on reopen.
      if !migrations.isEmpty {
        var seen = Set<TranscriptKey>()
        project.assets[i].transcripts = project.assets[i].transcripts.sorted { $0.created > $1.created }.filter { seen.insert($0.key).inserted }.sorted { $0.created < $1.created }
      }
    case .wordFixes(let id, let tracks, let values):
      _ = try index(id); try reject(values.allSatisfy { $0.assetID == id && $0.tracks == tracks }, "bad_fix")
      project.wordFixes.removeAll { $0.assetID == id && $0.tracks == tracks }; project.wordFixes += values
      project.wordFixes.sort { ($0.assetID.uuidString, String(describing: $0.tracks), String(describing: $0.media), $0.start) < ($1.assetID.uuidString, String(describing: $1.tracks), String(describing: $1.media), $1.start) }
    case .captions(let value): project.captions = value
    case .captionBreak(var value, let mode):
      value.mode = mode
      project.captionBreaks.removeAll { $0.assetID == value.assetID && $0.tracks == value.tracks && $0.media == value.media && $0.at == value.at }
      if mode != .auto { project.captionBreaks.append(value) }
    case .transferCorrections(let id, let tracks, let old):
      let i = try index(id)
      // Explicit confirmation can authorize an unreadable file. This operation is
      // the user's YES, never an automatic relink path; the authorization is runtime.
      let current = project.assets[i].verifiedMedia.keys.first(where: { $0.tracks == tracks }) ?? TranscriptKey(media: MediaStamp(asset: project.assets[i]), tracks: tracks)
      let fixes = project.wordFixes.filter { $0.assetID == id && $0.tracks == tracks && $0.media == old }
      let breaks = project.captionBreaks.filter { $0.assetID == id && $0.tracks == tracks && $0.media == old }
      guard !fixes.isEmpty || !breaks.isEmpty else { throw EditError.invalid("nothing_to_transfer") }
      if current.media.contentFingerprint == nil {
        project.assets[i].verifiedMedia.authorizedTransfers[current] = current.media
        let previous = TranscriptKey(media: old, tracks: tracks)
        project.assets[i].verifiedMedia.authorizedTransfers[previous] = current.media
      }
      for var fix in fixes {
        guard fix.end <= current.media.duration else { throw EditError.invalid("corrections_outside_media") }
        fix.media = current.media
        project.wordFixes.removeAll { $0.assetID == id && $0.tracks == tracks && $0.media == current.media && $0.start < fix.end && fix.start < $0.end }
        project.wordFixes.append(fix)
      }
      for var value in breaks {
        guard value.at <= current.media.duration else { throw EditError.invalid("corrections_outside_media") }
        value.media = current.media
        project.captionBreaks.removeAll { $0.assetID == id && $0.tracks == tracks && $0.media == value.media && $0.at == value.at }
        project.captionBreaks.append(value)
      }
    case .captionSource(let ids, let value):
      func visit(_ sequence: inout Sequence) {
        func item(_ item: inout TimelineItem) {
          if ids.contains(item.id) { item.captionSource = value }
          switch item.content { case .compound(var s): visit(&s); item.content = .compound(s); case .storyline(var s): visit(&s); item.content = .storyline(s); default: break }
          for i in item.connected.indices { /* recursion shares the same source override */
            var child = item.connected[i].item; applyItem(&child); item.connected[i].item = child
          }
        }
        func applyItem(_ value: inout TimelineItem) { item(&value) }
        for i in sequence.items.indices { item(&sequence.items[i]) }
      }
      visit(&project.root)
    case .addNote(let note): try reject(!project.notes.contains { $0.id == note.id }, "bad_note"); project.notes.append(note)
    case .updateNote(let note):
      guard let i = project.notes.firstIndex(where: { $0.id == note.id }) else { throw EditError.invalid("unknown_note") }; project.notes[i] = note
    case .removeNote(let id): project.notes.removeAll { $0.id == id }
    case .replaceGeneratedMedia(let id, let path, let identity, let duration, let generated, let expected):
      let i = try index(id)
      guard project.assets[i].generated == expected else { throw EditError.invalid("stale_job") }
      try validate(generated: generated)
      project.assets[i].path = path; project.assets[i].identity = identity; project.assets[i].duration = duration
      project.assets[i].generated = generated; project.assets[i].width = generated.width; project.assets[i].height = generated.height
      project.assets[i].alpha = AlphaDecode.probe(URL(fileURLWithPath: path))
      project.assets[i].proxy = nil
      project.assets[i].status = .online
      project.assets[i].verifiedMedia = MediaVerification()
      project.assets[i].buildMarks = try BuildMarksProbe.generated(asset: project.assets[i],
        source: URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("src"))
    default: throw EditError.invalid("not_step_three")
    }
  }
}
