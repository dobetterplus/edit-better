@preconcurrency import AVFoundation
import CoreImage
import Foundation

public struct KeySourcePosition: Equatable, Sendable {
  public let entryIndex: Int
  public init(entryIndex: Int) { self.entryIndex=entryIndex }
}
public enum KeySourceProbe {
  public static func frame(project: Project, itemID: UUID, at: Time, position: KeySourcePosition) async throws -> KeySourceFrame {
    let source=try await originalInput(project:project,itemID:itemID,at:at)
    return try autoreleasepool {
      let key=try ColorPipeline.keySource(source.item.effects,before:position.entryIndex,profile:source.profile,to:source.image,
        unmanaged:source.unmanaged,resources:source.resources,colorSpace:source.engine.colorSpace,at:at,spatialScale:1,plane:source.plane)
      let linear=try KeyerKernel.linearSource(key)
      let rgb=try readRGBTopLeft(linear,engine:source.engine)
      return KeySourceFrame(width:Int(source.plane.width),height:Int(source.plane.height),rgb:rgb,itemID:itemID,
        assetID:source.asset?.id,assetPath:source.asset?.path,mediaIdentity:source.asset?.identity,inputProfile:source.profile,
        inputProfileOverride:source.asset?.inputProfileOverride,sourceTime:source.sourceTime,space:.linear709,content:source.item.content)
    }
  }
  struct OriginalInput {
    let image: CIImage, item: TimelineItem, asset: Asset?, sourceTime: Time, profile: InputProfile
    let plane: CGSize, unmanaged: Bool, resources: RenderResources, engine: MetalFrameEngine
  }
  /// Existing immutable LUT resolver is used only into a disposable package.
  /// No project/source/Final Cut library is changed to obtain an original tap.
  static func resources(_ project: Project) throws -> RenderResources {
    let temp=FileManager.default.temporaryDirectory.appendingPathComponent("keysource-resources-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:temp,withIntermediateDirectories:true)
    defer { LUTStore.unregisterSourcePackage(temp);try? FileManager.default.removeItem(at:temp) }
    for (_,ref) in RenderResources.references(in:project) where ref.enabled {
      guard try LUTStore.resolveAndInstall(digest:ref.digest,into:temp) else { throw EditError.invalid("Key source LUT missing: \(ref.digest)") }
    }
    let result=RenderResources.capture(project,package:temp)
    guard result.issues.isEmpty else { throw EditError.invalid("Key source resources unavailable") }
    return result
  }
  static func originalInput(project: Project,itemID: UUID,at: Time) async throws -> OriginalInput {
    let sequence=try Editor.current(project)
    guard let item=TimelineAccess.item(itemID,in:sequence),item.hasVideo(in:project) else { throw EditError.invalid("key_source_item_unavailable") }
    let resources=try resources(project),engine=try MetalFrameEngine.shared(),profile=item.effectiveInputProfile(in:project)
    let plane=KeyerEdits.plane(item:item,project:project)
    guard plane.width > 0,plane.height > 0 else { throw RenderError.missingFrame }
    switch item.content {
    case .asset(let clip):
      guard let asset=project.assets.first(where: { $0.id == clip.assetID }) else { throw RenderError.missingFrame }
      if asset.kind == .stillImage {
        return try autoreleasepool {
          guard var image=CIImage(contentsOf:URL(fileURLWithPath:asset.path),options:[.applyOrientationProperty:true]) else { throw RenderError.missingFrame }
          if asset.alpha != nil { image=AlphaDecode.prepare(image,asset:asset) }
          image=try normalized(image,plane:plane)
          return OriginalInput(image:image,item:item,asset:asset,sourceTime:at,profile:profile,plane:plane,unmanaged:false,resources:resources,engine:engine)
        }
      }
      let media=AVURLAsset(url:URL(fileURLWithPath:asset.path))
      guard let track=try await media.loadTracks(withMediaType:.video).first else { throw RenderError.missingFrame }
      let preferred=try await track.load(.preferredTransform),formats=try await track.load(.formatDescriptions)
      guard let format=formats.first else { throw RenderError.missingFrame }
      let metadata=VideoColorMetadata(format)
      let sourceTime: Time
      if let marks=asset.buildMarks { sourceTime=try marks.mediaTime(local:at-clip.sourceIn,clipDuration:item.duration,mediaDuration:asset.duration,rate:asset.frameRate) }
      else { sourceTime=at }
      return try autoreleasepool {
        let reader=try AVAssetReader(asset:media)
        let output=AVAssetReaderTrackOutput(track:track,outputSettings:[kCVPixelBufferPixelFormatTypeKey as String:asset.alpha == nil ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_64RGBAHalf,kCVPixelBufferMetalCompatibilityKey as String:true])
        output.alwaysCopiesSampleData=false;reader.add(output)
        let time=try (asset.frameRate?.floor(sourceTime) ?? sourceTime).cmTime
        reader.timeRange=CMTimeRange(start:time,duration:CMTimeSubtract(try asset.duration.cmTime,time))
        guard reader.startReading() else { throw reader.error ?? RenderError.missingFrame };defer { reader.cancelReading() }
        guard let sample=output.copyNextSampleBuffer(),let buffer=CMSampleBufferGetImageBuffer(sample) else { throw reader.error ?? RenderError.missingFrame }
        var image=profile.isLog ? try VideoColorPolicy.codeImage(buffer,declared:metadata,reconstructChroma:ColorPipeline.active(item.effects)) : VideoColorPolicy.image(buffer,declared:metadata)
        if asset.alpha != nil { image=AlphaDecode.prepare(image,asset:asset) }
        image=image.transformed(by:MetalFrameEngine.coreImageTransform(preferred,size:image.extent.size))
        image=try normalized(image,plane:plane)
        return OriginalInput(image:image,item:item,asset:asset,sourceTime:sourceTime,profile:profile,plane:plane,unmanaged:profile.isLog,resources:resources,engine:engine)
      }
    case .title(let title):
      let image=try autoreleasepool { try TitleRenderer.image(title,canvas:plane,elapsed:MotionTime.seconds(at),remaining:MotionTime.seconds(try item.duration-at),colorSpace:engine.colorSpace) }
      return OriginalInput(image:image,item:item,asset:nil,sourceTime:at,profile:.rec709,plane:plane,unmanaged:false,resources:resources,engine:engine)
    case .compound(let children),.storyline(let children):
      var childProject=project;childProject.root=children;childProject.timelineHistory=[];childProject.timelineForward=[]
      let package=try await CompositionBuilder().build(childProject,media:.original,resources:resources,previewPolicy:.committedOnly)
      let receipt=try await HeadlessFrameRenderer(package).presentationFrame(at:at)
      let image=CIImage(cvPixelBuffer:receipt.buffer)
      return OriginalInput(image:image,item:item,asset:nil,sourceTime:at,profile:.rec709,plane:plane,unmanaged:false,resources:resources,engine:engine)
    default: throw EditError.invalid("key_source_item_unavailable")
    }
  }
  private static func normalized(_ image: CIImage,plane: CGSize) throws -> CIImage {
    guard abs(image.extent.width-plane.width)<1,abs(image.extent.height-plane.height)<1 else { throw EditError.invalid("key_source_original_plane_mismatch") }
    return image.transformed(by:CGAffineTransform(translationX:-image.extent.minX,y:-image.extent.minY)).cropped(to:CGRect(origin:.zero,size:plane))
  }
  /// CI float bitmap readback is top-left; sampling preserves that origin.
  static func readTopLeft(_ image: CIImage,engine: MetalFrameEngine) throws -> [SIMD4<Float>] {
    let width=Int(image.extent.width),height=Int(image.extent.height)
    var data=[SIMD4<Float>](repeating:.zero,count:width*height)
    data.withUnsafeMutableBytes { engine.context.render(image,toBitmap:$0.baseAddress!,rowBytes:width*16,bounds:image.extent,format:.RGBAf,colorSpace:nil) }
    try ColorKernelDiagnostics.shared.waitForChecks()
    guard data.allSatisfy({ p in (0..<4).allSatisfy { p[$0].isFinite } }) else { throw EditError.invalid("key_source_nonfinite") }
    // The independent source-marker check pins this ordering on the host.
    return data
  }
}

extension KeySourceProbe {
  /// The result is the one allowed original RGB frame. Small row blocks keep
  /// a second 6K RGBA readback from doubling the sampling working set.
  static func readRGBTopLeft(_ image: CIImage,engine: MetalFrameEngine) throws -> [Float] {
    let width=Int(image.extent.width),height=Int(image.extent.height)
    var rgb=[Float](repeating:0,count:width*height*3)
    for top in stride(from:0,to:height,by:32) {
      let rows=min(32,height-top),rect=CGRect(x:image.extent.minX,y:image.extent.maxY-Double(top+rows),width:Double(width),height:Double(rows))
      var block=[SIMD4<Float>](repeating:.zero,count:width*rows)
      block.withUnsafeMutableBytes { engine.context.render(image,toBitmap:$0.baseAddress!,rowBytes:width*16,bounds:rect,format:.RGBAf,colorSpace:nil) }
      try ColorKernelDiagnostics.shared.waitForChecks()
      for i in block.indices {
        let p=block[i];guard p.x.isFinite,p.y.isFinite,p.z.isFinite else { throw EditError.invalid("key_source_nonfinite") }
        let offset=(top*width+i)*3;rgb[offset]=p.x;rgb[offset+1]=p.y;rgb[offset+2]=p.z
      }
    }
    return rgb
  }
}
