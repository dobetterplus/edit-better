import Foundation

public struct TrimFeedback: Sendable {
  public let operation: EditOperation, target: Time, delta: Time, limited: Bool
  public let outgoing: Time, incoming: Time?, names: [String]
  public var graphicItem: UUID? = nil
  public var graphicLength: Double? = nil
  public var graphicStartEdge: Bool = false
  public var graphicStatus: String? = nil
  public var graphicRefusal: String? = nil
  public func readout(rate: FrameRate) -> String {
    let magnitude = (try? max(delta, .zero - delta)) ?? .zero
    return Timecode.format(target, rate: rate) + "  " + (delta < .zero ? "−" : "+")
      + Timecode.format(magnitude, rate: rate)
  }
  public static func keyboard(project: Project, operation: EditOperation, library: URL? = LibraryLocator.shared.location) throws -> TrimFeedback? {
    let layout = try TimelineLayout.make(project, zoom: 1, size: .zero)
    let id: UUID
    let hit: TimelineHit
    let target: Time
    switch operation {
    case .trimStart(let key, let delta):
      id = key
      hit = .leftEdge(key)
      guard let c = layout.clips.first(where: { $0.id == key }) else { return nil }
      target = try c.start + delta
    case .trimEnd(let key, let delta):
      id = key
      hit = .rightEdge(key)
      guard let c = layout.clips.first(where: { $0.id == key }) else { return nil }
      target = try c.start + c.duration + delta
    case .trimStartToPlayhead(let key, let time):
      id = key
      hit = .leftEdge(key)
      target = time
    case .trimEndToPlayhead(let key, let time):
      id = key
      hit = .rightEdge(key)
      target = time
    case .roll(let key, let delta):
      id = key
      guard let e = layout.edits.first(where: { $0.left == key }) else { return nil }
      hit = .editPoint(e.left, e.right)
      target = try e.time + delta
    default: return nil
    }
    return try make(project: project, id: id, hit: hit, target: target, library: library)
  }
  public static func make(project: Project, id: UUID, hit: TimelineHit, target: Time, library: URL? = LibraryLocator.shared.location) throws
    -> TrimFeedback
  {
    let seq = try Editor.current(project)
    let layout = try TimelineLayout.make(project, zoom: 1, size: .zero)
    let rate = project.settings.frameRate
    let frame = try rate.frame
    guard let rect = layout.clips.first(where: { $0.id == id }),
      let item = TimelineAccess.item(id, in: seq)
    else { throw EditError.invalid("Trim item missing") }
    let left = {
      if case .leftEdge = hit { return true }
      return false
    }()
    let edge = try left ? rect.start : rect.start + rect.duration
    // BuildMarks route FIRST: no library, knob bounds, cut-piece gate, jobs or media-end clamp.
    let isRoll: Bool = { if case .editPoint = hit { return true }; return false }()
    if !isRoll,
      let marked = try MotionGraphics.markedRetime(item: id,
        to: left ? rect.start + item.duration - target : target - rect.start, project: project, startEdge: left)
    {
      let requested = try left ? rect.start + item.duration - target : target - rect.start
      let duration = marked.duration
      let at = try left && rect.lane != 0 ? rect.start + item.duration - duration : rect.start + duration
      let change = try duration - item.duration
      return TrimFeedback(operation: marked.operation, target: at, delta: try left ? .zero - change : change,
        limited: duration != requested, outgoing: try left ? rect.start : rect.start + item.duration - frame,
        incoming: nil, names: [item.name], graphicItem: id, graphicLength: duration.cmTime.seconds,
        graphicStartEdge: left)
    }
    var graphicStatus: String?
    if case .asset(let content) = item.content,
      project.assets.first(where: { $0.id == content.assetID })?.generated != nil,
      { if case .editPoint = hit { return false }; return true }()
    {
      let requested = try left ? rect.start + item.duration - target : target - rect.start
      if let library, let length = try MotionGraphics.retime(item: id, to: requested.cmTime.seconds, project: project, library: library) {
        let fps = Double(rate.numerator) / Double(rate.denominator)
        let lo = try rate.time(max(1, Int64(ceil(length.lower * fps - 1e-9))))
        var hi = try rate.time(Int64(floor(length.upper * fps + 1e-9)))
        if left, rect.lane != 0 { hi = min(hi, try rect.start + item.duration) }
        guard hi >= lo else { throw EditError.invalid("No project frame fits this graphic's length limits") }
        let duration = requested == item.duration ? item.duration : min(hi, max(lo, try rate.floor(requested)))
        let at = try left && rect.lane != 0 ? rect.start + item.duration - duration : rect.start + duration
        let change = try duration - item.duration
        return TrimFeedback(operation: .batch([]), target: at, delta: try left ? .zero - change : change,
          limited: duration != requested, outgoing: try left ? rect.start : rect.start + item.duration - frame,
          incoming: nil, names: [item.name], graphicItem: id, graphicLength: requested.cmTime.seconds,
          graphicStartEdge: left, graphicStatus: nil, graphicRefusal: requested == item.duration ? nil : length.refusal)
      }
      graphicStatus = content.sourceIn != .zero ? MotionGraphics.cutPieceTrimStatus
        : "This graphic trims like a clip. Ask Claude to make it longer."
    }
    var delta = try rate.floor(target) - edge
    var minimum = try frame - item.duration
    var maximum = try item.duration - frame
    func handles(_ item: TimelineItem) throws -> (Time, Time) {
      if case .asset(let c) = item.content,
        let asset = project.assets.first(where: { $0.id == c.assetID }), asset.kind != .stillImage
      {
        if let map = c.retime { return try map.edgeHandles(sourceIn: c.sourceIn, assetDuration: asset.duration) }
      return (c.sourceIn, try max(.zero, rate.floor(asset.duration) - c.sourceIn - RetimeMap.content(nil, atLocal: item.duration)))
      }
      if case .compound(let s) = item.content {
        return (item.sequenceIn, try max(.zero, s.duration - item.sequenceIn - item.duration))
      }
      return (try rate.time(Int64.max / 100000), try rate.time(Int64.max / 100000))
    }
    let available = try handles(item)
    var incoming: Time?
    var names = [item.name]
    if case .editPoint(let a, let b) = hit {
      guard let right = TimelineAccess.item(b, in: seq), a == id else {
        throw EditError.invalid("Roll pair missing")
      }
      let rhs = try handles(right)
      minimum = max(try frame - item.duration, try .zero - rhs.0)
      maximum = min(available.1, try right.duration - frame)
      incoming = try edge + delta
      names.append(right.name)
    } else if left {
      minimum = try .zero - available.0
    } else {
      maximum = available.1
    }
    if graphicStatus != nil {
      if left { minimum = max(.zero, minimum) } else { maximum = min(.zero, maximum) }
    }
    let clamped = min(max(delta, minimum), maximum)
    let at = try edge + clamped
    if !left, incoming == nil, let index = seq.items.firstIndex(where: { $0.id == id }),
      index + 1 < seq.items.count
    {
      incoming = at
      names.append(seq.items[index + 1].name)
    }
    let operation: EditOperation
    if graphicStatus != nil, clamped == .zero { operation = .batch([]) }
    else { operation = try TimelineDrag.operation(
      project: project, id: id, hit: hit, at: at, lane: rect.lane, tool: .trim) }
    var trial = try Editor(project)
    try trial.apply(operation)
    return TrimFeedback(
      operation: operation, target: at, delta: clamped,
      limited: clamped != delta || (left && clamped == minimum) || (!left && clamped == maximum),
      outgoing: try left ? rect.start : max(.zero, at - frame),
      incoming: incoming == nil ? nil : at, names: names, graphicStatus: graphicStatus)
  }
}
