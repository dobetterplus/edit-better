import Foundation

/// Optional panel bridge. Ordinary sockets and background job commits keep their existing doors.
@MainActor public protocol MasterPlanHost: CommandHost {
  var masterDocument: DocumentBinding { get }
  func masterAuthorize(_ request: [String: Any], source: CommandSource) throws
  func masterPropose(_ request: [String: Any], source: CommandSource) async throws -> [String: Any]
}

/// A cut's only source of truth: frame intervals, the exact existing edit operations, and words from that snapshot.
public struct MasterCutPlan: Sendable {
  public struct Removal: Sendable {
    public let start: Time, end: Time
    public let item: TimelineItem
    public let words: String
    public var restored = false
  }
  public struct Token: Equatable, Sendable {
    public let text: String
    public let removal: Int?
  }
  public var removals: [Removal]
  public let tokens: [Token]

  @MainActor public static func make(_ request: [String: Any], project: Project, master: UUID) throws -> MasterCutPlan {
    let sequence = try Editor.current(project), rate = project.settings.frameRate
    guard let original = sequence.items.first(where: { $0.id == master }), case .asset(let clip) = original.content,
      clip.retime == nil else { throw EditError.invalid("Choose the raw master in the storyline first.") }
    let placements = try ReadCommandRouter.placed(sequence)
    guard let placement = placements.first(where: { $0.item.id == master && $0.parent == nil }),
      let rows = request["remove"] as? [[String: Any]] else { throw EditError.invalid("The cut needs remove: [{start_frame, end_frame}] on the current timeline.") }
    let heard = CaptionLayout.heardWords(project: project, sequencePath: project.timelineHistory, items: [master])
    guard !heard.isEmpty else { throw EditError.invalid("Transcribe the selected master before proposing a cut.") }
    var spans: [(Time, Time)] = []
    for row in rows {
      guard Set(row.keys) == ["start_frame", "end_frame"], let a = row["start_frame"] as? Int64, let b = row["end_frame"] as? Int64 else {
        throw EditError.invalid("Cut bounds must be whole project frame numbers.")
      }
      let start = try rate.time(a), end = try rate.time(b)
      guard start >= placement.start, end <= (try placement.start + original.duration), start < end else { throw EditError.invalid("A cut span is outside the selected master.") }
      spans.append((start, end))
    }
    spans.sort { $0.0 < $1.0 }
    for i in spans.indices.dropFirst() where spans[i-1].1 > spans[i].0 { throw EditError.invalid("Cut spans overlap.") }
    guard (try spans.reduce(Time.zero) { try $0 + ($1.1 - $1.0) }) < original.duration else { throw EditError.invalid("The proposed cut removes the whole master.") }
    // Refuse a half-word boundary: the transcript must describe the actual deleted speech exactly.
    for word in heard {
      for span in spans where word.end > span.0 && word.start < span.1 {
        let start = try rate.floor(word.start), end = try rate.floor(word.end)
        guard span.0 <= start, span.1 >= end else { throw EditError.invalid("A cut splits a spoken word; use its frame bounds.") }
      }
    }
    var trial = try Editor(project)
    let removed = try perform(spans: spans, words: heard, project: { trial.project }, apply: { try trial.apply($0) })
    let tokens = heard.map { word in Token(text: word.word.text, removal: removed.firstIndex { word.end > $0.start && word.start < $0.end }) }
    return MasterCutPlan(removals: removed, tokens: tokens)
  }
  /// The validated commands share this resolver for dry trial and the real turn. Each blade may mint new IDs;
  /// find the actual isolated piece before deleting it, rather than copying a dry-run UUID into a future command.
  @MainActor private static func perform(spans: [(Time, Time)], words: [CaptionHeardWord], project: () -> Project,
    apply: (EditOperation) throws -> Void) throws -> [Removal] {
    var removed: [Removal] = []
    @MainActor func command(_ q: [String: Any]) throws {
      let p = project()
      let context = BatchContext(selection: [], playhead: .zero, editTarget: .zero, selectedEdge: .empty,
        sequencePath: p.timelineHistory, source: .external)
      let op = try CommandBatchPlanner.planSynchronous(["cmd": "batch", "name": "proposed cut", "commands": [q]],
        project: p, context: context, table: [StepThreeBatchChildRouting()])
      try apply(op)
    }
    for span in spans.reversed() {
      let rate = project().settings.frameRate
      try command(["cmd": "blade", "at": Timecode.format(span.1, rate: rate)])
      try command(["cmd": "blade", "at": Timecode.format(span.0, rate: rate)])
      guard let piece = try ReadCommandRouter.placed(Editor.current(project())).first(where: {
        $0.parent == nil && $0.start == span.0 && $0.item.duration == (try? span.1 - span.0)
      }) else { throw EditError.invalid("The cut did not isolate its displayed source interval.") }
      removed.append(Removal(start: span.0, end: span.1, item: piece.item,
        words: words.filter { $0.end > span.0 && $0.start < span.1 }.map(\.word.text).joined(separator: " ")))
      try command(["cmd": "delete", "items": [piece.item.id.uuidString]])
    }
    return removed.sorted { $0.start < $1.start }
  }
  @MainActor public mutating func apply(project: () -> Project, apply: (EditOperation) throws -> Void) throws {
    let heard = CaptionLayout.heardWords(project: project(), sequencePath: project().timelineHistory)
    removals = try Self.perform(spans: removals.map { ($0.start, $0.end) }, words: heard, project: project, apply: apply)
  }
  public var display: [(text: String, deleted: Bool)] {
    tokens.map { ($0.text, $0.removal.map { !removals[$0].restored } ?? false) }
  }
  public mutating func keep(_ phrase: String) throws -> EditOperation {
    let needle = Self.normalized(phrase)
    let matches = removals.indices.filter { !removals[$0].restored && !needle.isEmpty && (" " + Self.normalized(removals[$0].words) + " ").contains(" " + needle + " ") }
    guard matches.count == 1, let i = matches.first else { throw EditError.invalid("Name words from one struck passage so I can restore that passage.") }
    let shift = try removals.prefix(i).filter { !$0.restored }.reduce(Time.zero) { try $0 + ($1.end - $1.start) }
    let at = try removals[i].start - shift
    removals[i].restored = true
    return .named("keep passage", .insert(removals[i].item, at: at))
  }
  private static func normalized(_ text: String) -> String {
    text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
  }
}

/// Validated executable beats, never a prose list paired with a different set of edits.
@MainActor public struct MasterGraphicBeat {
  public let name: String, purpose: String, layout: String, anchor: String
  public let seconds: Double
  public let command: [String: Any]
  /// A footage beat is an ordered recipe of ordinary commands. `bind` and `$name` are local to this beat.
  public let recipe: [[String: Any]]?
  /// Original validated row, retained only in this conversation for resolving unplaced speech anchors again.
  public let proposal: [String: Any]
  public let time: Time
  public let targets: [UUID: UUID]
  public let action: String
  public static func make(_ value: [String: Any], host: StepThreeHost, previousTime: Time? = nil) throws -> MasterGraphicBeat {
    guard let name = value["name"] as? String, !name.isEmpty,
      let purpose = value["purpose"] as? String, !purpose.isEmpty,
      let layout = value["layout"] as? String, !layout.isEmpty,
      let seconds = value["seconds"] as? Double, seconds.isFinite, seconds > 0,
      value["commands"] != nil || value["command"] != nil else {
      throw EditError.invalid("Each beat needs name, purpose, layout, seconds and a command or footage commands.")
    }
    guard let at = value["at"] as? [String: Any], let words = at["word"] as? String, !words.isEmpty else { throw EditError.invalid("Each beat needs at: {word, occurrence} on the cut timeline.") }
    let ctx = StepThreeContext(project: host.s3Project, selection: [], playhead: .zero, sequencePath: host.s3SequencePath, source: .external, host: host)
    let time = try MotionGraphicActions.atTime(at, ctx: ctx)
    let anchor = words + " (occurrence \((at["occurrence"] as? Int) ?? 1))"
    if var commands = value["commands"] as? [[String: Any]] {
      var value = value
      if let previousTime {
        let delta = try (time - previousTime).cmTime.seconds
        for i in commands.indices {
          // Source ranges stay fixed; only timeline placement and animation follow the words.
          for key in ["at_s", "time"] {
            if let old = commands[i][key] as? Double { commands[i][key] = old + delta }
          }
        }
        value["commands"] = commands
      }
      guard value["command"] == nil, !commands.isEmpty else { throw EditError.invalid("Use either one command or one nonempty footage recipe.") }
      let targets = try validateFootage(commands, value: value, time: time, seconds: seconds, project: host.s3Project)
      return MasterGraphicBeat(name: name, purpose: purpose, layout: layout, anchor: anchor, seconds: seconds,
        command: [:], recipe: commands, proposal: value, time: time, targets: targets,
        action: "Footage · " + commands.map { row in
          switch row["cmd"] as? String {
          case "place_clip":
            let asset = host.s3Project.assets.first { $0.id.uuidString == row["asset"] as? String }
            return "\(asset.map { URL(fileURLWithPath: $0.path).lastPathComponent } ?? "B-roll") source \(row["source_in_s"] ?? "?")–\(row["source_out_s"] ?? "?")s → \(row["at_s"] ?? "?")s, \(row["mode"] ?? "?") lane \(row["lane"] ?? 0), video only"
          case "lift_to_lane": return "Original speaker pieces → lane \(row["lane"] ?? "?"), voice stays on"
          case "set_keyframe": return "\(row["path"] ?? "?") at \(row["time"] ?? "?")s = \(row["value"] ?? "?")"
          default: return String(describing: row)
          }
        }.joined(separator: "\n"))
    }
    guard var command = value["command"] as? [String: Any], let cmd = command["cmd"] as? String,
      ["motion_graphic_from_saved", "motion_graphic_list", "picture_in_picture", "split_layout", "apply_saved_move", "apply_move", "set_keyframe"].contains(cmd) else {
      throw EditError.invalid("Each graphics beat needs name, purpose, layout, seconds and one existing title, list, PiP, split or move command.")
    }
    if let message = CommandKeys.refusal(command) { throw EditError.invalid(message) }
    var targets: [UUID: UUID] = [:]
    // Force explicit targets for moves/layouts: changing selection during a request must not retarget it.
    if cmd == "motion_graphic_from_saved" {
      guard let titleName = command["name"] as? String else { throw EditError.invalid("Name a title from My Titles.") }
      let library = try MotionGraphicActions.library(host); MotionGraphicActions.ensureSeeded(library: library)
      guard let title = MotionGraphics.myTitle(named: titleName, library: library) else { throw EditError.invalid("That title is not in My Titles.") }
      _ = try MotionGraphics.plan(source: title.folder, project: host.s3Project, explicit: command["values"] as? [String: Any] ?? [:])
      command["at"] = at
    } else if cmd == "motion_graphic_list" {
      command["at"] = at
      let request = try ListicleSet.request(command, ctx: ctx)
      _ = try ListicleSet.plans(request, project: host.s3Project)
      let last = try ListicleSet.landing(request.items.count - 1, at: time, spacing: request.spacing,
        lead: request.heading == nil ? 0 : ListicleSet.headingLead, rate: host.s3Project.settings.frameRate)
      guard last < (try time + EditCommandRouter.frameTime(seconds: seconds, rate: host.s3Project.settings.frameRate)) else {
        throw EditError.invalid("The list needs enough time for every bullet to land.")
      }
    } else {
      guard command["item"] is String || (command["items"] as? [String])?.isEmpty == false else { throw EditError.invalid("Name the clip IDs for each layout or move.") }
      let ids = (command["items"] as? [String]) ?? [command["item"] as? String ?? ""]
      let placements = try ReadCommandRouter.placed(Editor.current(host.s3Project))
      let duration = try EditCommandRouter.frameTime(seconds: seconds, rate: host.s3Project.settings.frameRate)
      guard duration > .zero else { throw EditError.invalid("The beat must last at least one project frame.") }
      for text in ids {
        guard let id = UUID(uuidString: text), let placed = placements.first(where: { $0.item.id == id }),
          case .asset(let clip) = placed.item.content, clip.retime == nil,
          placed.start <= time, (try time + duration) <= (try placed.start + placed.item.duration) else {
          throw EditError.invalid("The named footage must cover the beat's whole spoken anchor and duration. Reread the timeline and revise that beat.")
        }
        targets[id] = clip.assetID
      }
      if cmd == "apply_move" || cmd == "apply_saved_move" { command["start"] = "clip" }
      if cmd == "set_keyframe" { command["time"] = time.cmTime.seconds }
      switch MotionCommandRouter.route(command, project: host.s3Project, selection: [], playhead: time, sequencePath: host.s3SequencePath) {
      case .apply(let op, _): var trial = try Editor(host.s3Project); try trial.apply(op)
      case .error(_, let message): throw EditError.invalid(message)
      default: throw EditError.invalid("The beat needs an editable timeline command.")
      }
    }
    let action = cmd == ListicleSet.commandName
      ? "List · " + ([command["heading"] as? String].compactMap { $0 } + (command["items"] as? [String] ?? [])).joined(separator: " · ")
      : ClaudeToolCatalog.summary(command, project: host.s3Project)
    return MasterGraphicBeat(name: name, purpose: purpose, layout: layout, anchor: anchor, seconds: seconds, command: command, recipe: nil, proposal: value, time: time, targets: targets, action: action)
  }
  /// The same sample rule is used by proposal approval and its focused check. Footage needs no title asset.
  public static func sampleIndex(_ beats: [MasterGraphicBeat], named sample: String) throws -> Int {
    guard !beats.isEmpty, Set(beats.map(\.name)).count == beats.count,
      let index = beats.firstIndex(where: { $0.name == sample }) else {
      throw EditError.invalid("Beat names must be unique and sample must name one of them.")
    }
    guard beats[index].recipe != nil || beats[index].command["cmd"] as? String == "motion_graphic_from_saved" else {
      throw EditError.invalid("Choose a footage beat or My Titles graphic as the review sample.")
    }
    return index
  }

  /// Ordinary routers return item/items for motion and clip/ids for placement. Keep one adapter.
  public static func resultIDs(_ result: [String: Any]) -> [UUID] {
    let texts = (result["ids"] as? [String]) ?? (result["items"] as? [String]) ??
      (result["clip"] as? String).map { [$0] } ?? (result["item"] as? String).map { [$0] } ?? []
    return Array(Set(texts.compactMap(UUID.init(uuidString:)))).sorted { $0.uuidString < $1.uuidString }
  }

  /// A remaining approved title may connect above a storyline B-roll sample. That is an addition,
  /// not a change to the sample; every original child, picture, source and audio value remains exact.
  public static func sampleComponentMatches(_ current: TimelineItem?, approved: TimelineItem, additions: Set<UUID>) -> Bool {
    guard var current else { return false }
    let originalChildren = Set(approved.connected.map { $0.item.id })
    current.connected.removeAll { additions.contains($0.item.id) && !originalChildren.contains($0.item.id) }
    return current == approved
  }

  private static func validateFootage(_ commands: [[String: Any]], value: [String: Any], time: Time, seconds: Double,
    project: Project) throws -> [UUID: UUID] {
    let duration = try EditCommandRouter.frameTime(seconds: seconds, rate: project.settings.frameRate), end = try time + duration
    guard duration > .zero else { throw EditError.invalid("The footage beat must last at least one frame.") }
    let placements = try ReadCommandRouter.placed(Editor.current(project))
    var targets: [UUID: UUID] = [:]
    if let camera = value["camera"] as? [String] {
      var assets: Set<UUID> = []
      for text in camera {
        guard let id = UUID(uuidString: text), let p = placements.first(where: { $0.item.id == id && $0.parent == nil }),
          case .asset(let clip) = p.item.content, clip.retime == nil else {
          throw EditError.invalid("Name the original storyline camera clips for this footage beat.")
        }
        assets.insert(clip.assetID)
      }
      var cursor = time
      for p in placements where p.parent == nil && p.start < end {
        guard try p.start + p.item.duration > time else { continue }
        guard case .asset(let clip) = p.item.content, assets.contains(clip.assetID), clip.retime == nil,
          clip.components != .audioOnly, p.start <= cursor else { throw EditError.invalid("The named camera pieces must cover the whole spoken interval without a gap.") }
        targets[p.item.id] = clip.assetID
        cursor = try min(end, p.start + p.item.duration)
      }
      guard cursor == end else { throw EditError.invalid("The camera does not cover the footage beat.") }
    }
    var bound: Set<String> = targets.isEmpty ? [] : ["camera"]
    var animating = false, lifted = false
    for row in commands {
      guard let cmd = row["cmd"] as? String,
        ["place_clip", "lift_to_lane", "set_motion", "set_focus", "set_keyframe"].contains(cmd) else {
        throw EditError.invalid("Footage recipes use place_clip, lift_to_lane, set_motion, set_focus and set_keyframe.")
      }
      var q = row; q.removeValue(forKey: "bind")
      if let message = CommandKeys.refusal(q) { throw EditError.invalid(message) }
      let refs = (q["items"] as? [String]) ?? (q["clip"] as? String).map { [$0] } ?? []
      for ref in refs {
        guard ref.hasPrefix("$"), bound.contains(String(ref.dropFirst())) else { throw EditError.invalid("Footage commands target an earlier $binding or $camera, never the live selection.") }
      }
      if cmd == "place_clip" {
        guard !animating, let text = q["asset"] as? String, let id = UUID(uuidString: text),
          let asset = project.assets.first(where: { $0.id == id }), asset.kind != .audioOnly,
          let a = q["source_in_s"] as? Double, let b = q["source_out_s"] as? Double,
          let at = q["at_s"] as? Double, a.isFinite, b.isFinite, at.isFinite,
          a >= 0, b > a, b <= asset.duration.cmTime.seconds,
          at >= time.cmTime.seconds, at + b - a <= end.cmTime.seconds + 0.000001,
          ["connect", "overwrite"].contains(q["mode"] as? String ?? ""), q["video_only"] as? Bool == true,
          q["mode"] as? String == "connect" ? (q["lane"] as? Int ?? 0) > 0 : q["lane"] == nil,
          row["bind"] is String else {
          throw EditError.invalid("B-roll needs an imported picture asset, source in/out, beat-contained at_s, connect lane or overwrite, video_only:true and bind. Use normal speed.")
        }
        if q["mode"] as? String == "overwrite", targets.isEmpty || !lifted {
          throw EditError.invalid("Lift the speaker first, then overwrite B-roll into the gap so the dialogue stays in time.")
        }
        if let lane = q["lane"] as? Int, let cameraLane = commands.first(where: { $0["cmd"] as? String == "lift_to_lane" })?["lane"] as? Int,
          q["mode"] as? String == "connect", lane >= cameraLane {
          throw EditError.invalid("The speaker's lane must be above the B-roll.")
        }
      } else {
        guard !refs.isEmpty else { throw EditError.invalid("Name the footage binding for each picture change.") }
        if cmd == "lift_to_lane" {
          guard !animating, q["clip"] as? String == "$camera", (q["lane"] as? Int ?? 0) > 0 else {
            throw EditError.invalid("Lift $camera to an explicit lane above the B-roll; never duplicate the speaker.")
          }
          lifted = true
        } else {
          animating = true
          if cmd == "set_keyframe" {
            guard let t = q["time"] as? Double, t.isFinite, t >= time.cmTime.seconds,
              t <= end.cmTime.seconds, let v = q["value"] as? Double, v.isFinite,
              let path = q["path"] as? String, (try? MotionPath.paths(forDisplay: path)) != nil else {
              throw EditError.invalid("Every footage key needs an explicit path, value and timeline time inside the spoken beat.")
            }
          }
        }
      }
      if let name = row["bind"] as? String {
        guard !name.isEmpty, !name.hasPrefix("$"), !bound.contains(name), ["place_clip", "lift_to_lane"].contains(cmd) else {
          throw EditError.invalid("Each placement binding must have a unique local name.")
        }
        bound.insert(name)
      }
    }
    return targets
  }

  /// Only orchestration: every mutation goes through the ordinary command door supplied by the panel.
  /// Tests may supply P1's missing placement commands in their own target, never in the app.
  public func executeFootage(project: @MainActor () -> Project,
    command: @MainActor ([String: Any]) async throws -> [String: Any],
    changed: @MainActor ([UUID], [Time]) -> Void) async throws {
    guard let recipe else { throw EditError.invalid("This beat has no footage recipe.") }
    let rate = project().settings.frameRate
    let end = try time + EditCommandRouter.frameTime(seconds: seconds, rate: rate)
    let last = try end - rate.frame
    var review = [time, try rate.floor(time + (end - time).scaled(by: 1, over: 2)), last]
    @MainActor func send(_ q: [String: Any]) async throws -> [String: Any] {
      try Task.checkCancellation()
      let reply = try await command(q)
      guard reply["ok"] as? Bool == true else { throw EditError.invalid(String(describing: reply["error"] ?? "Footage command failed")) }
      let result = reply["result"] as? [String: Any] ?? [:]
      for key in ["skipped_outside_time", "skipped_no_picture"] {
        if let skipped = result[key] as? [String], !skipped.isEmpty {
          throw EditError.invalid(name + ": " + (q["cmd"] as? String ?? "Footage command") + " " + key + ": " + skipped.joined(separator: ", "))
        }
      }
      return result
    }
    var bindings: [String: [UUID]] = [:]
    if !targets.isEmpty {
      let assets = Set(targets.values)
      func cameraPieces() throws -> [ReadCommandRouter.Placed] {
        try ReadCommandRouter.placed(Editor.current(project())).filter { p in
          guard p.parent == nil, case .asset(let clip) = p.item.content else { return false }
          return assets.contains(clip.assetID) && p.start < end && (try? p.start + p.item.duration).map { $0 > time } == true
        }
      }
      // Blade only at the outside boundaries; internal camera cuts and original source ranges stay intact.
      for boundary in [end, time] {
        if let p = try cameraPieces().first(where: { $0.start < boundary && (try? $0.start + $0.item.duration).map { boundary < $0 } == true }) {
          _ = try await send(["cmd": "blade", "items": [p.item.id.uuidString], "at": Timecode.format(boundary, rate: rate)])
        }
      }
      let pieces = try cameraPieces()
      var cursor = time
      for p in pieces {
        guard p.start == cursor else { throw EditError.invalid("The approved camera interval changed; revise this beat.") }
        cursor = try p.start + p.item.duration
        if p.start > time { review.append(p.start) }
      }
      guard cursor == end else { throw EditError.invalid("The isolated camera pieces do not cover the whole beat.") }
      bindings["camera"] = pieces.map(\.item.id)
    }
    func resolve(_ ref: String) throws -> [UUID] {
      guard ref.hasPrefix("$"), let ids = bindings[String(ref.dropFirst())], !ids.isEmpty else {
        throw EditError.invalid("The footage recipe lost its local clip binding: " + ref)
      }
      return ids
    }
    var keys: [String: (id: UUID, path: String, rows: [[String: Any]])] = [:]
    for row in recipe {
      var q = row; q.removeValue(forKey: "bind")
      let cmd = q["cmd"] as? String ?? ""
      if cmd == "set_keyframe" {
        let ids = try (q["items"] as? [String] ?? []).flatMap { try resolve($0) }
        let path = q["path"] as! String
        for id in Set(ids) {
          let group = id.uuidString + "/" + path
          if keys[group] == nil { keys[group] = (id, path, []) }
          keys[group]!.rows.append(q)
        }
        if let seconds = q["time"] as? Double {
          let t = try EditCommandRouter.frameTime(seconds: seconds, rate: rate)
          review.append(min(t, last))
        }
        continue
      }
      let ids: [UUID]
      if let ref = q["clip"] as? String { ids = try resolve(ref) }
      else if let refs = q["items"] as? [String] { ids = try refs.flatMap { try resolve($0) } }
      else { ids = [] }
      var resulting: [UUID] = []
      if cmd == "lift_to_lane" {
        for id in ids {
          var child = q; child["clip"] = id.uuidString
          let result = try await send(child)
          let placed = Self.resultIDs(result)
          guard placed == [id] else { throw EditError.invalid("Lift must preserve the original camera clip and its audio, once.") }
          resulting += placed
          changed(placed, review)
        }
      } else {
        if q["items"] != nil { q["items"] = ids.map(\.uuidString) }
        let result = try await send(q)
        resulting = Self.resultIDs(result)
        if cmd == "place_clip", resulting.isEmpty { throw EditError.invalid("The B-roll placement returned no editable clip.") }
        changed(Array(Set(ids + resulting)), review)
      }
      if let bind = row["bind"] as? String { bindings[bind] = resulting }
    }
    // Every camera piece receives the SAME complete curve in timeline time. The existing move-keyframe
    // command keeps keys outside a trim addressable, so neither smoothing nor timing restarts at cuts.
    // No interpolator, sampled render, duplicate, or alternate editing engine is introduced here.
    for group in keys.keys.sorted() {
      let target = keys[group]!
      guard let placement = MotionTime.placement(of: target.id, in: try Editor.current(project())) else {
        throw EditError.invalid("A footage animation target disappeared.")
      }
      let seed = placement.visibleStart
      _ = try await send(["cmd": "clear_animation", "items": [target.id.uuidString], "paths": [target.path]])
      let ordered = try target.rows.map { row -> (Time, [String: Any]) in
        (try EditCommandRouter.frameTime(seconds: row["time"] as! Double, rate: rate), row)
      }.sorted { a, b in
        // Install a key exactly at the seed last, keeping the temporary seed free for every outside key.
        if a.0 == seed { return false }; if b.0 == seed { return true }
        if a.0 < seed && b.0 < seed { return a.0 < b.0 }
        if a.0 > seed && b.0 > seed { return a.0 > b.0 }
        return a.0 < seed
      }
      guard Set(ordered.map { $0.0 }).count == ordered.count else { throw EditError.invalid("A footage path repeats a key time.") }
      for (at, row) in ordered {
        var q = row; q["items"] = [target.id.uuidString]; q["time"] = seed.cmTime.seconds
        _ = try await send(q)
        if at != seed {
          _ = try await send(["cmd": "move_keyframe", "item": target.id.uuidString, "path": target.path,
            "from": seed.cmTime.seconds, "to": at.cmTime.seconds])
        }
        changed([target.id], review)
      }
    }
    changed([], review)
  }
  public var display: String {
    "\(name) · \(anchor) · \(String(format: "%.2f", time.cmTime.seconds))s · \(seconds)s\n\(purpose) · \(layout)\n\(action)"
  }
}
