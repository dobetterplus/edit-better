import Foundation

/// Remove from Project (Chris 12/12): the Media list's right-click item and Delete key.
/// Takes one media item out of the project's list. The file on disk is never touched, and one Undo brings it all back.
public enum MediaRemoval {
  public struct Plan: Equatable, Sendable {
    public let asset: UUID
    /// Clips in the open timeline that play this media: storyline clips and clips connected to them.
    public let clips: Set<UUID>
    /// Uses the open timeline's Delete can't reach (inside a compound clip or a connected storyline, or another timeline level).
    public let elsewhere: Int
    /// One undo step: delete the clips that play it (the same ripple as the Delete key), then drop it from the list.
    public var operation: EditOperation {
      .named("Remove from Project", clips.isEmpty ? .removeAssets([asset]) : .batch([.delete(clips), .removeAssets([asset])]))
    }
  }
  public static func plan(_ asset: UUID, in project: Project) throws -> Plan {
    guard project.assets.contains(where: { $0.id == asset }) else { throw EditError.invalid("Media to remove is not in this project") }
    func plays(_ item: TimelineItem) -> Bool {
      if case .asset(let clip) = item.content { return clip.assetID == asset }
      return false
    }
    var clips = Set<UUID>()
    for item in try Editor.current(project).items {
      if plays(item) { clips.insert(item.id) }
      for connected in item.connected where plays(connected.item) { clips.insert(connected.id) }
    }
    return Plan(asset: asset, clips: clips, elsewhere: max(0, MotionGraphics.generatedReferenceCount(asset, in: project) - clips.count))
  }
}
