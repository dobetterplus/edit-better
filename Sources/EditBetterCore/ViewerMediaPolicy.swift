import Foundation
import CoreVideo

public enum ViewerMediaPolicy {
  public static func decide(moving: Bool, proxyReady: Bool, libraryConnected: Bool, override: String?) -> ViewerMedia {
    guard proxyReady && libraryConnected else { return .original }
    switch override { case "proxy": return .proxy; case "original": return .original; default: return moving ? .proxy : .original }
  }
}
public struct ViewerRenderContext: Sendable {
  public enum Kind: Sendable, Equatable { case timeline, source(assetID: UUID, range: SourceRange?) }
  public let kind: Kind, project: Project, sequencePath: [UUID], time: Time
  public let resources: RenderResources, package: URL?, generation: UInt64
  public init(kind: Kind, project: Project, sequencePath: [UUID], time: Time, resources: RenderResources, package: URL?, generation: UInt64) {
    self.kind=kind; self.project=project; self.sequencePath=sequencePath; self.time=time; self.resources=resources; self.package=package; self.generation=generation
  }
}
public struct DisplayedFrameReceipt: @unchecked Sendable {
  public let media: ViewerMedia, time: Time, contextGeneration: UInt64, motionGeneration: UInt64, floatBuffer: CVPixelBuffer
  public var faceStatus: FaceFrameStatus?
  public init(media: ViewerMedia, time: Time, contextGeneration: UInt64, motionGeneration: UInt64, floatBuffer: CVPixelBuffer, faceStatus: FaceFrameStatus? = nil) {
    self.media=media; self.time=time; self.contextGeneration=contextGeneration; self.motionGeneration=motionGeneration; self.floatBuffer=floatBuffer; self.faceStatus=faceStatus
  }
}
