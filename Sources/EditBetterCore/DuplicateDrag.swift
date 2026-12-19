import Foundation

public struct DuplicateDragPlan: Sendable {
  public var operation: EditOperation, copies: Set<UUID>
}
public enum DuplicateDrag {
  public static func plan(
    project: Project, clicked: UUID, selection: Set<UUID>, at target: Time, lane: Int
  ) throws -> DuplicateDragPlan {
    let seq = try Editor.current(project)
    let layout = try TimelineLayout.make(project, zoom: 1, size: .zero)
    guard let origin = layout.clips.first(where: { $0.id == clicked }) else {
      throw EditError.invalid("Duplicate origin missing")
    }
    let chosen = selection.contains(clicked) ? selection : [clicked]
    let ordered = layout.clips.filter { chosen.contains($0.id) }.sorted {
      $0.start == $1.start ? $0.lane < $1.lane : $0.start < $1.start
    }
    let rate = project.settings.frameRate
    let target = try rate.floor(max(.zero, target))
    var operations: [EditOperation] = []
    var identityMap: [UUID:UUID] = [:]
    func fresh(_ item: TimelineItem) -> TimelineItem {
      let (copy,map) = IdentityRemap.fresh(item); identityMap.merge(map) { _,new in new }; return copy
    }
    var copies: Set<UUID> = []
    let primaries = ordered.filter {
      $0.parentID == nil || (lane == 0 && !chosen.contains($0.parentID!))
    }
    let insertsPrimary = lane == 0 && !primaries.isEmpty
    let insertStart = try StorylineDrop.boundary(target, in: seq)
    var primaryCopies: [UUID: TimelineItem] = [:]
    for placement in primaries where insertsPrimary {
      guard let item = TimelineAccess.item(placement.id, in: seq) else { continue }
      var copy = fresh(item)
      copy.connected = []
      primaryCopies[item.id] = copy
      copies.insert(copy.id)
    }
    var attached: Set<UUID> = []
    if insertsPrimary {
      for placement in ordered {
        guard let parent = placement.parentID, var parentCopy = primaryCopies[parent],
          let source = seq.items.first(where: { $0.id == parent })?.connected.first(where: {
            $0.id == placement.id
          })
        else { continue }
        let itemCopy = fresh(source.item)
        parentCopy.connected.append(
          ConnectedItem(
            parentID: parentCopy.id, anchor: source.anchor, lane: source.lane, item: itemCopy))
        primaryCopies[parent] = parentCopy
        copies.insert(itemCopy.id)
        attached.insert(source.id)
      }
      var at = insertStart
      for placement in primaries {
        if let copy = primaryCopies[placement.id] {
          operations.append(.insert(copy, at: at))
          at = try at + copy.duration
        }
      }
    }
    for placement in ordered
    where !attached.contains(placement.id) && !(insertsPrimary && placement.parentID == nil) {
      guard let original = TimelineAccess.item(placement.id, in: seq) else { continue }
      var copy = fresh(original)
      copy.connected = []
      copies.insert(copy.id)
      let base = insertsPrimary ? insertStart : target
      let at = try max(.zero, base + placement.start - origin.start)
      let desired = placement.lane + lane - origin.lane
      let actual = desired == 0 ? (lane < 0 ? -1 : 1) : desired
      operations.append(.connect(copy, at: at, lane: actual))
    }
    if insertsPrimary {
      let carried = IdentityRemap.transitions(TransitionRules.internalTransitions(seq.transitions, items: primaries.compactMap { TimelineAccess.item($0.id, in: seq) }), through: identityMap)
      if !carried.isEmpty { operations.append(.addTransitions(carried.map { TransitionPlacement(sequencePath: project.timelineHistory, transition: $0) })) }
    }
    return DuplicateDragPlan(operation: .batch(operations), copies: copies)
  }
}
