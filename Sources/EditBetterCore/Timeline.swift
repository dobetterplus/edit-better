import CoreGraphics
import Foundation

public enum TimelineTool: String, Sendable { case select, blade, trim, position }
public enum TimelineKind: Sendable, Equatable { case asset, gap, compound, storyline, title }
public struct TimelineClipRect: Sendable {
  public var id: UUID, parentID: UUID?
  public var rect: CGRect
  public var start: Time, duration: Time
  public var lane: Int
  public var name: String
  public var kind: TimelineKind
  public var assetID: UUID?
  public var sourceIn: Time
  public let retime: RetimeMap?
  public var role: AudioRole?
  public var offline: Bool, enabled: Bool
  public var volumeDB: Double
  public var audioTracks: [Int]
  public var sourceAspect: CGFloat = 16 / 9
  public var sourceRate: FrameRate = .ntsc
  public var appearance = ClipAppearance()
  /// WO-06 lane 3: the item's audio fades and the edges a transition governs (D2: stored, not applied, handle hidden).
  public var audioFades: FadePair? = nil
  public var suspendedEdges: FadeEdgeSet = []
  /// WO-06 Night B (AF-04): the clip's volume keyframes (content time). nil = the static volume line.
  public var volumeKeys: [Keyframe]? = nil
  /// B11 (Chris 10/18: compound clips drew as a plain grey bar): a compound's storyline clips, each laid out where it sits along
  /// the compound's own rect (clipped to it when drawn), so the compound shows their filmstrips and waveforms like a clip.
  /// Empty for every other kind, and for a retimed compound (its inner clocks would compose two maps; drawn plain, LATER).
  public var inner: [TimelineClipRect] = []
}
/// WO-06 9.2: a transition band across the top 40 % of the storyline row, over its span.
public struct TimelineTransitionRect: Sendable {
  public var id: UUID
  public var outgoing: UUID?, incoming: UUID?
  public var rect: CGRect
  public var start: Time, edit: Time, duration: Time
  public var kind: TransitionKind, motion: TransitionMotion, direction: TransitionDirection?
  public var color: [Double]?
  /// A head-edge or tail-edge transition lives inside one clip: only its free edge is grabbable.
  public var edgeOnly: Bool { outgoing == nil || incoming == nil }
  /// The free edge of an edge transition: trailing for a head edge, leading for a tail edge.
  public var freeEdgeLeading: Bool { incoming == nil }
  public static let bandFraction: CGFloat = 0.4
}
/// AF-02: the small square handle at each top corner of an audio clip's waveform band.
public struct TimelineFadeHandle: Sendable, Equatable {
  public var id: UUID, head: Bool
  public var center: CGPoint
  public var hit: CGRect
  /// Fade extent inside the clip, in points (0 = no fade).
  public var extent: CGFloat
  public var hasFade: Bool
  /// D2: this edge carries a transition, so the handle is hidden (tooltip explains).
  public var suspended: Bool
  public static let size: CGFloat = 8, hitSize: CGFloat = 14
  public static let suspendedMessage = "This edge has a transition; set the crossfade in the transition."
}
/// AF-04: a volume keyframe's diamond on the volume line. `time` is timeline time, `content` the stored key time.
public struct TimelineVolumeKey: Sendable, Equatable {
  public var id: UUID, index: Int
  public var center: CGPoint, hit: CGRect
  public var time: Time, content: Time
  public var value: Double, interp: KeyInterp
  public static let size: CGFloat = 8, hitSize: CGFloat = 12
}
public extension TimelineClipRect {
  /// The keys that sit inside the clip's visible range, with their on-screen places (empty without keys, audio or room).
  func volumeKeyMarkers(zoom: CGFloat, rate: FrameRate) -> [TimelineVolumeKey] {
    guard let keys = volumeKeys, !keys.isEmpty, !audioTracks.isEmpty, rect.width >= 24, zoom > 0 else { return [] }
    let band = appearance.regions(rect).waveform
    guard band.height > 0 else { return [] }
    let geometry = VolumeGeometry(band: band, waveformScale: appearance.waveformScale)
    let fps = Double(rate.numerator) / Double(rate.denominator)
    var result: [TimelineVolumeKey] = []
    for (index, key) in keys.enumerated() {
      guard let content = try? key.time - sourceIn, let offset = RetimeMap.local(retime, ofContent: content), offset >= .zero, offset < duration,
        let at = try? start + offset else { continue }
      let seconds = Double(offset.value) / Double(offset.timescale)
      let x = rect.minX + CGFloat(seconds * fps) * zoom
      let y = min(geometry.lineY(key.value), band.maxY - 1)
      let half = TimelineVolumeKey.hitSize / 2
      result.append(TimelineVolumeKey(
        id: id, index: index, center: CGPoint(x: x, y: y),
        hit: CGRect(x: x - half, y: y - half, width: TimelineVolumeKey.hitSize, height: TimelineVolumeKey.hitSize),
        time: at, content: key.time, value: key.value, interp: key.interp))
    }
    return result
  }
  /// Both handles of an audio clip (nil when the clip shows no waveform band or is too narrow).
  func fadeHandles() -> [TimelineFadeHandle] {
    guard !audioTracks.isEmpty, rect.width >= 40 else { return [] }
    let band = appearance.regions(rect).waveform
    guard band.height > 0 else { return [] }
    func extent(_ fade: Fade?) -> CGFloat {
      guard let fade, let visible = try? fade.length - fade.hidden, visible > .zero else { return 0 }
      return rect.width * CGFloat(min(1, max(0, FadeMath.ratio(visible, over: duration))))
    }
    var result: [TimelineFadeHandle] = []
    for head in [true, false] {
      let fade = head ? audioFades?.fadeIn : audioFades?.fadeOut
      let e = extent(fade)
      let cx = head ? min(rect.maxX - 5, max(rect.minX + 5, rect.minX + e)) : max(rect.minX + 5, min(rect.maxX - 5, rect.maxX - e))
      let cy = band.minY + 6
      let half = TimelineFadeHandle.hitSize / 2
      result.append(TimelineFadeHandle(
        id: id, head: head, center: CGPoint(x: cx, y: cy),
        hit: CGRect(x: cx - half, y: cy - half, width: TimelineFadeHandle.hitSize, height: TimelineFadeHandle.hitSize),
        extent: e, hasFade: fade != nil, suspended: suspendedEdges.contains(head ? .head : .tail)))
    }
    return result
  }
}
public struct TimelineStem: Sendable {
  public var id: UUID
  public var from: CGPoint, to: CGPoint
}
public struct TimelineEditPoint: Sendable {
  public var left: UUID, right: UUID
  public var time: Time
  public var rect: CGRect
  public var isThroughEdit = false
}
public enum TimelineHit: Equatable, Sendable {
  case empty
  case item(UUID)
  case volumeLine(UUID)
  case leftEdge(UUID)
  case rightEdge(UUID)
  case editPoint(UUID, UUID)
  case transition(UUID)
  case transitionEdge(UUID, leading: Bool)
  case fadeHandle(UUID, audio: Bool, head: Bool)
  case volumeKey(UUID, index: Int)
}
public enum TimelineAccess {
  public static func sequence(_ project: Project, path: [UUID]) throws -> Sequence {
    var current = project.root
    for id in path {
      guard
        let item = (current.items + current.items.flatMap { $0.connected.map(\.item) }).first(
          where: { $0.id == id })
      else {
        throw EditError.invalid("Sequence path is no longer live")
      }
      switch item.content {
      case .compound(let s), .storyline(let s): current = s
      default: throw EditError.invalid("Item is not an editable sequence")
      }
    }
    return current
  }
  public static func item(_ id: UUID, in sequence: Sequence) -> TimelineItem? {
    (sequence.items + sequence.items.flatMap { $0.connected.map(\.item) }).first { $0.id == id }
  }
  public static func frames(_ time: Time, rate: FrameRate) -> Int64 {
    Int64(
      Int128(time.value) * Int128(rate.numerator)
        / (Int128(time.timescale) * Int128(rate.denominator)))
  }
  public static func extent(_ seq: Sequence) throws -> Time {
    var end = try seq.duration
    var start = Time.zero
    for item in seq.items {
      for c in item.connected { end = max(end, try start + c.anchor + c.item.duration) }
      start = try start + item.duration
    }
    return end
  }
}
public struct TimelineLayout: Sendable {
  public var clips: [TimelineClipRect], stems: [TimelineStem], edits: [TimelineEditPoint]
  /// WO-06: transition bands of the open sequence, in time order (empty for a project without transitions).
  public var transitions: [TimelineTransitionRect] = []
  public var band: CGRect, contentSize: CGSize
  public var rate: FrameRate, zoom: CGFloat, scroll: CGPoint
  public var clipHeight: CGFloat = 64, lanePitch: CGFloat = 78
  public var laneCenters: [Int: CGFloat] = [:]
  public static let inset: CGFloat = 24, ruler: CGFloat = 30, lanePitch: CGFloat = 78,
    clipHeight: CGFloat = 64
  public func x(_ time: Time) -> CGFloat {
    Self.inset + CGFloat(TimelineAccess.frames(time, rate: rate)) * zoom - scroll.x
  }
  public func time(at x: CGFloat) throws -> Time {
    let frame = max(0, ((x + scroll.x - Self.inset) / zoom).rounded())
    guard frame.isFinite, frame < CGFloat(Int64.max) else {
      throw EditError.invalid("Timeline coordinate overflow")
    }
    return try rate.time(Int64(frame))
  }
  public func lane(at y: CGFloat) -> Int {
    guard let top = laneCenters.values.min(), let bottom = laneCenters.values.max() else {
      return 0
    }
    if y < top - clipHeight / 2 { return max(1, (laneCenters.keys.max() ?? 0) + 1) }
    if y > bottom + clipHeight / 2 { return min(-1, (laneCenters.keys.min() ?? 0) - 1) }
    return laneCenters.min { abs($0.value - y) < abs($1.value - y) }?.key ?? 0
  }

  /// Delete's narrow dotted-seam target is independent of the tool's trim/roll hit.
  public func throughSeam(at point: CGPoint) -> UUID? {
    edits.filter {
      $0.isThroughEdit && abs(point.x - $0.rect.midX) <= 4
        && point.y >= $0.rect.minY && point.y <= $0.rect.maxY
    }.min {
      let a = abs(point.x - $0.rect.midX), b = abs(point.x - $1.rect.midX)
      return a == b ? $0.time > $1.time : a < b
    }?.left
  }

  /// 9.2 priority: transition edge > transition band > fade handle > volume key (Night B) > volume line > clip edges > item.
  /// The edit-point roll zone (lower 60 % of the row) keeps working because a band covers only the top 40 %.
  public func hit(_ point: CGPoint, edges: Bool = true, tool: TimelineTool = .trim) -> TimelineHit {
    if tool != .blade, let t = transitions.last(where: { $0.rect.insetBy(dx: -3, dy: 0).contains(point) }) {
      guard edges else { return .transition(t.id) }
      let zone = min(6, t.rect.width / 3)
      let leading = point.x - t.rect.minX <= zone, trailing = t.rect.maxX - point.x <= zone
      if t.edgeOnly {
        if t.freeEdgeLeading ? leading : trailing { return .transitionEdge(t.id, leading: t.freeEdgeLeading) }
      } else if leading || trailing {
        return .transitionEdge(t.id, leading: leading && (!trailing || point.x - t.rect.minX <= t.rect.maxX - point.x))
      }
      return .transition(t.id)
    }
    if edges, tool != .blade {
      var best: (TimelineFadeHandle, CGFloat)?
      for clip in clips.reversed() where clip.rect.insetBy(dx: -8, dy: -8).contains(point) {
        for handle in clip.fadeHandles() where !handle.suspended && handle.hit.contains(point) {
          let d = hypot(point.x - handle.center.x, point.y - handle.center.y)
          if best == nil || d < best!.1 { best = (handle, d) }
        }
        if let best { return .fadeHandle(best.0.id, audio: true, head: best.0.head) }
      }
    }
    if edges, tool != .blade {
      var best: (TimelineVolumeKey, CGFloat)?
      for clip in clips.reversed() where clip.volumeKeys != nil && clip.rect.insetBy(dx: -8, dy: -8).contains(point) {
        for marker in clip.volumeKeyMarkers(zoom: zoom, rate: rate) where marker.hit.contains(point) {
          let d = hypot(point.x - marker.center.x, point.y - marker.center.y)
          if best == nil || d < best!.1 { best = (marker, d) }
        }
        if let best { return .volumeKey(best.0.id, index: best.0.index) }
      }
    }
    if edges, tool == .trim,
      let edit = edits.filter({
        abs(point.x - $0.rect.midX) <= 4 && point.y >= $0.rect.minY && point.y <= $0.rect.maxY
      }).min(by: {
        let a = abs(point.x - $0.rect.midX)
        let b = abs(point.x - $1.rect.midX)
        return a == b ? $0.time > $1.time : a < b
      })
    {
      return .editPoint(edit.left, edit.right)
    }
    for clip in clips.reversed() where clip.rect.contains(point) {
      if edges, clip.rect.width >= 24 {
        let zone = clip.rect.width <= 36 ? clip.rect.width / 3 : 12
        if point.x - clip.rect.minX < zone { return .leftEdge(clip.id) }
        if clip.rect.maxX - point.x < zone { return .rightEdge(clip.id) }
      }
      if edges, tool != .blade, clip.rect.width >= 24, !clip.audioTracks.isEmpty {
        let band = clip.appearance.regions(clip.rect).waveform
        let geometry = VolumeGeometry(band: band, waveformScale: clip.appearance.waveformScale)
        var line = geometry.lineY(clip.volumeDB)
        // AF-04: a keyed clip's line IS the keyed curve (the same MotionEval the sound uses).
        if let keys = clip.volumeKeys, !keys.isEmpty,
          let tau = VolumeGeometry.contentTime(sourceIn: clip.sourceIn, retime: clip.retime, localX: point.x - clip.rect.minX, zoom: zoom, rate: rate) {
          line = geometry.lineY(MotionEval.value(keys, at: tau))
        }
        if band.height > 0 && abs(point.y - line) <= geometry.hitTolerance { return .volumeLine(clip.id) }
      }
      return .item(clip.id)
    }
    return .empty
  }
  public func marquee(_ rect: CGRect) -> Set<UUID> {
    Set(clips.filter { $0.rect.intersects(rect) }.map(\.id))
  }
  public func snapped(
    _ time: Time, playhead: Time, excluding: Set<UUID> = [], distance: CGFloat = 7
  ) throws -> Time {
    var points = [playhead]
    for clip in clips where !excluding.contains(clip.id) {
      points.append(clip.start)
      points.append(try clip.start + clip.duration)
    }
    guard let nearest = points.min(by: { abs(x($0) - x(time)) < abs(x($1) - x(time)) }),
      abs(x(nearest) - x(time)) <= distance
    else { return time }
    return nearest
  }
  /// Coordinates are viewport coordinates. AppKit drawing and headless checks call this same function.
  public static func make(
    _ project: Project, path: [UUID]? = nil, zoom: CGFloat, scroll: CGPoint = .zero, size: CGSize,
    fitted: Bool = false, expandedReserve: Bool = true
  ) throws -> TimelineLayout {
    guard zoom.isFinite, zoom > 0, size.width.isFinite, size.height.isFinite else {
      throw EditError.invalid("Invalid timeline geometry")
    }
    let clipHeight = CGFloat(project.clipAppearance.height)
    let lanePitch = project.clipAppearance.pitch
    let seq = try TimelineAccess.sequence(project, path: path ?? project.timelineHistory)
    let lanes = Set(seq.items.flatMap(\.connected).map(\.lane))
    let positive = lanes.filter { $0 > 0 }.sorted()
    let negative = lanes.filter { $0 < 0 }.sorted(by: >)
    let dropMargin: CGFloat = 24
    let reserve: CGFloat = expandedReserve ? lanePitch : 12
    let storyY = dropMargin + CGFloat(positive.count) * lanePitch + reserve - scroll.y
    var centers: [Int: CGFloat] = [0: storyY + clipHeight / 2]
    for (n, lane) in positive.enumerated() {
      centers[lane] = storyY - CGFloat(n + 1) * lanePitch + clipHeight / 2
    }
    for (n, lane) in negative.enumerated() {
      centers[lane] = storyY + CGFloat(n + 1) * lanePitch + clipHeight / 2
    }
    let extent = try TimelineAccess.extent(seq)
    let content = CGSize(
      width: max(
        size.width,
        inset * 2 + CGFloat(TimelineAccess.frames(extent, rate: project.settings.frameRate)) * zoom
          + (fitted ? 0 : 200)),
      height: max(
        size.height,
        dropMargin * 2 + CGFloat(lanes.filter { $0 != 0 }.count + 1) * lanePitch + reserve + clipHeight))
    var result = TimelineLayout(
      clips: [], stems: [], edits: [],
      band: CGRect(x: -scroll.x, y: storyY - 5, width: content.width, height: clipHeight + 10),
      contentSize: content, rate: project.settings.frameRate, zoom: zoom, scroll: scroll,
      clipHeight: clipHeight, lanePitch: lanePitch, laneCenters: centers)
    let assets = Dictionary(uniqueKeysWithValues: project.assets.map { ($0.id, $0) })
    // D2: the edges a transition governs, found once for the whole sequence.
    var suspended: [UUID: FadeEdgeSet] = [:]
    for t in seq.transitions {
      if let id = t.incoming { suspended[id, default: []].insert(.head) }
      if let id = t.outgoing { suspended[id, default: []].insert(.tail) }
    }
    func geometry(_ item: TimelineItem, at start: Time, lane: Int, parent: UUID?)
      -> TimelineClipRect
    {
      var kind: TimelineKind = .gap
      var asset: Asset?
      var source = Time.zero
      var role: AudioRole?
      var volume = 0.0
      var audio: [Int] = []
      var titleName: String?
      var keys: [Keyframe]?
      switch item.content {
      case .asset(let c):
        kind = .asset
        keys = c.volumeKeys
        asset = assets[c.assetID]
        source = c.sourceIn
        role = c.effectiveRole(in: project)
        volume = c.volumeDB
        audio = c.components == .videoOnly ? [] : c.enabledAudioTracks
      case .compound, .storyline:
        if case .compound = item.content { kind = .compound } else { kind = .storyline }
        let targets = AudioVolume.targets(in: Sequence(items: [item]), selection: [item.id])
        volume = targets.first?.1 ?? 0
        audio = targets.isEmpty ? [] : [1]
      case .title(let content):
        kind = .title
        if let first = content.lines.first { titleName = first.text }
      case .gap: break
      }
      var appearance = project.clipAppearance
      if asset?.kind == .audioOnly && appearance.mode != .labels { appearance.mode = .waveforms }
      // B11: the compound's own storyline clips that show inside its window [sequenceIn, sequenceIn + duration).
      var inner: [TimelineClipRect] = []
      if case .compound(let innerSeq) = item.content, item.retime == nil, let windowEnd = try? item.sequenceIn + item.duration {
        var at = Time.zero
        for child in innerSeq.items {
          guard let childEnd = try? at + child.duration else { break }
          if case .asset = child.content, item.sequenceIn < childEnd, at < windowEnd, let outer = try? start + at - item.sequenceIn {
            inner.append(geometry(child, at: outer, lane: lane, parent: item.id))
          }
          at = childEnd
        }
      }
      var rect = TimelineClipRect(
        id: item.id, parentID: parent,
        rect: CGRect(
          x: result.x(start), y: (centers[lane] ?? (storyY + clipHeight / 2)) - clipHeight / 2,
          width: max(1, CGFloat(TimelineAccess.frames(item.duration, rate: result.rate)) * zoom),
          height: clipHeight),
        start: start, duration: item.duration, lane: lane, name: titleName ?? item.name, kind: kind,
        assetID: asset?.id, sourceIn: source, retime: item.retime, role: role,
        offline: asset?.status != nil && asset?.status != .online, enabled: item.enabled,
        volumeDB: volume, audioTracks: audio,
        sourceAspect: asset.map { CGFloat(max(1, $0.width)) / CGFloat(max(1, $0.height)) } ?? 16
          / 9,
        sourceRate: asset?.frameRate ?? project.settings.frameRate,
        appearance: appearance, audioFades: item.audioFades,
        suspendedEdges: suspended[item.id] ?? [], volumeKeys: keys)
      rect.inner = inner
      return rect
    }
    var start = Time.zero
    var starts: [UUID: (Int, Time)] = [:]
    var connections: [TimelineClipRect] = []
    for (i, item) in seq.items.enumerated() {
      let body = geometry(item, at: start, lane: 0, parent: nil)
      result.clips.append(body)
      if i > 0 {
        result.edits.append(
          TimelineEditPoint(
            left: seq.items[i - 1].id, right: item.id, time: start,
            rect: CGRect(x: result.x(start) - 5, y: storyY - 4, width: 10, height: clipHeight + 8),
            isThroughEdit: ThroughEdit.isThroughEdit(in: seq, at: i - 1)))
      }
      for c in item.connected {
        let child = geometry(c.item, at: try start + c.anchor, lane: c.lane, parent: item.id)
        connections.append(child)
        result.stems.append(
          TimelineStem(
            id: c.id, from: CGPoint(x: child.rect.minX + 2, y: body.rect.midY),
            to: CGPoint(x: child.rect.minX + 2, y: c.lane > 0 ? child.rect.maxY : child.rect.minY)))
      }
      starts[item.id] = (i, start)
      start = try start + item.duration
    }
    result.clips.append(contentsOf: connections)
    // Transition bands, from the starts found above (same arithmetic as TransitionGeometry.span; KT-C1 pins them equal).
    let bandHeight = clipHeight * TimelineTransitionRect.bandFraction
    let rate = project.settings.frameRate
    for t in seq.transitions {
      let a = t.outgoing.flatMap { starts[$0] }, b = t.incoming.flatMap { starts[$0] }
      guard a != nil || b != nil, (t.outgoing == nil || a != nil), (t.incoming == nil || b != nil) else { continue }
      if let a, let b, b.0 != a.0 + 1 { continue }
      let n = TransitionGeometry.frames(t.duration, rate: rate)
      let span: (Time, Time, Time)?
      if a != nil, let b {
        let edit = b.1
        if let before = try? rate.time((n + 1) / 2), let after = try? rate.time(n / 2),
          let lo = try? edit - before, let hi = try? edit + after { span = (lo, hi, edit) } else { span = nil }
      } else if let b {
        if let hi = try? b.1 + t.duration { span = (b.1, hi, b.1) } else { span = nil }
      } else if let a, let end = try? a.1 + seq.items[a.0].duration, let lo = try? end - t.duration {
        span = (lo, end, end)
      } else { span = nil }
      guard let span else { continue }
      let x0 = result.x(span.0), x1 = result.x(span.1)
      result.transitions.append(TimelineTransitionRect(
        id: t.id, outgoing: t.outgoing, incoming: t.incoming,
        rect: CGRect(x: x0, y: storyY, width: max(1, x1 - x0), height: bandHeight),
        start: span.0, edit: span.2, duration: t.duration, kind: t.kind, motion: t.motion,
        direction: t.direction, color: t.color))
    }
    result.transitions.sort { $0.start < $1.start }
    return result
  }
}
