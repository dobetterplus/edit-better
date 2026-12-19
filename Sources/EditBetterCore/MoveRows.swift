import CoreGraphics
import Foundation

/// A move is a durable geometry effect, independent of the clip's editable Transform.
public struct MoveRow: Codable, Equatable, Identifiable, Sendable {
  public enum Spec: Codable, Equatable, Sendable { case move(MoveRequest), saved(SavedMove) }
  public var id: UUID
  public var name: String
  public var enabled: Bool
  public var spec: Spec
  public var offset: Time
  public init(id: UUID, name: String, enabled: Bool = true, spec: Spec, offset: Time = .zero) {
    self.id = id; self.name = name; self.enabled = enabled; self.spec = spec; self.offset = offset
  }
  public var kind: String {
    switch spec { case .move(let r): return r.kind.rawValue; case .saved: return "saved" }
  }
  public static func nextID(item: TimelineItem, kind: String) -> UUID {
    let used = Set(item.moves.map(\.id))
    var index = 0
    while true {
      let id = Effect.migratedID(itemID: item.id, kind: "move." + kind, index: index)
      if !used.contains(id) { return id }
      index += 1
    }
  }
  public var reset: MoveRow {
    var result = self; result.enabled = true; result.offset = .zero
    switch spec {
    case .move(let r):
      let request = MoveRequest(r.kind, direction: r.direction)
      result.spec = .move(request); result.name = Self.title(request)
    case .saved(let move): result.name = move.name
    }
    return result
  }
  public static func title(_ request: MoveRequest) -> String {
    switch request.kind { case .punchIn: return "Punch In"; case .pushIn: return "Push In"; case .blurPunchIn: return "Blur Punch In"; default: return request.title }
  }
}

/// Check-only faults: an ordinary app ignores all W3 environment variables. The explicitly
/// armed W3 child admits only its hand/render faults (plus its drag inverse fail-first).
public enum W3Fault {
  private static let isCheck = URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == "ebcheck"
  public static func on(_ key: String) -> Bool {
    let appKeys: Set<String> = ["EB_FAULT_W3_BAKE", "EB_FAULT_W3_NOROWS", "EB_FAULT_W3_DRAG_RAW"]
    guard isCheck || (getenv("EDITBETTER_W3_SELFTEST").map { String(cString: $0) } == "1" && appKeys.contains(key)),
      let raw = getenv(key) else { return false }
    return String(cString: raw) == "1"
  }
  /// Test scope around the real Exporter; no export-specific production path or process cache.
  @TaskLocal public static var exporting = false
}

public enum MoveRows {
  /// Frozen at node construction, shared by committed and live-preview resolution.
  public struct Context: Sendable {
    public let rate: FrameRate, canvas: CGSize, picture: CGSize
    public let first: Time, last: Time, duration: Time
    public let focus: FocusPoint?
    public init(_ item: TimelineItem, project: Project) {
      rate = project.settings.frameRate; canvas = MotionModel.canvas(project.settings)
      picture = MotionModel.fittedPicture(item, in: project)
      let origin = MotionTime.contentStart(of: item)
      first = (try? origin + RetimeMap.content(item.retime, atLocal: .zero)) ?? origin
      last = (try? origin + RetimeMap.content(item.retime, atLocal: item.duration)) ?? origin
      duration = item.duration; focus = item.focus
    }
  }
  public static func resolved(_ item: TimelineItem, project: Project) -> (MotionState, notes: [UUID: String]) {
    let base = MotionModel.state(of: item)
    guard !item.moves.isEmpty else { return (base, [:]) }
    return resolved(base: base, rows: item.moves, context: Context(item, project: project))
  }
  public static func resolved(base: MotionState, rows: [MoveRow], context: Context) -> (MotionState, notes: [UUID: String]) {
    var state = base, notes: [UUID: String] = [:]
    for row in rows where row.enabled {
      do {
        let start = try context.first + row.offset
        switch row.spec {
        case .move(let request):
          var item = TimelineItem(name: row.name, duration: context.duration, content: .gap)
          MotionModel.apply(state, to: &item)
          let remaining = max(.zero, try context.duration - row.offset)
          let result = try MotionEdits.moveState(request, item: item, rate: context.rate, canvas: context.canvas,
            picture: context.picture, first: context.first, tau0: start, visibleEndTau: context.last,
            framesLeft: MotionTime.frames(in: remaining, rate: context.rate), relative: true)
          try requireRenderable(result.state, context: context)
          state = result.state
          if !result.notes.isEmpty { notes[row.id] = result.notes.joined(separator: " · ") }
        case .saved(let move):
          let result = try MotionEdits.savedMoveState(move, base: state, canvas: context.canvas,
            picture: context.picture, rate: context.rate, start: start, relative: true)
          try requireRenderable(result, context: context); state = result
        }
      } catch { notes[row.id] = String(describing: error) }
    }
    return (state, notes)
  }
  private static func requireRenderable(_ state: MotionState, context: Context) throws {
    for path in MotionPath.allCases {
      let value = path.get(state.transform)
      guard value.isFinite, path.bounds(picture: context.picture).contains(value) else {
        throw MotionEditError.outOfBounds(path.boundsMessage(value, picture: context.picture))
      }
    }
    for track in state.animation {
      let range = track.path.bounds(picture: context.picture), slope = track.path.slopeLimit(picture: context.picture)
      guard track.keys.allSatisfy({ $0.value.isFinite && range.contains($0.value) && ($0.inSlope.map { $0.isFinite && abs($0) <= slope } ?? true) && ($0.outSlope.map { $0.isFinite && abs($0) <= slope } ?? true) }) else {
        throw MotionEditError.outOfBounds("Move keyframes exceed " + track.path.title + " bounds")
      }
    }
  }
  /// Equivalent default requests have one stored spelling (hand settings and Claude use
  /// different optional defaults). Row timing is frame-rounded exactly like the frozen builder.
  static func canonical(_ input: MoveRequest, rate: FrameRate) throws -> MoveRequest {
    var request = input; request.start = .clip
    request.amount = input.amount ?? (input.kind == .punchIn ? 116 : input.kind == .snapZoom ? 30 : input.kind == .pan ? 4 : input.kind == .blurPunchIn ? BlurPunchIn.defaultAmount : 10)
    request.direction = input.kind == .pan ? input.direction : nil
    if input.kind == .punchIn || input.kind == .blurPunchIn { request.duration = nil; request.ease = nil }
    else {
      request.ease = input.kind == .snapZoom ? .easeOut : input.ease ?? .smooth
      if let frames = try MotionEdits.requestedFrames(input.duration, kind: input.kind, rate: rate) {
        request.duration = .seconds(MotionTime.seconds(try rate.time(frames)))
      } else { request.duration = .wholeClip }
    }
    return request
  }
  public static func shown(_ item: TimelineItem, project: Project, at time: Time, picture: CGSize? = nil) -> Transform {
    let state = W3Fault.on("EB_FAULT_W3_SHOWN_BASE") ? MotionModel.state(of: item) : resolved(item, project: project).0
    return MotionEval.state(state, at: time, picture: picture)
  }
  public static func validate(_ rows: [MoveRow], rate: FrameRate) throws {
    guard Set(rows.map(\.id)).count == rows.count else { throw MotionEditError.invalid("Move rows have duplicate ids") }
    for row in rows {
      guard row.offset >= .zero, row.offset.timescale > 0 else { throw MotionEditError.invalid("Move start must be at or after the clip's first frame") }
      switch row.spec {
      case .move(let request): try MotionEdits.validateMove(request, rate: rate)
      case .saved(let move):
        guard move.donorCanvas.count == 2, move.donorCanvas.allSatisfy({ $0 > 0 }),
          move.donorPicture.count == 2, move.donorPicture.allSatisfy({ $0.isFinite && $0 > 0 }),
          SavedMove.paths.allSatisfy({ move.values[$0].isFinite }),
          move.tracks.allSatisfy({ track in track.keys.allSatisfy { $0.value.isFinite && $0.time.timescale > 0 && ($0.inSlope?.isFinite ?? true) && ($0.outSlope?.isFinite ?? true) } }),
          move.focus.map({ $0.u.isFinite && $0.v.isFinite && (0...1).contains($0.u) && (0...1).contains($0.v) }) ?? true
        else { throw MotionEditError.invalid("Saved move has invalid picture values") }
      }
    }
  }

  /// Viewer drags carry SHOWN absolute values. Typed fields and Claude already carry BASE
  /// values. Invert only this geometric boundary; the existing set/preview/undo funnel stays shared.
  /// The affine response is measured from the same pure resolver, including off-centre focus.
  public static func baseForViewerDrag(_ desired: Transform, item: TimelineItem, project: Project, at time: Time) -> Transform {
    guard !item.moves.isEmpty, !W3Fault.on("EB_FAULT_W3_DRAG_RAW") else { return desired }
    let currentBase = MotionEval.state(item, at: time, picture: MotionModel.fittedPicture(item, in: project))
    let currentShown = shown(item, project: project, at: time)
    var result = desired
    // Scale response is linear in the base. Position is affine in scale and rotation via focus.
    if currentShown.scaleX != 0 { result.scaleX = currentBase.scaleX * desired.scaleX / currentShown.scaleX }
    if currentShown.scaleY != 0 { result.scaleY = currentBase.scaleY * desired.scaleY / currentShown.scaleY }
    result.rotation = currentBase.rotation + desired.rotation - currentShown.rotation
    var probe = item
    probe.transform.scaleX = result.scaleX; probe.transform.scaleY = result.scaleY; probe.transform.rotation = result.rotation
    for path in [MotionPath.scaleX, .scaleY, .rotation] where MotionModel.track(path, in: item) != nil {
      if let track = probe.animation.firstIndex(where: { $0.path == path }) {
        let delta = path.get(result) - path.get(currentBase)
        for key in probe.animation[track].keys.indices { probe.animation[track].keys[key].value += delta }
      }
    }
    let adjusted = shown(probe, project: project, at: time)
    result.x = currentBase.x + desired.x - adjusted.x
    result.y = currentBase.y + desired.y - adjusted.y
    return result
  }
}

extension MotionEdits {
  public static func addMove(_ request: MoveRequest, items: Set<UUID>, project: Project, playhead: Time = .zero) throws -> MotionBuild {
    guard project.version >= MotionModel.moveRowFormat else { throw MotionEditError.invalid(MotionModel.needsUpgradeMessage) }
    let trial = try move(request, items: items, project: project, playhead: playhead)
    if W3Fault.on("EB_FAULT_W3_BAKE") { return trial }
    return try appendRows(.move(MoveRows.canonical(request, rate: project.settings.frameRate)), title: request.title, items: trial.applied, project: project, playhead: playhead,
      fromPlayhead: request.start == .playhead && request.kind != .punchIn, refused: trial.refused, notes: trial.notes)
  }
  public static func addSavedMove(_ move: SavedMove, items: Set<UUID>, project: Project, playhead: Time = .zero, fromPlayhead: Bool = false) throws -> MotionBuild {
    guard project.version >= MotionModel.moveRowFormat else { throw MotionEditError.invalid(MotionModel.needsUpgradeMessage) }
    let trial = try apply(move, items: items, project: project, playhead: playhead, fromPlayhead: fromPlayhead)
    if W3Fault.on("EB_FAULT_W3_BAKE") { return trial }
    return try appendRows(.saved(move), title: "Apply " + move.name, items: trial.applied, project: project, playhead: playhead,
      fromPlayhead: fromPlayhead, refused: trial.refused, notes: trial.notes)
  }
  private static func appendRows(_ spec: MoveRow.Spec, title: String, items: [UUID], project: Project,
    playhead: Time, fromPlayhead: Bool, refused: [MotionRefusal], notes: [String]) throws -> MotionBuild {
    let seq = try Editor.current(project)
    var operations: [EditOperation] = []
    for id in items {
      guard let item = MotionModel.find(id, in: seq) else { throw MotionEditError.unknownItem(id.uuidString) }
      let kind: String, name: String
      switch spec { case .move(let request): kind = request.kind.rawValue; name = MoveRow.title(request)
      case .saved(let move): kind = "saved"; name = move.name }
      var offset = Time.zero
      if fromPlayhead, let p = MotionTime.placement(of: id, in: seq), p.contains(playhead), let at = p.content(at: playhead) {
        offset = max(.zero, try at - MoveRows.Context(item, project: project).first)
      }
      var state = MotionModel.state(of: item)
      state.moves.append(MoveRow(id: MoveRow.nextID(item: item, kind: kind), name: name, spec: spec, offset: offset))
      operations.append(.setMotion(id, state))
    }
    let operation = named(title, operations); try trial(operation, project: project)
    return MotionBuild(operation: operation, applied: items, refused: refused, notes: notes)
  }
  private static func editMoveRows(items: Set<UUID>, project: Project, title: String,
    _ edit: (inout [MoveRow]) throws -> Void) throws -> EditOperation? {
    let seq = try Editor.current(project)
    var ops: [EditOperation] = []
    for id in sorted(items) {
      guard let item = MotionModel.find(id, in: seq) else { throw MotionEditError.unknownItem(id.uuidString) }
      var state = MotionModel.state(of: item); try edit(&state.moves)
      if state.moves != item.moves { ops.append(.setMotion(id, state)) }
    }
    guard !ops.isEmpty else { return nil }
    let operation = named(title, ops); try trial(operation, project: project); return operation
  }
  public static func setMoveRow(_ row: MoveRow, items: Set<UUID>, project: Project) throws -> EditOperation? {
    var row = row
    if case .move(let request) = row.spec { row.spec = .move(try MoveRows.canonical(request, rate: project.settings.frameRate)) }
    return try editMoveRows(items: items, project: project, title: "Change " + row.name) { rows in
      guard let i = rows.firstIndex(where: { $0.id == row.id }) else { throw MotionEditError.invalid("unknown_move_row") }
      rows[i] = row
    }
  }
  public static func removeMoveRow(_ row: UUID, items: Set<UUID>, project: Project) throws -> EditOperation? {
    try editMoveRows(items: items, project: project, title: "Remove Move") { rows in
      guard rows.contains(where: { $0.id == row }) else { throw MotionEditError.invalid("unknown_move_row") }
      rows.removeAll { $0.id == row }
    }
  }
  public static func reorderMoveRow(_ row: UUID, before target: UUID?, items: Set<UUID>, project: Project) throws -> EditOperation? {
    try editMoveRows(items: items, project: project, title: "Reorder Moves") { rows in
      guard row != target, let i = rows.firstIndex(where: { $0.id == row }) else { return }
      let value = rows.remove(at: i)
      rows.insert(value, at: target.flatMap { id in rows.firstIndex(where: { $0.id == id }) } ?? rows.count)
    }
  }
}
