@preconcurrency import AVFoundation
import CoreImage
import Metal
import Foundation

/// Encoder-only Rec.709 RGB -> video-range NV12 (H.264) or P010 (HEVC/ProRes). Compositing stays in the viewer
/// pipeline; quantisation/chroma subsampling happens once at the codec boundary.
public final class ExportSurface {
  private let engine: MetalFrameEngine
  private let queue: MTLCommandQueue, pipeline: MTLComputePipelineState, eightBitPipeline: MTLComputePipelineState
  private var cache: CVMetalTextureCache!, pool: CVPixelBufferPool!, nativePool:CVPixelBufferPool!
  private let nativeSpace:CGColorSpace
  /// Encoder-boundary proof: the fast path binds the retained receipt itself.
  public private(set) var lastConversionUsedFastPath = false
  public private(set) var lastRGBInputIdentity: UInt = 0
  private let options: ExportOptions
  public init(_ options: ExportOptions) throws {
    self.options = options; engine = try MetalFrameEngine.shared(); nativeSpace = try CompositorDisplayImage.native709()
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw RenderError.noMetal }
    self.queue = queue
    let source = """
      #include <metal_stdlib>
      using namespace metal;
      kernel void yuv(texture2d<float,access::read> rgb [[texture(0)]],texture2d<float,access::write> luma [[texture(1)]],texture2d<float,access::write> uv [[texture(2)]],uint2 p [[thread_position_in_grid]]) {
        if(p.x>=rgb.get_width()||p.y>=rgb.get_height())return;
        float3 color=clamp(rgb.read(p).rgb,0.0,1.0);
        float y=dot(color,float3(0.2126,0.7152,0.0722));
        luma.write(float4(round(64+y*876)*64/65535.0),p);
        if((p.x%2)==0 && (p.y%2)==0) {
          float3 mean=0;
          for(uint dy=0;dy<2;dy++) for(uint dx=0;dx<2;dx++) mean+=clamp(rgb.read(min(p+uint2(dx,dy),uint2(rgb.get_width()-1,rgb.get_height()-1))).rgb,0.0,1.0);
          mean*=0.25;
          float cb=dot(mean,float3(-0.114572,-0.385428,0.5));
          float cr=dot(mean,float3(0.5,-0.454153,-0.045847));
          uv.write(float4(round(512+cb*896)*64/65535.0,round(512+cr*896)*64/65535.0,0,1),p/2);
        }
      }
      """
    let eight = source.replacingOccurrences(of:"kernel void yuv(",with:"kernel void yuv8(")
      .replacingOccurrences(of:"round(64+y*876)*64/65535.0",with:"round(16+y*219)/255.0")
      .replacingOccurrences(of:"round(512+cb*896)*64/65535.0",with:"round(128+cb*224)/255.0")
      .replacingOccurrences(of:"round(512+cr*896)*64/65535.0",with:"round(128+cr*224)/255.0")
    let eightKernel = String(eight[eight.range(of:"kernel void yuv8(")!.lowerBound...])
    let library = try device.makeLibrary(source:source+eightKernel,options:nil)
    pipeline = try device.makeComputePipelineState(function:library.makeFunction(name:"yuv")!)
    eightBitPipeline = try device.makeComputePipelineState(function:library.makeFunction(name:"yuv8")!)
    try check(CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache))
    try check(CVPixelBufferPoolCreate(kCFAllocatorDefault,nil,
      [kCVPixelBufferWidthKey:options.encodedWidth,kCVPixelBufferHeightKey:options.encodedHeight,
       kCVPixelBufferPixelFormatTypeKey:kCVPixelFormatType_64RGBAHalf,kCVPixelBufferMetalCompatibilityKey:true,
       kCVPixelBufferIOSurfacePropertiesKey:[:]] as CFDictionary,&nativePool))
    try check(CVPixelBufferPoolCreate(kCFAllocatorDefault, nil,
      [kCVPixelBufferWidthKey: options.encodedWidth, kCVPixelBufferHeightKey: options.encodedHeight,
        kCVPixelBufferPixelFormatTypeKey: options.codec == .h264 ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pool))
  }
  private func check(_ result: CVReturn) throws { if result != kCVReturnSuccess { throw RenderError.missingFrame } }
  public func convert(_ input: CVPixelBuffer) async throws -> CVPixelBuffer {
    guard CVPixelBufferGetPixelFormatType(input) == kCVPixelFormatType_64RGBAHalf else {
      throw EditError.invalid("Encoder requires the compositor's pre-output RGBAHalf receipt")
    }
    var output: CVPixelBuffer?
    try check(CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &output))
    guard let output else { throw RenderError.missingFrame }
    CVBufferRemoveAllAttachments(output); MetalFrameEngine.tag(output)
    CVBufferSetAttachment(output,kCVImageBufferCGColorSpaceKey,nativeSpace,.shouldPropagate)
    guard let extended = CGColorSpaceCreateExtended(nativeSpace) else { throw RenderError.missingFrame }
    let attached = CVBufferCopyAttachment(input,kCVImageBufferCGColorSpaceKey,nil)
    lastConversionUsedFastPath = attached.map { CFEqual($0,extended) } ?? false
    let native: CVPixelBuffer
    if lastConversionUsedFastPath {
      // One native709 receipt: no half-float linearise/re-encode round trip.
      native = input
    } else {
      print("ExportSurface: converting non-native709 receipt to extended native709")
      var converted: CVPixelBuffer?
      try check(CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,nativePool,&converted))
      guard let converted else { throw RenderError.missingFrame }
      CVBufferSetAttachment(converted,kCVImageBufferCGColorSpaceKey,extended,.shouldPropagate)
      engine.context.render(CIImage(cvPixelBuffer:input),to:converted,
        bounds:CGRect(x:0,y:0,width:options.encodedWidth,height:options.encodedHeight),colorSpace:extended)
      native = converted
    }
    lastRGBInputIdentity = UInt(bitPattern:Unmanaged.passUnretained(native).toOpaque())
    var retained: [CVMetalTexture] = []
    func texture(_ pixels: CVPixelBuffer, plane: Int, format: MTLPixelFormat, w: Int, h: Int) throws -> MTLTexture {
      var wrapper: CVMetalTexture?
      try check(CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixels, nil, format, w,h,plane,&wrapper))
      guard let wrapper, let texture = CVMetalTextureGetTexture(wrapper) else { throw RenderError.missingFrame }
      retained.append(wrapper); return texture
    }
    let rgb = try texture(native, plane: 0, format: .rgba16Float, w: options.encodedWidth,h: options.encodedHeight)
    let cb = queue.makeCommandBuffer()!, encoder = cb.makeComputeCommandEncoder()!
    encoder.setTexture(rgb,index:0)
    if options.codec == .h264 {
      let y = try texture(output,plane:0,format:.r8Unorm,w:options.encodedWidth,h:options.encodedHeight)
      let uv = try texture(output,plane:1,format:.rg8Unorm,w:options.encodedWidth/2,h:options.encodedHeight/2)
      encoder.setComputePipelineState(eightBitPipeline); encoder.setTexture(y,index:1); encoder.setTexture(uv,index:2)
    } else {
      let y = try texture(output,plane:0,format:.r16Unorm,w:options.encodedWidth,h:options.encodedHeight)
      let uv = try texture(output,plane:1,format:.rg16Unorm,w:options.encodedWidth/2,h:options.encodedHeight/2)
      encoder.setComputePipelineState(pipeline); encoder.setTexture(y,index:1); encoder.setTexture(uv,index:2)
    }
    encoder.dispatchThreads(MTLSize(width: options.encodedWidth,height: options.encodedHeight,depth: 1),
      threadsPerThreadgroup: MTLSize(width: 16,height: 8,depth: 1)); encoder.endEncoding()
    await withCheckedContinuation { continuation in cb.addCompletedHandler { _ in continuation.resume() }; cb.commit() }
    retained.removeAll(); CVMetalTextureCacheFlush(cache,0)
    if let error = cb.error { throw error }
    try Task.checkCancellation(); return output
  }
}
