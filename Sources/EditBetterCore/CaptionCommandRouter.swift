import Foundation

// WO-08 lane 2-B (L2-B): Claude's caption handles (CE-07) and the builders the hand controls share with them
// (PARITY by construction, 13.4): the strip, the caption editor and the Clip menu call the SAME functions below, so a
// hand action and its command produce identical operations. Layout is NEVER computed on the main actor here: page
// lookups go through `.async` routes that run `CaptionLayout` on a detached task (ADDENDUM L2-C: its global lock is held
// for the whole layout).
@MainActor public enum CaptionCommandRouter: StepThreeRouter {
  public static let names: Set<String> = ["captions_state", "transcribe", "transcription_status", "set_captions", "fix_words", "caption_break", "transfer_corrections", "set_caption_source", "export_captions"]

  // MARK: shared builders (hand + command)

  /// Captions on/off for the whole track (creates the default track when turning on a project without one).
  public static func enable(_ on: Bool, project: Project) -> EditOperation {
    var track = project.captions ?? CaptionTrack()
    track.enabled = on
    return .named(on ? "Captions On" : "Captions Off", .captions(track))
  }
  /// CE-04: a break / join / automatic at a source time of (asset, tracks), stamped with the CURRENT transcript's media.
  public static func breakOperation(project: Project, assetID: UUID, tracks: [Int], at: Time, mode: CaptionBreakMode) throws -> EditOperation {
    let media = try currentTranscript(project: project, assetID: assetID, tracks: tracks).key.media
    return CaptionEdits.breakMode(CaptionBreak(assetID: assetID, tracks: tracks.sorted(), media: media, at: at, mode: mode), mode)
  }
  /// TR-07 / R2-002: "Use corrections from the previous file" (one step).
  public static func transferOperation(project: Project, assetID: UUID, tracks: [Int]) throws -> EditOperation {
    guard let old = inactiveCorrections(project: project, assetID: assetID, tracks: tracks) else { throw RouteError("nothing_to_transfer", "There are no corrections from a previous file to use.") }
    return .named("Use Corrections from the Previous File", .transferCorrections(assetID: assetID, tracks: tracks.sorted(), from: old.media))
  }
  /// The inactive corrections of (asset, tracks): fixes and breaks made on media that isn't the asset's current file
  /// (the stamp with the most of them).
  public static func inactiveCorrections(project: Project, assetID: UUID, tracks: [Int]) -> (media: MediaStamp, fixes: Int, breaks: Int)? {
    guard let asset = project.assets.first(where: { $0.id == assetID }) else { return nil }
    let t = tracks.sorted()
    var counts: [MediaStamp: (Int, Int)] = [:]
    for f in project.wordFixes where f.assetID == assetID && f.tracks == t && !TranscriptMedia.active(f.media, tracks: t, asset: asset) { counts[f.media, default: (0, 0)].0 += 1 }
    for b in project.captionBreaks where b.assetID == assetID && b.tracks == t && !TranscriptMedia.active(b.media, tracks: t, asset: asset) { counts[b.media, default: (0, 0)].1 += 1 }
    guard let best = counts.max(by: { ($0.value.0 + $0.value.1, $0.key.fileSize) < ($1.value.0 + $1.value.1, $1.key.fileSize) }) else { return nil }
    return (best.key, best.value.0, best.value.1)
  }
  /// The transcript a fix or break lands on; the error code says why there is none (CE-07 errors).
  public static func currentTranscript(project: Project, assetID: UUID, tracks: [Int], jobs: JobCenter? = nil) throws -> Transcript {
    guard let asset = project.assets.first(where: { $0.id == assetID }) else { throw RouteError("unknown_asset", "That clip's media isn't in this project.") }
    let t = tracks.sorted()
    if let current = TranscriptMedia.current(asset: asset, tracks: t) { return current }
    if let jobs, TranscriptionService.activeJob(asset: assetID, tracks: t, jobs: jobs) != nil { throw RouteError("transcribing", "That clip is still being transcribed.") }
    if asset.transcripts.contains(where: { $0.key.tracks == t }) {
      throw RouteError("transcript_not_current", TranscriptMedia.status(asset: asset, tracks: t) ?? "The transcript doesn't match the clip's current file.")
    }
    throw RouteError("not_transcribed", "That clip hasn't been transcribed with this microphone track.")
  }
  /// TR-05 Clip › Transcribe: each selected clip's (asset, enabled audio tracks, else the asset's default voice track).
  public static func clipPairs(project: Project, items: Set<UUID>, sequencePath: [UUID]) -> [(UUID, [Int])] {
    guard let sequence = try? TimelineAccess.sequence(project, path: sequencePath) else { return [] }
    var seen = Set<String>(), out: [(UUID, [Int])] = []
    for id in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item = TimelineAccess.item(id, in: sequence), case .asset(let clip) = item.content,
        let asset = project.assets.first(where: { $0.id == clip.assetID }) else { continue }
      let tracks = tracksHeard(clip: clip, asset: asset)
      guard !tracks.isEmpty, seen.insert("\(asset.id)|\(tracks)").inserted else { continue }
      out.append((asset.id, tracks))
    }
    return out
  }
  /// The audio-mapping rule (Timeline.swift: a clip plays `enabledAudioTracks` unless video-only), falling back to the
  /// asset's default voice track (TR-02) — never a track-index assumption (P6: P1000444's sound is on 1-2 of 4).
  public static func tracksHeard(clip: AssetClip, asset: Asset) -> [Int] {
    let enabled = clip.components == .videoOnly ? [] : clip.enabledAudioTracks
    return (enabled.isEmpty ? asset.defaultVoiceTrack.map { [$0] } ?? [] : enabled).sorted()
  }
  /// TR-05 Add Captions: every distinct (asset, tracks) heard as a CAPTION SOURCE in the sequence (CP-01's rule:
  /// enabled, has audio, captionSource or dialogue role, not below −60 dB) that lacks a CURRENT transcript.
  public static func addCaptionsPairs(project: Project, sequencePath: [UUID]) -> [(UUID, [Int])] {
    captionSourcePairs(project: project, sequencePath: sequencePath).filter { pair in
      guard let asset = project.assets.first(where: { $0.id == pair.0 }) else { return false }
      return TranscriptMedia.current(asset: asset, tracks: pair.1) == nil
    }
  }
  public static func captionSourcePairs(project: Project, sequencePath: [UUID]) -> [(UUID, [Int])] {
    guard let plan = try? RenderPlan.make(project, sequencePath: sequencePath), let sequence = try? TimelineAccess.sequence(project, path: sequencePath) else { return [] }
    var seen = Set<String>(), out: [(UUID, [Int])] = []
    for s in plan.segments {
      guard let item = TimelineAccess.item(s.itemID, in: sequence), case .asset(let clip) = item.content else { continue }
      guard item.enabled, s.components != .videoOnly, !s.audioTracks.isEmpty,
        item.captionSource ?? (clip.effectiveRole(in: project) == .dialogue),
        s.envelope.isConstant ? s.envelope.volumeDB > -60 : true else { continue }
      let tracks = s.audioTracks.sorted()
      if seen.insert("\(s.asset.id)|\(tracks)").inserted { out.append((s.asset.id, tracks)) }
    }
    return out
  }
  /// CE-06 / set_captions: a partial style object merged over `style` (CaptionStyle's own field names, or snake_case).
  public static func style(merging object: [String: Any], into base: CaptionStyle) throws -> CaptionStyle {
    var s = base
    func number(_ v: Any) throws -> Double {
      guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { throw RouteError("bad_style", "Style values must be numbers.") }
      return n.doubleValue
    }
    func color(_ v: Any) throws -> [Double] {
      if let hex = v as? String, hex.hasPrefix("#"), hex.count == 7, let n = UInt32(hex.dropFirst(), radix: 16) {
        return [Double((n >> 16) & 255) / 255, Double((n >> 8) & 255) / 255, Double(n & 255) / 255, 1]
      }
      guard let a = v as? [Any], a.count == 3 || a.count == 4 else { throw RouteError("bad_style", "Colours are [r, g, b(, a)] from 0 to 1, or \"#rrggbb\".") }
      let c = try a.map(number); return c.count == 3 ? c + [1] : c
    }
    func optionalColor(_ v: Any) throws -> [Double]? { v is NSNull ? nil : try color(v) }
    func optionalNumber(_ v: Any) throws -> Double? { v is NSNull ? nil : try number(v) }
    // A look goes on first (it sets its own colors), so the other settings in the same request land on top of it.
    if let value = object["look"] {
      if value is NSNull { s.look = nil }
      else {
        guard let name = value as? String, let look = CaptionLook.allCases.first(where: { $0.rawValue.lowercased() == name.replacingOccurrences(of: "_", with: "").replacingOccurrences(of: " ", with: "").lowercased() }) else {
          throw RouteError("bad_style", "look is one of \(CaptionLook.allCases.map(\.rawValue).joined(separator: ", ")), or null for the still look.")
        }
        s.apply(look: look)
      }
    }
    for (raw, value) in object where raw != "look" {
      let key = raw.split(separator: "_").enumerated().map { $0.offset == 0 ? String($0.element) : $0.element.prefix(1).uppercased() + $0.element.dropFirst() }.joined()
      switch key {
      case "popScale", "jump": s.popScale = try optionalNumber(value)
      case "boxColor": s.setBoxColor(try color(value))
      case "spokenColor": s.setSpokenColor(try color(value))
      case "font": guard let f = value as? String, !f.isEmpty else { throw RouteError("bad_style", "font must be a font name.") }; s.font = f
      case "size", "sizeOfShortSide": s.sizeOfShortSide = try number(value)
      case "textColor": s.textColor = try color(value)
      case "outlineColor": s.outlineColor = try color(value)
      case "outlineWidth", "outline": s.outlineWidth = try number(value)
      case "highlightColor": s.highlightColor = try color(value)
      case "highlightTextColor": s.highlightTextColor = try color(value)
      case "highlightOutlineColor": s.highlightOutlineColor = try optionalColor(value)
      case "blockClearRim": s.blockClearRim = try optionalNumber(value)
      case "blockClearRimEdge": s.blockClearRimEdge = try optionalNumber(value)
      case "blockGlow": s.blockGlow = try optionalColor(value)
      case "blockGlowWidth": s.blockGlowWidth = try optionalNumber(value)
      case "blockRim": s.blockRim = try optionalColor(value)
      case "blockRimWidth": s.blockRimWidth = try optionalNumber(value)
      case "blockPadX": s.blockPadX = try number(value)
      case "blockPadY": s.blockPadY = try number(value)
      case "blockRadius": s.blockRadius = try number(value)
      case "maxWords":
        if value is NSNull { s.maxWords = nil } else { let n = try number(value); guard n == n.rounded(), n >= 1, n <= 50 else { throw RouteError("bad_style", "maxWords is a whole number from 1 to 50.") }; s.maxWords = Int(n) }
      case "maxWidth": s.maxWidth = try optionalNumber(value)
      case "baselineY", "position": s.baselineY = try optionalNumber(value)
      case "pauseBreak", "pause": s.pauseBreak = try number(value)
      case "hold": s.hold = try number(value)
      case "uppercase": guard let b = value as? Bool else { throw RouteError("bad_style", "uppercase is true or false.") }; s.uppercase = b
      case "hidePunctuation": guard let b = value as? Bool else { throw RouteError("bad_style", "hide_punctuation is true or false.") }; s.hidePunctuation = b
      default: throw RouteError("bad_style", "Unknown caption style setting \(raw).")
      }
    }
    do { try StepThreeEdits.validate(style: s) } catch { throw RouteError("bad_style", "That caption style is out of range.") }
    if s.pauseBreak > 60 || s.hold > 60 { throw RouteError("bad_style", "Pause and hold are at most 60 seconds.") }
    return s
  }

  // MARK: the router

  struct RouteError: Error { let code: String, message: String; init(_ c: String, _ m: String) { code = c; message = m } }
  static func seconds(_ t: Time) -> Double { Double(t.value) / Double(t.timescale) }
  static func uuid(_ v: Any?, _ name: String) throws -> UUID {
    guard let s = v as? String, let id = UUID(uuidString: s) else { throw RouteError("bad_request", "\(name) must be an id.") }
    return id
  }
  static func ints(_ v: Any?) throws -> [Int]? {
    guard let v, !(v is NSNull) else { return nil }
    guard let a = v as? [Any], !a.isEmpty else { throw RouteError("bad_request", "tracks must be a list of audio track numbers.") }
    return try a.map { x in guard let n = x as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue == n.doubleValue.rounded() else { throw RouteError("bad_request", "tracks must be whole numbers.") }; return n.intValue }.sorted()
  }
  /// `tracks` defaults to the key heard at the playhead for that asset, else the asset's only selection.
  static func tracks(_ q: [String: Any], asset assetID: UUID, ctx: StepThreeContext) throws -> [Int] {
    if let t = try ints(q["tracks"]) { return t }
    if let plan = try? RenderPlan.make(ctx.project, sequencePath: ctx.sequencePath) {
      for s in plan.segments where s.asset.id == assetID && s.start <= ctx.playhead && ((try? s.end).map { ctx.playhead < $0 } ?? false) && !s.audioTracks.isEmpty { return s.audioTracks.sorted() }
    }
    let selections = Set(captionSourcePairs(project: ctx.project, sequencePath: ctx.sequencePath).filter { $0.0 == assetID }.map(\.1))
      .union(ctx.project.assets.first { $0.id == assetID }.map { Set($0.transcripts.map(\.key.tracks)) } ?? [])
    guard selections.count == 1 else { throw RouteError("bad_request", "Say which microphone tracks (tracks) of that clip you mean.") }
    return selections.first!
  }
  /// The committed document's generation and edit revision (nil without a host that has them, e.g. plain probes).
  static func stamp(_ host: (any StepThreeHost)?) -> (generation: UInt64?, revision: UInt64?) {
    let doc = host as? StepThreeTurnDocument
    return (doc?.turnDocumentGeneration, doc?.turnEditor.revision)
  }
  static func layout(_ ctx: StepThreeContext) async -> CaptionLayoutResult {
    let project = ctx.project, path = ctx.sequencePath
    return await Task.detached(priority: .userInitiated) { CaptionLayout.layout(project: project, sequencePath: path) }.value
  }
  static func pageRow(_ p: CaptionPage, rate: FrameRate) -> [String: Any] {
    ["index": p.index, "start": seconds(p.start), "end": seconds(p.end), "start_tc": Timecode.format(p.start, rate: rate), "end_tc": Timecode.format(p.end, rate: rate),
     "text": p.words.map(\.word.text).joined(separator: " "),
     "words": p.words.map { w -> [String: Any] in
       ["asset": w.assetID.uuidString, "tracks": w.key.tracks, "id": w.word.id >= 0 ? w.word.id as Any : NSNull(), "corrected": w.word.id < 0, "text": w.word.text,
        "timed": w.word.timed, "confidence": w.word.confidence as Any? ?? NSNull(), "start": seconds(w.start), "end": seconds(w.end)]
     }]
  }
  static func transcriptRows(_ ctx: StepThreeContext) -> [[String: Any]] {
    let jobs = ctx.host?.s3Jobs
    var pairs = captionSourcePairs(project: ctx.project, sequencePath: ctx.sequencePath)
    for a in ctx.project.assets { for t in a.transcripts where !pairs.contains(where: { $0.0 == a.id && $0.1 == t.key.tracks }) { pairs.append((a.id, t.key.tracks)) } }
    return pairs.compactMap { pair in
      guard let asset = ctx.project.assets.first(where: { $0.id == pair.0 }) else { return nil }
      var row: [String: Any] = ["asset": asset.id.uuidString, "name": URL(fileURLWithPath: asset.path).lastPathComponent, "tracks": pair.1]
      if let current = TranscriptMedia.current(asset: asset, tracks: pair.1) {
        row["status"] = "current"; row["model"] = current.model; row["words"] = current.words.count
      } else if let jobs, let id = TranscriptionService.activeJob(asset: asset.id, tracks: pair.1, jobs: jobs) {
        row["status"] = "transcribing"; row["job"] = id.uuidString; row["progress"] = jobs.status(id)?.progress ?? 0
        row["phase"] = TranscriptionService.phase(id)?.rawValue ?? "queued"
      } else {
        row["status"] = asset.transcripts.contains { $0.key.tracks == pair.1 } ? "not_current" : "not_transcribed"
        row["note"] = TranscriptMedia.status(asset: asset, tracks: pair.1) ?? ""
      }
      if let inactive = inactiveCorrections(project: ctx.project, assetID: asset.id, tracks: pair.1) { row["previous_file_corrections"] = inactive.fixes + inactive.breaks }
      return row
    }
  }
  static func trackRow(_ track: CaptionTrack?) -> Any {
    guard let t = track else { return NSNull() }
    let s = t.style
    return ["enabled": t.enabled, "style": ["font": s.font, "size": s.sizeOfShortSide, "text_color": s.textColor, "outline_color": s.outlineColor, "outline_width": s.outlineWidth,
      "highlight_color": s.highlightColor, "highlight_text_color": s.highlightTextColor, "block_pad_x": s.blockPadX, "block_pad_y": s.blockPadY, "block_radius": s.blockRadius,
      "highlight_outline_color": s.highlightOutlineColor as Any? ?? NSNull(),
      "block_clear_rim": s.blockClearRim as Any? ?? NSNull(), "block_clear_rim_edge": s.blockClearRimEdge as Any? ?? NSNull(),
      "block_glow": s.blockGlow as Any? ?? NSNull(), "block_glow_width": s.blockGlowWidth as Any? ?? NSNull(),
      "block_rim": s.blockRim as Any? ?? NSNull(), "block_rim_width": s.blockRimWidth as Any? ?? NSNull(),
      "max_words": s.maxWords as Any? ?? NSNull(), "max_width": s.maxWidth as Any? ?? NSNull(), "baseline_y": s.baselineY as Any? ?? NSNull(),
      "pause_break": s.pauseBreak, "hold": s.hold, "uppercase": s.uppercase, "hide_punctuation": s.hidePunctuation,
      "look": s.look as Any? ?? NSNull(), "pop_scale": s.popScale as Any? ?? NSNull()] as [String: Any]] as [String: Any]
  }
  static func source(_ ctx: StepThreeContext) -> JobSource { ctx.source.panelSession.map { .panel($0) } ?? .hand }

  public static func route(_ q: [String: Any], ctx: StepThreeContext) -> StepThreeRoute {
    do { return try routeThrowing(q, ctx: ctx) }
    catch let e as RouteError { return .error(code: e.code, message: e.message) }
    catch let e as TranscriptionFailure { return .error(code: e.code, message: e.message) }
    catch { return .error(code: "bad_request", message: String(describing: error)) }
  }
  static func routeThrowing(_ q: [String: Any], ctx: StepThreeContext) throws -> StepThreeRoute {
    let cmd = q["cmd"] as? String ?? ""
    let project = ctx.project, rate = project.settings.frameRate
    switch cmd {
    case "captions_state":
      var range: ClosedRange<Time>?
      if let r = q["range"], !(r is NSNull) {
        guard let a = r as? [Any], a.count == 2 else { throw RouteError("bad_request", "range is [start, end].") }
        let lo = try ColorCommandRouter.time(a[0], playhead: ctx.playhead, rate: rate), hi = try ColorCommandRouter.time(a[1], playhead: ctx.playhead, rate: rate)
        guard lo <= hi else { throw RouteError("bad_request", "range start is after its end.") }
        range = lo...hi
      }
      let track = trackRow(project.captions), transcripts = transcriptRows(ctx)
      return .async {
        let result = await layout(ctx)
        let pages = result.pages.filter { p in range.map { p.end > $0.lowerBound && p.start <= $0.upperBound } ?? true }
        return .reply(["track": track, "pages": pages.map { pageRow($0, rate: rate) }, "page_count": result.pages.count, "transcripts": transcripts, "notices": result.notices])
      }
    case "transcribe":
      guard let host = ctx.host, let commit = host as? JobCommitHost else { throw RouteError("not_available", "Transcription needs the Edit Better window.") }
      var pairs: [(UUID, [Int])] = []
      if let items = q["items"] as? [Any] {
        pairs = clipPairs(project: project, items: Set(try items.map { try uuid($0, "items") }), sequencePath: ctx.sequencePath)
      } else if let assets = q["assets"] as? [Any] {
        for a in assets {
          let id = try uuid(a, "assets")
          guard let asset = project.assets.first(where: { $0.id == id }) else { throw RouteError("unknown_asset", "No media with that id.") }
          if let t = asset.defaultVoiceTrack { pairs.append((id, [t])) }
        }
      } else { throw RouteError("bad_request", "transcribe needs items or assets.") }
      guard !pairs.isEmpty else { throw RouteError("bad_request", "Those clips have no audio to transcribe.") }
      var jobs: [[String: Any]] = [], failures: [[String: Any]] = []
      for (asset, tracks) in pairs {
        do {
          let id = try TranscriptionService.start(asset: asset, tracks: tracks, host: commit, jobs: host.s3Jobs, source: source(ctx), settings: .current(library: host.s3Library)) { _, state in
            if state == .committed { host.s3CaptionsChanged() }
          }
          jobs.append(["job": id.uuidString, "asset": asset.uuidString, "tracks": tracks])
        } catch let e as TranscriptionFailure { failures.append(["asset": asset.uuidString, "tracks": tracks, "code": e.code, "message": e.message]) }
      }
      if jobs.isEmpty, let first = failures.first { throw RouteError(first["code"] as! String, first["message"] as! String) }
      let reply: [String: Any] = ["jobs": jobs, "failures": failures]
      if jobs.count == 1, let id = UUID(uuidString: jobs[0]["job"] as! String) { return .job(id, reply: reply) }
      return .reply(reply)
    case "transcription_status":
      var rows = transcriptRows(ctx)
      if let items = q["items"] as? [Any] {
        let pairs = clipPairs(project: project, items: Set(try items.map { try uuid($0, "items") }), sequencePath: ctx.sequencePath)
        rows = rows.filter { r in pairs.contains { $0.0.uuidString == r["asset"] as? String && $0.1 == r["tracks"] as? [Int] } }
      } else if let assets = q["assets"] as? [Any] {
        let ids = Set(try assets.map { try uuid($0, "assets").uuidString }); rows = rows.filter { ids.contains($0["asset"] as! String) }
      } else if let job = q["job"] { let id = try uuid(job, "job").uuidString; rows = rows.filter { $0["job"] as? String == id } }
      return .reply(["transcripts": rows])
    case "set_captions":
      let enabled = q["enabled"] as? Bool
      if let e = q["enabled"], !(e is NSNull), enabled == nil { throw RouteError("bad_request", "enabled is true or false.") }
      let styleObject = q["style"] as? [String: Any]
      if let s = q["style"], !(s is NSNull), styleObject == nil { throw RouteError("bad_style", "style is an object of caption settings.") }
      guard enabled != nil || styleObject != nil else { throw RouteError("bad_request", "set_captions needs enabled or style.") }
      if project.captions == nil && enabled == false { throw RouteError("no_caption_track", "This project has no captions to turn off.") }
      let operation: EditOperation
      if let styleObject {
        let style = try self.style(merging: styleObject, into: project.captions?.style ?? .glass)
        if let enabled, enabled != (project.captions?.enabled ?? true) || project.captions == nil {
          operation = .named(enabled ? "Captions On" : "Captions Off", .captions(CaptionTrack(enabled: enabled, style: style)))
        } else { operation = CaptionEdits.style(style, project: project) }
      } else { operation = enable(enabled!, project: project) }
      return .apply(operation, reply: ["track": trackRow(try previewTrack(operation, project))])
    case "fix_words":
      guard let text = q["text"] as? String else { throw RouteError("bad_request", "fix_words needs the new text.") }
      if let page = q["page"] {
        guard let n = page as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue == n.doubleValue.rounded() else { throw RouteError("bad_request", "page is a page index.") }
        let index = n.intValue, asked = stamp(ctx.host)
        return .async {
          // Fix round 1 (Sol HIGH): the layout is awaited, and the committed project can change meanwhile (a hand
          // correction). `.wordFixes` replaces the clip's whole fix list, so the operation is built ONLY from a project
          // that is still the committed one when this returns (same document generation, edit revision and bytes; the
          // dispatcher applies it with no suspension in between). Otherwise the lookup runs ONCE on the new project and
          // applies only if page `index` is still the same words; anything else is a typed refusal.
          var context = ctx, seen = asked.revision, first: CaptionPage?
          for attempt in 0..<2 {
            let result = await layout(context)
            guard result.pages.indices.contains(index) else { return .error(code: "unknown_word", message: "There's no caption page \(index).") }
            let page = result.pages[index]
            if let host = ctx.host {
              let now = stamp(host)
              if now.generation != asked.generation { return .error(code: "document_changed", message: "Another project was opened while I read the captions; nothing was changed.") }
              let unchanged = now.revision == seen && host.s3SequencePath == context.sequencePath && host.s3Project == context.project
              if !unchanged || (first != nil && page != first) {
                if let first, page != first { return .error(code: "page_changed", message: "Caption page \(index) changed while I read it (a correction landed); read the captions again.") }
                if attempt == 1 { return .error(code: "project_changed", message: "The project kept changing while I read the captions; nothing was changed.") }
                first = page
                context.project = host.s3Project; context.sequencePath = host.s3SequencePath; seen = now.revision
                continue
              }
            }
            do { return .apply(try CaptionEdits.fix(page: page, text: text, project: context.project), reply: ["page": index, "text": text]) }
            catch let e as EditError { return .error(code: "\(e)" == "span_crosses_clips" ? "span_crosses_clips" : "bad_request", message: "\(e)" == "span_crosses_clips" ? "Fix one clip's words at a time." : "\(e)") }
          }
          return .error(code: "project_changed", message: "The project kept changing while I read the captions; nothing was changed.")
        }
      }
      let assetID = try uuid(q["asset"], "asset"), t = try tracks(q, asset: assetID, ctx: ctx)
      let transcript = try currentTranscript(project: project, assetID: assetID, tracks: t, jobs: ctx.host?.s3Jobs)
      guard let firstID = (q["first"] as? NSNumber)?.intValue, let lastID = (q["last"] as? NSNumber)?.intValue,
        let first = transcript.words.first(where: { $0.id == firstID }), let last = transcript.words.first(where: { $0.id == lastID }), firstID <= lastID else {
        throw RouteError("unknown_word", "Those word ids aren't in this clip's transcript.")
      }
      return .apply(try CaptionEdits.fix(project: project, assetID: assetID, tracks: t, start: first.start, end: last.end, text: text),
        reply: ["asset": assetID.uuidString, "tracks": t, "first": firstID, "last": lastID, "text": text])
    case "caption_break":
      let assetID = try uuid(q["asset"], "asset"), t = try tracks(q, asset: assetID, ctx: ctx)
      guard let modeName = q["mode"] as? String, let mode = CaptionBreakMode(rawValue: modeName) else { throw RouteError("bad_request", "mode is break, join or auto.") }
      let transcript = try currentTranscript(project: project, assetID: assetID, tracks: t, jobs: ctx.host?.s3Jobs)
      guard let wordID = (q["word"] as? NSNumber)?.intValue, let word = transcript.words.first(where: { $0.id == wordID }) else { throw RouteError("unknown_word", "That word id isn't in this clip's transcript.") }
      return .apply(try breakOperation(project: project, assetID: assetID, tracks: t, at: word.start, mode: mode), reply: ["asset": assetID.uuidString, "tracks": t, "word": wordID, "mode": modeName])
    case "transfer_corrections":
      let assetID = try uuid(q["asset"], "asset"), t = try tracks(q, asset: assetID, ctx: ctx)
      let inactive = inactiveCorrections(project: project, assetID: assetID, tracks: t)
      return .apply(try transferOperation(project: project, assetID: assetID, tracks: t), reply: ["asset": assetID.uuidString, "tracks": t, "fixes": inactive?.fixes ?? 0, "breaks": inactive?.breaks ?? 0])
    case "set_caption_source":
      guard let items = q["items"] as? [Any], !items.isEmpty else { throw RouteError("bad_request", "set_caption_source needs items.") }
      let ids = Set(try items.map { try uuid($0, "items") })
      guard let sequence = try? TimelineAccess.sequence(project, path: ctx.sequencePath), ids.allSatisfy({ TimelineAccess.item($0, in: sequence) != nil }) else { throw RouteError("bad_request", "Those items aren't in this timeline.") }
      let on: Bool?
      switch q["on"] { case let b as Bool: on = b; case is NSNull, nil: on = nil; default: throw RouteError("bad_request", "on is true, false or null (automatic).") }
      return .apply(CaptionEdits.source(ids, on), reply: ["items": ids.map(\.uuidString).sorted(), "on": on as Any? ?? NSNull()])
    case "export_captions":
      guard project.captions?.enabled == true else { throw RouteError("no_caption_track", "Turn captions on first.") }
      guard let library = ctx.host?.s3Library ?? LibraryLocator.shared.location else { throw RouteError("not_available", "No Edit Better library.") }
      let folder = library.appendingPathComponent("Exports")
      let base = project.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
      var url = folder.appendingPathComponent((base.isEmpty ? "Captions" : base) + ".srt"), n = 2
      while FileManager.default.fileExists(atPath: url.path) { url = folder.appendingPathComponent("\(base.isEmpty ? "Captions" : base) \(n).srt"); n += 1 }
      try PathPolicy.current(project: project, package: ctx.host?.s3Package).check(url, for: .writeCaptions)
      let path = ctx.sequencePath, target = url
      return .async {
        do {
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
          try await Task.detached(priority: .userInitiated) { try CaptionExport.writeSRT(project: project, sequencePath: path, to: target) }.value
          return .reply(["path": target.path])
        } catch { return .error(code: "export_failed", message: "The captions file couldn't be written: \(error)") }
      }
    default: throw RouteError("bad_request", "Unknown caption command \(cmd).")
    }
  }
  static func previewTrack(_ op: EditOperation, _ project: Project) throws -> CaptionTrack? {
    var p = project; var o = op
    while case .named(_, let inner) = o { o = inner }
    try StepThreeEdits.apply(o, to: &p); return p.captions
  }

  /// The `state` block (cheap: no layout): the track and each transcript's status. Empty when the project has no
  /// captions and no transcripts, so older replies stay byte-identical.
  public static func state(_ ctx: StepThreeContext) -> [String: Any] {
    guard ctx.project.captions != nil || ctx.project.assets.contains(where: { !$0.transcripts.isEmpty }) else { return [:] }
    return ["track": trackRow(ctx.project.captions), "transcripts": transcriptRows(ctx)]
  }
}
