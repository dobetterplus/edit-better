import Foundation
import CoreImage
import Metal

/// One layer/frame owns its lazy analysis picture and target/parameter rasters.
/// Nothing here is retained by a document, playback package or global cache.
public final class FaceMaskInputs {
  public let context: FaceFrameContext
  private let picture: () throws -> CIImage
  private let autoMask: (() throws -> FinalCutLayers)?
  private var layers: FinalCutLayers?
  private var modelFailed=false
  private var key: CIImage?
  private var rasters=[String:CIImage]()
  init(context: FaceFrameContext,makeKeyPicture: @escaping () throws -> CIImage,makeAutoMask: (() throws -> FinalCutLayers)? = nil) {
    self.context=context;self.picture=makeKeyPicture;self.autoMask=makeAutoMask
  }
  public convenience init(context: FaceFrameContext,keyPicture: CIImage? = nil) {
    self.init(context:context,makeKeyPicture:{
      guard let keyPicture else { throw EditError.invalid("face analysis key picture missing") }
      return keyPicture
    })
  }
  func analysisPicture() throws -> CIImage {
    if let key { return key }
    let built=try picture();key=built;FaceMaskKernel.buildCountsForChecks?(1,0)
    return built
  }
  private func modelLayers(media: FaceMediaKey) -> FinalCutLayers? {
    if let layers {return layers}
    guard let autoMask,!modelFailed else {return nil}
    do {let read=try autoMask();layers=read;return read}
    catch {modelFailed=true;FinalCutAutoMask.failed(media:media);return nil}
  }
  /// Filter unavailable contributors BEFORE Invert/Outside. In particular, a missing
  /// Person model must never turn an empty mask into a full-picture correction.
  func canRender(_ params: FaceMaskParams) -> Bool {
    let lookup=context.lookup(params.target)
    if case .missing(let reason)=lookup,reason == FaceMissingReason.otherMedia.rawValue {return false}
    if params.region.usesAutoMask,modelLayers(media:params.target.media) != nil {
      if !params.region.needsFacePoints {return true}
      guard case .found(let frame)=lookup,frame.faceGate > 0 else {return false}
      if params.region == .skin {return FaceRegions.polygons(.face,frame:frame).first.map {$0.outer.count >= 3} ?? false}
      return !frame.landmarks.leftEye.isEmpty && !frame.landmarks.rightEye.isEmpty
    }
    if params.region.modelOnly {return false}
    if case .found=lookup {return true}
    return false
  }
  func effectiveEntry(_ effect: Effect) -> Effect? {
    guard effect.masks?.masks.contains(where: \.enabled) == true else {return effect}
    let masks=effect.masks!.masks.filter {mask in
      guard mask.enabled else {return false}
      if case .face(let params)=mask.shape {return canRender(params)}
      return true
    }
    guard !masks.isEmpty else {return nil}
    var result=effect;result.masks?.masks=masks;return result
  }
  func raster(_ params: FaceMaskParams,extent: CGRect,spatialScale: Double,state: ColorKernelRenderState) throws -> CIImage {
    let cacheKey=FaceCanonical.digest(params)+"|\(extent)|\(spatialScale)"
    if let image=rasters[cacheKey] { FaceMaskKernel.rasterForChecks?(params,image);return image }
    if params.region.usesAutoMask,let read=modelLayers(media:params.target.media) {
      let frame: FaceFrame?
      if case .found(let f)=context.lookup(params.target) {frame=f} else {frame=nil}
      let image=try FaceMaskKernel.autoMask(params,layers:read,frame:frame,extent:extent,spatialScale:spatialScale,state:state)
      rasters[cacheKey]=image;FaceMaskKernel.buildCountsForChecks?(0,1);FaceMaskKernel.rasterForChecks?(params,image)
      return image
    }
    if params.region.modelOnly {return CIImage(color:CIColor(red:0,green:0,blue:0,alpha:1)).cropped(to:extent)}
    guard case .found(let frame)=context.lookup(params.target) else {
      throw EditError.invalid("face raster requires a covered target")
    }
    let picture=params.colorTest && params.region == .skin ? try analysisPicture() : nil
    let image=try FaceMaskKernel.raster(params,frame:frame,extent:extent,spatialScale:spatialScale,keyPicture:picture,state:state)
    rasters[cacheKey]=image;FaceMaskKernel.buildCountsForChecks?(0,1);FaceMaskKernel.rasterForChecks?(params,image)
    return image
  }
}

public enum FaceMaskKernel {
  // Check-only seams. Production defaults are nil/false; faults are immutable
  // for the process, so release fail-firsts cannot accidentally become normal runs.
  nonisolated(unsafe) public static var injectFailureForChecks=false
  nonisolated(unsafe) public static var buildCountsForChecks: ((Int,Int) -> Void)?
  nonisolated(unsafe) public static var rasterForChecks: ((FaceMaskParams,CIImage) -> Void)?
  nonisolated(unsafe) public static var allocationForChecks: ((Int,Bool) -> Void)?
  nonisolated(unsafe) public static var blurHandoffTraceForChecks: ((Int,Int,CGRect,CGRect) -> Void)?
  nonisolated(unsafe) public static var throttleForChecks: Double=0
  private static let retainFault=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FACE_RETAIN_BUFFERS"] == "1"
  private static let surfaceFault=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FACE_PERFRAME_ALLOC"] == "1"
  private static let faultLock=NSLock()
  nonisolated(unsafe) private static var retained=[Data]()
  static func frameFaults() {
    if retainFault {
      var bytes=Data(count:2*1024*1024)
      bytes.withUnsafeMutableBytes { memset($0.baseAddress!,0x5a,$0.count) }
      faultLock.withLock { retained.append(bytes) }
    }
    if surfaceFault,let device=MTLCreateSystemDefaultDevice() {
      let descriptor=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.rgba32Float,width:8,height:8,mipmapped:false)
      descriptor.storageMode = .shared
      if let texture=device.makeTexture(descriptor:descriptor) {
        let bytes=[Float](repeating:0.25,count:8*8*4)
        bytes.withUnsafeBytes { texture.replace(region:MTLRegionMake2D(0,0,8,8),mipmapLevel:0,withBytes:$0.baseAddress!,bytesPerRow:8*16) }
        allocationForChecks?(texture.allocatedSize,true)
      }
    }
  }
  public static func prepare() throws { try FaceProcessor.prepare() }
  public static func raster(_ params: FaceMaskParams,frame: FaceFrame,extent: CGRect,
    spatialScale: Double = 1,keyPicture: CIImage? = nil) throws -> CIImage {
    try raster(params,frame:frame,extent:extent,spatialScale:spatialScale,keyPicture:keyPicture,state:ColorKernelRenderState())
  }
  static func raster(_ params: FaceMaskParams,frame: FaceFrame,extent: CGRect,
    spatialScale: Double,keyPicture: CIImage?,state: ColorKernelRenderState,
    polygonsOverride: [FacePolygon]? = nil,heightOverride: Double? = nil,
    proofPipeline: MTLComputePipelineState? = nil,linearProfile: Bool = false) throws -> CIImage {
    guard !injectFailureForChecks else { throw EditError.invalid("Face mask kernel unavailable (injected)") }
    guard spatialScale.isFinite,spatialScale > 0,params.shrinkExpand.isFinite,
      params.erode.isFinite,params.erode >= 0,params.blur.isFinite,params.blur >= 0 else {
      throw EditError.invalid("invalid face mask controls")
    }
    let polygons=try polygonsOverride ?? FaceMath.polygons(region:params.region,frame:frame,coordinateScale:1)
    let clear=CIImage(color:CIColor(red:0,green:0,blue:0,alpha:1)).cropped(to:extent)
    let vertices=polygons.flatMap(\.outer)
    guard !vertices.isEmpty,polygons.contains(where:{ $0.gate > 0 && $0.outer.count >= 3 }) else { return clear }
    if params.region == .teeth,polygonsOverride == nil {
      return try teeth(params,frame:frame,polygons:polygons,extent:extent,spatialScale:spatialScale,state:state)
    }
    let feather=max(0.003*(heightOverride ?? FaceRegions.height(frame)),1)+2*params.erode*spatialScale
    let sigma=params.blur*spatialScale,taps=try KeyerMath.gaussianTaps(sigma:sigma)
    let growth=feather/2+abs(params.shrinkExpand*spatialScale)+Double(taps.count/2)+1
    let transform=MaskGeometry.ciTransform(plane:extent.size,origin:extent.origin)
    let box=CGRect(x:vertices.map(\.x).min()!,y:vertices.map(\.y).min()!,
      width:vertices.map(\.x).max()!-vertices.map(\.x).min()!,height:vertices.map(\.y).max()!-vertices.map(\.y).min()!)
      .insetBy(dx:-growth,dy:-growth).applying(transform).integral.intersection(extent)
    guard !box.isEmpty else { return clear }
    var headers=[SIMD4<Float>](repeating:.zero,count:8),segments=[SIMD4<Float>]()
    var contour=0
    for p in polygons {
      for (index,points) in ([p.outer]+p.holes).enumerated() where points.count >= 3 {
        guard contour < headers.count else { throw EditError.invalid("face contour limit") }
        let opened=points.first == points.last ? Array(points.dropLast()) : points
        headers[contour]=SIMD4(Float(8+segments.count),Float(opened.count),index == 0 ? 0 : 1,Float(p.gate))
        for i in opened.indices {
          let a=opened[i],b=opened[(i+1)%opened.count]
          segments.append(SIMD4(Float(a.x),Float(a.y),Float(b.x),Float(b.y)))
        }
        contour += 1
      }
    }
    guard segments.count <= 128 else { throw EditError.invalid("face polygon exceeds 128 segments") }
    var u=FaceProcessor.Uniforms(mode:0)
    u.v[0].y=Float(feather);u.v[0].z=Float(params.shrinkExpand*spatialScale);u.v[0].w=Float(contour);u.v[5].w=linearProfile ? 1 : 0
    let inverse=transform.inverted()
    u.v[6]=SIMD4(Float(inverse.a),Float(inverse.c),Float(inverse.tx),0)
    u.v[7]=SIMD4(Float(inverse.b),Float(inverse.d),Float(inverse.ty),0)
    let packed=headers+segments
    var image=try FaceProcessor.run(inputs:[clear],extent:box,plane:extent,u:u,data:packed.withUnsafeBytes { Data($0) },state:state,proofPipeline:proofPipeline)
    if taps.count > 1 {
      let floats=taps.map(Float.init),data=floats.withUnsafeBytes { Data($0) },radius=taps.count/2
      for axis in 0...1 {
        var blur=FaceProcessor.Uniforms(mode:1);blur.v[0].y=Float(axis);blur.v[0].z=Float(radius)
        image=try FaceProcessor.run(inputs:[image.composited(over:clear).cropped(to:extent)],extent:box,plane:extent,
          u:blur,data:data,radius:radius,axis:axis,bounds:extent,state:state,proofPipeline:proofPipeline)
      }
    }
    if params.colorTest && params.region == .skin {
      guard let keyPicture else { throw EditError.invalid("face analysis key picture missing") }
      var test=FaceProcessor.Uniforms(mode:2)
      test.v[0].y=1
      guard frame.skinLow.count == 3,frame.skinHigh.count == 3 else { return clear }
      test.v[1]=SIMD4(Float(frame.skinLow[0]),Float(frame.skinLow[1]),Float(frame.skinLow[2]),0)
      test.v[2]=SIMD4(Float(frame.skinHigh[0]),Float(frame.skinHigh[1]),Float(frame.skinHigh[2]),0)
      image=try FaceProcessor.run(inputs:[image,keyPicture.composited(over:clear).cropped(to:extent)],extent:box,plane:extent,u:test,state:state,proofPipeline:proofPipeline)
    }
    return image.composited(over:clear).cropped(to:extent)
  }
  private static func teeth(_ params: FaceMaskParams,frame: FaceFrame,polygons: [FacePolygon],extent: CGRect,spatialScale: Double,state: ColorKernelRenderState) throws -> CIImage {
    let clear=CIImage(color:CIColor(red:0,green:0,blue:0,alpha:1)).cropped(to:extent)
    guard let t=frame.teeth,t.gain > 0,let bitmap=t.bitmap,bitmap.bytes.count == bitmap.width*bitmap.height,bitmap.scale > 0 else { return clear }
    let points=polygons.first?.outer ?? [];guard points.count >= 3 else { return clear }
    let transform=MaskGeometry.ciTransform(plane:extent.size,origin:extent.origin),inverse=transform.inverted()
    let taps=try KeyerMath.gaussianTaps(sigma:params.blur*spatialScale),radius=taps.count/2
    let grow=Double(radius)+abs(params.shrinkExpand*spatialScale)+params.erode*spatialScale+2
    let box=CGRect(x:bitmap.x,y:bitmap.y,width:Double(bitmap.width)*bitmap.scale,height:Double(bitmap.height)*(bitmap.yScale ?? bitmap.scale))
      .insetBy(dx:-grow,dy:-grow).applying(transform).integral.intersection(extent)
    guard !box.isEmpty else { return clear }
    var u=FaceProcessor.Uniforms(mode:5)
    u.v[1]=SIMD4(Float(bitmap.width),Float(bitmap.height),Float(bitmap.x),Float(bitmap.y))
    u.v[2]=SIMD4(Float(bitmap.scale),Float(t.gain*frame.faceGate),0,Float(bitmap.yScale ?? bitmap.scale))
    u.v[6]=SIMD4(Float(inverse.a),Float(inverse.c),Float(inverse.tx),0)
    u.v[7]=SIMD4(Float(inverse.b),Float(inverse.d),Float(inverse.ty),0)
    if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_TEETH_GPU_OFFSET"] == "1" {u.v[2].z=0.5}
    let floats=bitmap.bytes.map {Float($0)/255}
    var image=try FaceProcessor.run(inputs:[clear],extent:box,plane:extent,u:u,data:floats.withUnsafeBytes {Data($0)},state:state)
    for (value,maximum) in [(params.shrinkExpand,params.shrinkExpand >= 0),(-params.erode,false)] {
      let r=Int((abs(value)*spatialScale).rounded());guard r > 0 else { continue }
      for axis in 0...1 {
        var morph=FaceProcessor.Uniforms(mode:6);morph.v[0].y=Float(axis);morph.v[0].z=Float(r);morph.v[0].w=maximum ? 1 : 0
        image=try FaceProcessor.run(inputs:[image.composited(over:clear).cropped(to:extent)],extent:box,plane:extent,u:morph,radius:r,axis:axis,bounds:extent,state:state)
      }
    }
    if radius > 0 {
      let floats=taps.map(Float.init),data=floats.withUnsafeBytes {Data($0)}
      for axis in 0...1 {
        var blur=FaceProcessor.Uniforms(mode:1);blur.v[0].y=Float(axis);blur.v[0].z=Float(radius)
        image=try FaceProcessor.run(inputs:[image.composited(over:clear).cropped(to:extent)],extent:box,plane:extent,u:blur,data:data,radius:radius,axis:axis,bounds:extent,state:state)
      }
    }
    if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_TEETH_NOFENCE"] == "1" {return image.composited(over:clear).cropped(to:extent)}
    u.v[0].x=7;u.v[0].w=Float(points.count)
    let segments=points.indices.map { i in let a=points[i],b=points[(i+1)%points.count];return SIMD4<Float>(Float(a.x),Float(a.y),Float(b.x),Float(b.y)) }
    image=try FaceProcessor.run(inputs:[image],extent:box,plane:extent,u:u,data:segments.withUnsafeBytes {Data($0)},state:state)
    return image.composited(over:clear).cropped(to:extent)
  }
  /// Region alpha = the proven teeth soft sampler, followed by the face limit and existing controls.
  public static func autoMask(_ params: FaceMaskParams,layers: FinalCutLayers,frame: FaceFrame?,extent: CGRect,spatialScale: Double=1) throws -> CIImage {
    try autoMask(params,layers:layers,frame:frame,extent:extent,spatialScale:spatialScale,state:ColorKernelRenderState())
  }
  static func autoMask(_ params: FaceMaskParams,layers: FinalCutLayers,frame: FaceFrame?,extent: CGRect,spatialScale: Double,state: ColorKernelRenderState) throws -> CIImage {
    guard params.region.usesAutoMask,spatialScale.isFinite,spatialScale > 0,
      params.shrinkExpand.isFinite,params.erode.isFinite,params.erode >= 0,params.blur.isFinite,params.blur >= 0 else {throw EditError.invalid("invalid Auto Mask controls")}
    let clear=CIImage(color:CIColor(red:0,green:0,blue:0,alpha:1)).cropped(to:extent)
    var image=try layers.bitmap(params.region).map {try finalCutTeeth(FinalCutTeeth.placed($0,size:extent.size),extent:extent,state:state)} ?? clear
    let exportFault=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_FCPL"] == "export" && ProcessInfo.processInfo.environment["EB_FCPL_EXPORT_PHASE"] == "1"
    if params.region == .background && !exportFault {image=try invert(image,state:state)}
    if let points=FaceRegions.modelFence(params.region,frame:frame,plane:extent.size) {
      guard points.count >= 3 else {return clear}
      let inverse=MaskGeometry.ciTransform(plane:extent.size,origin:extent.origin).inverted()
      var u=FaceProcessor.Uniforms(mode:7);u.v[0].w=Float(points.count)
      u.v[6]=SIMD4(Float(inverse.a),Float(inverse.c),Float(inverse.tx),0)
      u.v[7]=SIMD4(Float(inverse.b),Float(inverse.d),Float(inverse.ty),0)
      let segments=points.indices.map {i in let a=points[i],b=points[(i+1)%points.count];return SIMD4<Float>(Float(a.x),Float(a.y),Float(b.x),Float(b.y))}
      image=try FaceProcessor.run(inputs:[image],extent:extent,plane:extent,u:u,data:segments.withUnsafeBytes {Data($0)},state:state)
    }
    for (value,maximum) in [(params.shrinkExpand,params.shrinkExpand >= 0),(-params.erode,false)] {
      let r=Int((abs(value)*spatialScale).rounded());guard r > 0 else {continue}
      for axis in 0...1 {
        var u=FaceProcessor.Uniforms(mode:6);u.v[0].y=Float(axis);u.v[0].z=Float(r);u.v[0].w=maximum ? 1 : 0
        image=try FaceProcessor.run(inputs:[image],extent:extent,plane:extent,u:u,radius:r,axis:axis,bounds:extent,state:state)
      }
    }
    let taps=try KeyerMath.gaussianTaps(sigma:params.blur*spatialScale),radius=taps.count/2
    if radius > 0 {
      let data=taps.map(Float.init).withUnsafeBytes {Data($0)}
      for axis in 0...1 {
        var u=FaceProcessor.Uniforms(mode:1);u.v[0].y=Float(axis);u.v[0].z=Float(radius)
        image=try FaceProcessor.run(inputs:[image],extent:extent,plane:extent,u:u,data:data,radius:radius,axis:axis,bounds:extent,state:state)
      }
    }
    return image
  }
  /// Normal FCP route: the placed soft mask itself (bilinear, the same sampler as the legacy raster), with no
  /// face gate, lip fence, threshold or morphology. `bitmap` is in `extent`'s top-left pixel coordinates.
  static func finalCutTeeth(_ bitmap: TeethBitmap,extent: CGRect,state: ColorKernelRenderState) throws -> CIImage {
    let clear=CIImage(color:CIColor(red:0,green:0,blue:0,alpha:1)).cropped(to:extent)
    guard bitmap.width > 0,bitmap.height > 0,bitmap.bytes.count == bitmap.width*bitmap.height,bitmap.scale > 0 else { return clear }
    let transform=MaskGeometry.ciTransform(plane:extent.size,origin:extent.origin),inverse=transform.inverted()
    let box=CGRect(x:bitmap.x,y:bitmap.y,width:Double(bitmap.width)*bitmap.scale,height:Double(bitmap.height)*(bitmap.yScale ?? bitmap.scale))
      .insetBy(dx:-2,dy:-2).applying(transform).integral.intersection(extent)
    guard !box.isEmpty else { return clear }
    var u=FaceProcessor.Uniforms(mode:5)
    u.v[1]=SIMD4(Float(bitmap.width),Float(bitmap.height),Float(bitmap.x),Float(bitmap.y))
    u.v[2]=SIMD4(Float(bitmap.scale),1,0,Float(bitmap.yScale ?? bitmap.scale))
    u.v[6]=SIMD4(Float(inverse.a),Float(inverse.c),Float(inverse.tx),0)
    u.v[7]=SIMD4(Float(inverse.b),Float(inverse.d),Float(inverse.ty),0)
    // SELFTEST HOOK: WT-GPU fail-first (ebcheck only): half-pixel placement error.
    if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_TEETH_GPU_OFFSET"] == "1" {u.v[2].z=0.5}
    let floats=bitmap.bytes.map {Float($0)/255}
    let image=try FaceProcessor.run(inputs:[clear],extent:box,plane:extent,u:u,data:floats.withUnsafeBytes {Data($0)},state:state)
    return image.composited(over:clear).cropped(to:extent)
  }
  @_spi(Checks) public static func finalCutTeethForChecks(_ bitmap: TeethBitmap,extent: CGRect) throws -> CIImage {
    try finalCutTeeth(bitmap,extent:extent,state:ColorKernelRenderState())
  }
  /// Reuses the production polygon pack/SDF processor, with the heal's linear
  /// protection profile: exactly one through +2s, then a finite feather to zero.
  static func protect(frame: FaceFrame,extent: CGRect,spatialScale: Double,state: ColorKernelRenderState) throws -> CIImage {
    let feather=max(1,0.003*FaceRegions.height(frame))
    let target=FaceTarget(media:.init(fileSize:0,modificationDate:Date(timeIntervalSince1970:0),duration:.zero),seeds:[])
    let params=FaceMaskParams(region:.eyes,target:target,shrinkExpand:2*spatialScale+feather/2,colorTest:false)
    return try raster(params,frame:frame,extent:extent,spatialScale:1,keyPicture:nil,state:state,
      polygonsOverride:FaceMath.protectPolygons(frame),linearProfile:true)
  }
  static func invert(_ mask: CIImage,state: ColorKernelRenderState) throws -> CIImage {
    var u=FaceProcessor.Uniforms(mode:3);u.v[0].y=1
    return try FaceProcessor.run(inputs:[mask],extent:mask.extent,plane:mask.extent,u:u,state:state)
  }
  /// The frozen flicker metric fits already-built polygons and keeps the next
  /// frame's original feather height. Use the SAME GPU pack/blur/run path.
  public static func rasterGeometryForChecks(_ polygons: [FacePolygon],height: Double,frame: FaceFrame,extent: CGRect,
    params: FaceMaskParams? = nil,keyPicture: CIImage? = nil,metalSourceForChecks: String? = nil) throws -> CIImage {
    guard height.isFinite,height > 0,polygons.allSatisfy({ p in
      p.gate.isFinite && ([p.outer]+p.holes).allSatisfy { $0.allSatisfy { $0.x.isFinite && $0.y.isFinite } }
    }) else { throw EditError.invalid("flicker geometry nonfinite") }
    let target=FaceTarget(media:.init(fileSize:0,modificationDate:Date(timeIntervalSince1970:0),duration:.zero),seeds:[])
    let proofPipeline=try metalSourceForChecks.map { try FaceProcessor.makePipeline(source:$0) }
    return try raster(params ?? .init(region:.eyes,target:target,colorTest:false),frame:frame,extent:extent,spatialScale:1,
      keyPicture:keyPicture,state:ColorKernelRenderState(),polygonsOverride:polygons,heightOverride:height,proofPipeline:proofPipeline)
  }
  static func tint(_ image: CIImage,mask: CIImage,green: Bool,state: ColorKernelRenderState) throws -> CIImage {
    var u=FaceProcessor.Uniforms(mode:4);u.v[0].y=green ? 1 : 0
    return try FaceProcessor.run(inputs:[image,mask],extent:image.extent,plane:image.extent,u:u,state:state)
  }
}

/// CI owns the textures and command buffer. The cached compiler result is local
/// to this kernel: a face compile failure must not disable unrelated WO-07 masks.
private final class FaceProcessor: CIImageProcessorKernel {
  struct Uniforms {
    var v=[SIMD4<Float>](repeating:.zero,count:8)
    init(mode: Float) { v[0].x=mode }
  }
  private final class StateHandle: NSData {
    let state: ColorKernelRenderState
    let proofPipeline: MTLComputePipelineState?
    private let backing: NSData
    init(_ state: ColorKernelRenderState,proofPipeline: MTLComputePipelineState? = nil) { self.state=state;self.proofPipeline=proofPipeline;backing=NSData(data:Data(UUID().uuidString.utf8));super.init() }
    override var length: Int { backing.length }
    override var bytes: UnsafeRawPointer { backing.bytes }
    override func copy(with zone: NSZone? = nil) -> Any { self }
    override init(bytes: UnsafeRawPointer?,length: Int) { state=ColorKernelRenderState();proofPipeline=nil;backing=NSData(bytes:bytes,length:length);super.init() }
    required init?(coder: NSCoder) { return nil }
  }
  private static let compilerLock=NSLock()
  nonisolated(unsafe) private static var compiled: Result<MTLComputePipelineState,Error>?
  static func makePipeline(source: String) throws -> MTLComputePipelineState {
    guard let device=MTLCreateSystemDefaultDevice() else { throw RenderError.noMetal }
    let options=MTLCompileOptions();options.fastMathEnabled=false
    guard let function=try device.makeLibrary(source:source,options:options).makeFunction(name:"wo09_face") else {
      throw EditError.invalid("Face mask kernel unavailable")
    }
    return try device.makeComputePipelineState(function:function)
  }
  static func prepare() throws {
    _ = try compilerLock.withLock { () -> Result<MTLComputePipelineState,Error> in
      if let compiled { return compiled }
      let result=Result { try makePipeline(source:metal) }
      compiled=result;return result
    }.get()
  }
  override class var outputFormat: CIFormat { .RGBAf }
  override class func formatForInput(at input: Int32) -> CIFormat { .RGBAf }
  override class var synchronizeInputs: Bool { false }
  override class func roi(forInput input: Int32,arguments: [String:Any]?,outputRect: CGRect) -> CGRect {
    guard input == 0 else { return outputRect }
    let radius=arguments?["radius"] as? Int ?? 0,axis=arguments?["axis"] as? Int ?? 0
    let grown=outputRect.insetBy(dx:axis == 0 ? -CGFloat(radius) : 0,dy:axis == 1 ? -CGFloat(radius) : 0)
    return (arguments?["bounds"] as? NSValue).map { grown.intersection($0.rectValue) } ?? grown
  }
  static func run(inputs: [CIImage],extent: CGRect,plane: CGRect,u: Uniforms,data: Data = Data(),
    radius: Int = 0,axis: Int = 0,bounds: CGRect? = nil,state: ColorKernelRenderState,
    proofPipeline: MTLComputePipelineState? = nil) throws -> CIImage {
    try prepare()
    let data=data.isEmpty ? Data(count:16) : data
    guard data.count <= (u.v[0].x == 5 ? 1024*1024*4 : 64*1024) else { throw EditError.invalid("face buffer exceeds 64 KiB") }
    var arguments: [String:Any]=["uniforms":u.v.withUnsafeBytes { Data($0) },"data":data,
      "radius":radius,"axis":axis,"state":StateHandle(state,proofPipeline:proofPipeline)]
    if let bounds { arguments["bounds"]=NSValue(rect:bounds) }
    return try apply(withExtent:extent,inputs:inputs+[ColorKernelFallback.image(plane:plane).cropped(to:extent)],arguments:arguments)
  }
  override class func process(with inputs: [CIImageProcessorInput]?,arguments: [String:Any]?,output: CIImageProcessorOutput) throws {
    guard let uniforms=arguments?["uniforms"] as? Data,let data=arguments?["data"] as? Data,
      let handle=arguments?["state"] as? StateHandle else { throw EditError.invalid("face kernel arguments missing") }
    let state=handle.state
    do {
      guard !state.failed else { try ColorKernelFallback.copy(inputs?.last,to:output);return }
      guard let a=inputs?.first,let source=a.metalTexture,let destination=output.metalTexture,
        let command=output.metalCommandBuffer else { throw EditError.invalid("face kernel requires CI Metal textures") }
      let b=(inputs?.count ?? 0)>2 ? inputs![1] : a
      guard let second=b.metalTexture,let pipeline=try (handle.proofPipeline ?? compilerLock.withLock({ try compiled!.get() })) as MTLComputePipelineState?,
        let buffer=data.withUnsafeBytes({ command.device.makeBuffer(bytes:$0.baseAddress!,length:$0.count,options:.storageModeShared) }),
        let counter=command.device.makeBuffer(length:16,options:.storageModeShared),
        let encoder=command.makeComputeCommandEncoder() else { throw EditError.invalid("face command storage unavailable") }
      FaceMaskKernel.allocationForChecks?(data.count,false);FaceMaskKernel.allocationForChecks?(16,false)
      memset(counter.contents(),0,16)
      let u=uniforms.withUnsafeBytes { Array($0.bindMemory(to:SIMD4<Float>.self)) }
      if Int(u[0].x) == 1 {
        FaceMaskKernel.blurHandoffTraceForChecks?(arguments?["axis"] as? Int ?? 0,
          arguments?["radius"] as? Int ?? 0,output.region,a.region)
      }
      if FaceMaskKernel.throttleForChecks > 0 { Thread.sleep(forTimeInterval:FaceMaskKernel.throttleForChecks) }
      var region=[SIMD4<Int32>(Int32(output.region.minX-a.region.minX),Int32(a.region.maxY-output.region.maxY),Int32(output.region.minX-b.region.minX),Int32(b.region.maxY-output.region.maxY)),
        SIMD4(Int32(output.region.minX),Int32(output.region.maxY),0,0)]
      encoder.setComputePipelineState(pipeline);encoder.setTexture(source,index:0);encoder.setTexture(second,index:1);encoder.setTexture(destination,index:2)
      uniforms.withUnsafeBytes { encoder.setBytes($0.baseAddress!,length:$0.count,index:0) }
      region.withUnsafeBytes { encoder.setBytes($0.baseAddress!,length:$0.count,index:1) }
      encoder.setBuffer(buffer,offset:0,index:2);encoder.setBuffer(counter,offset:0,index:3)
      let width=pipeline.threadExecutionWidth,height=max(1,pipeline.maxTotalThreadsPerThreadgroup/width)
      encoder.dispatchThreads(MTLSize(width:destination.width,height:destination.height,depth:1),threadsPerThreadgroup:MTLSize(width:width,height:height,depth:1))
      encoder.endEncoding();ColorKernelDiagnostics.shared.dispatchedOne();state.receipts?.dispatched()
      command.addCompletedHandler { command in
        if command.status == .error { state.fail(command.error ?? EditError.invalid("Face mask GPU command failed")) }
        else { state.succeeded() }
        ColorKernelDiagnostics.shared.addGuarded(counter.contents().load(as:UInt32.self))
        ColorKernelDiagnostics.shared.completed();state.receipts?.completed()
        withExtendedLifetime((buffer,counter,handle)) {}
      }
    } catch { state.fail(error);try ColorKernelFallback.copy(inputs?.last,to:output) }
  }
  private static let metal="""
  #include <metal_stdlib>
  using namespace metal;
  struct U { float4 v[8]; };
  float ss(float a,float b,float x) { if(b<=a)return x>=b?1:0;float t=clamp((x-a)/(b-a),0.0f,1.0f);return t*t*(3-2*t); }
  float sdf(float2 p,device const float4* data,int first,int count) {
    float distance=INFINITY;int winding=0;
    for(int i=0;i<count;i++) {
      float4 edge=data[first+i];float2 a=edge.xy,b=edge.zw,d=b-a;
      float length2=dot(d,d),t=length2>0?clamp(dot(p-a,d)/length2,0.0f,1.0f):0;
      distance=min(distance,length(p-a-t*d));float cross=d.x*(p.y-a.y)-d.y*(p.x-a.x);
      if(a.y<=p.y && b.y>p.y && cross>0)winding++;
      if(a.y>p.y && b.y<=p.y && cross<0)winding--;
    }
    return winding==0?distance:-distance;
  }
  kernel void wo09_face(texture2d<float,access::read> a [[texture(0)]],texture2d<float,access::read> b [[texture(1)]],texture2d<float,access::write> out [[texture(2)]],constant U& u [[buffer(0)]],constant int4* r [[buffer(1)]],device const float4* data [[buffer(2)]],device atomic_uint* guarded [[buffer(3)]],uint2 gid [[thread_position_in_grid]]) {
    if(gid.x>=out.get_width() || gid.y>=out.get_height())return;
    int2 pa=int2(gid)+r[0].xy,pb=int2(gid)+r[0].zw;float4 pixel=a.read(uint2(pa)),result=pixel;
    int mode=int(u.v[0].x);
    if(mode==0) {
      float2 ci=float2(float(r[1].x)+gid.x+0.5f,float(r[1].y)-gid.y-0.5f);
      float2 p=float2(dot(u.v[6].xy,ci)+u.v[6].z,dot(u.v[7].xy,ci)+u.v[7].z);
      float distance=INFINITY,gate=0,m=0;
      for(int contour=0;contour<int(u.v[0].w);contour++) {
        float4 h=data[contour];float d=sdf(p,data,int(h.x),int(h.y));
        if(h.z==0) {
          if(contour>0)m=max(m,(u.v[5].w>0 ? clamp(0.5f-(distance-u.v[0].z)/u.v[0].y,0.0f,1.0f) : ss(-0.5f,0.5f,-(distance-u.v[0].z)/u.v[0].y))*gate);
          distance=d;gate=h.w;
        } else distance=max(distance,-d);
      }
      m=max(m,(u.v[5].w>0 ? clamp(0.5f-(distance-u.v[0].z)/u.v[0].y,0.0f,1.0f) : ss(-0.5f,0.5f,-(distance-u.v[0].z)/u.v[0].y))*gate);result=float4(m,m,m,1);
    } else if(mode==1) {
      int radius=int(u.v[0].z);int2 axis=int(u.v[0].y)==0?int2(1,0):int2(0,1);result=float4(0);
      device const float* taps=reinterpret_cast<device const float*>(data);
      for(int i=-radius;i<=radius;i++) { int2 q=clamp(pa+i*axis,int2(0),int2(a.get_width()-1,a.get_height()-1));result+=taps[i+radius]*a.read(uint2(q)); }
    } else if(mode==2) {
      float4 sample=b.read(uint2(pb));float3 rgb=sample.a>0?sample.rgb/sample.a:float3(0);
      float y=dot(rgb,float3(0.2126f,0.7152f,0.0722f)),cb=(rgb.b-y)/1.8556f,cr=(rgb.r-y)/1.5748f,q=1;
      float3 values=float3(y,cb,cr);
      for(int k=0;k<3;k++) { float lo=u.v[1][k],hi=u.v[2][k],delta=(k==1 ? 0.5f : 0.25f)*(hi-lo),soft=0.5f*delta;
        q*=delta>0?ss(lo-delta-soft/2,lo-delta+soft/2,values[k])*(1-ss(hi+delta-soft/2,hi+delta+soft/2,values[k])):0; }
      result=float4(pixel.rgb*q,1);
    } else if(mode==3)result=float4(1-pixel.rgb,1);
    else if(mode==4) { float m=0.35f*b.read(uint2(pb)).r;float3 color=u.v[0].y>0?float3(0,1,0):float3(1,0,0);result=float4(mix(pixel.rgb,color*pixel.a,m),pixel.a); }
    else if(mode==5) {
      float2 ci=float2(float(r[1].x)+gid.x+0.5f,float(r[1].y)-gid.y-0.5f);
      float2 p=float2(dot(u.v[6].xy,ci)+u.v[6].z,dot(u.v[7].xy,ci)+u.v[7].z);
      float2 q=(p-u.v[1].zw)/float2(u.v[2].x,u.v[2].w)-0.5f+u.v[2].z;int2 lo=int2(floor(q));float2 f=q-float2(lo);float m=0;
      device const float* pixels=reinterpret_cast<device const float*>(data);
      for(int j=0;j<2;j++)for(int i=0;i<2;i++) { int2 v=lo+int2(i,j);
        if(v.x>=0 && v.y>=0 && v.x<int(u.v[1].x) && v.y<int(u.v[1].y))m+=pixels[v.y*int(u.v[1].x)+v.x]*(i?f.x:1-f.x)*(j?f.y:1-f.y); }
      m*=u.v[2].y;result=float4(m,m,m,1);
    } else if(mode==6) {
      int radius=int(u.v[0].z);int2 axis=int(u.v[0].y)==0?int2(1,0):int2(0,1);float m=u.v[0].w>0?-INFINITY:INFINITY;
      for(int i=-radius;i<=radius;i++) { int2 q=clamp(pa+i*axis,int2(0),int2(a.get_width()-1,a.get_height()-1));float v=a.read(uint2(q)).r;m=u.v[0].w>0?max(m,v):min(m,v); }
      result=float4(m,m,m,1);
    } else if(mode==7) {
      float2 ci=float2(float(r[1].x)+gid.x+0.5f,float(r[1].y)-gid.y-0.5f);
      float2 p=float2(dot(u.v[6].xy,ci)+u.v[6].z,dot(u.v[7].xy,ci)+u.v[7].z);
      if(sdf(p,data,0,int(u.v[0].w))>0)result=float4(0,0,0,1);
    }
    if(!all(isfinite(result))) { result=float4(0,0,0,1);atomic_fetch_add_explicit(guarded,1,memory_order_relaxed); }
    out.write(result,gid);
  }
  """
}
