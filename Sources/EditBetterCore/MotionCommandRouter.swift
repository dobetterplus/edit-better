import CoreFoundation
import CoreGraphics
import Foundation

// WO-05 hook M7, filled by LANE 3 (Night A: MC-01 to MC-03, every command except PiP and split).
// The WO-04 dispatcher (`WorkspaceCommands.execute`) forwards every name in `names` here, applies
// `.apply(op, reply)` through `CommandHost.commandApply` (one undo step) and returns the reply. One
// route = at most one EditOperation = one undo step; every reply carries `units`.
//
// PARITY rule (MC-C1): every edit is built by the SAME `MotionEdits` builder the hand control calls
// (inspector field → `set`, diamond → `toggleKeyframe`, Moves popup → `move`, focus click → `focus`,
// My Moves → `apply(SavedMove)`, Clear Moves → `clearMoves`, section reset → `reset`), with the same
// arguments, so the command and the hand path give byte-identical projects and one undo step each.
//
// The file also holds `MotionViewerGeometry` (VC-01): the overlay's view ↔ canvas ↔ picture math lives
// in Core so ebcheck (which links only EditBetterCore) can prove it; `TransformOverlay` calls it.

public enum MotionRoute {
  case apply(EditOperation, reply: [String: Any])
  case reply([String: Any])
  case error(code: String, message: String)
}

public enum MotionCommandRouter {
  /// MC-02 command names (Night B adds behaviour for `picture_in_picture` and `split_layout`).
  public static let names: Set<String> = [
    "motion_state", "set_motion", "set_keyframe", "remove_keyframe", "move_keyframe", "clear_animation",
    "apply_move", "set_move", "set_focus", "moves_list", "save_move", "apply_saved_move", "rename_move", "delete_move",
    "evaluate", "picture_in_picture", "split_layout", "move_row",
  ]

  /// D-17: what `amount` means, in every reply (inside `units`).
  public static let amountMeaning =
    "amount is a percent: punch_in = a multiplier over the base scale (116 = ×1.16); push_in and snap_zoom = the zoom added to the clip's starting scale (10 = ×1.10, 30 = ×1.30); pan = the total travel as a percent of the canvas width (left/right) or height (up/down), half on each side of where the clip starts; blur_punch_in = the scale it lands on (202 = ×2.02)"
  /// MC-01: the UI units at the boundary, echoed in every reply. The router never guesses a unit.
  public static let units: [String: String] = {
    var u: [String: String] = [:]
    for path in MotionPath.allCases { u[path.rawValue] = path.unit.rawValue }
    u["scale.all"] = MotionUnit.percent.rawValue
    u["scale"] = MotionUnit.percent.rawValue
    u["focus"] = "% of the picture (u from the left edge, v from the top edge)"
    u["time"] = "s (timeline, current sequence) or HH:MM:SS:FF; writes snap to the nearest project frame"
    u["content_time"] = "s (the clip's own content time; keys stick to it)"
    u["slope"] = "the path's unit per second; null = automatic"
    u["duration"] = "s, or \"clip\" for the whole clip"
    u["amount"] = amountMeaning
    return u
  }()

  // MARK: - Routing

  struct Refusal: Error { let code: String, message: String }
  static func refuse(_ code: String, _ message: String) -> Refusal { Refusal(code: code, message: message) }

  public static func route(_ request: [String: Any], project: Project, selection: Set<UUID>, playhead: Time, sequencePath: [UUID]) -> MotionRoute {
    do {
      guard let cmd = request["cmd"] as? String, names.contains(cmd) else {
        throw refuse("bad_request", "Not a motion command: \(request["cmd"] ?? "missing cmd")")
      }
      if let message = CommandKeys.refusal(request, accepted: CommandKeys.motion[cmd]!) { throw refuse("bad_request", message) }
      guard sequencePath == project.timelineHistory else {
        throw refuse("busy", "The open sequence changed while the command was on its way; send it again")
      }
      let context = try Context(request: request, project: project, selection: selection, playhead: playhead)
      return try context.run(cmd)
    } catch let r as Refusal {
      return .error(code: r.code, message: r.message)
    } catch let e as MotionEditError {
      return .error(code: e.code, message: e.description)
    } catch let e as SavedMoveStoreError {
      return storeError(e)
    } catch let e as ColorCommandError {
      return .error(code: e.code, message: e.message)
    } catch {
      return .error(code: "invalid", message: String(describing: error))
    }
  }

  /// Commands that change the app-wide saved-moves library (not undoable).
  public static let libraryCommands: Set<String> = ["save_move", "rename_move", "delete_move"]
  /// Commands that only read (they answer a reply, never an edit).
  public static let readCommands: Set<String> = ["motion_state", "moves_list", "evaluate"]
  static func libraryInBatchMessage(_ name: String) -> String {
    "\(name) changes your saved-moves library, which can't be undone, so it can't go inside a batch; send it on its own. Nothing was changed."
  }

  /// WO05-L3-I1-01: the ONLY door for a `batch` child (WorkspaceCommands' batch planner calls this, never
  /// `route`). Decided by the command NAME before any routing or store call, so a child that copies the
  /// socket envelope (`v`, `id`) still can't change the library: library changes and reads are refused
  /// with nothing touched; every edit command routes exactly as on its own.
  public static func routeBatchChild(_ child: [String: Any], project: Project, selection: Set<UUID>, playhead: Time, sequencePath: [UUID]) -> MotionRoute {
    guard let cmd = child["cmd"] as? String else { return .error(code: "bad_request", message: "A batch child needs a cmd") }
    if libraryCommands.contains(cmd) { return .error(code: "bad_request", message: libraryInBatchMessage(cmd)) }
    if readCommands.contains(cmd) { return .error(code: "bad_request", message: "Only edit commands can be batched: \(cmd) only reads; send it on its own") }
    return route(child, project: project, selection: selection, playhead: playhead, sequencePath: sequencePath)
  }

  /// The inspector field's operations for one display param (MM-06 per path: static on items without a
  /// track, a key at the playhead on keyed items under it), WITHOUT `MotionEdits.set`'s trial apply, so
  /// several params can be combined and validated once (`set_motion`, WO05-L3-I1-02). Same refusals as
  /// `MotionEdits.set` before its trial (bad path, non-finite, no picture, param_is_animated in static
  /// mode, playhead outside every keyed target); ebcheck pins it to `MotionEdits.set`'s own operations.
  public static func fieldOperations(_ name: String, _ displayValue: Double, items: Set<UUID>, project: Project, playhead: Time, mode: MotionSetMode = .auto) throws -> [EditOperation] {
    guard name != "position" else { throw MotionEditError.badPath(name) }
    let paths = try MotionPath.paths(forDisplay: name)
    guard displayValue.isFinite else { throw MotionEditError.outOfBounds("\(name == "scale.all" ? "Scale" : paths[0].title) must be a finite number") }
    let plan = try MotionEdits.classify(items, paths: paths, project: project, playhead: playhead)
    guard !plan.picture.isEmpty else { throw MotionEditError.notVideo("Select a video, still or compound clip") }
    if mode == .static, !plan.keyed.isEmpty { throw MotionEditError.paramIsAnimated(name) }
    let seq = try Editor.current(project)
    var ops: [EditOperation] = []
    for path in paths {
      let writable = plan.picture.filter { id in
        guard let item = MotionModel.find(id, in: seq), MotionModel.track(path, in: item) != nil else { return true }
        return MotionTime.contentTime(of: id, at: playhead, in: seq) != nil
      }
      if !writable.isEmpty { ops.append(.setMotionValue(Set(writable), path: path, value: path.toStored(displayValue), at: playhead)) }
    }
    guard !ops.isEmpty else { throw MotionEditError.playheadOutsideItem }
    return ops
  }

  /// Saved-move store refusals are shown as their plain message, nothing changed (never an empty list).
  static func storeError(_ e: SavedMoveStoreError) -> MotionRoute {
    switch e {
    case .noSuchMove: return .error(code: "no_such_move", message: e.description)
    case .duplicateName: return .error(code: "duplicate_name", message: e.description)
    default: return .error(code: "moves_unavailable", message: e.description)
    }
  }

  /// The `motion` block of WO-04's `state` reply, per item (the same block `motion_state` returns).
  public static func state(_ item: TimelineItem, project: Project, at: Time) -> [String: Any] {
    guard let seq = try? Editor.current(project) else { return [:] }
    return itemState(item, project: project, seq: seq, at: at)
  }

  // MARK: - motion_state / state block

  static func seconds(_ t: Time) -> Double { MotionTime.seconds(t) }
  static func timeInfo(_ t: Time, rate: FrameRate) -> [String: Any] {
    ["seconds": seconds(t), "timecode": Timecode.format(t, rate: rate)]
  }
  static func kind(_ item: TimelineItem, assets: MotionModel.AssetLookup) -> String {
    switch item.content {
    case .title: return "title"
    case .gap: return "gap"
    case .storyline: return "storyline"
    case .compound: return "compound"
    case .asset(let clip):
      guard let asset = assets[clip.assetID] else { return "missing" }
      if clip.components == .audioOnly || asset.kind == .audioOnly { return "audio" }
      return asset.kind == .stillImage ? "still" : "video"
    }
  }
  static func displayValues(_ t: Transform) -> [String: Double] {
    var out: [String: Double] = [:]
    for path in MotionPath.allCases { out[path.rawValue] = path.toDisplay(path.get(t)) }
    return out
  }
  static func focusValue(_ f: FocusPoint?) -> Any {
    guard let f else { return NSNull() }
    return [MotionViewerGeometry.focusDisplay(f.u), MotionViewerGeometry.focusDisplay(f.v)]
  }
  static func slopeValue(_ path: MotionPath, _ stored: Double?) -> Any { stored.map { path.toDisplay($0) as Any } ?? NSNull() }

  static func itemState(_ item: TimelineItem, project: Project, seq: Sequence, at: Time) -> [String: Any] {
    let assets = MotionModel.lookup(project.assets), rate = project.settings.frameRate
    var out: [String: Any] = ["id": item.id.uuidString, "name": item.name, "kind": kind(item, assets: assets)]
    let picture = MotionModel.isPicture(item, assets: assets)
    out["picture"] = picture
    guard let p = MotionTime.placement(of: item.id, in: seq) else {
      out["in_current_sequence"] = false
      return out
    }
    out["visible"] = ["start": seconds(p.visibleStart), "end": seconds(p.visibleEnd), "content_start": seconds(p.visibleContentStart),
      "start_timecode": Timecode.format(p.visibleStart, rate: rate)]
    guard picture else { return out }
    let fitted = MotionModel.fittedPicture(item, in: project)
    out["canvas"] = [project.settings.width, project.settings.height]
    out["fitted_picture"] = [Double(fitted.width), Double(fitted.height)]
    let warnings = MoveRows.resolved(item, project: project).notes
    out["moves"] = item.moves.map { row -> [String: Any] in
      var value: [String: Any] = ["id": row.id.uuidString, "name": row.name, "kind": row.kind,
        "enabled": row.enabled, "offset": seconds(row.offset), "warning": warnings[row.id] as Any? ?? NSNull()]
      if case .move(let request) = row.spec {
        let amount = request.amount ?? (request.kind == .punchIn ? 116 : request.kind == .snapZoom ? 30 : request.kind == .pan ? 4 : request.kind == .blurPunchIn ? BlurPunchIn.defaultAmount : 10)
        value["amount"] = amount
        switch request.duration { case .seconds(let duration): value["duration"] = duration
        case .wholeClip: value["duration"] = "clip"
        case nil: value["duration"] = request.kind == .snapZoom ? MotionTime.seconds(try! rate.time(6)) as Any : "clip" as Any }
        value["ease"] = request.kind == .snapZoom ? MoveEase.easeOut.rawValue : (request.ease ?? .smooth).rawValue
        value["direction"] = request.direction?.rawValue as Any? ?? NSNull()
      }
      return value
    }
    out["static"] = displayValues(item.transform)
    out["tracks"] = item.animation.map { track -> [String: Any] in
      let path = track.path
      let keys = track.keys.enumerated().map { i, key -> [String: Any] in
        let effective = MotionEval.slopes(track.keys, at: i)
        var k: [String: Any] = ["content_time": seconds(key.time), "value": path.toDisplay(key.value), "interp": key.interp.rawValue,
          "in_slope": slopeValue(path, key.inSlope), "out_slope": slopeValue(path, key.outSlope),
          "in_slope_effective": path.toDisplay(effective.inSlope), "out_slope_effective": path.toDisplay(effective.outSlope)]
        if let t = p.timeline(at: key.time) {
          k["time"] = seconds(t)
          k["visible"] = t >= p.visibleStart && t <= p.visibleEnd
          if t >= .zero { k["timecode"] = Timecode.format(t, rate: rate) }
        }
        return k
      }
      return ["path": path.rawValue, "unit": path.unit.rawValue, "keys": keys]
    }
    if let evaluated = MotionEdits.evaluated(item.id, project: project, playhead: at) {
      out["at"] = ["time": seconds(at), "inside": evaluated.atPlayhead, "values": displayValues(evaluated.transform),
        "note": evaluated.atPlayhead ? "values at that time" : "that time is outside the clip: values at its first visible frame (as the inspector shows them)"]
    }
    out["focus"] = focusValue(item.focus)
    if let frame = item.frame {
      out["frame"] = ["border_width": frame.borderWidth, "border_color": frame.borderColor, "shadow_opacity": frame.shadowOpacity * 100,
        "shadow_blur": frame.shadowBlur, "shadow_distance": frame.shadowDistance, "shadow_angle": frame.shadowAngle]
    } else {
      out["frame"] = NSNull()
    }
    return out
  }

  // MARK: - One request

  struct Context {
    let q: [String: Any]
    let project: Project
    let selection: Set<UUID>
    let playhead: Time
    let seq: Sequence
    var rate: FrameRate { project.settings.frameRate }

    init(request: [String: Any], project: Project, selection: Set<UUID>, playhead: Time) throws {
      q = request; self.project = project; self.selection = selection; self.playhead = playhead
      seq = try Editor.current(project)
    }

    func run(_ cmd: String) throws -> MotionRoute {
      switch cmd {
      case "motion_state": return try motionState()
      case "set_motion": return try setMotion()
      case "set_keyframe": return try setKeyframe()
      case "remove_keyframe": return try removeKeyframe()
      case "move_keyframe": return try moveKeyframe()
      case "clear_animation": return try clearAnimation()
      case "apply_move": return try applyMove()
      case "set_move": return try setMove()
      case "move_row": return try moveRow()
      case "set_focus": return try setFocus()
      case "moves_list": return try movesList()
      case "save_move": return try saveMove()
      case "apply_saved_move": return try applySavedMove()
      case "rename_move": return try renameMove()
      case "delete_move": return try deleteMove()
      case "evaluate": return try evaluate()
      case "picture_in_picture": return try pictureInPicture()
      case "split_layout": return try splitLayout()
      default: throw refuse("bad_request", "Not a motion command: " + cmd)
      }
    }

    // MARK: parsing

    func reply(_ body: [String: Any]) -> [String: Any] {
      var out = body
      out["units"] = MotionCommandRouter.units
      return out
    }
    /// Every edit reply says whether the project changes. A no-op still answers `.apply` (applying it
    /// adds no undo step, Editor's `next == project` rule), so a no-op child never breaks a `batch`.
    func edit(_ op: EditOperation, _ body: [String: Any] = [:]) -> MotionRoute {
      var out = body
      let changed: Bool = {
        guard var trial = try? Editor(project), (try? trial.apply(op)) != nil else { return true }
        return trial.undoDepth > 0
      }()
      out["changed"] = changed
      out["undoable"] = changed
      if changed, case .named(let title, _) = op { out["undo_title"] = title }
      if !changed { out["note"] = "Nothing changes: no undo step" }
      return .apply(op, reply: reply(out))
    }
    /// The edit for "nothing to do" (no keys to clear, already at the defaults): applies as no step.
    static func noOp(_ title: String) -> EditOperation { .named(title, .batch([])) }
    static func number(_ value: Any?) -> Double? {
      guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
      return n.doubleValue
    }
    var confirmed: Bool { q["confirm"] as? Bool == true }
    /// `items`: absent or "selection" = the current selection; else UUID strings. Every id must sit in
    /// the CURRENT sequence (primary, connected, or inside a connected storyline), else `unknown_item`.
    func targets(_ key: String = "items") throws -> Set<UUID> {
      let ids: [UUID]
      switch q[key] {
      case nil: ids = Array(selection)
      case let s as String where s == "selection": ids = Array(selection)
      case let strings as [String]:
        ids = try strings.map { s in
          guard let id = UUID(uuidString: s) else { throw MotionEditError.unknownItem(s) }
          return id
        }
      case let s as String:
        guard let id = UUID(uuidString: s) else { throw MotionEditError.unknownItem(s) }
        ids = [id]
      default: throw refuse("bad_request", "\(key) must be \"selection\" or an array of clip ids")
      }
      for id in ids where MotionTime.placement(of: id, in: seq) == nil { throw MotionEditError.unknownItem(id.uuidString) }
      return Set(ids)
    }
    /// One clip: `item` (uuid) or, when absent, the selection if it holds exactly one clip.
    func single(_ key: String = "item") throws -> UUID {
      if q[key] == nil || q[key] as? String == "selection" {
        guard selection.count == 1, let id = selection.first else {
          throw refuse("bad_request", "Pass \(key) (one clip id) or select exactly one clip")
        }
        guard MotionTime.placement(of: id, in: seq) != nil else { throw MotionEditError.unknownItem(id.uuidString) }
        return id
      }
      guard let s = q[key] as? String else { throw refuse("bad_request", "\(key) must be one clip id") }
      guard let id = UUID(uuidString: s), MotionTime.placement(of: id, in: seq) != nil else { throw MotionEditError.unknownItem(s) }
      return id
    }
    /// Display path names: one `MotionPath`, `scale.all` (both scale axes) or `position` (both axes).
    func paths(_ key: String = "path", allowPairs: Bool = true) throws -> (name: String, paths: [MotionPath]) {
      guard let name = q[key] as? String else { throw refuse("bad_request", "Missing \(key)") }
      let paths = try MotionPath.paths(forDisplay: name)
      guard allowPairs || paths.count == 1 else { throw MotionEditError.badPath(name + " (pass one path, e.g. scale.x)") }
      return (name, paths)
    }
    /// A timeline time. Reads (`snap: false`) keep the exact value (seconds on a 1/120000 s grid, which
    /// holds every frame of 23.976 to 60 fps and every millisecond); writes snap to the nearest project
    /// frame, an exact half going later, exactly where the hand path's playhead would be.
    func time(_ value: Any?, snap: Bool, required: String? = nil) throws -> Time {
      if value == nil, let required { throw refuse("bad_request", "Missing \(required)") }
      if value == nil || value as? String == "playhead" { return playhead }
      if value is String { return try ColorCommandRouter.time(value, playhead: playhead, rate: rate) }
      guard let s = Self.number(value) else { throw refuse("bad_request", "A time is \"playhead\", seconds or HH:MM:SS:FF") }
      guard s.isFinite, abs(s) <= 86_400 else { throw MotionEditError.outOfBounds("Time must be within 24 hours") }
      if snap {
        let frames = (s * Double(rate.numerator) / Double(rate.denominator) + 0.5 + 1e-9).rounded(.down)
        return try rate.time(Int64(frames))
      }
      return try Time(Int64((s * 120_000).rounded()), 120_000)
    }
    /// MC-03: a scale below 5 % or an opacity in (0, 1] % needs "confirm": true (the 1.16-meant-as-116 % guard).
    func guardSuspicious(_ paths: [MotionPath], display value: Double) throws {
      guard !confirmed, value.isFinite else { return }
      let scale = paths.contains { $0 == .scaleX || $0 == .scaleY }
      if scale && value > 0 && value < 5 {
        throw refuse("suspicious_value_needs_confirmation",
          "Scale \(String(format: "%g", value)) % is tiny; scale is in percent (116 = 116 %). Send \"confirm\": true if you really mean \(String(format: "%g", value)) %")
      }
      if paths.contains(.opacity) && value > 0 && value <= 1 {
        throw refuse("suspicious_value_needs_confirmation",
          "Opacity \(String(format: "%g", value)) % is nearly invisible; opacity is in percent (100 = fully visible). Send \"confirm\": true if you really mean \(String(format: "%g", value)) %")
      }
    }
    static func named(_ title: String, _ ops: [EditOperation]) -> EditOperation {
      ops.count == 1 ? .named(title, ops[0]) : .named(title, .batch(ops))
    }
    func skipped(_ plan: MotionTargetPlan) -> [String: Any] {
      ["skipped_no_picture": plan.skippedNoPicture.map(\.uuidString), "skipped_outside_time": plan.outsidePlayhead.map(\.uuidString)]
    }

    // MARK: read commands

    func motionState() throws -> MotionRoute {
      let ids = try targets()
      let at = try time(q["time"], snap: false)
      let items = MotionEdits.sorted(ids).compactMap { id in MotionModel.find(id, in: seq) }.map {
        itemState($0, project: project, seq: seq, at: at)
      }
      return .reply(reply(["items": items, "time": timeInfo(at, rate: rate), "frame_rate": [rate.numerator, rate.denominator]]))
    }

    func evaluate() throws -> MotionRoute {
      let id = try single()
      let (name, paths) = try self.paths(allowPairs: false)
      let path = paths[0]
      guard let item = MotionModel.find(id, in: seq), let p = MotionTime.placement(of: id, in: seq) else { throw MotionEditError.unknownItem(id.uuidString) }
      guard MotionModel.isPicture(item, in: project) else { throw MotionEditError.notVideo("evaluate needs a video, still or compound clip") }
      guard let raw = q["times"] as? [Any], !raw.isEmpty, raw.count <= 10_000 else { throw refuse("bad_request", "times must be an array of 1 to 10,000 times") }
      let picture = MotionModel.fittedPicture(item, in: project)
      var values: [Double] = [], stored: [Double] = [], timeline: [Double] = [], content: [Double] = [], inside: [Bool] = []
      for value in raw {
        let t = try time(value, snap: false)
        guard let tau = p.content(at: t) else { throw MotionEditError.outOfBounds("Time out of range") }
        // The renderer's evaluation: MotionEval.state with the item's fitted picture (MM-04 clamps).
        let v = path.get(MotionEval.state(item, at: tau, picture: picture))
        stored.append(v); values.append(path.toDisplay(v))
        timeline.append(seconds(t)); content.append(seconds(tau)); inside.append(p.contains(t))
      }
      return .reply(reply(["item": id.uuidString, "path": name, "unit": path.unit.rawValue, "values": values, "stored": stored,
        "times": timeline, "content_times": content, "inside": inside, "animated": MotionModel.track(path, in: item) != nil]))
    }

    // MARK: edits

    /// `set_motion {items, params: {name: value}, mode?, confirm?}` or `set_motion {items, reset: section}`.
    func setMotion() throws -> MotionRoute {
      let ids = try targets()
      if let section = q["reset"] {
        guard q["params"] == nil else { throw refuse("bad_request", "Pass params or reset, not both") }
        guard let name = section as? String, let s = MotionSection(rawValue: name) else {
          throw refuse("bad_request", "reset is compositing, transform or crop")
        }
        // The section reset arrow (VI-02).
        let op = try MotionEdits.reset(s, items: ids, project: project, includingMoves: false) ?? Self.noOp("Reset " + s.title)
        return edit(op, ["reset": s.rawValue])
      }
      guard let params = q["params"] as? [String: Any], !params.isEmpty else { throw refuse("bad_request", "set_motion needs params, e.g. {\"scale.all\": 116}") }
      let mode: MotionSetMode
      switch q["mode"] {
      case nil: mode = .auto
      case let s as String:
        guard let m = MotionSetMode(rawValue: s) else { throw refuse("bad_request", "mode is auto or static") }
        mode = m
      default: throw refuse("bad_request", "mode is auto or static")
      }
      var entries: [(name: String, paths: [MotionPath], value: Double)] = []
      for (name, raw) in params {
        guard name != "position" else { throw MotionEditError.badPath("position (use position.x and position.y)") }
        let paths = try MotionPath.paths(forDisplay: name)
        guard let value = Self.number(raw) else { throw refuse("bad_request", "\(name) must be a number") }
        try guardSuspicious(paths, display: value)
        entries.append((name, paths, value))
      }
      if params["scale.all"] != nil && (params["scale.x"] != nil || params["scale.y"] != nil) {
        throw refuse("bad_request", "Pass scale.all or scale.x / scale.y, not both")
      }
      entries.sort { a, b in a.paths[0].order == b.paths[0].order ? a.name < b.name : a.paths[0].order < b.paths[0].order }
      let writeOps = try entries.flatMap { try MotionCommandRouter.fieldOperations($0.name, $0.value, items: ids, project: project, playhead: playhead, mode: mode) }
      let op: EditOperation
      if entries.count == 1 {
        // One param: exactly the inspector field's operation (MotionEdits.set; MC-C1 parity).
        op = try MotionEdits.set(entries[0].name, entries[0].value, items: ids, project: project, playhead: playhead, mode: mode)
      } else {
        // Several params (WO05-L3-I1-02): every requested change goes into ONE candidate state per clip
        // (the field's own MM-06 operations, static or keyed per path, performed without validating the
        // states in between), then the complete result is validated once. So a valid final state never
        // depends on the order values are written: swapping a 1500 px crop from right to left on a
        // 1920 px picture never passes through left + right = 3000.
        var candidate = project
        for fieldOp in writeOps { try MotionEdits.perform(fieldOp, in: &candidate) }
        let after = try Editor.current(candidate)
        var stateOps: [EditOperation] = []
        for id in MotionEdits.sorted(ids) {
          guard let old = MotionModel.find(id, in: seq), MotionModel.isPicture(old, in: project), let new = MotionModel.find(id, in: after) else { continue }
          let state = MotionModel.state(of: new)
          if state != MotionModel.state(of: old) { stateOps.append(.setMotion(id, state)) }
        }
        op = stateOps.isEmpty ? Self.noOp("Set Motion") : Self.named("Set Motion", stateOps)
        try MotionEdits.trial(op, project: project)
      }
      // Reply from the same per-path plan, including partially writable axis pairs.
      var written: [UUID: Set<MotionPath>] = [:]
      for field in writeOps {
        if case .setMotionValue(let targets, let path, _, _) = field {
          for id in targets { written[id, default: []].insert(path) }
        }
      }
      let requested = Set(entries.flatMap(\.paths))
      let pictures = MotionEdits.sorted(ids).filter { MotionModel.find($0, in: seq).map { MotionModel.isPicture($0, in: project) } ?? false }
      let applied = pictures.filter { !(written[$0] ?? []).isEmpty }
      let outside = pictures.filter { (written[$0] ?? []).isEmpty }
      let partial = applied.filter { written[$0] != requested }
      let details: [[String: Any]] = pictures.map { id in
        let paths = written[id] ?? []
        return ["item": id.uuidString, "applied_paths": paths.sorted { $0.order < $1.order }.map(\.rawValue),
          "skipped_paths": requested.subtracting(paths).sorted { $0.order < $1.order }.map(\.rawValue)]
      }
      return edit(op, ["applied": applied.map(\.uuidString), "partially_applied": partial.map(\.uuidString),
        "path_results": details, "params": entries.map(\.name), "skipped_outside_time": outside.map(\.uuidString),
        "skipped_no_picture": MotionEdits.sorted(ids).filter { !pictures.contains($0) }.map(\.uuidString)])
    }

    func pictureInPicture() throws -> MotionRoute {
      let id = try single()
      let rawCorner = q["corner"] ?? "br"
      guard let name = rawCorner as? String, let corner = PiPCorner(rawValue: name) else {
        throw refuse("bad_request", "corner is br, bl, tr or tl")
      }
      let percent: Double
      if let raw = q["scale"] {
        guard let v = Self.number(raw), v.isFinite else { throw refuse("bad_request", "scale must be a finite percent") }
        percent = v
      } else { percent = 35 }
      try guardSuspicious([.scaleX, .scaleY], display: percent)
      guard percent >= 1, percent <= 1000 else { throw MotionEditError.outOfBounds("Scale must be between 1 and 1000 %") }
      return edit(try PiPLayout.pictureInPicture(id, corner: corner, scale: percent / 100,
        in: project, sequencePath: project.timelineHistory), ["item": id.uuidString, "corner": name, "scale": percent])
    }
    func splitLayout() throws -> MotionRoute {
      guard let raw = q["items"] as? [String], raw.count == 2,
        let me = UUID(uuidString: raw[0]), let screen = UUID(uuidString: raw[1]), me != screen else {
        throw refuse("bad_request", "split_layout needs exactly two distinct items in order: [me, screen]")
      }
      for id in [me, screen] where MotionModel.find(id, in: seq) == nil { throw MotionEditError.unknownItem(id.uuidString) }
      return edit(try PiPLayout.split(me: me, screen: screen, in: project, sequencePath: project.timelineHistory),
        ["items": raw])
    }

    /// `set_keyframe {items, path, time, value?, interp?, in_slope?, out_slope?}`. With nothing but the
    /// path and time it is exactly the inspector diamond's "Add Keyframe" (value = the evaluated value).
    func setKeyframe() throws -> MotionRoute {
      let ids = try targets()
      let (name, paths) = try self.paths()
      let at = try time(q["time"], snap: true, required: "time")
      var value: Double?
      if let raw = q["value"] {
        guard paths.count == 1 || name == "scale.all" else { throw refuse("bad_request", "position takes no value; set position.x and position.y") }
        guard let v = Self.number(raw) else { throw refuse("bad_request", "value must be a number") }
        guard v.isFinite else { throw MotionEditError.outOfBounds("value must be a finite number") }
        try guardSuspicious(paths, display: v)
        value = v
      }
      var interp: KeyInterp?
      if let raw = q["interp"] {
        guard let s = raw as? String, let i = KeyInterp(rawValue: s) else { throw refuse("bad_request", "interp is smooth, linear or hold") }
        interp = i
      }
      func slope(_ key: String) throws -> Double?? {
        guard let raw = q[key] else { return nil }
        if raw is NSNull { return .some(nil) }  // automatic
        guard let v = Self.number(raw) else { throw refuse("bad_request", "\(key) must be a number or null (automatic)") }
        guard v.isFinite else { throw MotionEditError.outOfBounds("\(key) must be a finite number") }
        return .some(v)
      }
      let inDisplay = try slope("in_slope"), outDisplay = try slope("out_slope")
      let plan = try MotionEdits.classify(ids, paths: paths, project: project, playhead: at)
      guard !plan.picture.isEmpty else { throw MotionEditError.notVideo("Select a video, still or compound clip") }
      let eligible = plan.picture.filter { id in
        if MotionTime.contentTime(of: id, at: at, in: seq) != nil { return true }
        guard ids.count == 1, let item = MotionModel.find(id, in: seq),
          let tau = MotionTime.placement(of: id, in: seq)?.content(at: at) else { return false }
        return paths.allSatisfy { path in
          MotionModel.track(path, in: item).flatMap { MotionEdits.nearestKey($0.keys, to: tau, rate: rate) } != nil
        }
      }
      guard !eligible.isEmpty else { throw MotionEditError.playheadOutsideItem }
      let targets = Set(eligible)
      let anyNew = eligible.contains { id in
        guard let item = MotionModel.find(id, in: seq), let tau = MotionTime.placement(of: id, in: seq)?.content(at: at) else { return true }
        return paths.contains { path in MotionModel.track(path, in: item).flatMap { MotionEdits.nearestKey($0.keys, to: tau, rate: rate) } == nil }
      }
      let ops: [EditOperation] = paths.map { path in
        func stored(_ s: Double??) -> Double?? { s.map { $0.map { path.toStored($0) } } }
        return .setKeyframe(targets, path: path, at: at, value: value.map { path.toStored($0) }, interp: interp,
          inSlope: stored(inDisplay), outSlope: stored(outDisplay))
      }
      let op = Self.named(anyNew ? "Add Keyframe" : "Change Keyframe", ops)
      try MotionEdits.trial(op, project: project)
      var skip = skipped(plan)
      skip["skipped_outside_time"] = plan.outsidePlayhead.filter { !targets.contains($0) }.map(\.uuidString)
      return edit(op, ["applied": eligible.map(\.uuidString), "time": timeInfo(at, rate: rate)].merging(skip) { a, _ in a })
    }

    /// `remove_keyframe {items, path, time}`: one clip may address a key outside its visible range
    /// (D-11); with several clips only those under `time` are touched (the diamond's rule).
    func removeKeyframe() throws -> MotionRoute {
      let ids = try targets()
      let (_, paths) = try self.paths()
      let at = try time(q["time"], snap: false, required: "time")
      let plan = try MotionEdits.classify(ids, paths: paths, project: project, playhead: at)
      guard !plan.picture.isEmpty else { throw MotionEditError.notVideo("Select a video, still or compound clip") }
      var targets = plan.picture
      if targets.count > 1 {
        targets = targets.filter { MotionTime.contentTime(of: $0, at: at, in: seq) != nil }
        guard !targets.isEmpty else { throw MotionEditError.playheadOutsideItem }
      }
      let op = Self.named("Remove Keyframe", paths.map { .removeKeyframe(Set(targets), path: $0, at: at) })
      try MotionEdits.trial(op, project: project)
      return edit(op, ["applied": targets.map(\.uuidString)])
    }

    /// `move_keyframe {item, path, from, to, value?}`: `from` matches a key within half a frame
    /// (exact), `to` snaps to the nearest project frame.
    func moveKeyframe() throws -> MotionRoute {
      let id = try single()
      let (name, paths) = try self.paths()
      let from = try time(q["from"], snap: false, required: "from")
      let to = try time(q["to"], snap: true, required: "to")
      var value: Double?
      if let raw = q["value"] {
        guard paths.count == 1 || name == "scale.all" else { throw refuse("bad_request", "position takes no value; move position.x and position.y") }
        guard let v = Self.number(raw) else { throw refuse("bad_request", "value must be a number") }
        guard v.isFinite else { throw MotionEditError.outOfBounds("value must be a finite number") }
        try guardSuspicious(paths, display: v)
        value = v
      }
      guard let item = MotionModel.find(id, in: seq), MotionModel.isPicture(item, in: project) else {
        throw MotionEditError.notVideo("Keyframes live on video, still and compound clips")
      }
      let op = Self.named("Move Keyframe", paths.map { .moveKeyframe(id, path: $0, from: from, to: to, value: value.map($0.toStored)) })
      try MotionEdits.trial(op, project: project)
      return edit(op, ["item": id.uuidString, "to": timeInfo(to, rate: rate)])
    }

    /// `clear_animation {items, paths?}`: paths absent = every path; "moves" = Clear Moves (MV-07:
    /// scale, position, rotation, titled exactly like the menu item). Static values become the values at
    /// the playhead (no jump there).
    func clearAnimation() throws -> MotionRoute {
      let ids = try targets()
      let op: EditOperation?
      switch q["paths"] {
      case nil: op = try MotionEdits.clear(items: ids, paths: MotionPath.allCases, project: project, playhead: playhead)
      case let s as String where s == "moves": op = try MotionEdits.clearMoves(items: ids, project: project, playhead: playhead)
      case let names as [String]:
        var paths: [MotionPath] = []
        for name in names { for path in try MotionPath.paths(forDisplay: name) where !paths.contains(path) { paths.append(path) } }
        guard !paths.isEmpty else { throw refuse("bad_request", "paths is empty") }
        op = try MotionEdits.clear(items: ids, paths: paths, project: project, playhead: playhead)
      default: throw refuse("bad_request", "paths is an array of motion paths, or \"moves\"")
      }
      return edit(op ?? Self.noOp(q["paths"] as? String == "moves" ? "Clear Moves" : "Clear Animation"))
    }

    /// `apply_move {items, move, amount?, duration?, start?, ease?, direction?}` through `MotionEdits.move`.
    func applyMove() throws -> MotionRoute {
      let ids = try targets()
      guard let name = q["move"] as? String, let kind = MoveKind(rawValue: name) else {
        throw refuse("bad_request", "move is punch_in, push_in, snap_zoom, pan or blur_punch_in")
      }
      var amount: Double?
      if let raw = q["amount"] {
        guard let v = Self.number(raw) else { throw refuse("bad_request", "amount must be a number (percent)") }
        if kind == .punchIn { try guardSuspicious([.scaleX], display: v) }
        amount = v
      }
      var duration: MoveDuration?
      switch q["duration"] {
      case nil: duration = nil
      case let s as String where s == "clip": duration = .wholeClip
      case let raw:
        // NaN and the infinities arrive here too: MotionEdits refuses them with bad_duration (R2-03).
        guard let v = Self.number(raw) else { throw MotionEditError.badDuration }
        duration = .seconds(v)
      }
      var start = MoveStart.clip
      if let raw = q["start"] {
        guard let s = raw as? String, let v = MoveStart(rawValue: s) else { throw refuse("bad_request", "start is clip or playhead") }
        start = v
      }
      var ease: MoveEase?
      if let raw = q["ease"] {
        guard let s = raw as? String, let v = MoveEase(rawValue: s) else { throw refuse("bad_request", "ease is smooth, linear or ease_out") }
        ease = v
      }
      var direction: PanDirection?
      if let raw = q["direction"] {
        guard let s = raw as? String, let v = PanDirection(rawValue: s) else { throw refuse("bad_request", "direction is left, right, up or down") }
        direction = v
      }
      if kind == .pan && direction == nil { throw refuse("bad_request", "pan needs a direction: left, right, up or down") }
      let request = MoveRequest(kind, amount: amount, duration: duration, start: start, ease: ease, direction: direction)
      let build = try MotionEdits.addMove(request, items: ids, project: project, playhead: playhead)
      let op = build.operation ?? Self.noOp(request.title)
      let used: Double
      switch kind {
      case .punchIn: used = amount ?? 116
      case .pushIn: used = amount ?? 10
      case .snapZoom: used = amount ?? 30
      case .pan: used = amount ?? 4
      case .blurPunchIn: used = amount ?? BlurPunchIn.defaultAmount
      }
      let meaning: String
      switch kind {
      case .punchIn: meaning = "amount \(String(format: "%g", used)) = a multiplier over the clip's own scale (116 = ×1.16)"
      case .pushIn, .snapZoom: meaning = "amount \(String(format: "%g", used)) = zoom added to the clip's starting scale in percent (×\(String(format: "%g", 1 + used / 100)))"
      case .pan: meaning = "amount \(String(format: "%g", used)) = total travel in percent of the canvas \(direction == .up || direction == .down ? "height" : "width")"
      case .blurPunchIn: meaning = "amount \(String(format: "%g", used)) = the scale it lands on, over the clip's own scale (202 = ×2.02, the measured default); timing, blur and color split are the measured ~1 s"
      }
      return edit(op, ["applied": build.applied.map(\.uuidString), "row": try addedRow(op, ids: build.applied),
        "refused": build.refused.map { ["item": $0.item.uuidString, "code": $0.error.code, "message": $0.error.description] },
        "notes": build.notes, "move": kind.rawValue, "amount": used, "amount_meaning": meaning])
    }

    func addedRow(_ op: EditOperation, ids: [UUID]) throws -> Any {
      var editor = try Editor(project); try editor.apply(op)
      let sequence = try Editor.current(editor.project)
      return ids.first.flatMap { MotionModel.find($0, in: sequence)?.moves.last?.id.uuidString } as Any? ?? NSNull()
    }
    func setMove() throws -> MotionRoute {
      let ids = try targets()
      guard let raw = q["row"] as? String, let rowID = UUID(uuidString: raw) else { throw refuse("unknown_move_row", "Unknown move row") }
      var ops: [EditOperation] = []
      for id in MotionEdits.sorted(ids) {
        guard var row = MotionModel.find(id, in: seq)?.moves.first(where: { $0.id == rowID }) else { throw refuse("unknown_move_row", "Unknown move row on this clip") }
        if let value = q["enabled"] {
          guard let flag = value as? Bool else { throw refuse("bad_request", "enabled must be true or false") }
          row.enabled = flag
        }
        if case .move(var request) = row.spec {
          if let raw = q["amount"] {
            guard let value = Self.number(raw) else { throw refuse("bad_request", "amount must be a number") }
            if request.kind == .punchIn { try guardSuspicious([.scaleX], display: value) }
            request.amount = value
          }
          if let raw = q["duration"] {
            if raw as? String == "clip" { request.duration = .wholeClip }
            else if let value = Self.number(raw) { request.duration = .seconds(value) }
            else { throw MotionEditError.badDuration }
          }
          if let raw = q["ease"] {
            guard let name = raw as? String, let ease = MoveEase(rawValue: name) else { throw refuse("bad_request", "ease is smooth, linear or ease_out") }
            request.ease = ease
          }
          row.spec = .move(request)
        } else if q["amount"] != nil || q["duration"] != nil || q["ease"] != nil {
          throw refuse("bad_request", "My Moves rows have no amount, duration or ease controls")
        }
        if let op = try MotionEdits.setMoveRow(row, items: [id], project: project) { ops.append(op) }
      }
      return edit(ops.isEmpty ? Self.noOp("Change Move") : MotionEdits.named("Change Move", ops), ["row": rowID.uuidString])
    }

    func moveRow() throws -> MotionRoute {
      guard let raw = q["clip"] as? String, let id = UUID(uuidString: raw), let item = MotionModel.find(id, in: seq) else { throw refuse("unknown_item", "clip must identify a clip in the open timeline") }
      guard let rawRow = q["row"] as? String, let rowID = UUID(uuidString: rawRow), let row = item.moves.first(where: { $0.id == rowID }) else { throw refuse("unknown_move_row", "That clip has no move row with this id") }
      let operation: EditOperation?
      switch q["action"] as? String {
      case "reset": operation = try MotionEdits.setMoveRow(row.reset, items: [id], project: project)
      case "remove": operation = try MotionEdits.removeMoveRow(rowID, items: [id], project: project)
      case "reorder":
        let target: UUID?
        if q["to"] == nil || q["to"] is NSNull { target = nil }
        else {
          guard let raw = q["to"] as? String, let to = UUID(uuidString: raw), item.moves.contains(where: { $0.id == to }) else { throw refuse("unknown_move_row", "to must identify another row on this clip, or null for the end") }
          target = to
        }
        operation = try MotionEdits.reorderMoveRow(rowID, before: target, items: [id], project: project)
      default: throw refuse("bad_request", "action must be reset, remove or reorder")
      }
      return edit(operation ?? Self.noOp("Change Move"), ["clip": id.uuidString, "ids": [id.uuidString], "row": rowID.uuidString])
    }

    /// `set_focus {items, point: [u, v] | null}`, u and v in percent of the picture.
    func setFocus() throws -> MotionRoute {
      let ids = try targets()
      guard q.keys.contains("point") else { throw refuse("bad_request", "Missing point ([u, v] in percent, or null to clear)") }
      var point: FocusPoint?
      if let raw = q["point"], !(raw is NSNull) {
        guard let pair = raw as? [Any], pair.count == 2, let u = Self.number(pair[0]), let v = Self.number(pair[1]) else {
          throw refuse("bad_request", "point is [u, v] in percent of the picture, or null")
        }
        point = FocusPoint(u: MotionViewerGeometry.focusStored(u), v: MotionViewerGeometry.focusStored(v))
      }
      let op = try MotionEdits.focus(point, items: ids, project: project)
      return edit(op, ["focus": focusValue(point)])
    }

    // MARK: saved moves (app-wide library; SavedMoveStore.shared only, looked up at use time)

    /// Library changes can't be undone, so they never ride inside a `batch` (whose other children could
    /// still fail after the library was already changed). The batch planner refuses them by name
    /// (`routeBatchChild`); this envelope test (every top-level socket request carries `v` = 1 and a
    /// string `id`, enforced by `ColorCommandRouter.object`) is only a second guard.
    /// Second guard behind `routeBatchChild` (which refuses library changes by name first).
    func requireStandalone(_ name: String) throws {
      guard (q["v"] as? Int) == 1, q["id"] is String else { throw refuse("bad_request", MotionCommandRouter.libraryInBatchMessage(name)) }
    }
    /// Every store call goes through here: a store refusal keeps its own plain message (route maps
    /// `SavedMoveStoreError`); anything else the store throws (a lock or folder error) is shown plainly
    /// as `moves_unavailable`. Never swallowed, never an empty list.
    func withStore<T>(_ body: (SavedMoveStore) throws -> T) throws -> T {
      do { return try body(SavedMoveStore.shared) }
      catch let e as SavedMoveStoreError { throw e }
      catch let e as MotionEditError { throw e }
      catch let r as Refusal { throw r }
      catch { throw refuse("moves_unavailable", "Your saved moves couldn't be used right now (\(error.localizedDescription)). Nothing was changed.") }
    }
    /// The move named by `move_id` (its uuid; the order's `id` is taken by the socket envelope's request
    /// id) or by `name` (case-insensitive), read from the store NOW.
    func lookupMove() throws -> SavedMove {
      if let raw = q["move_id"] {
        guard let s = raw as? String, let id = UUID(uuidString: s) else { throw MotionEditError.noSuchMove(String(describing: raw)) }
        guard let move = try withStore({ try $0.move(id: id) }) else { throw MotionEditError.noSuchMove(s) }
        return move
      }
      guard let name = q["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw refuse("bad_request", "Pass move_id or name")
      }
      guard let move = try withStore({ try $0.move(named: name) }) else { throw MotionEditError.noSuchMove(name) }
      return move
    }
    static let notUndoable = "Saved moves are your app-wide library: this change is not undoable"
    func describe(_ move: SavedMove) -> [String: Any] {
      let formatter = ISO8601DateFormatter()
      var stat: [String: Double] = [:]
      for path in SavedMove.paths { stat[path.rawValue] = path.toDisplay(move.values[path]) }
      return ["move_id": move.id.uuidString, "name": move.name, "created": formatter.string(from: move.created),
        "donor_canvas": move.donorCanvas, "donor_picture": move.donorPicture, "static": stat,
        "tracks": move.tracks.map { track -> [String: Any] in
          ["path": track.path.rawValue, "keys": track.keys.count,
           "span": track.keys.count > 1 ? MotionTime.seconds(track.keys.last!.time, minus: track.keys.first!.time) : 0]
        },
        "focus": focusValue(move.focus)]
    }

    func movesList() throws -> MotionRoute {
      let (moves, notice) = try withStore { store in (try store.load(), store.takeNotice()) }
      var body: [String: Any] = ["moves": moves.map(describe), "undoable": false]
      if let notice { body["notice"] = notice }
      return .reply(reply(body))
    }
    func saveMove() throws -> MotionRoute {
      try requireStandalone("save_move")
      let id = try single()
      guard let name = q["name"] as? String else { throw refuse("bad_request", "Missing name") }
      guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw refuse("bad_request", "Give the move a name") }
      let move = try MotionEdits.savedMove(from: id, name: name, project: project)
      let replacing = q["replace"] as? Bool == true
      let notice = try withStore { store -> String? in try store.save(move, replacing: replacing); return store.takeNotice() }
      var body: [String: Any] = ["saved": describe(move), "undoable": false, "note": Self.notUndoable]
      if let notice { body["notice"] = notice }
      return .reply(reply(body))
    }
    func applySavedMove() throws -> MotionRoute {
      let ids = try targets()
      var fromPlayhead = false
      if let raw = q["start"] {
        guard let s = raw as? String, let v = MoveStart(rawValue: s) else { throw refuse("bad_request", "start is clip or playhead") }
        fromPlayhead = v == .playhead
      }
      // WO05-I2-01 / I1-01: fetched from the store at apply time (never from a list kept earlier), so an
      // unreadable, newer-format or locked library refuses with its plain message and nothing changes.
      let move = try lookupMove()
      let build = try MotionEdits.addSavedMove(move, items: ids, project: project, playhead: playhead, fromPlayhead: fromPlayhead)
      let op = build.operation ?? Self.noOp("Apply " + move.name)
      return edit(op, ["applied": build.applied.map(\.uuidString), "row": try addedRow(op, ids: build.applied), "move_id": move.id.uuidString, "name": move.name])
    }
    func renameMove() throws -> MotionRoute {
      try requireStandalone("rename_move")
      guard let to = q["to"] as? String, !to.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw refuse("bad_request", "Missing to (the new name)") }
      let move = try lookupMove()
      let moves = try withStore { try $0.rename(move.id, to: to) }
      return .reply(reply(["renamed": moves.first { $0.id == move.id }.map(describe) as Any? ?? NSNull(), "undoable": false, "note": Self.notUndoable]))
    }
    func deleteMove() throws -> MotionRoute {
      try requireStandalone("delete_move")
      let move = try lookupMove()
      // SM-01: delete asks for confirmation; Claude's handle asks for it the same way.
      guard confirmed else {
        throw refuse("delete_needs_confirmation", "Deleting \(move.name) from your saved moves can't be undone. Send \"confirm\": true to delete it.")
      }
      _ = try withStore { try $0.delete(move.id) }
      return .reply(reply(["deleted": describe(move), "undoable": false, "note": Self.notUndoable]))
    }
  }
}

// MARK: - VC-01 viewer geometry (lane 3; Core so ebcheck can prove it)

/// The overlay's mapping between the viewer, the canvas and the picture. Three coordinate spaces:
/// - view: ViewerView points, origin bottom-left, **y UP** (AppKit, unflipped). `MotionHost.viewerPictureRect`
///   is in this space (foreman M7: y-up as built; the order's VC-01 text assumed y-down).
/// - canvas: project px, origin bottom-left, **y UP**: the renderer's Core Image space.
/// - picture: `FocusPoint` u, v ∈ 0…1 of the upright fitted picture, origin top-left, **y DOWN**.
/// View and canvas are both y-up, so mapping between them is a scale and an offset with no flip; the ONE
/// y flip (canvas y-up ↔ picture v y-down) happens only in `pictureUV(_:picture:canvas:)` and its
/// inverse `picturePoint(u:v:picture:canvas:)`.
public enum MotionViewerGeometry {
  /// View (y-up) → canvas (y-up). nil when the picture rect is empty (nothing on screen yet).
  public static func canvasPoint(view p: CGPoint, pictureRect r: CGRect, canvas: CGSize) -> CGPoint? {
    guard r.width > 0, r.height > 0, canvas.width > 0, canvas.height > 0 else { return nil }
    return CGPoint(x: (p.x - r.minX) / r.width * canvas.width, y: (p.y - r.minY) / r.height * canvas.height)
  }
  /// Canvas (y-up) → view (y-up).
  public static func viewPoint(canvas c: CGPoint, pictureRect r: CGRect, canvas: CGSize) -> CGPoint {
    CGPoint(x: r.minX + c.x / canvas.width * r.width, y: r.minY + c.y / canvas.height * r.height)
  }
  /// The renderer's transform (FrameRenderer `apply`): translate(−mid) · scale · rotate (+ = counter-
  /// clockwise) · translate(mid + (x, y)), in canvas space, applied to a point of the fitted picture.
  public static func transformed(_ p: CGPoint, by t: Transform, canvas: CGSize) -> CGPoint {
    let mx = canvas.width / 2, my = canvas.height / 2, r = t.rotation * .pi / 180
    let sx = (p.x - mx) * t.scaleX, sy = (p.y - my) * t.scaleY
    return CGPoint(x: cos(r) * sx - sin(r) * sy + mx + t.x, y: sin(r) * sx + cos(r) * sy + my + t.y)
  }
  /// Inverse of `transformed`; nil when a scale is zero (the evaluator clamps scale to ≥ 1 %).
  public static func untransformed(_ p: CGPoint, by t: Transform, canvas: CGSize) -> CGPoint? {
    guard t.scaleX != 0, t.scaleY != 0, t.scaleX.isFinite, t.scaleY.isFinite else { return nil }
    let mx = canvas.width / 2, my = canvas.height / 2, r = t.rotation * .pi / 180
    let dx = p.x - mx - t.x, dy = p.y - my - t.y
    let rx = cos(r) * dx + sin(r) * dy, ry = -sin(r) * dx + cos(r) * dy
    return CGPoint(x: rx / t.scaleX + mx, y: ry / t.scaleY + my)
  }
  /// THE y flip, one way: a fitted-picture point in canvas space (y-up) → (u, v) with v from the top.
  public static func pictureUV(_ p: CGPoint, picture: CGSize, canvas: CGSize) -> (u: Double, v: Double) {
    let x0 = (canvas.width - picture.width) / 2, y0 = (canvas.height - picture.height) / 2
    return ((p.x - x0) / picture.width, (y0 + picture.height - p.y) / picture.height)
  }
  /// THE y flip, the other way: (u, v) with v from the top → fitted-picture point in canvas space (y-up).
  public static func picturePoint(u: Double, v: Double, picture: CGSize, canvas: CGSize) -> CGPoint {
    let x0 = (canvas.width - picture.width) / 2, y0 = (canvas.height - picture.height) / 2
    return CGPoint(x: x0 + u * picture.width, y: y0 + (1 - v) * picture.height)
  }
  /// A canvas point (as rendered) → the focus point there, through the clip's evaluated Transform at the
  /// playhead. nil outside the VISIBLE picture (beyond its edges or in a cropped-away band). The result
  /// goes through the display unit (percent) once, so a click and `set_focus` with the same percent give
  /// the bit-identical value (MC-C1).
  public static func focus(atCanvas c: CGPoint, transform t: Transform, picture: CGSize, canvas: CGSize) -> FocusPoint? {
    guard picture.width > 0, picture.height > 0, let p = untransformed(c, by: t, canvas: canvas) else { return nil }
    let (u, v) = pictureUV(p, picture: picture, canvas: canvas)
    let w = Double(picture.width), h = Double(picture.height)
    let left = t.cropLeft / w, right = 1 - t.cropRight / w, top = t.cropTop / h, bottom = 1 - t.cropBottom / h
    guard u.isFinite, v.isFinite, u >= left, u <= right, v >= top, v <= bottom else { return nil }
    return FocusPoint(u: min(1, max(0, focusStored(focusDisplay(u)))), v: min(1, max(0, focusStored(focusDisplay(v)))))
  }
  /// Where a focus point is drawn: picture → canvas (as rendered).
  public static func canvasPoint(of f: FocusPoint, transform t: Transform, picture: CGSize, canvas: CGSize) -> CGPoint {
    transformed(picturePoint(u: f.u, v: f.v, picture: picture, canvas: canvas), by: t, canvas: canvas)
  }
  /// Focus units at the boundary (MM-02: stored 0…1, shown and commanded in percent): ONE conversion.
  public static func focusDisplay(_ stored: Double) -> Double { stored * 100 }
  public static func focusStored(_ display: Double) -> Double { display / 100 }
}

// Night B: pure geometry shared by the strip, viewer controls and ebcheck (DV-1).
public enum MotionPickAcceptance {
  public static func accepts(context: ViewerRenderContext?, project: Project, item: UUID,
    playhead: Time, sequencePath: [UUID], generation: UInt64? = nil, allowed: Bool) -> Bool {
    guard allowed, let context, context.kind == .timeline, context.time == playhead,
      context.sequencePath == sequencePath, context.project == project,
      generation == nil || context.generation == generation,
      let seq = try? Editor.current(project),
      let clip = MotionModel.find(item, in: seq), MotionModel.isPicture(clip, in: project),
      MotionTime.contentTime(of: item, at: playhead, in: seq) != nil else { return false }
    return true
  }
}

public struct MotionCurveGeometry: Sendable {
  public var pixelsPerSecond: Double
  /// Timeline document origin converted into the strip. Never subtract scroll a second time.
  public var originX: Double
  public var row: CGRect
  public var minimum: Double, maximum: Double
  public init(pixelsPerSecond: Double, originX: Double, row: CGRect, minimum: Double, maximum: Double) {
    self.pixelsPerSecond = pixelsPerSecond; self.originX = originX; self.row = row
    let pad = maximum > minimum ? (maximum - minimum) * 0.12 : max(abs(minimum) * 0.1, 0.1)
    self.minimum = minimum - pad; self.maximum = maximum + pad
  }
  public func x(_ time: Time) -> Double { originX + MotionTime.seconds(time) * pixelsPerSecond }
  public func time(_ x: Double, rate: FrameRate) throws -> Time {
    guard pixelsPerSecond > 0, x.isFinite else { throw MotionEditError.invalid("Timeline scale unavailable") }
    let frames = ((x - originX) / pixelsPerSecond * Double(rate.numerator) / Double(rate.denominator)).rounded()
    guard frames.isFinite, abs(frames) <= Double(rate.numerator) / Double(rate.denominator) * 86400 else {
      throw MotionEditError.outOfBounds("Key time must be within 24 hours")
    }
    return try rate.time(Int64(frames))
  }
  public func y(_ value: Double) -> Double { row.maxY - (value - minimum) / (maximum - minimum) * row.height }
  public func value(_ y: Double) -> Double { minimum + (row.maxY - y) / row.height * (maximum - minimum) }
  public func point(time: Time, value: Double) -> CGPoint { CGPoint(x: x(time), y: y(value)) }
  public static func hit(_ point: CGPoint, target: CGPoint, radius: Double = 7) -> Bool {
    hypot(point.x - target.x, point.y - target.y) <= radius
  }
  /// Fixed nominal arm, editable angle only (D5). Shorten proportionally near a row boundary
  /// without changing its angle; the surrounding label/padding band belongs to this same row.
  public func handle(key: CGPoint, slope: Double, incoming: Bool) -> CGPoint {
    let dx = incoming ? -28.0 : 28.0
    let dy = -slope * dx / pixelsPerSecond * row.height / (maximum - minimum)
    var k = min(1, 24 / max(0.001, hypot(dx, dy)))
    if dy < 0 { k = min(k, max(0, key.y - (row.minY - 22)) / -dy) }
    if dy > 0 { k = min(k, max(0, row.maxY + 10 - key.y) / dy) }
    return CGPoint(x: key.x + dx * k, y: key.y + dy * k)
  }
  public func slope(key: CGPoint, pointer: CGPoint, incoming: Bool) -> Double {
    let dx = incoming ? min(-1e-9, pointer.x - key.x) : max(1e-9, pointer.x - key.x)
    return -(pointer.y - key.y) / row.height * (maximum - minimum) * pixelsPerSecond / dx
  }
  public func move(item: UUID, track: KeyTrack, index: Int, placement: MotionTime.Placement,
    pointer: CGPoint, rate: FrameRate, timeOnly: Bool) throws -> EditOperation {
    let key = track.keys[index]
    guard let from = placement.timeline(at: key.time) else { throw MotionEditError.invalid("Key time unavailable") }
    var to = try time(pointer.x, rate: rate)
    let frame = try rate.time(1)
    if index > 0, let prev = placement.timeline(at: track.keys[index - 1].time) {
      let limit = try prev + frame
      let floor = try rate.floor(limit)
      let ceiling = floor < limit ? try floor + frame : floor
      to = max(to, ceiling)
    }
    if index + 1 < track.keys.count, let next = placement.timeline(at: track.keys[index + 1].time) {
      let limit = try next - frame
      to = min(to, try rate.floor(limit))
    }
    // Sub-frame old keys can leave no frame-sized opening. Keep the original, never pass a neighbour.
    if index > 0, let prev = placement.timeline(at: track.keys[index - 1].time), to <= prev { to = from }
    if index + 1 < track.keys.count, let next = placement.timeline(at: track.keys[index + 1].time), to >= next { to = from }
    return .named("Move Keyframe", .moveKeyframe(item, path: track.path, from: from, to: to,
      value: timeOnly ? nil : value(pointer.y)))
  }
  public func slopeEdit(item: UUID, track: KeyTrack, index: Int, placement: MotionTime.Placement,
    pointer: CGPoint, incoming: Bool, separate: Bool) throws -> EditOperation {
    let key = track.keys[index]
    guard let at = placement.timeline(at: key.time) else { throw MotionEditError.invalid("Key time unavailable") }
    let s = slope(key: point(time: at, value: key.value), pointer: pointer, incoming: incoming)
    let i: Double?? = separate && !incoming ? nil : .some(s)
    let o: Double?? = separate && incoming ? nil : .some(s)
    return .named("Change Keyframe", .setKeyframe([item], path: track.path, at: at, value: nil,
      interp: nil, inSlope: i, outSlope: o))
  }
  public static func interpolationEdit(item: UUID, path: MotionPath, at: Time,
    interp: KeyInterp, ease: Bool = false) -> EditOperation {
    let slopes: Double?? = interp == .smooth ? (ease ? .some(0) : .some(nil)) : nil
    return .named("Change Keyframe", .setKeyframe([item], path: path, at: at,
      value: nil, interp: interp, inSlope: slopes, outSlope: slopes))
  }
  /// Frame samples use the renderer's clamped evaluator, including crop-pair clamps.
  public static func samples(item: TimelineItem, path: MotionPath, placement: MotionTime.Placement,
    picture: CGSize, rate: FrameRate, from: Time, to: Time) throws -> [(Time, Double)] {
    let a = max(from, placement.visibleStart), b = min(to, placement.visibleEnd)
    guard b >= a else { return [] }
    let start = Int64(ceil(MotionTime.seconds(a) * Double(rate.numerator) / Double(rate.denominator)))
    let end = Int64(floor(MotionTime.seconds(b) * Double(rate.numerator) / Double(rate.denominator)))
    guard end >= start else { return [] }
    return try (start...end).map { n in
      let t = try rate.time(n)
      guard let tau = placement.content(at: t) else { throw MotionEditError.invalid("Curve time unavailable") }
      return (t, path.get(MotionEval.state(item, at: tau, picture: picture)))
    }
  }
  /// Streaming full-clip range: no full-duration sample/value arrays on the main thread.
  /// The one-hour limit belongs to the proof fixtures, not to the editor's display.
  public static func visibleRange(item: TimelineItem, path: MotionPath, placement: MotionTime.Placement,
    picture: CGSize, rate: FrameRate) throws -> (minimum: Double, maximum: Double)? {
    let a = placement.visibleStart, b = placement.visibleEnd
    guard b >= a else { return nil }
    let start = Int64(ceil(MotionTime.seconds(a) * Double(rate.numerator) / Double(rate.denominator)))
    let end = Int64(floor(MotionTime.seconds(b) * Double(rate.numerator) / Double(rate.denominator)))
    guard end >= start else { return nil }
    var minimum = Double.infinity, maximum = -Double.infinity
    for n in start...end {
      let time = try rate.time(n)
      guard let tau = placement.content(at: time) else { throw MotionEditError.invalid("Curve time unavailable") }
      let value = path.get(MotionEval.state(item, at: tau, picture: picture))
      minimum = min(minimum, value); maximum = max(maximum, value)
    }
    return (minimum, maximum)
  }

}

/// Keeps full-clip range scans independent of scrolling, drawing and playhead refreshes.
public struct MotionCurveRangeCache {
  private struct Key: Equatable {
    let id: UUID, transform: Transform, animation: [KeyTrack], placement: MotionTime.Placement
    let picture: CGSize, rate: FrameRate
  }
  private var key: Key?
  private var ranges: [MotionPath: (minimum: Double, maximum: Double)] = [:]
  public private(set) var scanCount = 0
  public init() {}
  public mutating func update(item: TimelineItem, placement: MotionTime.Placement, picture: CGSize, rate: FrameRate) {
    let next = Key(id: item.id, transform: item.transform, animation: item.animation,
      placement: placement, picture: picture, rate: rate)
    if key != next { key = next; ranges.removeAll(keepingCapacity: true) }
  }
  public mutating func range(path: MotionPath, item: TimelineItem, placement: MotionTime.Placement,
    picture: CGSize, rate: FrameRate) throws -> (minimum: Double, maximum: Double)? {
    update(item: item, placement: placement, picture: picture, rate: rate)
    if let cached = ranges[path] { return cached }
    scanCount += 1
    let result = try MotionCurveGeometry.visibleRange(item: item, path: path, placement: placement, picture: picture, rate: rate)
    ranges[path] = result
    return result
  }
}

/// Receipt arrival has no overlay notification. Poll briefly, without restarting the deadline
/// on a retry; an explicit refresh replaces the task and cancellation prevents stale callbacks.
@MainActor public final class MotionReceiptRetry {
  private var task: Task<Void, Never>?
  public init() {}
  public func cancel() { task?.cancel(); task = nil }
  public func start(_ recheck: @escaping @MainActor () -> Bool) {
    cancel()
    let clock = ContinuousClock(), deadline = ContinuousClock.now.advanced(by: .seconds(2))
    task = Task { @MainActor in
      for _ in 0..<40 {
        do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
        guard !Task.isCancelled, clock.now < deadline, recheck() else { return }
      }
    }
  }
}

public enum MotionOverlayVisibility {
  public static func canHit(drawn: Bool, receiptAccepted: Bool) -> Bool { drawn && receiptAccepted }
}

public enum MotionControlHandle: String, CaseIterable, Sendable {
  case body, bottomLeft, bottomRight, topRight, topLeft, left, right, top, bottom, rotation
}
public struct MotionControlGeometry: Sendable {
  public let canvas: CGSize, picture: CGSize, rect: CGRect, transform: Transform
  public init(canvas: CGSize, picture: CGSize, rect: CGRect, transform: Transform) {
    self.canvas = canvas; self.picture = picture; self.rect = rect; self.transform = transform
  }
  public var localRect: CGRect {
    CGRect(x: (canvas.width - picture.width) / 2 + transform.cropLeft,
      y: (canvas.height - picture.height) / 2 + transform.cropBottom,
      width: max(0, picture.width - transform.cropLeft - transform.cropRight),
      height: max(0, picture.height - transform.cropTop - transform.cropBottom))
  }
  public func view(_ p: CGPoint) -> CGPoint {
    MotionViewerGeometry.viewPoint(canvas: MotionViewerGeometry.transformed(p, by: transform, canvas: canvas),
      pictureRect: rect, canvas: canvas)
  }
  public var corners: [CGPoint] {
    let r = localRect
    return [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
      CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)].map(view)
  }
  public var handles: [MotionControlHandle: CGPoint] {
    let c = corners
    func mid(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
    let top = mid(c[2], c[3]), bottom = mid(c[0], c[1])
    let d = CGPoint(x: top.x - bottom.x, y: top.y - bottom.y), length = max(0.001, hypot(d.x, d.y))
    return [.bottomLeft: c[0], .bottomRight: c[1], .topRight: c[2], .topLeft: c[3],
      .left: mid(c[0], c[3]), .right: mid(c[1], c[2]), .top: top, .bottom: bottom,
      .rotation: CGPoint(x: top.x + d.x / length * 26, y: top.y + d.y / length * 26)]
  }
  public func contains(_ p: CGPoint) -> Bool {
    guard let c = MotionViewerGeometry.canvasPoint(view: p, pictureRect: rect, canvas: canvas),
      let local = MotionViewerGeometry.untransformed(c, by: transform, canvas: canvas) else { return false }
    return localRect.contains(local)
  }
  public func hit(_ p: CGPoint, crop: Bool) -> MotionControlHandle? {
    let active: [MotionControlHandle] = crop ? [.left, .right, .top, .bottom] :
      [.rotation, .bottomLeft, .bottomRight, .topRight, .topLeft, .left, .right, .top, .bottom]
    for handle in active where handles[handle].map({ MotionCurveGeometry.hit(p, target: $0, radius: 8) }) == true { return handle }
    return rect.contains(p) && contains(p) ? .body : nil
  }
  public func dragged(handle: MotionControlHandle, start: CGPoint, end: CGPoint, crop: Bool, snapping: Bool) -> Transform {
    guard let a = MotionViewerGeometry.canvasPoint(view: start, pictureRect: rect, canvas: canvas),
      let b = MotionViewerGeometry.canvasPoint(view: end, pictureRect: rect, canvas: canvas) else { return transform }
    var t = transform
    if handle == .body {
      t.x += b.x - a.x; t.y += b.y - a.y
      return snapped(t, enabled: snapping)
    }
    let r = transform.rotation * .pi / 180
    func unrotate(_ p: CGPoint) -> CGPoint { CGPoint(x: cos(r) * p.x + sin(r) * p.y, y: -sin(r) * p.x + cos(r) * p.y) }
    let delta = unrotate(CGPoint(x: b.x - a.x, y: b.y - a.y))
    if crop {
      switch handle {
      case .left: t.cropLeft += delta.x / t.scaleX
      case .right: t.cropRight -= delta.x / t.scaleX
      case .top: t.cropTop -= delta.y / t.scaleY
      case .bottom: t.cropBottom += delta.y / t.scaleY
      default: break
      }
      t.cropLeft = min(max(0, t.cropLeft), max(0, picture.width - t.cropRight - MotionEval.cropResidual(picture.width)))
      t.cropRight = min(max(0, t.cropRight), max(0, picture.width - t.cropLeft - MotionEval.cropResidual(picture.width)))
      t.cropTop = min(max(0, t.cropTop), max(0, picture.height - t.cropBottom - MotionEval.cropResidual(picture.height)))
      t.cropBottom = min(max(0, t.cropBottom), max(0, picture.height - t.cropTop - MotionEval.cropResidual(picture.height)))
      return snappedParameter(t, handle: handle, crop: true, enabled: snapping)
    }
    let center = CGPoint(x: canvas.width / 2 + t.x, y: canvas.height / 2 + t.y)
    let v = unrotate(CGPoint(x: a.x - center.x, y: a.y - center.y))
    let w = unrotate(CGPoint(x: b.x - center.x, y: b.y - center.y))
    switch handle {
    case .rotation:
      var degrees = (atan2(b.y - center.y, b.x - center.x) - atan2(a.y - center.y, a.x - center.x)) * 180 / .pi
      if degrees > 180 { degrees -= 360 }; if degrees < -180 { degrees += 360 }
      t.rotation += degrees
    case .left, .right: if abs(v.x) > 0.001 { t.scaleX *= max(0, w.x / v.x) }
    case .top, .bottom: if abs(v.y) > 0.001 { t.scaleY *= max(0, w.y / v.y) }
    default:
      let length = v.x * v.x + v.y * v.y
      if length > 0.001 {
        let ratio = max(0, (w.x * v.x + w.y * v.y) / length)
        t.scaleX *= ratio; t.scaleY *= ratio
      }
    }
    t.scaleX = min(10, max(0.01, t.scaleX)); t.scaleY = min(10, max(0.01, t.scaleY))
    t.rotation = min(3600, max(-3600, t.rotation))
    return snappedParameter(t, handle: handle, crop: false, enabled: snapping)
  }
  /// Scale/trim edge snaps change the dragged quantity and keep the picture centre fixed.
  /// A tiny probe measures the exact affine edge derivative, also for rotated/nonuniform pictures.
  public func snappedParameter(_ input: Transform, handle: MotionControlHandle, crop: Bool, enabled: Bool) -> Transform {
    guard enabled, handle != .rotation, handle != .body else { return input }
    let step = crop ? 1.0 : 0.001
    func changed(_ t: Transform, by amount: Double) -> Transform {
      var p = t
      if crop {
        switch handle { case .left: p.cropLeft += amount; case .right: p.cropRight += amount
        case .top: p.cropTop += amount; case .bottom: p.cropBottom += amount; default: break }
      } else {
        switch handle { case .left, .right: p.scaleX += amount; case .top, .bottom: p.scaleY += amount
        default: p.scaleX *= 1 + amount; p.scaleY *= 1 + amount }
      }
      return p
    }
    func extents(_ t: Transform) -> [Double] {
      let c = MotionControlGeometry(canvas: canvas, picture: picture, rect: rect, transform: t).corners
      let xs = c.map { Double($0.x) }, ys = c.map { Double($0.y) }
      return [xs.min()!, xs.max()!, ys.min()!, ys.max()!]
    }
    let original = extents(input), probe = extents(changed(input, by: step))
    let targets = [rect.minX, rect.maxX, rect.minY, rect.maxY]
    let choices = original.indices.compactMap { i -> (Double, Double)? in
      let distance = targets[i] - original[i], derivative = (probe[i] - original[i]) / step
      guard abs(distance) <= 8, abs(derivative) > 0.001 else { return nil }
      return (abs(distance), distance / derivative)
    }
    guard let best = choices.min(by: { $0.0 < $1.0 }) else { return input }
    let candidate = changed(input, by: best.1)
    guard candidate.scaleX >= 0.01, candidate.scaleX <= 10, candidate.scaleY >= 0.01, candidate.scaleY <= 10,
      candidate.cropLeft >= 0, candidate.cropRight >= 0, candidate.cropTop >= 0, candidate.cropBottom >= 0,
      candidate.cropLeft + candidate.cropRight <= MotionEval.cropPairLimit(picture.width),
      candidate.cropTop + candidate.cropBottom <= MotionEval.cropPairLimit(picture.height) else { return input }
    return candidate
  }
  /// Snap centre and extremal picture edges in view points. One correction per axis.
  public func snapped(_ input: Transform, enabled: Bool) -> Transform {
    guard enabled, rect.width > 0, rect.height > 0 else { return input }
    var t = input
    let geometry = MotionControlGeometry(canvas: canvas, picture: picture, rect: rect, transform: t)
    let points = geometry.corners
    let xs = points.map(\.x), ys = points.map(\.y)
    let choicesX = [rect.midX - (xs.min()! + xs.max()!) / 2, rect.minX - xs.min()!, rect.maxX - xs.max()!]
    let choicesY = [rect.midY - (ys.min()! + ys.max()!) / 2, rect.minY - ys.min()!, rect.maxY - ys.max()!]
    if let dx = choicesX.filter({ abs($0) <= 8 }).min(by: { abs($0) < abs($1) }) { t.x += dx * canvas.width / rect.width }
    if let dy = choicesY.filter({ abs($0) <= 8 }).min(by: { abs($0) < abs($1) }) { t.y += dy * canvas.height / rect.height }
    return t
  }
  public func operation(item: UUID, handle: MotionControlHandle, start: CGPoint, end: CGPoint,
    crop: Bool, snapping: Bool, project: Project, playhead: Time) throws -> EditOperation {
    let desired = dragged(handle: handle, start: start, end: end, crop: crop, snapping: snapping)
    let sequence = try Editor.current(project)
    let source = MotionModel.find(item, in: sequence)
    let tau = source.flatMap { MotionTime.contentTime(of: $0.id, at: playhead, in: sequence) }
    let t = source.flatMap { clip in tau.map { MoveRows.baseForViewerDrag(desired, item: clip, project: project, at: $0) } } ?? desired
    let paths: [MotionPath]
    if handle == .body { paths = [.positionX, .positionY] }
    else if crop {
      switch handle { case .left: paths = [.cropLeft]; case .right: paths = [.cropRight]
      case .top: paths = [.cropTop]; case .bottom: paths = [.cropBottom]; default: paths = [] }
    } else {
      switch handle { case .rotation: paths = [.rotation]; case .left, .right: paths = [.scaleX]
      case .top, .bottom: paths = [.scaleY]; default: paths = [.scaleX, .scaleY] }
    }
    let adjustedPaths = source?.moves.isEmpty == false && !crop && handle != .body ? Array(Set(paths + [.positionX, .positionY])).sorted { $0.order < $1.order } : paths
    let ops = try adjustedPaths.map { try MotionEdits.set($0.rawValue, $0.toDisplay($0.get(t)),
      items: [item], project: project, playhead: playhead) }
    return .named(crop ? "Crop" : "Transform", .batch(ops))
  }
}
