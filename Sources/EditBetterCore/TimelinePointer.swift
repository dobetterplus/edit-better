import CoreGraphics
import Foundation

public enum TimelinePressIntent: Equatable, Sendable {
  case trim(TimelineHit)
  case move(UUID)
  case selection(UUID)
  case volume(UUID)
  case marquee
  public static func from(_ hit: TimelineHit) -> Self {
    switch hit {
    case .leftEdge, .rightEdge, .editPoint: return .trim(hit)
    case .item(let id): return .move(id)
    case .volumeLine(let id): return .volume(id)
    case .fadeHandle(let id, _, _), .volumeKey(let id, _): return .selection(id)
    case .transition, .transitionEdge, .empty: return .marquee
    }
  }
}
public struct TimelineClick: Sendable {
  public var selectionOnly = false
  public var intent: TimelinePressIntent {
    if selectionOnly, case .item(let id) = hit { return .selection(id) }
    return TimelinePressIntent.from(hit)
  }
  public var time: Time, hit: TimelineHit, selection: Set<UUID>
  public static func compoundOpenTarget(layout: TimelineLayout, point: CGPoint, count: Int) -> UUID? {
    guard count == 2 else { return nil }
    return layout.clips.reversed().first {
      ($0.kind == .compound || $0.kind == .storyline)
        && point.y >= $0.rect.minY && point.y <= $0.rect.maxY
        && point.x >= $0.rect.minX - 2 && point.x <= $0.rect.maxX + 2
    }?.id
  }
  private static func isEditPoint(_ hit: TimelineHit) -> Bool {
    if case .editPoint = hit { return true }
    return false
  }
  public static func frame(layout: TimelineLayout, x: CGFloat, snapping: Bool, playhead: Time)
    throws -> Time
  {
    let raw = try layout.time(at: x)
    return try snapping ? layout.snapped(raw, playhead: playhead) : raw
  }
  public static func plan(
    layout: TimelineLayout, point: CGPoint, selection: Set<UUID>, command: Bool,
    snapping: Bool, playhead: Time, tool: TimelineTool, duplicate: Bool = false,
    selectedEdge: TimelineHit = .empty
  ) throws -> TimelineClick {
    let time = try frame(layout: layout, x: point.x, snapping: snapping, playhead: playhead)
    var hit = layout.hit(point, edges: !duplicate, tool: tool)
    var selectionOnly = false
    // Kit controls (transition band / edge, fade handle) win over the exact-cut selection override.
    let kitControl: Bool
    switch hit {
    case .transition, .transitionEdge, .fadeHandle, .volumeKey: kitControl = true
    default: kitControl = false
    }
    if !duplicate, tool == .select, !kitControl, let cut = layout.edits.first(where: {
      abs(point.x - $0.rect.midX) < 0.5 && $0.rect.minY <= point.y && point.y <= $0.rect.maxY
    }) { hit = .item(cut.right); selectionOnly = true }
    let id: UUID?
    switch hit {
    case .volumeLine(let i), .item(let i), .leftEdge(let i), .rightEdge(let i), .editPoint(let i, _): id = i
    case .fadeHandle(let i, _, _), .volumeKey(let i, _): id = i
    case .transition, .transitionEdge, .empty: id = nil
    }
    var selected = selection
    if let id {
      if case .volumeLine = hit {
        // Modifiers must never remove the origin of an audio gesture.
        if command { selected.insert(id) }
        else if !selected.contains(id) { selected = [id] }
      } else if command {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
      } else if isEditPoint(selectedEdge) || !selected.contains(id) {
        selected = [id]
      }
    } else if !command {
      // Chris 12/12: a click on empty timeline (to move the playhead) keeps the selection. Only another clip,
      // a transition, a drawn box or Shift-Command-A changes it.
      if case .empty = hit {} else { selected = [] }
    }
    return TimelineClick(selectionOnly: selectionOnly, time: time, hit: hit, selection: selected)
  }
}
public struct TimelineDropFeedback: Sendable {
  public var target: Time, lane: Int, displacement: CGPoint, insertionX: CGFloat?
}
public enum ClipTransfer {
  public static func audioOnly(_ item: TimelineItem, project: Project) -> Bool {
    switch item.content {
    case .asset(let c):
      return c.components == .audioOnly
        || project.assets.first { $0.id == c.assetID }?.kind == .audioOnly
    case .compound(let s), .storyline(let s):
      return !s.items.isEmpty && s.items.allSatisfy { audioOnly($0, project: project) }
    case .title: return false
    case .gap: return false
    }
  }
  public static func feedback(
    project: Project, layout: TimelineLayout, clicked: UUID, start: CGPoint,
    pointer: CGPoint, visible: CGRect, snapping: Bool, playhead: Time, selection: Set<UUID>,
    tool: TimelineTool = .select
  ) throws -> TimelineDropFeedback? {
    guard visible.contains(pointer), let c = layout.clips.first(where: { $0.id == clicked }),
      let item = TimelineAccess.item(clicked, in: try Editor.current(project))
    else { return nil }
    // Chris 11/30: a connected clip goes on whichever row it's dropped on, above or below the storyline (as in Final Cut);
    // was: video forced above, sound-only forced below. A row below draws behind the storyline.
    let lane = layout.lane(at: pointer.y)
    if case .gap = item.content, lane != 0 { return nil }
    let delta = CGPoint(x: pointer.x - start.x, y: pointer.y - start.y)
    let raw = try layout.time(at: c.rect.minX + delta.x)
    let time = try snapping ? layout.snapped(raw, playhead: playhead, excluding: selection) : raw
    let seq = try Editor.current(project)
    let insertion = try layout.time(at: pointer.x)
    let bound = try StorylineDrop.boundary(
      c.parentID == nil && lane == 0 && tool != .position ? insertion : time, in: seq)
    return TimelineDropFeedback(
      target: c.parentID == nil && lane == 0 && tool != .position ? bound : time, lane: lane, displacement: delta,
      insertionX: lane == 0 && tool != .position ? layout.x(bound) : nil)
  }
  public static func plan(
    project: Project, clicked: UUID, selection: Set<UUID>, at target: Time,
    lane: Int, tool: TimelineTool, duplicate: Bool
  ) throws -> DuplicateDragPlan {
    let seq = try Editor.current(project)
    guard let original = TimelineAccess.item(clicked, in: seq) else {
      throw EditError.invalid("Drag origin missing")
    }
    if duplicate {
      return try DuplicateDrag.plan(
        project: project, clicked: clicked, selection: selection, at: target, lane: lane)
    }
    let layout = try TimelineLayout.make(project, zoom: 1, size: .zero)
    let chosen = selection.contains(clicked) ? selection : [clicked]
    let moving = layout.clips.filter { chosen.contains($0.id) }.sorted { $0.start < $1.start }
    let origin = layout.clips.first { $0.id == clicked }!
    if lane == 0 && origin.parentID == nil {
      let boundary = try tool == .position ? target : StorylineDrop.boundary(target, in: seq)
      let op = try TimelineDrag.operation(
        project: project, id: clicked, hit: .item(clicked), at: boundary,
        lane: 0, tool: tool, selection: chosen)
      return DuplicateDragPlan(operation: op, copies: chosen)
    }
    // Moving a connected run within lanes preserves each clip's offset. A
    // selected parent's children are carried only once when it is lifted.
    if lane != 0 && moving.allSatisfy({ $0.parentID != nil }) {
      let ops = try moving.map { c in
        EditOperation.moveConnected(
          c.id, at: try max(.zero, target + c.start - origin.start),
          lane: lane + c.lane - origin.lane == 0 ? lane : lane + c.lane - origin.lane)
      }
      return DuplicateDragPlan(operation: .batch(ops), copies: chosen)
    }
    var items: [(TimelineItem, Time, Int)] = []
    var removed = chosen
    for c in moving {
      if let parent = c.parentID, chosen.contains(parent) { continue }
      var item = TimelineAccess.item(c.id, in: seq)!
      for child in item.connected {
        items.append((child.item, try c.start + child.anchor - origin.start, child.lane + lane))
        removed.insert(child.id)
      }
      item.connected = []
      items.append((item, try c.start - origin.start, lane))
    }
    var operations: [EditOperation] = [.delete(removed)]
    if lane == 0 {
      var removedProject = try Editor(project)
      try removedProject.apply(.delete(removed))
      var at = try StorylineDrop.boundary(target, in: Editor.current(removedProject.project))
      for (item, _, _) in items {
        operations.append(.insert(item, at: at))
        at = try at + item.duration
      }
    } else {
      for (item, offset, l) in items {
        operations.append(
          .connect(item, at: try max(.zero, target + offset), lane: l == 0 ? lane : l))
      }
    }
    return DuplicateDragPlan(operation: .batch(operations), copies: Set(items.map { $0.0.id }))
  }
}

public struct TimelineDragPicture: @unchecked Sendable {
  public var image: CGImage, bounds: CGRect, sourceRects: [CGRect]
  public func destination(_ delta: CGPoint) -> CGRect { bounds.offsetBy(dx: delta.x, dy: delta.y) }
}

/// WO-06 lane 3 (9.2, AF-02): the geometry and the edits behind the timeline's kit controls. Everything here is Core
/// so the checks drive the same code the pointer drives, and so the Claude router (`KitCommandRouter`) calls the very
/// same builders: a fade or transition set by hand and by command are the same edit (KC-C1).
public enum KitTimelineDrag {
  public static func defaultFadeShape() -> FadeShape {
    UserDefaults.standard.string(forKey: KitEdits.defaultFadeShapeKey).flatMap(FadeShape.init(rawValue:)) ?? .sCurve
  }

  // MARK: Transition edge drag

  public struct TransitionResize: Sendable {
    public var duration: Time
    /// What the pointer asked for, in frames, before the media limit.
    public var requestedFrames: Int64
    public var maximum: Time
    public var limited: Bool
    /// Shown at the pointer when the media runs out.
    public var reason: String?
    public var rect: CGRect
  }
  /// The longest duration (whole frames, ≤ 30 s) of this transition that still fits its media and neighbours.
  public static func maximumDuration(_ transition: Transition, project: Project) throws -> Time {
    let seq = try Editor.current(project), rate = project.settings.frameRate
    let others = seq.transitions.filter { $0.id != transition.id }
    var lo: Int64 = 2, hi = Int64(30) * Int64((Double(rate.numerator) / Double(rate.denominator)).rounded(.down)), best: Int64 = 0
    while lo <= hi {
      let mid = lo + (hi - lo) / 2
      var candidate = transition; candidate.duration = try rate.time(mid)
      if try TransitionGeometry.fits(candidate, in: seq, project: project, accepted: others) { best = mid; lo = mid + 1 } else { hi = mid - 1 }
    }
    return try rate.time(best)
  }
  /// `deltaFrames` is how far the dragged edge moved OUTWARD (growing the transition), in whole frames. A transition
  /// centred on an edit grows and shrinks symmetrically (so by 2 frames per frame of drag, parity kept); an edge
  /// transition has one free edge and moves 1 for 1. Never below 2 frames, never past the media (reason shown).
  public static func transitionResize(project: Project, layout: TimelineLayout, id: UUID, deltaFrames: Int64) throws -> TransitionResize {
    let seq = try Editor.current(project), rate = project.settings.frameRate
    guard let t = seq.transitions.first(where: { $0.id == id }), let band = layout.transitions.first(where: { $0.id == id }) else {
      throw EditError.invalid("unknown_transition")
    }
    let original = TransitionGeometry.frames(t.duration, rate: rate)
    let step: Int64 = band.edgeOnly ? 1 : 2
    var wanted = original + step * deltaFrames
    let floor: Int64 = band.edgeOnly ? 2 : (original % 2 == 0 ? 2 : 3)
    wanted = max(floor, wanted)
    let maxTime = try maximumDuration(t, project: project)
    var maxFrames = TransitionGeometry.frames(maxTime, rate: rate)
    if !band.edgeOnly, (maxFrames - original) % 2 != 0 { maxFrames -= 1 }
    let chosen = max(floor, min(wanted, maxFrames))
    let limited = wanted > maxFrames
    var changed = t; changed.duration = try rate.time(chosen)
    let span = try TransitionGeometry.span(changed, in: seq, rate: rate)
    let rect = CGRect(x: layout.x(span.start), y: band.rect.minY, width: max(1, layout.x(span.end) - layout.x(span.start)), height: band.rect.height)
    let reason = limited ? "Not enough footage for a longer transition. Longest here: " + Timecode.format(maxTime, rate: rate) : nil
    return TransitionResize(duration: changed.duration, requestedFrames: wanted, maximum: maxTime, limited: limited, reason: reason, rect: rect)
  }
  /// ONE edit: the same builder the inspector's duration field and the `set_transition` command use.
  public static func transitionOperation(project: Project, id: UUID, duration: Time) throws -> EditOperation? {
    let seq = try Editor.current(project)
    guard var t = seq.transitions.first(where: { $0.id == id }) else { throw EditError.invalid("unknown_transition") }
    guard t.duration != duration else { return nil }
    t.duration = duration
    return try KitEdits.setTransition(id, transition: t, project: project)
  }

  // MARK: Audio fade handles

  public enum FadeChange: Sendable {
    /// The VISIBLE length of the fade (what the handle shows); nil removes the fade. The part of a fade already
    /// used up by a blade (`hidden`) is kept, so a sliced fade stays sample-continuous.
    case visibleLength(Time?, shape: FadeShape?)
    case shape(FadeShape)
  }
  /// What a handle drag produces. `deltaX` is the pointer movement since mouse-down, in points; zoom is points per frame.
  public static func draggedVisibleLength(start: Fade?, duration: Time, head: Bool, deltaX: CGFloat, zoom: CGFloat, rate: FrameRate) throws -> Time? {
    guard zoom > 0, deltaX.isFinite else { throw EditError.invalid("Invalid timeline geometry") }
    let hidden = start?.hidden ?? .zero
    let startVisible = start.flatMap { try? $0.length - $0.hidden } ?? .zero
    let startFrames = TransitionGeometry.frames(startVisible, rate: rate)
    let moved = Int64((deltaX / zoom).rounded()) * (head ? 1 : -1)
    // A press and release with no movement changes nothing, whatever the fade's hidden time (a blade-sliced fade can
    // have more hidden time than the piece has duration).
    if moved == 0 { return startVisible > .zero ? startVisible : nil }
    // The VISIBLE part is bounded by the clip alone; hidden time only has to keep the stored length within the 600 s cap.
    let ceiling = TransitionGeometry.frames(try Time(600), rate: rate) - TransitionGeometry.frames(hidden, rate: rate)
    let capacity = max(0, min(TransitionGeometry.frames(duration, rate: rate), ceiling))
    // A fade already at or past the limit (blade output can be longer than its piece) is never shortened by a drag outward.
    if moved > 0, startFrames >= capacity { return startVisible > .zero ? startVisible : nil }
    let frames = max(0, min(capacity, startFrames + moved))
    return frames == 0 ? nil : try rate.time(frames)
  }
  /// Same checks as `KitEdits.setFade`, except the "fits the clip" rule bounds the VISIBLE length (`length - hidden`):
  /// a blade-sliced fade keeps its hidden part, so its stored length may exceed the piece's duration.
  static func fadeSet(_ ids: Set<UUID>, media: FadeMedia, edge: FadeEdge, fade: Fade?, project: Project) throws -> EditOperation? {
    let seq = try Editor.current(project)
    var unchanged = true
    for id in ids {
      guard let item = MotionModel.find(id, in: seq) else { throw EditError.invalid("unknown_item") }
      guard media == .audio ? KitEdits.hasAudio(item) : MotionModel.isPicture(item, in: project) else { throw EditError.invalid(media == .audio ? "not_audio" : "not_video") }
      let pair = media == .audio ? item.audioFades : item.videoFades
      if (edge == .in ? pair?.fadeIn : pair?.fadeOut) == fade { continue }   // already exactly this: nothing to validate or change
      unchanged = false
      if let fade {
        try KitValidation.validate(fade, rate: project.settings.frameRate)
        guard try fade.length - fade.hidden <= item.duration else { throw EditError.invalid("New fade exceeds the clip") }
      }
    }
    if unchanged { return nil }   // every item already has exactly this fade: no edit, no undo step, bytes identical
    return try KitEdits.checked(.named("Adjust Fade", .setFade(ids, media: media, edge: edge, fade)), project: project)
  }
  public static func fadeOperation(project: Project, items: Set<UUID>, media: FadeMedia, edge: FadeEdge, change: FadeChange) throws -> EditOperation? {
    let seq = try Editor.current(project)
    var planned: [(UUID, Fade?)] = []
    for id in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item = MotionModel.find(id, in: seq) else { throw EditError.invalid("unknown_item") }
      let pair = media == .audio ? item.audioFades : item.videoFades
      let current = edge == .in ? pair?.fadeIn : pair?.fadeOut
      switch change {
      case .visibleLength(let visible, let shape):
        if let visible { let hidden = current?.hidden ?? .zero
          planned.append((id, Fade(length: try visible + hidden, hidden: hidden, shape: shape ?? current?.shape ?? defaultFadeShape())))
        } else { planned.append((id, nil)) }
      case .shape(let shape):
        guard let current else { throw EditError.invalid("out_of_bounds: There is no fade on that edge to reshape") }
        planned.append((id, Fade(length: current.length, hidden: current.hidden, shape: shape)))
      }
    }
    guard let first = planned.first else { return nil }
    if planned.allSatisfy({ $0.1 == first.1 }) {
      return try fadeSet(items, media: media, edge: edge, fade: first.1, project: project)
    }
    var inner: [EditOperation] = []
    for (id, fade) in planned {
      _ = try fadeSet([id], media: media, edge: edge, fade: fade, project: project)   // validates this item alone
      inner.append(.setFade([id], media: media, edge: edge, fade))
    }
    return try KitEdits.checked(.named("Adjust Fade", .batch(inner)), project: project)
  }

  // MARK: Volume keyframes (AF-04)

  /// What a key or line drag would leave: the keys to draw, the ONE edit it commits (nil = nothing changed), a readout.
  public struct VolumeKeyDrag: Sendable {
    public var keys: [Keyframe]
    public var operation: EditOperation?
    public var readout: String
  }
  private static func volumeClip(_ layout: TimelineLayout, _ id: UUID) throws -> (TimelineClipRect, [Keyframe], VolumeGeometry) {
    guard let clip = layout.clips.first(where: { $0.id == id }) else { throw EditError.invalid("unknown_item") }
    guard let keys = clip.volumeKeys, !keys.isEmpty else { throw EditError.invalid("no_key_at_time") }
    let band = clip.appearance.regions(clip.rect).waveform
    return (clip, keys, VolumeGeometry(band: band, waveformScale: clip.appearance.waveformScale))
  }
  /// Timeline time of a key (exact, whatever the frame grid).
  static func timelineTime(of key: Keyframe, in clip: TimelineClipRect) throws -> Time {
    guard let local = RetimeMap.local(clip.retime, ofContent: try key.time - clip.sourceIn) else { throw EditError.invalid("volume_key_outside_clip") }
    return try clip.start + local
  }
  /// Movement up to this many points (either way) is still a click: a key or line press with a little hand jitter changes nothing.
  public static let clickSlop: CGFloat = 2
  private static func roundedDB(_ value: Double) -> Double { AudioVolume.clamp((value * 10_000).rounded() / 10_000) }
  private static func keyReadout(_ db: Double, _ time: Time, rate: FrameRate) -> String {
    VolumeGeometry.format(db) + " · " + Timecode.format(time, rate: rate)
  }
  /// Drag one key. Vertical = dB in 0.1 steps (whole dB with `whole`), horizontal = whole frames; the key cannot pass a
  /// neighbour or leave the clip. A drag that ends where it started (no net frame, no net tenth of a dB) changes NOTHING,
  /// whatever the stored value's decimals (an exact no-op click must not round the stored dB or snap an off-grid key).
  public static func volumeKeyDrag(project: Project, layout: TimelineLayout, id: UUID, index: Int, deltaX: CGFloat, deltaY: CGFloat,
                                   whole: Bool = false, fine: Bool = false) throws -> VolumeKeyDrag {
    let (clip, keys, geometry) = try volumeClip(layout, id)
    guard keys.indices.contains(index), deltaX.isFinite, deltaY.isFinite else { throw EditError.invalid("no_key_at_time") }
    let rate = layout.rate, frame = try rate.frame
    let key = keys[index]
    let clicked = abs(deltaX) <= clickSlop && abs(deltaY) <= clickSlop
    var db = clicked ? key.value : geometry.dragged(from: key.value, deltaY: deltaY, whole: whole, fine: fine)
    if abs(db - key.value) < 0.05 { db = key.value }
    db = db == key.value ? key.value : roundedDB(db)
    let from = try timelineTime(of: key, in: clip)
    var moved = clicked ? 0 : Int64((deltaX / layout.zoom).rounded())
    var to = from
    if moved != 0 {
      var lo = clip.start, hi = try clip.start + clip.duration - frame
      if index > 0, let previous = try? timelineTime(of: keys[index - 1], in: clip) { lo = max(lo, try previous + frame) }
      if index + 1 < keys.count, let next = try? timelineTime(of: keys[index + 1], in: clip) { hi = min(hi, try next - frame) }
      if lo > hi { moved = 0 } else {
        let wanted = try rate.floor(moved > 0 ? from + rate.time(moved) : from - rate.time(-moved))
        to = min(hi, max(lo, wanted))
        if to == from { moved = 0 }
      }
    }
    var next = keys
    next[index].value = db
    if to != from { next[index].time = try clip.sourceIn + RetimeMap.content(clip.retime, atLocal: to - clip.start) }
    guard to != from || db != key.value else {
      return VolumeKeyDrag(keys: keys, operation: nil, readout: keyReadout(key.value, from, rate: rate))
    }
    let op = try KitEdits.checked(.named("Move Volume Keyframe", .moveVolumeKey(id, from: from, to: to, db: db == key.value ? nil : db)), project: project)
    return VolumeKeyDrag(keys: next, operation: op, readout: keyReadout(db, to, rate: rate))
  }
  /// The strip's fade handle: the ONE edit for a handle `deltaX` points from where it was pressed (the same maths for the live
  /// preview and for the release, which uses the release point). nil = the fade is exactly where it started.
  public static func stripFadeOperation(project: Project, id: UUID, head: Bool, start: Fade?, duration: Time, deltaX: CGFloat,
                                        zoom: CGFloat, rate: FrameRate) throws -> EditOperation? {
    let visible = try draggedVisibleLength(start: start, duration: duration, head: head, deltaX: deltaX, zoom: zoom, rate: rate)
    return try fadeOperation(project: project, items: [id], media: .video, edge: head ? .in : .out, change: .visibleLength(visible, shape: nil))
  }
  /// Drag the line itself on a keyed clip: between two keys moves both (their dB shifts together), before the first or
  /// after the last moves that one key. `startX` is where the press landed (clip-relative maths uses the layout).
  public static func volumeLineDrag(project: Project, layout: TimelineLayout, id: UUID, startX: CGFloat, deltaY: CGFloat,
                                    whole: Bool = false, fine: Bool = false) throws -> VolumeKeyDrag {
    let (clip, keys, geometry) = try volumeClip(layout, id)
    guard deltaY.isFinite else { throw EditError.invalid("out_of_bounds") }
    guard let tau = VolumeGeometry.contentTime(sourceIn: clip.sourceIn, retime: clip.retime, localX: startX - clip.rect.minX, zoom: layout.zoom, rate: layout.rate) else {
      throw EditError.invalid("playhead_outside_item")
    }
    let indices: [Int]
    if let k = MotionEval.segment(keys, at: tau) { indices = k + 1 < keys.count ? [k, k + 1] : [k] } else { indices = [0] }
    let line = AudioVolume.clamp(MotionEval.value(keys, at: tau))
    var delta = abs(deltaY) <= clickSlop ? 0 : geometry.dragged(from: line, deltaY: deltaY, whole: whole, fine: fine) - line
    delta = (delta * 10).rounded() / 10
    if abs(delta) < 0.05 { delta = 0 }
    let values = indices.map { keys[$0].value }
    delta = max(delta, KitValidation.volumeRange.lowerBound - values.min()!)
    delta = min(delta, KitValidation.volumeRange.upperBound - values.max()!)
    var next = keys
    var ops: [EditOperation] = []
    if delta != 0 {
      for i in indices {
        let at = try timelineTime(of: keys[i], in: clip)
        let value = roundedDB(keys[i].value + delta)
        next[i].value = value
        ops.append(.moveVolumeKey(id, from: at, to: at, db: value))
      }
    }
    let first = try timelineTime(of: keys[indices[0]], in: clip)
    guard !ops.isEmpty else { return VolumeKeyDrag(keys: keys, operation: nil, readout: keyReadout(keys[indices[0]].value, first, rate: layout.rate)) }
    let op = try KitEdits.checked(.named("Move Volume Keyframe\(indices.count > 1 ? "s" : "")", ops.count == 1 ? ops[0] : .batch(ops)), project: project)
    return VolumeKeyDrag(keys: next, operation: op, readout: keyReadout(next[indices[0]].value, first, rate: layout.rate))
  }
  /// A selected key is remembered by its stored time, never by index (adding a key before it shifts every index).
  public static func volumeKeyIndex(layout: TimelineLayout, id: UUID, content: Time) -> Int? {
    layout.clips.first(where: { $0.id == id })?.volumeKeys?.firstIndex(where: { $0.time == content })
  }
  /// Option-click on the line: a key at that time with the line's value (a plain no-op when one already sits there).
  public static func addVolumeKeyOperation(project: Project, layout: TimelineLayout, id: UUID, x: CGFloat) throws -> EditOperation? {
    guard let clip = layout.clips.first(where: { $0.id == id }), !clip.audioTracks.isEmpty else { throw EditError.invalid("not_audio") }
    let frame = try layout.rate.frame
    let raw = try layout.time(at: x)
    let last = try clip.start + clip.duration - frame
    guard last >= clip.start else { throw EditError.invalid("playhead_outside_item") }
    let at = min(last, max(clip.start, raw))
    return try KitEdits.setVolumeKey([id], at: at, db: nil, interp: nil, project: project)
  }
  public static func removeVolumeKeyOperation(project: Project, layout: TimelineLayout, id: UUID, index: Int) throws -> EditOperation? {
    let (clip, keys, _) = try volumeClip(layout, id)
    guard keys.indices.contains(index) else { throw EditError.invalid("no_key_at_time") }
    return try KitEdits.removeVolumeKey([id], at: try timelineTime(of: keys[index], in: clip), project: project)
  }
  public static func volumeKeyInterpOperation(project: Project, layout: TimelineLayout, id: UUID, index: Int, interp: KeyInterp) throws -> EditOperation? {
    let (clip, keys, _) = try volumeClip(layout, id)
    guard keys.indices.contains(index) else { throw EditError.invalid("no_key_at_time") }
    if keys[index].interp == interp { return nil }
    return try KitEdits.setVolumeKey([id], at: try timelineTime(of: keys[index], in: clip), db: nil, interp: interp, project: project)
  }

  // MARK: Browser drops (9.3, K8)

  public static func payload(from data: Data) -> KitPasteboardPayload? { try? JSONDecoder().decode(KitPasteboardPayload.self, from: data) }
  /// The edit a pointer is over: a cut between two storyline items, or the head / tail of the storyline (an edge
  /// transition). A side that is a gap is an edge (fade from/to black), like Cmd+T.
  public static func transitionDropEdit(project: Project, layout: TimelineLayout, point: CGPoint, tolerance: CGFloat = 14) throws -> EditRef? {
    let seq = try Editor.current(project), path = project.timelineHistory
    func picture(_ item: TimelineItem) -> Bool { if case .gap = item.content { return false }; return true }
    guard point.y >= layout.band.minY - 12, point.y <= layout.band.maxY + 12 else { return nil }
    func valid(_ ref: EditRef) -> EditRef? {
      guard ref.outgoing != nil || ref.incoming != nil, let two = try? project.settings.frameRate.time(2) else { return nil }
      return (try? TransitionGeometry.endpoints(Transition(outgoing: ref.outgoing, incoming: ref.incoming, duration: two), in: seq)) != nil ? ref : nil
    }
    var best: (EditRef, CGFloat)?
    for edit in layout.edits {
      let d = abs(point.x - edit.rect.midX)
      guard d <= tolerance, let a = seq.items.first(where: { $0.id == edit.left }), let b = seq.items.first(where: { $0.id == edit.right }) else { continue }
      if let ref = valid(EditRef(sequencePath: path, outgoing: picture(a) ? a.id : nil, incoming: picture(b) ? b.id : nil)), best == nil || d < best!.1 { best = (ref, d) }
    }
    if best == nil, let first = seq.items.first, picture(first), abs(point.x - layout.x(.zero)) <= tolerance,
       let ref = valid(EditRef(sequencePath: path, outgoing: nil, incoming: first.id)) { best = (ref, abs(point.x - layout.x(.zero))) }
    if best == nil, let last = seq.items.last, picture(last), let end = try? seq.duration, abs(point.x - layout.x(end)) <= tolerance,
       let ref = valid(EditRef(sequencePath: path, outgoing: last.id, incoming: nil)) { best = (ref, abs(point.x - layout.x(end))) }
    return best?.0
  }
  /// The plan for dropping a transition payload on `edit`: the same builder Cmd+T and `add_transition` use.
  public static func transitionDropPlan(project: Project, edit: EditRef, payload: KitPasteboardPayload) throws -> TransitionPlan {
    guard payload.kind.lowercased().contains("transition") else { throw EditError.invalid("not_a_transition") }
    let kind = payload.transitionKind ?? .crossDissolve
    return try KitEdits.addTransitions([edit], kind: kind, duration: KitPreferences.defaultTransitionDuration(rate: project.settings.frameRate, motion: payload.motion ?? .smooth, kind: kind),
                                       color: kind == .dipToColor ? (payload.color ?? [0, 0, 0]) : nil,
                                       direction: (kind == .slide || kind == .push) ? (payload.direction ?? .left) : nil,
                                       motion: payload.motion ?? .smooth, project: project)
  }
  /// A title payload dropped on the timeline: connected at the drop time on the lane under the pointer (above the
  /// storyline; the storyline itself is refused).
  public static func titleDrop(project: Project, layout: TimelineLayout, point: CGPoint, payload: KitPasteboardPayload) throws -> (EditOperation, UUID) {
    guard payload.kind.lowercased().contains("title") else { throw EditError.invalid("not_title") }
    let lane = layout.lane(at: point.y)
    guard lane > 0 else { throw EditError.invalid("Titles connect above the storyline: drop the title on a lane above it.") }
    let at = try layout.time(at: point.x)
    return try KitEdits.addTitle(template: payload.template ?? .basic, at: at, lane: lane, project: project)
  }
}

/// TT-06 rank 7: the maths behind double-clicking a title in the viewer. Core so ebcheck proves it; the NSTextView is the view's.
public enum KitTitleViewerEdit {
  public static let lineCountMessage = "This box keeps the title's number of lines. Use the inspector's + and − to add or remove a line."
  /// Where the text sits on the canvas (pixels, y UP, like `TitleRenderer.layout`): the union of `TitleRenderer.layout`'s text lines
  /// (integration item 16, 10/6). The stored-position estimate below only runs if the layout comes back empty (font failure), so the editor still lands on the title.
  public static func canvasRect(_ content: TitleContent, canvas: CGSize) -> CGRect {
    let g = TitleRenderer.layout(content, canvas: canvas)
    let lines = g.lines.filter { $0.width > 1 && $0.height > 1 }
    if !lines.isEmpty { return lines.dropFirst().reduce(lines[0]) { $0.union($1) } }
    if g.bounds.width > 1, g.bounds.height > 1 { return g.bounds }
    let height = content.lines.reduce(0) { $0 + $1.size * Double(canvas.height) * 1.25 }
    let widest = content.lines.map { Double($0.text.count) * $0.size * Double(canvas.height) * 0.6 }.max() ?? 0
    let w = max(0.12 * canvas.width, CGFloat(widest)), h = max(0.05 * canvas.height, CGFloat(height))
    let cx = canvas.width / 2 + CGFloat(content.position.first ?? 0) * canvas.width
    let cy = canvas.height / 2 + CGFloat(content.position.dropFirst().first ?? 0) * canvas.height
    return CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
  }
  /// The titles showing at `playhead` in the open sequence, topmost lane first.
  public static func titles(project: Project, playhead: Time) -> [(id: UUID, content: TitleContent, lane: Int)] {
    guard let seq = try? Editor.current(project) else { return [] }
    var found: [(UUID, TitleContent, Int)] = []
    for item in seq.items {
      for c in item.connected {
        guard case .title(let content) = c.item.content, MotionTime.placement(of: c.item.id, in: seq)?.contains(playhead) == true else { continue }
        found.append((c.item.id, content, c.lane))
      }
    }
    return found.sorted { $0.2 > $1.2 }.map { (id: $0.0, content: $0.1, lane: $0.2) }
  }
  /// The title a double-click at a CANVAS point (pixels, y up) lands on, if any (padded a little so a thin line is hittable).
  public static func hit(project: Project, playhead: Time, canvasPoint: CGPoint) -> UUID? {
    let canvas = MotionModel.canvas(project.settings)
    let pad = canvas.height * 0.01
    return titles(project: project, playhead: playhead).first { canvasRect($0.content, canvas: canvas).insetBy(dx: -pad, dy: -pad).contains(canvasPoint) }?.id
  }
  /// What committing the box should do for the text AS IT IS NOW: the one edit, or nil when the text is the original (typed back)
  /// or cannot be applied (too long, wrong number of lines). nil means cancel: never commit an earlier preview.
  public static func settleOperation(project: Project, id: UUID, text: String) -> EditOperation? {
    (try? operation(project: project, id: id, text: text)) ?? nil
  }
  /// A click at `point` (the overlay's own coordinates) keeps the box editing when it lands inside the box's frame in its PARENT
  /// (the scroll view's frame, not the text view's frame inside that scroll view, which starts at zero).
  public static func boxKeepsEditing(scrollFrame: CGRect, point: CGPoint) -> Bool { scrollFrame.contains(point) }
  public static func text(_ content: TitleContent) -> String { content.lines.map(\.text).joined(separator: "\n") }
  /// ONE edit setting every line's text, or nil when nothing changed. The number of lines is fixed here.
  public static func operation(project: Project, id: UUID, text: String) throws -> EditOperation? {
    guard let item = MotionModel.find(id, in: try Editor.current(project)), case .title(var content) = item.content else { throw EditError.invalid("not_title") }
    let parts = text.components(separatedBy: "\n")
    guard parts.count == content.lines.count else { throw EditError.invalid(lineCountMessage) }
    for (i, part) in parts.enumerated() { content.lines[i].text = part }
    return try KitEdits.setTitle(id, content: content, project: project)
  }
}
