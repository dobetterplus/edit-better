import Foundation
import CoreGraphics

public enum FaceTargeting {
  public typealias Resolve = @MainActor (TimelineItem,Time,CGPoint?,Project) async throws -> FaceTarget
  @MainActor public static func resolve(item: TimelineItem,time: Time,point: CGPoint?,project: Project) async throws -> FaceTarget {
    guard let key=FacePrerequisites.frameKey(item:item,project:project),case .asset(let clip)=item.content,
      let asset=project.assets.first(where:{$0.id == clip.assetID}) else { throw ColorCommandError("not_video","That clip has no picture to read") }
    let covered=(FaceStoreRegistry.current as? FaceCacheStore)?.rawFrame(key,at:time)
    let row: FaceAnalyzedFrame
    if let covered,abs(MotionTime.seconds(covered.time)-MotionTime.seconds(time)) <= MotionTime.seconds(covered.duration)/2 { row=covered }
    else {
      row=try await Task.detached(priority:.userInitiated) {
        let analyzer=try await FaceAnalyzer(asset:asset,key:key);return try analyzer.singleFrame(at:time)
      }.value
    }
    lastRead=(.of(asset),row)
    let faces=row.faces.map(\.frame)
    let selected: FaceFrame?
    if let point,!FaceEngineFault.enabled("target-point") {
      let usable=faces.filter { $0.box.count == 4 }
      // One face in frame: any click means that face (lean fix 11/29). Several: the click must land on one (grown box).
      let matches=usable.count == 1 ? usable : usable.filter { FaceRegions.hitBox($0.box)?.contains(point) == true }
      selected=matches.min { hypot($0.box[0]+$0.box[2]/2-point.x,$0.box[1]+$0.box[3]/2-point.y) < hypot($1.box[0]+$1.box[2]/2-point.x,$1.box[1]+$1.box[3]/2-point.y) }
    } else if FaceEngineFault.enabled("target-small") { selected=faces.filter {$0.box.count == 4}.min { $0.box[2]*$0.box[3] < $1.box[2]*$1.box[3] } }
    else { selected=faces.filter {$0.box.count == 4}.max { $0.box[2]*$0.box[3] < $1.box[2]*$1.box[3] } }
    guard let selected else { throw ColorCommandError("no_face_at_time","There is no face at that time. Click a frame where the face is visible.") }
    return .init(media:.of(asset),seeds:[.init(time:row.time,box:selected.box)],picked:point != nil)
  }
  /// The single-frame read the last target resolution used (Whiten Teeth's one-frame look reuses it, TEETH-FCP F1).
  @MainActor public static var lastRead: (media: FaceMediaKey,row: FaceAnalyzedFrame)?
  @MainActor public static func seed(item: TimelineItem,time: Time,point: CGPoint?,project: Project) async throws -> FaceSeed {
    guard let seed=try await resolve(item:item,time:time,point:point,project:project).seeds.first else { throw ColorCommandError("no_face_at_time","There is no face at that time") };return seed
  }
}

extension FaceTargeting {
  @MainActor public static func resolverForCommands() -> Resolve { WorkspaceCommands.faceTargetingForChecks ?? resolve }
}
