import CoreGraphics
import Foundation

public enum CommandOrigin: Sendable { case keyboard, menu }
public enum CommandRoute: Equatable, Sendable { case execute, beep }
public enum CommandRouter {
  public static func menuEnabled(
    _ command: EditorCommand, canUndo: Bool, canRedo: Bool,
    selection: Set<UUID>, outsideChanged: Bool = false
  ) -> Bool {
    switch command {
    case .reloadProject: return outsideChanged
    case .undo: return canUndo
    case .redo: return canRedo
    case .crossfadeAudio: return selection.count == 2
    case .copy, .cut, .compound, .breakApart, .delete, .detachAudio, .toggleEnabled: return !selection.isEmpty
    default: return true
    }
  }
  public static func route(
    _ command: EditorCommand, origin: CommandOrigin, focus: EditorFocus, canUndo: Bool = true,
    canRedo: Bool = true
  )
    -> CommandRoute
  {
    if command == .undo && !canUndo || command == .redo && !canRedo { return .beep }
    if [.copy, .cut, .paste, .pasteConnected].contains(command) {
      return FocusPolicy.allows(command, focus: focus) ? .execute : .beep
    }
    return origin == .menu || FocusPolicy.allows(command, focus: focus) ? .execute : .beep
  }
}
public struct WorkspaceConfiguration: Sendable {
  public let initialFocus: EditorFocus
  public let initialStatus: String
  public static func make(_ project: Project) -> WorkspaceConfiguration {
    WorkspaceConfiguration(
      initialFocus: .timeline,
      initialStatus: TransportStatus.make(project: project, position: .zero, selectionCount: 0))
  }
}
public enum TransportStatus {
  public static func make(
    project: Project, position: Time, selectionCount: Int,
    mode: String = "Project", inPoint: Time? = nil, outPoint: Time? = nil
  ) -> String {
    let rate = project.settings.frameRate
    return
      "\(mode)    \(Timecode.format(position, rate: rate))    \(project.settings.width) × \(project.settings.height) \(ProjectFormat.rateLabel(rate)) fps · \(ProjectFormat.sourceLabel(project.formatSource))    \(selectionCount) selected"
      + (inPoint.map { "    In " + Timecode.format($0, rate: rate) } ?? "")
      + (outPoint.map { "    Out " + Timecode.format($0, rate: rate) } ?? "")
  }
}
public struct LaunchOptions: Sendable {
  public var skimStats = false
  public var snapshot: URL?, liveCapture: URL?, project: URL?,
    size = CGSize(width: 1500, height: 950)
  public init(_ args: [String]) throws {
    var i = 0
    while i < args.count {
      if args[i] == "--skim-stats" {
        skimStats = true
        i += 1
        continue
      }
      guard i + 1 < args.count else { throw EditError.invalid("Missing argument value") }
      let value = args[i + 1]
      switch args[i] {
      case "--snapshot": snapshot = URL(fileURLWithPath: value)
      case "--live-capture": liveCapture = URL(fileURLWithPath: value)
      case "--project": project = URL(fileURLWithPath: value)
      case "--size":
        let fields = value.lowercased().split(separator: "x")
        guard fields.count == 2, let w = Double(fields[0]), let h = Double(fields[1]),
          w >= 1000, h >= 650, w <= 10000, h <= 10000
        else { throw EditError.invalid("--size requires WxH (1000x650 minimum)") }
        size = CGSize(width: w, height: h)
      default:
        throw EditError.invalid(
          "Usage: EditBetter [--snapshot OR --live-capture out.png --project project.editbetter] [--size WxH]"
        )
      }
      i += 2
    }
    if snapshot != nil && liveCapture != nil {
      throw EditError.invalid("Choose --snapshot OR --live-capture")
    }
    if (snapshot != nil || liveCapture != nil) && project == nil {
      throw EditError.invalid("Snapshot requires --project")
    }
  }
  public func open(decide: @Sendable (MediaConfirmation) async throws -> Bool) async throws
    -> OpenProject?
  {
    guard let project else { return nil }
    return await ProjectOpening.resolve(
      try await ProjectStore.open(project), snapshot: snapshot != nil || liveCapture != nil,
      decide: decide)
  }
}
public struct BreadcrumbSegment: Equatable, Sendable {
  public var name: String, depth: Int
}
public enum Breadcrumbs {
  public static func path(_ project: Project) throws -> [BreadcrumbSegment] {
    var segments = [BreadcrumbSegment(name: project.name, depth: 0)]
    var seq = project.root
    for (n, id) in project.timelineHistory.enumerated() {
      guard let item = TimelineAccess.item(id, in: seq) else {
        throw EditError.invalid("Breadcrumb item missing")
      }
      segments.append(BreadcrumbSegment(name: item.name, depth: n + 1))
      switch item.content {
      case .compound(let s), .storyline(let s): seq = s
      default: throw EditError.invalid("Breadcrumb is not a container")
      }
    }
    return segments
  }
  public static func back(project: Project, to depth: Int) throws -> EditOperation? {
    guard (0...project.timelineHistory.count).contains(depth) else {
      throw EditError.invalid("Breadcrumb depth invalid")
    }
    let count = project.timelineHistory.count - depth
    return count == 0 ? nil : .batch(Array(repeating: .back, count: count))
  }
}
public struct InspectorChoices: Sendable, Equatable {
  public static let roleAutoEnablesItems = false
  public var roles: [String], selectedRole: Int
  public var trackLabels: [Int: String]
  public static func make(project: Project, clips: [AssetClip]) -> InspectorChoices {
    let roles = Set(clips.compactMap { $0.effectiveRole(in: project) })
    let all: [AudioRole] = [.dialogue, .music, .effects]
    let mixed = roles.count > 1
    let ids = Set(
      clips.flatMap { c in
        project.assets.first { $0.id == c.assetID }?.audioTracks.map(\.index) ?? []
      })
    var labels: [Int: String] = [:]
    for index in ids {
      let tracks = clips.compactMap { c in
        project.assets.first { $0.id == c.assetID }?.audioTracks.first { $0.index == index }
      }
      labels[index] =
        "Track \(index)" + (!tracks.isEmpty && tracks.allSatisfy(\.silent) ? " · Silent" : "")
    }
    return InspectorChoices(
      roles: all.map { $0.rawValue.capitalized } + (mixed ? ["Mixed roles"] : []),
      selectedRole: mixed ? 3 : all.firstIndex { roles.contains($0) } ?? -1, trackLabels: labels)
  }
}
public enum BrowserMetadata {
  public static func duration(_ asset: Asset, rate: FrameRate) throws -> Time {
    asset.kind == .stillImage ? try TimelineItem.clip(asset, rate: rate).duration : asset.duration
  }
}
public struct MediaDrop: Sendable {
  public var operation: EditOperation, start: Time
  public func next(after clip: TimelineItem) throws -> Time { try start + clip.duration }
  public static func plan(
    project: Project, clip: TimelineItem, kind: MediaKind, at time: Time,
    lane: Int, tool: TimelineTool
  ) throws -> MediaDrop {
    let seq = try Editor.current(project)
    let end = try seq.duration
    if lane != 0 || (kind == .audioOnly && time < end) {
      return MediaDrop(
        operation: .connect(clip, at: time, lane: kind == .audioOnly ? min(-1, lane) : lane),
        start: time)
    }
    if tool == .position, time > end {
      return MediaDrop(
        operation: .batch([.append(.gap(try time - end)), .append(clip)]), start: time)
    }
    let start = try StorylineDrop.boundary(time, in: seq)
    return MediaDrop(
      operation: start == end ? .append(clip) : .insert(clip, at: start), start: start)
  }
}

// MARK: WO-07 lane L2-A (inspector): Clip menu enablement and the ONE mask-edit construction (PL-2).

/// Clip ▸ Add Keyer / Add Shape Mask / Add Draw Mask (`representedObject = "keyer:" + rawValue`). No `EditorCommand` case.
public enum KeyerMenuAction: String, CaseIterable, Sendable {
  case addKeyer, addShapeMask, addDrawMask
  public var title: String {
    switch self { case .addKeyer: return "Add Keyer"; case .addShapeMask: return "Add Shape Mask"; case .addDrawMask: return "Add Draw Mask" }
  }
  /// At least one selected video item and the keyer preview gate open (no drag, sample, sheet or Claude lock).
  public static func enabled(_ action: KeyerMenuAction, items: Int, gateOpen: Bool) -> Bool { items >= 1 && gateOpen }
}

/// One per-field change of a matte's mask (the hand path and, from L3-A, the `add_mask` / `set_mask` / `remove_mask`
/// routes call `KeyerMaskBuild.operation`, so hand = Claude by construction, KM-05).
public enum KeyerMaskChange: Equatable, Sendable {
  case add(shape: String)
  case setValues([String: Double])
  case setEnabled(Bool), setCombine(String), setInvert(Bool), setShape(String)
  case remove
}

/// BUILD-ONLY: returns the operation, never commits, never writes a preview store. It only COMPOSES S0-C2's frozen
/// `ColorInspectorActions` mask builders (PL-2 (a)-(c)): numeric paths = one `setMaskValue` per path (sorted, keyframe
/// aware at `playhead`); enabled / combine / invert / shape = per target, that target's OWN mask copy with the one field
/// changed, through `setMask` for that target alone (so each plane keeps its own geometry).
public enum KeyerMaskBuild {
  public static func operation(_ change: KeyerMaskChange, effect effectID: UUID, mask maskID: UUID?, items ids: Set<UUID>,
    project: Project, playhead: Time) throws -> EditOperation {
    let items = ColorInspectorActions.items(project: project, selection: ids)
    guard let effect = items.first?.effects.first(where: { $0.id == effectID }) else { throw EditError.invalid("unknown_effect") }
    switch change {
    case .add(let shape):
      return try ColorInspectorActions.addMask(effect: effect, items: items, shape: shape, project: project)
    case .remove:
      return try ColorInspectorActions.removeMask(effect: effect, maskID: try required(maskID), items: items, project: project)
    case .setValues(let values):
      let mask = try required(maskID)
      guard !values.isEmpty else { throw EditError.invalid("bad_request: no mask values") }
      let ops = try values.keys.sorted().map { path in
        try ColorInspectorActions.setMaskValue(effect: effect, maskID: mask, items: items, path: path, value: values[path]!, project: project, playhead: playhead)
      }
      return ops.count == 1 ? ops[0] : .named("Change Mask", .batch(ops))
    case .setEnabled, .setCombine, .setInvert, .setShape:
      let mask = try required(maskID)
      var ops: [EditOperation] = []
      for (itemID, targetEffect) in ColorInspectorActions.targets(effect: effect, items: items) {
        guard let item = items.first(where: { $0.id == itemID }),
          var own = item.effects.first(where: { $0.id == targetEffect })?.masks?.masks.first(where: { $0.id == mask }) else {
          throw EditError.invalid("unknown_mask: selection needs shared mask ids")
        }
        switch change {
        case .setEnabled(let on): own.enabled = on
        case .setInvert(let on): own.invert = on
        case .setCombine(let raw):
          guard let combine = MaskCombine(rawValue: raw) else { throw EditError.invalid("bad_value: combine") }
          own.combine = combine
        case .setShape(let raw):
          switch (own.shape, raw) {
          case (.rectangle(let r), "ellipse"), (.ellipse(let r), "ellipse"): own.shape = .ellipse(r)
          case (.ellipse(let r), "rectangle"), (.rectangle(let r), "rectangle"): own.shape = .rectangle(r)
          default: throw EditError.invalid("bad_value: shape")
          }
        default: break
        }
        ops.append(try ColorInspectorActions.setMask(effect: effect, maskID: mask, items: [item], mask: own, project: project))
      }
      return .named("Change Mask", .batch(ops))
    }
  }
  private static func required(_ id: UUID?) throws -> UUID {
    guard let id else { throw EditError.invalid("unknown_mask") }
    return id
  }
}

/// WO-07 L2-B (IN-04, MK-07): a mask field's ◀ ▶ (WO-05's per-row rule, `MotionEdits.keyTimes` + `previousKey/nextKey`):
/// for EVERY target, the keys of THAT row only (a numeric path's track, or `"points"` = the shape keys), each CONTENT
/// time mapped to TIMELINE time through the target's placement and kept only inside its visible range; then the nearest
/// strictly before / after the playhead across all targets. Enumerate → map → filter → choose (never a per-target
/// nearest content key first). Pure; `MaskEdits.previousKey/nextKey` (all tracks of a mask) is NOT this.
public enum MaskKeyNav {
  public static func times(path: String, effectID: UUID, maskID: UUID, items: Set<UUID>, project: Project) -> [Time] {
    guard let seq = try? Editor.current(project) else { return [] }
    var times: [Time] = []
    for id in items {
      guard let item = TimelineAccess.item(id, in: seq), let p = MotionTime.placement(of: id, in: seq),
        let mask = item.effects.first(where: { $0.id == effectID })?.masks?.masks.first(where: { $0.id == maskID }) else { continue }
      let content: [Time] = path == "points" ? mask.shapeKeys.map(\.time) : (mask.tracks.first { $0.path == path }?.keys.map(\.time) ?? [])
      for c in content {
        if let t = p.timeline(at: c), t >= p.visibleStart, t <= p.visibleEnd { times.append(t) }
      }
    }
    return times
  }
  public static func step(path: String, effectID: UUID, maskID: UUID, items: Set<UUID>, project: Project, playhead: Time, forward: Bool) -> Time? {
    let all = times(path: path, effectID: effectID, maskID: maskID, items: items, project: project)
    return forward ? all.filter { $0 > playhead }.min() : all.filter { $0 < playhead }.max()
  }
}
