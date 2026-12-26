import Foundation

public struct KeyModifiers: OptionSet, Hashable, Sendable {
  public var rawValue: Int
  public init(rawValue: Int) { self.rawValue = rawValue }
  public static let command = Self(rawValue: 1), shift = Self(rawValue: 2),
    option = Self(rawValue: 4), control = Self(rawValue: 8)
}
public struct EditorKey: Hashable, Sendable {
  public var key: String, modifiers: KeyModifiers
  public init(_ key: String, _ modifiers: KeyModifiers = []) {
    self.key = key.lowercased()
    self.modifiers = modifiers
  }
}
public enum EditorCommand: String, CaseIterable, Sendable {
  case append, insert, connect, overwrite, blade, bladeAll, delete, deleteGap, trimStart, trimEnd,
    nudgeLeft, nudgeRight, trimStartToPlayhead, trimEndToPlayhead, compound, breakApart, back,
    forward, undo, redo, toggleEnabled, detachAudio, volumeUp, volumeDown
  case selectTool, bladeTool, trimTool, positionTool, snap, skim, zoomIn, zoomOut, fit, importMedia,
    newProject, openProject, save, scopes, export, toggleAudioSkimming
  case copy, cut, paste, pasteConnected, openBackup, deleteGenerated, duplicateProject, snapshotProject, exportXML, reloadProject, takeOver, saveCopy, removeRecent
  // 12/26: File ▸ Save Frame as PNG… (UI-dispatched; never edits the project).
  case saveFrame
  case appearance1, appearance2, appearance3, appearance4, appearance5, appearance6, waveformLarger,
    waveformSmaller
  // WO-05: UI-dispatched by Workspace.command (lane 2); `EditContext.operation` returns nil for them.
  // The moves have menu items, no keys. Option-K / Option-; / Option-' are proposed bindings
  // (Final Cut's own are unverified, order VI-05); Ctrl-V shows the Video Animation strip (Night B).
  case toggleKeyframe, previousKeyframe, nextKeyframe, showVideoAnimation, punchIn, pushIn, snapZoom
  case addTransition, connectBasicTitle, connectLowerThird, crossfadeAudio
  // INSGAP: Edit > Insert Generator > Gap (Option-W, Final Cut's key): a G-long gap at the edit target, ONE step.
  case insertGap
  case whitenTeeth, brightenEyes, removeBlemish, smoothSkin, matchColor, balance, skinToLine, saveAsLUT, makeLUTFromPair
  // WO10-P2: Clip ▸ Retime. Built by `EditContext.operation` (RetimeCommands), except Custom… (the popover, UI-dispatched).
  case retimeSlow50, retimeSlow25, retimeSlow10, retimeFast2x, retimeFast4x, retimeFast8x, retimeFast20x,
    retimeNormal, retimeHold, retimeCustom, resetSpeed, togglePreservePitch
  // WO10-P4: Clip ▸ Render Selection ^R / Render All ^⇧R (UI-dispatched: Workspace+Render; they never edit the project).
  case renderSelection, renderAll
  public static let renderCommands: Set<EditorCommand> = [.renderSelection, .renderAll]
  /// Every command added after the S0a menu receipt (face color ∪ retime ∪ render): the frozen receipt checks (MENU-C,
  /// L4A-DD-C1) leave these out, so a later stage adds its own set here instead of editing those checks again.
  public static var addedAfterMenuReceipt: Set<EditorCommand> { faceColorCommands.union(RetimeCommands.commands).union(renderCommands) }
}
public enum EditorBindings {
  public static let table: [EditorKey: EditorCommand] = [
    EditorKey("t", .command): .addTransition, EditorKey("t", .control): .connectBasicTitle,
    EditorKey("t", [.control, .shift]): .connectLowerThird, EditorKey("t", .option): .crossfadeAudio,
    EditorKey("c", .command): .copy, EditorKey("x", .command): .cut,
    EditorKey("v", .command): .paste, EditorKey("v", [.command, .shift]): .pasteConnected,
    EditorKey("e"): .append, EditorKey("w"): .insert, EditorKey("w", .option): .insertGap, EditorKey("q"): .connect,
    EditorKey("d"): .overwrite,
    EditorKey("b", .command): .blade, EditorKey("b", [.command, .shift]): .bladeAll,
    EditorKey("delete"): .delete, EditorKey("delete", .shift): .deleteGap,
    EditorKey("["): .trimStart, EditorKey("]"): .trimEnd, EditorKey(","): .nudgeLeft,
    EditorKey("."): .nudgeRight,
    EditorKey("[", .option): .trimStartToPlayhead, EditorKey("]", .option): .trimEndToPlayhead,
    EditorKey("g", .option): .compound, EditorKey("g", [.shift, .command]): .breakApart,
    EditorKey("[", .command): .back, EditorKey("]", .command): .forward,
    EditorKey("z", .command): .undo, EditorKey("z", [.command, .shift]): .redo,
    EditorKey("v"): .toggleEnabled, EditorKey("s", [.control, .shift]): .detachAudio,
    EditorKey("=", .control): .volumeUp, EditorKey("-", .control): .volumeDown,
    EditorKey("a"): .selectTool, EditorKey("b"): .bladeTool, EditorKey("t"): .trimTool,
    EditorKey("p"): .positionTool,
    EditorKey("s", .shift): .toggleAudioSkimming,
    EditorKey("n"): .snap, EditorKey("s"): .skim, EditorKey("=", .command): .zoomIn,
    EditorKey("=", [.command, .shift]): .zoomIn,
    EditorKey("-", .command): .zoomOut, EditorKey("z", .shift): .fit,
    EditorKey("i", .command): .importMedia, EditorKey("n", .command): .newProject,
    EditorKey("o", .command): .openProject, EditorKey("s", .command): .save,
    EditorKey("7", .command): .scopes,
    EditorKey("e", .command): .export,
    EditorKey("1", [.control, .option]): .appearance1,
    EditorKey("2", [.control, .option]): .appearance2,
    EditorKey("3", [.control, .option]): .appearance3,
    EditorKey("4", [.control, .option]): .appearance4,
    EditorKey("5", [.control, .option]): .appearance5,
    EditorKey("6", [.control, .option]): .appearance6,
    EditorKey("up", [.control, .option]): .waveformLarger,
    EditorKey("down", [.control, .option]): .waveformSmaller,
    EditorKey("k", .option): .toggleKeyframe, EditorKey(";", .option): .previousKeyframe,
    EditorKey("'", .option): .nextKeyframe, EditorKey("v", .control): .showVideoAnimation,
    // WO10-P2 (Final Cut's Retime keys, REF §2a): Normal (100%) ⇧N, Hold ⇧H, Custom… ^⌥R, Reset Speed ⌥⌘R.
    EditorKey("n", .shift): .retimeNormal, EditorKey("h", .shift): .retimeHold,
    EditorKey("r", [.control, .option]): .retimeCustom, EditorKey("r", [.option, .command]): .resetSpeed,
    // WO10-P4 (Final Cut's render keys, REF §2d): Render Selection ^R, Render All ^⇧R.
    EditorKey("r", .control): .renderSelection, EditorKey("r", [.control, .shift]): .renderAll,
  ]
  public static func command(_ key: EditorKey) -> EditorCommand? { table[key] }
}
/// INSGAP D1: Insert Gap's length = 3 s rounded half-up to whole frames of the project rate, in integer math
/// ((6 × num + den) / (2 × den) frames): 23.976/24 → 72, 25 → 75, 29.97/30 → 90, 50 → 150, 59.94/60 → 180.
/// Always frame-aligned (never `Time(3)` at NTSC, which later edits refuse). Final Cut's own XML shows 3003/1000s at 29.97.
public enum GapDefaults {
  public static let seconds: Int64 = 3
  public static func duration(rate: FrameRate) throws -> Time {
    let num = Int64(rate.numerator), den = Int64(rate.denominator)
    guard num > 0, den > 0 else { throw EditError.invalid("Invalid frame rate") }
    return try rate.time((2 * seconds * num + den) / (2 * den))
  }
}
public struct SourceRange: Equatable, Sendable {
  public var assetID: UUID, inPoint: Time, outPoint: Time?
  public init(assetID: UUID, inPoint: Time = .zero, outPoint: Time? = nil) {
    self.assetID = assetID
    self.inPoint = inPoint
    self.outPoint = outPoint
  }
}
public struct EditContext: Sendable {
  public var project: Project, selection: Set<UUID>, playhead: Time, source: SourceRange?,
    edge: TimelineHit
  public var seamClick: UUID? = nil
  public init(
    project: Project, selection: Set<UUID>, playhead: Time, source: SourceRange? = nil,
    edge: TimelineHit = .empty
  ) {
    self.project = project
    self.selection = selection
    self.playhead = playhead
    self.source = source
    self.edge = edge
  }
  public func operation(_ command: EditorCommand) throws -> EditOperation? {
    let seq = try Editor.current(project)
    let rate = project.settings.frameRate
    let frame = try rate.frame
    let ordered = seq.items + seq.items.flatMap { $0.connected.map(\.item) }
    let first = ordered.first { selection.contains($0.id) }
    func id() throws -> UUID {
      guard let first else { throw EditError.invalid("Select a clip first") }
      return first.id
    }
    func sourceClip() throws -> TimelineItem {
      guard let source, let asset = project.assets.first(where: { $0.id == source.assetID }) else {
        throw EditError.invalid("Select a browser clip or source range first")
      }
      var clip = try TimelineItem.clip(asset, rate: rate)
      let start = try rate.floor(source.inPoint)
      let end = try rate.floor(
        source.outPoint ?? (asset.kind == .stillImage ? clip.duration : asset.duration))
      guard end > start else { throw EditError.invalid("Source range is empty") }
      clip.duration = try end - start
      if case .asset(var content) = clip.content {
        content.sourceIn = start
        clip.content = .asset(content)
      }
      return clip
    }
    switch command {
    case .append: return .append(try sourceClip())
    case .insert: return .insert(try sourceClip(), at: playhead)
    case .insertGap: return .named("Insert Gap", .insert(.gap(try GapDefaults.duration(rate: rate)), at: playhead))
    case .connect:
      let clip = try sourceClip()
      let below = project.assets.first { $0.id == source?.assetID }?.kind == .audioOnly
      let lane = below ? -1 : 1
      return .connect(clip, at: playhead, lane: lane)
    case .overwrite: return .overwrite(try sourceClip(), at: playhead)
    case .blade: return .blade(at: playhead, selection: selection)
    case .bladeAll: return .blade(at: playhead, all: true)
    case .delete:
      let leftIndex: Int?
      switch edge {
      case .editPoint(let left, let right):
        leftIndex = seq.items.indices.first { seq.items[$0].id == left && $0 + 1 < seq.items.count && seq.items[$0 + 1].id == right }
      default: leftIndex = seamClick.flatMap { left in seq.items.firstIndex { $0.id == left } }
      }
      if let i = leftIndex, ThroughEdit.isThroughEdit(in: seq, at: i),
        selection.isSubset(of: [seq.items[i].id, seq.items[i + 1].id]) {
        return .joinThroughEdit(left: seq.items[i].id)
      }
      return .delete(selection)
    case .deleteGap: return .delete(selection, leaveGap: true)
    case .trimStart: return .trimStart(try id(), by: frame)
    case .trimEnd: return .trimEnd(try id(), by: try .zero - frame)
    case .nudgeLeft, .nudgeRight:
      let delta = try command == .nudgeLeft ? .zero - frame : frame
      switch edge {
      case .leftEdge(let id): return .trimStart(id, by: delta)
      case .editPoint(let left, _): return .roll(left: left, by: delta)
      default: return .trimEnd(try id(), by: delta)
      }
    case .trimStartToPlayhead: return .trimStartToPlayhead(try id(), playhead)
    case .trimEndToPlayhead: return .trimEndToPlayhead(try id(), playhead)
    case .compound: return .compound(selection, name: "Compound Clip")
    case .breakApart: return .breakApart(try id())
    case .back: return .back
    case .forward: return .forward
    case .toggleEnabled: return .toggleEnabled(selection)
    case .detachAudio: return .detachAudio(try id())
    case .volumeUp: return .volume(selection, byDB: 1)
    case .volumeDown: return .volume(selection, byDB: -1)
    case .retimeHold:
      let item = try RetimeCommands.holdTarget(project: project, selection: selection, at: playhead)
      return RetimeCommands.hold(item.id, at: playhead)
    case .resetSpeed: return RetimeCommands.reset(Set(try RetimeCommands.targets(project: project, selection: selection, at: playhead).map(\.id)))
    case .togglePreservePitch:
      let items = try RetimeCommands.targets(project: project, selection: selection, at: playhead)
      return RetimeCommands.preservePitch(Set(items.map(\.id)), !RetimeCommands.preservesPitch(items))
    case let c where RetimeCommands.presets[c] != nil:
      // FAIL-FIRST (RC-C1): Fast 2× mapped to 4×.
      let rate = c == .retimeFast2x && RetimeCommands.fault("RC_FAST2X_AS_4X") ? RetimeRate(4, 1) : RetimeCommands.presets[c]!
      return RetimeCommands.speed(Set(try RetimeCommands.targets(project: project, selection: selection, at: playhead).map(\.id)), rate)
    default: return nil
    }
  }
}
public enum TimelineDrag {
  public static func operation(
    project: Project, id: UUID, hit: TimelineHit, at target: Time, lane: Int, tool: TimelineTool,
    selection: Set<UUID> = []
  ) throws -> EditOperation {
    let seq = try Editor.current(project)
    let rate = project.settings.frameRate
    let layout = try TimelineLayout.make(project, zoom: 1, size: .zero)
    guard let clip = layout.clips.first(where: { $0.id == id }) else {
      throw EditError.invalid("Dragged clip no longer exists")
    }
    let time = try rate.floor(max(.zero, target))
    switch hit {
    case .leftEdge: return .trimStart(id, by: try time - clip.start)
    case .rightEdge: return .trimEnd(id, by: try time - clip.start - clip.duration)
    case .editPoint(let left, _) where tool == .trim:
      return .roll(left: left, by: try time - clip.start - clip.duration)
    default:
      if clip.parentID != nil {
        return .moveConnected(id, at: time, lane: lane == 0 ? (clip.lane < 0 ? -1 : 1) : lane)
      }
      if tool == .position { return .position(id, at: time) }
      let chosen = selection.contains(id) ? selection : Set([id])
      let primary = seq.items.filter { chosen.contains($0.id) }
      let targetIndex = (try seq.location(at: time)?.index) ?? seq.items.count
      let removedBefore = seq.items.prefix(targetIndex).filter { chosen.contains($0.id) }.count
      return .moveSelection(Set(primary.map(\.id)), toIndex: max(0, targetIndex - removedBefore))
    }
  }
}

/// WO10-P2: the ONE builder of every retime edit the hand (Clip ▸ Retime, keys, the bar's ▾ menu, Custom Speed, the Hold end
/// drag) and Claude (`set_speed`, `hold`, `reset_speed`, `set_preserve_pitch`) make. Every edit is one of P1's `EditOperation`
/// cases (applied through `Editor.apply`); no conversion here (RetimeMap owns the clock).
/// Edit Better's choices (not claimed Final Cut behaviour, PS-17): the Slow/Fast preset values; with nothing selected a command
/// acts on the storyline clip under the edit time.
public enum RetimeCommands {
  public static let presets: [EditorCommand: RetimeRate] = [
    .retimeSlow50: RetimeRate(1, 2), .retimeSlow25: RetimeRate(1, 4), .retimeSlow10: RetimeRate(1, 10),
    .retimeFast2x: RetimeRate(2, 1), .retimeFast4x: RetimeRate(4, 1), .retimeFast8x: RetimeRate(8, 1), .retimeFast20x: RetimeRate(20, 1),
    .retimeNormal: .normal,
  ]
  public static let slow: [EditorCommand] = [.retimeSlow50, .retimeSlow25, .retimeSlow10]
  public static let fast: [EditorCommand] = [.retimeFast2x, .retimeFast4x, .retimeFast8x, .retimeFast20x]
  public static let commands: Set<EditorCommand> = Set(presets.keys).union([.retimeHold, .retimeCustom, .resetSpeed, .togglePreservePitch])
  /// FAIL-FIRST seams (each check's own planted fault; unset in production): `EB_FAULT_<name>=1`.
  public static func fault(_ name: String) -> Bool { ProcessInfo.processInfo.environment["EB_FAULT_" + name] == "1" }
  public static let refusal = "Speed changes work on video and audio clips only (not titles, compound clips, stills or generated clips). Nothing was changed."
  public static func title(_ command: EditorCommand) -> String {
    switch command {
    case .retimeSlow50: return "50%"
    case .retimeSlow25: return "25%"
    case .retimeSlow10: return "10%"
    case .retimeFast2x: return "2×"
    case .retimeFast4x: return "4×"
    case .retimeFast8x: return "8×"
    case .retimeFast20x: return "20×"
    case .retimeNormal: return "Normal (100%)"
    case .retimeHold: return "Hold"
    case .retimeCustom: return "Custom…"
    case .resetSpeed: return "Reset Speed"
    case .togglePreservePitch: return "Preserve Pitch"
    default: return command.rawValue
    }
  }
  /// "141.4" / "200": a rate's percent to the 0.1 % step `RetimeRate(percent:)` stores, without a trailing ".0".
  public static func percentText(_ rate: RetimeRate) -> String {
    let permille = (Int128(rate.numerator) * 2000 + Int128(rate.denominator)) / (2 * Int128(rate.denominator))
    return permille % 10 == 0 ? "\(permille / 10)" : "\(permille / 10).\(permille % 10)"
  }
  /// The bar's label for a piece (REF §2a): Normal (100%) / Fast (120%) / Slow (80%) / Hold (0%).
  public static func label(_ rate: RetimeRate) -> String {
    if rate.isHold { return "Hold (0%)" }
    if rate == .normal { return "Normal (100%)" }
    return (rate.numerator > rate.denominator ? "Fast (" : "Slow (") + percentText(rate) + "%)"
  }
  /// The same refusal rule as P1's `Editor.apply` guard (asset clip; not build-marks, generated or a still).
  public static func retimable(_ item: TimelineItem, in project: Project) -> Bool {
    guard case .asset(let clip) = item.content, let asset = project.assets.first(where: { $0.id == clip.assetID }) else { return false }
    return asset.buildMarks == nil && asset.generated == nil && asset.kind != .stillImage
  }
  /// The selected items of the current sequence (storyline first, then connected, in timeline order); with nothing selected,
  /// the storyline item under `time`. Every target must be retimable, or the command refuses with `refusal`.
  public static func targets(project: Project, selection: Set<UUID>, at time: Time) throws -> [TimelineItem] {
    let seq = try Editor.current(project)
    let ordered = seq.items + seq.items.flatMap { $0.connected.map(\.item) }
    var chosen = ordered.filter { selection.contains($0.id) }
    if chosen.isEmpty, let location = try seq.location(at: time) { chosen = [seq.items[location.index]] }
    guard !chosen.isEmpty else { throw EditError.invalid("Select a clip first") }
    guard chosen.allSatisfy({ retimable($0, in: project) }) else { throw EditError.invalid(refusal) }
    return chosen
  }
  /// Hold's clip (R6): the first selected item whose span holds `time`; with nothing selected, the storyline item under `time`.
  public static func holdTarget(project: Project, selection: Set<UUID>, at time: Time) throws -> TimelineItem {
    let seq = try Editor.current(project)
    let ordered = seq.items + seq.items.flatMap { $0.connected.map(\.item) }
    func holds(_ item: TimelineItem) -> Bool {
      guard let p = MotionTime.placement(of: item.id, in: seq), let end = try? p.fullStart + item.duration else { return false }
      return time >= p.fullStart && time < end
    }
    let selected = ordered.filter { selection.contains($0.id) }
    let item = selected.isEmpty ? try seq.location(at: time).map { seq.items[$0.index] } : selected.first(where: holds)
    guard let item else { throw EditError.invalid(selected.isEmpty ? "Put the playhead over a clip to add a Hold" : "Put the playhead over the selected clip to add a Hold") }
    guard retimable(item, in: project) else { throw EditError.invalid(refusal) }
    return item
  }
  /// Preserve Pitch's ✓: on when every target keeps pitch (no map = on, P1's default).
  public static func preservesPitch(_ items: [TimelineItem]) -> Bool { items.allSatisfy { $0.retime?.preservePitch ?? true } }
  /// The menu rule (greyed = false): a target exists and every target is retimable; Hold also needs a clip under the time.
  public static func enabled(_ command: EditorCommand, project: Project, selection: Set<UUID>, at time: Time) -> Bool {
    guard commands.contains(command) else { return false }
    if command == .retimeHold { return (try? holdTarget(project: project, selection: selection, at: time)) != nil }
    return (try? targets(project: project, selection: selection, at: time)) != nil
  }

  // MARK: the edits (P1's operations, named for Undo)
  public static func speed(_ ids: Set<UUID>, _ rate: RetimeRate) -> EditOperation { .named(label(rate), .setSpeed(ids, rate: rate)) }
  public static func hold(_ id: UUID, at time: Time) -> EditOperation { .named("Hold", .hold(id, at: time)) }
  public static func holdLength(_ id: UUID, piece: Int, length: Time) -> EditOperation {
    .named("Hold Length", .setHoldLength(id, piece: piece, length: length))
  }
  public static func reset(_ ids: Set<UUID>) -> EditOperation { .named("Reset Speed", .resetSpeed(ids)) }
  public static func preservePitch(_ ids: Set<UUID>, _ on: Bool) -> EditOperation { .named("Preserve Pitch", .setPreservePitch(ids, on)) }

  // MARK: Custom Speed (the popover's numbers)
  /// The clip's EXACT non-Hold source span (P1 `sourceSpan`; an unretimed clip = its length).
  public static func sourceSpan(_ item: TimelineItem) -> Time { item.retime?.sourceSpan ?? item.duration }
  /// The timeline length of the clip's non-Hold pieces (the Duration field's starting value).
  public static func moving(_ item: TimelineItem) throws -> Time {
    guard let map = item.retime else { return item.duration }
    return try map.pieces.filter { !$0.rate.isHold }.reduce(Time.zero) { try $0 + $1.duration }
  }
  /// The rate the Rate field starts at: the first non-Hold piece's (100 % without a map).
  public static func currentRate(_ item: TimelineItem) -> RetimeRate { item.retime?.pieces.first { !$0.rate.isHold }?.rate ?? .normal }
  /// Duration mode (ruling 3a): rate = source span / typed duration, rounded half-up to the 0.1 % step (41 / 29 → 141.4 %).
  /// Exact integer math; out of 2…2000 % → `speed_out_of_range` (P1's refusal).
  public static func rate(sourceSpan: Time, duration: Time) throws -> RetimeRate {
    guard duration > .zero, sourceSpan > .zero else { throw EditError.invalid("speed_out_of_range") }
    let n = Int128(sourceSpan.value) * Int128(duration.timescale) * 1000, d = Int128(sourceSpan.timescale) * Int128(duration.value)
    let permille = (2 * n + d) / (2 * d)
    guard permille >= 20, permille <= 20_000 else { throw EditError.invalid("speed_out_of_range") }
    return RetimeRate(Int64(permille), 1000)
  }
}
