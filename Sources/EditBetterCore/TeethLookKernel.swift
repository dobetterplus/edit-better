import Foundation
import CoreImage
import Metal

/// Mouth-sized multipass twin of TeethLookMath. CI owns and reuses intermediate surfaces.
public enum TeethLookKernel {
  @_spi(Checks) public nonisolated(unsafe) static var stagesForChecks: ((String,CIImage) -> Void)?
  @_spi(Checks) public static func readForChecks(_ image: CIImage) -> [SIMD4<Float>] {read(image,box:image.extent)}
  private static let readLock=NSLock()
  private nonisolated(unsafe) static var readBuffer: UnsafeMutableRawPointer?
  private nonisolated(unsafe) static var readCapacity=0
  private static let context: CIContext = {
    if let d=MTLCreateSystemDefaultDevice() {return CIContext(mtlDevice:d,options:[.workingColorSpace:NSNull(),.outputColorSpace:NSNull(),.cacheIntermediates:false])}
    return CIContext(options:[.workingColorSpace:NSNull(),.outputColorSpace:NSNull()])
  }()
  private static func read(_ image: CIImage,box: CGRect) -> [SIMD4<Float>] {
    autoreleasepool {readLock.withLock {
      let bytes=Int(box.width*box.height)*16
      if bytes > readCapacity {readBuffer?.deallocate();readBuffer = .allocate(byteCount:bytes,alignment:16);readCapacity=bytes}
      context.render(image,toBitmap:readBuffer!,rowBytes:Int(box.width)*16,bounds:box,format:.RGBAf,colorSpace:nil)
      return Array(UnsafeBufferPointer(start:readBuffer!.assumingMemoryBound(to:SIMD4<Float>.self),count:bytes/16))
    }}
  }
  public static func apply(_ image: CIImage,mask: CIImage,k: TeethLookK,faceHeight: Double,mix: Double=1,gain: Double=1) throws -> CIImage {
    try apply(image,mask:mask,k:k,faceHeight:faceHeight,mix:mix,gain:gain,box:image.extent,logDomain:false,state:ColorKernelRenderState())
  }
  @_spi(Checks) public static func placedForChecks(_ image: CIImage,mask: CIImage,k: TeethLookK,faceHeight: Double,box: CGRect) throws -> CIImage {
    try apply(image,mask:mask,k:k,faceHeight:faceHeight,mix:1,gain:1,box:box,logDomain:false,state:ColorKernelRenderState())
  }
  static func apply(_ image: CIImage,mask: CIImage,k: TeethLookK,faceHeight fh: Double,mix: Double,gain: Double,box: CGRect,logDomain: Bool,state: ColorKernelRenderState) throws -> CIImage {
    try autoreleasepool {
    defer {readLock.withLock {context.clearCaches()}}
    guard gain > 0,mix != 0,!box.isEmpty else {return image}
    var u=[SIMD4<Float>](repeating:.zero,count:12)
    u[0].y=logDomain ? 1 : 0;u[0].z=Float(mix);u[0].w=Float(gain)
    u[1]=SIMD4(Float(k.Yt),Float(k.Ys),Float(k.Ys95),Float(k.h0))
    u[2]=SIMD4(Float(k.cs[0]),Float(k.cs[1]),Float(k.cs[2]),Float(k.s90))
    u[3]=SIMD4(Float(k.ct[0]),Float(k.ct[1]),Float(k.ct[2]),Float(k.nrm))
    u[4]=SIMD4(Float(k.his.hc),Float(k.his.left),Float(k.his.right),Float(k.his.clean_sat))
    u[5]=SIMD4(Float(k.his.stain_sat),Float(k.his.Yclean),Float(k.L90),Float(k.L20))
    func run(_ mode: Float,_ inputs: [CIImage],_ uniforms: [SIMD4<Float>]?=nil,_ taps: [Float]=[]) throws -> CIImage {
      var v=uniforms ?? u;v[0].x=mode
      return try TeethLookProcessor.run(inputs.map {$0.cropped(to:box)},box:box,uniforms:v,taps:taps,state:state)
    }
    func blur(_ input: CIImage,_ sigma: Double,_ radius: Int?=nil) throws -> CIImage {
      let r=radius ?? Int(sigma*3)
      var taps=(-r...r).map {exp(-0.5*Double($0*$0)/(sigma*sigma))};let sum=taps.reduce(0,+);taps=taps.map {$0/sum}
      var result=input
      for axis in 0...1 {var v=u;v[7]=SIMD4(Float(axis),Float(r),0,0);result=try run(8,[result],v,taps.map(Float.init))};return result
    }
    let original=try run(0,[image]),prep=try run(1,[original]),moments=try run(2,[prep,mask])
    stagesForChecks?("original",original);stagesForChecks?("mask",mask.cropped(to:box));stagesForChecks?("prep",prep)
    let local=try blur(moments,max(0.03*fh,2)),base=try blur(moments,max(0.006*fh,1))
    let cleaned=try run(3,[original,prep,mask,local,base]),eplus=try run(4,[original,cleaned])
    stagesForChecks?("cleaned",cleaned);stagesForChecks?("eplus",eplus)
    // Only the two global percentiles cross to CPU; all picture equations and blurs run in Metal.
    let ep=read(eplus,box:box),a=read(original,box:box)
    // Match the full-mask statistics used by the picked look; mode 7 alone
    // keeps the gained mask for the final blend.
    let m=read(mask,box:box).map {gain == 1 ? $0.x : $0.x/Float(gain)}
    let core=m.indices.filter {m[$0] >= 0.9},lr=core.count > 50 ? TeethLookMeasure.percentile(core.map {Double(ep[$0].w)},0.8) : 70
    let cut=core.count > 50 ? TeethLookMeasure.percentile(core.map {Double(a[$0].x)*0.2126+Double(a[$0].y)*0.7152+Double(a[$0].z)*0.0722},0.5) : 0
    u[6]=SIMD4(Float(lr),Float(cut),core.count > 50 ? 1 : 0,0)
    if stagesForChecks != nil {print("REPORT WT-LOOK GPU percentile core=\(core.count) L80=\(lr) Y50=\(cut)")}
    // The median's inclusion set is part of the global statistic. Compare in
    // Double on the captured pixels: Float dot-product ties can otherwise move
    // a blur denominator across 1e-3 and turn a dark gap into a bright one.
    let cleanWeights=Data(m.indices.map {i -> UInt8 in
      let y=Double(a[i].x)*0.2126+Double(a[i].y)*0.7152+Double(a[i].z)*0.0722
      return m[i] >= 0.9 && (core.count <= 50 || y >= cut) ? 255 : 0
    })
    let cleanImage=CIImage(bitmapData:cleanWeights,bytesPerRow:Int(box.width),size:box.size,format:.L8,colorSpace:nil)
      .transformed(by:CGAffineTransform(translationX:box.minX,y:box.minY))
    let floored=try run(5,[eplus]),originalWeights=try run(6,[original,cleanImage])
    stagesForChecks?("floor",floored);stagesForChecks?("weights",originalWeights)
    let originalLocal=try blur(originalWeights,max(0.03*fh,2)),originalBase=try blur(originalWeights,max(0.003*fh,1)),gum=try blur(originalWeights,0.7,1)
    stagesForChecks?("local",originalLocal);stagesForChecks?("base",originalBase);stagesForChecks?("gum",gum)
    let after=try run(7,[image,floored,mask,originalLocal,originalBase,gum])
    stagesForChecks?("after",after)
    // The mouth result already contains the final blend and original alpha.
    // Copy it at integer pixel coordinates: the general mask blend's sampling
    // can interpolate a translated crop on a native 6K canvas.
    var copy=u;copy[0].x=9
    return try TeethLookProcessor.run([image,after],box:image.extent,uniforms:copy,taps:[],state:state,copyBox:box)
    }
  }
}

private final class TeethLookProcessor: CIImageProcessorKernel {
  private final class Handle: NSData {
    let state: ColorKernelRenderState
    private let backing: NSData
    init(_ state: ColorKernelRenderState) {self.state=state;backing=NSData(data:Data(UUID().uuidString.utf8));super.init()}
    override var length: Int {backing.length}
    override var bytes: UnsafeRawPointer {backing.bytes}
    override func copy(with zone: NSZone?=nil) -> Any {self}
    override init(bytes: UnsafeRawPointer?,length: Int) {state=ColorKernelRenderState();backing=NSData(bytes:bytes,length:length);super.init()}
    required init?(coder: NSCoder) {nil}
  }
  override class var outputFormat: CIFormat {.RGBAf}
  override class func formatForInput(at input: Int32) -> CIFormat {.RGBAf}
  override class var synchronizeInputs: Bool {false}
  // SELFTEST HOOK: the export baseline/fail-first restores the former full-plane copy ROI.
  private static let baseExportForChecks=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_EXPFACE_BASE"] == "1"
  override class func roi(forInput input: Int32,arguments: [String:Any]?,outputRect: CGRect) -> CGRect {
    if let copy=arguments?["copyBox"] as? NSValue {
      if input == 1 {return copy.rectValue}
      // Mode 9 reads the untouched picture only at this output tile's coordinates.
      // Asking for the full plane here prevents CI from tiling the upstream face stack.
      if !baseExportForChecks {return outputRect}
    }
    return (arguments?["box"] as? NSValue)?.rectValue ?? outputRect
  }
  static func run(_ inputs: [CIImage],box: CGRect,uniforms: [SIMD4<Float>],taps: [Float],state: ColorKernelRenderState,copyBox: CGRect? = nil) throws -> CIImage {
    guard let device=MTLCreateSystemDefaultDevice() else {throw RenderError.noMetal}
    _=try ColorKernelCompiler.prepare(device,name:"wo11_look",source:metal,scope:.local)
    var arguments:[String:Any]=["u":uniforms.withUnsafeBytes {Data($0)},"taps":(taps.isEmpty ? [Float(1)] : taps).withUnsafeBytes {Data($0)},"box":NSValue(rect:box),"state":Handle(state)]
    if let copyBox {arguments["copyBox"]=NSValue(rect:copyBox)}
    return try apply(withExtent:box,inputs:inputs+[ColorKernelFallback.image(plane:box)],arguments:arguments)
  }
  override class func process(with inputs: [CIImageProcessorInput]?,arguments: [String:Any]?,output: CIImageProcessorOutput) throws {
    guard let inputs,let data=arguments?["u"] as? Data,let taps=arguments?["taps"] as? Data,let h=arguments?["state"] as? Handle else {throw EditError.invalid("teeth look processor inputs")}
    do {
      guard !h.state.failed else {try ColorKernelFallback.copy(inputs.last,to:output);return}
      guard let command=output.metalCommandBuffer,let destination=output.metalTexture else {throw RenderError.noMetal}
      let supplied=Array(inputs.dropLast()),selected=(0..<6).map {$0 < supplied.count ? supplied[$0] : supplied[0]}
      let pipeline=try ColorKernelCompiler.cached(command.device,name:"wo11_look")
      guard let buffer=taps.withUnsafeBytes({command.device.makeBuffer(bytes:$0.baseAddress!,length:$0.count,options:.storageModeShared)}),let encoder=command.makeComputeCommandEncoder() else {throw EditError.invalid("teeth look storage")}
      var regions=[SIMD4<Int32>]()
      for (i,input) in selected.enumerated() {
        guard let texture=input.metalTexture else {throw RenderError.noMetal};encoder.setTexture(texture,index:i)
        regions.append(SIMD4(Int32(output.region.minX-input.region.minX),Int32(input.region.maxY-output.region.maxY),0,0))
      }
      if let copy=(arguments?["copyBox"] as? NSValue)?.rectValue {
        let region=selected[1].region
        regions[2]=SIMD4(Int32(copy.minX-region.minX),Int32(region.maxY-copy.maxY),Int32(copy.width),Int32(copy.height))
      }
      encoder.setTexture(destination,index:6);encoder.setComputePipelineState(pipeline)
      data.withUnsafeBytes {encoder.setBytes($0.baseAddress!,length:$0.count,index:0)}
      regions.withUnsafeBytes {encoder.setBytes($0.baseAddress!,length:$0.count,index:1)}
      encoder.setBuffer(buffer,offset:0,index:2)
      let width=pipeline.threadExecutionWidth,height=max(1,pipeline.maxTotalThreadsPerThreadgroup/width)
      encoder.dispatchThreads(MTLSize(width:destination.width,height:destination.height,depth:1),threadsPerThreadgroup:MTLSize(width:width,height:height,depth:1))
      encoder.endEncoding();ColorKernelDiagnostics.shared.dispatchedOne();h.state.receipts?.dispatched()
      command.addCompletedHandler { command in
        if command.status == .error {h.state.fail(command.error ?? EditError.invalid("teeth look GPU failure"))} else {h.state.succeeded()}
        ColorKernelDiagnostics.shared.completed();h.state.receipts?.completed();withExtendedLifetime((buffer,h)) {}
      }
    } catch {h.state.fail(error);try ColorKernelFallback.copy(inputs.last,to:output)}
  }
  private static let metal="""
  #include <metal_stdlib>
  using namespace metal;
  constant float3 LW=float3(.2126f,.7152f,.0722f);
  float cl(float x){return clamp(x,0.0f,1.0f);}
  float3 clip(float3 x){return clamp(x,0.0f,1.0f);}
  float distanceHue(float a,float b){return fmod(a-b+540.0f,360.0f)-180.0f;}
  float2 hsv(float3 c){float mx=max(c.r,max(c.g,c.b)),mn=min(c.r,min(c.g,c.b)),d=mx-mn,h=0;
    if(d>1e-6f){if(mx==c.r)h=fmod((c.g-c.b)/d+6.0f,6.0f);else if(mx==c.g)h=(c.b-c.r)/d+2;else h=(c.r-c.g)/d+4;h*=60;}
    return float2(h,mx>0?d/max(mx,1e-6f):0);}
  float labf(float x){return x>216.0f/24389.0f?pow(x,1.0f/3.0f):(24389.0f/27.0f*x+16)/116;}
  float invf(float x){float c=x*x*x;return c>216.0f/24389.0f?c:(116*x-16)/(24389.0f/27.0f);}
  float3 lab(float3 rgb){float3 c=pow(clip(rgb),float3(2.4f));float3 xyz=float3(dot(c,float3(.4124564f,.3575761f,.1804375f))/.95047f,dot(c,float3(.2126729f,.7151522f,.0721750f)),dot(c,float3(.0193339f,.1191920f,.9503041f))/1.08883f);
    float3 f=float3(labf(xyz.x),labf(xyz.y),labf(xyz.z));return float3(116*f.y-16,500*(f.x-f.y),200*(f.y-f.z));}
  float3 labinv(float3 l){float fy=(l.x+16)/116;float3 xyz=float3(invf(fy+l.y/500)*.95047f,invf(fy),invf(fy-l.z/200)*1.08883f);
    float3 c=float3(dot(xyz,float3(3.240454836f,-1.53713885f,-.49853155f)),dot(xyz,float3(-.96926639f,1.87601093f,.04155608f)),dot(xyz,float3(.05564342f,-.20402585f,1.05722516f)));
    return pow(clip(c),float3(1.0f/2.4f));}
  float di(float x){return x>.00262409f?(log2(x+.0075f)+7)*.07329248f:x*10.44426855f;}
  float id(float x){return x>.02740668f?exp2(x/.07329248f-7)-.0075f:x/10.44426855f;}
  float3 enc(float3 x){return float3(x.r<0?-di(-x.r):di(x.r),x.g<0?-di(-x.g):di(x.g),x.b<0?-di(-x.b):di(x.b));}
  float3 dec(float3 x){return float3(x.r<0?-id(-x.r):id(x.r),x.g<0?-id(-x.g):id(x.g),x.b<0?-id(-x.b):id(x.b));}
  float band(float h,float hc){float d=abs(distanceHue(h,hc));return d<=20?1:d>=40?0:.5f*(1+cos(M_PI_F*(d-20)/20));}
  int reflect(int i,int n){if(n<=1)return 0;int period=2*n-2,p=i%period;if(p<0)p+=period;return p<n?p:period-p;}
  kernel void wo11_look(texture2d<float,access::read> a [[texture(0)]],texture2d<float,access::read> b [[texture(1)]],texture2d<float,access::read> c [[texture(2)]],texture2d<float,access::read> d [[texture(3)]],texture2d<float,access::read> e [[texture(4)]],texture2d<float,access::read> f [[texture(5)]],texture2d<float,access::write> out [[texture(6)]],constant float4* u [[buffer(0)]],constant int4* r [[buffer(1)]],device const float* taps [[buffer(2)]],uint2 gid [[thread_position_in_grid]]) {
    if(gid.x>=out.get_width()||gid.y>=out.get_height())return;
    int2 pa=int2(gid)+r[0].xy,pb=int2(gid)+r[1].xy,pc=int2(gid)+r[2].xy,pd=int2(gid)+r[3].xy,pe=int2(gid)+r[4].xy,pf=int2(gid)+r[5].xy;
    float4 av=a.read(uint2(pa));int mode=int(u[0].x);
    if(mode==9){int4 box=r[2];float4 value=av;if(pb.x>=box.x&&pb.y>=box.y&&pb.x<box.x+box.z&&pb.y<box.y+box.w)value=b.read(uint2(pb));out.write(value,gid);return;}
    float4 bv=b.read(uint2(pb)),cv=c.read(uint2(pc)),dv=d.read(uint2(pd)),ev=e.read(uint2(pe)),fv=f.read(uint2(pf)),o=av;
    if(mode==0){float3 x=av.a>0?av.rgb/av.a:float3(0);o=float4(u[0].y>0?enc(x):x,1);}
    else if(mode==1){float3 im=av.rgb,l=pow(im,float3(2.4f));float2 h=hsv(im);float sat=hsv(l).y,dh=distanceHue(h.x,u[4].x),bd=.5f*(1+cos(M_PI_F*cl(abs(dh)/(dh<0?u[4].y:u[4].z))));
      float dk=cl(1-dot(im,LW)/max(u[5].y,1e-3f)),fs=u[4].w*(1+.5f*dk),floor=sat>1e-4f?min(fs/max(sat,1e-4f),1.0f):1,rr=max(1-bd,floor),mx=max(l.r,max(l.g,l.b));
      float w=bd*cl((sat-u[4].w)/max(.5f*(u[5].x-u[4].w),1e-3f));o=float4(pow(mx-(mx-l)*rr,float3(1.0f/2.4f)),w);}
    else if(mode==2){float y=dot(av.rgb,LW),cw=bv.r/u[0].w>=.5f&&av.a<.15f?1:0;o=float4(y*cw,cw,y,av.a);}
    else if(mode==3){float y=dot(bv.rgb,LW),yl=dv.g>1e-3f?dv.r/max(dv.g,1e-6f):y,base=ev.b,q=base/max(yl,1e-4f),gate=.5f+.5f*cl((q-.2f)/.25f);
      float target=y+max(0.0f,yl-base)*(.9f*pow(bv.a,.7f))*gate;float3 cleaned=clip(bv.rgb+target-y);o=float4(mix(av.rgb,cleaned,cv.r/u[0].w),1);}
    else if(mode==4){float3 im=av.rgb,clean=bv.rgb;float y=dot(clean,LW),target=min(u[1].x+.035f,u[1].y),dy=y+target-u[1].x;if(dy>u[1].z)dy=u[1].z+(dy-u[1].z)*.3f;
      float shift=cl(y/max(.6f*u[1].x,1e-3f));float3 rgb=clip(dy+(clean-y)+(u[2].rgb-u[3].rgb)*shift);float2 hs=hsv(im);
      float orange=band(hs.x,u[1].w)*cl(hs.y/max(u[2].w,1e-3f)),dark=cl((u[5].z-dot(im,LW))/max(u[5].z-u[5].w,1e-3f)),se=cl(orange*dark/max(u[3].w,1e-4f)),w=.95f*pow(se,.6f)*shift,yo=dot(rgb,LW);float3 co=rgb-yo;rgb=clip(yo+co+(u[2].rgb*shift-co)*w);o=float4(rgb,lab(rgb).x);}
    else if(mode==5){float3 l=lab(av.rgb);float nb=max(l.z,-cl(l.x/u[6].x));o=float4(nb>l.z+1e-6f?labinv(float3(l.x,l.y,nb)):av.rgb,1);}
    else if(mode==6){float y=dot(av.rgb,LW),cw=bv.r>.5f?1:0;float3 l=lab(av.rgb);float h=atan2(l.z,l.y)*180/M_PI_F,cc=length(l.yz),gum=cl((42-h)/12)*(h> -120?1:0)*cl((cc-6)/6);o=float4(y*cw,cw,y,gum);}
    else if(mode==7){float3 im=av.a>0?av.rgb/av.a:float3(0);if(u[0].y>0)im=enc(im);float ya=dot(im,LW),yl=dv.g>1e-3f?dv.r/max(dv.g,1e-6f):ya,q=ev.b/max(yl,1e-4f),gap=1-cl((q-.4f)/.5f),yo=dot(bv.rgb,LW),yn=yo*(1-gap)+ya*gap;float3 ch=(bv.rgb-yo)*(yn/max(yo,1e-4f));ch+=((im-ya)-ch)*(.5f*gap);float m=cv.r*(1-fv.a)*u[0].z;float3 rgb=mix(im,clip(yn+ch),m);if(u[0].y>0)rgb=dec(rgb);o=m>0?float4(rgb*av.a,av.a):av;}
    else if(mode==8){int radius=int(u[7].y),axis=int(u[7].x);o=float4(0);for(int k=-radius;k<=radius;k++){int2 q=pa+(axis==0?int2(k,0):int2(0,k));q=int2(reflect(q.x,a.get_width()),reflect(q.y,a.get_height()));o+=taps[k+radius]*a.read(uint2(q));}}
    out.write(o,gid);
  }
  """
}
