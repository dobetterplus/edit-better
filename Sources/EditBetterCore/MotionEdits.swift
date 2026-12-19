import CoreGraphics
import Foundation

// WO-05 STEP 0 (ME-01, ME-02, section 7 move math, SM-03 apply mapping). The inspector, the
// viewer controls, the curve editor and the Claude router call ONLY these builders, so a hand
// move and a Claude move are the same edit by construction (MC-C1). Frozen after step 0.

public enum MotionSetMode: String, Sendable { case auto, `static` }
public enum MotionSection: String, CaseIterable, Sendable {
  case compositing, transform, crop
  public var paths: [MotionPath] {
    switch self {
    case .compositing: return [.opacity]
    case .transform: return [.positionX, .positionY, .rotation, .scaleX, .scaleY]
    case .crop: return [.cropLeft, .cropRight, .cropTop, .cropBottom]
    }
  }
  public var title: String {
    switch self {
    case .compositing: return "Compositing"
    case .transform: return "Transform"
    case .crop: return "Crop"
    }
  }
}
public enum MoveKind: String, Codable, CaseIterable, Sendable {
  case punchIn = "punch_in", pushIn = "push_in", snapZoom = "snap_zoom", pan
  /// FX-PUNCH: Chris's measured 18% move (zoom to ~2x with blur, red/blue split and a brief desaturation, BlurPunchIn).
  case blurPunchIn = "blur_punch_in"
}
public enum MoveDuration: Codable, Equatable, Sendable { case wholeClip, seconds(Double) }
public enum MoveStart: String, Codable, Sendable { case clip, playhead }
public enum MoveEase: String, Codable, Sendable { case smooth, linear, easeOut = "ease_out" }
public enum PanDirection: String, Codable, CaseIterable, Sendable {
  case left, right, up, down
  /// Camera direction m̂ in y-up canvas space ("Pan Right" turns the camera right: the picture moves left).
  public var vector: (x: Double, y: Double) {
    switch self {
    case .left: return (-1, 0)
    case .right: return (1, 0)
    case .up: return (0, 1)
    case .down: return (0, -1)
    }
  }
}
/// One move request. `amount` is a percent: Punch-In = the ABSOLUTE scale (default 116);
/// Push-In and Snap Zoom = the zoom added relative to the starting scale (defaults 10 → ×1.10,
/// 30 → ×1.30); Pan = A (default 4). Codable so lane 2 can keep the user's Move Settings in
/// `UserDefaults` under `MoveRequest.defaultsKey` (MV-08).
public struct MoveRequest: Codable, Equatable, Sendable {
  public static let defaultsKey = "EditBetterMoveDefaults"
  public var kind: MoveKind
  public var amount: Double?
  public var duration: MoveDuration?
  public var start: MoveStart
  public var ease: MoveEase?
  public var direction: PanDirection?
  public init(_ kind: MoveKind, amount: Double? = nil, duration: MoveDuration? = nil, start: MoveStart = .clip, ease: MoveEase? = nil, direction: PanDirection? = nil) {
    self.kind = kind; self.amount = amount; self.duration = duration; self.start = start; self.ease = ease; self.direction = direction
  }
  public var title: String {
    switch kind {
    case .punchIn: return "Punch-In"
    case .pushIn: return "Push-In"
    case .snapZoom: return "Snap Zoom"
    case .pan: return "Pan " + (direction?.rawValue.capitalized ?? "")
    case .blurPunchIn: return "Blur Punch-In"
    }
  }
}
public struct MotionRefusal: Equatable, Sendable {
  public var item: UUID
  public var error: MotionEditError
  public init(item: UUID, error: MotionEditError) { self.item = item; self.error = error }
}
/// A builder result: the ONE operation (nil when nothing changes), who got it, who was refused, status notes.
public struct MotionBuild: Equatable, Sendable {
  public var operation: EditOperation?
  public var applied: [UUID]
  public var refused: [MotionRefusal]
  public var notes: [String]
  public init(operation: EditOperation?, applied: [UUID] = [], refused: [MotionRefusal] = [], notes: [String] = []) {
    self.operation = operation; self.applied = applied; self.refused = refused; self.notes = notes
  }
}
/// Who an edit reaches (status bar counts and router replies).
public struct MotionTargetPlan: Equatable, Sendable {
  /// Picture items (video, still, compound) among the request, in uuid order.
  public var picture: [UUID]
  /// Gaps, connected storylines and audio-only items: skipped.
  public var skippedNoPicture: [UUID]
  /// Picture items with a track on a requested path.
  public var keyed: [UUID]
  /// Keyed items not under the playhead: keyed edits skip them (MM-06).
  public var outsidePlayhead: [UUID]
}

public enum MotionEdits {
  // MARK: - ME-01 operation bodies (called by Editor.apply; validation follows in Project.validate)

  public static func perform(_ op: EditOperation, in project: inout Project) throws {
    let seq = try Editor.current(project)
    let rate = project.settings.frameRate
    let assets = MotionModel.lookup(project.assets), canvas = MotionModel.canvas(project.settings)
    func pictureItem(_ id: UUID) -> TimelineItem? {
      guard let item = MotionModel.find(id, in: seq), MotionModel.isPicture(item, assets: assets) else { return nil }
      return item
    }
    func write(_ id: UUID, _ body: (inout TimelineItem) throws -> Void) rethrows {
      try MotionModel.mutate(id, in: &project.root, body)
    }
    switch op {
    case .setMotionValue(let ids, let path, let value, let at):
      var wrote = 0, outside = 0
      for id in sorted(ids) {
        guard let item = pictureItem(id) else { continue }
        if var track = MotionModel.track(path, in: item) {
          guard let tau = MotionTime.contentTime(of: id, at: at, in: seq) else { outside += 1; continue }
          upsert(&track, at: tau, rate: rate) { key in key.value = value } insert: { Keyframe(time: tau, value: value) }
          write(id) { MotionModel.setTrack(track, for: path, in: &$0.animation) }
        } else {
          write(id) { path.set(&$0.transform, value) }
        }
        wrote += 1
      }
      if wrote == 0 && outside > 0 { throw MotionEditError.playheadOutsideItem }
    case .setKeyframe(let ids, let path, let at, let value, let interp, let inSlope, let outSlope):
      var wrote = 0, outside = 0
      for id in sorted(ids) {
        guard let item = pictureItem(id) else { continue }
        // NB-H1: one addressed item may update a retained key, but never insert outside
        // its visible interval. Multi-item edits keep the visible-time rule.
        let visibleTau = MotionTime.contentTime(of: id, at: at, in: seq)
        let retainedTau = ids.count == 1 ? MotionTime.placement(of: id, in: seq)?.content(at: at) : nil
        let existing = retainedTau.flatMap { tau in
          MotionModel.track(path, in: item).flatMap { nearestKey($0.keys, to: tau, rate: rate) }
        }
        guard let tau = visibleTau ?? (existing != nil ? retainedTau : nil) else { outside += 1; continue }
        let picture = MotionModel.fittedPicture(item, canvas: canvas, assets: assets)
        var track = MotionModel.track(path, in: item) ?? KeyTrack(path: path, keys: [])
        let evaluated = track.keys.isEmpty ? path.get(item.transform) : path.get(MotionEval.state(item, at: tau, picture: picture))
        upsert(&track, at: tau, rate: rate) { key in
          // An existing key keeps its value unless one is given.
          if let value { key.value = value }
          if let interp { key.interp = interp }
          if let inSlope { key.inSlope = inSlope }
          if let outSlope { key.outSlope = outSlope }
        } insert: {
          Keyframe(time: tau, value: value ?? evaluated, interp: interp ?? .smooth, inSlope: inSlope ?? nil, outSlope: outSlope ?? nil)
        }
        write(id) { MotionModel.setTrack(track, for: path, in: &$0.animation) }
        wrote += 1
      }
      if wrote == 0 && outside > 0 { throw MotionEditError.playheadOutsideItem }
    case .removeKeyframe(let ids, let path, let at):
      // One target: the key may sit outside the visible range (curve editor, Claude). Several
      // targets: only items under `at`, so a far-away clip never loses a hidden key by accident.
      var removed = 0
      for id in sorted(ids) {
        guard let item = pictureItem(id), var track = MotionModel.track(path, in: item) else { continue }
        let tau = ids.count == 1 ? MotionTime.placement(of: id, in: seq)?.content(at: at) : MotionTime.contentTime(of: id, at: at, in: seq)
        guard let tau, let k = nearestKey(track.keys, to: tau, rate: rate) else { continue }
        let old = track.keys.remove(at: k)
        write(id) { item in
          if track.keys.isEmpty {
            // MM-06: the picture at that key does not jump.
            MotionModel.setTrack(nil, for: path, in: &item.animation)
            path.set(&item.transform, old.value)
          } else {
            MotionModel.setTrack(track, for: path, in: &item.animation)
          }
        }
        removed += 1
      }
      if removed == 0 { throw MotionEditError.noKeyAtTime }
    case .moveKeyframe(let id, let path, let from, let to, let value):
      guard let item = pictureItem(id), var track = MotionModel.track(path, in: item) else { throw MotionEditError.noKeyAtTime }
      guard let p = MotionTime.placement(of: id, in: seq), let source = p.content(at: from), let destination = p.content(at: to) else {
        throw MotionEditError.unknownItem(id.uuidString)
      }
      guard let k = nearestKey(track.keys, to: source, rate: rate) else { throw MotionEditError.noKeyAtTime }
      if k > 0, !(destination > track.keys[k - 1].time) { throw MotionEditError.invalid("A keyframe can't pass its neighbour") }
      if k < track.keys.count - 1, !(destination < track.keys[k + 1].time) { throw MotionEditError.invalid("A keyframe can't pass its neighbour") }
      track.keys[k].time = destination
      if let value { track.keys[k].value = value }
      write(id) { MotionModel.setTrack(track, for: path, in: &$0.animation) }
    case .setMotion(let id, let state):
      guard pictureItem(id) != nil else { return }
      write(id) { MotionModel.apply(state, to: &$0) }
    case .setFocus(let ids, let focus):
      for id in sorted(ids) where pictureItem(id) != nil { write(id) { $0.focus = focus } }
    default:
      throw EditError.invalid("Not a motion operation")
    }
  }

  /// The key within half a frame (project rate) of τ, nearest first; ties go to the earlier key.
  public static func nearestKey(_ keys: [Keyframe], to tau: Time, rate: FrameRate) -> Int? {
    var best: Int?, distance = Double.infinity
    for i in keys.indices where MotionTime.withinHalfFrame(keys[i].time, tau, rate: rate) {
      let d = abs(MotionTime.seconds(keys[i].time, minus: tau))
      if d < distance { best = i; distance = d }
    }
    return best
  }
  static func upsert(_ track: inout KeyTrack, at tau: Time, rate: FrameRate, update: (inout Keyframe) -> Void, insert: () -> Keyframe) {
    if let k = nearestKey(track.keys, to: tau, rate: rate) { update(&track.keys[k]); return }
    let index = track.keys.firstIndex { $0.time > tau } ?? track.keys.count
    track.keys.insert(insert(), at: index)
  }
  static func sorted(_ ids: Set<UUID>) -> [UUID] { ids.sorted { $0.uuidString < $1.uuidString } }

  // MARK: - Shared helpers for lanes 2 and 3

  /// Who an edit reaches. Unknown ids throw `unknown_item`.
  public static func classify(_ items: Set<UUID>, paths: [MotionPath], project: Project, playhead: Time) throws -> MotionTargetPlan {
    let seq = try Editor.current(project), assets = MotionModel.lookup(project.assets)
    var plan = MotionTargetPlan(picture: [], skippedNoPicture: [], keyed: [], outsidePlayhead: [])
    for id in sorted(items) {
      guard let item = MotionModel.find(id, in: seq) else { throw MotionEditError.unknownItem(id.uuidString) }
      guard MotionModel.isPicture(item, assets: assets) else { plan.skippedNoPicture.append(id); continue }
      plan.picture.append(id)
      if paths.contains(where: { MotionModel.track($0, in: item) != nil }) {
        plan.keyed.append(id)
        if MotionTime.contentTime(of: id, at: playhead, in: seq) == nil { plan.outsidePlayhead.append(id) }
      }
    }
    return plan
  }
  /// VI-02: the value AT THE PLAYHEAD when it is inside the clip, otherwise at the clip's visible start.
  public static func evaluated(_ id: UUID, project: Project, playhead: Time) -> (transform: Transform, atPlayhead: Bool)? {
    guard let seq = try? Editor.current(project), let item = MotionModel.find(id, in: seq),
      let p = MotionTime.placement(of: id, in: seq) else { return nil }
    let inside = p.contains(playhead)
    let tau = inside ? (p.content(at: playhead) ?? p.visibleContentStart) : p.visibleContentStart
    return (MotionEval.state(item, at: tau, picture: MotionModel.fittedPicture(item, in: project)), inside)
  }
  /// Applies `operation` to a private copy; a refusal comes back typed (MM-C4: project and history untouched).
  public static func trial(_ operation: EditOperation, project: Project) throws {
    do { var editor = try Editor(project); try editor.apply(operation) }
    catch let error as MotionEditError { throw error }
    catch { throw MotionEditError.outOfBounds(String(describing: error)) }
  }
  static func named(_ title: String, _ ops: [EditOperation]) -> EditOperation {
    ops.count == 1 ? .named(title, ops[0]) : .named(title, .batch(ops))
  }

  // MARK: - ME-02 builders

  /// Inspector field / viewer handle / `set_motion`: display path and display value (px, %, °).
  /// `scale.all` writes both axes. Static targets are written on every selected picture item;
  /// keyed ones only under the playhead (MM-06; the rest are skipped, `classify` counts them).
  public static func set(_ name: String, _ displayValue: Double, items: Set<UUID>, project: Project, playhead: Time, mode: MotionSetMode = .auto) throws -> EditOperation {
    guard name != "position" else { throw MotionEditError.badPath(name) }
    let paths = try MotionPath.paths(forDisplay: name)
    guard displayValue.isFinite else { throw MotionEditError.outOfBounds("\(name == "scale.all" ? "Scale" : paths[0].title) must be a finite number") }
    let plan = try classify(items, paths: paths, project: project, playhead: playhead)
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
    let op = named(name == "scale.all" ? "Scale" : paths[0].title, ops)
    try trial(op, project: project)
    return op
  }
  /// The inspector diamond (VI-02): adds a key on every eligible target, or removes them when every
  /// eligible target already has one at the playhead. `position` and `scale.all` act on both axes.
  public static func toggleKeyframe(_ name: String, items: Set<UUID>, project: Project, playhead: Time) throws -> EditOperation {
    let paths = try MotionPath.paths(forDisplay: name)
    let seq = try Editor.current(project), rate = project.settings.frameRate
    let plan = try classify(items, paths: paths, project: project, playhead: playhead)
    guard !plan.picture.isEmpty else { throw MotionEditError.notVideo("Select a video, still or compound clip") }
    let eligible = plan.picture.filter { MotionTime.contentTime(of: $0, at: playhead, in: seq) != nil }
    guard !eligible.isEmpty else { throw MotionEditError.playheadOutsideItem }
    let allHave = eligible.allSatisfy { id in
      guard let item = MotionModel.find(id, in: seq), let tau = MotionTime.contentTime(of: id, at: playhead, in: seq) else { return false }
      return paths.allSatisfy { path in MotionModel.track(path, in: item).flatMap { nearestKey($0.keys, to: tau, rate: rate) } != nil }
    }
    let targets = Set(eligible)
    let ops: [EditOperation] = paths.map {
      allHave ? .removeKeyframe(targets, path: $0, at: playhead)
        : .setKeyframe(targets, path: $0, at: playhead, value: nil, interp: nil, inSlope: nil, outSlope: nil)
    }
    let op = named(allHave ? "Remove Keyframe" : "Add Keyframe", ops)
    try trial(op, project: project)
    return op
  }
  /// ◀ ▶ (VI-02): timeline time of the nearest key strictly before / after the playhead, across
  /// the items, keys inside each item's visible range only. "But": a move's last key sits on the
  /// clip's end boundary (MV-01), which is the next clip's first frame on the timeline.
  public static func previousKey(items: Set<UUID>, name: String, project: Project, playhead: Time) -> Time? {
    keyTimes(items: items, name: name, project: project).filter { $0 < playhead }.max()
  }
  public static func nextKey(items: Set<UUID>, name: String, project: Project, playhead: Time) -> Time? {
    keyTimes(items: items, name: name, project: project).filter { $0 > playhead }.min()
  }
  static func keyTimes(items: Set<UUID>, name: String, project: Project) -> [Time] {
    guard let paths = try? MotionPath.paths(forDisplay: name), let seq = try? Editor.current(project) else { return [] }
    var times: [Time] = []
    for id in items {
      guard let item = MotionModel.find(id, in: seq), let p = MotionTime.placement(of: id, in: seq) else { continue }
      for path in paths {
        for key in MotionModel.track(path, in: item)?.keys ?? [] {
          if let t = p.timeline(at: key.time), t >= p.visibleStart, t <= p.visibleEnd { times.append(t) }
        }
      }
    }
    return times
  }
  /// Removes the tracks of `paths`; each static value becomes the value at the playhead (or at the
  /// visible start when the playhead is outside), so the picture does not jump there (MV-07).
  public static func clear(items: Set<UUID>, paths: [MotionPath], project: Project, playhead: Time, title: String = "Clear Animation") throws -> EditOperation? {
    let seq = try Editor.current(project), assets = MotionModel.lookup(project.assets), canvas = MotionModel.canvas(project.settings)
    var ops: [EditOperation] = []
    for id in sorted(items) {
      guard let item = MotionModel.find(id, in: seq) else { throw MotionEditError.unknownItem(id.uuidString) }
      guard MotionModel.isPicture(item, assets: assets), paths.contains(where: { MotionModel.track($0, in: item) != nil }),
        let p = MotionTime.placement(of: id, in: seq) else { continue }
      let tau = p.contains(playhead) ? (p.content(at: playhead) ?? p.visibleContentStart) : p.visibleContentStart
      let now = MotionEval.state(item, at: tau, picture: MotionModel.fittedPicture(item, canvas: canvas, assets: assets))
      var state = MotionModel.state(of: item)
      for path in paths where MotionModel.track(path, in: item) != nil {
        path.set(&state.transform, path.get(now))
        MotionModel.setTrack(nil, for: path, in: &state.animation)
      }
      ops.append(.setMotion(id, state))
    }
    guard !ops.isEmpty else { return nil }
    let op = named(title, ops)
    try trial(op, project: project)
    return op
  }
  /// MV-07 Clear Moves: scale, position and rotation tracks.
  public static func clearMoves(items: Set<UUID>, project: Project, playhead: Time) throws -> EditOperation? {
    let paths: [MotionPath] = [.positionX, .positionY, .scaleX, .scaleY, .rotation]
    let cleared = try clear(items: items, paths: paths, project: project, playhead: playhead, title: "Clear Moves")
    var trialProject = project
    if let cleared { var editor = try Editor(project); try editor.apply(cleared); trialProject = editor.project }
    let sequence = try Editor.current(trialProject)
    var ops: [EditOperation] = cleared.map { [$0] } ?? []
    for id in sorted(items) {
      guard let item = MotionModel.find(id, in: sequence), !item.moves.isEmpty else { continue }
      var state = MotionModel.state(of: item); state.moves = []; ops.append(.setMotion(id, state))
    }
    guard !ops.isEmpty else { return nil }
    return named("Clear Moves", ops)
  }
  /// The section reset arrow: defaults for the section's paths, their tracks removed.
  public static func reset(_ section: MotionSection, items: Set<UUID>, project: Project, includingMoves: Bool = true) throws -> EditOperation? {
    let seq = try Editor.current(project), assets = MotionModel.lookup(project.assets)
    var ops: [EditOperation] = []
    for id in sorted(items) {
      guard let item = MotionModel.find(id, in: seq) else { throw MotionEditError.unknownItem(id.uuidString) }
      guard MotionModel.isPicture(item, assets: assets) else { continue }
      var state = MotionModel.state(of: item)
      if section == .transform && includingMoves { state.moves = [] }
      for path in section.paths {
        path.set(&state.transform, path.get(Transform()))
        MotionModel.setTrack(nil, for: path, in: &state.animation)
      }
      if state != MotionModel.state(of: item) { ops.append(.setMotion(id, state)) }
    }
    guard !ops.isEmpty else { return nil }
    let op = named("Reset " + section.title, ops)
    try trial(op, project: project)
    return op
  }
  /// The row's own reset arrow (Chris 12/12, Final Cut's Reset Parameter): defaults for that row's values, its
  /// keyframes removed. One-click moves stay (the section reset is what clears those). nil = already at defaults.
  public static func resetRow(_ name: String, items: Set<UUID>, project: Project) throws -> EditOperation? {
    let paths = try MotionPath.paths(forDisplay: name)
    let seq = try Editor.current(project), assets = MotionModel.lookup(project.assets)
    var ops: [EditOperation] = []
    for id in sorted(items) {
      guard let item = MotionModel.find(id, in: seq) else { throw MotionEditError.unknownItem(id.uuidString) }
      guard MotionModel.isPicture(item, assets: assets) else { continue }
      var state = MotionModel.state(of: item)
      for path in paths {
        path.set(&state.transform, path.get(Transform()))
        MotionModel.setTrack(nil, for: path, in: &state.animation)
      }
      if state != MotionModel.state(of: item) { ops.append(.setMotion(id, state)) }
    }
    guard !ops.isEmpty else { return nil }
    let op = named("Reset " + (name == "scale.all" ? "Scale" : name == "position" ? "Position" : paths[0].title), ops)
    try trial(op, project: project)
    return op
  }
  /// Set (or clear, with nil) the focus point on every selected picture item.
  public static func focus(_ point: FocusPoint?, items: Set<UUID>, project: Project) throws -> EditOperation {
    if let point {
      guard point.u.isFinite, point.v.isFinite, (0...1).contains(point.u), (0...1).contains(point.v) else {
        throw MotionEditError.outOfBounds("Focus point must be inside the picture (0 to 100 %)")
      }
    }
    let plan = try classify(items, paths: [], project: project, playhead: .zero)
    guard !plan.picture.isEmpty else { throw MotionEditError.notVideo("Select a video, still or compound clip") }
    let op = EditOperation.named(point == nil ? "Clear Focus Point" : "Set Focus Point", .setFocus(Set(plan.picture), point))
    try trial(op, project: project)
    return op
  }

  // MARK: - Section 7: one-click moves

  /// MV-01 (R2-03): a requested duration is rounded to the nearest whole frame at the project rate
  /// (an exact half rounds up; a 1e-9-frame tolerance absorbs the binary representation of the
  /// seconds) and refused below 2 frames, before anything else. nil = the whole clip.
  public static func requestedFrames(_ duration: MoveDuration?, kind: MoveKind, rate: FrameRate) throws -> Int64? {
    switch kind {
    case .punchIn, .blurPunchIn: return nil  // Blur Punch-In keeps its measured timing
    case .snapZoom: if duration == nil { return 6 }  // default Snap = 6 frames
    case .pushIn, .pan: break
    }
    guard case .seconds(let seconds)? = duration else { return nil }
    guard seconds.isFinite else { throw MotionEditError.badDuration }
    let x = seconds * Double(rate.numerator) / Double(rate.denominator)
    guard x < 9e15 else { return Int64(9e15) }
    let frames = (x + 0.5 + 1e-9).rounded(.down)
    guard frames >= 2 else { throw MotionEditError.badDuration }
    return Int64(frames)
  }

  /// Punch-In, Push-In, Snap Zoom, Pan on every selected picture clip: ONE named undo step.
  public static func move(_ request: MoveRequest, items: Set<UUID>, project: Project, playhead: Time) throws -> MotionBuild {
    let rate = project.settings.frameRate
    try validateMove(request, rate: rate)
    // Fix round 1 M1: every move is refused while the project is still in an older format (a static
    // Punch-In alone would fit format 3, but the four moves stay one rule with one message).
    guard project.version >= MotionModel.motionFormat else { throw MotionEditError.invalid(MotionModel.needsUpgradeMessage) }
    let seq = try Editor.current(project), assets = MotionModel.lookup(project.assets)
    let canvas = MotionModel.canvas(project.settings)
    var ops: [EditOperation] = [], applied: [UUID] = [], refused: [MotionRefusal] = [], notes: [String] = []
    var anyPicture = false
    for id in sorted(items) {
      guard let item = MotionModel.find(id, in: seq) else { throw MotionEditError.unknownItem(id.uuidString) }
      guard MotionModel.isPicture(item, assets: assets), let p = MotionTime.placement(of: id, in: seq) else { continue }
      anyPicture = true
      let picture = MotionModel.fittedPicture(item, canvas: canvas, assets: assets)
      let t0 = request.start == .playhead && p.contains(playhead) ? playhead : p.visibleStart
      guard let tau0 = p.content(at: t0), let visibleEndTau = p.content(at: p.visibleEnd) else { continue }
      let framesLeft = MotionTime.frames(in: (try? p.visibleEnd - t0) ?? .zero, rate: rate)
      do {
        let result = try moveState(request, item: item, rate: rate, canvas: canvas, picture: picture,
          first: p.visibleContentStart, tau0: tau0, visibleEndTau: visibleEndTau, framesLeft: framesLeft)
        ops.append(.setMotion(id, result.state)); applied.append(id); notes += result.notes
      } catch let error as MotionEditError where error == .tooShort || error == .rotationAnimated {
        refused.append(MotionRefusal(item: id, error: error))
      }
    }
    guard anyPicture else { throw MotionEditError.notVideo("Select a video, still or compound clip") }
    guard !ops.isEmpty else {
      throw refused.allSatisfy({ $0.error == .tooShort }) ? MotionEditError.tooShort : refused[0].error
    }
    if !refused.isEmpty { notes.append("\(refused.count) clip\(refused.count == 1 ? "" : "s") skipped") }
    let op = named(request.title, ops)
    try trial(op, project: project)
    return MotionBuild(operation: op, applied: applied, refused: refused, notes: notes)
  }
  static func validateMove(_ request: MoveRequest, rate: FrameRate) throws {
    _ = try requestedFrames(request.duration, kind: request.kind, rate: rate)
    if let amount = request.amount, !amount.isFinite { throw MotionEditError.outOfBounds("Move amount must be a finite number") }
    let punch = (request.amount ?? 116) / 100
    let zoom = 1 + (request.amount ?? (request.kind == .snapZoom ? 30 : 10)) / 100
    let panAmount = request.amount ?? 4
    switch request.kind {
    case .punchIn:
      guard (0.01...10).contains(punch) else { throw MotionEditError.outOfBounds("Punch-In scale must be 1 % to 1000 %") }
    case .pushIn, .snapZoom:
      guard zoom > 0 else { throw MotionEditError.outOfBounds("Zoom amount must stay above -100 %") }
    case .pan:
      guard request.direction != nil else { throw MotionEditError.invalid("Pan needs a direction: left, right, up or down") }
    case .blurPunchIn:
      guard (101...1000).contains(request.amount ?? BlurPunchIn.defaultAmount) else {
        throw MotionEditError.outOfBounds("Blur Punch-In zoom must be 101 % to 1000 %")
      }
    }
  }

  /// One per-item implementation for the frozen builders and stored rows. Relative rows derive
  /// their factor from the old builder at a 100% base; the legacy builder keeps absolute Punch In.
  static func moveState(_ request: MoveRequest, item: TimelineItem, rate: FrameRate, canvas: CGSize,
    picture: CGSize, first: Time, tau0: Time, visibleEndTau: Time, framesLeft: Int64, relative: Bool = false)
    throws -> (state: MotionState, notes: [String]) {
    try validateMove(request, rate: rate)
    let requested = try requestedFrames(request.duration, kind: request.kind, rate: rate)
    let punch = (request.amount ?? 116) / 100
    let zoom = 1 + (request.amount ?? (request.kind == .snapZoom ? 30 : 10)) / 100
    let panAmount = request.amount ?? 4
    let W = Double(canvas.width), H = Double(canvas.height)
    let pw = Double(picture.width), ph = Double(picture.height)
    var notes: [String] = []
    var tau1 = tau0, seconds = 0.0
    if request.kind != .punchIn {
      guard framesLeft >= 2 else { throw MotionEditError.tooShort }
      let span = min(requested ?? framesLeft, framesLeft)
      tau1 = try tau0 + rate.time(span)
      seconds = MotionTime.seconds(tau1, minus: tau0)
    }
    let spanStart = request.kind == .punchIn ? first : tau0
    let spanEnd = request.kind == .punchIn ? visibleEndTau : tau1
    if let rotation = MotionModel.track(.rotation, in: item), !MotionEval.isConstant(rotation, from: spanStart, to: spanEnd) {
      throw MotionEditError.rotationAnimated
    }
    let s0 = MotionEval.state(item, at: tau0, picture: picture)
    let focus = item.focus ?? (request.kind == .blurPunchIn ? BlurPunchIn.aim : FocusPoint(u: 0.5, v: 0.5))
    let q = (x: pw * (focus.u - 0.5), y: ph * (0.5 - focus.v))
    // MV-02: p(S) = p0 + R(r0)·(S0 − S)·q keeps the focus point fixed on screen.
    func position(_ sx: Double, _ sy: Double) -> (x: Double, y: Double) {
      let dx = (s0.scaleX - sx) * q.x, dy = (s0.scaleY - sy) * q.y, r = s0.rotation * .pi / 180
      return (s0.x + cos(r) * dx - sin(r) * dy, s0.y + sin(r) * dx + cos(r) * dy)
    }
    var state = MotionModel.state(of: item)
    switch request.kind {
    case .punchIn:
      let sx = relative ? s0.scaleX * punch : punch, sy = relative ? s0.scaleY * punch : punch
      let target = position(sx, sy)
      state.transform.scaleX = sx; state.transform.scaleY = sy
      state.transform.x = target.x; state.transform.y = target.y
      for path in [MotionPath.positionX, .positionY, .scaleX, .scaleY] { MotionModel.setTrack(nil, for: path, in: &state.animation) }
    case .pushIn, .snapZoom:
      let ease = request.kind == .snapZoom ? MoveEase.easeOut : (relative && W3Fault.on("EB_FAULT_W3_ROW_EASE") && (request.ease ?? .smooth) == .smooth ? .linear : (request.ease ?? .smooth))
      let sx1 = s0.scaleX * zoom, sy1 = s0.scaleY * zoom, end = position(sx1, sy1)
      for (path, from, to) in [(MotionPath.scaleX, s0.scaleX, sx1), (.scaleY, s0.scaleY, sy1), (.positionX, s0.x, end.x), (.positionY, s0.y, end.y)] {
        MotionModel.setTrack(twoKeyTrack(path, from, to, tau0, tau1, ease: ease, seconds: seconds), for: path, in: &state.animation)
      }
    case .blurPunchIn:
      // One linear key per measured frame (his 29.97 fps), the focus point held still; the zoom lands and holds.
      let zoom = (request.amount ?? BlurPunchIn.defaultAmount) / 100
      var tracks: [MotionPath: [Keyframe]] = [:]
      for (offset, p) in zip(try BlurPunchIn.keyTimes(), BlurPunchIn.progress) {
        let sx = s0.scaleX * (1 + p * (zoom - 1)), sy = s0.scaleY * (1 + p * (zoom - 1)), at = position(sx, sy)
        let time = try tau0 + offset
        for (path, value) in [(MotionPath.scaleX, sx), (.scaleY, sy), (.positionX, at.x), (.positionY, at.y)] {
          tracks[path, default: []].append(Keyframe(time: time, value: value, interp: .linear))
        }
      }
      for path in [MotionPath.scaleX, .scaleY, .positionX, .positionY] {
        MotionModel.setTrack(KeyTrack(path: path, keys: tracks[path] ?? []), for: path, in: &state.animation)
      }
    case .pan:
      let m = request.direction!.vector
      let horizontal = m.y == 0
      let offset = panAmount / 200 * (horizontal ? W : H)
      let ease: MoveEase = relative && W3Fault.on("EB_FAULT_W3_ROW_EASE") && (request.ease ?? .smooth) == .smooth ? .linear : (request.ease ?? .smooth)
      if horizontal {
        MotionModel.setTrack(twoKeyTrack(.positionX, s0.x + offset * m.x, s0.x - offset * m.x, tau0, tau1, ease: ease, seconds: seconds), for: .positionX, in: &state.animation)
        MotionModel.setTrack(nil, for: .positionY, in: &state.animation); state.transform.y = s0.y
      } else {
        MotionModel.setTrack(twoKeyTrack(.positionY, s0.y + offset * m.y, s0.y - offset * m.y, tau0, tau1, ease: ease, seconds: seconds), for: .positionY, in: &state.animation)
        MotionModel.setTrack(nil, for: .positionX, in: &state.animation); state.transform.x = s0.x
      }
      let scaleAnimated = MotionModel.track(.scaleX, in: item) != nil || MotionModel.track(.scaleY, in: item) != nil
      let fullCover = pw >= W - 0.5 && ph >= H - 0.5
      if fullCover && !scaleAnimated {
        let needed = 1 + panAmount / 100 + 0.005
        state.transform.scaleX = relative ? s0.scaleX * needed : max(s0.scaleX, needed)
        state.transform.scaleY = relative ? s0.scaleY * needed : max(s0.scaleY, needed)
      }
      let cropped = [MotionPath.cropLeft, .cropRight, .cropTop, .cropBottom].contains { $0.get(item.transform) != 0 || MotionModel.track($0, in: item) != nil }
      let rotated = item.transform.rotation != 0 || MotionModel.track(.rotation, in: item) != nil
      if !fullCover || scaleAnimated || cropped || rotated || s0.x != 0 || s0.y != 0 {
        notes.append("\(item.name): edges may show")
      }
    }
    return (state, notes)
  }

  /// Two keys; smooth = automatic slopes (soft start, soft landing); linear; ease out =
  /// out-slope 2Δ/D at the first key and in-slope 0 at the second (v = v0 + Δ(2s − s²), MV-05).
  static func twoKeyTrack(_ path: MotionPath, _ from: Double, _ to: Double, _ tau0: Time, _ tau1: Time, ease: MoveEase, seconds: Double) -> KeyTrack {
    switch ease {
    case .smooth:
      return KeyTrack(path: path, keys: [Keyframe(time: tau0, value: from), Keyframe(time: tau1, value: to)])
    case .linear:
      return KeyTrack(path: path, keys: [Keyframe(time: tau0, value: from, interp: .linear), Keyframe(time: tau1, value: to, interp: .linear)])
    case .easeOut:
      return KeyTrack(path: path, keys: [
        Keyframe(time: tau0, value: from, outSlope: 2 * (to - from) / seconds),
        Keyframe(time: tau1, value: to, inSlope: 0),
      ])
    }
  }

  // MARK: - Section 8: saved moves (SM-02 capture, SM-03 apply mapping)

  /// "Save as My Move…": the one selected clip's position, scale and rotation (static values and
  /// tracks, key times relative to its visible content start) plus its focus point.
  public static func savedMove(from id: UUID, name: String, project: Project, created: Date = Date()) throws -> SavedMove {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw MotionEditError.invalid("Give the move a name") }
    let seq = try Editor.current(project), assets = MotionModel.lookup(project.assets), canvas = MotionModel.canvas(project.settings)
    guard var item = MotionModel.find(id, in: seq) else { throw MotionEditError.unknownItem(id.uuidString) }
    MotionModel.apply(MoveRows.resolved(item, project: project).0, to: &item)
    guard MotionModel.isPicture(item, assets: assets), let p = MotionTime.placement(of: id, in: seq) else {
      throw MotionEditError.notVideo("Save a move from a video, still or compound clip")
    }
    let picture = MotionModel.fittedPicture(item, canvas: canvas, assets: assets)
    let base = p.visibleContentStart
    var tracks: [KeyTrack] = []
    for path in SavedMove.paths {
      guard var track = MotionModel.track(path, in: item) else { continue }
      for i in track.keys.indices { track.keys[i].time = try track.keys[i].time - base }
      tracks.append(track)
    }
    let t = item.transform
    return SavedMove(id: UUID(), name: trimmed, created: created, donorCanvas: [project.settings.width, project.settings.height],
      donorPicture: [Double(picture.width), Double(picture.height)],
      values: SavedMoveValues(positionX: t.x, positionY: t.y, scaleX: t.scaleX, scaleY: t.scaleY, rotation: t.rotation),
      tracks: MotionModel.canonical(tracks), focus: item.focus)
  }
  /// SM-03: replaces each target's position/scale/rotation static values and tracks, and its focus.
  /// Same canvas AND fitted picture as the donor = verbatim (bit-identical); otherwise position values
  /// and slopes × k = min(pw'/pw, ph'/ph). Key times = the target's visible content start (or the
  /// playhead) + the relative time snapped to the nearest target frame (an exact half snaps earlier).
  public static func apply(_ move: SavedMove, items: Set<UUID>, project: Project, playhead: Time, fromPlayhead: Bool = false) throws -> MotionBuild {
    let rate = project.settings.frameRate
    let seq = try Editor.current(project), assets = MotionModel.lookup(project.assets), canvas = MotionModel.canvas(project.settings)
    guard move.donorPicture.count == 2, move.donorCanvas.count == 2, move.donorPicture.allSatisfy({ $0.isFinite && $0 > 0 }) else {
      throw MotionEditError.invalid("Saved move \(move.name) has no donor picture size")
    }
    guard project.version >= MotionModel.motionFormat else { throw MotionEditError.invalid(MotionModel.needsUpgradeMessage) }  // M1
    var ops: [EditOperation] = [], applied: [UUID] = []
    for id in sorted(items) {
      guard let item = MotionModel.find(id, in: seq) else { throw MotionEditError.unknownItem(id.uuidString) }
      guard MotionModel.isPicture(item, assets: assets), let p = MotionTime.placement(of: id, in: seq) else { continue }
      let picture = MotionModel.fittedPicture(item, canvas: canvas, assets: assets)
      let base = fromPlayhead && p.contains(playhead) ? (p.content(at: playhead) ?? p.visibleContentStart) : p.visibleContentStart
      let state = try savedMoveState(move, base: MotionModel.state(of: item), canvas: canvas, picture: picture, rate: rate, start: base)
      ops.append(.setMotion(id, state)); applied.append(id)
    }
    guard !ops.isEmpty else { throw MotionEditError.notVideo("Select a video, still or compound clip") }
    let op = named("Apply " + move.name, ops)
    try trial(op, project: project)
    return MotionBuild(operation: op, applied: applied)
  }
  static func savedMoveState(_ move: SavedMove, base input: MotionState, canvas: CGSize, picture: CGSize,
    rate: FrameRate, start base: Time, relative: Bool = false) throws -> MotionState {
    let verbatim = move.donorCanvas == [Int(canvas.width), Int(canvas.height)]
      && move.donorPicture == [Double(picture.width), Double(picture.height)]
    let k = verbatim ? 1 : min(Double(picture.width) / move.donorPicture[0], Double(picture.height) / move.donorPicture[1])
    var state = input
    for path in SavedMove.paths {
      let raw = move.values[path]
      let value = verbatim || !path.isSpatial ? raw : raw * k
      path.set(&state.transform, relative ? (path == .scaleX || path == .scaleY ? path.get(input.transform) * value : path.get(input.transform) + value) : value)
      MotionModel.setTrack(nil, for: path, in: &state.animation)
    }
    for track in move.tracks where SavedMove.paths.contains(track.path) {
      var mapped: [(frame: Int64, original: Int, key: Keyframe)] = []
      for (index, key) in track.keys.enumerated() {
        let frame = nearestFrame(key.time, rate: rate)
        var copy = key
        copy.time = try base + rate.time(frame)
        if !verbatim && track.path.isSpatial {
          copy.value *= k
          copy.inSlope = copy.inSlope.map { $0 * k }
          copy.outSlope = copy.outSlope.map { $0 * k }
        }
        if relative {
          let factor = track.path == .scaleX || track.path == .scaleY ? track.path.get(input.transform) : 1
          let offset = track.path == .scaleX || track.path == .scaleY ? 0 : track.path.get(input.transform)
          copy.value = copy.value * factor + offset
          copy.inSlope = copy.inSlope.map { $0 * factor }; copy.outSlope = copy.outSlope.map { $0 * factor }
        }
        mapped.append((frame, index, copy))
      }
      // Collisions: a first or last original key beats an interior one, then the later key wins;
      // the surviving key gets automatic slopes.
      let last = track.keys.count - 1
      var keys: [Keyframe] = []
      for group in Dictionary(grouping: mapped, by: \.frame).sorted(by: { $0.key < $1.key }).map(\.value) {
        guard group.count > 1 else { keys.append(group[0].key); continue }
        let winner = group.max { a, b in
          let ea = a.original == 0 || a.original == last, eb = b.original == 0 || b.original == last
          return ea == eb ? a.original < b.original : !ea && eb
        }!
        var key = winner.key; key.inSlope = nil; key.outSlope = nil
        keys.append(key)
      }
      MotionModel.setTrack(KeyTrack(path: track.path, keys: keys), for: track.path, in: &state.animation)
    }
    state.focus = move.focus
    return state
  }

  /// The frame index nearest a relative time; an exact half goes to the EARLIER frame (SM-03).
  public static func nearestFrame(_ relative: Time, rate: FrameRate) -> Int64 {
    let n = Int128(relative.value) * Int128(rate.numerator)
    let d = Int128(relative.timescale) * Int128(rate.denominator)
    var q = n / d, r = n % d
    if r < 0 { q -= 1; r += d }
    return Int64(clamping: 2 * r > d ? q + 1 : q)
  }
}
