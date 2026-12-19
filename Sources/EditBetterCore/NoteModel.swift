import Foundation

public enum NoteAnchorState: String, Codable, Sendable { case ok, trimmed_away, clip_removed }
public struct ViewerNote: Codable, Equatable, Identifiable, Sendable {
  public var id: UUID, sequenceID: UUID, anchorItem: UUID?, anchorContentTime: Time?, anchorAsset: UUID?
  public var time: Time, anchorState: NoteAnchorState, point: [Double], text: String, heard: String, created: Double, done: Bool
  public init(id: UUID = UUID(), sequenceID: UUID, anchorItem: UUID? = nil, anchorContentTime: Time? = nil, anchorAsset: UUID? = nil, time: Time, anchorState: NoteAnchorState = .ok, point: [Double], text: String, heard: String = "", created: Double = Date.timeIntervalSinceReferenceDate, done: Bool = false) {
    self.id = id; self.sequenceID = sequenceID; self.anchorItem = anchorItem; self.anchorContentTime = anchorContentTime; self.anchorAsset = anchorAsset
    self.time = time; self.anchorState = anchorState; self.point = point; self.text = text; self.heard = heard; self.created = created; self.done = done
  }
}
public struct IdentityLineage: Sendable {
  public private(set) var descendants: [UUID: [UUID]] = [:]
  public init() {}
  public mutating func record(_ old: UUID, _ new: UUID) { descendants[old, default: []].append(new) }
  public mutating func merge(_ other: Self) { for (old, ids) in other.descendants { descendants[old, default: []] += ids } }
  public func children(of id: UUID) -> [UUID] {
    var result: [UUID] = [], pending = descendants[id] ?? [], visited: Set<UUID> = [id]
    while let next = pending.popLast() {
      guard visited.insert(next).inserted else { continue }
      result.append(next); pending += descendants[next] ?? []
    }
    return result
  }
}
public enum NoteAnchors {
  private struct Location {
    var start: Time, lower: Time, upper: Time, visibleStart: Time, visibleEnd: Time
    var contentIn: Time, retime: RetimeMap?
    func time(_ tau: Time) throws -> Time {
      let clamped = min(max(tau, lower), upper)
      if clamped == upper { return visibleEnd }
      guard let local = RetimeMap.local(retime, ofContent: try clamped - contentIn) else { return visibleStart }
      return min(max(try start + local, visibleStart), visibleEnd)
    }
  }
  /// Locations are in the chosen sequence timeline. A nested item's visible range is intersected with
  /// every ancestor window, so notes trimmed out by a compound also become trimmed_away.
  private static func sequence(_ id: UUID, in root: Sequence) -> Sequence? {
    if root.id == id { return root }
    func child(_ item: TimelineItem) -> Sequence? {
      switch item.content { case .compound(let s), .storyline(let s): if let found = sequence(id, in: s) { return found }; default: break }
      for c in item.connected { if let found = child(c.item) { return found } }
      return nil
    }
    for item in root.items { if let found = child(item) { return found } }
    return nil
  }
  private static func locations(_ project: Project, sequenceID: UUID? = nil) throws -> [UUID: Location] {
    let scope = sequenceID.flatMap { Self.sequence($0, in: project.root) } ?? project.root
    var result: [UUID: Location] = [:]
    func sequence(_ s: Sequence, origin: Time, visibleStart: Time, visibleEnd: Time) throws {
      var cursor = Time.zero
      for item in s.items {
        let start = try origin + cursor
        try visit(item, start: start, visibleStart: visibleStart, visibleEnd: visibleEnd, sequenceID: s.id)
        cursor = try cursor + item.duration
      }
    }
    func visit(_ item: TimelineItem, start: Time, visibleStart: Time, visibleEnd: Time, sequenceID: UUID) throws {
      let contentIn: Time
      if case .asset(let clip) = item.content { contentIn = clip.sourceIn } else { contentIn = item.sequenceIn }
      let parentEnd = max(visibleStart, visibleEnd)
      let low = min(max(start, visibleStart), parentEnd)
      let high = max(low, min(try start + item.duration, parentEnd))
      result[item.id] = Location(start: start, lower: try contentIn + RetimeMap.content(item.retime, atLocal: max(.zero, low - start)), upper: try contentIn + RetimeMap.content(item.retime, atLocal: max(.zero, high - start)), visibleStart: low, visibleEnd: high, contentIn: contentIn, retime: item.retime)
      switch item.content {
      case .compound(let s), .storyline(let s):
        try sequence(s, origin: start - item.sequenceIn, visibleStart: low, visibleEnd: high)
      default: break
      }
      for c in item.connected { try visit(c.item, start: start + c.anchor, visibleStart: visibleStart, visibleEnd: visibleEnd, sequenceID: sequenceID) }
    }
    try sequence(scope, origin: .zero, visibleStart: .zero, visibleEnd: scope.duration)
    return result
  }
  public static func resolve(_ note: ViewerNote, project: Project) -> Time? {
    guard let id = note.anchorItem, let tau = note.anchorContentTime, let current = try? Editor.current(project), let location = try? locations(project, sequenceID: current.id)[id] else { return nil }
    return try? location.time(tau)
  }
  public static func reconcile(_ next: inout Project, previous: Project, lineage: IdentityLineage) throws {
    var cache: [UUID: [UUID: Location]] = [:]
    for i in next.notes.indices {
      guard let anchor = next.notes[i].anchorItem, let tau = next.notes[i].anchorContentTime else { continue }
      var context = sequence(next.notes[i].sequenceID, in: next.root)?.id ?? next.root.id
      if cache[context] == nil { cache[context] = try locations(next, sequenceID: context) }
      var all = cache[context]!
      func holds(_ location: Location) -> Bool { location.upper > location.lower && tau >= location.lower && tau < location.upper }
      var target = all[anchor]
      if target.map(holds) != true {
        if let child = lineage.children(of: anchor).first(where: { all[$0].map(holds) == true }) {
          next.notes[i].anchorItem = child; target = all[child]
        } else if context != next.root.id {
          // A blade of an enclosing compound can move the descendant to a fresh
          // sequence. Follow ONLY recorded descendants, never a reused asset.
          if cache[next.root.id] == nil { cache[next.root.id] = try locations(next) }
          let root = cache[next.root.id]!
          if let child = lineage.children(of: anchor).first(where: { root[$0].map(holds) == true }) {
            context = next.root.id; all = root
            next.notes[i].anchorItem = child; target = all[child]
          }
        }
      }
      guard let location = target else {
        next.notes[i].anchorItem = nil; next.notes[i].anchorState = .clip_removed
        continue
      }
      next.notes[i].anchorState = holds(location) ? .ok : .trimmed_away
      next.notes[i].sequenceID = context
      next.notes[i].time = try location.time(tau)
    }
  }
}
