@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import Metal

/// Trace brightness from how many pixels land in a bin (already normalized for frame and panel size).
/// 12/11 (Chris, Astra's note: traces merged into thick bright bands; Final Cut separates faint strands from dense
/// ones): a lone hit used to start at 45% brightness and anything moderately busy hit white, so everything looked
/// equally dense. Now a lone hit starts dim and brightness climbs on a log scale up to `dense`, so faint strands
/// stay faint and busy areas have room to get brighter. Only dense areas run toward white.
/// 12/12 (Chris, side by side with Final Cut on "Does That Make Sense"): retuned with the connected traces to 12% / 20 /
/// gamma 1.1 so the parade matches Final Cut's. Luma (Chris 12/12: 'still milky in the middle') has its own curve: lone
/// hits at 3% and gamma 2.2, so faint overlap stays near black and only real threads light up.
public enum ScopeIntensity {
  public static let singleHit: Float = ScopeLook.tune(0, 0.12)
  public static let dense: Float = ScopeLook.tune(1, 20)
  public static let gamma: Float = ScopeLook.tune(2, 1.1)
  public static func brightness(_ hits: Float) -> Float {
    hits > 0 ? min(1, singleHit + (1 - singleHit) * pow(min(1, log(1 + hits) / log(1 + dense)), gamma)) : 0
  }
}
/// 12/12 trace colours (Chris: Final Cut's luma carries a faint colour of what made it; its parade reads lighter).
/// EDITBETTER_SCOPE_TUNE="floor,dense,gamma,lumaTint,whiteFrom" overrides for offline tuning only (scopeshot).
public enum ScopeLook {
  static let overrides: [Float] = (ProcessInfo.processInfo.environment["EDITBETTER_SCOPE_TUNE"] ?? "").split(separator: ",", omittingEmptySubsequences: false).map { Float($0) ?? .nan }
  static func tune(_ i: Int, _ fallback: Float) -> Float { i < overrides.count && !overrides[i].isNaN ? overrides[i] : fallback }
  public static let lumaTint: Float = tune(3, 0.45)
  public static let whiteFrom: Float = tune(4, 0.7)
  static let traceRows = Int(tune(5, 240))
  static let lumaDense: Float = tune(6, 1)
  static let lumaFloor: Float = tune(7, 0.03)
  static let lumaGamma: Float = tune(8, 2.2)
  static let red = "1.0,0.32,0.32", green = "0.38,1.0,0.42", blue = "0.45,0.55,1.0"
}
public enum ScopeMode: String, CaseIterable, Sendable {
  case paradeLuma, parade, luma, vectorscope
  public var title: String {
    switch self {
    case .paradeLuma: return "RGB Parade + Luma"
    case .parade: return "RGB Parade"
    case .luma: return "Luma Waveform"
    case .vectorscope: return "Vectorscope"
    }
  }
}
public struct ScopeHistogram: Sendable {
  public var columns: Int, rows: Int, vectorSide: Int, bins: [UInt32]
  public init(columns: Int, rows: Int, vectorSide: Int, bins: [UInt32]) {
    self.columns = columns
    self.rows = rows
    self.vectorSide = vectorSide
    self.bins = bins
  }
  public func value(channel: Int, column: Int, ire: Double) -> UInt32 {
    let row = max(0, min(rows - 1, Int(((ire + 20) / 140 * Double(rows - 1)).rounded())))
    return bins[channel * columns * rows + row * columns + min(columns - 1, max(0, column))]
  }
  public func hits(channel: Int, column: Int, ire: Double, tolerance: Double = 0.25) -> UInt32 {
    let low = max(0, Int(ceil((ire - tolerance + 20) / 140 * Double(rows - 1))))
    let high = min(rows - 1, Int(floor((ire + tolerance + 20) / 140 * Double(rows - 1))))
    guard low <= high else { return 0 }
    return (low...high).reduce(0) {
      $0 + bins[channel * columns * rows + $1 * columns + max(0, min(columns - 1, column))]
    }
  }
  public static let targets: [(String, Double, Double)] = [
    ("R", -0.114572, 0.5), ("Mg", 0.385428, 0.454153), ("B", 0.5, -0.045847),
    ("Cy", 0.114572, -0.5), ("G", -0.385428, -0.454153), ("Yl", -0.5, 0.045847),
  ]
}
extension ScopeHistogram {
  public static let targets75 = targets.map { ($0.0 + " 75%", $0.1*0.75, $0.2*0.75) }
}
public struct ScopeFrame: @unchecked Sendable {
  public var parade: CGImage, luma: CGImage, vectorscope: CGImage, histogram: ScopeHistogram,
    gpuMS: Double
  public var summary: ScopeSummary? = nil
  public var totalMS: Double = 0
  public var inputIdentity:UInt = 0
}
/// Retained, read-only input and command-owned outputs, inspected only after
/// GPU completion. The pixel-buffer pool cannot recycle them while retained.
/// SCOPE-RACE: owns the texture cache too, and the source texture is always
/// finalised while that cache is alive (never by the closure's capture teardown).
private final class ScopeResources: @unchecked Sendable {
  var source: ScopeSourceBox?
  let cache: CVMetalTextureCache, pixel: CVPixelBuffer
  let textures: [MTLTexture], bins: MTLBuffer, measurements: MTLBuffer, partials: MTLBuffer, groups: Int
  init(source: ScopeSourceBox, cache: CVMetalTextureCache, pixel: CVPixelBuffer, textures: [MTLTexture], bins: MTLBuffer, measurements: MTLBuffer, partials: MTLBuffer, groups: Int) {
    self.source = source; self.cache = cache; self.pixel = pixel; self.textures = textures
    self.bins = bins; self.measurements = measurements; self.partials = partials; self.groups = groups
  }
  deinit { withExtendedLifetime(cache) { source = nil } }
}
/// The one owner of a scope frame's CVMetalTexture; its deinit is the texture's release.
private final class ScopeSourceBox: @unchecked Sendable {
  private(set) var texture: CVMetalTexture?
  init(taking made: inout CVMetalTexture?) { texture = made; made = nil; MetalScopes.sourceHookForChecks?(.created) }
  deinit { texture = nil; MetalScopes.sourceHookForChecks?(.finalized) }
}
/// Check-only observation of the scope source texture's life (SCOPE-RACE SR-1). Never set by the app.
public enum ScopeSourceEventForChecks: Sendable { case created, finalized, completing(sourceAlive: Bool) }
extension MetalScopes {
  private static let hookLock = NSLock()
  nonisolated(unsafe) private static var hook: (@Sendable (ScopeSourceEventForChecks) -> Void)?
  public static var sourceHookForChecks: (@Sendable (ScopeSourceEventForChecks) -> Void)? {
    get { hookLock.withLock { hook } }
    set { hookLock.withLock { hook = newValue } }
  }
}
private struct ScopeParameters {
  var cols: UInt32, rows: UInt32, side: UInt32, mode: UInt32
  var waveNorm: Float, vectorNorm: Float
  var x0: UInt32, y0: UInt32, x1: UInt32, y1: UInt32
  var groupsX: UInt32, measurementOnly: UInt32
}
/// One optional frame in flight. GPU work is never waited for by playback or UI;
/// incoming scope frames drop while busy. No video-frame ownership is changed.
public final class MetalScopes: @unchecked Sendable {
  private let device: MTLDevice, queue: MTLCommandQueue, histogram: MTLComputePipelineState,
    density: MTLComputePipelineState, halo: MTLComputePipelineState
  private var cache: CVMetalTextureCache!
  private let lock = NSLock()
  private var busy = false
  private var imagePool: CVPixelBufferPool?, imagePoolSize = CGSize.zero
  public private(set) var dropped = 0
  public init() throws {
    guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else {
      throw RenderError.noMetal
    }
    device = d
    queue = q
    queue.label = "Optional scopes"
    let code = """
      #include <metal_stdlib>
      using namespace metal;
      struct P { uint cols,rows,side,mode; float waveNorm,vectorNorm; uint x0,y0,x1,y1,groupsX,measurementOnly; };
      struct Measure { float4 sum,low,high,vector1,vector2,band0,band1,band2,hue0,hue1,hue2; };
      kernel void bins(texture2d<float,access::read> image [[texture(0)]],device atomic_uint *h [[buffer(0)]],constant P& p [[buffer(1)]],device atomic_uint *numbers [[buffer(2)]],device Measure *partial [[buffer(3)]],device atomic_uint *t [[buffer(4)]],uint2 pos [[thread_position_in_grid]],uint tid [[thread_index_in_threadgroup]],uint2 group [[threadgroup_position_in_grid]]) {
        threadgroup float4 sums[128], lows[128], highs[128], vectors1[128], vectors2[128], bands0[128], bands1[128], bands2[128];
        threadgroup atomic_uint hues[12];
        if(tid<12) atomic_store_explicit(hues+tid,0,memory_order_relaxed);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        bool valid=pos.x<image.get_width()&&pos.y<image.get_height();
        bool display=valid&&p.measurementOnly==0&&pos.x>=p.x0&&pos.y>=p.y0&&pos.x<p.x1&&pos.y<p.y1;
        float4 v=0; float cb=0,cr=0,chroma=0;
        if(valid) {
          float3 rgb=image.read(pos).rgb;
          v=float4(rgb,dot(rgb,float3(0.2126,0.7152,0.0722)));
          if(!all(isfinite(v))) { atomic_fetch_add_explicit(numbers+114742,1,memory_order_relaxed); valid=false; v=0; rgb=0; }
          if(valid) {
          uint x=p.x0==0&&p.x1==image.get_width() ? min(p.cols-1,pos.x*p.cols/image.get_width()) : min(p.cols-1,(pos.x-p.x0)*(p.cols-1)/max(1u,p.x1-p.x0-1)), n=p.cols*p.rows;
          for(uint k=0;k<4;k++) {
            uint y=uint(round(clamp((v[k]+0.2)/1.4,0.0,1.0)*float(p.rows-1)));
            if(display) atomic_fetch_add_explicit(h+k*n+y*p.cols+x,1,memory_order_relaxed);
            device atomic_uint *m=numbers+k*8198;
            uint bin=v[k]<-1.0 ? 8192 : v[k]>4.0 ? 8193 : min(8191u,uint((v[k]+1.0)/5.0*8192.0));
            atomic_fetch_add_explicit(m+bin,1,memory_order_relaxed);
            atomic_fetch_add_explicit(m+8194,1,memory_order_relaxed);
            if(v[k]<0) atomic_fetch_add_explicit(m+8195,1,memory_order_relaxed);
            if(v[k]>1) atomic_fetch_add_explicit(m+8196,1,memory_order_relaxed);
            if(v[k]>1.05) atomic_fetch_add_explicit(m+8197,1,memory_order_relaxed);
          }
          // 12/12 (Chris: Final Cut's scopes are threads, ours were smoke): what the panel DRAWS comes from `t`, where each
          // pixel is joined to its left neighbour like Final Cut's trace, so a jump (a caption edge, a shoulder against the
          // wall) is a thin line instead of two unconnected dots. `h` keeps the plain per-pixel counts for measurements.
          // Luma also sums each pixel's colour so its trace can carry a faint tint of what made it.
          // Like Final Cut, the drawn trace follows a few hundred scan lines rather than every one of a 6K frame's ~4,000,
          // so separate threads stay visible instead of piling into haze; each counts for the rows it stands for.
          uint rowStep=max(1u,image.get_height()/\(ScopeLook.traceRows)u);
          if(display&&pos.y%rowStep==0) {
            float3 lrgb=pos.x>p.x0 ? image.read(uint2(pos.x-1,pos.y)).rgb : rgb;
            float4 lv=float4(lrgb,dot(lrgb,float3(0.2126,0.7152,0.0722)));
            if(!all(isfinite(lv))) lv=v;
            uint3 tint=uint3(round(clamp(rgb,0.0,1.0)*255.0));
            for(uint k=0;k<4;k++) {
              int y=int(round(clamp((v[k]+0.2)/1.4,0.0,1.0)*float(p.rows-1))), ly=int(round(clamp((lv[k]+0.2)/1.4,0.0,1.0)*float(p.rows-1)));
              int span=abs(ly-y), dir=ly>y ? 1 : -1, step=max(1,(span+383)/384);
              for(int s=0;s==0||s<span;s+=step) {
                uint at=k*n+uint(y+dir*s)*p.cols+x;
                atomic_fetch_add_explicit(t+at,rowStep,memory_order_relaxed);
                if(k==3) { uint c=4*n+(at-3*n)*3; atomic_fetch_add_explicit(t+c,tint.r*rowStep,memory_order_relaxed); atomic_fetch_add_explicit(t+c+1,tint.g*rowStep,memory_order_relaxed); atomic_fetch_add_explicit(t+c+2,tint.b*rowStep,memory_order_relaxed); }
              }
            }
          }
          cb=(rgb.b-v.w)/1.8556; cr=(rgb.r-v.w)/1.5748; chroma=length(float2(cb,cr));
          uint vx=uint(round(clamp((cb+0.6)/1.2,0.0,1.0)*float(p.side-1))),vy=uint(round(clamp((cr+0.6)/1.2,0.0,1.0)*float(p.side-1)));
          if(display) atomic_fetch_add_explicit(h+4*n+vy*p.side+vx,1,memory_order_relaxed);
          uint col=min(7u,pos.x*8/image.get_width()); device atomic_uint *column=numbers+32792+col*8195;
          uint ybin=v.w<-1.0 ? 8192 : v.w>4.0 ? 8193 : min(8191u,uint((v.w+1.0)/5.0*8192.0));
          atomic_fetch_add_explicit(column+ybin,1,memory_order_relaxed); atomic_fetch_add_explicit(column+8194,1,memory_order_relaxed);
          uint cbin=chroma>=16 ? 16384 : min(16383u,uint(chroma/16.0*16384.0));
          atomic_fetch_add_explicit(numbers+98352+cbin,1,memory_order_relaxed);
          if(any(rgb<float3(-0.05))||any(rgb>float3(1.05))) atomic_fetch_add_explicit(numbers+114743,1,memory_order_relaxed);
          if(chroma>=0.02) { float a=atan2(cr,cb); if(a<0) a+=2*M_PI_F; uint bin=min(11u,uint(a/(2*M_PI_F)*12)); atomic_fetch_add_explicit(hues+bin,uint(round(min(chroma,100.0)*65536)),memory_order_relaxed); }
          }
        }
        sums[tid]=valid?v:float4(0); lows[tid]=valid?v:float4(INFINITY); highs[tid]=valid?v:float4(-INFINITY);
        vectors1[tid]=float4(cb,cr,cb*cb,cr*cr); vectors2[tid]=float4(cb*cr,chroma,valid?chroma:INFINITY,valid?chroma:-INFINITY);
        float4 band=valid?float4(v.rgb,1):float4(0);
        bands0[tid]=valid&&v.w>=0&&v.w<=0.2?band:float4(0);
        bands1[tid]=valid&&v.w>=0.35&&v.w<=0.65?band:float4(0);
        bands2[tid]=valid&&v.w>=0.8&&v.w<=1?band:float4(0);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for(uint stride=64;stride>0;stride/=2) {
          if(tid<stride) { sums[tid]+=sums[tid+stride]; lows[tid]=min(lows[tid],lows[tid+stride]); highs[tid]=max(highs[tid],highs[tid+stride]); vectors1[tid]+=vectors1[tid+stride]; vectors2[tid].xy+=vectors2[tid+stride].xy; vectors2[tid].z=min(vectors2[tid].z,vectors2[tid+stride].z); vectors2[tid].w=max(vectors2[tid].w,vectors2[tid+stride].w);
            bands0[tid]+=bands0[tid+stride]; bands1[tid]+=bands1[tid+stride]; bands2[tid]+=bands2[tid+stride]; }
          threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        if(tid==0) { Measure m; m.sum=sums[0]; m.low=lows[0]; m.high=highs[0]; m.vector1=vectors1[0]; m.vector2=vectors2[0]; m.band0=bands0[0]; m.band1=bands1[0]; m.band2=bands2[0];
          float hue[12]; for(uint k=0;k<12;k++) hue[k]=float(atomic_load_explicit(hues+k,memory_order_relaxed))/65536.0;
          m.hue0=float4(hue[0],hue[1],hue[2],hue[3]); m.hue1=float4(hue[4],hue[5],hue[6],hue[7]); m.hue2=float4(hue[8],hue[9],hue[10],hue[11]); partial[group.y*p.groupsX+group.x]=m; }
      }
      kernel void glow(device const uint *h [[buffer(0)]],constant P& p [[buffer(1)]],device const uint *t [[buffer(2)]],texture2d<float,access::write> out [[texture(0)]],uint2 xy [[thread_position_in_grid]]) {
        if(xy.x>=out.get_width()||xy.y>=out.get_height())return;
        float count=0;float3 hue=float3(1.0,0.98,0.97);
        if(p.mode==2){uint x=min(p.side-1,xy.x*p.side/out.get_width()),y=min(p.side-1,(out.get_height()-1-xy.y)*p.side/out.get_height());count=h[4*p.cols*p.rows+y*p.side+x];hue=float3(0.45,0.75,1.0);}
        else {
          uint channel=p.mode==0 ? min(2u,xy.x*3/out.get_width()) : 3;
          float local=p.mode==0 ? float(xy.x%(out.get_width()/3))/float(max(1u,out.get_width()/3-1)) : float(xy.x)/float(max(1u,out.get_width()-1));
          // 12/11: bins span the panel's full width (luma used to get a third of it, so it looked blocky); each output
          // pixel takes the strongest bin it covers, so the parade's narrower thirds never drop a thin trace.
          uint span=p.mode==0 ? max(1u,out.get_width()/3) : out.get_width();
          float rx=local*float(p.cols-1), xfoot=max(1.0,float(p.cols-1)/float(max(1u,span-1)));
          uint xFirst=uint(max(0.0,floor(rx-xfoot*0.5+0.5))), xLast=min(p.cols-1,uint(max(0.0,floor(rx+xfoot*0.5))));
          float ry=float(out.get_height()-1-xy.y)/float(max(1u,out.get_height()-1))*float(p.rows-1);
          // Resolve every histogram bin covered by this Retina output row.
          // Sampling only two bins can erase a one-bin trace when downscaling.
          // 12/12: only the bins this output pixel really covers (the old ±1 bin smear and halo made traces soft).
          float footprint=max(1.0,float(p.rows-1)/float(max(1u,out.get_height()-1)));
          uint first=uint(max(0.0,floor(ry-footprint*0.5+0.5)));
          uint last=min(p.rows-1,uint(max(float(first),floor(ry+footprint*0.5))));
          uint best=0;
          for(uint y=first;y<=last;y++) for(uint x=xFirst;x<=xLast;x++) {
            uint at=channel*p.cols*p.rows+y*p.cols+x; float c=float(t[at]); if(c>count) { count=c; best=at; }
          }
          if(p.mode==0)hue=channel==0 ? float3(\(ScopeLook.red)) : channel==1 ? float3(\(ScopeLook.green)) : float3(\(ScopeLook.blue));
          else if(count>0) {
            uint c=4*p.cols*p.rows+(best-3*p.cols*p.rows)*3;
            float3 mean=float3(t[c],t[c+1],t[c+2])/(count*255.0);
            float level=max(1e-3,max(mean.r,max(mean.g,mean.b)));
            hue=mix(float3(1),mean/level,\(ScopeLook.lumaTint));
          }
        }
        count*=p.mode==2 ? p.vectorNorm : p.waveNorm;
        // The vectorscope keeps the 12/11 curve; parade and luma use the 12/12 Final Cut-matched one (luma a little gentler).
        float floor0=p.mode==2 ? 0.18 : p.mode==1 ? \(ScopeLook.lumaFloor) : \(ScopeIntensity.singleHit), dense=p.mode==2 ? 80.0 : p.mode==1 ? \(ScopeIntensity.dense*ScopeLook.lumaDense) : \(ScopeIntensity.dense), gamma=p.mode==2 ? 0.75 : p.mode==1 ? \(ScopeLook.lumaGamma) : \(ScopeIntensity.gamma);
        float brightness=count>0 ? min(1.0,floor0+(1.0-floor0)*pow(min(1.0,log(1+count)/log(1.0+dense)),gamma)) : 0;
        float core=smoothstep(p.mode==2 ? 0.86 : \(ScopeLook.whiteFrom),1.0,brightness);
        out.write(float4(mix(hue,float3(1),core)*brightness,1),xy);
      }
      kernel void halo(texture2d<float,access::read> core [[texture(0)]],texture2d<float,access::write> out [[texture(1)]],uint2 xy [[thread_position_in_grid]]) {
        if(xy.x>=out.get_width()||xy.y>=out.get_height())return;
        float3 soft=0;
        for(int y=-1;y<=1;y++)for(int x=-1;x<=1;x++){
          uint2 at=uint2(clamp(int2(xy)+int2(x,y),int2(0),int2(int(core.get_width())-1,int(core.get_height())-1)));
          soft+=core.read(at).rgb;
        }
        out.write(float4(max(core.read(xy).rgb,soft*(0.18/9.0)),1),xy);
      }
      """
    let lib = try d.makeLibrary(source: code, options: nil)
    histogram = try d.makeComputePipelineState(function: lib.makeFunction(name: "bins")!)
    density = try d.makeComputePipelineState(function: lib.makeFunction(name: "glow")!)
    halo = try d.makeComputePipelineState(function: lib.makeFunction(name: "halo")!)
    CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, d, nil, &cache)
  }
  public func submit(
    image: CGImage, columns: Int, height: Int,
    completion: @escaping @Sendable (Result<ScopeFrame, Error>) -> Void
  ) {
    guard
      lock.withLock({
        if busy {
          dropped += 1
          return false
        }
        busy = true
        return true
      })
    else { return }
    Task.detached(priority: .utility) {
      do {
        var pixel: CVPixelBuffer?
        if self.imagePool == nil
          || self.imagePoolSize != CGSize(width: image.width, height: image.height)
        {
          guard
            CVPixelBufferPoolCreate(
              kCFAllocatorDefault, nil,
              [
                kCVPixelBufferWidthKey: image.width, kCVPixelBufferHeightKey: image.height,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_64RGBAHalf,
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:],
              ]
                as CFDictionary, &self.imagePool) == kCVReturnSuccess
          else { throw RenderError.missingFrame }
          self.imagePoolSize = CGSize(width: image.width, height: image.height)
        }
        guard
          CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, self.imagePool!, &pixel)
            == kCVReturnSuccess, let pixel
        else { throw RenderError.missingFrame }
        let engine = try MetalFrameEngine.shared()
        MetalFrameEngine.tag(pixel)
        engine.context.render(
          CIImage(cgImage: image), to: pixel,
          bounds: CGRect(x: 0, y: 0, width: image.width, height: image.height),
          colorSpace: engine.colorSpace)
        _ = self.submit(
          pixel, columns: columns, height: height, reserved: true, completion: completion)
      } catch {
        self.lock.withLock { self.busy = false }
        completion(.failure(error))
      }
    }
  }
  @discardableResult public func submit(
    _ pixel: CVPixelBuffer, columns: Int, height: Int, reserved: Bool = false,
    completion: @escaping @Sendable (Result<ScopeFrame, Error>) -> Void
  ) -> Bool {
    process(pixel,columns:columns,height:height,reserved:reserved,followViewRegion:true,region:nil,measurementOnly:false,frame:.init(),completion:completion)
  }
  /// Measurement shares the bins/reduction dispatch, but does not allocate or
  /// read back the three density images and never inherits the view's region.
  public func measure(_ pixel:CVPixelBuffer,frame:ScopeSummary.Frame = .init(),region:ScopeRegion? = nil) async throws -> ScopeSummary {
    try await withCheckedThrowingContinuation { continuation in
      let accepted=process(pixel,columns:16,height:64,reserved:false,followViewRegion:false,region:region,measurementOnly:true,frame:frame) { result in
        continuation.resume(with:result.flatMap { scope in
          scope.summary.map { .success($0) } ?? .failure(RenderError.missingFrame)
        })
      }
      if !accepted { continuation.resume(throwing:ScopeMeasureError.busy) }
    }
  }
  @discardableResult private func process(_ pixel:CVPixelBuffer,columns:Int,height:Int,reserved:Bool,followViewRegion:Bool,region requestedRegion:ScopeRegion?,measurementOnly:Bool,frame:ScopeSummary.Frame,completion:@escaping @Sendable (Result<ScopeFrame,Error>)->Void) -> Bool {
    guard
      reserved
        || lock.withLock({
          if busy {
            dropped += 1
            return false
          }
          busy = true
          return true
        })
    else { return false }
    do {
      let began = ContinuousClock.now
      let cols = max(16, min(1024, columns))  // 12/11: was 512, which blurred traces on a wide panel
      let rows = 1025
      let side = 512
      var made: CVMetalTexture?
      guard
        CVMetalTextureCacheCreateTextureFromImage(
          kCFAllocatorDefault, cache, pixel, nil, CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_128RGBAFloat ? .rgba32Float : .rgba16Float, CVPixelBufferGetWidth(pixel),
          CVPixelBufferGetHeight(pixel), 0, &made) == kCVReturnSuccess, made != nil
      else { throw RenderError.missingFrame }
      let source = ScopeSourceBox(taking: &made)
      guard let texture = source.texture.flatMap(CVMetalTextureGetTexture) else { throw RenderError.missingFrame }
      let buffer = device.makeBuffer(
        length: measurementOnly ? 4 : (cols * rows * 4 + side * side) * 4, options: .storageModeShared)!
      let groupsX=(texture.width+15)/16, groupsY=(texture.height+7)/8
      let measurements=device.makeBuffer(length:114744*4,options:.storageModeShared)!
      let trace=device.makeBuffer(length:measurementOnly ? 4 : cols*rows*7*4,options:.storageModePrivate)!
      let partials=device.makeBuffer(length:groupsX*groupsY*176,options:.storageModeShared)!
      let cb = queue.makeCommandBuffer()!
      let clear = cb.makeBlitCommandEncoder()!
      clear.fill(buffer: buffer, range: 0..<buffer.length, value: 0)
      clear.fill(buffer:measurements,range:0..<measurements.length,value:0)
      clear.fill(buffer:trace,range:0..<trace.length,value:0)
      clear.endEncoding()
      let regionSnapshot = ScopeRegionStore.shared.snapshot
      let region = followViewRegion ? regionSnapshot.region : requestedRegion
      let x0 = region.map { Int(ceil($0.x0*Double(texture.width)-0.5)) } ?? 0
      let y0 = region.map { Int(ceil($0.y0*Double(texture.height)-0.5)) } ?? 0
      let x1 = region.map { Int(ceil($0.x1*Double(texture.width)-0.5)) } ?? texture.width
      let y1 = region.map { Int(ceil($0.y1*Double(texture.height)-0.5)) } ?? texture.height
      let pixels = Float(max(1,(x1-x0)*(y1-y0)))
      var p = ScopeParameters(
        cols: UInt32(cols), rows: UInt32(rows), side: UInt32(side), mode: 0,
        waveNorm: 1200 * Float(cols) / max(1, pixels), vectorNorm: 72000 / max(1, pixels), x0: UInt32(max(0,x0)), y0: UInt32(max(0,y0)), x1: UInt32(max(0,x1)), y1: UInt32(max(0,y1)), groupsX:UInt32(groupsX), measurementOnly:measurementOnly ? 1 : 0)
      let e = cb.makeComputeCommandEncoder()!
      e.setComputePipelineState(histogram)
      e.setTexture(texture, index: 0)
      e.setBuffer(buffer, offset: 0, index: 0)
      e.setBytes(&p, length: MemoryLayout<ScopeParameters>.size, index: 1)
      e.setBuffer(measurements,offset:0,index:2)
      e.setBuffer(partials,offset:0,index:3)
      e.setBuffer(trace,offset:0,index:4)
      e.dispatchThreadgroups(
        MTLSize(width: groupsX, height: groupsY, depth: 1),
        threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
      e.endEncoding()
      var targets: [MTLTexture] = []
      for mode in 0..<(measurementOnly ? 0 : 3) {
        let width = mode == 0 ? cols * 3 : (mode == 2 ? side : cols * 3)
        let h = mode == 2 ? side : max(64, height)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
          pixelFormat: .rgba8Unorm, width: width, height: h, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = [.shaderWrite, .shaderRead]
        let out = device.makeTexture(descriptor: desc)!
        p.mode = UInt32(mode)
        let encoder = cb.makeComputeCommandEncoder()!
        encoder.setComputePipelineState(density)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.setBytes(&p, length: MemoryLayout<ScopeParameters>.size, index: 1)
        encoder.setBuffer(trace, offset: 0, index: 2)
        encoder.setTexture(out, index: 0)
        encoder.dispatchThreads(
          MTLSize(width: width, height: h, depth: 1),
          threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
        encoder.endEncoding()
        // 12/12: no halo pass; Final Cut's traces are one pixel sharp.
        targets.append(out)
      }
      let resources = ScopeResources(source: source, cache: cache, pixel: pixel, textures: targets, bins: buffer, measurements:measurements, partials:partials, groups:groupsX*groupsY)
      cb.addCompletedHandler { [self, resources] cb in
        var retryRegion=false
        var delivered:Result<ScopeFrame,Error>?
        defer {
          // Release the texture HERE, on the Metal thread while self (and its cache) is alive,
          // before the caller can resume and drop the last MetalScopes (SCOPE-RACE).
          resources.source = nil
          CVMetalTextureCacheFlush(cache, 0)
          if retryRegion {
            // Keep ownership across retries; no intervening refresh can steal
            // the slot and strand the accepted caller's continuation.
            self.process(resources.pixel,columns:columns,height:height,reserved:true,followViewRegion:followViewRegion,region:requestedRegion,measurementOnly:measurementOnly,frame:frame,completion:completion)
          } else {
            lock.withLock { busy = false }
            MetalScopes.sourceHookForChecks?(.completing(sourceAlive: resources.source != nil))
            completion(delivered ?? .failure(RenderError.missingFrame))
          }
        }
        do {
          if let error = cb.error { throw error }
          if followViewRegion && ScopeRegionStore.shared.generation != regionSnapshot.generation { retryRegion=true; return }
          var images = try resources.textures.map { t -> CGImage in
            var bytes = [UInt8](repeating: 0, count: t.width * t.height * 4)
            t.getBytes(
              &bytes, bytesPerRow: t.width * 4, from: MTLRegionMake2D(0, 0, t.width, t.height),
              mipmapLevel: 0)
            let provider = CGDataProvider(data: Data(bytes) as CFData)!
            guard
              let image = CGImage(
                width: t.width, height: t.height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: t.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            else { throw RenderError.missingFrame }
            return image
          }
          if measurementOnly {
            let provider=CGDataProvider(data:Data([0,0,0,255]) as CFData)!
            guard let empty=CGImage(width:1,height:1,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent) else { throw RenderError.missingFrame }
            images=[empty,empty,empty]
          }
          let ptr = resources.bins.contents().bindMemory(
            to: UInt32.self,
            capacity: resources.bins.length / 4)
          let bins = Array(UnsafeBufferPointer(start: ptr, count: resources.bins.length / 4))
          let m=resources.measurements.contents().assumingMemoryBound(to:UInt32.self)
          let partial=resources.partials.contents().assumingMemoryBound(to:Float.self)
          var channels=[ScopeMeasure.GPUChannel]()
          for k in 0..<4 {
            var sum=0.0,low=Double.infinity,high = -Double.infinity
            for group in 0..<resources.groups { sum += Double(partial[group*44+k]); low=min(low,Double(partial[group*44+4+k])); high=max(high,Double(partial[group*44+8+k])) }
            let ptr=m.advanced(by:k*8198)
            channels.append(.init(bins:Array(UnsafeBufferPointer(start:ptr,count:8192)),count:Int(ptr[8194]),sum:sum,low:low,high:high,under:Int(ptr[8192]),over:Int(ptr[8193]),below:Int(ptr[8195]),above:Int(ptr[8196]),above105:Int(ptr[8197])))
          }
          var sumCb=0.0,sumCr=0.0
          for group in 0..<resources.groups { sumCb += Double(partial[group*44+12]); sumCr += Double(partial[group*44+13]) }
          guard m[114742] == 0 else { throw ScopeMeasureError.internalNonfinite }
          var columnChannels=[ScopeMeasure.GPUChannel]()
          for col in 0..<8 {
            let ptr=m.advanced(by:32792+col*8195)
            columnChannels.append(.init(bins:Array(UnsafeBufferPointer(start:ptr,count:8192)),count:Int(ptr[8194]),sum:0,low:channels[3].low,high:channels[3].high,under:Int(ptr[8192]),over:Int(ptr[8193]),below:0,above:0,above105:0))
          }
          var bands=[SIMD4<Double>](repeating:.zero,count:3), hues=[Double](repeating:0,count:12)
          var cLow=Double.infinity,cHigh = -Double.infinity
          for group in 0..<resources.groups {
            cLow=min(cLow,Double(partial[group*44+18])); cHigh=max(cHigh,Double(partial[group*44+19]))
            for band in 0..<3 { for k in 0..<4 { bands[band][k] += Double(partial[group*44+20+band*4+k]) } }
            for k in 0..<12 { hues[k] += Double(partial[group*44+32+k]) }
          }
          let gpu=ScopeMeasure.GPUAccumulators(channels:channels,cb:sumCb,cr:sumCr,columns:columnChannels,bands:bands,hueWeights:hues,chromaBins:Array(UnsafeBufferPointer(start:m.advanced(by:98352),count:16384)),chromaOverflow:Int(m[114736]),chromaLow:cLow,chromaHigh:cHigh,outOfGamut:Int(m[114743]))
          let summary = try ScopeMeasure.summary(resources.pixel, frame:frame, region: region, accumulators:gpu)
          if followViewRegion && ScopeRegionStore.shared.generation != regionSnapshot.generation { retryRegion=true; return }
          let elapsed = began.duration(to: .now)
          delivered = .success(
              ScopeFrame(
                parade: images[0], luma: images[1], vectorscope: images[2],
                histogram: ScopeHistogram(columns: cols, rows: rows, vectorSide: side, bins: bins),
                gpuMS: max(0,cb.gpuEndTime-cb.gpuStartTime)*1000, summary: summary, totalMS: Double(elapsed.components.seconds)*1000+Double(elapsed.components.attoseconds)/1e15, inputIdentity:UInt(bitPattern:Unmanaged.passUnretained(resources.pixel).toOpaque())))
        } catch { delivered = .failure(error) }
      }
      cb.commit()
      return true
    } catch {
      lock.withLock { busy = false }
      completion(.failure(error))
      return true
    }
  }
}
