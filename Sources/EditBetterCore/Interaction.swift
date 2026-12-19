import CoreGraphics
import Foundation

public enum EditorFocus: Sendable { case timeline, viewer, browser, inspector, other }
public enum FocusPolicy {
  public static func allows(_ command: EditorCommand, focus: EditorFocus) -> Bool {
    switch command {
    case .copy, .cut, .paste, .pasteConnected, .delete, .deleteGap, .toggleEnabled, .detachAudio, .volumeUp, .volumeDown, .blade,
      .bladeAll,
      .trimStart, .trimEnd, .nudgeLeft, .nudgeRight, .trimStartToPlayhead, .trimEndToPlayhead:
      return focus == .timeline || focus == .viewer
    default: return true
    }
  }
}
public struct NoticeState: Sendable {
  public var text: String?, until: Double = 0
  public init() {}
  public mutating func show(_ message: String, now: Double) {
    text = message
    until = now + 5
  }
  public func isActive(now: Double) -> Bool { text != nil && now < until }
  public func displayed(_ transport: String, now: Double) -> String {
    now < until ? (text ?? transport) : transport
  }
}
public enum InspectorPlan: Equatable, Sendable {
  case empty
  case gap(String)
  case container(String)
  case assets([UUID])
  /// WO-06 (9.1): a selected transition and a selected title each get their own panel.
  case transition(UUID)
  case title(UUID)
  public static func make(project: Project, selection: Set<UUID>) throws -> InspectorPlan {
    try make(project: project, selection: selection, transition: nil)
  }
  /// `transition` = the selected transition's id (lane 3's `Workspace.edge`), nil when none. It wins over
  /// a clip selection: the transition is what the person just clicked.
  public static func make(project: Project, selection: Set<UUID>, transition: UUID?) throws -> InspectorPlan {
    let seq = try Editor.current(project)
    if let transition, seq.transitions.contains(where: { $0.id == transition }) { return .transition(transition) }
    let ordered = seq.items + seq.items.flatMap { $0.connected.map(\.item) }
    let items = ordered.filter { selection.contains($0.id) }
    guard !items.isEmpty else { return .empty }
    let assets = items.filter {
      if case .asset = $0.content { return true }
      return false
    }
    if !assets.isEmpty { return .assets(assets.map(\.id)) }
    if items.count == 1, case .gap = items[0].content { return .gap(items[0].name) }
    if items.count == 1, case .title = items[0].content { return .title(items[0].id) }
    return .container(items.count == 1 ? items[0].name : "\(items.count) containers")
  }
}
public enum InspectorEdits {
  public static func track(project: Project, selection: Set<UUID>, index: Int, on: Bool) throws
    -> EditOperation
  {
    let seq = try Editor.current(project)
    var operations: [EditOperation] = []
    for id in selection.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item = TimelineAccess.item(id, in: seq), case .asset(let clip) = item.content,
        let asset = project.assets.first(where: { $0.id == clip.assetID }),
        asset.audioTracks.contains(where: { $0.index == index })
      else { continue }
      var enabled = Set(clip.enabledAudioTracks)
      if on { enabled.insert(index) } else { enabled.remove(index) }
      operations.append(.audioTracks([id], enabled: enabled.sorted()))
    }
    return .batch(operations)
  }
  public static func volume(project: Project, selection: Set<UUID>, value: Double) throws
    -> EditOperation
  {
    var preview = VolumeEditPreview(project: project, selection: selection)
    _ = try preview.preview(value: value)
    return preview.operation
  }
}
public struct RoleAssignment: Sendable {
  public var ids: Set<UUID>, mixedRoles: Set<AudioRole>, requiresConfirmation: Bool
  public var message: String {
    "This compound holds "
      + mixedRoles.map { $0.rawValue.capitalized }.sorted().joined(separator: " and ")
      + ". Relabel all of it?"
  }
  public static func make(project: Project, selection: Set<UUID>) throws -> RoleAssignment {
    let seq = try Editor.current(project)
    var ids: Set<UUID> = []
    var mixed: Set<AudioRole> = []
    func collect(_ item: TimelineItem) -> Set<AudioRole> {
      switch item.content {
      case .asset(let clip):
        ids.insert(item.id)
        return clip.effectiveRole(in: project).map { [$0] } ?? []
      case .compound(let s), .storyline(let s):
        return s.items.reduce(into: Set<AudioRole>()) { roles, item in
          roles.formUnion(collect(item))
          for c in item.connected { roles.formUnion(collect(c.item)) }
        }
      case .title: return []
      case .gap: return []
      }
    }
    for id in selection {
      if let item = TimelineAccess.item(id, in: seq) {
        let roles = collect(item)
        if roles.count > 1 { mixed.formUnion(roles) }
      }
    }
    return RoleAssignment(ids: ids, mixedRoles: mixed, requiresConfirmation: !mixed.isEmpty)
  }
  public func operation(_ role: AudioRole, confirmed: Bool = false) -> EditOperation? {
    guard !requiresConfirmation || confirmed else { return nil }
    return .assignRole(ids, role)
  }
}
public enum StorylineDrop {
  public static func boundary(_ time: Time, in seq: Sequence) throws -> Time {
    var start = Time.zero
    var points: [Time] = [.zero]
    for item in seq.items {
      start = try start + item.duration
      points.append(start)
    }
    return points.min { a, b in absTime(a, time) < absTime(b, time) } ?? .zero
  }
  private static func absTime(_ a: Time, _ b: Time) -> Time {
    (try? max(a, b) - min(a, b)) ?? .zero
  }
}
public enum ConnectedLanes {
  /// Normalize every edited sequence recursively, before the single undo snapshot
  /// is registered. Stable timeline order decides which clip keeps its lane.
  public static func normalize(_ seq: inout Sequence, previous: Sequence? = nil) throws {
    // WO-05 lane 2 (M6): the previous sequence's items are looked up through one index built once,
    // in exactly `TimelineAccess.item`'s order (primaries, then connected items; the first match wins),
    // instead of a fresh linear search per item. Same result; a 600-clip timeline went from ~17 ms
    // to well under 1 ms per edit, and a value scrub runs several of these per mouse move.
    let priorIndex = previous.map(priorChildren)
    for i in seq.items.indices {
      func children(_ item: inout TimelineItem) throws {
        let prior: Sequence? = priorIndex?[item.id] ?? nil
        switch item.content {
        case .compound(var s):
          try normalize(&s, previous: prior)
          item.content = .compound(s)
        case .storyline(var s):
          try normalize(&s, previous: prior)
          item.content = .storyline(s)
        default: break
        }
      }
      try children(&seq.items[i])
      for c in seq.items[i].connected.indices { try children(&seq.items[i].connected[c].item) }
    }
    var placements: [(Int, Int, Time, Time, Int, Int)] = []
    var start = Time.zero
    var ordinal = 0
    for i in seq.items.indices {
      for (j, c) in seq.items[i].connected.enumerated() {
        let at = try start + c.anchor
        placements.append((i, j, at, try at + c.item.duration, c.lane, ordinal))
        ordinal += 1
      }
      start = try start + seq.items[i].duration
    }
    var old: [UUID: (UUID, Time, Int)] = [:]
    if let previous {
      var at = Time.zero
      for parent in previous.items {
        for c in parent.connected { old[c.id] = (parent.id, try at + c.anchor, c.lane) }
        at = try at + parent.duration
      }
    }
    func unchanged(_ placement: (Int, Int, Time, Time, Int, Int)) -> Bool {
      let c = seq.items[placement.0].connected[placement.1]
      guard let prior = old[c.id] else { return false }
      return prior.0 == c.parentID && prior.1 == placement.2 && prior.2 == placement.4
    }
    placements.sort {
      let a = unchanged($0)
      let b = unchanged($1)
      if a != b { return a }
      return $0.2 == $1.2 ? $0.5 < $1.5 : $0.2 < $1.2
    }
    var placed: [(Time, Time, Int)] = []
    for (i, j, at, end, requested, _) in placements {
      let occupied = Set(placed.filter { $0.0 < end && $0.1 > at }.map { $0.2 })
      let lane = try nearest(
        requested, avoiding: occupied, outwardOnly: !unchanged((i, j, at, end, requested, 0)))
      seq.items[i].connected[j].lane = lane
      placed.append((at, end, lane))
    }
  }
  /// id → the compound/storyline sequence of the item `TimelineAccess.item(id, in: previous)` returns
  /// (nil for any other content), first match winning exactly as that linear search does.
  public static func priorChildren(_ previous: Sequence) -> [UUID: Sequence?] {
    var index: [UUID: Sequence?] = [:]
    index.reserveCapacity(previous.items.count)
    func add(_ item: TimelineItem) {
      guard index[item.id] == nil else { return }
      switch item.content {
      case .compound(let s), .storyline(let s): index[item.id] = .some(s)
      default: index[item.id] = .some(nil)
      }
    }
    for item in previous.items { add(item) }
    for item in previous.items { for c in item.connected { add(c.item) } }
    return index
  }
  private static func nearest(
    _ requested: Int, avoiding occupied: Set<Int>, outwardOnly: Bool = false
  ) throws -> Int {
    guard occupied.contains(requested) else { return requested }
    let side = requested < 0 ? -1 : 1
    var distance = 1
    while true {
      let (outward, overflow) = requested.addingReportingOverflow(distance * side)
      guard !overflow else { throw EditError.invalid("Connected lane overflow") }
      if !occupied.contains(outward) { return outward }
      let (inward, bad) = requested.subtractingReportingOverflow(distance * side)
      if !outwardOnly && !bad && ((side > 0 && inward > 0) || (side < 0 && inward < 0))
        && !occupied.contains(inward)
      {
        return inward
      }
      distance += 1
    }
  }
  public static func free(
    in seq: Sequence, at time: Time, duration: Time, requested: Int, excluding: UUID? = nil
  ) throws -> Int {
    var occupied: Set<Int> = []
    var start = Time.zero
    let end = try time + duration
    for item in seq.items {
      for c in item.connected where c.id != excluding {
        let a = try start + c.anchor
        let b = try a + c.item.duration
        if a < end && b > time { occupied.insert(c.lane) }
      }
      start = try start + item.duration
    }
    return try nearest(requested, avoiding: occupied)
  }
}

/// Disposable review-only UI state. Ordinary project packages need no such file.
public struct SnapshotReviewState: Codable, Sendable {
  public var selection: Set<UUID>, editLeft: UUID, editRight: UUID
  public var playhead: Time, skimmer: Time, rangeStart: Time, rangeEnd: Time
  public var zoom: Double?, scrollFrame: Int64?, scrollY: Double?, scrollX: Double?,
    topFraction: Double?
  public init(
    selection: Set<UUID>, editLeft: UUID, editRight: UUID, playhead: Time,
    skimmer: Time, rangeStart: Time, rangeEnd: Time, zoom: Double? = nil, scrollFrame: Int64? = nil,
    scrollY: Double? = nil, scrollX: Double? = nil, topFraction: Double? = nil
  ) {
    self.selection = selection
    self.editLeft = editLeft
    self.editRight = editRight
    self.playhead = playhead
    self.skimmer = skimmer
    self.rangeStart = rangeStart
    self.rangeEnd = rangeEnd
    self.zoom = zoom
    self.scrollFrame = scrollFrame
    self.scrollY = scrollY
    self.scrollX = scrollX
    self.topFraction = topFraction
  }
}

/// Shared hand-control plan. The command side uses the same ColorEdits primitives.
public enum ColorInspectorActions {
  public static func items(project: Project, selection: Set<UUID>) -> [TimelineItem] {
    guard let sequence = try? Editor.current(project) else { return [] }
    return selection.sorted { $0.uuidString < $1.uuidString }.compactMap {
      TimelineAccess.item($0, in: sequence)
    }.filter { $0.hasVideo(in: project) }
  }
  public static func commonEffects(_ items: [TimelineItem]) -> [Effect] {
    guard let first = items.first else { return [] }
    return first.effects.filter { effect in items.allSatisfy { $0.effects.contains { $0.id == effect.id && $0.payload.kind == effect.payload.kind } } }
  }
  /// Old v2 blades have different migrated ids: only Custom LUT rows may match by digest.
  public static func targets(effect: Effect, items: [TimelineItem]) -> [(UUID, UUID)] {
    let shared = items.allSatisfy { $0.effects.contains { $0.id == effect.id } }
    return items.compactMap { item in
      if shared { return (item.id, effect.id) }
      guard case .customLUT(let ref) = effect.payload else { return nil }
      let matches = item.effects.filter { candidate in
        if case .customLUT(let own) = candidate.payload { return own.digest == ref.digest }
        return false
      }
      // A legacy item had only one LUT. Repeated same-digest rows in newer
      // independent stacks are ambiguous, so require a shared id for those.
      guard matches.count == 1 else { return nil }
      return (item.id, matches[0].id)
    }
  }
  public static func displayedEffects(_ items: [TimelineItem]) -> [Effect] {
    var rows = commonEffects(items)
    guard let first = items.first else { return rows }
    for effect in first.effects where !rows.contains(where: { $0.id == effect.id }) {
      if case .customLUT = effect.payload, targets(effect: effect, items: items).count == items.count { rows.append(effect) }
    }
    return first.effects.filter { effect in rows.contains { $0.id == effect.id } }
  }
  public static func value(effect: Effect, items: [TimelineItem], path: String) -> ParamValue? {
    let values = targets(effect: effect, items: items).compactMap { itemID, effectID in
      items.first { $0.id == itemID }?.effects.first { $0.id == effectID }.flatMap { try? EffectPath.get($0, path: path) }
    }
    guard values.count == items.count,let first = values.first, values.allSatisfy({ $0 == first }) else { return nil }
    return first
  }
  public static func set(effect: Effect, items: [TimelineItem], values: [String: ParamValue], project: Project? = nil) throws -> EditOperation {
    // Preflight every path before a single undoable batch is published.
    var operations: [EditOperation] = []
    let targets = targets(effect: effect, items: items)
    guard targets.count == items.count else { throw EditError.invalid("unknown_effect: selection needs shared effect ids") }
    for (itemID, effectID) in targets {
      guard let old = items.first(where: { $0.id == itemID })?.effects.first(where: { $0.id == effectID }) else { continue }
      var validated=old
      for path in values.keys.sorted() { validated=try EffectPath.set(validated,path:path,value:values[path]!) }
      if values["key"] != nil || values["key_picked"] != nil {
        guard let project,case .keyer(let keyer)=validated.payload else { throw EditError.invalid("not_a_keyer: key edits require the project") }
        operations.append(try KeyerEdits.setKey(items:[itemID],effectID:effectID,project:project,keys:[itemID:keyer.key],picked:keyer.keyPicked))
      }
      for path in values.keys.sorted() where path != "key" && path != "key_picked" {
        operations.append(ColorEdits.setParam(items: [itemID], effectID: effectID, path: path, value: values[path]!))
      }
    }
    return .batch(operations)
  }
  public static func commonMasks(effect: Effect, items: [TimelineItem]) -> [EffectMask] {
    let targets=targets(effect:effect,items:items)
    guard targets.count == items.count,let first=items.first?.effects.first(where: { $0.id == effect.id }) else { return [] }
    return (first.masks?.masks ?? []).filter { mask in
      targets.allSatisfy { itemID,effectID in items.first(where: { $0.id == itemID })?.effects.first(where: { $0.id == effectID })?.masks?.masks.contains(where: { $0.id == mask.id }) == true }
    }
  }
  public static func maskValue(effect: Effect, maskID: UUID, items: [TimelineItem], path: String, project: Project, playhead: Time) -> Double? {
    let targets=targets(effect:effect,items:items)
    guard targets.count == items.count,let sequence=try? Editor.current(project) else { return nil }
    let values=targets.compactMap { itemID,effectID -> Double? in
      guard let mask=items.first(where: { $0.id == itemID })?.effects.first(where: { $0.id == effectID })?.masks?.masks.first(where: { $0.id == maskID }) else { return nil }
      let tau=MotionTime.contentTime(of:itemID,at:playhead,in:sequence)
      if (!mask.tracks.isEmpty || !mask.shapeKeys.isEmpty) && tau == nil { return nil }
      return try? MaskEdits.get(MaskEval.mask(mask,at:tau ?? .zero),path:path)
    }
    guard values.count == items.count,let first=values.first,values.allSatisfy({ $0 == first }) else { return nil }
    return first
  }
  public static func maskSide(effect: Effect, items: [TimelineItem]) -> MaskSide? {
    let targets=targets(effect:effect,items:items)
    let values=targets.compactMap { itemID,effectID in items.first(where: { $0.id == itemID })?.effects.first(where: { $0.id == effectID })?.masks?.side }
    guard values.count == items.count,let first=values.first,values.allSatisfy({ $0 == first }) else { return nil }
    return first
  }
  private static func maskTargets(effect: Effect, items: [TimelineItem], maskID: UUID? = nil) throws -> Set<UUID> {
    let targets=targets(effect:effect,items:items)
    guard !items.isEmpty,targets.count == items.count else { throw EditError.invalid("unknown_effect: selection needs shared effect ids") }
    if let maskID, !commonMasks(effect:effect,items:items).contains(where: { $0.id == maskID }) { throw EditError.invalid("unknown_mask: selection needs shared mask ids") }
    return Set(targets.map { $0.0 })
  }
  private static func checkedMask(_ operation: EditOperation, items: Set<UUID>, project: Project) throws -> EditOperation {
    try MaskMediaValidation.requireOnline(items:items,project:project)
    var trial=try Editor(project);try trial.apply(operation)
    return operation
  }
  public static func addMask(effect: Effect, items: [TimelineItem], shape: String, project: Project) throws -> EditOperation {
    try MaskEdits.addMask(items:maskTargets(effect:effect,items:items),effectID:effect.id,shape:shape,project:project)
  }
  public static func addMask(effect: Effect, items: [TimelineItem], shape: MaskShape, project: Project) throws -> EditOperation {
    try MaskEdits.addMask(items:maskTargets(effect:effect,items:items),effectID:effect.id,shape:shape,project:project)
  }
  public static func setMaskValue(effect: Effect, maskID: UUID, items: [TimelineItem], path: String, value: Double, project: Project, playhead: Time) throws -> EditOperation {
    try MaskEdits.setValue(path:path,value:value,items:maskTargets(effect:effect,items:items,maskID:maskID),effectID:effect.id,maskID:maskID,project:project,playhead:playhead)
  }
  public static func setMask(effect: Effect, maskID: UUID, items: [TimelineItem], mask: EffectMask, project: Project) throws -> EditOperation {
    let ids=try maskTargets(effect:effect,items:items,maskID:maskID)
    return try checkedMask(.named("Change Mask",.setMask(ids,effectID:effect.id,maskID:maskID,mask)),items:ids,project:project)
  }
  public static func setMaskPoints(effect: Effect, maskID: UUID, items: [TimelineItem], points: [BezierPoint], project: Project, playhead: Time) throws -> EditOperation {
    let ids=try maskTargets(effect:effect,items:items,maskID:maskID)
    return try checkedMask(.named("Change Mask",.setMaskPoints(ids,effectID:effect.id,maskID:maskID,points:points,at:playhead)),items:ids,project:project)
  }
  public static func removeMask(effect: Effect, maskID: UUID, items: [TimelineItem], project: Project) throws -> EditOperation {
    let ids=try maskTargets(effect:effect,items:items,maskID:maskID)
    return try checkedMask(.named("Remove Mask",.removeMask(ids,effectID:effect.id,maskID:maskID)),items:ids,project:project)
  }
  public static func moveMask(effect: Effect, maskID: UUID, items: [TimelineItem], toIndex: Int, project: Project) throws -> EditOperation {
    let ids=try maskTargets(effect:effect,items:items,maskID:maskID)
    return try checkedMask(.named("Move Mask",.moveMask(ids,effectID:effect.id,maskID:maskID,toIndex:toIndex)),items:ids,project:project)
  }
  public static func setMaskSide(effect: Effect, items: [TimelineItem], side: MaskSide, project: Project) throws -> EditOperation {
    let ids=try maskTargets(effect:effect,items:items)
    return try checkedMask(.named(side == .outside ? "Mask Outside" : "Mask Inside",.setMaskSide(ids,effectID:effect.id,side)),items:ids,project:project)
  }
  public static func toggleMaskKeyframe(effect: Effect, maskID: UUID, items: [TimelineItem], path: String, project: Project, playhead: Time) throws -> EditOperation {
    try MaskEdits.toggleKeyframe(path:path,items:maskTargets(effect:effect,items:items,maskID:maskID),effectID:effect.id,maskID:maskID,project:project,playhead:playhead)
  }
  public static func clearMaskAnimation(effect: Effect, maskID: UUID, items: [TimelineItem], project: Project, playhead: Time) throws -> EditOperation {
    try MaskEdits.clearAnimation(items:maskTargets(effect:effect,items:items,maskID:maskID),effectID:effect.id,maskID:maskID,project:project,playhead:playhead)
  }
  public static func setMaskKeyframe(effect: Effect, maskID: UUID, items: [TimelineItem], path: String, value: Double?, interp: KeyInterp?, project: Project, playhead: Time) throws -> EditOperation {
    let ids=try maskTargets(effect:effect,items:items,maskID:maskID)
    return try checkedMask(.named("Set Mask Keyframe",.setMaskKeyframe(ids,effectID:effect.id,maskID:maskID,path:path,at:playhead,value:value,interp:interp)),items:ids,project:project)
  }
  public static func removeMaskKeyframe(effect: Effect, maskID: UUID, items: [TimelineItem], path: String, project: Project, playhead: Time) throws -> EditOperation {
    let ids=try maskTargets(effect:effect,items:items,maskID:maskID)
    return try checkedMask(.named("Remove Mask Keyframe",.removeMaskKeyframe(ids,effectID:effect.id,maskID:maskID,path:path,at:playhead)),items:ids,project:project)
  }
  public static func inputProfile(project: Project, selection: Set<UUID>, profile: InputProfile?) -> (EditOperation, disabled: Int) {
    let assets = Set(items(project: project, selection: selection).compactMap { item -> UUID? in
      if case .asset(let clip) = item.content { return clip.assetID }; return nil
    })
    var operations: [EditOperation] = [.setInputProfileOverride(assets, profile)]
    var disabled = 0
    func visit(_ item: TimelineItem) {
      if case .asset(let clip) = item.content, assets.contains(clip.assetID),
        let asset = project.assets.first(where: { $0.id == clip.assetID }) {
        let effective = profile ?? asset.inputProfile ?? .unknown
        for effect in item.effects where effect.enabled {
          if case .customLUT(let ref) = effect.payload, ref.enabled, !ref.accepts(effective) {
            operations.append(ColorEdits.setParam(items: [item.id], effectID: effect.id, path: "enabled", value: .bool(false)))
            disabled += 1
          }
        }
      }
      switch item.content { case .compound(let s), .storyline(let s): s.items.forEach(visit); default: break }
      item.connected.forEach { visit($0.item) }
    }
    project.root.items.forEach(visit)
    return (.named("Change Camera Log", .batch(operations)), disabled)
  }
}

/// Receipt arbitration is shared by the live viewer and its model checks.
public enum ViewerReceiptPolicy {
  public static func accepts(context: UInt64, motion: UInt64, currentContext: UInt64,
    currentMotion: UInt64, moving: Bool, settled: Bool) -> Bool {
    context == currentContext && motion == currentMotion && (settled ? !moving : moving)
  }
}

public enum ColorWheelGeometry {
  public static func puck(x: Double, y: Double, radius: Double) -> (angle: Double, amount: Double) {
    (atan2(y, x)*180 / .pi, min(0.15, hypot(x, y)/max(1, radius)*0.15))
  }
  public static func handle(initial: Double, delta: Double, brightness: Bool, fine: Bool) -> Double {
    let range: ClosedRange<Double> = brightness ? -1...1 : 0...2
    return relativeScalar(initial: initial, delta: delta * 2 * (fine && brightness ? 0.25 : 1), range: range, fine: fine && !brightness)
  }
}

/// A press is inert. Only a relative movement past three points can edit a control.
public struct ColorPointerGesture: Sendable {
  public enum Kind: Sendable {
    case scalar(initial: Double, unitsPerPoint: Double, range: ClosedRange<Double>, pinned: Bool = false)
    case puck(angle: Double, amount: Double, radius: Double)
  }
  public let origin: CGPoint, kind: Kind, fine: Bool
  public private(set) var crossedThreshold = false, changed = false
  public init(origin: CGPoint, kind: Kind, fine: Bool = false) {
    self.origin = origin; self.kind = kind; self.fine = fine
  }
  public mutating func update(_ point: CGPoint) -> [String: Double]? {
    let dx = Double(point.x-origin.x), dy = Double(origin.y-point.y)
    guard crossedThreshold || hypot(dx,dy) >= 3 else { return nil }
    crossedThreshold = true
    switch kind {
    case .scalar(let initial, let units, let range, let pinned):
      let value = ColorWheelGeometry.relativeScalar(initial: initial,
        delta: dx*units, range: range, fine: fine, pinStart:pinned)
      changed = value != initial
      return ["value":value]
    case .puck(let angle, let amount, let radius):
      let value = ColorWheelGeometry.relativePuck(angle: angle, amount: amount,
        dx: dx, dy: dy, radius: radius, fine: fine)
      changed = value.angle != angle || value.amount != amount
      return ["angle":value.angle,"amount":value.amount]
    }
  }
}
extension ColorWheelGeometry {
  public static func periodicAngle(_ angle: Double) -> Double {
    let r=angle.truncatingRemainder(dividingBy:360)
    return r < 0 ? r+360 : r
  }
  public static func displayAmount(_ amount: Double) -> Double {
    abs(amount) >= 0.15 ? (amount < 0 ? -0.15 : 0.15) : amount
  }
  public static func relativeScalar(initial: Double, delta: Double,
    range: ClosedRange<Double>, fine: Bool, pinStart: Bool = true) -> Double {
    guard delta != 0 else { return initial }
    if !pinStart && !range.contains(initial) { return initial + delta * (fine ? 0.1 : 1) }
    let display = max(range.lowerBound, min(range.upperBound, initial))
    let value = display + delta * (fine ? 0.1 : 1)
    return max(range.lowerBound,min(range.upperBound,value))
  }
  public static func relativePuck(angle: Double, amount: Double, dx: Double,
    dy: Double, radius: Double, fine: Bool) -> (angle: Double, amount: Double) {
    guard dx != 0 || dy != 0 else { return (angle,amount) }
    let scale = fine ? 0.1 : 1, unit = max(1,radius)/0.15
    let display = displayAmount(amount), radians = periodicAngle(angle) * .pi/180
    let x = cos(radians)*display*unit + dx*scale
    let y = sin(radians)*display*unit + dy*scale
    let resultAmount = hypot(x,y)/unit
    return (atan2(y,x)*180 / .pi, min(0.15,resultAmount))
  }
}

public enum ColorControlValue {
  public static func text(_ value: Double) -> String {
    guard value.isFinite else { return String(value) }
    if abs(value) < 0.005 { return "0" }
    var text = String(format:"%.2f", locale:Locale(identifier:"en_US_POSIX"), value)
    while text.hasSuffix("0") { text.removeLast() }
    if text.hasSuffix(".") { text.removeLast() }
    return text == "-0" ? "0" : text
  }
  public static func editedNumber(_ text: String, displayed _: String,
    current: Double?, didChange: Bool = false) -> Double? {
    let normalised=text.replacingOccurrences(of:"−",with:"-").replacingOccurrences(of:"–",with:"-")
    guard didChange, let value = Double(normalised), value.isFinite,
      current != value else { return nil }
    return value
  }
  public static func combinedEnabled(_ effect: Effect) -> Bool {
    if case .customLUT(let reference) = effect.payload { return effect.enabled && reference.enabled }
    return effect.enabled
  }
}

/// Detection/proxy bookkeeping does not alter a hand gesture's effect snapshot.
public enum ColorProjectChange {
  public static func isBookkeeping(from old: Project, to new: Project) -> Bool {
    guard old.id == new.id, old.root == new.root, old.looks == new.looks,
      old.settings == new.settings, old.timelineHistory == new.timelineHistory,
      old.assets.map(\.id) == new.assets.map(\.id) else { return false }
    func colorInput(_ asset: Asset) -> Asset {
      var asset = asset
      asset.proxy = nil; asset.proxyFailure = nil; asset.proxyCancelled = nil
      asset.proxyRequestedSize = nil; asset.inputProfile = nil; asset.inputProfileSource = nil
      return asset // manual override, identity, path and tracks remain significant
    }
    return old.assets.map(colorInput) == new.assets.map(colorInput)
  }
}

public struct ViewerSettleKey: Equatable, Sendable {
  public let contextGeneration: UInt64, motionGeneration: UInt64
  public let kind: ViewerRenderContext.Kind, time: Time
  public init(contextGeneration: UInt64, motionGeneration: UInt64,
    kind: ViewerRenderContext.Kind, time: Time) {
    self.contextGeneration=contextGeneration; self.motionGeneration=motionGeneration
    self.kind=kind; self.time=time
  }
  public func samePictureBasis(as other: ViewerSettleKey) -> Bool {
    kind == other.kind && time == other.time
  }
}
/// One identity gate for timer retries, time changes and no-flash overlay retention.
public struct ViewerRestState: Sendable {
  public private(set) var current: ViewerSettleKey?, pending: ViewerSettleKey?,
    displayed: ViewerSettleKey?, failed: ViewerSettleKey?
  public init() {}
  @discardableResult public mutating func advance(to key: ViewerSettleKey,
    preserveOverlay: Bool) -> Bool {
    guard current != key else { return false }
    current=key; pending=nil
    if failed != key { failed=nil }
    if !preserveOverlay { displayed=nil }
    return true
  }
  public mutating func cancel(clearOverlay: Bool) {
    pending=nil
    if clearOverlay { displayed=nil }
  }
  public mutating func request(_ key: ViewerSettleKey) -> Bool {
    guard current == key, pending == nil, failed != key else { return false }
    pending=key; return true
  }
  public func accepts(_ key: ViewerSettleKey) -> Bool { current == key && pending == key }
  @discardableResult public mutating func fail(_ key: ViewerSettleKey) -> Bool {
    guard accepts(key) else { return false }
    pending=nil; failed=key; return true
  }
  @discardableResult public mutating func complete(_ key: ViewerSettleKey) -> Bool {
    guard accepts(key) else { return false }
    pending=nil; displayed=key; failed=nil; return true
  }
  public mutating func requestProxyAfterFailure(_ key: ViewerSettleKey) -> Bool {
    guard current == key, failed == key, pending == nil else { return false }
    pending=key; return true
  }
  public mutating func displayProxyAfterFailure(_ key: ViewerSettleKey) {
    guard accepts(key), failed == key else { return }
    displayed=key; pending=nil
  }
}

extension ViewerReceiptPolicy {
  public static func contextForDisplay(receipt: DisplayedFrameReceipt?,
    captured: ViewerRenderContext?, generation: UInt64) -> ViewerRenderContext? {
    guard let receipt, let captured, receipt.contextGeneration == captured.generation,
      receipt.contextGeneration == generation, receipt.time == captured.time else { return nil }
    return captured
  }
}


extension ColorInspectorActions {
  public static func cameraEvidence(_ asset: Asset) -> String {
    if let evidence=asset.inputProfileSource, !evidence.isEmpty { return evidence }
    if let detected=asset.inputProfile, detected != .unknown { return "Detected at import (no details recorded)" }
    return "No camera metadata evidence"
  }
  /// Renderer warning order is monotonic over prefixes of an already-expanded list.
  /// Map those emitted notes back to top-level rows, including rows containing Looks.
  public static func warningNotes(effects:[Effect],profile:InputProfile,looks:[Look]) -> [UUID:String] {
    let expanded=ColorDomains.expanded(effects,looks:looks)
    let warnings=ColorPipeline.warnings(expanded,profile:profile)
    var notes=[UUID:String](), offset=0
    for row in effects {
      let count=ColorDomains.expanded([row],looks:looks).count
      let before=ColorPipeline.warnings(Array(expanded.prefix(offset)),profile:profile).count
      offset += count
      let after=ColorPipeline.warnings(Array(expanded.prefix(offset)),profile:profile).count
      if after > before, after <= warnings.count { notes[row.id]=warnings[before..<after].joined(separator:" · ") }
    }
    for (i,effect) in effects.enumerated() where ColorDomains.topLevelDomain(row:i,in:effects,profile:profile,looks:looks) == .conversion {
      if effect.masks?.masks.contains(where: { if case .face = $0.shape { return true };return false }) == true { notes[effect.id]="Face fixes don't apply to the conversion." }
    }
    return notes
  }
}

/// Curve point tracking uses the same inert press / three-point threshold as wheels.
public struct CurvePointGesture: Sendable {
  public let origin: CGPoint, initial: CurvePoint, graph: CGRect
  public let xRange: ClosedRange<Double>, yRange: ClosedRange<Double>, fine: Bool
  public private(set) var crossedThreshold = false
  public init(origin: CGPoint, initial: CurvePoint, graph: CGRect,
    xRange: ClosedRange<Double>, yRange: ClosedRange<Double>, fine: Bool) {
    self.origin=origin; self.initial=initial; self.graph=graph
    self.xRange=xRange; self.yRange=yRange; self.fine=fine
  }
  public mutating func update(_ point: CGPoint, lowerX: Double, upperX: Double) -> CurvePoint? {
    let dx=Double(point.x-origin.x), dy=Double(origin.y-point.y)
    guard crossedThreshold || hypot(dx,dy) >= 3 else { return nil }
    crossedThreshold=true
    let scale=fine ? 0.1 : 1.0
    let x=initial.x+dx/Double(max(1,graph.width))*(xRange.upperBound-xRange.lowerBound)*scale
    let y=initial.y+dy/Double(max(1,graph.height))*(yRange.upperBound-yRange.lowerBound)*scale
    // Existing values outside the graph's UI range survive clicks and relative moves.
    let boundedY=yRange.contains(initial.y) ? max(yRange.lowerBound,min(yRange.upperBound,y)) : y
    return CurvePoint(x:max(lowerX,min(upperX,x)),y:boundedY)
  }
}

/// One implementation for the curve editor's drawing and click-add: the engine's own
/// spline (ColorMath.Spline), so the drawn curve is the rendered curve, seam included.
public enum CurveEditing {
  public static func value(_ points: [CurvePoint], at x: Double, hue: Bool, identity: Bool, neutral: Double) -> Double {
    guard !points.isEmpty else { return identity ? x : neutral }
    return ColorMath.Spline(Curve(points:points),defaultValue:neutral,periodic:hue,linearExtension:identity).value(x)
  }
  /// N2-I1-03 / N2-L3-01: a click adds the knot ON the current curve, so adding never
  /// changes the picture; only a later drag changes y (relative, CurvePointGesture).
  /// On an empty/inert curve (all knots on neutral, or on y = x for RGB/luma) the knot
  /// lands exactly on it, so the rendered pixels stay bit-identical. Empty RGB/luma
  /// curves first seed the identity endpoints (0,0),(1,1). Nil = no add (32-knot cap
  /// or an existing knot at this x).
  public static func adding(_ points: [CurvePoint], x: Double, hue: Bool, identity: Bool, neutral: Double) -> (points: [CurvePoint], knot: CurvePoint)? {
    var working=points.sorted { $0.x < $1.x }
    guard working.count < 32, !working.contains(where: { abs($0.x-x) < 0.000001 }) else { return nil }
    let inert=identity ? working.allSatisfy { $0.y == $0.x } : working.allSatisfy { $0.y == neutral }
    let knot=CurvePoint(x:x,y:inert ? (identity ? x : neutral) : value(working,at:x,hue:hue,identity:identity,neutral:neutral))
    if identity && working.isEmpty { working=[CurvePoint(x:0,y:0),CurvePoint(x:1,y:1)].filter { abs($0.x-x) >= 0.000001 } }
    working.append(knot); working.sort { $0.x < $1.x }
    return (working,knot)
  }
}

extension ColorEdits {
  /// UI conversion chooser: replace a selected conversion row without losing its identity.
  /// EffectPath has no payload-kind path; ordinary parameter controls still use setParam.
  public static func replaceConversion(items:Set<UUID>,effectID:UUID,payload:EffectPayload,project:Project) throws -> EditOperation {
    guard payload.kind == "custom_lut" || payload.kind == "conversion" else { throw EditError.invalid("Conversion chooser needs a LUT or exact conversion") }
    let seq=try Editor.current(project)
    let operations=try items.sorted(by: { $0.uuidString<$1.uuidString }).compactMap { id -> EditOperation? in
      guard var row=TimelineAccess.item(id,in:seq)?.effects.first(where: { $0.id==effectID }) else { return nil }
      guard row.payload.kind == "custom_lut" || row.payload.kind == "conversion" else { throw EditError.invalid("Select a conversion row") }
      row.payload=payload;try row.validate()
      return .setEffect([id],effectID:effectID,row)
    }
    return .batch(operations)
  }
}

// MARK: - WO-05 lane 2: the video inspector (VI-01…VI-04, ME-04, MV-08)
//
// Pure plan and helpers behind `Sources/EditBetter/VideoInspectorSection.swift`, kept in Core so
// ebcheck (which links only EditBetterCore) checks exactly what the inspector shows and writes.
// Every EDIT goes through the frozen `MotionEdits` builders (MC-C1: a hand move and a Claude move are
// the same edit by construction); nothing here writes a project on its own.

public enum VideoInspectorKeyState: Equatable, Sendable { case none, some, all }

/// One value box. `name` is the builder's display parameter (`MotionEdits.set`), so a typed value goes
/// to exactly that path (VI-03: "writes only the touched path").
public struct VideoInspectorField: Equatable, Sendable {
  public var name: String
  public var label: String
  public var unit: MotionUnit
  /// Display units; nil = "Mixed" (several clips differ, or Scale X ≠ Scale Y for Scale (All)).
  public var value: Double?
  public var text: String
  /// A keyframe track exists on this field's path on at least one target.
  public var keyed: Bool
  /// MM-06: at least one target can take a typed value right now.
  public var editable: Bool
  public var tooltip: String?
}
public struct VideoInspectorRow: Equatable, Sendable {
  /// `MotionEdits.toggleKeyframe` / `previousKey` / `nextKey` name ("position" and "scale.all" act on both axes).
  public var name: String
  public var title: String
  public var fields: [VideoInspectorField]
  public var key: VideoInspectorKeyState
  /// The diamond works only on targets under the playhead (MM-06).
  public var keyEnabled: Bool
  /// ◀ ▶: timeline times of the nearest key before / after the playhead (VI-02), nil = disabled.
  public var previous: Time?
  public var next: Time?
}
public struct VideoInspectorSectionPlan: Equatable, Sendable {
  public var section: MotionSection
  public var rows: [VideoInspectorRow]
  /// Something in the section differs from its defaults (the reset arrow).
  public var canReset: Bool
}
public struct VideoInspectorPlan: Equatable, Sendable {
  public enum Visibility: Equatable, Sendable { case hidden, storylineNote, fields }
  public static let storylineNote = "No Transform on a connected storyline."
  public var visibility: Visibility
  /// Picture targets (video, still, compound) in uuid order: what every builder call receives.
  public var items: [UUID]
  public var sections: [VideoInspectorSectionPlan]
  /// VI-04 focus row: Focus X %, Focus Y % (empty with placeholder when no target has one).
  public var focus: [VideoInspectorField]
  public var hasFocus: Bool
  /// Every target contains the playhead (fields show the playhead's values).
  public var atPlayhead: Bool
  /// Nothing selected that has a picture.
  public static let hidden = VideoInspectorPlan(visibility: .hidden, items: [], sections: [], focus: [], hasFocus: false, atPlayhead: false)

  public static let rowLayout: [(MotionSection, [(name: String, title: String, fields: [(name: String, label: String)])])] = [
    (.compositing, [("opacity", "Opacity", [("opacity", "")])]),
    (.transform, [
      ("position", "Position", [("position.x", "X"), ("position.y", "Y")]),
      ("rotation", "Rotation", [("rotation", "")]),
      ("scale.all", "Scale (All)", [("scale.all", "")]),
      ("scale.x", "Scale X", [("scale.x", "")]),
      ("scale.y", "Scale Y", [("scale.y", "")]),
    ]),
    (.crop, [
      ("crop.left", "Left", [("crop.left", "")]), ("crop.right", "Right", [("crop.right", "")]),
      ("crop.top", "Top", [("crop.top", "")]), ("crop.bottom", "Bottom", [("crop.bottom", "")]),
    ]),
  ]

  public static func make(project: Project, selection: Set<UUID>, playhead: Time) -> VideoInspectorPlan {
    var plan = VideoInspectorPlan(visibility: .hidden, items: [], sections: [], focus: [], hasFocus: false, atPlayhead: false)
    guard let seq = try? Editor.current(project) else { return plan }
    let assets = MotionModel.lookup(project.assets), rate = project.settings.frameRate
    struct Target { var id: UUID; var item: TimelineItem; var placement: MotionTime.Placement; var inside: Bool; var shown: Transform; var tau: Time? }
    var targets: [Target] = [], storyline = false
    // One pass for every lookup (a select-all on a 600-clip timeline would otherwise walk it 600 times).
    let index = MotionIndex(seq)
    for id in selection.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item = index.items[id] else { continue }
      if case .storyline = item.content { storyline = true; continue }
      guard MotionModel.isPicture(item, assets: assets), let p = index.placements[id] else { continue }
      let inside = p.contains(playhead)
      let tau = inside ? (p.content(at: playhead) ?? p.visibleContentStart) : p.visibleContentStart
      let picture = MotionModel.fittedPicture(item, canvas: MotionModel.canvas(project.settings), assets: assets)
      targets.append(Target(id: id, item: item, placement: p, inside: inside, shown: MotionEval.state(item, at: tau, picture: picture), tau: inside ? tau : nil))
    }
    guard !targets.isEmpty else {
      plan.visibility = storyline ? .storylineNote : .hidden
      return plan
    }
    plan.visibility = .fields
    plan.items = targets.map(\.id)
    plan.atPlayhead = targets.allSatisfy(\.inside)
    // Key times inside each target's visible range, per path, computed once (◀ ▶).
    var keyTimes: [MotionPath: [Time]] = [:]
    for t in targets {
      for track in t.item.animation {
        for key in track.keys {
          if let time = t.placement.timeline(at: key.time), time >= t.placement.visibleStart, time <= t.placement.visibleEnd {
            keyTimes[track.path, default: []].append(time)
          }
        }
      }
    }
    func combine(_ values: [Double?], unit: MotionUnit) -> (Double?, String) {
      guard let first = values.first, let v0 = first else { return (nil, "Mixed") }
      let text = MotionFieldText.format(v0, unit: unit)
      for v in values.dropFirst() {
        guard let v, MotionFieldText.format(v, unit: unit) == text else { return (nil, "Mixed") }
      }
      return (v0, text)
    }
    for (section, rows) in rowLayout {
      var rowPlans: [VideoInspectorRow] = []
      for row in rows {
        let rowPaths = (try? MotionPath.paths(forDisplay: row.name)) ?? []
        var fields: [VideoInspectorField] = []
        for f in row.fields {
          let paths = (try? MotionPath.paths(forDisplay: f.name)) ?? []
          let unit = paths.first?.unit ?? .px
          let values: [Double?] = targets.map { t in
            if f.name == "scale.all" {
              return t.shown.scaleX == t.shown.scaleY ? MotionPath.scaleX.toDisplay(t.shown.scaleX) : nil
            }
            return paths.first.map { $0.toDisplay($0.get(t.shown)) }
          }
          let (value, text) = combine(values, unit: unit)
          let keyed = targets.contains { t in paths.contains { MotionModel.track($0, in: t.item) != nil } }
          let editable = targets.contains { t in paths.contains { MotionModel.track($0, in: t.item) == nil || t.inside } }
          let outsideKeyed = targets.contains { t in !t.inside && paths.contains { MotionModel.track($0, in: t.item) != nil } }
          fields.append(VideoInspectorField(name: f.name, label: f.label, unit: unit, value: value, text: text, keyed: keyed,
            editable: editable, tooltip: outsideKeyed ? MotionEditError.playheadOutsideItem.description : nil))
        }
        let eligible = targets.filter(\.inside)
        let having = eligible.filter { t in
          guard let tau = t.tau else { return false }
          return rowPaths.allSatisfy { path in MotionModel.track(path, in: t.item).flatMap { MotionEdits.nearestKey($0.keys, to: tau, rate: rate) } != nil }
        }.count
        let key: VideoInspectorKeyState = eligible.isEmpty || having == 0 ? .none : having == eligible.count ? .all : .some
        let times = rowPaths.flatMap { keyTimes[$0] ?? [] }
        rowPlans.append(VideoInspectorRow(name: row.name, title: row.title, fields: fields, key: key, keyEnabled: !eligible.isEmpty,
          previous: times.filter { $0 < playhead }.max(), next: times.filter { $0 > playhead }.min()))
      }
      let canReset = targets.contains { t in
        section.paths.contains { path in path.get(t.item.transform) != path.get(Transform()) || MotionModel.track(path, in: t.item) != nil }
      }
      plan.sections.append(VideoInspectorSectionPlan(section: section, rows: rowPlans, canReset: canReset))
    }
    plan.hasFocus = targets.contains { $0.item.focus != nil }
    for (axis, label) in [(FocusAxis.u, "X"), (.v, "Y")] {
      let values: [Double?] = targets.map { t in (t.item.focus.map { axis == .u ? $0.u : $0.v } ?? 0.5) * 100 }
      let (value, text) = plan.hasFocus ? combine(values, unit: .percent) : (50, "")
      plan.focus.append(VideoInspectorField(name: axis == .u ? "focus.x" : "focus.y", label: label, unit: .percent, value: value, text: text,
        keyed: false, editable: true, tooltip: plan.hasFocus ? nil : "No focus point: moves keep the middle of the picture still"))
    }
    return plan
  }
}

public enum FocusAxis: Sendable { case u, v }

/// One pass over a sequence: every item `MotionModel.find` reaches (same depth-first order, first match
/// wins) and every placement `MotionTime.placement` reports (primaries, connected items, items inside
/// connected storylines; compound children have none). ebcheck proves both equal item by item.
public struct MotionIndex {
  public private(set) var items: [UUID: TimelineItem] = [:]
  public private(set) var placements: [UUID: MotionTime.Placement] = [:]
  public init(_ seq: Sequence) {
    func visit(_ item: TimelineItem) {
      if items[item.id] == nil { items[item.id] = item }
      switch item.content {
      case .compound(let inner), .storyline(let inner): for child in inner.items { visit(child) }
      default: break
      }
      for c in item.connected { visit(c.item) }
    }
    for item in seq.items { visit(item) }
    func place(_ s: Sequence, base: Time, windowStart: Time, windowEnd: Time?) {
      var local = Time.zero
      for item in s.items {
        guard let start = try? base + (local - windowStart), let end = try? start + item.duration else { return }
        if placements[item.id] == nil {
          var visible = (start, end)
          if let windowEnd, let hi = try? base + (windowEnd - windowStart) { visible = (max(start, base), min(end, hi)) }
          placements[item.id] = MotionTime.Placement(fullStart: start, visibleStart: visible.0, visibleEnd: visible.1,
            contentAtFullStart: MotionTime.contentStart(of: item), retime: item.retime)
        }
        for c in item.connected {
          guard let at = try? start + c.anchor, let cEnd = try? at + c.item.duration else { continue }
          if placements[c.item.id] == nil {
            placements[c.item.id] = MotionTime.Placement(fullStart: at, visibleStart: at, visibleEnd: cEnd, contentAtFullStart: MotionTime.contentStart(of: c.item), retime: c.item.retime)
          }
          if case .storyline(let inner) = c.item.content {
            place(inner, base: at, windowStart: c.item.sequenceIn, windowEnd: try? c.item.sequenceIn + c.item.duration)
          }
        }
        guard let next = try? local + item.duration else { return }
        local = next
      }
    }
    place(seq, base: .zero, windowStart: .zero, windowEnd: nil)
  }
}

/// Field text (VI-03): what a value box shows and what it accepts.
public enum MotionFieldText {
  /// Up to two decimals, no trailing zeros, never "-0", with the unit: "116 %", "-169.4 px", "30 °".
  public static func format(_ display: Double, unit: MotionUnit) -> String {
    guard display.isFinite else { return "—" }
    var s = String(format: "%.2f", display)
    while s.contains("."), s.hasSuffix("0") { s.removeLast() }
    if s.hasSuffix(".") { s.removeLast() }
    if s == "-0" { s = "0" }
    return s + " " + unit.rawValue
  }
  /// A typed number: an optional unit ("px", "%", "°"), Unicode minus signs, US thousands separators.
  /// nil = not a number. NaN and ±∞ come back as such so the builder refuses them with its message.
  public static func parse(_ text: String) -> Double? {
    var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
    for unit in ["px", "%", "°", "deg"] where s.lowercased().hasSuffix(unit) {
      s = String(s.dropLast(unit.count)).trimmingCharacters(in: .whitespaces)
      break
    }
    s = s.replacingOccurrences(of: "\u{2212}", with: "-").replacingOccurrences(of: "\u{2013}", with: "-")
    if s.contains(",") {
      // Only grouping commas (1,234 or 12,345.6) are accepted; anything else is not a number.
      let parts = s.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
      let whole = parts[0].hasPrefix("-") || parts[0].hasPrefix("+") ? parts[0].dropFirst() : parts[0][...]
      let groups = whole.split(separator: ",", omittingEmptySubsequences: false)
      guard groups.count > 1, (1...3).contains(groups[0].count), groups.dropFirst().allSatisfy({ $0.count == 3 }),
        groups.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return nil }
      s = s.replacingOccurrences(of: ",", with: "")
    }
    guard !s.isEmpty else { return nil }
    return Double(s)
  }
}

/// VI-03 scrub: horizontal drag on a value box. Option ×0.1, Shift ×10.
public enum MotionScrub {
  /// Display units per view point: 1 px, 0.5 % (scale, opacity, focus), 0.5 °.
  public static func step(_ unit: MotionUnit) -> Double { unit == .px ? 1 : 0.5 }
  public static func value(start: Double, deltaPoints: Double, name: String, unit: MotionUnit, fine: Bool, coarse: Bool) -> Double {
    var v = start + deltaPoints * step(unit) * (fine ? 0.1 : 1) * (coarse ? 10 : 1)
    v = (v * 10_000).rounded() / 10_000
    switch name {
    case "scale.all", "scale.x", "scale.y": v = min(1000, max(1, v))
    case "opacity": v = min(100, max(0, v))
    case "rotation": v = min(3600, max(-3600, v))
    case "crop.left", "crop.right", "crop.top", "crop.bottom": v = max(0, v)
    default: break
    }
    return v
  }
}

/// VI-03: one scrub = one `MotionEditSession` (live preview, ONE undo step on release, Esc cancels).
/// Each tick builds the value through `MotionEdits.set` on the session's baseline, so the release
/// commits exactly the edit a typed value would make. A value the builder refuses (a crop pair past
/// the picture, a keyed path off the playhead) leaves the last good preview in place.
@MainActor public final class MotionScrubSession {
  public let name: String, unit: MotionUnit, start: Double, playhead: Time
  public let session: MotionEditSession
  public private(set) var value: Double
  public private(set) var refusal: String?
  private init(name: String, unit: MotionUnit, start: Double, playhead: Time, session: MotionEditSession) {
    self.name = name; self.unit = unit; self.start = start; self.playhead = playhead; self.session = session; value = start
  }
  /// nil when the host's gate is closed (another preview, read-only, a sheet).
  public static func begin(host: MotionHost, name: String, unit: MotionUnit, items: Set<UUID>, start: Double, store: MotionPreviewStore = .shared) -> MotionScrubSession? {
    guard !items.isEmpty, start.isFinite, let session = MotionEditSession.begin(host: host, items: items, store: store) else { return nil }
    return MotionScrubSession(name: name, unit: unit, start: start, playhead: host.motionPlayhead, session: session)
  }
  /// One drag tick; `deltaPoints` is measured from where the drag started. true = the preview shows `value`.
  @discardableResult public func drag(deltaPoints: Double, fine: Bool, coarse: Bool) -> Bool {
    guard session.isActive else { return false }
    let next = MotionScrub.value(start: start, deltaPoints: deltaPoints, name: name, unit: unit, fine: fine, coarse: coarse)
    if next == value, session.pending != nil { return true }
    do {
      let op = try MotionEdits.set(name, next, items: session.items, project: session.baseline, playhead: playhead)
      try session.preview(op)
      value = next; refusal = nil
      return true
    } catch {
      refusal = String(describing: error)
      return false
    }
  }
  /// Release (commit = ONE undo step, or nothing when the drag never moved) or Esc (no step).
  @discardableResult public func finish(commit: Bool) -> MotionEditSession.Outcome {
    if commit { return session.commit() }
    session.cancel()
    return .cancelled
  }
}

/// Inspector-only edits built from the frozen builders (each ONE undo step).
public enum MotionInspectorEdits {
  /// Focus row (VI-04): one coordinate typed in percent (out of range lands on the picture edge, like a
  /// click); each target keeps its other coordinate
  /// (a target without a focus point starts from the centre). One `MotionEdits.focus` call when every
  /// target lands on the same point (the same edit Claude's `set_focus` makes), else one per point.
  public static func focusAxis(_ axis: FocusAxis, percent: Double, items: Set<UUID>, project: Project) throws -> EditOperation {
    guard percent.isFinite else { throw MotionEditError.outOfBounds("Focus must be a finite number") }
    // Stored exactly as the viewer click and Claude's set_focus store it (foreman 10/4): display / 100,
    // clamped to 0…1.
    let stored = min(1, max(0, MotionViewerGeometry.focusStored(percent)))
    let seq = try Editor.current(project), assets = MotionModel.lookup(project.assets)
    var groups: [(point: FocusPoint, ids: Set<UUID>)] = []
    for id in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item = MotionModel.find(id, in: seq), MotionModel.isPicture(item, assets: assets) else { continue }
      var point = item.focus ?? FocusPoint(u: 0.5, v: 0.5)
      if axis == .u { point.u = stored } else { point.v = stored }
      if let i = groups.firstIndex(where: { $0.point == point }) { groups[i].ids.insert(id) } else { groups.append((point, [id])) }
    }
    guard !groups.isEmpty else { throw MotionEditError.notVideo("Select a video, still or compound clip") }
    if groups.count == 1 { return try MotionEdits.focus(groups[0].point, items: groups[0].ids, project: project) }
    let ops = try groups.sorted { ($0.point.u, $0.point.v) < ($1.point.u, $1.point.v) }.map { try MotionEdits.focus($0.point, items: $0.ids, project: project) }
    let op = EditOperation.named("Set Focus Point", .batch(ops))
    try MotionEdits.trial(op, project: project)
    return op
  }
  /// Option-K (VI-05): Final Cut's viewer Transform keyframe button. Adds a key on Position, Rotation and
  /// Scale at the playhead, or removes them when every eligible target already has all of them there.
  public static let transformRows = ["position", "rotation", "scale.all"]
  public static func toggleTransformKeyframes(items: Set<UUID>, project: Project, playhead: Time) throws -> EditOperation {
    let plan = VideoInspectorPlan.make(project: project, selection: items, playhead: playhead)
    let rows = plan.sections.flatMap(\.rows).filter { transformRows.contains($0.name) }
    guard plan.visibility == .fields else { throw MotionEditError.notVideo("Select a video, still or compound clip") }
    let removing = !rows.isEmpty && rows.allSatisfy { $0.key == .all }
    var ops: [EditOperation] = []
    for row in rows where removing || row.key != .all {
      ops.append(try MotionEdits.toggleKeyframe(row.name, items: Set(plan.items), project: project, playhead: playhead))
    }
    let op = EditOperation.named(removing ? "Remove Keyframe" : "Add Keyframe", ops.count == 1 ? ops[0] : .batch(ops))
    try MotionEdits.trial(op, project: project)
    return op
  }
  /// Option-; / Option-': the nearest key of ANY animated value of the selection before / after the playhead.
  public static func stepKey(forward: Bool, items: Set<UUID>, project: Project, playhead: Time) -> Time? {
    let rows = VideoInspectorPlan.make(project: project, selection: items, playhead: playhead).sections.flatMap(\.rows)
    let times = rows.compactMap { forward ? $0.next : $0.previous }
    return forward ? times.min() : times.max()
  }
  /// Status-bar note for a typed or scrubbed value (ME-01: "the status bar says how many" were skipped).
  public static func skippedNote(_ name: String, items: Set<UUID>, project: Project, playhead: Time) -> String? {
    guard let paths = try? MotionPath.paths(forDisplay: name),
      let plan = try? MotionEdits.classify(items, paths: paths, project: project, playhead: playhead) else { return nil }
    var parts: [String] = []
    if !plan.outsidePlayhead.isEmpty {
      let n = plan.outsidePlayhead.count
      parts.append("\(n) keyframed clip\(n == 1 ? "" : "s") skipped: the playhead isn't over \(n == 1 ? "it" : "them")")
    }
    if !plan.skippedNoPicture.isEmpty {
      let n = plan.skippedNoPicture.count
      parts.append("\(n) item\(n == 1 ? "" : "s") without picture skipped")
    }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }
}

/// MV-08: Move Settings, remembered per user in `UserDefaults` under `MoveRequest.defaultsKey`.
public struct MoveDefaults: Codable, Equatable, Sendable {
  public var punchIn = MoveRequest(.punchIn, amount: 116)
  public var pushIn = MoveRequest(.pushIn, amount: 10, duration: .wholeClip, start: .clip, ease: .smooth)
  public var snapZoom = MoveRequest(.snapZoom, amount: 30, start: .clip)
  public var pan = MoveRequest(.pan, amount: 4, duration: .wholeClip, start: .clip, ease: .smooth)
  /// SM-03: saved moves start at the clip's visible start, or at the playhead ("From playhead").
  public var savedMoveStart = MoveStart.clip
  public init() {}
  private enum CodingKeys: String, CodingKey { case punchIn, pushIn, snapZoom, pan, savedMoveStart }
  /// Every value is optional on read, so settings saved by an older or newer copy still load.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self), d = MoveDefaults()
    punchIn = (try? c.decodeIfPresent(MoveRequest.self, forKey: .punchIn)) ?? d.punchIn
    pushIn = (try? c.decodeIfPresent(MoveRequest.self, forKey: .pushIn)) ?? d.pushIn
    snapZoom = (try? c.decodeIfPresent(MoveRequest.self, forKey: .snapZoom)) ?? d.snapZoom
    pan = (try? c.decodeIfPresent(MoveRequest.self, forKey: .pan)) ?? d.pan
    savedMoveStart = (try? c.decodeIfPresent(MoveStart.self, forKey: .savedMoveStart)) ?? d.savedMoveStart
  }
  public func request(_ kind: MoveKind, direction: PanDirection? = nil) -> MoveRequest {
    switch kind {
    case .punchIn: return punchIn
    case .pushIn: return pushIn
    case .snapZoom: return snapZoom
    case .pan: var r = pan; r.direction = direction; return r
    case .blurPunchIn: return MoveRequest(.blurPunchIn)  // measured move: no Move Settings row
    }
  }
  /// A missing, unreadable or out-of-range stored value falls back to that move's default.
  public static func load(from defaults: UserDefaults) -> MoveDefaults {
    let fallback = MoveDefaults()
    guard let data = defaults.data(forKey: MoveRequest.defaultsKey),
      var stored = try? JSONDecoder().decode(MoveDefaults.self, from: data) else { return fallback }
    if stored.punchIn.kind != .punchIn || (try? amount(stored.punchIn.amount ?? 116, kind: .punchIn)) == nil { stored.punchIn = fallback.punchIn }
    if stored.pushIn.kind != .pushIn || (try? amount(stored.pushIn.amount ?? 10, kind: .pushIn)) == nil || !validStored(stored.pushIn.duration) { stored.pushIn = fallback.pushIn }
    if stored.snapZoom.kind != .snapZoom || (try? amount(stored.snapZoom.amount ?? 30, kind: .snapZoom)) == nil { stored.snapZoom = fallback.snapZoom }
    if stored.pan.kind != .pan || (try? amount(stored.pan.amount ?? 4, kind: .pan)) == nil || !validStored(stored.pan.duration) { stored.pan = fallback.pan }
    stored.snapZoom.duration = nil; stored.pan.direction = nil
    return stored
  }
  static func validStored(_ duration: MoveDuration?) -> Bool {
    if case .seconds(let s)? = duration { return s.isFinite && s > 0 }
    return true
  }
  public func save(to defaults: UserDefaults) {
    if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: MoveRequest.defaultsKey) }
  }
  /// The Amount box, checked the way `MotionEdits.move` checks it.
  public static func amount(_ value: Double, kind: MoveKind) throws -> Double {
    guard value.isFinite else { throw MotionEditError.outOfBounds("Move amount must be a finite number") }
    switch kind {
    case .punchIn: guard (1...1000).contains(value) else { throw MotionEditError.outOfBounds("Punch-In scale must be 1 % to 1000 %") }
    case .pushIn, .snapZoom: guard value > -100, value <= 900 else { throw MotionEditError.outOfBounds("Zoom amount must be above -100 % and at most 900 %") }
    case .pan: guard value > 0, value <= 100 else { throw MotionEditError.outOfBounds("Pan amount must be above 0 % and at most 100 %") }
    case .blurPunchIn: guard (101...1000).contains(value) else { throw MotionEditError.outOfBounds("Blur Punch-In zoom must be 101 % to 1000 %") }
    }
    return value
  }
  /// MV-08 / MV-C8 (R2-03): the Duration box. Seconds are rounded to whole frames at `rate` and refused
  /// below 2 frames exactly as the move builder refuses them (`bad_duration`); the box then reverts.
  public static func duration(_ text: String, rate: FrameRate) throws -> MoveDuration {
    guard let seconds = MotionFieldText.parse(text.replacingOccurrences(of: "s", with: "")) else { throw MotionEditError.badDuration }
    _ = try MotionEdits.requestedFrames(.seconds(seconds), kind: .pushIn, rate: rate)
    return .seconds(seconds)
  }
}

/// ME-04 (WO-02 IR02-04): while a text box is being edited, typing keys, Space, arrows, Cmd-A/C/V and
/// Cmd-Z / Shift-Cmd-Z go to the box first (its own undo, never project undo); Esc reverts and Return
/// commits inside the box. Other Command keys and bound Control keys keep their app meaning.
public enum TextFieldKeyPolicy {
  public enum Route: Equatable, Sendable { case field, undo, redo, selectAll, app }
  public static func route(_ key: EditorKey) -> Route {
    let m = key.modifiers
    if m.contains(.command) {
      switch key.key {
      case "z": return m.contains(.shift) ? .redo : .undo
      case "a": return .selectAll
      case "c", "x", "v": return .field
      default: return .app
      }
    }
    if m.contains(.control) { return EditorBindings.command(key) == nil ? .field : .app }
    return .field
  }
}


/// Night B menu eligibility. Only objects in the current editable sequence can be laid out;
/// audio-only components, stills, gaps and storyline containers cannot be PiP video clips.
public struct MotionLayoutMenuPlan: Equatable, Sendable {
  public var pictureInPicture: UUID?
  public var split: Pair?
  public struct Pair: Equatable, Sendable {
    public var me: UUID; public var screen: UUID
    public init(me: UUID, screen: UUID) { self.me = me; self.screen = screen }
  }
  public init(pictureInPicture: UUID? = nil, split: Pair? = nil) {
    self.pictureInPicture = pictureInPicture; self.split = split
  }
  public static func make(project: Project, selection: Set<UUID>) -> Self {
    guard let seq = try? Editor.current(project) else { return Self() }
    let assets = MotionModel.lookup(project.assets)
    func video(_ item: TimelineItem) -> Bool {
      switch item.content {
      case .asset(let clip):
        guard clip.components != .audioOnly, let asset = assets[clip.assetID] else { return false }
        return asset.kind == .videoAudio || asset.kind == .videoOnly
      case .compound(let inner):
        return inner.items.contains { ProjectFormat.videoAsset(in: $0, project: project) != nil }
      case .title: return false
      case .gap, .storyline: return false
      }
    }
    var found: [(id: UUID, lane: Int, start: Time, end: Time)] = []
    var start = Time.zero
    for item in seq.items {
      guard let end = try? start + item.duration else { return Self() }
      if selection.contains(item.id), video(item) { found.append((item.id, 0, start, end)) }
      for c in item.connected where selection.contains(c.item.id) && video(c.item) {
        if let at = try? start + c.anchor, let end = try? at + c.item.duration {
          found.append((c.item.id, c.lane, at, end))
        }
      }
      start = end
    }
    if selection.count == 1, found.count == 1 { return Self(pictureInPicture: found[0].id) }
    guard selection.count == 2, found.count == 2, found[0].lane != found[1].lane,
      max(found[0].start, found[1].start) < min(found[0].end, found[1].end) else { return Self() }
    let ordered = found.sorted { $0.lane < $1.lane }
    return Self(split: Pair(me: ordered[0].id, screen: ordered[1].id))
  }
}

// MARK: - WO-06 lane 2 (everyday kit): inspector rules, menus, sheet text and preferences.
// Pure and shared: the app's panels, the menus and ebcheck all call these, and every edit is built by
// the step-0 `KitEdits` builders, so a hand move and a Claude move are the same edit (KC-C1).

public enum KitInspectorText {
  /// "1.5", "1.5 s", "1.5s" -> 1.5. nil = not a number.
  public static func seconds(_ text: String) -> Double? {
    var s = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    for suffix in ["seconds", "second", "secs", "sec", "s"] where s.hasSuffix(suffix) {
      s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces); break
    }
    return MotionFieldText.parse(s)
  }
  /// A length typed in seconds ("1.5", "1.5 s") or frames ("30f", "30 frames"), snapped to a whole frame
  /// (ties to the shorter). `minimumFrames` 0 lets the builder refuse a too-short value with its own reason.
  public static func duration(_ text: String, rate: FrameRate, minimumFrames: Int64 = 0) throws -> Time {
    let s = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    for suffix in ["frames", "frame", "fr", "f"] where s.hasSuffix(suffix) {
      guard let n = MotionFieldText.parse(String(s.dropLast(suffix.count))), n.isFinite, n == n.rounded(), n >= 0, n < 1e9 else {
        throw EditError.invalid("out_of_bounds: Type a whole number of frames, like 30f")
      }
      return try rate.time(max(minimumFrames, Int64(n)))
    }
    guard let v = seconds(s), v.isFinite, v >= 0, v <= 3600 else {
      throw EditError.invalid("out_of_bounds: Type a length in seconds, like 1.5, or in frames, like 30f")
    }
    return try ProjectFormat.nearestKitTime(Time(Int64((v * 1000).rounded()), 1000), to: rate, minimumFrames: minimumFrames)
  }
  public static func formatSeconds(_ time: Time) -> String {
    var s = String(format: "%.3f", MotionTime.seconds(time))
    while s.contains("."), s.hasSuffix("0") { s.removeLast() }
    if s.hasSuffix(".") { s.removeLast() }
    return s + " s"
  }
  public static func formatFrames(_ time: Time, rate: FrameRate) -> String {
    let n = TimelineAccess.frames(time, rate: rate)
    return "\(n) frame" + (n == 1 ? "" : "s")
  }
  /// The plain reason shown in the status bar. Typed codes ("insufficient_handles: ...") become sentences.
  public static func plain(_ error: Error) -> String {
    guard case EditError.invalid(let message) = error else { return String(describing: error) }
    let table: [String: String] = [
      "insufficient_handles": "Not enough extra footage for that length.",
      "unknown_transition": "That transition is gone.", "unknown_item": "That clip is gone.",
      "not_audio": "That clip has no audio.", "not_video": "That clip has no picture.",
      "not_title": "That is not a title.", "out_of_bounds": "That value is out of range.",
      "bad_build": "Build time must be 0 to 5 seconds, and Bar Wipe is for lower thirds only.",
      "overlap_not_tail_to_head": "Crossfade needs two clips where the second starts inside the first and ends no earlier.",
      "connected_not_supported": KitEdits.connectedMessage, "no_edit_point": "There is no edit point to add a transition to.",
      "playhead_outside_item": "Move the playhead onto the timeline first.",
    ]
    var code: String?, rest = message
    if let colon = message.firstIndex(of: ":") {
      let left = String(message[..<colon])
      if !left.isEmpty, left.allSatisfy({ $0.isLowercase || $0 == "_" }) {
        code = left; rest = String(message[message.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
      }
    } else if message.allSatisfy({ $0.isLowercase || $0 == "_" }) { code = message; rest = "" }
    if let code, rest.isEmpty || code == "insufficient_handles" { return table[code] ?? code.replacingOccurrences(of: "_", with: " ") }
    if rest.contains("Invalid transition duration") { return "A transition must be 2 frames to 30 seconds long." }
    if rest.contains("New fade exceeds") { return "A fade can't be longer than the clip." }
    if rest.contains("Invalid fade length") { return "A fade must be at least 1 frame and at most 10 minutes." }
    if rest.contains("Invalid title line") { return "Text can be up to 500 characters, tracking -50 % to 200 %, size above 0." }
    if rest.contains("Invalid title lines") { return "A title needs 1 to 4 lines and a position you can type as a number." }
    if rest.contains("Invalid kit color") { return "A colour value must be between 0 and 1." }
    if rest.contains("Invalid title build") { return table["bad_build"]! }
    return rest.isEmpty ? message : rest
  }
}

public enum KitPreferences {
  public static let defaultFadeSeconds = 1.0
  /// Chris, 10/6: a whip is quick ("it's more whip"); the shared 1 s default and the user preference do not apply to it.
  public static let whipDefaultSeconds = 0.33
  /// CT-02: `EditBetterDefaultTransitionSeconds` (1.0 when missing or silly), snapped to the project rate, >= 2 frames.
  /// FX-ZOOM: one kind-aware default for every path (panel, Transitions-browser double-click, timeline drop): a zoom-through is
  /// quick too (0.4 s, TransitionZoom.defaultSeconds), like the whip.
  public static func defaultTransitionDuration(rate: FrameRate, defaults: UserDefaults = .standard, motion: TransitionMotion = .smooth,
                                               kind: TransitionKind = .crossDissolve) -> Time {
    var seconds = defaults.object(forKey: KitEdits.defaultTransitionSecondsKey) == nil ? 1.0 : defaults.double(forKey: KitEdits.defaultTransitionSecondsKey)
    if !seconds.isFinite || seconds <= 0 || seconds > 30 { seconds = 1.0 }
    if motion == .whip { seconds = whipDefaultSeconds }
    if kind == .zoomThrough { seconds = TransitionZoom.defaultSeconds }
    return (try? ProjectFormat.nearestKitTime(Time(Int64((seconds * 1000).rounded()), 1000), to: rate, minimumFrames: 2))
      ?? ((try? rate.time(2)) ?? .zero)
  }
  public static func defaultFadeShape(defaults: UserDefaults = .standard) -> FadeShape {
    defaults.string(forKey: KitEdits.defaultFadeShapeKey).flatMap(FadeShape.init(rawValue:)) ?? .sCurve
  }
}

public enum KitSelection {
  /// The transition the timeline has selected (lane 3 sets `Workspace.edge`), if any.
  public static func transitionID(_ hit: TimelineHit) -> UUID? {
    switch hit {
    case .transition(let id), .transitionEdge(let id, _): return id
    default: return nil
    }
  }
  public static func transition(_ id: UUID, in project: Project) -> Transition? {
    (try? Editor.current(project))?.transitions.first { $0.id == id }
  }
}

/// The popup in the Transition panel. Dip to Black / White are the dip kind with a preset colour.
public enum KitTransitionChoice: String, CaseIterable, Sendable {
  case crossDissolve, dipToBlack, dipToWhite, dipToColor, slide, push, zoomThrough
  public var title: String {
    switch self {
    case .crossDissolve: return "Cross Dissolve"
    case .dipToBlack: return "Dip to Black"
    case .dipToWhite: return "Dip to White"
    case .dipToColor: return "Dip to Color"
    case .slide: return "Slide"
    case .push: return "Push"
    case .zoomThrough: return "Zoom Through"
    }
  }
  public static func current(_ t: Transition) -> KitTransitionChoice {
    switch t.kind {
    case .crossDissolve: return .crossDissolve
    case .slide: return .slide
    case .push: return .push
    case .zoomThrough: return .zoomThrough
    case .dipToColor:
      if t.color == [0, 0, 0] { return .dipToBlack }
      if t.color == [1, 1, 1] { return .dipToWhite }
      return .dipToColor
    }
  }
  /// Night A offers the three creatable kinds; Dip to Color / Slide / Push appear only when that is what the
  /// transition already is (they come from Claude or Night B's browser).
  public static func choices(for t: Transition) -> [KitTransitionChoice] {
    var list: [KitTransitionChoice] = [.crossDissolve, .dipToBlack, .dipToWhite]
    let now = current(t)
    if !list.contains(now) { list.append(now) }
    return list
  }
  public static func heading(_ t: Transition) -> String {
    let base = current(t).title
    guard let d = t.direction, t.kind == .slide || t.kind == .push else { return base }
    return (t.motion == .whip ? "Whip " : base + " ") + d.rawValue.capitalized
  }
  public func apply(to t: Transition) -> Transition {
    var r = t
    // A kind change away from the zoom puts its two knobs back to the plain defaults (only the zoom saves them).
    if self != .zoomThrough { r.amount = TransitionZoom.defaultAmount; if t.kind == .zoomThrough { r.whipBlur = 1 } }
    switch self {
    case .crossDissolve: r.kind = .crossDissolve; r.color = nil; r.direction = nil; r.motion = .smooth; r.whipBlur = 1
    case .dipToBlack: r.kind = .dipToColor; r.color = [0, 0, 0]; r.direction = nil; r.motion = .smooth; r.whipBlur = 1
    case .dipToWhite: r.kind = .dipToColor; r.color = [1, 1, 1]; r.direction = nil; r.motion = .smooth; r.whipBlur = 1
    case .dipToColor: r.kind = .dipToColor; r.color = t.color ?? [0, 0, 0]; r.direction = nil; r.motion = .smooth; r.whipBlur = 1
    case .slide: r.kind = .slide; r.color = nil; r.direction = t.direction ?? .left; r.motion = .smooth; r.whipBlur = 1
    case .push: r.kind = .push; r.color = nil; r.direction = t.direction ?? .left
    case .zoomThrough:
      if t.kind != .zoomThrough { r.amount = TransitionZoom.defaultAmount; r.whipBlur = 1 }
      r.kind = .zoomThrough; r.color = nil; r.direction = nil; r.motion = .smooth
    }
    return r
  }
}

/// Every Transition-panel control builds its edit here (one undo step each; nil = nothing changed).
public enum KitTransitionEdits {
  private static func existing(_ id: UUID, _ project: Project) throws -> Transition {
    guard let t = KitSelection.transition(id, in: project) else { throw EditError.invalid("unknown_transition") }
    return t
  }
  private static func set(_ id: UUID, _ project: Project, _ change: (inout Transition) throws -> Void) throws -> EditOperation? {
    var t = try existing(id, project); try change(&t)
    return try KitEdits.setTransition(id, transition: t, project: project)
  }
  public static func setDuration(project: Project, id: UUID, text: String) throws -> EditOperation? {
    let time = try KitInspectorText.duration(text, rate: project.settings.frameRate)
    return try set(id, project) { $0.duration = time }
  }
  public static func setKind(project: Project, id: UUID, choice: KitTransitionChoice) throws -> EditOperation? {
    try set(id, project) { $0 = choice.apply(to: $0) }
  }
  public static func setDirection(project: Project, id: UUID, direction: TransitionDirection) throws -> EditOperation? {
    try set(id, project) { $0.direction = direction }
  }
  public static func setDipColor(project: Project, id: UUID, rgb: [Double]) throws -> EditOperation? {
    try set(id, project) { $0.kind = .dipToColor; $0.color = rgb; $0.direction = nil; $0.motion = .smooth; $0.whipBlur = 1 }
  }
  public static func setAudioCrossfade(project: Project, id: UUID, on: Bool) throws -> EditOperation? {
    try set(id, project) { $0.audioCrossfade = on }
  }
  /// Night B (launch correction C3): the Blur row of a whip, typed as 0 to 100 (a "%" is allowed). Not a whip = refused.
  /// FX-ZOOM: a zoom-through's Blur row is 0 to 200 % (100 % = the default strength).
  public static func blurFraction(_ text: String, maxPercent: Double = 100) throws -> Double {
    let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)
    guard let v = MotionFieldText.parse(cleaned), v.isFinite, v >= 0, v <= maxPercent else {
      throw EditError.invalid(maxPercent == 100 ? "out_of_bounds: Blur is 0 to 100 %" : "out_of_bounds: Blur is 0 to \(Int(maxPercent)) % for a zoom through")
    }
    return v / 100
  }
  public static func setWhipBlur(project: Project, id: UUID, text: String) throws -> EditOperation? {
    let old = try existing(id, project)
    if old.kind == .zoomThrough {
      let fraction = try blurFraction(text, maxPercent: TransitionZoom.blurRange.upperBound * 100)
      return try set(id, project) { $0.whipBlur = fraction }
    }
    let fraction = try blurFraction(text)
    guard old.motion == .whip else { throw EditError.invalid("Blur only applies to a whip or a zoom through.") }
    return try set(id, project) { $0.whipBlur = fraction }
  }
  /// FX-ZOOM: the zoom-through's Zoom row: how far the picture zooms at the cut, 1.2x to 4x ("2.5", "2.5x", "250 %").
  public static func zoomAmount(_ text: String) throws -> Double {
    var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let percent = cleaned.hasSuffix("%")
    for mark in ["%", "×", "x"] { cleaned = cleaned.replacingOccurrences(of: mark, with: "") }
    guard let raw = MotionFieldText.parse(cleaned.trimmingCharacters(in: .whitespaces)), raw.isFinite else {
      throw EditError.invalid("out_of_bounds: Zoom is 1.2x to 4x")
    }
    let v = percent ? raw / 100 : raw
    guard TransitionZoom.amountRange.contains(v) else { throw EditError.invalid("out_of_bounds: Zoom is 1.2x to 4x") }
    return v
  }
  public static func setZoomAmount(project: Project, id: UUID, text: String) throws -> EditOperation? {
    let amount = try zoomAmount(text)
    guard try existing(id, project).kind == .zoomThrough else { throw EditError.invalid("Zoom only applies to a zoom through.") }
    return try set(id, project) { $0.amount = amount }
  }
  public static func formatAmount(_ t: Transition) -> String {
    var s = String(format: "%.2f", t.amount)
    while s.contains("."), s.hasSuffix("0") { s.removeLast() }
    if s.hasSuffix(".") { s.removeLast() }
    return s + "x"
  }
  public static func formatBlur(_ t: Transition) -> String {
    var s = String(format: "%.1f", t.whipBlur * 100)
    while s.contains("."), s.hasSuffix("0") { s.removeLast() }
    if s.hasSuffix(".") { s.removeLast() }
    return s + " %"
  }
  public static func setFadeInType(project: Project, id: UUID, shape: FadeShape) throws -> EditOperation? {
    try set(id, project) { $0.fadeInType = shape }
  }
  public static func setFadeOutType(project: Project, id: UUID, shape: FadeShape) throws -> EditOperation? {
    try set(id, project) { $0.fadeOutType = shape }
  }
}

extension FadeShape {
  /// Final Cut's own popup labels (UNVERIFIED for the maths, order D6).
  public var label: String {
    switch self {
    case .linear: return "Linear"
    case .sCurve: return "S-Curve"
    case .plus3dB: return "+3 dB"
    case .minus3dB: return "-3 dB"
    }
  }
}

public struct FadeRowState: Equatable, Sendable {
  public var length: Time?          // nil = no fade on any target
  public var lengthMixed: Bool
  public var shape: FadeShape?
  public var shapeMixed: Bool
  public var hasHidden: Bool        // "Reset" has something to clear
  public var targets: Int
}

/// Fade In / Fade Out rows of the Audio section (AF-02) and the Clip menu items.
public enum KitFadeEdits {
  /// Selected items that carry audio (clips and compounds), in the current sequence, connected ones too.
  public static func targets(project: Project, selection: Set<UUID>) -> [UUID] {
    guard let seq = try? Editor.current(project) else { return [] }
    let ordered = seq.items + seq.items.flatMap { $0.connected.map(\.item) }
    return ordered.filter { selection.contains($0.id) && KitEdits.hasAudio($0) }.map(\.id)
  }
  private static func fade(_ item: TimelineItem, _ edge: FadeEdge, _ media: FadeMedia) -> Fade? {
    let pair = media == .audio ? item.audioFades : item.videoFades
    return edge == .in ? pair?.fadeIn : pair?.fadeOut
  }
  public static func state(project: Project, ids: [UUID], edge: FadeEdge, media: FadeMedia = .audio) -> FadeRowState {
    let seq = try? Editor.current(project)
    let fades = ids.compactMap { id in seq.flatMap { TimelineAccess.item(id, in: $0) } }.map { fade($0, edge, media) }
    let present = fades.compactMap { $0 }
    let lengths = Set(fades.map { $0?.length })
    let shapes = Set(present.map(\.shape))
    return FadeRowState(length: present.first?.length, lengthMixed: lengths.count > 1, shape: present.first?.shape,
      shapeMixed: shapes.count > 1, hasHidden: present.contains { $0.hidden > .zero }, targets: fades.count)
  }
  private static func combine(_ ops: [EditOperation]) -> EditOperation? {
    ops.isEmpty ? nil : .named("Adjust Fade", ops.count == 1 ? ops[0] : .batch(ops))
  }
  /// Edits one fade per target, grouping equal results so each group is one `KitEdits.setFade`.
  private static func build(project: Project, ids: [UUID], edge: FadeEdge, media: FadeMedia,
                            _ make: (TimelineItem) throws -> Fade?) throws -> EditOperation? {
    let seq = try Editor.current(project)
    var groups: [(Fade?, [UUID])] = []
    for id in ids {
      guard let item = TimelineAccess.item(id, in: seq) else { throw EditError.invalid("unknown_item") }
      let value = try make(item)
      if let i = groups.firstIndex(where: { $0.0 == value }) { groups[i].1.append(id) } else { groups.append((value, [id])) }
    }
    var ops: [EditOperation] = []
    for (value, group) in groups {
      if let op = try KitEdits.setFade(Set(group), media: media, edge: edge, fade: value, project: project) { ops.append(op) }
    }
    return try KitEdits.checked(combine(ops) ?? .batch([]), project: project)
  }
  /// A typed length: empty or 0 removes the fade. A new length keeps the part a blade already used up (`hidden`, only
  /// Reset clears it, so a split clip's ramp continues); a length that would swallow it is refused.
  public static func setLength(project: Project, ids: [UUID], edge: FadeEdge, text: String, media: FadeMedia = .audio,
                               defaults: UserDefaults = .standard) throws -> EditOperation? {
    let rate = project.settings.frameRate
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let length = trimmed.isEmpty ? Time.zero : try KitInspectorText.duration(trimmed, rate: rate)
    return try build(project: project, ids: ids, edge: edge, media: media) { item in
      guard length > .zero else { return nil }
      let existing = fade(item, edge, media)
      let hidden = existing?.hidden ?? .zero
      guard length > hidden else {
        throw EditError.invalid("A split already used up \(KitInspectorText.formatSeconds(hidden)) of this fade, so it must be longer than that. Use Reset first to start it over.")
      }
      return Fade(length: length, hidden: hidden, shape: existing?.shape ?? KitPreferences.defaultFadeShape(defaults: defaults))
    }
  }
  public static func setShape(project: Project, ids: [UUID], edge: FadeEdge, shape: FadeShape, media: FadeMedia = .audio) throws -> EditOperation? {
    try build(project: project, ids: ids, edge: edge, media: media) { item in
      guard var f = fade(item, edge, media) else { return nil }
      f.shape = shape; return f
    }
  }
  /// "Reset": clears the hidden part a blade left behind; length and shape stay.
  public static func reset(project: Project, ids: [UUID], edge: FadeEdge, media: FadeMedia = .audio) throws -> EditOperation? {
    try build(project: project, ids: ids, edge: edge, media: media) { item in
      guard var f = fade(item, edge, media) else { return nil }
      f.hidden = .zero; return f
    }
  }
  /// Clip menu: Fade Audio In / Out = the default length (1 s, or the whole clip if shorter) in the default shape.
  public static func addDefault(project: Project, ids: [UUID], edge: FadeEdge, defaults: UserDefaults = .standard) throws -> EditOperation? {
    let rate = project.settings.frameRate
    let one = try ProjectFormat.nearestKitTime(Time(Int64((KitPreferences.defaultFadeSeconds * 1000).rounded()), 1000), to: rate, minimumFrames: 1)
    return try build(project: project, ids: ids, edge: edge, media: .audio) { item in
      let length = min(one, try rate.floor(item.duration))
      guard length >= (try rate.frame) else { throw EditError.invalid("A fade can't be longer than the clip.") }
      return Fade(length: length, hidden: .zero, shape: KitPreferences.defaultFadeShape(defaults: defaults))
    }
  }
}

public enum KitTitleChange: Equatable, Sendable {
  case text(Int, String), fontFamily(Int, family: String, postScript: String), face(Int, postScript: String)
  case sizePx(Int, String), color(Int, [Double]), tracking(Int, String)
  case alignment(String), positionX(String), positionY(String)
  case plate(Bool), barColor([Double]), background([Double])
  case buildIn(TitleBuild), buildOut(TitleBuild), buildInSeconds(String), buildOutSeconds(String)
  case addLine, removeLine(Int)
}

/// Title panel units (TT-06): sizes in px of canvas height, positions in px from the centre, +Y up.
public enum KitTitleEdits {
  public static func content(_ c: TitleContent, applying change: KitTitleChange, width: Int, height: Int) throws -> TitleContent {
    var r = c
    func line(_ i: Int) throws -> Int {
      guard r.lines.indices.contains(i) else { throw EditError.invalid("Invalid title line") }
      return i
    }
    func number(_ text: String) throws -> Double {
      guard let v = MotionFieldText.parse(text), v.isFinite else { throw EditError.invalid("out_of_bounds: Type a number") }
      return v
    }
    switch change {
    case .text(let i, let s): r.lines[try line(i)].text = s
    case .fontFamily(let i, let family, let ps): let k = try line(i); r.lines[k].fontFamily = family; r.lines[k].fontPostScript = ps
    case .face(let i, let ps): r.lines[try line(i)].fontPostScript = ps
    case .sizePx(let i, let s):
      let v = try number(s)
      guard v >= 1, v <= Double(height) * 2 else { throw EditError.invalid("out_of_bounds: Size must be 1 px to twice the picture height") }
      r.lines[try line(i)].size = v / Double(height)
    case .color(let i, let rgba): r.lines[try line(i)].color = rgba
    case .tracking(let i, let s): r.lines[try line(i)].tracking = try number(s)
    case .alignment(let a): r.alignment = a
    case .positionX(let s):
      let v = try number(s)
      guard abs(v) <= Double(width) * 2 else { throw EditError.invalid("out_of_bounds: Position is too far off the picture") }
      r.position[0] = v / Double(width)
    case .positionY(let s):
      let v = try number(s)
      guard abs(v) <= Double(height) * 2 else { throw EditError.invalid("out_of_bounds: Position is too far off the picture") }
      r.position[1] = v / Double(height)
    case .plate(let on): r.plate = on
    case .barColor(let rgba): r.barColor = rgba
    case .background(let rgba): r.background = rgba
    case .buildIn(let b): r.buildIn = b
    case .buildOut(let b): r.buildOut = b
    case .buildInSeconds(let s): r.buildInSeconds = try number(s)
    case .buildOutSeconds(let s): r.buildOutSeconds = try number(s)
    case .addLine:
      guard r.lines.count < 4, let last = r.lines.last else { throw EditError.invalid("A title has at most 4 lines") }
      var l = last; l.text = "Line \(r.lines.count + 1)"; l.size = max(1.0 / Double(height), last.size * 0.75)
      r.lines.append(l)
    case .removeLine(let i):
      guard r.lines.count > 1 else { throw EditError.invalid("A title needs at least one line") }
      r.lines.remove(at: try line(i))
    }
    return r
  }
  public static func titleContent(project: Project, id: UUID) throws -> TitleContent {
    guard let item = MotionModel.find(id, in: try Editor.current(project)), case .title(let c) = item.content else { throw EditError.invalid("not_title") }
    return c
  }
  public static func operation(project: Project, id: UUID, change: KitTitleChange) throws -> EditOperation? {
    let next = try content(try titleContent(project: project, id: id), applying: change, width: project.settings.width, height: project.settings.height)
    return try KitEdits.setTitle(id, content: next, project: project)
  }
  public static func sizeText(_ line: TitleLine, height: Int) -> String { MotionFieldText.format(line.size * Double(height), unit: .px) }
  public static func positionText(_ c: TitleContent, width: Int, height: Int) -> (x: String, y: String) {
    (MotionFieldText.format(c.position[0] * Double(width), unit: .px), MotionFieldText.format(c.position[1] * Double(height), unit: .px))
  }
}

/// CT-03: the words and choices of the "not enough footage" sheet.
public struct OverlapSheetPlan: Equatable, Sendable {
  public var message: String, detail: String
  public var overlapEnabled: Bool, shorterEnabled: Bool
  public static func make(plan: TransitionPlan, rate: FrameRate) -> OverlapSheetPlan {
    let total = plan.requests.count, short = plan.short
    let message = "Not enough extra footage for \(short.count) of \(total) transition" + (total == 1 ? "." : "s.")
    let impossible = short.filter(\.impossible).count
    let two = (try? rate.time(2)) ?? .zero
    let overlapOK = short.contains { $0.overlapPossible && !$0.impossible }
    let shorterOK = short.contains { $0.available >= two }
    var lines: [String] = []
    if overlapOK { lines.append("Overlap Clips trims the clips to create the footage. Shortens the timeline by " + Timecode.format(plan.shortening, rate: rate) + ".") }
    if shorterOK { lines.append("Use Available Footage gives each short edit the longest transition that fits. Edits with less than 2 frames of room are skipped.") }
    if impossible > 0 { lines.append("\(impossible) edit" + (impossible == 1 ? " is" : "s are") + " too short to overlap and will be skipped.") }
    return OverlapSheetPlan(message: message, detail: lines.joined(separator: "\n"), overlapEnabled: overlapOK, shorterEnabled: shorterOK)
  }
}

/// Menu items that have no `EditorCommand` (they take a parameter).
public enum KitMenuAction: String, CaseIterable, Sendable {
  case addDipToBlack, addDipToWhite, connectTitleCard, fadeAudioIn, fadeAudioOut
  public static func enabled(_ action: KitMenuAction, selection: Set<UUID>) -> Bool {
    switch action {
    case .fadeAudioIn, .fadeAudioOut: return !selection.isEmpty
    default: return true
    }
  }
}

/// WO-06 Night B (AF-04, inspector half): the Volume row's keyframe diamond and the jump arrows. The state is read at the
/// playhead from the same keys the renderer and Claude use; editing the value with keys present follows WO-05 MM-06 (a key
/// at the playhead within half a frame takes the value, else a new key; outside the clip it is refused).
public struct VolumeKeyRowPlan: Equatable, Sendable {
  public enum Mark: Equatable, Sendable { case none, some, all }
  public var targets: [UUID]
  /// Any target has volume keys: the number box and slider then write keys, not the static value.
  public var keyed: Bool
  /// Do all / some targets have a key at the playhead.
  public var mark: Mark
  /// The playhead is inside every target (a key can be added or removed there).
  public var canKey: Bool
  /// Timeline times of the nearest key before / after the playhead across the targets.
  public var previous: Time?, next: Time?
  /// The volume shown: at the playhead when keyed (hold at the ends), the static value otherwise. `mixed` = targets differ.
  public var value: Double?, mixed: Bool
  public static func make(project: Project, selection: Set<UUID>, playhead: Time) -> VolumeKeyRowPlan? {
    guard let seq = try? Editor.current(project) else { return nil }
    let ids = AudioVolume.targets(in: seq, selection: selection).map(\.0), rate = project.settings.frameRate
    guard !ids.isEmpty else { return nil }
    var keyed = false, atPlayhead = 0, inside = 0, previous: Time?, next: Time?, values: [Double] = []
    for id in ids {
      guard let item = MotionModel.find(id, in: seq), case .asset(let clip) = item.content, let place = MotionTime.placement(of: id, in: seq) else { continue }
      let keys = clip.volumeKeys ?? []
      let tau = place.content(at: playhead)
      if place.contains(playhead) { inside += 1 }
      if !keys.isEmpty { keyed = true }
      if let tau, MotionEdits.nearestKey(keys, to: tau, rate: rate) != nil { atPlayhead += 1 }
      if keys.isEmpty { values.append(clip.volumeDB) }
      else if let tau { values.append(AudioVolume.clamp(MotionEval.value(keys, at: tau))) }
      for key in keys {
        guard let t = place.timeline(at: key.time), t >= place.visibleStart, t < place.visibleEnd else { continue }
        if let tau, MotionTime.withinHalfFrame(key.time, tau, rate: rate) { continue }
        if t < playhead { if previous == nil || t > previous! { previous = t } }
        else if t > playhead { if next == nil || t < next! { next = t } }
      }
    }
    let first = values.first
    let mixed = values.contains { abs($0 - (first ?? 0)) > 0.0001 }
    return VolumeKeyRowPlan(targets: ids, keyed: keyed, mark: atPlayhead == 0 ? .none : atPlayhead == ids.count ? .all : .some,
      canKey: inside == ids.count, previous: previous, next: next, value: first, mixed: mixed)
  }
}

public enum VolumeKeyRowEdits {
  /// The diamond: remove the keys at the playhead when every target has one, else add one (current value) on each.
  public static func toggle(project: Project, plan: VolumeKeyRowPlan, playhead: Time) throws -> EditOperation? {
    guard plan.canKey else { throw EditError.invalid("playhead_outside_item") }
    let ids = Set(plan.targets)
    return plan.mark == .all ? try KitEdits.removeVolumeKey(ids, at: playhead, project: project)
      : try KitEdits.setVolumeKey(ids, at: playhead, project: project)
  }
  /// A typed or dragged value. With keys present it is a key at the playhead (MM-06); otherwise today's static edit.
  public static func setValue(project: Project, selection: Set<UUID>, playhead: Time, db: Double) throws -> EditOperation? {
    guard db.isFinite else { throw EditError.invalid("out_of_bounds: Volume must be -96 to +12 dB") }
    if let plan = VolumeKeyRowPlan.make(project: project, selection: selection, playhead: playhead), plan.keyed {
      return try KitEdits.setVolume(Set(plan.targets), db: AudioVolume.clamp(db), at: playhead, project: project)
    }
    return try InspectorEdits.volume(project: project, selection: selection, value: db)
  }
}
