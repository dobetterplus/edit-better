import CoreImage
import Foundation
import Metal

/// Pointwise face operations. All neighborhood filtering belongs to WO-07's
/// existing separable float32 processor; CI owns every texture and command buffer.
public final class FaceSpatialKernel: CIImageProcessorKernel {
  // SELFTEST HOOK: WO09L2B. No production caller sets these seams.
  nonisolated(unsafe) public static var injectFailureForChecks=false
  nonisolated(unsafe) public static var throttleForChecks: Double=0
  nonisolated(unsafe) public static var roiTraceForChecks: ((Int,Int,CGRect,CGRect) -> Void)?
  public static var blurHandoffTraceForChecks: ((Int,Int,Int,CGRect,CGRect) -> Void)? {
    get { KeyerKernel.blurHandoffTraceForChecks }
    set { KeyerKernel.blurHandoffTraceForChecks=newValue }
  }
  nonisolated(unsafe) public static var blurModeThresholdForChecks: Double=512
  private static let peakBallastForChecks: Data? = {
    guard ProcessInfo.processInfo.processName == "ebcheck",
      let text=ProcessInfo.processInfo.environment["EB_FACE_PEAK_BALLAST_MIB"],let mib=Double(text),mib.isFinite,mib > 0,mib <= 16384 else { return nil }
    return Data(repeating:0x5a,count:Int(ceil(mib*1048576)))
  }()
  private struct Uniforms {
    var v=[SIMD4<Float>](repeating:.zero,count:5)
    init(_ mode: Float,log: Bool=false,amount: Double=0,epsilon: Double=0) {
      v[0]=SIMD4(mode,log ? 1 : 0,Float(amount),Float(epsilon))
    }
  }
  /// Identity-backed arguments prevent CI from treating separate render states as
  /// interchangeable. A cached compiler failure is raised only by its own users.
  private final class StateHandle: NSData {
    let state: ColorKernelRenderState
    private let backing: NSData
    init(_ state: ColorKernelRenderState) { self.state=state;backing=NSData(data:Data(UUID().uuidString.utf8));super.init() }
    override var length: Int { backing.length }
    override var bytes: UnsafeRawPointer { backing.bytes }
    override func copy(with zone: NSZone? = nil) -> Any { self }
    override init(bytes: UnsafeRawPointer?,length: Int) { state=ColorKernelRenderState();backing=NSData(bytes:bytes,length:length);super.init() }
    required init?(coder: NSCoder) { return nil }
  }
  public static func prepare() throws {
    guard let device=MTLCreateSystemDefaultDevice() else { throw RenderError.noMetal }
    if injectFailureForChecks {
      do {
        _ = try ColorKernelCompiler.prepare(device,name:"wo09_spatial_injected",source:metal+"\n#error Injected_face_spatial_compile_failure\n",scope:.local)
      } catch { throw EditError.invalid("Face spatial kernel unavailable (injected): \(error)") }
    }
    _ = try ColorKernelCompiler.prepare(device,name:"wo09_spatial",source:metal,scope:.local)
  }

  override public class var outputFormat: CIFormat { .RGBAf }
  override public class func formatForInput(at input: Int32) -> CIFormat { .RGBAf }
  override public class var synchronizeInputs: Bool { false }
  override public class func roi(forInput input: Int32,arguments: [String:Any]?,outputRect: CGRect) -> CGRect {
    guard let bytes=arguments?["u"] as? Data else { return outputRect }
    let v=bytes.withUnsafeBytes { Array($0.bindMemory(to:SIMD4<Float>.self)) }
    guard Int(v[0].x) == 9 else { return outputRect }
    let offset=CGVector(dx:Double(v[3].x),dy:-Double(v[3].y))
    let shifted=outputRect.offsetBy(dx:offset.dx,dy:offset.dy)
    let bounds=CGRect(x:Double(v[4].x),y:Double(v[4].y),width:Double(v[4].z-v[4].x),height:Double(v[4].w-v[4].y))
    if input == 0 && v[2].w > 0 { return outputRect.union(shifted).intersection(bounds) }
    if input == 2 && v[2].w > 0 {
      // Sampling clamps to the finite layer, even when the whole shifted tile
      // lies outside it. Such a tile still needs its nearest border texel.
      let left=min(bounds.maxX-1,max(bounds.minX,shifted.minX)),bottom=min(bounds.maxY-1,max(bounds.minY,shifted.minY))
      let right=max(left+1,min(bounds.maxX,shifted.maxX)),top=max(bottom+1,min(bounds.maxY,shifted.maxY))
      return CGRect(x:left,y:bottom,width:right-left,height:top-bottom)
    }
    return outputRect
  }

  private static func run(_ inputs: [CIImage],extent: CGRect,plane: CGRect,u: Uniforms,state: ColorKernelRenderState) throws -> CIImage {
    guard !injectFailureForChecks else { try prepare();throw EditError.invalid("Face spatial kernel unavailable (injected)") }
    try prepare()
    let arguments: [String:Any]=["u":u.v.withUnsafeBytes { Data($0) },"state":StateHandle(state)]
    return try apply(withExtent:extent,inputs:inputs+[ColorKernelFallback.image(plane:plane).cropped(to:extent)],arguments:arguments)
  }
  public static func sd01EncodeForChecks(_ image: CIImage) throws -> CIImage {
    try run([image],extent:image.extent,plane:image.extent,u:.init(0),state:ColorKernelRenderState())
  }
  public static func sd01RoundTripForChecks(_ image: CIImage) throws -> CIImage {
    let state=ColorKernelRenderState()
    let encoded=try run([image],extent:image.extent,plane:image.extent,u:.init(0),state:state)
    return try run([encoded],extent:image.extent,plane:image.extent,u:.init(1),state:state)
  }
  /// Skin includes the named-vertex forehead, which can extend beyond Vision's
  /// face rectangle. Both picture A and the spatial chain must cover that support.
  static func skinBounds(_ frame: FaceFrame) throws -> CGRect {
    guard frame.box.count == 4,frame.box.allSatisfy(\.isFinite),frame.box[2]>0,frame.box[3]>0 else {
      throw EditError.invalid("invalid smoothing face bounds")
    }
    var box=CGRect(x:frame.box[0],y:frame.box[1],width:frame.box[2],height:frame.box[3])
    let vertices=try FaceMath.polygons(region:.skin,frame:frame,coordinateScale:1).flatMap(\.outer)
    if let x=vertices.map(\.x).min(),let y=vertices.map(\.y).min(),let right=vertices.map(\.x).max(),let bottom=vertices.map(\.y).max() {
      box=box.union(CGRect(x:x,y:y,width:right-x,height:bottom-y))
    }
    return box
  }
  public static func smooth(_ image: CIImage,params: SkinSmoothParams,mSkin: CIImage,frame: FaceFrame,
    spatialScale: Double=1,logDomain: Bool) throws -> CIImage {
    try smooth(image,params:params,mSkin:mSkin,frame:frame,spatialScale:spatialScale,logDomain:logDomain,state:ColorKernelRenderState())
  }
  static func smooth(_ image: CIImage,params: SkinSmoothParams,mSkin: CIImage,frame: FaceFrame,
    spatialScale: Double,logDomain: Bool,state: ColorKernelRenderState) throws -> CIImage {
    guard params.amount != 0,params.mix != 0 else { return image }
    let height=FaceRegions.height(frame)
    guard height.isFinite,height > 0,spatialScale.isFinite,spatialScale > 0,
      [params.amount,params.mix,params.detail,params.edge].allSatisfy(\.isFinite),params.detail >= 0,frame.box.count == 4 else {
      throw EditError.invalid("invalid smoothing controls or face")
    }
    // The context has already scaled Hf to the output plane. Scale only controls
    // stored as native pixels; multiplying Hf again would shrink proxy filtering.
    let rho=params.detail/100*height
    guard rho.isFinite,rho <= 4095 else { throw EditError.invalid("smoothing box exceeds WO07 tap storage") }
    let radius=max(1,Int(rho.rounded()))
    let face=try skinBounds(frame)
    let grown=face.insetBy(dx:-face.width*0.2-Double(2*radius),dy:-face.height*0.2-Double(2*radius))
    let extent=grown.applying(MaskGeometry.ciTransform(plane:image.extent.size,origin:image.extent.origin)).integral.intersection(image.extent)
    guard !extent.isEmpty else { return image }
    let taps=[Float](repeating:1/Float(2*radius+1),count:2*radius+1)
    let data=taps.withUnsafeBytes { Data($0) }
    func box(_ input: CIImage) throws -> CIImage {
      var result=input
      for axis in 0...1 {
        var u=L1ImageKernel.Uniforms(mode:1);u.v[0].y=Float(axis);u.v[0].z=Float(radius)
        result=try L1ImageKernel.run(inputs:[result.clampedToExtent()],extent:extent,uniforms:u,
          data:data,radius:radius,axis:axis,state:state,clampBounds:image.extent)
      }
      return result
    }
    let prep=try run([image],extent:image.extent,plane:image.extent,u:.init(2,log:logDomain),state:state)
    let moments=try box(prep)
    let ab=try run([moments],extent:extent,plane:image.extent,u:.init(3,epsilon:pow(params.edge/100,2)),state:state)
    let average=try box(ab)
    let after=try run([image,average,mSkin],extent:extent,plane:image.extent,
      u:.init(4,log:logDomain,amount:params.amount/100*params.mix/100),state:state)
    let clear=CIImage(color:CIColor(red:0,green:0,blue:0,alpha:1)).cropped(to:image.extent)
    let coverage=CIImage(color:CIColor(red:1,green:1,blue:1,alpha:1)).cropped(to:extent).composited(over:clear)
    return try MaskKernel.blend(before:image,after:after.composited(over:CIImage(color:.clear).cropped(to:image.extent)),mask:coverage,mode:.alphaPreserving,state:state)
  }
  public static func heal(_ image: CIImage,params: HealParams,spots: [(HealSpot,SpotTrackFrame,offset:[Double]?)],
    frame: FaceFrame,spatialScale: Double=1,axisScale: SIMD2<Double> = SIMD2(1,1),logDomain: Bool) throws -> CIImage {
    try heal(image,params:params,spots:spots,frame:frame,spatialScale:spatialScale,axisScale:axisScale,logDomain:logDomain,state:ColorKernelRenderState())
  }
  static func heal(_ image: CIImage,params: HealParams,spots: [(HealSpot,SpotTrackFrame,offset:[Double]?)],
    frame: FaceFrame,spatialScale: Double,axisScale: SIMD2<Double>,logDomain: Bool,state: ColorKernelRenderState,skin: CIImage?=nil) throws -> CIImage {
    guard params.strength != 0,params.mix != 0 else { return image }
    guard spatialScale.isFinite,spatialScale > 0,[axisScale.x,axisScale.y,params.strength,params.mix].allSatisfy(\.isFinite),
      axisScale.x > 0,axisScale.y > 0 else { throw EditError.invalid("invalid heal scales") }
    let visible=spots.filter { $0.0.enabled && $0.1.state != .hidden && $0.1.gate != 0 }
    guard !visible.isEmpty else { return image }
    withExtendedLifetime(peakBallastForChecks) {}
    let bounds=image.extent,transform=MaskGeometry.ciTransform(plane:bounds.size,origin:bounds.origin)
    let protect=try FaceMaskKernel.protect(frame:frame,extent:bounds,spatialScale:spatialScale,state:state)
    func blur(_ image: CIImage,_ sigma: Double) throws -> CIImage {
      guard sigma.isFinite,sigma >= 0,sigma <= 16384 else { throw EditError.invalid("invalid heal sigma") }
      if sigma < 0.05 { return image }
      let mode=sigma > blurModeThresholdForChecks ? 13 : 1
      let radius=Int(ceil(3*sigma))
      var data=Data(),inverse=0.0
      if mode == 1 { data=try KeyerMath.gaussianTaps(sigma:sigma).map(Float.init).withUnsafeBytes { Data($0) } }
      else {
        var total=0.0
        for i in -radius...radius { total += exp(-Double(i*i)/(2*sigma*sigma)) };inverse=1/total
      }
      var output=image
      for axis in 0...1 {
        var u=L1ImageKernel.Uniforms(mode:Float(mode));u.v[0].y=Float(axis);u.v[0].z=Float(radius)
        u.v[1].x=Float(sigma);u.v[1].y=Float(inverse)
        output=try L1ImageKernel.run(inputs:[output.clampedToExtent()],extent:bounds,uniforms:u,
          data:data,radius:radius,axis:axis,state:state,clampBounds:bounds)
      }
      return output
    }
    var output=image
    for (spot,record,_) in visible where spot.isColorFix {
      output=try colorFix(output,params:params,spot:spot,record:record,frame:frame,spatialScale:spatialScale,axisScale:axisScale,
        logDomain:logDomain,state:state,skin:skin,protect:protect,blur:blur)
    }
    for (spot,record,offset) in visible where !spot.isColorFix {
      guard [record.x,record.y,record.radius,record.angle,record.velocityX,record.velocityY,record.gate,spot.feather].allSatisfy(\.isFinite),
        record.radius > 0,spot.feather >= 0 else { throw EditError.invalid("invalid heal track") }
      let radius=min(max(bounds.width,bounds.height)/4,record.radius*spatialScale)
      let centre=CGPoint(x:record.x*axisScale.x,y:record.y*axisScale.y).applying(transform)
      let vx=record.velocityX*axisScale.x,vy=record.velocityY*axisScale.y,speed=hypot(vx,vy)
      let ux=speed > 0 ? vx/speed : 1,uy=speed > 0 ? -vy/speed : 0,major=radius+0.55*speed
      let o=try FaceMath.healOffset(offset,radius:radius/spatialScale,angle:record.angle,axisScale:axisScale)
      var u=Uniforms(5,log:logDomain,amount:params.mix/100*params.strength/100*record.gate)
      u.v[1]=SIMD4(Float(centre.x),Float(centre.y),Float(radius),Float(major))
      u.v[2]=SIMD4(Float(ux),Float(uy),Float((3*spatialScale).rounded(.toNearestOrAwayFromZero)),o == nil ? 0 : 1)
      u.v[3]=SIMD4(Float(o?.x ?? 0),Float(o?.y ?? 0),0,0)
      u.v[4]=SIMD4(Float(bounds.minX),Float(bounds.minY),Float(bounds.maxX),Float(bounds.maxY))
      func pointwise(_ mode: Float,_ inputs: [CIImage],_ extent: CGRect) throws -> CIImage {
        var v=u;v.v[0].x=mode;return try run(inputs,extent:extent,plane:bounds,u:v,state:state)
      }
      let prep=try pointwise(5,[output],bounds)
      let packed=try blur(prep,radius)
      let fill=try pointwise(6,[output,packed],bounds)
      let gf=try blur(fill,radius/4)
      let gx=try o == nil ? gf : blur(pointwise(7,[output],bounds),radius/4)
      let alpha=try blur(pointwise(8,[output],bounds),radius/5+spot.feather*spatialScale)
      // S includes the full feather Gaussian support and the square hole dilation.
      let support=max(major+ceil(3*(radius/5+spot.feather*spatialScale)),major+Double(u.v[2].z))
      let extent=CGRect(x:centre.x-support,y:centre.y-support,width:2*support,height:2*support).integral.intersection(bounds)
      if extent.isEmpty { continue }
      let after=try pointwise(9,[output,gf,gx,alpha,protect],extent)
      let clear=CIImage(color:CIColor(red:0,green:0,blue:0,alpha:1)).cropped(to:bounds)
      let coverage=CIImage(color:CIColor(red:1,green:1,blue:1,alpha:1)).cropped(to:extent).composited(over:clear)
      output=try MaskKernel.blend(before:output,after:after.composited(over:CIImage(color:.clear).cropped(to:bounds)),mask:coverage,mode:.alphaPreserving,state:state)
    }
    return output
  }
  /// Color fix (Chris 11/30): inside a soft zone that rides the face points, pixels darker or redder than the skin
  /// around them are pulled back toward that skin. Only the smooth part of the difference moves; pores and grain stay.
  /// The local skin average and the fix both use skin only (Final Cut's skin layer, minus eyes and lips), so hair at a
  /// hairline never feeds or receives the fix.
  static func colorFix(_ image: CIImage,params: HealParams,spot: HealSpot,record: SpotTrackFrame,frame: FaceFrame,spatialScale: Double,
    axisScale: SIMD2<Double>,logDomain: Bool,state: ColorKernelRenderState,skin: CIImage?,protect: CIImage,
    blur: (CIImage,Double) throws -> CIImage) throws -> CIImage {
    guard [record.x,record.y,record.radius,record.gate].allSatisfy(\.isFinite),record.radius > 0 else { throw EditError.invalid("invalid heal track") }
    let bounds=image.extent,transform=MaskGeometry.ciTransform(plane:bounds.size,origin:bounds.origin)
    let faceHeight=FaceRegions.height(frame)*spatialScale
    let zone=min(max(bounds.width,bounds.height)/4,max(record.radius*spatialScale,0.03*faceHeight))
    let centre=CGPoint(x:record.x*axisScale.x,y:record.y*axisScale.y).applying(transform)
    let sigmaAverage=0.5*zone,sigmaDetail=max(0.8*spatialScale,0.06*zone),sigmaSkin=0.12*zone
    let support=zone+ceil(3*sigmaAverage)+2
    let local=CGRect(x:centre.x-support,y:centre.y-support,width:2*support,height:2*support).integral.intersection(bounds)
    let core=CGRect(x:centre.x-zone-1,y:centre.y-zone-1,width:2*zone+2,height:2*zone+2).integral.intersection(bounds)
    guard !local.isEmpty,!core.isEmpty else { return image }
    let skinImage=skin ?? CIImage(color:CIColor(red:1,green:1,blue:1,alpha:1)).cropped(to:bounds)
    var u=Uniforms(10,log:logDomain,amount:params.mix/100*params.strength/100*record.gate)
    u.v[1]=SIMD4(Float(centre.x),Float(centre.y),Float(zone),0)
    func pass(_ mode: Float,_ inputs: [CIImage],_ extent: CGRect) throws -> CIImage {
      var v=u;v.v[0].x=mode;return try run(inputs,extent:extent,plane:bounds,u:v,state:state)
    }
    let prep=try pass(10,[image,skinImage,protect],local)               // (x*s, s): skin-weighted picture
    let average=try blur(prep.cropped(to:local),sigmaAverage)          // local skin average = rgb/a
    let deviation=try pass(11,[image,average],local)                   // x - average
    let smooth=try blur(deviation.cropped(to:local),sigmaDetail)       // the blemish's shape, not the pores
    let skinNear=try blur(prep.cropped(to:local),sigmaSkin)            // closes small holes (a scab the skin layer missed)
    let after=try pass(12,[image,smooth,skinNear,protect,average],core)
    let clear=CIImage(color:CIColor(red:0,green:0,blue:0,alpha:1)).cropped(to:bounds)
    let coverage=CIImage(color:CIColor(red:1,green:1,blue:1,alpha:1)).cropped(to:core).composited(over:clear)
    return try MaskKernel.blend(before:image,after:after.composited(over:CIImage(color:.clear).cropped(to:bounds)),mask:coverage,mode:.alphaPreserving,state:state)
  }
  override public class func process(with inputs: [CIImageProcessorInput]?,arguments: [String:Any]?,output: CIImageProcessorOutput) throws {
    guard let data=arguments?["u"] as? Data,let handle=arguments?["state"] as? StateHandle else {
      throw EditError.invalid("face spatial arguments missing")
    }
    let state=handle.state
    do {
      guard !state.failed else { try ColorKernelFallback.copy(inputs?.last,to:output);return }
      guard let inputs,inputs.count >= 2,let command=output.metalCommandBuffer,let destination=output.metalTexture,
        inputs[0].metalTexture != nil else { throw EditError.invalid("face spatial requires CI Metal textures") }
      let supplied=Array(inputs.dropLast())
      let textureInputs=(0..<5).map { $0 < supplied.count ? supplied[$0] : supplied[0] }
      let textures=try textureInputs.map { input -> MTLTexture in
        guard let texture=input.metalTexture else { throw EditError.invalid("face spatial input texture missing") };return texture
      }
      KeyerKernel.allocation(16)
      guard let counter=command.device.makeBuffer(length:16,options:.storageModeShared),let encoder=command.makeComputeCommandEncoder() else {
        throw EditError.invalid("face spatial storage unavailable")
      }
      let pipeline=try ColorKernelCompiler.cached(command.device,name:"wo09_spatial")
      let mode=Int(data.withUnsafeBytes { $0.load(as:SIMD4<Float>.self).x })
      for (index,input) in supplied.enumerated() { roiTraceForChecks?(mode,index,output.region,input.region) }
      if throttleForChecks > 0 { Thread.sleep(forTimeInterval:throttleForChecks) }
      memset(counter.contents(),0,16)
      var regions=[SIMD4<Int32>]()
      for input in textureInputs { regions.append(SIMD4(Int32(output.region.minX-input.region.minX),Int32(input.region.maxY-output.region.maxY),0,0)) }
      regions.append(SIMD4(Int32(output.region.minX),Int32(output.region.maxY),0,0))
      encoder.setComputePipelineState(pipeline)
      for (index,texture) in textures.enumerated() { encoder.setTexture(texture,index:index) }
      encoder.setTexture(destination,index:5)
      data.withUnsafeBytes { encoder.setBytes($0.baseAddress!,length:$0.count,index:0) }
      regions.withUnsafeBytes { encoder.setBytes($0.baseAddress!,length:$0.count,index:1) }
      encoder.setBuffer(counter,offset:0,index:2)
      let width=pipeline.threadExecutionWidth,height=max(1,pipeline.maxTotalThreadsPerThreadgroup/width)
      encoder.dispatchThreads(MTLSize(width:destination.width,height:destination.height,depth:1),threadsPerThreadgroup:MTLSize(width:width,height:height,depth:1))
      encoder.endEncoding();ColorKernelDiagnostics.shared.dispatchedOne();state.receipts?.dispatched()
      command.addCompletedHandler { command in
        if command.status == .error { state.fail(command.error ?? EditError.invalid("Face spatial GPU command failed")) }
        else { state.succeeded() }
        ColorKernelDiagnostics.shared.addGuarded(counter.contents().load(as:UInt32.self))
        ColorKernelDiagnostics.shared.completed();state.receipts?.completed()
        withExtendedLifetime((counter,handle)) {}
      }
    } catch { state.fail(error);try ColorKernelFallback.copy(inputs?.last,to:output) }
  }
  private static let metal="""
  #include <metal_stdlib>
  using namespace metal;
  float di(float x) { return x>0.00262409f ? (log2(x+0.0075f)+7)*0.07329248f : x*10.44426855f; }
  float id(float x) { return x>0.02740668f ? exp2(min(log2(65504.0f+0.0075f),x/0.07329248f-7))-0.0075f : max(-65504.0f,x/10.44426855f); }
  float wdi(float x) { return x<0 ? -di(-x) : di(x); }
  float wid(float x) { return x<0 ? -id(-x) : id(x); }
  float3 encode(float3 x) { return float3(wdi(x.r),wdi(x.g),wdi(x.b)); }
  float3 decode(float3 x) { return float3(wid(x.r),wid(x.g),wid(x.b)); }
  bool ellipse(float2 p,constant float4* u) {
    float2 delta=p-u[1].xy;float2 axis=u[2].xy;
    float along=dot(delta,axis),across=dot(delta,float2(-axis.y,axis.x));
    float r2=u[1].z*u[1].z,m2=u[1].w*u[1].w;
    return along*along*r2+across*across*m2<=m2*r2;
  }
  bool hole(float2 p,constant float4* u) {
    int radius=int(u[2].z);
    for(int y=-radius;y<=radius;y++)for(int x=-radius;x<=radius;x++)if(ellipse(p+float2(x,y),u))return true;
    return false;
  }
  float3 straight(float4 p,bool log) { float3 x=p.a>0?p.rgb/p.a:float3(0);return log?encode(x):x; }
  kernel void wo09_spatial(texture2d<float,access::read> a [[texture(0)]],texture2d<float,access::read> b [[texture(1)]],texture2d<float,access::read> c [[texture(2)]],texture2d<float,access::read> d [[texture(3)]],texture2d<float,access::read> e [[texture(4)]],texture2d<float,access::write> out [[texture(5)]],constant float4* u [[buffer(0)]],constant int4* r [[buffer(1)]],device atomic_uint* guarded [[buffer(2)]],uint2 gid [[thread_position_in_grid]]) {
    if(gid.x>=out.get_width() || gid.y>=out.get_height())return;
    float4 pixel=a.read(uint2(int2(gid)+r[0].xy)),result=pixel;
    float3 x=pixel.a>0 ? pixel.rgb/pixel.a : float3(0);int mode=int(u[0].x);
    if(mode==0)result=float4(encode(x)*pixel.a,pixel.a);
    else if(mode==1)result=float4(decode(x)*pixel.a,pixel.a);
    else if(mode==2) {
      if(u[0].y>0)x=encode(x);float y=dot(x,float3(0.2126f,0.7152f,0.0722f));result=float4(y,y*y,0,1);
    } else if(mode==3) {
      float mean=pixel.r,v=max(0.0f,pixel.g-mean*mean),a=v+u[0].w>0 ? v/(v+u[0].w) : 0;
      result=float4(a,(1-a)*mean,0,1);
    } else if(mode==4) {
      float weight=u[0].z*c.read(uint2(int2(gid)+r[2].xy)).r;
      if(weight!=0) {
        if(u[0].y>0)x=encode(x);
        float y=dot(x,float3(0.2126f,0.7152f,0.0722f));float2 ab=b.read(uint2(int2(gid)+r[1].xy)).rg;
        float delta=weight*(ab.x*y+ab.y-y);
        if(delta!=0) { x+=delta;result=float4((u[0].y>0 ? decode(x) : x)*pixel.a,pixel.a); }
      }
    }
    if(mode>=10) {
      // Color fix. u[1]=(centre.x,centre.y,zone). x is the working value (log-encoded when u[0].y>0).
      bool log=u[0].y>0;x=straight(pixel,log);
      if(mode==10) {
        float s=clamp(b.read(uint2(int2(gid)+r[1].xy)).r,0.0f,1.0f)*(1-clamp(c.read(uint2(int2(gid)+r[2].xy)).r,0.0f,1.0f));
        result=float4(x*s,s);
      } else if(mode==11) {
        float4 avg=b.read(uint2(int2(gid)+r[1].xy));
        result=float4(avg.a>0.02f ? x-avg.rgb/avg.a : float3(0),1);
      } else if(mode==12) {
        float2 point=float2(float(r[5].x)+gid.x+0.5f,float(r[5].y)-gid.y-0.5f);
        float zone=1-smoothstep(0.75f,1.0f,length(point-u[1].xy)/max(u[1].z,1.0f));
        float near=clamp(2.0f*c.read(uint2(int2(gid)+r[2].xy)).a,0.0f,1.0f);
        float own=1-clamp(d.read(uint2(int2(gid)+r[3].xy)).r,0.0f,1.0f);
        float3 dev=b.read(uint2(int2(gid)+r[1].xy)).rgb;
        float darker=max(0.0f,-dot(dev,float3(0.2126f,0.7152f,0.0722f))),redder=max(0.0f,dev.r-0.5f*(dev.g+dev.b));
        float score=darker/0.02f+redder/0.015f;
        float match=smoothstep(0.35f,1.25f,score),weight=u[0].z*zone*near*own*match;
        // Clearly part of the spot: the full difference (a thin cut's core). Its soft edge: only the smooth part, so pores stay.
        float4 avg=e.read(uint2(int2(gid)+r[4].xy));
        if(avg.a>0.02f)dev=mix(dev,x-avg.rgb/avg.a,match*match);
        if(weight>0) { x-=weight*dev;result=float4((log?decode(x):x)*pixel.a,pixel.a); }
      }
    } else if(mode>=5) {
      float2 point=float2(float(r[5].x)+gid.x+0.5f,float(r[5].y)-gid.y-0.5f);
      x=straight(pixel,u[0].y>0);
      if(mode==5) { float keep=hole(point,u)?0:1;result=float4(x*keep,keep); }
      else if(mode==6) {
        float4 packed=b.read(uint2(int2(gid)+r[1].xy));
        result=float4(hole(point,u)&&packed.a>0 ? packed.rgb/packed.a : x,1);
      } else if(mode==7)result=float4(x,1);
      else if(mode==8)result=float4(float3(ellipse(point,u)?1:0),1);
      else if(mode==9) {
        float alpha=d.read(uint2(int2(gid)+r[3].xy)).r;
        float weight=u[0].z*clamp(1.25f*alpha,0.0f,1.0f)*(1-e.read(uint2(int2(gid)+r[4].xy)).r);
        if(weight!=0) {
          float3 replacement=b.read(uint2(int2(gid)+r[1].xy)).rgb;
          if(u[2].w>0) {
            int2 shift=int2(u[3].xy);
            int2 qa=clamp(int2(gid)+r[0].xy+shift,int2(0),int2(a.get_width()-1,a.get_height()-1));
            int2 qc=clamp(int2(gid)+r[2].xy+shift,int2(0),int2(c.get_width()-1,c.get_height()-1));
            replacement+=straight(a.read(uint2(qa)),u[0].y>0)-c.read(uint2(qc)).rgb;
          }
          x+=weight*(replacement-x);result=float4((u[0].y>0?decode(x):x)*pixel.a,pixel.a);
        }
      }
    }
    bool bad=false;
    for(int i=0;i<4;i++) {
      if(isnan(result[i])) { result[i]=0;bad=true; }
      else if(abs(result[i])>65504.0f) { result[i]=copysign(65504.0f,result[i]);bad=true; }
    }
    if(bad)atomic_fetch_add_explicit(guarded,1,memory_order_relaxed);
    out.write(result,gid);
  }
  """
}
