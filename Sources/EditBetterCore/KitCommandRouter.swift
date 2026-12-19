import CoreFoundation
import CoreGraphics
import CoreText
import Foundation

// WO-06 K7 / KC-01…KC-03, filled by LANE 3 (Night A: every command; the browser has no command).
// The WO-04 dispatcher forwards every name in `names` here. One route = at most one EditOperation = one undo step.
// PARITY (KC-C1): every edit is built by the SAME `KitEdits` builder (or the shared `KitTimelineDrag` helper) the hand
// control calls, so a command and the hand path give byte-identical projects and one undo step each. Units at the
// boundary are UI units (seconds, frames, dB, px, %) and every reply says so in `units`; the router never guesses.

public enum KitRoute {
  case apply(EditOperation, reply: [String: Any])
  case reply([String: Any])
  case error(code: String, message: String)
}
public enum KitCommandRouter {
  public static let readCommands: Set<String> = ["kit_state", "evaluate_audio", "evaluate_alpha", "evaluate_transition"]
  public static let names: Set<String> = readCommands.union([
    "add_transition", "set_transition", "remove_transition", "set_fade", "crossfade_audio",
    "set_volume", "set_volume_key", "move_volume_key", "remove_volume_key", "clear_volume_keys", "add_title", "set_title",
    "set_music_ducking"
  ])
  /// Accepted keys per command (plus the socket envelope). An unknown key refuses the whole command, nothing changed.
  public static let keys: [String: Set<String>] = [
    "kit_state": ["items", "time"],
    "add_transition": ["at", "kind", "color", "direction", "motion", "blur", "amount", "duration", "overlap"],
    "set_transition": ["id", "duration", "kind", "color", "direction", "motion", "blur", "amount", "audio_crossfade", "fade_in_type", "fade_out_type"],
    "remove_transition": ["ids"],
    "set_fade": ["items", "media", "edge", "length", "shape"],
    "crossfade_audio": ["items", "shape"],
    "set_volume": ["items", "db", "mode"],
    "set_volume_key": ["items", "time", "db", "interp"],
    "move_volume_key": ["item", "time", "to", "db"],
    "remove_volume_key": ["items", "time"],
    "clear_volume_keys": ["items"],
    "add_title": ["template", "time", "lane", "duration", "lines", "style"],
    "set_title": ["item", "lines", "font", "size_px", "color", "tracking", "alignment", "position_px", "plate", "bar_color",
                  "background", "build_in", "build_out", "build_in_seconds", "build_out_seconds"],
    "evaluate_audio": ["item", "times"], "evaluate_alpha": ["item", "times"], "evaluate_transition": ["id", "times"],
    "set_music_ducking": ["items", "on", "amount_db", "attack_s", "release_s"],
  ]
  /// KC-03: the typed errors (project untouched). `font_missing` is a WARNING in the reply, never an error.
  public static let errorCodes: Set<String> = [
    "unknown_item", "unknown_transition", "not_adjacent", "no_edit_point", "insufficient_handles", "connected_not_supported",
    "not_audio", "not_video", "not_title", "bad_shape", "bad_build", "overlap_not_tail_to_head", "out_of_bounds",
    "playhead_outside_item", "no_key_at_time", "busy", "read_only", "bad_request", "is_dialogue",
  ]
  /// KC-01: the UI units, echoed in every reply.
  public static let units: [String: String] = [
    "time": "s on the timeline of the open sequence (or HH:MM:SS:FF); writes snap to the nearest project frame",
    "content_time": "s of the clip's own content time (volume keys stick to it)",
    "duration": "s, or \"frames:N\"; whole project frames",
    "length": "s of the fade as it shows on the clip (edge to handle), or \"frames:N\"; null removes it",
    "db": "dB (volume −96 to +12)",
    "gain": "linear (1 = unity); gain_db is the same in dB",
    "blur": "% (0-100 whip, 0-200 zoom_through, 100 = default)",
    "amount": "x zoom at the cut (zoom_through only, 1.2-4, default 2.5)",
    "size_px": "px at the project canvas height (stored as a fraction of it)",
    "position_px": "[x, y] px from the canvas centre, +Y up",
    "tracking": "% of the font size (−50 to 200)",
    "color": "[r, g, b] or [r, g, b, a], 0 to 1, Rec.709-encoded, or \"#rrggbb\"",
    "progress": "0 to 1 across the transition span (frame k of N shows k/N)",
  ]

  struct Refusal: Error { let code: String, message: String }
  static func refuse(_ code: String, _ message: String) -> Refusal { Refusal(code: code, message: message) }

  public static func route(_ request: [String: Any], project: Project, selection: Set<UUID>, editTarget: Time,
                           sequencePath: [UUID], selectedEdge: TimelineHit) -> KitRoute {
    do {
      guard let cmd = request["cmd"] as? String, names.contains(cmd) else {
        throw refuse("bad_request", "Not a kit command: \(request["cmd"] ?? "missing cmd")")
      }
      if let accepted = keys[cmd], let message = CommandKeys.refusal(request, accepted: accepted) { throw refuse("bad_request", message) }
      guard sequencePath == project.timelineHistory else {
        throw refuse("busy", "The open sequence changed while the command was on its way; send it again")
      }
      let context = try Context(request: request, project: project, selection: selection, editTarget: editTarget, selectedEdge: selectedEdge)
      return try context.run(cmd)
    } catch {
      let r = refusal(from: error)
      return .error(code: r.code, message: r.message)
    }
  }
  public static func routeBatchChild(_ request: [String: Any], project: Project, selection: Set<UUID>, editTarget: Time,
                                     sequencePath: [UUID], selectedEdge: TimelineHit) -> KitRoute {
    if let name = request["cmd"] as? String, readCommands.contains(name) {
      return .error(code: "bad_request", message: "Only edit commands can be batched: " + name)
    }
    return route(request, project: project, selection: selection, editTarget: editTarget, sequencePath: sequencePath, selectedEdge: selectedEdge)
  }
  /// The actual dispatcher uses this Core helper; tests exercise the same branch, not a copy.
  public static func batchExternal(_ request: [String: Any], project: Project, selection: Set<UUID>, editTarget: Time,
                                   sequencePath: [UUID], selectedEdge: TimelineHit) throws -> EditOperation? {
    guard let name = request["cmd"] as? String, names.contains(name) else { return nil }
    switch routeBatchChild(request,project:project,selection:selection,editTarget:editTarget,sequencePath:sequencePath,selectedEdge:selectedEdge) {
    case .apply(let op, _): return op
    case .reply(let reply):
      // A valid edit the project already satisfies (`changed:false`) is an empty operation, so the rest of the batch
      // still runs. Any other reply is a read command's answer: still refused.
      if reply["changed"] as? Bool == false { return .batch([]) }
      throw ColorCommandError("bad_request", "Only edit commands can be batched: " + name)
    case .error(let code, let message): throw ColorCommandError(code,message)
    }
  }
  /// The `kit` block of the socket `state` reply: transitions of the open sequence plus kit state of the selection.
  public static func state(project: Project, sequencePath: [UUID], items: [UUID], at: Time) -> [String: Any] {
    do {
      guard sequencePath == project.timelineHistory else { throw refuse("busy", "The open sequence changed") }
      let context = try Context(request: [:], project: project, selection: Set(items), editTarget: at, selectedEdge: .empty)
      return try context.stateBlock(items: items.isEmpty ? nil : items, time: nil)
    } catch {
      let r = refusal(from: error)
      return ["error": ["code": r.code, "message": r.message], "units": units]
    }
  }

  // MARK: - Errors

  static func refusal(from error: Error) -> Refusal {
    if let r = error as? Refusal { return r }
    if let e = error as? MotionEditError { return refuse(e.code, e.description) }
    if let e = error as? ColorCommandError { return refuse(e.code, e.message) }
    let message: String
    if case EditError.invalid(let m) = error { message = m } else { message = String(describing: error) }
    let head = message.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? message
    if errorCodes.contains(head) {
      let rest = message.dropFirst(head.count).drop(while: { $0 == ":" || $0 == " " })
      return refuse(head, rest.isEmpty ? humanText(head) : String(rest))
    }
    let lower = message.lowercased()
    if lower.contains("not adjacent") || lower.contains("lost its") { return refuse("not_adjacent", message) }
    if lower.contains("exceeds the clip") || lower.contains("invalid fade") { return refuse("out_of_bounds", message) }
    if lower.contains("transition endpoints missing") || lower.contains("gap is not") { return refuse("not_adjacent", message) }
    if lower.contains("not a title") { return refuse("not_title", message) }
    if lower.contains("needs exactly two") { return refuse("bad_request", message) }
    return refuse("invalid", message)
  }
  static func humanText(_ code: String) -> String {
    switch code {
    case "unknown_item": return "No such item in the open sequence"
    case "unknown_transition": return "No such transition in the open sequence"
    case "not_audio": return "That item has no audio"
    case "not_video": return "That item has no picture"
    case "not_title": return "That item is not a title"
    case "playhead_outside_item": return "The time is outside the item"
    case "no_key_at_time": return "There is no volume keyframe at that time"
    case "insufficient_handles": return "Not enough extra footage for that transition"
    case "overlap_not_tail_to_head": return "Crossfade needs two clips that overlap tail to head (the first starts earlier and ends inside the second)"
    default: return code
    }
  }

  // MARK: - Context

  struct Context {
    let request: [String: Any], project: Project, selection: Set<UUID>, editTarget: Time, selectedEdge: TimelineHit
    let rate: FrameRate, seq: Sequence
    init(request: [String: Any], project: Project, selection: Set<UUID>, editTarget: Time, selectedEdge: TimelineHit) throws {
      self.request = request; self.project = project; self.selection = selection; self.editTarget = editTarget; self.selectedEdge = selectedEdge
      rate = project.settings.frameRate
      seq = try Editor.current(project)
    }
    var path: [UUID] { project.timelineHistory }

    // MARK: Parsing
    static func number(_ value: Any?) -> Double? {
      guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
      return n.doubleValue.isFinite ? n.doubleValue : nil
    }
    func uuid(_ value: Any?, what: String) throws -> UUID {
      guard let text = value as? String, let id = UUID(uuidString: text) else { throw refuse("bad_request", "\(what) must be an id (uuid string)") }
      return id
    }
    func item(_ id: UUID) throws -> TimelineItem {
      guard let item = MotionModel.find(id, in: seq) else { throw refuse("unknown_item", "No item \(id.uuidString) in the open sequence") }
      return item
    }
    /// "selection", one id, or a list of ids; every id must be an item of the open sequence.
    func items(_ value: Any?, key: String = "items") throws -> [UUID] {
      guard let value else { throw refuse("bad_request", "Missing \(key)") }
      var ids: [UUID] = []
      if let text = value as? String {
        if text == "selection" {
          let ordered = (seq.items + seq.items.flatMap { $0.connected.map(\.item) }).map(\.id).filter { selection.contains($0) }
          guard !ordered.isEmpty else { throw refuse("bad_request", "Nothing is selected") }
          ids = ordered
        } else { ids = [try uuid(text, what: key)] }
      } else if let list = value as? [Any] {
        ids = try list.map { try uuid($0, what: key) }
        guard !ids.isEmpty else { throw refuse("bad_request", "\(key) is empty") }
      } else { throw refuse("bad_request", "\(key) is \"selection\", an id or a list of ids") }
      for id in ids { _ = try item(id) }
      return ids
    }
    /// A timeline time. Writes (`snap`) land on the nearest project frame, an exact half going later.
    func time(_ value: Any?, snap: Bool) throws -> Time {
      if value == nil || value as? String == "playhead" { return editTarget }
      if value is String {
        do { return try ColorCommandRouter.time(value, playhead: editTarget, rate: rate) }
        catch let e as ColorCommandError { throw refuse(e.code, e.message) }
      }
      guard let s = Self.number(value) else { throw refuse("bad_request", "A time is \"playhead\", seconds or HH:MM:SS:FF") }
      guard abs(s) <= 86_400 else { throw refuse("out_of_bounds", "Time must be within 24 hours") }
      if snap {
        let frames = (s * Double(rate.numerator) / Double(rate.denominator) + 0.5 + 1e-9).rounded(.down)
        return try rate.time(Int64(frames))
      }
      return try Time(Int64((s * 120_000).rounded()), 120_000)
    }
    func times(_ value: Any?) throws -> [Time] {
      guard let list = value as? [Any], !list.isEmpty else { throw refuse("bad_request", "times is a list of seconds or HH:MM:SS:FF") }
      guard list.count <= 1000 else { throw refuse("out_of_bounds", "At most 1000 times per call") }
      return try list.map { try time($0, snap: false) }
    }
    /// Seconds or "frames:N", whole project frames.
    func duration(_ value: Any?, minFrames: Int64, maxSeconds: Double, what: String) throws -> Time {
      if let text = value as? String {
        guard text.hasPrefix("frames:"), let n = Int64(text.dropFirst(7)), n >= minFrames, Double(n) * Double(rate.denominator) / Double(rate.numerator) <= maxSeconds else {
          throw refuse("out_of_bounds", "\(what) \"frames:N\" needs N of at least \(minFrames) and at most \(Int(maxSeconds)) s")
        }
        return try rate.time(n)
      }
      guard let seconds = Self.number(value), seconds > 0, seconds <= maxSeconds else {
        throw refuse("out_of_bounds", "\(what) is a number of seconds above 0 and at most \(Int(maxSeconds)), or \"frames:N\"")
      }
      return try ProjectFormat.nearestKitTime(Time(Int64((seconds * 60_000).rounded()), 60_000), to: rate, minimumFrames: minFrames)
    }
    func shape(_ value: Any?) throws -> FadeShape {
      guard let text = value as? String else { throw refuse("bad_shape", "A shape is linear, s_curve, plus_3db or minus_3db") }
      let key = text.lowercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "")
      switch key {
      case "linear": return .linear
      case "s_curve", "scurve": return .sCurve
      case "plus_3db", "+3db", "plus3db", "+3_db": return .plus3dB
      case "minus_3db", "_3db", "minus3db", "−3db", "−3_db": return .minus3dB
      default: throw refuse("bad_shape", "\"\(text)\" is not a shape; use linear, s_curve, plus_3db or minus_3db")
      }
    }
    func bool(_ value: Any?, _ what: String) throws -> Bool {
      guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw refuse("bad_request", "\(what) is true or false") }
      return n.boolValue
    }
    func color(_ value: Any?, count: Set<Int> = [3, 4], what: String = "color") throws -> [Double] {
      if let hex = value as? String, hex.hasPrefix("#"), hex.count == 7, let v = Int(hex.dropFirst(), radix: 16) {
        let rgb = [Double((v >> 16) & 255) / 255, Double((v >> 8) & 255) / 255, Double(v & 255) / 255]
        guard count.contains(3) else { return rgb + [1] }
        return rgb
      }
      guard let list = value as? [Any], count.contains(list.count) else { throw refuse("bad_request", "\(what) is [r, g, b] or [r, g, b, a] (0 to 1) or \"#rrggbb\"") }
      let numbers = list.compactMap { Self.number($0) }
      guard numbers.count == list.count, numbers.allSatisfy({ (0...1).contains($0) }) else { throw refuse("out_of_bounds", "\(what) components are 0 to 1") }
      return numbers
    }
    /// Title colours are stored RGBA.
    func rgba(_ value: Any?) throws -> [Double] { let v = try color(value, count: [3, 4]); return v.count == 3 ? v + [1] : v }
    func uuidString(_ id: UUID?) -> Any { id.map { $0.uuidString } ?? NSNull() }
    func seconds(_ t: Time) -> Double { MotionTime.seconds(t) }

    // MARK: Dispatch
    func run(_ cmd: String) throws -> KitRoute {
      switch cmd {
      case "kit_state":
        var requested: [UUID]?
        if let value = request["items"] { requested = try items(value) }
        let at = request["time"] == nil ? nil : try time(request["time"], snap: false)
        return .reply(try stateBlock(items: requested, time: at))
      case "add_transition": return try addTransition()
      case "set_transition": return try setTransition()
      case "remove_transition": return try removeTransition()
      case "set_fade": return try setFade()
      case "crossfade_audio": return try crossfadeAudio()
      case "set_volume": return try setVolume()
      case "set_volume_key": return try setVolumeKey()
      case "move_volume_key": return try moveVolumeKey()
      case "remove_volume_key": return try removeVolumeKey()
      case "clear_volume_keys": return try clearVolumeKeys()
      case "set_music_ducking": return try setMusicDucking()
      case "add_title": return try addTitle()
      case "set_title": return try setTitle()
      case "evaluate_audio": return try evaluateAudio()
      case "evaluate_alpha": return try evaluateAlpha()
      case "evaluate_transition": return try evaluateTransition()
      default: throw refuse("bad_request", "Not a kit command: \(cmd)")
      }
    }
    func applied(_ op: EditOperation?, _ reply: [String: Any]) -> KitRoute {
      var out = reply; out["units"] = KitCommandRouter.units
      guard let op else { out["changed"] = false; return .reply(out) }
      out["changed"] = true
      return .apply(op, reply: out)
    }

    // MARK: Transitions
    struct Preset {
      var kind: TransitionKind, color: [Double]?, direction: TransitionDirection?, motion: TransitionMotion, blur: Double
      var amount = TransitionZoom.defaultAmount
    }
    func direction(_ value: Any?) throws -> TransitionDirection {
      guard let text = value as? String, let d = TransitionDirection(rawValue: text.lowercased()) else { throw refuse("bad_request", "direction is left, right, up or down") }
      return d
    }
    /// kind (+ params) into a full preset. Slide, push and whip need a direction; a dip needs its colour.
    func preset(kind text: String?, from old: Transition?) throws -> Preset {
      var p = Preset(kind: old?.kind ?? .crossDissolve, color: old?.color, direction: old?.direction, motion: old?.motion ?? .smooth, blur: old?.whipBlur ?? 1,
                     amount: old?.amount ?? TransitionZoom.defaultAmount)
      if let text {
        let key = text.lowercased().replacingOccurrences(of: " ", with: "_")
        let target: Preset
        switch key {
        case "cross_dissolve", "dissolve": target = Preset(kind: .crossDissolve, color: nil, direction: nil, motion: .smooth, blur: 1)
        case "dip_to_black", "dip": target = Preset(kind: .dipToColor, color: [0, 0, 0], direction: nil, motion: .smooth, blur: 1)
        case "dip_to_white": target = Preset(kind: .dipToColor, color: [1, 1, 1], direction: nil, motion: .smooth, blur: 1)
        case "dip_to_color": target = Preset(kind: .dipToColor, color: nil, direction: nil, motion: .smooth, blur: 1)
        case "slide": target = Preset(kind: .slide, color: nil, direction: nil, motion: .smooth, blur: 1)
        case "push": target = Preset(kind: .push, color: nil, direction: nil, motion: .smooth, blur: 1)
        case "whip": target = Preset(kind: .push, color: nil, direction: nil, motion: .whip, blur: 1)
        case "zoom_through", "zoom": target = Preset(kind: .zoomThrough, color: nil, direction: nil, motion: .smooth, blur: 1)
        default: throw refuse("bad_request", "kind is cross_dissolve, dip_to_black, dip_to_white, dip_to_color, slide, push, whip or zoom_through")
        }
        // A kind change starts from that kind's own parameters; only a same-kind restatement keeps the old ones.
        let same = old != nil && old!.kind == target.kind && (target.kind != .push || (old!.motion == target.motion))
        if !same {
          p = target
          // slide ⇄ push ⇄ whip keep their direction when the request names none.
          let moving: Set<TransitionKind> = [.slide, .push]
          if moving.contains(target.kind), let old, moving.contains(old.kind) { p.direction = old.direction }
        } else if target.kind == .dipToColor, key != "dip_to_color" { p.color = target.color }
        if key == "whip" { p.motion = .whip }
      }
      if let value = request["color"] { p.color = try color(value, count: [3], what: "color") }
      if let value = request["direction"] { p.direction = try direction(value) }
      if let value = request["motion"] {
        guard let m = (value as? String).flatMap({ TransitionMotion(rawValue: $0) }) else { throw refuse("bad_request", "motion is smooth or whip") }
        p.motion = m
      }
      if let value = request["blur"] {
        if p.kind == .zoomThrough {
          guard let percent = Self.number(value), (0...200).contains(percent) else { throw refuse("out_of_bounds", "blur is 0 to 200 (percent) for zoom_through") }
          p.blur = percent / 100
        } else {
          guard let percent = Self.number(value), (0...100).contains(percent) else { throw refuse("out_of_bounds", "blur is 0 to 100 (percent)") }
          p.blur = percent / 100
        }
      }
      if let value = request["amount"] {
        guard p.kind == .zoomThrough else { throw refuse("bad_request", "amount is for zoom_through only") }
        guard let x = Self.number(value), TransitionZoom.amountRange.contains(x) else { throw refuse("out_of_bounds", "amount is 1.2 to 4 (x zoom at the cut)") }
        p.amount = x
      }
      switch p.kind {
      case .dipToColor: guard p.color != nil else { throw refuse("bad_request", "dip_to_color needs a color") }
      case .slide, .push: guard p.direction != nil else { throw refuse("bad_request", "slide, push and whip need a direction (left, right, up or down)") }
      case .crossDissolve, .zoomThrough: break
      }
      if p.kind != .dipToColor { if request["color"] != nil { throw refuse("bad_request", "color is for dips only") }; p.color = nil }
      if p.kind != .slide && p.kind != .push { if request["direction"] != nil { throw refuse("bad_request", "direction is for slide, push and whip only") }; p.direction = nil }
      if p.kind != .push { if request["motion"] as? String == "whip" { throw refuse("bad_request", "whip is a push") }; p.motion = .smooth }
      if p.motion == .smooth && p.kind != .zoomThrough { if request["blur"] != nil { throw refuse("bad_request", "blur is for whip and zoom_through only") }; p.blur = 1 }
      if p.kind != .zoomThrough { p.amount = TransitionZoom.defaultAmount }
      return p
    }
    func defaultTransitionDuration(motion: TransitionMotion = .smooth, kind: TransitionKind = .crossDissolve) throws -> Time {
      // The hand path (Cmd+T) reads the same preference through the same function, so both always agree.
      KitPreferences.defaultTransitionDuration(rate: rate, motion: motion, kind: kind)
    }
    func targets() throws -> [EditRef] {
      let at = request["at"] ?? "selection"
      if let dict = at as? [String: Any] {
        guard Set(dict.keys) == ["edit"], let pair = dict["edit"] as? [Any], pair.count == 2 else { throw refuse("bad_request", "at is \"selection\", \"nearest\" or {\"edit\": [outgoing_id | null, incoming_id | null]}") }
        func side(_ v: Any) throws -> UUID? { v is NSNull ? nil : try uuid(v, what: "edit") }
        let ref = EditRef(sequencePath: path, outgoing: try side(pair[0]), incoming: try side(pair[1]))
        guard ref.outgoing != nil || ref.incoming != nil else { throw refuse("bad_request", "An edit needs at least one clip") }
        for id in [ref.outgoing, ref.incoming].compactMap({ $0 }) { _ = try item(id) }
        _ = try TransitionGeometry.endpoints(Transition(outgoing: ref.outgoing, incoming: ref.incoming, duration: rate.time(2)), in: seq)
        return [ref]
      }
      guard let mode = at as? String, mode == "selection" || mode == "nearest" else {
        throw refuse("bad_request", "at is \"selection\", \"nearest\" or {\"edit\": [outgoing_id | null, incoming_id | null]}")
      }
      let context = mode == "nearest"
        ? EditContext(project: project, selection: [], playhead: editTarget)
        : EditContext(project: project, selection: selection, playhead: editTarget, edge: selectedEdge)
      return try KitEdits.transitionTargets(context: context)
    }
    func addTransition() throws -> KitRoute {
      let p = try preset(kind: request["kind"] as? String ?? (request["kind"] == nil ? nil : "?"), from: nil)
      let length = request["duration"] == nil ? try defaultTransitionDuration(motion: p.motion, kind: p.kind) : try duration(request["duration"], minFrames: 2, maxSeconds: 30, what: "duration")
      var choice = TransitionPlan.Choice.no
      if let value = request["overlap"] {
        guard let text = value as? String, let c = TransitionPlan.Choice(rawValue: text) else { throw refuse("bad_request", "overlap is \"no\", \"trim\" or \"shorter\"") }
        choice = c
      }
      let refs = try targets()
      let plan = try KitEdits.addTransitions(refs, kind: p.kind, duration: length, color: p.color, direction: p.direction, motion: p.motion, whipBlur: p.blur, amount: p.amount, project: project)
      if choice == .no, !plan.short.isEmpty {
        let lines = plan.short.map { r -> String in
          var parts: [String] = []
          if r.tailShortfallFrames > 0 { parts.append("\(r.tailShortfallFrames) frames short at the tail of \(r.edit.outgoing?.uuidString ?? "-")") }
          if r.headShortfallFrames > 0 { parts.append("\(r.headShortfallFrames) frames short at the head of \(r.edit.incoming?.uuidString ?? "-")") }
          if parts.isEmpty { parts.append("no room next to its neighbouring transition") }
          return "edit [\(r.edit.outgoing?.uuidString ?? "null"), \(r.edit.incoming?.uuidString ?? "null")]: " + parts.joined(separator: ", ")
        }
        throw refuse("insufficient_handles", "Not enough extra footage for \(plan.short.count) of \(plan.requests.count) transitions (\(lines.joined(separator: "; "))). Nothing was changed. Send overlap: \"trim\" (shortens the timeline by \(Timecode.format(plan.shortening, rate: rate))) or overlap: \"shorter\".")
      }
      let op = try plan.operation(choice)
      let edits: [[String: Any]] = plan.requests.map { r in [
        "outgoing": uuidString(r.edit.outgoing), "incoming": uuidString(r.edit.incoming),
        "fits": r.fits, "available_frames": TransitionGeometry.frames(r.available, rate: rate),
        "head_shortfall_frames": r.headShortfallFrames, "tail_shortfall_frames": r.tailShortfallFrames,
      ] }
      return applied(op, ["edits": edits, "overlap": choice.rawValue, "duration_frames": TransitionGeometry.frames(length, rate: rate), "duration_s": seconds(length)])
    }
    func setTransition() throws -> KitRoute {
      let id = try uuid(request["id"], what: "id")
      guard let old = seq.transitions.first(where: { $0.id == id }) else { throw refuse("unknown_transition", "No transition \(id.uuidString) in the open sequence") }
      var t = old
      let touchesPreset = request["kind"] != nil || request["color"] != nil || request["direction"] != nil || request["motion"] != nil || request["blur"] != nil
        || request["amount"] != nil
      if touchesPreset {
        guard request["kind"] == nil || request["kind"] is String else { throw refuse("bad_request", "kind is a name") }
        let p = try preset(kind: request["kind"] as? String, from: old)
        t.kind = p.kind; t.color = p.color; t.direction = p.direction; t.motion = p.motion; t.whipBlur = p.blur; t.amount = p.amount
      }
      if request["duration"] != nil { t.duration = try duration(request["duration"], minFrames: 2, maxSeconds: 30, what: "duration") }
      if let v = request["audio_crossfade"] { t.audioCrossfade = try bool(v, "audio_crossfade") }
      if let v = request["fade_in_type"] { t.fadeInType = try shape(v) }
      if let v = request["fade_out_type"] { t.fadeOutType = try shape(v) }
      let op = try KitEdits.setTransition(id, transition: t, project: project)
      return applied(op, ["id": id.uuidString, "duration_frames": TransitionGeometry.frames(t.duration, rate: rate), "duration_s": seconds(t.duration)])
    }
    func removeTransition() throws -> KitRoute {
      var ids: [UUID]
      if let list = request["ids"] as? [Any] { ids = try list.map { try uuid($0, what: "ids") } }
      else if request["ids"] is String { ids = [try uuid(request["ids"], what: "ids")] }
      else { throw refuse("bad_request", "ids is a transition id or a list of them") }
      guard !ids.isEmpty else { throw refuse("bad_request", "ids is empty") }
      for id in ids where !seq.transitions.contains(where: { $0.id == id }) { throw refuse("unknown_transition", "No transition \(id.uuidString) in the open sequence") }
      ids = Array(Set(ids))
      return applied(try KitEdits.removeTransitions(Set(ids), project: project), ["removed": ids.map(\.uuidString).sorted()])
    }

    // MARK: Fades
    func setFade() throws -> KitRoute {
      let ids = try items(request["items"])
      guard let mediaText = request["media"] as? String, let media = FadeMedia(rawValue: mediaText) else { throw refuse("bad_request", "media is \"audio\" or \"video\"") }
      guard let edgeText = request["edge"] as? String, let edge = FadeEdge(rawValue: edgeText) else { throw refuse("bad_request", "edge is \"in\" or \"out\"") }
      for id in ids {
        let it = try item(id)
        if media == .audio, !KitEdits.hasAudio(it) { throw refuse("not_audio", "\(it.name) has no audio") }
        if media == .video, !MotionModel.isPicture(it, in: project) { throw refuse("not_video", "\(it.name) has no picture") }
      }
      let shapeValue = request["shape"] == nil ? nil : try shape(request["shape"])
      let change: KitTimelineDrag.FadeChange
      if request.keys.contains("length") {
        if request["length"] is NSNull {
          if shapeValue != nil { throw refuse("bad_request", "length null removes the fade; shape has nothing to apply to") }
          change = .visibleLength(nil, shape: nil)
        } else { change = .visibleLength(try duration(request["length"], minFrames: 1, maxSeconds: 600, what: "length"), shape: shapeValue) }
      } else if let shapeValue { change = .shape(shapeValue) }
      else { throw refuse("bad_request", "set_fade needs length (seconds, or null to remove) and/or shape") }
      let op = try KitTimelineDrag.fadeOperation(project: project, items: Set(ids), media: media, edge: edge, change: change)
      var reply: [String: Any] = ["items": ids.map(\.uuidString), "media": mediaText, "edge": edgeText]
      let suspended = ids.filter { TransitionGeometry.suspendedEdges($0, in: seq).contains(edge == .in ? .head : .tail) }
      if !suspended.isEmpty {
        reply["warnings"] = [["code": "edge_has_transition", "message": "That edge carries a transition, so the fade is stored but not applied until the transition is removed.", "items": suspended.map(\.uuidString)]]
      }
      return applied(op, reply)
    }
    func crossfadeAudio() throws -> KitRoute {
      let ids = try items(request["items"])
      guard ids.count == 2 else { throw refuse("bad_request", "crossfade_audio needs exactly two clips") }
      let shapeValue = request["shape"] == nil ? FadeShape.sCurve : try shape(request["shape"])
      return applied(try KitEdits.crossfade(items: Set(ids), shape: shapeValue, project: project), ["items": ids.map(\.uuidString)])
    }

    // MARK: Volume
    func setVolume() throws -> KitRoute {
      let ids = try items(request["items"])
      guard let db = Self.number(request["db"]) else { throw refuse("bad_request", "db is a number of dB") }
      guard KitValidation.volumeRange.contains(db) else { throw refuse("out_of_bounds", "db is −96 to +12") }
      var mode = MotionSetMode.auto
      if let value = request["mode"] { guard let m = (value as? String).flatMap({ MotionSetMode(rawValue: $0) }) else { throw refuse("bad_request", "mode is \"auto\" or \"static\"") }; mode = m }
      for id in ids where !KitEdits.hasAudio(try item(id)) { throw refuse("not_audio", "\(try item(id).name) has no audio") }
      return applied(try KitEdits.setVolume(Set(ids), db: db, at: editTarget, mode: mode, project: project), ["items": ids.map(\.uuidString), "db": db, "mode": mode.rawValue])
    }
    func setVolumeKey() throws -> KitRoute {
      let ids = try items(request["items"])
      let at = try time(request["time"], snap: true)
      var db: Double?
      if let value = request["db"] { guard let d = Self.number(value), KitValidation.volumeRange.contains(d) else { throw refuse("out_of_bounds", "db is −96 to +12") }; db = d }
      var interp: KeyInterp?
      if let value = request["interp"] { guard let i = (value as? String).flatMap({ KeyInterp(rawValue: $0) }) else { throw refuse("bad_request", "interp is linear, smooth or hold") }; interp = i }
      for id in ids where !KitEdits.hasAudio(try item(id)) { throw refuse("not_audio", "\(try item(id).name) has no audio") }
      var content: [String: Any] = [:]
      for id in ids { if let t = MotionTime.placement(of: id, in: seq)?.content(at: at) { content[id.uuidString] = seconds(t) } }
      return applied(try KitEdits.setVolumeKey(Set(ids), at: at, db: db, interp: interp, project: project),
                     ["items": ids.map(\.uuidString), "time": seconds(at), "content_time": content])
    }
    /// The twin of dragging a key on the timeline: `time` names the key (its timeline time), `to` is where it goes (whole frames,
    /// never past a neighbour or off the clip), `db` optionally its new value. At least one of `to` and `db` is required.
    func moveVolumeKey() throws -> KitRoute {
      let id = try uuid(request["item"], what: "item")
      guard KitEdits.hasAudio(try item(id)) else { throw refuse("not_audio", "\(try item(id).name) has no audio") }
      let from = try time(request["time"], snap: true)
      guard request["to"] != nil || request["db"] != nil else { throw refuse("bad_request", "move_volume_key needs `to` (a new time), `db` (a new value) or both") }
      var db: Double?
      if let value = request["db"] { guard let d = Self.number(value), KitValidation.volumeRange.contains(d) else { throw refuse("out_of_bounds", "db is −96 to +12") }; db = d }
      // The key as stored: its own timeline time (never snapped to the frame grid) and the clip's visible range, which the hand drag
      // also clamps to (first frame to last frame).
      guard let placement = MotionTime.placement(of: id, in: seq), let tauFrom = placement.content(at: from),
        case .asset(let clip) = try item(id).content, let keys = clip.volumeKeys,
        let index = MotionEdits.nearestKey(keys, to: tauFrom, rate: rate), let stored = placement.timeline(at: keys[index].time)
      else { throw refuse("no_key_at_time", "No volume keyframe at that time") }
      let moving = request["to"] != nil
      let to = moving ? try time(request["to"], snap: true) : stored
      if moving {
        let last = try placement.visibleEnd - rate.frame
        guard to >= placement.visibleStart, to <= last else { throw refuse("out_of_bounds", "A keyframe stays on its clip: the new time must be between the clip's first and last frame") }
      }
      return applied(try KitEdits.moveVolumeKey(id, from: moving ? from : stored, to: to, db: db, exact: !moving, project: project),
                     ["item": id.uuidString, "time": seconds(moving ? from : stored), "to": seconds(to)])
    }
    func removeVolumeKey() throws -> KitRoute {
      let ids = try items(request["items"])
      let at = try time(request["time"], snap: true)
      return applied(try KitEdits.removeVolumeKey(Set(ids), at: at, project: project), ["items": ids.map(\.uuidString), "time": seconds(at)])
    }
    func clearVolumeKeys() throws -> KitRoute {
      let ids = try items(request["items"])
      return applied(try KitEdits.clearVolumeKeys(Set(ids), project: project), ["items": ids.map(\.uuidString)])
    }

    /// FX-DUCK: `on` false turns it off; otherwise the given numbers replace the clip's (or the defaults' when it had none).
    func setMusicDucking() throws -> KitRoute {
      let ids = try items(request["items"])
      let on = try bool(request["on"] ?? NSNumber(value: true), "on")
      var setting = KitEdits.duckingToggle(ids, on: on, project: project)
      if on, var s = setting {
        if let v = request["amount_db"] { guard let n = Self.number(v) else { throw refuse("bad_request", "amount_db is a number of dB") }; s.amountDB = n }
        if let v = request["attack_s"] { guard let n = Self.number(v) else { throw refuse("bad_request", "attack_s is a number of seconds") }; s.attack = n }
        if let v = request["release_s"] { guard let n = Self.number(v) else { throw refuse("bad_request", "release_s is a number of seconds") }; s.release = n }
        setting = s
      } else if !on, ["amount_db", "attack_s", "release_s"].contains(where: { request[$0] != nil }) {
        throw refuse("bad_request", "on:false turns ducking off; the other numbers have nothing to apply to")
      }
      var reply: [String: Any] = ["items": ids.map(\.uuidString), "on": on]
      if on, let setting { reply["amount_db"] = setting.amountDB; reply["attack_s"] = setting.attack; reply["release_s"] = setting.release }
      let op = try KitEdits.setDucking(Set(ids), setting, project: project)
      if on {
        // Never silently unducked: speech the ducking can't hear is named in the reply.
        var after = project; if let op { var e = try Editor(project); try e.apply(op); after = e.project }
        let warnings = MusicDuckingPlan.warnings(project: after, sequencePath: path)
        if !warnings.isEmpty { reply["warnings"] = warnings.map { ["code": "no_transcript", "message": $0] } }
      }
      return applied(op, reply)
    }

    // MARK: Titles
    func canvas() -> (w: Double, h: Double) { (Double(project.settings.width), Double(project.settings.height)) }
    /// Resolves a requested font name. Returns the (family, PostScript) to store plus whether this Mac has it.
    static func resolveFont(_ name: String) -> (family: String, postScript: String, installed: Bool) {
      let font = CTFontCreateWithName(name as CFString, 12, nil)
      let ps = CTFontCopyPostScriptName(font) as String, family = CTFontCopyFamilyName(font) as String
      if ps.caseInsensitiveCompare(name) == .orderedSame { return (family, ps, true) }
      if family.caseInsensitiveCompare(name) == .orderedSame { return (family, ps, true) }
      return (name, name, false)
    }
    func lineFonts(_ line: inout TitleLine, font: String, warnings: inout [[String: Any]]) {
      let resolved = Self.resolveFont(font)
      line.fontFamily = resolved.family; line.fontPostScript = resolved.postScript
      if !resolved.installed { warnings.append(["code": "font_missing", "message": "Font '\(font)' is not installed on this Mac; showing Sora"]) }
    }
    /// The one place that turns the title parameters into a TitleContent (add_title style and set_title share it).
    func applyTitle(_ p: [String: Any], to content: inout TitleContent, warnings: inout [[String: Any]]) throws {
      let c = canvas()
      func percent(_ key: String) -> Double? { Self.number(p[key]) }
      if let value = p["lines"] {
        guard let list = value as? [Any], (1...4).contains(list.count) else { throw refuse("bad_request", "lines is 1 to 4 lines (strings or {text, font, size_px, color, tracking})") }
        var next: [TitleLine] = []
        for (i, entry) in list.enumerated() {
          var line = content.lines.indices.contains(i) ? content.lines[i] : content.lines.last!
          if let text = entry as? String { line.text = text }
          else if let dict = entry as? [String: Any] {
            if let unknown = Set(dict.keys).subtracting(["text", "font", "size_px", "color", "tracking"]).sorted().first { throw refuse("bad_request", "A line doesn't use \"\(unknown)\"") }
            if let text = dict["text"] { guard let s = text as? String else { throw refuse("bad_request", "text is a string") }; line.text = s }
            if let font = dict["font"] { guard let s = font as? String else { throw refuse("bad_request", "font is a name") }; lineFonts(&line, font: s, warnings: &warnings) }
            if let px = dict["size_px"] { guard let v = Self.number(px), v > 0, v <= c.h * 2 else { throw refuse("out_of_bounds", "size_px is above 0 and at most twice the canvas height") }; line.size = v / c.h }
            if let col = dict["color"] { line.color = try rgba(col) }
            if let tr = dict["tracking"] { guard let v = Self.number(tr), (-50...200).contains(v) else { throw refuse("out_of_bounds", "tracking is −50 to 200 (percent)") }; line.tracking = v }
          } else { throw refuse("bad_request", "Each line is a string or an object") }
          next.append(line)
        }
        content.lines = next
      }
      if let font = p["font"] { guard let s = font as? String else { throw refuse("bad_request", "font is a name") }; for i in content.lines.indices { lineFonts(&content.lines[i], font: s, warnings: &warnings) } }
      if let px = p["size_px"] { guard let v = Self.number(px), v > 0, v <= c.h * 2 else { throw refuse("out_of_bounds", "size_px is above 0 and at most twice the canvas height") }; for i in content.lines.indices { content.lines[i].size = v / c.h } }
      if let col = p["color"] { let v = try rgba(col); for i in content.lines.indices { content.lines[i].color = v } }
      if let tr = percent("tracking") { guard (-50...200).contains(tr) else { throw refuse("out_of_bounds", "tracking is −50 to 200 (percent)") }; for i in content.lines.indices { content.lines[i].tracking = tr } }
      else if p["tracking"] != nil { throw refuse("bad_request", "tracking is a number") }
      if let a = p["alignment"] { guard let s = a as? String, ["left", "center", "right"].contains(s) else { throw refuse("bad_request", "alignment is left, center or right") }; content.alignment = s }
      if let pos = p["position_px"] {
        guard let list = pos as? [Any], list.count == 2, let x = Self.number(list[0]), let y = Self.number(list[1]), abs(x) <= c.w * 2, abs(y) <= c.h * 2 else { throw refuse("out_of_bounds", "position_px is [x, y] pixels from the canvas centre") }
        content.position = [x / c.w, y / c.h]
      }
      if let v = p["plate"] { content.plate = try bool(v, "plate") }
      if let v = p["bar_color"] { content.barColor = v is NSNull ? nil : try rgba(v) }
      if let v = p["background"] { content.background = v is NSNull ? nil : try rgba(v) }
      func build(_ key: String) throws -> TitleBuild? {
        guard let v = p[key] else { return nil }
        guard let s = v as? String, let b = TitleBuild(rawValue: s) else { throw refuse("bad_build", "\(key) is none, fade or bar_wipe") }
        return b
      }
      if let b = try build("build_in") { content.buildIn = b }
      if let b = try build("build_out") { content.buildOut = b }
      for (key, set) in [("build_in_seconds", 0), ("build_out_seconds", 1)] {
        guard let v = p[key] else { continue }
        guard let s = Self.number(v), (0...5).contains(s) else { throw refuse("out_of_bounds", "\(key) is 0 to 5 seconds") }
        if set == 0 { content.buildInSeconds = s } else { content.buildOutSeconds = s }
      }
    }
    func addTitle() throws -> KitRoute {
      guard let name = request["template"] as? String, let template = TitleTemplate(rawValue: name) else { throw refuse("bad_request", "template is basic, lower_third or card") }
      var content = TitleTemplates.make(template)
      var warnings: [[String: Any]] = []
      var params: [String: Any] = request["style"] as? [String: Any] ?? [:]
      if request["style"] != nil && !(request["style"] is [String: Any]) { throw refuse("bad_request", "style is an object") }
      let allowed: Set<String> = ["lines", "font", "size_px", "color", "tracking", "alignment", "position_px", "plate", "bar_color", "background", "build_in", "build_out", "build_in_seconds", "build_out_seconds"]
      if let unknown = Set(params.keys).subtracting(allowed).sorted().first { throw refuse("bad_request", "style doesn't use \"\(unknown)\"") }
      if let lines = request["lines"] { params["lines"] = lines }
      try applyTitle(params, to: &content, warnings: &warnings)
      let at = try time(request["time"], snap: true)
      let length = request["duration"] == nil ? nil : try duration(request["duration"], minFrames: 1, maxSeconds: 3600, what: "duration")
      var lane: Int?
      if let value = request["lane"] {
        guard let n = Self.number(value), n == n.rounded(), n >= 1, n <= 99 else { throw refuse("out_of_bounds", "lane is a whole number from 1 (titles connect above the storyline)") }
        lane = Int(n)
      }
      let (op, id) = try KitEdits.addTitle(template: template, at: at, lane: lane, duration: length, content: content, project: project)
      var reply: [String: Any] = ["item": id.uuidString, "time": seconds(try rate.floor(at)), "template": name]
      if !warnings.isEmpty { reply["warnings"] = warnings }
      return applied(op, reply)
    }
    func setTitle() throws -> KitRoute {
      let id = try uuid(request["item"], what: "item")
      let target = try item(id)
      guard case .title(var content) = target.content else { throw refuse("not_title", "\(target.name) is not a title") }
      var warnings: [[String: Any]] = []
      try applyTitle(request, to: &content, warnings: &warnings)
      var reply: [String: Any] = ["item": id.uuidString]
      if !warnings.isEmpty { reply["warnings"] = warnings }
      return applied(try KitEdits.setTitle(id, content: content, project: project), reply)
    }

    // MARK: Evaluation (the SAME functions the renderers use)
    func envelope(for id: UUID) throws -> (AudioEnvelope, MotionTime.Placement) {
      let it = try item(id)
      guard KitEdits.hasAudio(it) else { throw refuse("not_audio", "\(it.name) has no audio") }
      guard let place = MotionTime.placement(of: id, in: seq) else { throw refuse("unknown_item", "No item \(id.uuidString) in the open sequence") }
      var ramps: [TransitionRamp] = []
      for t in seq.transitions where t.outgoing == id || t.incoming == id { ramps += try TransitionGeometry.ramps(t, in: seq, rate: rate, itemID: id) }
      var env = AudioEnvelope.make(item: it, itemStart: place.fullStart, itemEnd: try place.fullStart + it.duration, contentStart: place.contentAtFullStart,
                                   ramps: ramps, suspendedEdges: TransitionGeometry.suspendedEdges(id, in: seq), project: project)
      // FX-DUCK: the derived dip, from the same plan the renderers build.
      if case .asset(let clip) = it.content, clip.ducking?.on == true {
        env.duck = try RenderPlan.make(project, sequencePath: path).segments.first { $0.itemID == id }?.envelope.duck
      }
      return (env, place)
    }
    func audioFactors(_ id: UUID, at t: Time) throws -> [String: Any] {
      let (env, place) = try envelope(for: id)
      let gain = env.gain(atTimelineTime: t)
      var volumeDB = env.volumeDB
      if let keys = env.volumeKeys, !keys.isEmpty, let tau = place.content(at: t) { volumeDB = MotionEval.value(keys, at: tau) }
      let fades = FadeMath.gain(env.audioFades, start: env.itemStart, end: env.itemEnd, at: t, suspended: env.suspendedEdges)
      var ramp = 1.0; for r in env.ramps { ramp *= r.gain(at: t) }
      let gainDB: Any = gain > 0 ? 20 * log10(gain) : NSNull()   // silence has no finite dB
      return ["time": seconds(t), "gain": gain, "gain_db": gainDB,
              "factors": ["volume_db": volumeDB, "volume": pow(10, AudioVolume.clamp(volumeDB) / 20), "fades": fades, "transition": ramp,
                          "ducking": env.duck?.gain(at: seconds(t)) ?? 1],
              "inside": place.contains(t)]
    }
    func evaluateAudio() throws -> KitRoute {
      let id = try uuid(request["item"], what: "item")
      let ts = try times(request["times"])
      let rows = try ts.map { try audioFactors(id, at: $0) }
      return .reply(["item": id.uuidString, "values": rows, "units": KitCommandRouter.units])
    }
    func alphaFactors(_ id: UUID, at t: Time) throws -> [String: Any] {
      let it = try item(id)
      guard MotionModel.isPicture(it, in: project) else { throw refuse("not_video", "\(it.name) has no picture") }
      guard let place = MotionTime.placement(of: id, in: seq) else { throw refuse("unknown_item", "No item \(id.uuidString) in the open sequence") }
      let edges = TransitionGeometry.suspendedEdges(id, in: seq)
      let tau = place.content(at: t) ?? place.visibleContentStart
      let opacity = min(1, max(0, MotionEval.state(it, at: tau).opacity))
      let fade = FadeMath.gain(it.videoFades, start: place.visibleStart, end: place.visibleEnd, at: t, suspended: edges)
      var build = 1.0
      var factors: [String: Any] = [:]
      if case .title(let title) = it.content {
        let f = TitleBuildMath.factors(title, elapsed: MotionTime.seconds(t, minus: place.visibleStart), remaining: MotionTime.seconds(place.visibleEnd, minus: t))
        build = f.alpha; factors["build_bar"] = f.bar; factors["build_reveal"] = f.reveal
      }
      factors["opacity"] = opacity; factors["video_fade"] = fade; factors["build"] = build
      return ["time": seconds(t), "alpha": opacity * fade * build, "factors": factors, "inside": place.contains(t)]
    }
    func evaluateAlpha() throws -> KitRoute {
      let id = try uuid(request["item"], what: "item")
      let rows = try times(request["times"]).map { try alphaFactors(id, at: $0) }
      return .reply(["item": id.uuidString, "values": rows, "units": KitCommandRouter.units])
    }
    func evaluateTransition() throws -> KitRoute {
      let id = try uuid(request["id"], what: "id")
      guard let t = seq.transitions.first(where: { $0.id == id }) else { throw refuse("unknown_transition", "No transition \(id.uuidString) in the open sequence") }
      let span = try TransitionGeometry.span(t, in: seq, rate: rate)
      let rows: [[String: Any]] = try times(request["times"]).map { at in
        let p = try span.progress(at: at)
        return ["time": seconds(at), "progress": min(1, max(0, p)), "inside": at >= span.start && at < span.end]
      }
      return .reply(["id": id.uuidString, "values": rows, "span_start": seconds(span.start), "span_end": seconds(span.end), "edit": seconds(span.edit), "units": KitCommandRouter.units])
    }

    // MARK: State
    func fadeInfo(_ fade: Fade?) -> Any {
      guard let fade else { return NSNull() }
      let visible = (try? fade.length - fade.hidden) ?? fade.length
      return ["length_s": seconds(fade.length), "hidden_s": seconds(fade.hidden), "visible_s": seconds(visible), "shape": fade.shape.rawValue]
    }
    func titleInfo(_ title: TitleContent) -> [String: Any] {
      let c = canvas()
      var info: [String: Any] = [
        "template": title.template.rawValue, "alignment": title.alignment, "position_px": [title.position[0] * c.w, title.position[1] * c.h],
        "plate": title.plate, "build_in": title.buildIn.rawValue, "build_out": title.buildOut.rawValue,
        "build_in_seconds": title.buildInSeconds, "build_out_seconds": title.buildOutSeconds,
        "lines": title.lines.map { ["text": $0.text, "font_family": $0.fontFamily, "font_postscript": $0.fontPostScript, "size_px": $0.size * c.h, "color": $0.color, "tracking": $0.tracking] as [String: Any] },
      ]
      if let bar = title.barColor { info["bar_color"] = bar }
      if let bg = title.background { info["background"] = bg }
      return info
    }
    func itemInfo(_ it: TimelineItem) -> [String: Any] {
      var info: [String: Any] = ["id": it.id.uuidString, "name": it.name]
      let place = MotionTime.placement(of: it.id, in: seq)
      if let place { info["start_s"] = seconds(place.visibleStart); info["end_s"] = seconds(place.visibleEnd) }
      let edges = TransitionGeometry.suspendedEdges(it.id, in: seq)
      var suspended: [String] = []; if edges.contains(.head) { suspended.append("head") }; if edges.contains(.tail) { suspended.append("tail") }
      if !suspended.isEmpty { info["edges_with_transition"] = suspended }
      switch it.content {
      case .asset(let clip):
        info["kind"] = "clip"; info["volume_db"] = clip.volumeDB
        if let d = clip.ducking, d.on { info["ducking"] = ["amount_db": d.amountDB, "attack_s": d.attack, "release_s": d.release] }
        if let keys = clip.volumeKeys {
          info["volume_keys"] = keys.map { k -> [String: Any] in
            var row: [String: Any] = ["content_time_s": seconds(k.time), "db": k.value, "interp": k.interp.rawValue]
            if let t = place?.timeline(at: k.time) { row["time_s"] = seconds(t) }
            return row
          }
        }
      case .compound: info["kind"] = "compound"
      case .storyline: info["kind"] = "storyline"
      case .gap: info["kind"] = "gap"
      case .title(let title): info["kind"] = "title"; info["title"] = titleInfo(title)
      }
      info["has_audio"] = KitEdits.hasAudio(it)
      if it.audioFades != nil { info["audio_fades"] = ["in": fadeInfo(it.audioFades?.fadeIn), "out": fadeInfo(it.audioFades?.fadeOut)] }
      if it.videoFades != nil { info["video_fades"] = ["in": fadeInfo(it.videoFades?.fadeIn), "out": fadeInfo(it.videoFades?.fadeOut)] }
      return info
    }
    func transitionInfo(_ t: Transition) -> [String: Any]? {
      guard let span = try? TransitionGeometry.span(t, in: seq, rate: rate), let ends = try? TransitionGeometry.endpoints(t, in: seq) else { return nil }
      var info: [String: Any] = [
        "id": t.id.uuidString, "outgoing": uuidString(t.outgoing), "incoming": uuidString(t.incoming),
        "edit_s": seconds(span.edit), "edit_timecode": Timecode.format(span.edit, rate: rate),
        "start_s": seconds(span.start), "end_s": seconds(span.end),
        "before_frames": TransitionGeometry.frames(span.before, rate: rate), "after_frames": TransitionGeometry.frames(span.after, rate: rate),
        "duration_frames": TransitionGeometry.frames(t.duration, rate: rate), "duration_s": seconds(t.duration),
        "kind": t.kind.rawValue, "audio_crossfade": t.audioCrossfade, "fade_in_type": t.fadeInType.rawValue, "fade_out_type": t.fadeOutType.rawValue,
      ]
      if let color = t.color { info["color"] = color }
      if let d = t.direction { info["direction"] = d.rawValue }
      if t.kind == .push { info["motion"] = t.motion.rawValue; if t.motion == .whip { info["blur"] = t.whipBlur * 100 } }
      if t.kind == .zoomThrough { info["amount"] = t.amount; info["blur"] = t.whipBlur * 100 }
      var handles: [String: Any] = [:]
      if let a = ends.0, let h = try? TransitionGeometry.handles(seq.items[a], project: project) { handles["outgoing_tail_s"] = seconds(h.tail) }
      if let b = ends.1, let h = try? TransitionGeometry.handles(seq.items[b], project: project) { handles["incoming_head_s"] = seconds(h.head) }
      info["handles"] = handles
      return info
    }
    func stateBlock(items requested: [UUID]?, time at: Time?) throws -> [String: Any] {
      var result: [String: Any] = ["units": KitCommandRouter.units]
      result["transitions"] = seq.transitions.compactMap(transitionInfo)
      let everything = seq.items + seq.items.flatMap { $0.connected.map(\.item) }
      let chosen: [TimelineItem]
      if let requested { chosen = requested.compactMap { id in everything.first { $0.id == id } } }
      else {
        chosen = everything.filter { it in
          if it.audioFades != nil || it.videoFades != nil { return true }
          switch it.content {
          case .title: return true
          case .asset(let clip): return clip.volumeKeys != nil || clip.ducking?.on == true
          default: return false
          }
        }
      }
      result["items"] = chosen.map(itemInfo)
      if let at {
        result["at"] = seconds(at)
        result["evaluated"] = chosen.map { it -> [String: Any] in
          var row: [String: Any] = ["id": it.id.uuidString]
          if let a = try? audioFactors(it.id, at: at) { row["audio"] = a }
          if let v = try? alphaFactors(it.id, at: at) { row["alpha"] = v }
          return row
        }
      }
      // What a reconcile of this project would change right now (normally nothing); the Editor's own transient
      // `lastNotes` never leaves the editor, so the router reports the live check instead.
      var copy = project
      result["notes"] = TransitionRules.reconcile(&copy)
      return result
    }
  }
}
