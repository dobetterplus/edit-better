import Foundation

/// WO-08 delta 3.4 (lane L5): Claude's cut/trim handle. Every edit command here is ONE existing `EditOperation` built
/// by the SAME builder the hand path calls (no new edit semantics):
/// - `blade`, `delete`, `trim … to` → `EditContext.operation(_:)` (Cmd-B / Shift-Cmd-B, Delete / Shift-Delete,
///   Option-[ / Option-]); a `to` trim then passes through `TrimFeedback.keyboard`, exactly as `Workspace.command` does.
/// - `trim … by`, `roll` → `TrimFeedback.make` (the timeline drag's release builder, which clamps like a hand drag and
///   calls `TimelineDrag.operation`).
/// - `move`, `move_connected` → `ClipTransfer.plan(duplicate: false)` (the body drag's release builder; a storyline
///   move lands on `StorylineDrop.boundary` and calls `TimelineDrag.operation`).
/// - `words` (read) → `CaptionLayout.heardWords`.
/// - `insert_gap` (INSGAP) → `EditContext.operation(.insertGap)` (Option-W: a `GapDefaults` gap at the time, ONE step).
/// - `set_speed`, `hold`, `reset_speed`, `set_preserve_pitch` (WO10-P2) → `RetimeCommands` (the builder Clip ▸ Retime, the
///   keys and the bar's ▾ menu use): `set_speed` 200 = Fast 2×, 100 = Normal (100%) ⇧N; `hold` = ⇧H at that time.
/// Times are seconds of the CURRENT sequence (inside an open compound, the compound's own timeline, like the
/// playhead), floored to the frame EXACTLY as the hand floors a time (`FrameRate.floor`; see `frameTime`). Every
/// refusal is a typed error and changes nothing.
@MainActor public enum EditCommandRouter: StepThreeRouter {
  public static let names: Set<String> = ["blade", "delete", "trim", "roll", "move", "move_connected", "words", "insert_gap",
    "set_speed", "hold", "reset_speed", "set_preserve_pitch",
    "place_clip", "lift_to_lane", "duplicate", "copy", "cut", "paste", "set_clip_enabled", "detach_audio",
    "set_audio_track", "assign_role", "compound", "break_apart", "enter_compound", "leave_compound",
    "move_selection", "hold_length"]
  /// `words` replies at most this many words (then `truncated: true`; ask for a narrower range).
  public static let wordLimit = 2000

  public static func route(_ q: [String: Any], ctx: StepThreeContext) -> StepThreeRoute {
    do {
      switch q["cmd"] as? String ?? "" {
      case "place_clip": return try placeClip(q, ctx)
      case "lift_to_lane": return try liftToLane(q, ctx)
      case "duplicate", "move_selection": return try transfer(q, ctx)
      case "set_clip_enabled", "detach_audio", "set_audio_track", "assign_role",
           "compound", "break_apart", "enter_compound", "leave_compound", "hold_length":
        return try clipCommand(q, ctx)
      case "copy", "cut", "paste":
        return .error(code: "not_batchable", message: "Clipboard commands run on their own, outside a batch. Nothing was changed.")
      case "blade": return try blade(q, ctx)
      case "delete": return try delete(q, ctx)
      case "trim": return try trim(q, ctx)
      case "roll": return try roll(q, ctx)
      case "move": return try move(q, ctx)
      case "move_connected": return try moveConnected(q, ctx)
      case "words": return .reply(try words(q, ctx))
      case "insert_gap": return try insertGap(q, ctx)
      case "set_speed": return try setSpeed(q, ctx)
      case "hold": return try hold(q, ctx)
      case "reset_speed": return try resetSpeed(q, ctx)
      case "set_preserve_pitch": return try setPreservePitch(q, ctx)
      default: return .error(code: "bad_request", message: "Unknown edit command")
      }
    } catch let e as ColorCommandError { return .error(code: e.code, message: e.message) }
    catch { return .error(code: "edit_refused", message: String(describing: error) + " Nothing was changed.") }
  }
  public static func state(_ ctx: StepThreeContext) -> [String: Any] { [:] }

  // MARK: shared

  struct Here {
    var project: Project, sequence: Sequence, layout: TimelineLayout, rate: FrameRate, duration: Time
    var where_: String
  }
  static func here(_ ctx: StepThreeContext) throws -> Here {
    let p = ctx.project
    let seq = try Editor.current(p)
    let layout = try TimelineLayout.make(p, zoom: 1, size: .zero)
    var end = try seq.duration
    for c in layout.clips { end = max(end, try c.start + c.duration) }
    return Here(project: p, sequence: seq, layout: layout, rate: p.settings.frameRate, duration: end,
      where_: p.timelineHistory.last.map { "compound " + $0.uuidString } ?? "root")
  }
  static func seconds(_ t: Time) -> Double { Double(t.value) / Double(t.timescale) }
  /// The exact frame label (HH:MM:SS:FF / ;FF) of the frame holding `t`: passing it back is exact (like `timeline`'s `_tc`).
  static func tc(_ t: Time, _ rate: FrameRate) -> String { Timecode.format((try? rate.floor(t)) ?? t, rate: rate) }
  static func uuid(_ v: Any?, _ key: String) throws -> UUID {
    guard let s = v as? String, let id = UUID(uuidString: s) else { throw ColorCommandError("bad_request", "\(key) must be a clip id") }
    return id
  }
  static func uuids(_ v: Any?, _ key: String) throws -> [UUID] {
    guard let list = v as? [String], !list.isEmpty else { throw ColorCommandError("bad_request", "\(key) must be a non-empty list of clip ids") }
    return try list.map { try uuid($0, key) }
  }
  static func number(_ v: Any?) -> Double? {
    guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
    return n.doubleValue
  }
  /// floor(s × k), exact (no rounded Double product): s = ±m × 2^−shift with m < 2^53, so m × k < 2^84 fits Int128 and
  /// an arithmetic right shift floors toward −∞. |s| ≤ ReadCommandRouter.maxSeconds (2^20) keeps shift ≥ 32.
  static func floorTimes(_ s: Double, _ k: Int32) -> Int64 {
    if s == 0 { return 0 }
    if abs(s) < 0x1p-60 { return s > 0 ? 0 : -1 }   // |s × k| < 2^-29
    let shift = 52 - Int(s.exponent)
    let p = Int128(s.significandBitPattern | (1 << 52)) * Int128(k)
    return Int64((s < 0 ? -p : p) >> shift)
  }
  /// Seconds (a Double, + or −) → the frame of `rate` that holds it, floored EXACTLY by the hand's own floor
  /// (`FrameRate.floor`, the call the playhead and every drag make): y = floor(s × num) is exact and frame boundaries
  /// (k × den / num) are whole multiples of 1/num, so `rate.floor(y / num)` = floor(s × num / den), the frame of the
  /// Double's exact value. No slack: 1.0009999833166667 s at 29.97 is frame 29 (frame 30 starts at 1.001 s).
  /// Round trip: a Double that IS a frame time as the reads print it (`seconds(rate.time(n))`, the nearest Double,
  /// below the exact time about half the time at 29.97) means that frame exactly, so a time read back from
  /// `timeline` / `words` / a reply lands on its own frame; any other Double floors as above. (`_tc` labels are exact too.)
  public static func frameTime(seconds s: Double, rate: FrameRate) throws -> Time {
    guard s.isFinite, abs(s) <= ReadCommandRouter.maxSeconds else { throw ColorCommandError("out_of_bounds", "Time is out of range. Nothing was changed.") }
    let floored = try rate.floor(try Time(floorTimes(s, rate.numerator), rate.numerator))
    let next = try floored + rate.frame
    return seconds(next) == s ? next : floored
  }
  /// A time on the CURRENT sequence: seconds (frame-floored), "playhead", or HH:MM:SS:FF. Must lie in 0…end.
  static func time(_ v: Any?, _ key: String, _ h: Here, playhead: Time, clampToEnd: Bool = false) throws -> Time {
    let t: Time
    if v as? String == "playhead" { t = try h.rate.floor(playhead) }
    else if let s = number(v) {
      guard s >= 0 else { throw ColorCommandError("out_of_bounds", "\(key) must be 0 or later (seconds on this timeline). Nothing was changed.") }
      t = try frameTime(seconds: s, rate: h.rate)
    } else if v is String {
      t = try h.rate.floor(try ColorCommandRouter.time(v, playhead: playhead, rate: h.rate))
    } else { throw ColorCommandError("bad_request", "\(key) must be seconds, \"playhead\" or HH:MM:SS:FF") }
    if clampToEnd { return min(t, h.duration) }
    guard t <= h.duration else {
      throw ColorCommandError("out_of_bounds", "\(key) \(seconds(t)) s is past the end of this timeline (\(seconds(h.duration)) s, \(h.where_)). Nothing was changed.")
    }
    return t
  }
  /// Every item id anywhere in the project (all sequences, compounds, connected storylines).
  static func everywhere(_ s: Sequence, into out: inout Set<UUID>) {
    for item in s.items {
      out.insert(item.id)
      if case .compound(let c) = item.content { everywhere(c, into: &out) }
      if case .storyline(let c) = item.content { everywhere(c, into: &out) }
      for c in item.connected { everywhere(Sequence(items: [c.item]), into: &out) }
    }
  }
  /// The clip as the timeline shows it in the CURRENT sequence; typed errors for an unknown id or another sequence.
  static func clip(_ id: UUID, _ h: Here) throws -> TimelineClipRect {
    if let c = h.layout.clips.first(where: { $0.id == id }) { return c }
    var all = Set<UUID>(); everywhere(h.project.root, into: &all)
    if all.contains(id) {
      throw ColorCommandError("not_in_sequence", "\(id.uuidString) isn't in the open timeline (\(h.where_)); open its sequence first. Nothing was changed.")
    }
    throw ColorCommandError("unknown_item", "No clip \(id.uuidString) in this project. Nothing was changed.")
  }
  /// The same plan applied to a throwaway Editor: an operation the Editor refuses becomes a typed error before it
  /// reaches the door, and the reply can say whether anything changes (a no-op commits nothing and adds no step).
  static func trial(_ op: EditOperation, _ h: Here) throws -> Bool {
    var e = try Editor(h.project)
    do { try e.apply(op) } catch { throw ColorCommandError("edit_refused", "\(error) Nothing was changed.") }
    return e.project != h.project
  }
  static func apply(_ op: EditOperation, _ h: Here, _ reply: [String: Any]) throws -> StepThreeRoute {
    var r = reply; r["changed"] = try trial(op, h); r["sequence"] = h.where_
    return .apply(op, reply: r)
  }

  // MARK: commands

  /// `blade {at, items?, all?}` = Cmd-B (selected items, or the storyline under the time) / Shift-Cmd-B (`all`).
  static func blade(_ q: [String: Any], _ ctx: StepThreeContext) throws -> StepThreeRoute {
    let h = try here(ctx)
    let at = try time(q["at"] ?? "playhead", "at", h, playhead: ctx.playhead)
    let all = q["all"] as? Bool ?? false
    if q["all"] != nil, !(q["all"] is Bool) { throw ColorCommandError("bad_request", "all must be true or false") }
    var items: [UUID] = []
    if q["items"] != nil {
      guard !all else { throw ColorCommandError("bad_request", "Use items OR all, not both. Nothing was changed.") }
      items = try uuids(q["items"], "items")
      for id in items { _ = try clip(id, h) }
    }
    let context = EditContext(project: h.project, selection: Set(items), playhead: at)
    guard let op = try context.operation(all ? .bladeAll : .blade) else { throw ColorCommandError("internal_error", "no blade operation") }
    return try apply(op, h, ["at": seconds(at), "at_tc": Timecode.format(at, rate: h.rate), "all": all])
  }

  /// `delete {items, leave_gap?}` = Delete (ripple) / Shift-Delete (`leave_gap`: a gap keeps the time).
  static func delete(_ q: [String: Any], _ ctx: StepThreeContext) throws -> StepThreeRoute {
    let h = try here(ctx)
    let items = try uuids(q["items"], "items")
    for id in items { _ = try clip(id, h) }
    if q["leave_gap"] != nil, !(q["leave_gap"] is Bool) { throw ColorCommandError("bad_request", "leave_gap must be true or false") }
    let gap = q["leave_gap"] as? Bool ?? false
    guard let op = try EditContext(project: h.project, selection: Set(items), playhead: ctx.playhead).operation(gap ? .deleteGap : .delete) else {
      throw ColorCommandError("internal_error", "no delete operation")
    }
    return try apply(op, h, ["removed": items.count, "ripple": !gap])
  }

  /// `insert_gap {at?}` = Option-W (Edit > Insert Generator > Gap) at that time (default the playhead): a gap of
  /// `GapDefaults.duration` is inserted, a clip under the time is cut there, everything after ripples right. ONE step.
  static func insertGap(_ q: [String: Any], _ ctx: StepThreeContext) throws -> StepThreeRoute {
    let h = try here(ctx)
    let at = try time(q["at"] ?? "playhead", "at", h, playhead: ctx.playhead)
    guard let op = try EditContext(project: h.project, selection: [], playhead: at).operation(.insertGap) else {
      throw ColorCommandError("internal_error", "no insert gap operation")
    }
    let gap = try GapDefaults.duration(rate: h.rate)
    return try apply(op, h, ["at": seconds(at), "at_tc": Timecode.format(at, rate: h.rate), "gap_seconds": seconds(gap)])
  }

  /// `trim {item, edge, to? | by?}`: `to` = Option-[ / Option-] at that time; `by` = dragging that edge by the amount.
  static func trim(_ q: [String: Any], _ ctx: StepThreeContext) throws -> StepThreeRoute {
    let h = try here(ctx)
    let id = try uuid(q["item"], "item")
    let c = try clip(id, h)
    guard let edge = q["edge"] as? String, ["start", "end"].contains(edge) else { throw ColorCommandError("bad_request", "edge must be \"start\" or \"end\"") }
    guard (q["to"] == nil) != (q["by"] == nil) else { throw ColorCommandError("bad_request", "Give exactly one of to (a time) or by (seconds, + or −). Nothing was changed.") }
    // Generated titles use the shared hand/Claude length-edit door.
    if let assetID = c.assetID, h.project.assets.first(where: { $0.id == assetID })?.generated != nil {
      throw ColorCommandError("edit_refused", "Use motion_graphic_retime with item, seconds and optional edge (left or right) to change this title's length. Nothing was changed.")
    }
    let left = edge == "start"
    let feedback: TrimFeedback?
    let op: EditOperation
    if q["to"] != nil {
      let to = try time(q["to"], "to", h, playhead: ctx.playhead)
      guard let raw = try EditContext(project: h.project, selection: [id], playhead: to).operation(left ? .trimStartToPlayhead : .trimEndToPlayhead) else {
        throw ColorCommandError("internal_error", "no trim operation")
      }
      feedback = try TrimFeedback.keyboard(project: h.project, operation: raw)
      op = feedback?.operation ?? raw
    } else {
      guard let by = number(q["by"]) else { throw ColorCommandError("bad_request", "by must be seconds (+ or −)") }
      let at = try (left ? c.start : c.start + c.duration) + frameTime(seconds: by, rate: h.rate)
      let fb = try TrimFeedback.make(project: h.project, id: id, hit: left ? .leftEdge(id) : .rightEdge(id), target: at)
      feedback = fb; op = fb.operation
    }
    var reply: [String: Any] = ["item": id.uuidString, "edge": edge]
    if let feedback { reply["edge_at"] = seconds(feedback.target); reply["moved_by"] = seconds(feedback.delta); reply["limited"] = feedback.limited }
    return try apply(op, h, reply)
  }

  /// `roll {left_item, by}` = dragging the edit point after `left_item` with the Trim tool (both sides move).
  static func roll(_ q: [String: Any], _ ctx: StepThreeContext) throws -> StepThreeRoute {
    let h = try here(ctx)
    let id = try uuid(q["left_item"], "left_item")
    let c = try clip(id, h)
    guard let by = number(q["by"]) else { throw ColorCommandError("bad_request", "by must be seconds (+ or −)") }
    guard let e = h.layout.edits.first(where: { $0.left == id }) else {
      throw ColorCommandError("out_of_bounds", "\(id.uuidString) has no clip after it on the storyline to roll against. Nothing was changed.")
    }
    let at = try c.start + c.duration + frameTime(seconds: by, rate: h.rate)
    let fb = try TrimFeedback.make(project: h.project, id: id, hit: .editPoint(e.left, e.right), target: at)
    return try apply(fb.operation, h, ["left_item": id.uuidString, "right_item": e.right.uuidString, "edit_at": seconds(fb.target), "moved_by": seconds(fb.delta), "limited": fb.limited])
  }

  /// `move {item, to}` = dragging a storyline clip's body to that time (it lands on the nearest storyline cut).
  static func move(_ q: [String: Any], _ ctx: StepThreeContext) throws -> StepThreeRoute {
    let h = try here(ctx)
    let id = try uuid(q["item"], "item")
    let c = try clip(id, h)
    guard c.parentID == nil, c.lane == 0 else { throw ColorCommandError("bad_request", "\(id.uuidString) is a connected clip; use move_connected. Nothing was changed.") }
    let to = try time(q["to"], "to", h, playhead: ctx.playhead)
    let plan = try ClipTransfer.plan(project: h.project, clicked: id, selection: [id], at: to, lane: 0, tool: .select, duplicate: false)
    return try apply(plan.operation, h, ["item": id.uuidString, "to": seconds(to), "lands_at": seconds(try StorylineDrop.boundary(to, in: h.sequence))])
  }

  /// `move_connected {item, at, lane}` = dragging a connected clip to that time and lane (lane ≠ 0; audio stays below).
  static func moveConnected(_ q: [String: Any], _ ctx: StepThreeContext) throws -> StepThreeRoute {
    let h = try here(ctx)
    let id = try uuid(q["item"], "item")
    let c = try clip(id, h)
    guard c.parentID != nil else { throw ColorCommandError("bad_request", "\(id.uuidString) is on the storyline; use move. Nothing was changed.") }
    let at = try time(q["at"], "at", h, playhead: ctx.playhead)
    // Bounds first, never abs(): abs(Int.min) traps (Sol L5 read HIGH 2).
    // `is Bool` is true for the JSON number 1 (NSNumber bridging), which refused lane 1; test for a real true/false instead.
    guard let laneNumber = q["lane"] as? NSNumber, CFGetTypeID(laneNumber) != CFBooleanGetTypeID(), let laneValue = q["lane"] as? Int, laneValue != 0, (-64...64).contains(laneValue) else {
      throw ColorCommandError("bad_request", "lane must be a whole number from 1 to 64 (above) or −1 to −64 (below); 0 is the storyline. Nothing was changed.")
    }
    let plan = try ClipTransfer.plan(project: h.project, clicked: id, selection: [id], at: at, lane: laneValue, tool: .select, duplicate: false)
    return try apply(plan.operation, h, ["item": id.uuidString, "at": seconds(at), "lane": laneValue])
  }

  // MARK: timeline parity — the user's existing builders

  static func flag(_ q: [String: Any], _ key: String, default fallback: Bool = false) throws -> Bool {
    guard let raw = q[key] else { return fallback }
    guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else {
      throw ColorCommandError("bad_request", "\(key) must be true or false")
    }
    return n.boolValue
  }
  static func lane(_ q: [String: Any], default fallback: Int, connected: Bool = false) throws -> Int {
    let value = try ReadCommandRouter.whole(q["lane"], -64...64, default: fallback, "lane must be a whole number from -64 to 64")
    guard !connected || value != 0 else { throw ColorCommandError("bad_request", "A connected clip needs a nonzero lane") }
    return value
  }
  /// Placement may extend the timeline, as a browser drop or Position-tool drag can.
  static func placementTime(_ raw: Any?, _ key: String, _ h: Here, default fallback: Time) throws -> Time {
    guard let raw else { return fallback }
    guard let n = number(raw), n >= 0 else { throw ColorCommandError("bad_request", "\(key) must be nonnegative seconds") }
    return try frameTime(seconds: n, rate: h.rate)
  }
  static func idsReply(_ ids: [UUID], clip: UUID? = nil) -> [String: Any] {
    var reply: [String: Any] = ["ids": ids.map(\.uuidString)]
    if let clip = clip ?? ids.first { reply["clip"] = clip.uuidString }
    return reply
  }
  static func placeClip(_ q: [String: Any], _ ctx: StepThreeContext) throws -> StepThreeRoute {
    let h = try here(ctx), id = try uuid(q["asset"], "asset")
    guard let asset = h.project.assets.first(where: { $0.id == id }) else { throw ColorCommandError("unknown_asset", "No imported asset \(id.uuidString)") }
    guard let mode = q["mode"] as? String, let command: EditorCommand = ["connect": .connect, "insert": .insert, "overwrite": .overwrite, "append": .append][mode] else {
      throw ColorCommandError("bad_request", "mode must be connect, insert, overwrite or append")
    }
    guard mode == "connect" || q["lane"] == nil else { throw ColorCommandError("bad_request", "lane applies only to connect") }
    let start = try placementTime(q["source_in_s"], "source_in_s", h, default: .zero)
    let end = try q["source_out_s"].map { try placementTime($0, "source_out_s", h, default: .zero) }
    guard (end ?? asset.duration) > start || (asset.kind == .stillImage && end == nil),
      asset.kind == .stillImage || (start < asset.duration && (end ?? asset.duration) <= asset.duration) else {
      throw ColorCommandError("out_of_bounds", "The source range must be nonempty and inside the imported media")
    }
    let at = try placementTime(q["at_s"], "at_s", h, default: ctx.playhead)
    let source = SourceRange(assetID: id, inPoint: start, outPoint: end)
    guard let built = try EditContext(project: h.project, selection: [], playhead: at, source: source).operation(command) else {
      throw ColorCommandError("edit_refused", "No placement operation for \(mode)")
    }
    let videoOnly = try flag(q, "video_only")
    func prepared(_ original: TimelineItem) throws -> TimelineItem {
      var item = original
      if videoOnly {
        guard asset.kind != .audioOnly, case .asset(var clip) = item.content else { throw ColorCommandError("bad_request", "video_only needs an asset with a picture") }
        clip.components = .videoOnly; clip.enabledAudioTracks = []; item.content = .asset(clip)
      }
      return item
    }
    let operation: EditOperation, item: TimelineItem
    switch built {
    case .append(let raw): item = try prepared(raw); operation = .append(item)
    case .insert(let raw, let t): item = try prepared(raw); operation = .insert(item, at: t)
    case .overwrite(let raw, let t): item = try prepared(raw); operation = .overwrite(item, at: t)
    case .connect(let raw, let t, let defaultLane):
      item = try prepared(raw)
      let requested = try lane(q, default: defaultLane, connected: true)
      let actual = ClipTransfer.audioOnly(item, project: h.project) ? -abs(requested) : abs(requested)
      operation = .connect(item, at: t, lane: actual)
    default: throw ColorCommandError("edit_refused", "Unexpected browser placement operation")
    }
    return try apply(operation, h, idsReply([item.id]))
  }
  /// Lift leaves time in place. Delete keeps children attached to the gap; connect carries the bare ORIGINAL once.
  /// Overwrite fills that gap without shifting the lifted dialogue (insert would shift it).
  public static func liftOperation(project: Project, clip id: UUID, lane: Int) throws -> EditOperation {
    let sequence = try Editor.current(project)
    guard lane != 0, (-64...64).contains(lane), let index = sequence.items.firstIndex(where: { $0.id == id }) else {
      throw ColorCommandError("bad_request", "Lift needs a storyline clip and a nonzero lane from -64 to 64")
    }
    var item = sequence.items[index]
    guard case .gap = item.content else {
      let at = try sequence.start(of: index)
      item.connected = []
      return .named("Lift from Storyline", .batch([.delete([id], leaveGap: true), .connect(item, at: at, lane: lane)]))
    }
    throw ColorCommandError("bad_request", "A gap cannot be lifted to a connected lane")
  }
  static func liftToLane(_ q: [String: Any], _ ctx: StepThreeContext) throws -> StepThreeRoute {
    let h = try here(ctx), id = try uuid(q["clip"], "clip")
    _ = try clip(id, h)
    return try apply(liftOperation(project: h.project, clip: id, lane: lane(q, default: 1, connected: true)), h, idsReply([id]))
  }
  static func transfer(_ q: [String: Any], _ ctx: StepThreeContext) throws -> StepThreeRoute {
    let h = try here(ctx), duplicate = q["cmd"] as? String == "duplicate"
    let ids = try duplicate ? [uuid(q["clip"], "clip")] : uuids(q["clips"], "clips")
    for id in ids { _ = try clip(id, h) }
    let chosen = Set(ids)
    guard let clicked = h.layout.clips.first(where: { chosen.contains($0.id) })?.id else { throw ColorCommandError("unknown_item", "No selected clips on this timeline") }
    let toolName = q["tool"] as? String ?? "select"
    guard ["select", "position"].contains(toolName) else { throw ColorCommandError("bad_request", "tool must be select or position") }
    let at = try placementTime(q["at_s"], "at_s", h, default: ctx.playhead)
    let plan = try ClipTransfer.plan(project: h.project, clicked: clicked, selection: chosen, at: at,
      lane: lane(q, default: 0), tool: toolName == "position" ? .position : .select, duplicate: duplicate)
    return try apply(plan.operation, h, idsReply(plan.copies.sorted { $0.uuidString < $1.uuidString }))
  }
  static func clipCommand(_ q: [String: Any], _ ctx: StepThreeContext) throws -> StepThreeRoute {
    let h = try here(ctx), command = q["cmd"] as? String ?? ""
    let ids: [UUID]
    if command == "compound" { ids = try uuids(q["clips"], "clips") }
    else if command == "leave_compound" || (command == "enter_compound" && q["clip"] == nil) { ids = [] }
    else { ids = [try uuid(q["clip"], "clip")] }
    for id in ids { _ = try clip(id, h) }
    let context = EditContext(project: h.project, selection: Set(ids), playhead: ctx.playhead)
    let operation: EditOperation
    switch command {
    case "set_clip_enabled":
      guard q["enabled"] != nil else { throw ColorCommandError("bad_request", "enabled is required") }
      let enabled = try flag(q, "enabled")
      let targets = Set(ids.filter { TimelineAccess.item($0, in: h.sequence)?.enabled != enabled })
      operation = try EditContext(project: h.project, selection: targets, playhead: ctx.playhead).operation(.toggleEnabled)!
    case "detach_audio": operation = try context.operation(.detachAudio)!
    case "set_audio_track":
      guard q["on"] != nil else { throw ColorCommandError("bad_request", "on is required") }
      let upper = h.project.assets.flatMap(\.audioTracks).map(\.index).max() ?? 0
      let index = try ReadCommandRouter.whole(q["track"], 0...max(0, upper), default: -1, "track must be an imported audio track index")
      guard let item = TimelineAccess.item(ids[0], in: h.sequence), case .asset(let c) = item.content,
        c.components != .videoOnly, let asset = h.project.assets.first(where: { $0.id == c.assetID }),
        asset.audioTracks.contains(where: { $0.index == index }) else { throw ColorCommandError("bad_request", "That clip has no attached audio track \(index)") }
      operation = try InspectorEdits.track(project: h.project, selection: Set(ids), index: index, on: flag(q, "on"))
    case "assign_role":
      guard let raw = q["role"] as? String, let role = AudioRole(rawValue: raw.lowercased()) else { throw ColorCommandError("bad_request", "role must be dialogue, music or effects") }
      let assignment = try RoleAssignment.make(project: h.project, selection: Set(ids))
      guard !assignment.ids.isEmpty else { throw ColorCommandError("edit_refused", "That clip has no media to assign an audio role") }
      // Explicitly assigning this clip's role is the command equivalent of the user's Relabel All confirmation.
      operation = assignment.operation(role, confirmed: true)!
    case "compound": operation = try context.operation(.compound)!
    case "break_apart": operation = try context.operation(.breakApart)!
    case "enter_compound": operation = ids.first.map(EditOperation.openCompound) ?? .forward
    case "leave_compound": operation = try context.operation(.back)!
    case "hold_length":
      let count = TimelineAccess.item(ids[0], in: h.sequence)?.retime?.pieces.count ?? 0
      let piece = try ReadCommandRouter.whole(q["hold"], 0...max(0, count - 1), default: -1, "hold must be the hold segment index shown by the retime state")
      let length = try placementTime(q["length_s"], "length_s", h, default: .zero)
      guard length > .zero else { throw ColorCommandError("bad_request", "length_s must be at least one frame") }
      operation = RetimeCommands.holdLength(ids[0], piece: piece, length: length)
    default: throw ColorCommandError("bad_request", "Unknown clip command \(command)")
    }
    return try apply(operation, h, idsReply(ids))
  }
  /// Some user builders create identities inside Editor.apply. Resolve those from the COMMITTED result, never a trial.
  public static func committedReply(_ q: [String: Any], reply: [String: Any], before: Project, after: Project) throws -> [String: Any] {
    let command = q["cmd"] as? String ?? ""
    guard ["compound", "break_apart", "detach_audio", "enter_compound", "leave_compound"].contains(command) else { return reply }
    let placed = try ReadCommandRouter.placed(Editor.current(after))
    let previous = Set(try ReadCommandRouter.placed(Editor.current(before)).map { $0.item.id })
    var result = reply
    let ids: [UUID]
    switch command {
    case "compound": ids = placed.filter { p in
      guard !previous.contains(p.item.id) else { return false }
      if case .compound = p.item.content { return true }; return false
    }.map { $0.item.id }
    case "detach_audio":
      ids = placed.filter { !previous.contains($0.item.id) && ClipTransfer.audioOnly($0.item, project: after) }.map { $0.item.id }
      result["audio_clip"] = ids.first?.uuidString
    case "enter_compound", "leave_compound": ids = placed.map { $0.item.id }
    default: ids = placed.filter { !previous.contains($0.item.id) }.map { $0.item.id }
    }
    result["ids"] = ids.map(\.uuidString)
    if let id = ids.first { result["clip"] = id.uuidString } else { result.removeValue(forKey: "clip") }
    return result
  }

  // MARK: retime (WO10-P2)

  /// The listed clips, each in the open timeline and retimable (P1's rule), else a typed refusal that changes nothing.
  static func retimeItems(_ q: [String: Any], _ key: String, _ h: Here) throws -> [UUID] {
    let ids = key == "item" ? [try uuid(q[key], key)] : try uuids(q[key], key)
    for id in ids {
      _ = try clip(id, h)
      guard let item = TimelineAccess.item(id, in: h.sequence), RetimeCommands.retimable(item, in: h.project) else {
        throw ColorCommandError("retime_unsupported", "\(id.uuidString): " + RetimeCommands.refusal)
      }
    }
    return ids
  }
  /// `set_speed {items, percent}`: percent 2…2000 (100 = normal, 200 = Fast 2×, 50 = Slow 50%), to 0.1 %. Holds keep their length.
  static func setSpeed(_ q: [String: Any], _ ctx: StepThreeContext) throws -> StepThreeRoute {
    let h = try here(ctx)
    let items = try retimeItems(q, "items", h)
    guard var percent = number(q["percent"]) else { throw ColorCommandError("bad_request", "percent must be a number from 2 to 2000 (100 = normal speed). Nothing was changed.") }
    if RetimeCommands.fault("RC_PERCENT_FRACTION") { percent *= 100 }   // FAIL-FIRST (RC-C6): percent read as a fraction
    guard let rate = try? RetimeRate(percent: percent) else {
      throw ColorCommandError("out_of_bounds", "percent \(percent) is outside 2…2000 (100 = normal speed, 50 = half, 200 = double). Nothing was changed.")
    }
    return try apply(RetimeCommands.speed(Set(items), rate), h, ["items": items.map(\.uuidString), "percent": rate.percent, "label": RetimeCommands.label(rate)])
  }
  /// `hold {item, at?}` = ⇧H at that time (default the playhead): a 60-frame Hold of the frame there, later clips ripple.
  static func hold(_ q: [String: Any], _ ctx: StepThreeContext) throws -> StepThreeRoute {
    let h = try here(ctx)
    let id = try retimeItems(q, "item", h)[0]
    let at = try time(q["at"] ?? "playhead", "at", h, playhead: ctx.playhead)
    return try apply(RetimeCommands.hold(id, at: at), h, ["item": id.uuidString, "at": seconds(at), "at_tc": Timecode.format(at, rate: h.rate), "hold_frames": 60])
  }
  /// `reset_speed {items}` = Reset Speed ⌥⌘R: back to 100 %, Holds removed.
  static func resetSpeed(_ q: [String: Any], _ ctx: StepThreeContext) throws -> StepThreeRoute {
    let h = try here(ctx)
    let items = try retimeItems(q, "items", h)
    return try apply(RetimeCommands.reset(Set(items)), h, ["items": items.map(\.uuidString)])
  }
  /// `set_preserve_pitch {items, on}` = Clip ▸ Retime ▸ Preserve Pitch for those clips.
  static func setPreservePitch(_ q: [String: Any], _ ctx: StepThreeContext) throws -> StepThreeRoute {
    let h = try here(ctx)
    let items = try retimeItems(q, "items", h)
    guard let on = q["on"] as? Bool else { throw ColorCommandError("bad_request", "on must be true or false. Nothing was changed.") }
    return try apply(RetimeCommands.preservePitch(Set(items), on), h, ["items": items.map(\.uuidString), "on": on])
  }

  /// `words {range?, items?}`: the heard words of the open timeline (timeline times) and the gaps between them.
  public static func words(_ q: [String: Any], _ ctx: StepThreeContext) throws -> [String: Any] {
    let h = try here(ctx)
    var range: ClosedRange<Time>?
    if let r = q["range"] {
      guard let pair = r as? [Any], pair.count == 2 else { throw ColorCommandError("bad_request", "range must be [start, end] in seconds") }
      // A read: the end clamps to the timeline's end ("the first 30 seconds" of a shorter timeline); the start may not pass it.
      let a = try time(pair[0], "range start", h, playhead: ctx.playhead), b = try time(pair[1], "range end", h, playhead: ctx.playhead, clampToEnd: true)
      guard a <= b else { throw ColorCommandError("out_of_bounds", "range start is after its end. Nothing was read.") }
      range = a...b
    }
    var filter: Set<UUID>?
    if q["items"] != nil { let ids = try uuids(q["items"], "items"); for id in ids { _ = try clip(id, h) }; filter = Set(ids) }
    let all = CaptionLayout.heardWords(project: h.project, sequencePath: h.project.timelineHistory, items: filter)
    guard !all.isEmpty else { throw ColorCommandError("not_transcribed", "No heard clip here has a transcript yet; transcribe first.") }
    var heard = all
    if let range { heard = heard.filter { $0.end > range.lowerBound && $0.start <= range.upperBound } }
    let truncated = heard.count > wordLimit
    heard = Array(heard.prefix(wordLimit))
    let rows: [[String: Any]] = heard.map { w in
      ["text": w.word.text, "start": seconds(w.start), "end": seconds(w.end), "start_tc": tc(w.start, h.rate), "end_tc": tc(w.end, h.rate),
       "item": w.itemID.uuidString, "word_id": w.word.id]
    }
    var gaps: [[String: Any]] = []
    for i in heard.indices.dropLast() {
      let a = heard[i].end, b = heard[i + 1].start
      if b > a { gaps.append(["after": i, "start": seconds(a), "end": seconds(b), "start_tc": tc(a, h.rate), "end_tc": tc(b, h.rate), "length": seconds(try b - a)]) }
    }
    return ["words": rows, "gaps": gaps, "count": rows.count, "truncated": truncated, "sequence": h.where_]
  }
}
