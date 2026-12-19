import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// App-side menu and panel imports share one awaited path, including the normal browser/cache/save work.
@MainActor public protocol MediaFileImportHost: StepThreeHost {
  func importMediaFile(_ url: URL, source: CommandSource) async throws -> Asset
}

/// WO-08 lane 3b: the motion-graphic rows (MG-01..MG-13, §3.1, §3.2). Sound rows (`sounds_search`, `place_sound`) are
/// lane 3c's and `motion_graphic_retime` is lane 3d's: they still answer `not_built`. Names and keys never change
/// without a `CommandKeys.stepThree` + `ClaudeToolCatalog` row (BR-C2).
@MainActor public enum MediaCommandRouter: StepThreeRouter {
  public static let names: Set<String> = ["import_file", "motion_graphic_create", "motion_graphic_place", "motion_graphic_set", "motion_graphic_rewrite", "motion_graphic_save", "motion_graphic_from_saved", "motion_graphic_retime", "motion_graphics_state", "motion_asset_add", "my_titles_list", "motion_guide", "sounds_search", "place_sound", "motion_graphic_list"]
  /// Not this lane's (L3c sounds, L3d retime).
  public static let laterRows: Set<String> = []  // L3c sounds + L3d retime both built (foreman merge 10/7)

  public static func route(_ q: [String: Any], ctx: StepThreeContext) -> StepThreeRoute {
    let cmd = q["cmd"] as? String ?? ""
    if laterRows.contains(cmd) { return StepThreeStub.route(cmd == "motion_graphic_retime" ? "lane 3d (edge-drag)" : "lane 3c (sounds)") }
    if SoundCommands.names.contains(cmd) { return SoundCommands.route(q, ctx: ctx) }   // lane 3c (SoundCatalogue.swift)
    if cmd == ListicleSet.commandName { return ListicleSet.route(q, ctx: ctx) }   // WO-08 LI (ListicleSet.swift)
    guard let host = ctx.host else { return .error(code: "not_available", message: "Graphics need the Edit Better window") }
    do {
      switch cmd {
      case "import_file":
        guard let path = q["path"] as? String, path.hasPrefix("/") else { throw ColorCommandError("bad_request", "path must be an absolute media file path") }
        guard let importer = host as? MediaFileImportHost else { throw ColorCommandError("not_available", "File import needs the Edit Better window") }
        let requested = URL(fileURLWithPath: path)
        let url: URL
        if FileManager.default.fileExists(atPath: requested.path) { url = requested }
        else {
          // macOS screen recordings use a narrow non-breaking space before AM/PM. Recover only a unique sibling;
          // the real URL still goes through the import host's unchanged path policy.
          func normalized(_ name: String) -> String {
            name.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ").precomposedStringWithCanonicalMapping
          }
          let name = normalized(requested.lastPathComponent)
          let siblings = (try? FileManager.default.contentsOfDirectory(at: requested.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
          let matches = siblings.filter { normalized($0.lastPathComponent) == name }
          guard matches.count == 1 else { throw ColorCommandError("file_not_found", "No file at \(path)") }
          url = matches[0]
        }
        let projectID = host.s3Project.id, generation = MotionGraphicActions.documentGeneration(host)
        return .async {
          guard host.s3Project.id == projectID, generation == MotionGraphicActions.documentGeneration(host) else {
            throw ColorCommandError("stale_job", "The project changed during import, so the file wasn't added")
          }
          let asset = try await importer.importMediaFile(url, source: ctx.source)
          return .reply(["asset": asset.id.uuidString])
        }

      case "my_titles_list": return .reply(try MotionGraphicActions.myTitlesList(host: host))
      case "motion_guide": return .reply(try MotionGraphicActions.guide(q["topic"] as? String))
      case "motion_graphics_state": return .reply(try MotionGraphicActions.stateReply(items: try ids(q["items"]), ctx: ctx))
      case "motion_graphic_create":
        guard let name = q["name"] as? String, let html = q["html"] as? String else { throw ColorCommandError("bad_request", "name and html are required") }
        guard let seconds = (q["seconds"] as? NSNumber)?.doubleValue, seconds.isFinite, seconds > 0, seconds <= 600 else { throw ColorCommandError("out_of_bounds", "seconds must be above 0 and at most 600") }
        let purpose = try purposeValue(q["purpose"])
        let job = try MotionGraphicActions.create(name: name, html: html, seconds: seconds, purpose: purpose, host: host, source: ctx.source)
        return .job(job, reply: ["state": "queued", "note": "Rendering in the background: job_wait on it, then motion_graphic_place {job}."])
      case "motion_graphic_place":
        let at = try MotionGraphicActions.atTime(q["at"], ctx: ctx)
        let lane = try laneValue(q["lane"])
        if let text = q["job"] as? String {
          guard let job = UUID(uuidString: text) else { throw ColorCommandError("bad_request", "job must be a job id") }
          let (op, reply) = try MotionGraphicActions.placeFinished(job: job, at: at, lane: lane, host: host, project: ctx.project)
          return .apply(op, reply: reply)
        }
        guard let text = q["item_from_job"] as? String, let item = UUID(uuidString: text) else { throw ColorCommandError("bad_request", "job (or item_from_job) is required") }
        let (op, reply) = try MotionGraphicActions.placeAgain(item: item, at: at, lane: lane, project: ctx.project)
        return .apply(op, reply: reply)
      case "motion_graphic_from_saved":
        guard let name = q["name"] as? String else { throw ColorCommandError("bad_request", "name is required (my_titles_list)") }
        let values = q["values"] as? [String: Any] ?? [:]
        let at = try MotionGraphicActions.atTime(q["at"], ctx: ctx)
        let generation = MotionGraphicActions.documentGeneration(host)
        return .async {
          return .reply(try await MotionGraphicActions.placeSaved(name: name, explicit: values, at: at, host: host, source: ctx.source, generation: generation))
        }
      case "motion_graphic_retime":
        let item = try itemValue(q["item"])
        guard let seconds = (q["seconds"] as? NSNumber)?.doubleValue, seconds.isFinite else {
          throw ColorCommandError("bad_request", "seconds must be a finite number")
        }
        if seconds <= 0 {
          let sequence = try Editor.current(host.s3Project)
          guard let target = TimelineAccess.item(item, in: sequence), case .asset(let clip) = target.content,
            host.s3Project.assets.first(where: { $0.id == clip.assetID })?.buildMarks != nil else {
            throw ColorCommandError("bad_request", "seconds must be a positive finite number")
          }
        }
        let edge = q["edge"] as? String ?? "right"
        guard (q["edge"] == nil || q["edge"] is String), ["left", "right"].contains(edge) else {
          throw ColorCommandError("bad_request", "edge must be left or right")
        }
        if let job = try MotionGraphics.retime(item: item, to: seconds, host: host, source: ctx.source, startEdge: edge == "left") {
          return .job(job, reply: ["state": "queued", "note": "The old picture and length stay until Change Length lands."])
        }
        let sequence = try Editor.current(host.s3Project)
        guard let changed = TimelineAccess.item(item, in: sequence) else { throw EditError.invalid("Trim item missing") }
        return .reply(["state": "complete", "seconds": changed.duration.cmTime.seconds])
      case "motion_graphic_set":
        let item = try itemValue(q["item"])
        guard let values = q["values"] as? [String: Any], !values.isEmpty else { throw ColorCommandError("bad_request", "values is required") }
        let job = try MotionGraphicActions.set(item: item, explicit: values, host: host, source: ctx.source)
        return .job(job, reply: ["state": "queued", "note": "The old picture stays until the new render swaps in (one step)."])
      case "motion_graphic_rewrite":
        let item = try itemValue(q["item"])
        guard let html = q["html"] as? String else { throw ColorCommandError("bad_request", "html is required") }
        let job = try MotionGraphicActions.rewrite(item: item, html: html, host: host, source: ctx.source)
        return .job(job, reply: ["state": "queued"])
      case "motion_graphic_save":
        let item = try itemValue(q["item"])
        guard let name = q["name"] as? String else { throw ColorCommandError("bad_request", "name is required") }
        return .async { .reply(try await MotionGraphicActions.save(item: item, name: name, host: host)) }
      case "motion_asset_add":
        guard let target = (q["job_or_item"] as? String).flatMap(UUID.init(uuidString:)), let still = (q["asset"] as? String).flatMap(UUID.init(uuidString:)) else {
          throw ColorCommandError("bad_request", "job_or_item and asset (an imported still's id) are required")
        }
        return .reply(try MotionGraphicActions.addAsset(target: target, still: still, host: host))
      default: return .error(code: "bad_request", message: "Unknown motion graphic command")
      }
    } catch let e as ColorCommandError { return .error(code: e.code, message: e.message) }
    catch { return MotionGraphicActions.typed(error) }
  }

  /// The `state` command's "generated" block: every generated clip of the current sequence (empty when none).
  public static func state(_ ctx: StepThreeContext) -> [String: Any] {
    guard let reply = try? MotionGraphicActions.stateReply(items: nil, ctx: ctx), let items = reply["items"] as? [Any], !items.isEmpty else { return [:] }
    return reply
  }

  static func ids(_ value: Any?) throws -> [UUID]? {
    guard let value, !(value is NSNull) else { return nil }
    guard let list = value as? [String] else { throw ColorCommandError("bad_request", "items must be a list of clip ids") }
    return try list.map { guard let id = UUID(uuidString: $0) else { throw ColorCommandError("bad_request", "Not a clip id: \($0)") }; return id }
  }
  static func itemValue(_ value: Any?) throws -> UUID {
    guard let text = value as? String, let id = UUID(uuidString: text) else { throw ColorCommandError("bad_request", "item must be a clip id") }
    return id
  }
  static func laneValue(_ value: Any?) throws -> Int? {
    guard let value, !(value is NSNull) else { return nil }
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue == n.doubleValue.rounded(), n.intValue >= 1, n.intValue <= 99 else {
      throw ColorCommandError("out_of_bounds", "lane must be 1 to 99 (above the storyline)")
    }
    return n.intValue
  }
  static func purposeValue(_ value: Any?) throws -> GeneratedPurpose {
    guard let value, !(value is NSNull) else { return .title }
    guard let s = value as? String, let p = GeneratedPurpose(rawValue: s) else { throw ColorCommandError("bad_request", "purpose is title or transition") }
    return p
  }
}

/// The ONE implementation behind the inspector, the menus and the commands (PARITY by construction).
@MainActor public enum MotionGraphicActions {
  /// The app's Resources folder (PanelKit, MotionTemplate, Fonts, ClaudePanel/guides). Checks point it at the repo's.
  public static var resources: URL = Bundle.main.resourceURL ?? URL(fileURLWithPath: "/nonexistent")
  static var panelKit: URL { resources.appendingPathComponent("PanelKit") }
  static var template: URL { resources.appendingPathComponent("MotionTemplate") }
  static var preload: URL { template.appendingPathComponent("eb-hf-preload.mjs") }
  static var guides: URL { resources.appendingPathComponent("ClaudePanel/guides") }

  /// Job bookkeeping: what each render job will become, and the newest job per generated asset (MG-13 status).
  struct JobInfo { var name: String, plan: MotionGraphics.RenderPlan, job: URL }
  static var jobs: [JobID: JobInfo] = [:]
  /// The job folder a render job writes (the inspector's status line, MG-C2/MG-C8 process sampling).
  public static func jobFolder(_ id: JobID) -> URL? { jobs[id]?.job }
  /// What a render job renders (checks: MG-C8 stages the same plan for its direct render step).
  public static func plan(_ id: JobID) -> MotionGraphics.RenderPlan? { jobs[id]?.plan }
  public static var latestJob: [UUID: JobID] = [:]
  /// Libraries seeded in this run (seeding runs once per library per launch, and again if a kit title is missing).
  static var seeded: Set<String> = []
  /// Render timing receipts (ED-P1 / MG-C2 report): job folder → seconds.
  public static var renderSeconds: [String: Double] = [:]

  static func library(_ host: StepThreeHost) throws -> URL {
    guard let lib = host.s3Library else { throw ColorCommandError("no_library", "Choose an Edit Better library first") }
    return lib
  }
  /// Delta §3.1: seeds My Titles from the app's kit on first use with a library, and whenever a build adds a kit title this
  /// library was never offered. A kit title Chris deleted stays deleted (foreman 11/4).
  @discardableResult public static func ensureSeeded(library: URL) -> MotionGraphics.SeedReport? {
    guard !MotionGraphics.unofferedKitTitles(library: library).isEmpty || !seeded.contains(library.path) else { return nil }
    do {
      let report = try MotionGraphics.seedMyTitles(library: library, bundle: panelKit)
      seeded.insert(library.path)
      if !report.keptEdited.isEmpty { NSLog("Edit Better: My Titles kept your edited copies of %@", report.keptEdited.joined(separator: ", ")) }
      return report
    } catch { NSLog("Edit Better: My Titles seeding failed: %@", String(describing: error)); return nil }
  }

  static func typed(_ error: Error) -> StepThreeRoute {
    if case EditError.invalid(let m) = error {
      let code = m.split(separator: ":").first.map(String.init) ?? "invalid"
      let known: Set<String> = ["external_reference", "csp_override", "bad_variable", "lint", "render_failed", "hyperframes_not_installed", "node_missing",
        "ffmpeg_missing", "chrome_missing", "preload_missing", "not_generated", "name_taken", "bad_name", "html_too_large", "bad_html", "path_not_allowed",
        "stale_job", "unknown_job", "claude_turn", "outside_turn", "cancelled", "no_title"]
      if known.contains(code) { return .error(code: code, message: m) }
      return .error(code: "invalid", message: m)
    }
    return .error(code: "invalid", message: String(describing: error))
  }

  static func atTime(_ value: Any?, ctx: StepThreeContext) throws -> Time {
    let rate = ctx.project.settings.frameRate
    if let edit = value as? [String: Any], let pair = edit["edit"] as? [String], pair.count == 2,
      let a = UUID(uuidString: pair[0]), let b = UUID(uuidString: pair[1]) {
      let seq = try Editor.current(ctx.project)
      var t = Time.zero
      for (i, item) in seq.items.enumerated() {
        t = try t + item.duration
        if item.id == a, i + 1 < seq.items.count, seq.items[i + 1].id == b { return t }
      }
      throw ColorCommandError("out_of_bounds", "Those two clips don't meet at a cut")
    }
    if let o = value as? [String: Any], o["edit"] == nil {
      if let text = o["word"] as? String {
        let occurrence: Int
        if let raw = o["occurrence"] {
          guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            number.doubleValue.isFinite, number.doubleValue >= 1,
            number.doubleValue < Double(Int.max), number.doubleValue.rounded(.down) == number.doubleValue else {
            throw ColorCommandError("out_of_bounds", "occurrence must be a whole number starting at 1")
          }
          occurrence = number.intValue
        } else { occurrence = 1 }
        let target = SoundCatalogue.words(text)
        guard !target.isEmpty else { throw ColorCommandError("bad_request", "word is empty; give a spoken word or phrase") }
        let heard = CaptionLayout.heardWords(project: ctx.project, sequencePath: ctx.sequencePath)
        guard !heard.isEmpty else { throw ColorCommandError("not_transcribed", "No transcribed words on this timeline yet; transcribe the speech first") }
        // The caption mapper owns the edited/retimed clock. Only inspect render segments to establish
        // source continuity at a cut; never bridge a removed passage or two overlapping speakers.
        let segments = target.count > 1 ? try RenderPlan.make(ctx.project, sequencePath: ctx.sequencePath).segments : []
        let normalized = heard.map { SoundCatalogue.words($0.word.text) }
        let tokens = normalized.enumerated().flatMap { index, words in
          words.map { (text: $0, index: index) }
        }
        var hits: [Time] = []
        for start in tokens.indices where tokens[start].text == target[0] && tokens.count - start >= target.count {
          // Preserve the sound resolver's single-word match: a piece of a hyphenated/apostrophized
          // record is not a separate heard word. Multi-token requests can still span whole records.
          guard target.count > 1 || normalized[tokens[start].index] == target else { continue }
          var matches = true
          for offset in target.indices {
            let token = tokens[start + offset]
            if token.text != target[offset] { matches = false; break }
            guard offset > 0 else { continue }
            let previous = heard[tokens[start + offset - 1].index], next = heard[token.index]
            if tokens[start + offset - 1].index == token.index { continue }
            guard previous.assetID == next.assetID, previous.key == next.key,
              previous.word.start < next.word.start else { matches = false; break }
            if previous.itemID != next.itemID {
              let continuous = try segments.contains { left in
                guard left.itemID == previous.itemID else { return false }
                return try segments.contains { right in
                  try right.itemID == next.itemID && left.end == right.start &&
                    left.mediaTime(at: left.end) == right.sourceStart
                }
              }
              if !continuous { matches = false; break }
            }
          }
          if matches { hits.append(heard[tokens[start].index].start) }
        }
        guard hits.count >= occurrence else { throw ColorCommandError("word_not_found", "“\(text)” is heard \(hits.count) time(s) on this timeline; choose an audible phrase and occurrence") }
        return try rate.floor(hits[occurrence - 1])
      }
      if let text = o["item"] as? String {
        guard let id = UUID(uuidString: text) else { throw ColorCommandError("bad_request", "item must be a clip id") }
        guard let edge = o["edge"] as? String, edge == "start" || edge == "end" else { throw ColorCommandError("bad_request", "edge is \"start\" or \"end\"") }
        let seq = try Editor.current(ctx.project)
        var t = Time.zero
        for item in seq.items {
          if item.id == id { return edge == "start" ? t : try t + item.duration }
          for c in item.connected where c.item.id == id { let s = try t + c.anchor; return edge == "start" ? s : try s + c.item.duration }
          t = try t + item.duration
        }
        throw ColorCommandError("unknown_item", "That clip isn't in the open timeline")
      }
      throw ColorCommandError("bad_request", "at is seconds, \"playhead\", {word, occurrence?}, {item, edge} or {edit: [outgoing, incoming]}")
    }
    if value is [String: Any] { throw ColorCommandError("bad_request", "at is seconds, \"playhead\" or {edit: [outgoing, incoming]}") }
    if let n = value as? NSNumber {
      guard n.doubleValue.isFinite, n.doubleValue >= 0 else { throw ColorCommandError("out_of_bounds", "at must be 0 or later") }
      return try rate.floor(Time(CMTime(seconds: n.doubleValue, preferredTimescale: 600_000)))
    }
    return try ColorCommandRouter.time(value, playhead: ctx.playhead, rate: rate)
  }

  // MARK: render jobs

  /// Starts the render of a plan as ONE `JobCenter` render job (one at a time, SM-09). Identical inputs reuse the
  /// folder's existing render without rendering (MG-C4). The job's result: the render file and the imported asset with
  /// its `generated` record (not yet on the timeline).
  /// Fixes 2 + 8: the pristine `src/` is copied now (it never changes afterwards, and the caller's source may be a
  /// temporary folder); everything that is rewritten per render (stage, check, values, tmp, the partial file) lives in a
  /// per-attempt work folder that is prepared INSIDE the render queue (one at a time, SM-09) and removed on every exit:
  /// success, failure, cancel. Kept: `src/`, the finished movie, `receipt.json`.
  public static func startRender(_ plan: MotionGraphics.RenderPlan, name: String, host: StepThreeHost, binding: JobBinding? = nil) throws -> JobID {
    let lib = try library(host)
    let job = try MotionGraphics.prepareSource(plan, library: lib)
    let resources = resources
    let fileName = safeFileName(name) + ".mov"
    let out = job.appendingPathComponent(fileName), key = plan.key
    // GLASS: a glass title's shape-pass movie sits beside its movie; reuse needs both (VENDOR.md "Glass titles").
    let glass = GlassTitles.declares(plan.variables) ? GlassTitles.companionURL(out) : nil
    @Sendable func rendered() -> Bool {
      let receipt = (try? Data(contentsOf: job.appendingPathComponent("receipt.json"))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
      return FileManager.default.fileExists(atPath: out.path) && receipt?["key"] as? String == key
        && (glass.map { FileManager.default.fileExists(atPath: $0.path) } ?? true)
    }
    // B9: a missing tool is said at once, before any job is queued (the job would only fail later with the same words).
    if !rendered() { try HyperFramesRunner.requireInstalled(library: lib) }
    let id = host.s3Jobs.start(kind: .render, label: "Render \(name)", binding: binding) { progress in
      let fm = FileManager.default
      let receiptURL = job.appendingPathComponent("receipt.json")
      if !rendered() {   // identical inputs already rendered (MG-C4), or an identical earlier request just finished: join it
        try Task.checkCancellation()
        // The existing serial job still owns this work. File copying, dependency discovery
        // (otool) and frame hashing must not block the actor serving graphic controls.
        let preparation=Task.detached(priority:.userInitiated) { () throws -> (URL,HyperFramesRunner.Install) in
          let files=FileManager()
          try Task.checkCancellation()
          let work=try MotionGraphics.prepareAttempt(plan,library:lib)
          do {
            try Task.checkCancellation()
            let install=try HyperFramesRunner.install(library:lib,preload:resources.appendingPathComponent("MotionTemplate/eb-hf-preload.mjs"))
            try Task.checkCancellation()
            return (work,install)
          } catch { try? files.removeItem(at:work);throw error }
        }
        let (work,install)=try await withTaskCancellationHandler { try await preparation.value } onCancel: { preparation.cancel() }
        defer { try? fm.removeItem(at: work) }
        try Task.checkCancellation()
        let result = try await HyperFramesRunner.render(job: work, install: install, fps: plan.fps, fileName: fileName) { p in Task { @MainActor in progress(p) } }
        try Task.checkCancellation()
        if !rendered() {
          if let glass {   // both movies are published before the receipt says the render is done
            guard let shape = result.glass else { throw EditError.invalid("render_failed: the glass shape pass did not render") }
            if fm.fileExists(atPath: glass.path) { try fm.removeItem(at: glass) }
            try fm.moveItem(at: shape, to: glass)
          }
          if fm.fileExists(atPath: out.path) { try fm.removeItem(at: out) }
          try fm.moveItem(at: result.file, to: out)
          var receipt: [String: Any] = ["key": plan.key, "width": plan.width, "height": plan.height, "fps": plan.fps,
            "version": plan.toolVersion, "renderSeconds": result.seconds]
          if let s = plan.seconds { receipt["secondsOverride"] = s }   // fix 5: the length asked at creation
          try JSONSerialization.data(withJSONObject: receipt, options: .sortedKeys).write(to: receiptURL)
        }
        renderSeconds[job.path] = result.seconds
      }
      try Task.checkCancellation()
      var asset = try await host.s3Import(out, purpose: .readMedia)
      let imported=asset
      let reading=Task.detached(priority:.userInitiated) { try BuildMarksProbe.generated(asset:imported,source:job.appendingPathComponent("src")) }
      asset.buildMarks=try await withTaskCancellationHandler { try await reading.value } onCancel: { reading.cancel() }
      try Task.checkCancellation()
      let seconds = asset.duration.cmTime.seconds
      asset.generated = GeneratedSource(folder: plan.relativeFolder(), toolVersion: plan.toolVersion, htmlDigest: plan.stageDigest,
        variables: plan.variables, values: plan.values, fps: Double(plan.fps), width: plan.width, height: plan.height, seconds: seconds, purpose: plan.purpose)
      try StepThreeEdits.validate(generated: asset.generated!)
      progress(1)
      return JobResult(file: out, asset: asset, message: name)
    }
    jobs[id] = JobInfo(name: name, plan: plan, job: job)
    return id
  }
  /// Waits for a render job to finish. A panel caller's job is cancelled when its turn ends (Stop) while it waits.
  public static func finish(_ id: JobID, host: StepThreeHost, session: UUID?) async throws -> JobResult {
    while true {
      let status = try await host.s3Jobs.wait(id, seconds: 0.5)
      switch status.state {
      case .completed, .committed:
        guard let result = status.result else { throw ColorCommandError("render_failed", "The render finished without a file") }
        return result
      case .failed: throw MotionGraphicActions.failure(status.message)
      case .cancelled, .dropped: throw ColorCommandError("cancelled", "The render was cancelled")
      case .queued, .running, .waiting:
        if let session, host.s3TurnSession != session { host.s3Jobs.cancel(id); throw ColorCommandError("cancelled", "Claude's turn ended") }
      }
    }
  }
  /// The plain text of a failed render job's message (the inspector's status line).
  public static func failureText(_ message: String) -> String { failure(message).message }
  static func failure(_ message: String) -> ColorCommandError {
    // JobCenter keeps `String(describing: error)` (EditError prints its message): the code is the text before ":".
    let m = message
    let code = m.split(separator: ":").first.map(String.init) ?? "render_failed"
    let known: Set<String> = ["lint", "render_failed", "hyperframes_not_installed", "node_missing", "ffmpeg_missing", "chrome_missing", "preload_missing"]
    return ColorCommandError(known.contains(code) ? code : "render_failed", m)
  }

  // MARK: MG-01 create, MG-05 place

  public static func create(name: String, html: String, seconds: Double, purpose: GeneratedPurpose, host: StepThreeHost, source: CommandSource) throws -> JobID {
    let lib = try library(host)
    let incoming = lib.appendingPathComponent(MotionGraphics.generatedFolder).appendingPathComponent("_incoming").appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: incoming) }
    try MotionGraphics.compositionFromHTML(html, template: template, fonts: resources.appendingPathComponent("Fonts"), into: incoming)
    var plan = try MotionGraphics.plan(source: incoming, project: host.s3Project, seconds: seconds, purpose: purpose)
    plan.sourceDigest = MotionGraphics.sha256(Data((plan.sourceDigest + "\u{0}" + name).utf8))
    return try startRender(plan, name: name, host: host)
  }
  /// MG-05: imports nothing new (the job already did); connects the render on the first free lane above the storyline.
  public static func placeOperation(asset: Asset, at: Time, lane: Int?, project: Project) throws -> EditOperation {
    guard let g = asset.generated else { throw EditError.invalid("not_generated") }
    let rate = project.settings.frameRate
    let item = try TimelineItem.clip(asset, rate: rate)
    let start = try MotionGraphics.placementStart(at, duration: item.duration, purpose: g.purpose, rate: rate)
    let seq = try Editor.current(project)
    let resolved = try lane ?? MotionGraphics.freeLane(in: seq, at: start, duration: item.duration)
    return try GeneratedEdits.place(asset, at: start, lane: resolved, project: project)
  }
  static func placedReply(op: EditOperation, asset: Asset, job: JobID?) -> [String: Any] {
    var reply: [String: Any] = ["asset": asset.id.uuidString, "file": asset.path, "seconds": asset.duration.cmTime.seconds]
    if let job { reply["job"] = job.uuidString }
    if case .named(_, .batch(let ops)) = op { for case .connect(let item, let at, let lane) in ops { reply["item"] = item.id.uuidString; reply["at"] = at.cmTime.seconds; reply["lane"] = lane } }
    return reply
  }
  public static func placeFinished(job: JobID, at: Time, lane: Int?, host: StepThreeHost, project: Project) throws -> (EditOperation, [String: Any]) {
    guard let status = host.s3Jobs.status(job) else { throw ColorCommandError("unknown_job", "No job with that id") }
    guard [.completed, .committed].contains(status.state), let asset = status.result?.asset else {
      throw ColorCommandError("not_ready", "That render is \(status.state.rawValue)\(status.message.isEmpty ? "" : ": " + status.message)")
    }
    let op = try placeOperation(asset: asset, at: at, lane: lane, project: project)
    return (op, placedReply(op: op, asset: asset, job: job))
  }
  public static func placeAgain(item: UUID, at: Time, lane: Int?, project: Project) throws -> (EditOperation, [String: Any]) {
    let (_, asset) = try generatedClip(item, project: project)
    let op = try placeOperation(asset: asset, at: at, lane: lane, project: project)
    return (op, placedReply(op: op, asset: asset, job: nil))
  }

  /// The document generation of a host that has one (Workspace, the checks' host), captured when a render is asked for.
  public static func documentGeneration(_ host: StepThreeHost) -> UInt64? { (host as? JobCommitHost)?.jobDocumentGeneration }
  /// Fix 6, the ONE "render, then place" step (the inspector's My Titles row and `motion_graphic_from_saved`): waits
  /// for the render, then builds the placement only if the SAME document is still open: `generation` (captured when the
  /// render was asked for) must equal the host's now, checked on the main actor with no suspension before the caller
  /// applies the operation. Another project opened meanwhile → `stale_job`, nothing placed anywhere.
  public static func placeWhenRendered(_ job: JobID, at: Time, lane: Int?, host: StepThreeHost, generation: UInt64?, session: UUID?) async throws -> (EditOperation, Asset) {
    let result = try await finish(job, host: host, session: session)
    guard let asset = result.asset else { throw ColorCommandError("render_failed", "The render produced no clip") }
    guard generation == documentGeneration(host) else {
      throw ColorCommandError("stale_job", "The project changed while the graphic rendered, so it wasn't added")
    }
    return (try placeOperation(asset: asset, at: at, lane: lane, project: host.s3Project), asset)
  }

  // MARK: My Titles (§3.1, MG-11)

  /// `motion_graphic_from_saved` and the hand path (inspector My Titles row): one render job of the named title with
  /// `defaultValues` (captionSafe from the caption track, §3.2) plus the explicit values.
  public static func fromSaved(name: String, explicit: [String: Any], host: StepThreeHost, source: CommandSource) throws -> (job: JobID, plan: MotionGraphics.RenderPlan) {
    let plan = try savedPlan(name: name, explicit: explicit, host: host)
    return (try startRender(plan, name: name, host: host), plan)
  }
  static func savedPlan(name: String, explicit: [String: Any], host: StepThreeHost) throws -> MotionGraphics.RenderPlan {
    let lib = try library(host)
    ensureSeeded(library: lib)
    guard let title = MotionGraphics.myTitle(named: name, library: lib) else {
      throw ColorCommandError("no_title", "No title called \"\(name)\" in My Titles (my_titles_list)")
    }
    var plan = try MotionGraphics.plan(source: title.folder, project: host.s3Project, explicit: explicit)
    plan.sourceDigest = MotionGraphics.sha256(Data((plan.sourceDigest + "\u{0}" + name).utf8))
    return plan
  }
  /// Place once, then finish the accepted plan through the same bound job as a knob edit.
  public static func placeSaved(name: String, explicit: [String: Any], at: Time, host: StepThreeHost, source: CommandSource,
    generation: UInt64?) async throws -> [String: Any] {
    guard let preview = host as? any GraphicPreviewHost else {
      let started = try fromSaved(name: name, explicit: explicit, host: host, source: source)
      let (op, asset) = try await placeWhenRendered(started.job, at: at, lane: nil, host: host, generation: generation, session: source.panelSession)
      try host.s3Apply(op, source: source)
      return placedReply(op: op, asset: asset, job: started.job)
    }
    var plan = try savedPlan(name: name, explicit: explicit, host: host)
    let library = try library(host)
    try HyperFramesRunner.requireInstalled(library: library)
    let folder = try MotionGraphics.prepareSource(plan, library: library)
    plan.source = folder.appendingPathComponent("src")
    let seconds = try await preview.graphicPlacementDuration(plan: plan)
    guard generation == documentGeneration(host) else { throw ColorCommandError("stale_job", "The project changed while the title was prepared") }
    if let session = source.panelSession, host.s3TurnSession != session { throw ColorCommandError("cancelled", "Claude's turn ended") }
    let duration = try Time(Int64((seconds * Double(plan.fps)).rounded()), Int32(plan.fps))
    var asset = Asset(path: folder.appendingPathComponent(safeFileName(name) + ".mov").path,
      identity: MediaIdentity(fileSize: 0, modificationDate: Date(), duration: duration), kind: .videoOnly,
      duration: duration, width: plan.width, height: plan.height, frameRate: FrameRate(Int32(plan.fps)), codec: "ap4h")
    asset.inputProfile = .rec709
    // Generated titles have no source timecode, just like their normally imported finished movies.
    asset.timecodeInspected = true
    var generated = GeneratedSource(folder: plan.relativeFolder(), toolVersion: plan.toolVersion, htmlDigest: plan.stageDigest,
      variables: plan.variables, values: plan.values, fps: Double(plan.fps), width: plan.width, height: plan.height, seconds: seconds, purpose: plan.purpose)
    generated.pendingPlan = plan; asset.generated = generated
    let op = try placeOperation(asset: asset, at: at, lane: nil, project: host.s3Project)
    try host.s3Apply(op, source: source)
    let job = try startBound(plan, asset: asset, host: host, source: source, label: "Graphic")
    return placedReply(op: op, asset: asset, job: job)
  }
  public static func myTitlesList(host: StepThreeHost) throws -> [String: Any] {
    let lib = try library(host)
    ensureSeeded(library: lib)
    let titles = MotionGraphics.myTitles(library: lib).map { t -> [String: Any] in
      var row: [String: Any] = ["name": t.name, "purpose": t.purpose.rawValue, "knobs": t.variables.filter { $0.id != GlassTitles.maskKnob }.map(variableRow)]
      if let s = t.sidecar { row["length_knob"] = s.lengthKnob ?? NSNull(); row["length_mode"] = s.lengthMode; row["caption_safe_knob"] = s.captionSafeKnob ?? NSNull() }
      if t.kit == "keyword-slam" { row["note"] = "Use ONLY when the person asks for Keyword Slam by name or by its effect." }
      return row
    }
    return ["titles": titles, "caption_safe_default": host.s3Project.captions?.enabled == true]
  }
  static func variableRow(_ v: MotionVariable) -> [String: Any] {
    var row: [String: Any] = ["id": v.id, "type": v.type.rawValue, "label": v.label, "default": json(v.defaultValue)]
    if let lo = v.min { row["min"] = lo }; if let hi = v.max { row["max"] = hi }
    if let o = v.options { row["options"] = o.map(\.value) }
    return row
  }
  static func json(_ v: VariableValue) -> Any {
    switch v { case .string(let s): return s; case .number(let n): return n; case .boolean(let b): return b; case .color(let c): return c }
  }
  public static func save(item: UUID, name: String, host: StepThreeHost) async throws -> [String: Any] {
    let lib = try library(host)
    let (_, asset) = try generatedClip(item, project: host.s3Project)
    let picture = await poster(of: URL(fileURLWithPath: asset.path))
    let dst = try MotionGraphics.saveToMyTitles(generated: asset.generated!, library: lib, name: name, poster: picture)
    return ["name": dst.lastPathComponent, "folder": dst.path]
  }
  /// A 480-pixel-wide PNG of the render's middle frame, composited over mid grey so a see-through title reads.
  public static func poster(of movie: URL) async -> Data? {
    let asset = AVURLAsset(url: movie)
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true; generator.maximumSize = CGSize(width: 480, height: 480)
    generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
    let duration = (try? await asset.load(.duration)) ?? .zero
    let image = try? await generator.image(at: CMTime(seconds: duration.seconds / 2, preferredTimescale: 600)).image
    guard let image else { return nil }
    let w = image.width, h = image.height
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.setFillColor(CGColor(gray: 0.35, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    guard let flat = ctx.makeImage() else { return nil }
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, flat, nil)
    return CGImageDestinationFinalize(dest) ? data as Data : nil
  }

  // MARK: MG-09 / MG-10 / MG-13 value changes

  /// The clip and its generated asset (`not_generated` otherwise).
  public static func generatedClip(_ item: UUID, project: Project) throws -> (TimelineItem, Asset) {
    let seq = try Editor.current(project)
    guard let placed = try ReadCommandRouter.placed(seq).first(where: { $0.item.id == item }) else { throw ColorCommandError("unknown_item", "No clip with that id here") }
    guard case .asset(let clip) = placed.item.content, let asset = project.assets.first(where: { $0.id == clip.assetID }), asset.generated != nil else {
      throw ColorCommandError("not_generated", "That clip isn't a motion graphic")
    }
    return (placed.item, asset)
  }
  /// One bound value change (MG-13): a newer change to the same clip supersedes older pending jobs (JobCenter), and the
  /// swap commits through `JobCenter.commit` (refused unless `generated` still equals the value the job started from).
  /// Fixes 4 + 5: the change starts from the NEWEST PENDING render of this clip when there is one (so a second quick
  /// change to another knob keeps the first, which it supersedes), else from the committed values; the length asked
  /// for at creation (`motion_graphic_create` seconds) rides along on every ordinary value change.
  public static func set(item: UUID, explicit: [String: Any], host: StepThreeHost, source: CommandSource) throws -> JobID {
    let (asset, plan) = try changePlan(item: item, explicit: explicit, host: host)
    return try startBound(plan, asset: asset, host: host, source: source, label: changedLabel(explicit, variables: asset.generated!.variables))
  }
  /// The newest render of this clip that is still on its way (queued, running, or finished but not yet swapped in)
  /// and was started from the clip's CURRENT committed state in this document; nil otherwise.
  static func pendingPlan(_ asset: Asset, host: StepThreeHost) -> JobInfo? {
    guard let id = latestJob[asset.id], let status = host.s3Jobs.status(id), [.queued, .running, .completed, .waiting].contains(status.state),
      let binding = status.binding, binding.assetID == asset.id, binding.expected == .generated(asset.generated!),
      binding.documentGeneration == documentGeneration(host), let info = jobs[id] else { return nil }
    return info
  }
  /// The `seconds` a generated clip was created with (its job folder's receipt), nil when its own knobs decide.
  static func secondsOverride(_ g: GeneratedSource, library: URL) -> Double? {
    let receipt = (try? Data(contentsOf: library.appendingPathComponent(g.folder).appendingPathComponent("receipt.json")))
      .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    return (receipt?["secondsOverride"] as? NSNumber)?.doubleValue
  }
  public static func rewrite(item: UUID, html: String, host: StepThreeHost, source: CommandSource) throws -> JobID {
    let (_, asset) = try generatedClip(item, project: host.s3Project)
    let g = asset.generated!
    let lib = try library(host)
    let src = lib.appendingPathComponent(g.folder).appendingPathComponent("src")
    let incoming = lib.appendingPathComponent(MotionGraphics.generatedFolder).appendingPathComponent("_incoming").appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: incoming) }
    try MotionGraphics.compositionFromHTML(html, template: src, fonts: nil, into: incoming)
    var plan = try MotionGraphics.plan(source: incoming, project: host.s3Project, seconds: g.seconds, purpose: g.purpose)
    plan.sourceDigest = MotionGraphics.sha256(Data((plan.sourceDigest + "\u{0}" + displayName(asset)).utf8))
    return try startBound(plan, asset: asset, host: host, source: source, label: "Graphic")
  }
  /// The render's file name (= the clip's name on the timeline): the title's name, path-safe.
  public static func safeFileName(_ name: String) -> String {
    let cleaned = name.map { "/:\\\0".contains($0) || $0.isNewline ? "-" : $0 }.reduce(into: "") { $0.append($1) }
      .trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "."))
    let short = String(cleaned.prefix(80))
    return short.isEmpty ? "Graphic" : short
  }
  static func displayName(_ asset: Asset) -> String { URL(fileURLWithPath: asset.path).deletingPathExtension().lastPathComponent }
  static func changedLabel(_ explicit: [String: Any], variables: [MotionVariable]) -> String {
    explicit.count == 1 ? (variables.first { $0.id == explicit.keys.first }?.label ?? "Graphic") : "Graphic"
  }
  /// Undo/Redo restores the accepted plan through the same render, binding and preview path.
  public static func resume(plan: MotionGraphics.RenderPlan, asset: Asset, host: StepThreeHost) throws {
    _ = try startBound(plan, asset: asset, host: host, source: .external, label: "Graphic")
  }
  static func startBound(_ plan: MotionGraphics.RenderPlan, asset: Asset, host: StepThreeHost, source: CommandSource, label: String) throws -> JobID {
    guard let commitHost = host as? JobCommitHost else { throw ColorCommandError("not_available", "No background jobs here") }
    if source.panelSession == nil, host is any GraphicPreviewHost,
      !commitHost.jobHistoryPermits(.hand) { throw EditError.invalid("claude_turn") }
    // Stage before accepting so a saved pending value owns its source even if the original disappears.
    var accepted = plan
    let library = try library(host)
    accepted.source = try MotionGraphics.prepareSource(plan, library: library).appendingPathComponent("src")
    if source.panelSession == nil {
      try (host as? any GraphicPreviewHost)?.acceptGraphicChange(asset: asset.id, plan: accepted, title: "Change " + label)
    }
    guard let current = host.s3Project.assets.first(where: { $0.id == asset.id }), let generated = current.generated else {
      throw EditError.invalid("not_generated")
    }
    let binding = JobBinding(documentGeneration: commitHost.jobDocumentGeneration, source: source.panelSession.map { .panel($0) } ?? .hand,
      assetID: current.id, identity: current.identity, expected: .generated(generated))
    let id = try startRender(accepted, name: displayName(current), host: host, binding: binding)
    latestJob[asset.id] = id
    (host as? any GraphicPreviewHost)?.offerGraphicPreview(plan:accepted,job:id,binding:binding)
    let jobs = host.s3Jobs
    Task { @MainActor [weak host] in
      // The commit follows completion on the main actor (JobCenter.wait polls every 20 ms; TU-03's grace is 250 ms).
      while let s = jobs.status(id), [.queued, .running].contains(s.state) { _ = try? await jobs.wait(id, seconds: 600) }
      defer { (host as? any GraphicPreviewHost)?.finishGraphicPreview(job:id) }
      guard let host, let status = jobs.status(id), status.state == .completed, let render = status.result?.asset else {
        if let host, documentGeneration(host) == binding.documentGeneration, let s = jobs.status(id), s.state == .failed { host.s3Status("The graphic didn't render: " + failure(s.message).message) }
        return
      }
      guard let current = host.s3Project.assets.first(where: { $0.id == asset.id }), current.generated != nil,
        MotionGraphics.generatedReferenceCount(asset.id,in:host.s3Project) > 0 else { jobs.cancel(id); return }
      let op = EditOperation.named("Change \(label)", .replaceGeneratedMedia(assetID: current.id, path: render.path, identity: render.identity,
        duration: render.duration, generated: render.generated!, expected: current.generated!))
      do {
        let state = try jobs.commit(id, op)
        if state == .committed { host.s3Status("Changed \(label.lowercased()).") }
        while jobs.status(id)?.state == .waiting { _ = try? await jobs.wait(id, seconds: 600) }
      } catch { host.s3Status("The new graphic couldn't be swapped in: \(error)") }
    }
    return id
  }

  // MARK: MG-04 stills, MG-08 guides, MG-10 state

  public static func addAsset(target: UUID, still: UUID, host: StepThreeHost) throws -> [String: Any] {
    let project = host.s3Project
    guard let image = project.assets.first(where: { $0.id == still }), image.kind == .stillImage else { throw ColorCommandError("bad_request", "asset must be an imported still") }
    let src: URL
    if let info = jobs[target] { src = info.job.appendingPathComponent("src") }
    else { let (_, a) = try generatedClip(target, project: project); src = try library(host).appendingPathComponent(a.generated!.folder).appendingPathComponent("src") }
    let file = URL(fileURLWithPath: image.path)
    try PathPolicy.current(project: project, package: host.s3Package).check(file, for: .readMedia)
    let folder = src.appendingPathComponent("assets/images")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let dst = folder.appendingPathComponent(file.lastPathComponent)
    if !FileManager.default.fileExists(atPath: dst.path) { try FileManager.default.copyItem(at: file, to: dst) }
    return ["path": "assets/images/" + file.lastPathComponent, "note": "Reference it with this relative path in motion_graphic_rewrite."]
  }
  public static func guide(_ topic: String?) throws -> [String: Any] {
    let fm = FileManager.default
    let topics = ((try? fm.contentsOfDirectory(atPath: guides.path)) ?? []).filter { $0.hasSuffix(".md") && $0 != "README.md" }.map { String($0.dropLast(3)) }.sorted()
    guard let topic, !topic.isEmpty else { return ["topics": topics] }
    guard topics.contains(topic) else { throw ColorCommandError("bad_request", "Unknown topic; one of \(topics.joined(separator: ", "))") }
    return ["topic": topic, "text": try String(contentsOf: guides.appendingPathComponent(topic + ".md"), encoding: .utf8)]
  }
  public static func stateReply(items: [UUID]?, ctx: StepThreeContext) throws -> [String: Any] {
    let project = ctx.project
    let seq = try Editor.current(project)
    var rows: [[String: Any]] = []
    for p in try ReadCommandRouter.placed(seq) {
      if let items, !items.contains(p.item.id) { continue }
      guard case .asset(let clip) = p.item.content, let asset = project.assets.first(where: { $0.id == clip.assetID }), let g = asset.generated else {
        if items != nil { throw ColorCommandError("not_generated", "\(p.item.id.uuidString) isn't a motion graphic") }
        continue
      }
      var row: [String: Any] = ["item": p.item.id.uuidString, "name": p.item.name, "folder": g.folder, "purpose": g.purpose.rawValue,
        "variables": g.variables.filter { $0.id != GlassTitles.maskKnob }.map(variableRow), "values": Dictionary(uniqueKeysWithValues: g.values.filter { $0.key != GlassTitles.maskKnob }.map { ($0.key, json($0.value)) }),
        "file": asset.path, "seconds": g.seconds, "width": g.width, "height": g.height, "fps": g.fps, "start": p.start.cmTime.seconds, "lane": p.lane]
      if let job = latestJob[asset.id], let s = ctx.host?.s3Jobs.status(job) { row["job"] = ["job": job.uuidString, "state": s.state.rawValue, "progress": s.progress, "message": s.message] }
      rows.append(row)
    }
    return ["items": rows]
  }
}
