import CoreImage
import Foundation
import Metal

/// Float32, positional keying. Every stage owns a separate CI image; no frame
/// surfaces or private command queues are allocated by this engine.
public enum KeyerKernel {
  private static let lock=NSLock()
  nonisolated(unsafe) private static var injectFailure=false
  nonisolated(unsafe) private static var hits=[String:Int](), maximumAllocation=0, allocations=0
  nonisolated(unsafe) private static var retained=[Data]()
  public struct ToolROITraceForChecks: Sendable {
    public let axis: Int, kernelRadius: Int, requestedRadius: Int
    public let actual: CGRect, required: CGRect
  }
  nonisolated(unsafe) private static var traceToolsROI=false
  nonisolated(unsafe) static var blurHandoffTraceForChecks: ((_ mode: Int,_ axis: Int,_ radius: Int,_ output: CGRect,_ input: CGRect) -> Void)? = nil  // SELFTEST HOOK: WO09L2B, nil in production
  nonisolated(unsafe) private static var toolROITrace=[Int:ToolROITraceForChecks]()
  public static func beginToolROITraceForChecks() { lock.withLock { traceToolsROI=true;toolROITrace.removeAll() } }
  public static func endToolROITraceForChecks() -> [ToolROITraceForChecks] {
    lock.withLock { let values=toolROITrace.values.sorted { $0.axis<$1.axis };traceToolsROI=false;toolROITrace.removeAll();return values }
  }
  static func captureToolROI(_ uniforms: L1ImageKernel.Uniforms,arguments: [String:Any],extent: CGRect) {
    guard uniforms.v[0].x == 10 else { return }
    lock.withLock {
      guard traceToolsROI else { return }
      let axis=arguments["axis"] as? Int ?? 0,radius=arguments["radius"] as? Int ?? 0,kernel=Int(uniforms.v[0].z)
      let probe=CGRect(x:37,y:31,width:151,height:53).intersection(extent)
      let required=probe.insetBy(dx:axis == 0 ? -CGFloat(kernel) : 0,dy:axis == 1 ? -CGFloat(kernel) : 0).intersection(extent)
      toolROITrace[axis] = .init(axis:axis,kernelRadius:kernel,requestedRadius:radius,actual:L1ImageKernel.roi(forInput:0,arguments:arguments,outputRect:probe),required:required)
    }
  }
  public static var faultHits: [String:Int] { lock.withLock { hits } }
  public static var transientAllocationForChecks: (maximum: Int,count: Int) { lock.withLock { (maximumAllocation,allocations) } }
  public static func resetCountersForChecks() { lock.withLock { hits.removeAll();maximumAllocation=0;allocations=0;retained.removeAll() } }
  static func allocation(_ bytes: Int) { lock.withLock { maximumAllocation=max(maximumAllocation,bytes);allocations += 1 } }
  static func acted(_ name: String) { lock.withLock { hits[name,default:0] += 1 } }
  public static func injectCompileFailureForCheck(_ on: Bool) {
    let env=ProcessInfo.processInfo.environment
    guard env["EDITBETTER_CHECK_FAULTS"] == "1", URL(fileURLWithPath:CommandLine.arguments.first ?? "").lastPathComponent == "ebcheck" else { return }
    lock.withLock { injectFailure=on }
  }
  static var compileFailureForChecks: Bool { lock.withLock { injectFailure } }
  /// One call per composed frame; counters record hooks when they actually act.
  static func frameFaults(export: Bool) {
    for (name,size) in [("leak_64m",64*1024*1024),("leak_64k",64*1024)] where targetedLeakItemForChecks == nil && WO07Fault.value(name) != nil {
      var d=Data(count:size);d.withUnsafeMutableBytes { memset($0.baseAddress!,1,size) }
      lock.withLock { retained.append(d) };acted(name)
    }
    if WO07Fault.value("alloc_over") != nil { let d=Data(repeating:1,count:65537);allocation(d.count);acted("alloc_over");withExtendedLifetime(d) {} }
    if export,let v=WO07Fault.value("export_delay") { acted("export_delay");Thread.sleep(forTimeInterval:max(0,Double(v) ?? 0.05)) }
    if !export,WO07Fault.value("slow_frame") != nil { acted("slow_frame");Thread.sleep(forTimeInterval:0.05) }
  }
  // A check may target the incoming transition node. The existing fault gate
  // remains the authority; the target cannot make a fault active in the app.
  static var targetedLeakItemForChecks: UUID? {
    guard WO07Fault.value("leak_64m") != nil || WO07Fault.value("leak_64k") != nil else { return nil }
    return ProcessInfo.processInfo.environment["EDITBETTER_L1_LEAK_ITEM"].flatMap(UUID.init(uuidString:))
  }
  static func nodeFaults(itemID: UUID) {
    guard targetedLeakItemForChecks == itemID else { return }
    for (name,size) in [("leak_64m",64*1024*1024),("leak_64k",64*1024)] where WO07Fault.value(name) != nil {
      var data=Data(count:size);data.withUnsafeMutableBytes { memset($0.baseAddress!,1,size) }
      lock.withLock { retained.append(data) };acted(name)
    }
  }
  public static func prepare() throws { try L1ImageKernel.prepare() }
  public static func apply(_ image: CIImage, keySource: KeySourceImage, effect: Effect, contentTime: Time?, spatialScale: Double, plane: CGSize?) throws -> CIImage {
    try apply(image,keySource:keySource,effect:effect,contentTime:contentTime,spatialScale:spatialScale,plane:plane,state:ColorKernelRenderState())
  }
  static func apply(_ image: CIImage, keySource: KeySourceImage, effect: Effect, contentTime: Time?, spatialScale: Double, plane: CGSize?, state: ColorKernelRenderState) throws -> CIImage {
    guard effect.enabled,case .keyer(let p)=effect.payload,p.key != nil else { return image }
    if compileFailureForChecks,WO07Fault.value("swallow_compile") != nil { acted("swallow_compile");return image }
    let alpha=try matte(keySource,params:p,spatialScale:spatialScale,state:state)
    var u=L1ImageKernel.Uniforms(mode:3)
    u.v[0].y=keySource.domain == .sceneLinearDWG ? 1 : 0
    u.v[0].z=Float(p.mix/100);u.v[0].w=Float(p.spillLevel/100)
    u.matrix(ColorMath.dwgTo709,start:1);u.matrix(ColorMath.rec709ToDWG,start:4)
    let mask=try MaskKernel.raster(effect.masks,extent:image.extent,plane:plane,at:contentTime ?? .zero,spatialScale:spatialScale,state:state)
    return try L1ImageKernel.run(inputs:[image,alpha,mask],extent:image.extent,uniforms:u,state:state)
  }
  public static func matte(_ source: KeySourceImage, params: KeyerParams, spatialScale: Double = 1) throws -> CIImage {
    try matte(source,params:params,spatialScale:spatialScale,state:ColorKernelRenderState())
  }
  static func matte(_ source: KeySourceImage, params p: KeyerParams, spatialScale: Double, state: ColorKernelRenderState) throws -> CIImage {
    guard spatialScale.isFinite,spatialScale > 0,let key=p.key else { throw EditError.invalid("keyer parameters / missing key") }
    _ = try KeyerMath.distance(.zero,key:key)
    var u=L1ImageKernel.Uniforms(mode:0);u.v[0].y=source.domain == .sceneLinearDWG ? 1 : 0;u.v[0].z=Float(p.lumaFloor)
    u.matrix(ColorMath.dwgTo709,start:1)
    var chroma=try L1ImageKernel.run(inputs:[source.image],extent:source.image.extent,uniforms:u,state:state)
    let sigma=p.chromaSmoothing*spatialScale
    if sigma >= 0.05 {
      let taps=try KeyerMath.gaussianTaps(sigma:sigma).map(Float.init),radius=taps.count/2
      for axis in 0...1 {
        var blur=L1ImageKernel.Uniforms(mode:1);blur.v[0].y=Float(axis);blur.v[0].z=Float(radius)
        chroma=try L1ImageKernel.run(inputs:[chroma.clampedToExtent()],extent:source.image.extent,uniforms:blur,data:taps.withUnsafeBytes { Data($0) },radius:radius,axis:axis,state:state)
      }
    }
    // 12/11: one distance pass per green (main key + added boxes); a pixel keeps the most keyed-out result
    // (min, or max when inverted). Same pass as before when there is only the main key.
    var combined: CIImage?
    for k in [key]+(p.extraKeys ?? []) {
      var distance=L1ImageKernel.Uniforms(mode:2)
      let length=hypot(k[0],k[1]);distance.v[1]=SIMD4(Float(k[0]/length),Float(k[1]/length),Float(length),Float(p.tolerance/100))
      distance.v[2]=SIMD4(Float(max(p.softness/100,1e-4)),p.invert ? 1 : 0,0,0)
      if let value=WO07Fault.value("matte_offset") { distance.v[2].z=Float(Double(value) ?? 2.0/1023);acted("matte_offset") }
      let one=try L1ImageKernel.run(inputs:[chroma],extent:source.image.extent,uniforms:distance,state:state)
      if let previous=combined {
        var u=L1ImageKernel.Uniforms(mode:5);u.v[0].y=p.invert ? 0 : 2
        combined=try L1ImageKernel.run(inputs:[previous,one],extent:source.image.extent,uniforms:u,state:state)
      } else { combined=one }
    }
    let base=combined!
    return try tools(base,params:p,spatialScale:spatialScale,state:state)
  }
  /// KY-05: distinct lazy images for every separable pass, clamp-to-edge.
  public static func tools(_ matte: CIImage,params: KeyerParams,spatialScale: Double = 1) throws -> CIImage {
    try tools(matte,params:params,spatialScale:spatialScale,state:ColorKernelRenderState())
  }
  static func tools(_ matte: CIImage,params p: KeyerParams,spatialScale s: Double,state: ColorKernelRenderState) throws -> CIImage {
    guard s.isFinite,s > 0 else { throw EditError.invalid("matte tools scale") }
    let r=Int((p.fillHoles*s).rounded(.toNearestOrAwayFromZero)),e=Int((p.edgeDistance*s).rounded(.toNearestOrAwayFromZero)),shift=Int((p.shrinkExpand*s).rounded(.toNearestOrAwayFromZero))
    func extrema(_ input: CIImage,_ radius: Int,_ maximum: Bool) throws -> CIImage {
      if radius == 0 { return input };var output=input
      for axis in 0...1 {
        var u=L1ImageKernel.Uniforms(mode:10);u.v[0].y=Float(axis);u.v[0].z=Float(radius);u.v[0].w=maximum ? 1 : 0
        output=try L1ImageKernel.run(inputs:[output.clampedToExtent()],extent:matte.extent,uniforms:u,radius:radius,axis:axis,state:state,clampBounds:matte.extent)
      }
      return output
    }
    var output=matte
    if r > 0 {
      let grown=try extrema(matte,r,true),closed=try extrema(grown,r+e,false)
      var u=L1ImageKernel.Uniforms(mode:5);u.v[0].y=0
      output=try L1ImageKernel.run(inputs:[matte,closed],extent:matte.extent,uniforms:u,state:state)
    }
    if shift != 0 { output=try extrema(output,abs(shift),shift > 0) }
    let sigma=p.soften*s
    if sigma > 512 {
      // Valid plane-relative typed widths can exceed the old CPU-tap cap.
      // Compute weights in the shader instead of allocating a >64KiB tap array.
      guard sigma.isFinite,sigma <= 16384 else { throw EditError.invalid("matte tools sigma") }
      let radius=Int(ceil(3*sigma));var total=0.0
      for i in -radius...radius { total += exp(-Double(i*i)/(2*sigma*sigma)) }
      for axis in 0...1 {
        var u=L1ImageKernel.Uniforms(mode:13);u.v[0].y=Float(axis);u.v[0].z=Float(radius);u.v[1].x=Float(sigma);u.v[1].y=Float(1/total)
        output=try L1ImageKernel.run(inputs:[output.clampedToExtent()],extent:matte.extent,uniforms:u,radius:radius,axis:axis,state:state,clampBounds:matte.extent)
      }
    } else if sigma >= 0.05 {
      let taps=try KeyerMath.gaussianTaps(sigma:sigma).map(Float.init),radius=taps.count/2
      for axis in 0...1 {
        var u=L1ImageKernel.Uniforms(mode:1);u.v[0].y=Float(axis);u.v[0].z=Float(radius)
        output=try L1ImageKernel.run(inputs:[output.clampedToExtent()],extent:matte.extent,uniforms:u,data:taps.withUnsafeBytes { Data($0) },radius:radius,axis:axis,state:state)
      }
    }
    return output
  }
  /// Probe conversion and matte viewer use the same float32 entry input.
  static func linearSource(_ source: KeySourceImage) throws -> CIImage {
    var u=L1ImageKernel.Uniforms(mode:8);u.v[0].y=source.domain == .sceneLinearDWG ? 1 : 0;u.matrix(ColorMath.dwgTo709,start:1)
    return try L1ImageKernel.run(inputs:[source.image],extent:source.image.extent,uniforms:u)
  }
  static func grey(_ image: CIImage) throws -> CIImage { try L1ImageKernel.run(inputs:[image],extent:image.extent,uniforms:.init(mode:7)) }
  static func fastpathFault(_ image: CIImage) throws -> CIImage {
    guard WO07Fault.value("fastpath_offset") != nil else { return image };acted("fastpath_offset")
    return try L1ImageKernel.run(inputs:[image],extent:image.extent,uniforms:.init(mode:9))
  }
}

/// Shared processor for keying and analytic matte masks. CI supplies all
/// textures, tiles and command buffers. Uniform/segment buffers are bounded.
final class L1ImageKernel: CIImageProcessorKernel {
  struct Uniforms {
    var v=[SIMD4<Float>](repeating:.zero,count:8)
    init(mode: Float) { v[0].x=mode }
    mutating func matrix(_ m: ColorMath.Matrix,start: Int) { for i in 0..<3 { v[start+i]=SIMD4(Float(m.rows[i].x),Float(m.rows[i].y),Float(m.rows[i].z),0) } }
  }
  // Core Image can hash immutable Foundation argument types. A plain NSObject
  // holder made sibling rasters share one input digest on macOS 27 (MK-C4).
  // This immutable data handle owns the state without a global retention cache.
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
  private final class Packet: NSObject {
    let uniforms: Data, data: Data, radius: Int, axis: Int, state: ColorKernelRenderState
    init(_ u: Uniforms,data: Data,radius: Int,axis: Int,state: ColorKernelRenderState) {
      uniforms=u.v.withUnsafeBytes { Data($0) };self.data=data.isEmpty ? Data(count:16) : data
      self.radius=radius;self.axis=axis;self.state=state
      KeyerKernel.allocation(uniforms.count);KeyerKernel.allocation(self.data.count)
    }
  }
  static func prepare() throws {
    guard let device=MTLCreateSystemDefaultDevice() else { throw RenderError.noMetal }
    _ = try ColorKernelCompiler.prepare(device,name:"wo07_image",source:metal,scope:.imageKernel)
  }
  override class var outputFormat: CIFormat { .RGBAf }
  override class func formatForInput(at input: Int32) -> CIFormat { .RGBAf }
  override class var synchronizeInputs: Bool { false }
  override class func roi(forInput input: Int32,arguments: [String:Any]?,outputRect: CGRect) -> CGRect {
    guard input == 0 else { return outputRect };let radius=arguments?["radius"] as? Int ?? 0,axis=arguments?["axis"] as? Int ?? 0
    if let bounds=arguments?["clampBounds"] as? NSValue {
      // Long Gaussian tails clamp in the shader; never request a texture larger
      // than the finite plane just to repeat its border pixels.
      let padded=outputRect.insetBy(dx:axis == 0 ? -CGFloat(radius) : 0,dy:axis == 1 ? -CGFloat(radius) : 0)
      return padded.intersection(bounds.rectValue)
    }
    return outputRect.insetBy(dx:axis == 0 ? -CGFloat(radius) : 0,dy:axis == 1 ? -CGFloat(radius) : 0)
  }
  static func run(inputs: [CIImage],extent: CGRect,uniforms: Uniforms,data: Data = Data(),radius: Int = 0,axis: Int = 0,state: ColorKernelRenderState = ColorKernelRenderState(),clampBounds: CGRect? = nil) throws -> CIImage {
    try prepare();guard data.count <= 32768 else { throw EditError.invalid("WO07 segment buffer exceeds 32 KiB") }
    let packet=Packet(uniforms,data:data,radius:radius,axis:axis,state:state)
    var arguments: [String:Any]=["uniforms":packet.uniforms,"data":packet.data,"radius":radius,"axis":axis,"state":StateHandle(state)]
    if let clampBounds { arguments["clampBounds"]=NSValue(rect:clampBounds) }
    KeyerKernel.captureToolROI(uniforms,arguments:arguments,extent:extent)
    return try apply(withExtent:extent,inputs:inputs+[ColorKernelFallback.image(for:inputs[0].cropped(to:extent))],arguments:arguments)
  }
  override class func process(with inputs: [CIImageProcessorInput]?,arguments: [String:Any]?,output: CIImageProcessorOutput) throws {
    guard let uniforms=arguments?["uniforms"] as? Data,let data=arguments?["data"] as? Data,
      let handle=arguments?["state"] as? StateHandle else { throw EditError.invalid("WO07 arguments missing") }
    let state=handle.state
    var u=Uniforms(mode:0);u.v=uniforms.withUnsafeBytes { Array($0.bindMemory(to:SIMD4<Float>.self)) }
    let p=Packet(u,data:data,radius:arguments?["radius"] as? Int ?? 0,axis:arguments?["axis"] as? Int ?? 0,state:state)
    do {
      guard !p.state.failed else { try ColorKernelFallback.copy(inputs?.last,to:output);return }
      guard let a=inputs?.first,let source=a.metalTexture,let destination=output.metalTexture,
        let command=output.metalCommandBuffer else { throw EditError.invalid("WO07 requires CI Metal textures") }
      if let trace=KeyerKernel.blurHandoffTraceForChecks,p.uniforms.count>0 { let m=Int(u.v[0].x);if m == 1 || m == 13 { trace(m,p.axis,p.radius,output.region,a.region) } }
      let pipeline=try ColorKernelCompiler.cached(command.device,name:"wo07_image")
      let b=(inputs?.count ?? 0)>2 ? inputs![1] : a
      KeyerKernel.allocation(16) // per-dispatch finite-guard counter buffer
      let c=(inputs?.count ?? 0)>3 ? inputs![2] : a
      guard let third=c.metalTexture,let second=b.metalTexture,
        let buffer=p.data.withUnsafeBytes({ command.device.makeBuffer(bytes:$0.baseAddress!,length:$0.count,options:.storageModeShared) }),
        let counter=command.device.makeBuffer(length:16,options:.storageModeShared),let encoder=command.makeComputeCommandEncoder() else { throw EditError.invalid("WO07 command storage unavailable") }
      KeyerKernel.allocation(p.data.count);KeyerKernel.allocation(16);memset(counter.contents(),0,16)
      // Texture rows are top-down; CI regions are bottom-up.
      var region=[SIMD4<Int32>(Int32(output.region.minX-a.region.minX),Int32(a.region.maxY-output.region.maxY),Int32(output.region.minX-b.region.minX),Int32(b.region.maxY-output.region.maxY)),
        SIMD4(Int32(output.region.minX),Int32(output.region.maxY),0,0),
        SIMD4(Int32(output.region.minX-c.region.minX),Int32(c.region.maxY-output.region.maxY),0,0)]
      encoder.setComputePipelineState(pipeline);encoder.setTexture(source,index:0);encoder.setTexture(second,index:1);encoder.setTexture(destination,index:2);encoder.setTexture(third,index:3)
      p.uniforms.withUnsafeBytes { encoder.setBytes($0.baseAddress!,length:$0.count,index:0) }
      region.withUnsafeBytes { encoder.setBytes($0.baseAddress!,length:$0.count,index:1) }
      encoder.setBuffer(buffer,offset:0,index:2);encoder.setBuffer(counter,offset:0,index:3)
      let width=pipeline.threadExecutionWidth,height=max(1,pipeline.maxTotalThreadsPerThreadgroup/width)
      encoder.dispatchThreads(MTLSize(width:destination.width,height:destination.height,depth:1),threadsPerThreadgroup:MTLSize(width:width,height:height,depth:1));encoder.endEncoding()
      ColorKernelDiagnostics.shared.dispatchedOne();p.state.receipts?.dispatched()
      command.addCompletedHandler { command in
        if command.status == .error { p.state.fail(command.error ?? EditError.invalid("WO07 GPU command failed")) }
        else { p.state.succeeded() }
        ColorKernelDiagnostics.shared.addGuarded(counter.contents().load(as:UInt32.self));ColorKernelDiagnostics.shared.completed();p.state.receipts?.completed()
        withExtendedLifetime((buffer,counter,p)) {}
      }
    } catch {
      p.state.fail(error);try ColorKernelFallback.copy(inputs?.last,to:output)
    }
  }
  private static let metal="""
  #include <metal_stdlib>
  using namespace metal;
  struct U { float4 v[8]; };
  float3 dd(float3 c) { return sign(c)*pow(abs(c),float3(2.4f)); }
  float3 de(float3 c) { return sign(c)*pow(abs(c),float3(1.0f/2.4f)); }
  float3 mapMatrix(float3 c,constant U& u,uint i) { return float3(dot(u.v[i].xyz,c),dot(u.v[i+1].xyz,c),dot(u.v[i+2].xyz,c)); }
  float3 linear(float3 c,constant U& u) { return u.v[0].y>0 ? mapMatrix(c,u,1) : dd(c); }
  float3 straight(float4 p) { return p.a>0 ? p.rgb/p.a : float3(0); }
  kernel void wo07_image(texture2d<float,access::read> a [[texture(0)]],texture2d<float,access::read> b [[texture(1)]],texture2d<float,access::write> out [[texture(2)]],texture2d<float,access::read> ctex [[texture(3)]],constant U& u [[buffer(0)]],constant int4* r [[buffer(1)]],constant float* data [[buffer(2)]],device atomic_uint* guarded [[buffer(3)]],uint2 gid [[thread_position_in_grid]]) {
    if(gid.x>=out.get_width() || gid.y>=out.get_height())return;
    int2 pa=int2(gid)+r[0].xy,pb=int2(gid)+r[0].zw;
    float4 pixel=a.read(uint2(pa)),result=pixel;
    int mode=int(u.v[0].x);
    if(mode==0) {
      float3 c=linear(straight(pixel),u);float y=dot(c,float3(0.2126f,0.7152f,0.0722f));
      float2 n=pixel.a>0 ? float2(c.b-y,c.r-y)/max(y,u.v[0].z) : float2(0);
      result=float4(n,y,1);
    } else if(mode==1) {
      int radius=int(u.v[0].z);int2 axis=int(u.v[0].y)==0 ? int2(1,0) : int2(0,1);result=float4(0);
      for(int i=-radius;i<=radius;i++) { int2 q=clamp(pa+axis*i,int2(0),int2(a.get_width()-1,a.get_height()-1));result+=data[i+radius]*a.read(uint2(q)); }
    } else if(mode==2) {
      float projection=dot(pixel.xy,u.v[1].xy);float2 perpendicular=pixel.xy-u.v[1].xy*projection;
      float distance=length(float2(max(0.0f,u.v[1].z-projection),length(perpendicular)))/u.v[1].z;
      float m=clamp((distance-u.v[1].w)/u.v[2].x,0.0f,1.0f);if(u.v[2].y>0)m=1-m;m=clamp(m+u.v[2].z,0.0f,1.0f);result=float4(m,m,m,1);
    } else if(mode==3) {
      float f=u.v[0].z*ctex.read(uint2(int2(gid)+r[2].xy)).r;
      float3 c=straight(pixel),lc=linear(c,u);float e=u.v[0].w*max(0.0f,lc.g-max(lc.r,lc.b));
      float3 spill=lc+float3(0.7152f,-0.2848f,0.7152f)*e;
      float3 changed=u.v[0].y>0 ? mapMatrix(spill,u,4) : de(spill);
      float3 rgb=u.v[0].w==0 || f==0 ? c : c+f*(changed-c);
      float alpha=pixel.a*(1-f+f*b.read(uint2(pb)).r);result=f==0 ? pixel : float4(rgb*alpha,alpha);
    } else if(mode==4) {
      // Authoritative top-left plane->CI transform was packed on the CPU.
      float2 xy=float2(float(r[1].x)+gid.x+0.5f,float(r[1].y)-gid.y-0.5f);
      float2 p=float2(dot(float3(xy,1),u.v[6].xyz),dot(float3(xy,1),u.v[7].xyz));
      int shape=int(u.v[0].y);float d=INFINITY;
      if(shape<2) {
        float2 q=p-u.v[1].xy;
        q=float2(q.x*u.v[2].x-q.y*u.v[2].y,q.x*u.v[2].y+q.y*u.v[2].x);
        if(shape==0) { float2 k=abs(q)-u.v[1].zw;d=length(max(k,float2(0)))+min(max(k.x,k.y),0.0f); }
        else { float radius=length(q);d=radius==0 ? -min(u.v[1].z,u.v[1].w) : radius*(1-1/length(q/u.v[1].zw)); }
      } else {
        // Outside the complete feather bounds, no segment can contribute.
        if(any(p<u.v[3].xy-u.v[0].z) || any(p>u.v[3].zw+u.v[0].z))d=u.v[0].z;
        else {
          int winding=0,count=int(u.v[0].w);
          for(int i=0;i<count;i++) {
            float2 x=float2(data[4*i],data[4*i+1]),y=float2(data[4*i+2],data[4*i+3]),delta=y-x;
            float t=dot(delta,delta)>0 ? clamp(dot(p-x,delta)/dot(delta,delta),0.0f,1.0f) : 0;
            d=min(d,length(p-(x+t*delta)));float cross=delta.x*(p.y-x.y)-delta.y*(p.x-x.x);
            if(x.y<=p.y && y.y>p.y && cross>0)winding++;if(x.y>p.y && y.y<=p.y && cross<0)winding--;
          }
          if(winding!=0)d=-d;
        }
      }
      float t=clamp(0.5f-d/u.v[0].z,0.0f,1.0f),m=t*t*(3-2*t);if(u.v[2].z>0)m=1-m;result=float4(m,m,m,1);
    } else if(mode==5) {
      float x=pixel.r,y=b.read(uint2(pb)).r;int op=int(u.v[0].y);float m=op==0 ? max(x,y) : min(x,op==1 ? 1-y : y);result=float4(m,m,m,1);
    } else if(mode==6) {
      float m=b.read(uint2(pb)).r;if(u.v[0].w>0)m=1-m;result=pixel*(1-u.v[0].z+u.v[0].z*m);
    } else if(mode==7) { result=float4(pixel.a,pixel.a,pixel.a,1); }
    else if(mode==8) { result=float4(linear(straight(pixel),u),1); }
    else if(mode==9) { result.rgb+=pixel.a/1023.0f; }
    else if(mode==10) {
      int radius=int(u.v[0].z);int2 axis=int(u.v[0].y)==0 ? int2(1,0) : int2(0,1);float value=pixel.r;
      for(int i=-radius;i<=radius;i++) {
        int2 q=clamp(pa+axis*i,int2(0),int2(a.get_width()-1,a.get_height()-1));float sample=a.read(uint2(q)).r;
        value=u.v[0].w>0 ? max(value,sample) : min(value,sample);
      }
      result=float4(value,value,value,1);
    } else if(mode==11) {
      float4 after=b.read(uint2(pb));float m=ctex.read(uint2(int2(gid)+r[2].xy)).r;
      if(m==0)result=pixel;
      else if(u.v[0].y>0)result=pixel+m*(after-pixel);
      else { float3 value=straight(pixel)+m*(straight(after)-straight(pixel));result=float4(value*pixel.a,pixel.a); }
    }
    if(mode==12) { float m=ctex.read(uint2(int2(gid)+r[2].xy)).r;result=m==0 ? pixel : b.read(uint2(pb)); }
    if(mode==13) {
      int radius=int(u.v[0].z);int2 axis=int(u.v[0].y)==0 ? int2(1,0) : int2(0,1);result=float4(0);
      for(int i=-radius;i<=radius;i++) {
        int2 q=clamp(pa+axis*i,int2(0),int2(a.get_width()-1,a.get_height()-1));float weight=exp(-(float(i)*float(i))/(2*u.v[1].x*u.v[1].x))*u.v[1].y;
        result+=weight*a.read(uint2(q));
      }
    }
    bool finite=all(isfinite(result));if(!finite) { atomic_fetch_add_explicit(guarded,1,memory_order_relaxed);result=float4(1,0,0,1); }
    out.write(result,gid);
  }
  """
}
