import CoreImage
import CoreVideo
import Foundation
import Metal

/// A check-owned ledger retained by one deferred decoder image. Production creates none.
public final class DecoderReceiptGroup: NSObject, @unchecked Sendable {
  public struct Summary: Sendable {
    public let oneRowDispatches: Int, twoRowDispatches: Int
    public let completed: Int, failed: Int, errors: [String], pending: Int
    public func dispatches(chromaRows: Int) -> Int {
      chromaRows == 1 ? oneRowDispatches : chromaRows == 2 ? twoRowDispatches : 0
    }
  }
  private struct Dispatch { let rows: Int; var completed: Bool?; var error: String? }
  private let condition = NSCondition()
  private var nextID: UInt64 = 0
  private var issued: [UInt64: Dispatch] = [:]
  public override init() { super.init() }
  func dispatched(chromaRows: Int) -> UInt64 {
    condition.lock(); defer { condition.unlock() }
    nextID += 1
    issued[nextID] = Dispatch(rows: chromaRows)
    return nextID
  }
  func finished(_ id: UInt64, completed: Bool, error: Error?) {
    condition.lock(); defer { condition.unlock() }
    guard var dispatch = issued[id], dispatch.completed == nil else { return }
    dispatch.completed = completed
    dispatch.error = error.map { String(describing: $0) }
    issued[id] = dispatch
    condition.broadcast()
  }
  /// Call after synchronous image readback has issued all its tiles.
  public func wait(timeout: TimeInterval = 2) -> Summary {
    condition.lock(); defer { condition.unlock() }
    let deadline = Date(timeIntervalSinceNow: timeout)
    while issued.values.contains(where: { $0.completed == nil }) {
      if !condition.wait(until: deadline) { break }
    }
    let values = Array(issued.values)
    return Summary(oneRowDispatches: values.filter { $0.rows == 1 }.count,
      twoRowDispatches: values.filter { $0.rows == 2 }.count,
      completed: values.filter { $0.completed == true }.count,
      failed: values.filter { $0.completed == false }.count,
      errors: issued.sorted { $0.key < $1.key }.compactMap { $0.value.error },
      pending: values.filter { $0.completed == nil }.count)
  }
}

/// Decode directly into Core Image's reusable render storage and command buffer.
/// No private full-frame output allocation, private queue, CPU wait or readback.
/// Source plane row zero is TOP. The processor region is in Core Image's bottom-left space,
/// but the output Metal texture's row zero is the TOP of that region (measured 10/3 on host:
/// region y 60..100 of a 100-row image -> texture row 0 = image row y 99). So texture row r
/// reads source row (sourceHeight - region.maxY + r); no extra vertical flip.
final class LogCodeDecoder: CIImageProcessorKernel {
  private final class SourceFrame: NSObject {
    let buffer: CVPixelBuffer
    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
  }
  private struct Parameters {
    var yLow: Float, yRange: Float, cMid: Float, cRange: Float, kr: Float, kb: Float
    var level: Float, wordDivisor: Float
    var originX: Int32, originY: Int32, sourceHeight: Int32, reconstruct: Int32
    var chromaX: Float, chromaY: Float, chromaRows: Float, pad1: Float = 0
  }
  private final class Resources: @unchecked Sendable {
    let pipeline: MTLComputePipelineState, cache: CVMetalTextureCache
    init(_ device: MTLDevice) throws {
      let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct P { float yLow,yRange,cMid,cRange,kr,kb,level,wordDivisor; int originX,originY,sourceHeight,reconstruct; float chromaX,chromaY,chromaRows,pad1; };
        float unpack(float x,constant P& p) {
          float word=floor(x*p.level+0.5f);
          if(p.wordDivisor==64)word=float(uint(word)&0xffc0u);
          return floor(word/p.wordDivisor+0.5f);
        }
        float2 chroma(texture2d<float,access::read> uv,int2 xy,constant P& p) {
          xy=clamp(xy,int2(0),int2(uv.get_width()-1,uv.get_height()-1));
          float2 v=uv.read(uint2(xy)).rg;return float2(unpack(v.x,p),unpack(v.y,p));
        }
        kernel void codes(texture2d<float,access::read> y [[texture(0)]],texture2d<float,access::read> uv [[texture(1)]],texture2d<float,access::write> rgb [[texture(2)]],constant P& p [[buffer(0)]],uint2 at [[thread_position_in_grid]]) {
          if(at.x>=rgb.get_width()||at.y>=rgb.get_height())return;
          int2 xy=int2(int(at.x)+p.originX,int(at.y)+p.originY);
          if(xy.x<0||xy.y<0||xy.x>=int(y.get_width())||xy.y>=int(y.get_height())) { rgb.write(float4(0),at);return; }
          float yy=unpack(y.read(uint2(xy)).r,p);
          float2 cc;
          if(p.reconstruct) {
            float2 coord=(float2(xy)-float2(p.chromaX,p.chromaY))/float2(2.0f,p.chromaRows);
            int2 base=int2(floor(coord));float2 f=coord-float2(base);
            cc=mix(mix(chroma(uv,base,p),chroma(uv,base+int2(1,0),p),f.x),mix(chroma(uv,base+int2(0,1),p),chroma(uv,base+int2(1,1),p),f.x),f.y);
          } else { cc=chroma(uv,int2(xy.x/2,xy.y/int(p.chromaRows)),p); }
          float l=(yy-p.yLow)/p.yRange,cb=(cc.x-p.cMid)/p.cRange,cr=(cc.y-p.cMid)/p.cRange;
          float r=l+2*(1-p.kr)*cr,b=l+2*(1-p.kb)*cb,g=(l-p.kr*r-p.kb*b)/(1-p.kr-p.kb);
          rgb.write(float4(r,g,b,1),at);
        }
        """
      guard let f = try device.makeLibrary(source: source, options: nil).makeFunction(name: "codes")
      else { throw EditError.invalid("Log decode kernel unavailable") }
      pipeline = try device.makeComputePipelineState(function: f)
      var cache: CVMetalTextureCache?
      guard
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
          == kCVReturnSuccess, let cache
      else { throw EditError.invalid("Log decode plane cache unavailable") }
      self.cache = cache
    }
  }
  private static let lock = NSLock()
  nonisolated(unsafe) private static var devices: [UInt64: Resources] = [:]
  override class var outputFormat: CIFormat { .RGBAf }
  override class var outputIsOpaque: Bool { true }
  override class var synchronizeInputs: Bool { false }
  static func image(_ buffer: CVPixelBuffer, declared: VideoColorMetadata, reconstructChroma: Bool = true, receipts: DecoderReceiptGroup? = nil) throws -> CIImage {
    let format = CVPixelBufferGetPixelFormatType(buffer)
    let ten = [
      kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
      kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
      kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
      kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
    ].contains(format)
    let rows = [kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
      kCVPixelFormatType_422YpCbCr10BiPlanarFullRange].contains(format) ? 1 : 2
    let full = [
      kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
      kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
      kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
    ].contains(format)
    let matrix = declared.resolved.matrix ?? ""
    guard matrix.contains("709") || matrix.contains("601") || matrix.contains("2020") else {
      throw EditError.invalid("Unsupported log YCbCr matrix: \(matrix)")
    }
    // Arguments retain the original CVPixelBuffer through deferred CI rendering.
    // The completion handler below additionally pins its planes through GPU execution.
    var arguments: [String: Any] = ["source": SourceFrame(buffer), "ten": ten, "full": full,
      "matrix": matrix, "reconstruct": reconstructChroma, "chromaRows": rows]
    if let receipts { arguments["receipts"] = receipts }
    let image = try apply(
      withExtent: CGRect(
        x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)),
      inputs: nil,
      arguments: arguments)
    return image
  }
  override class func process(
    with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput
  ) throws {
    guard let arguments, let source = arguments["source"] as? SourceFrame,
      let ten = arguments["ten"] as? Bool, let full = arguments["full"] as? Bool,
      let matrix = arguments["matrix"] as? String,
      let reconstruct=arguments["reconstruct"] as? Bool,
      let rows = arguments["chromaRows"] as? Int,
      let command = output.metalCommandBuffer, let destination = output.metalTexture
    else { throw EditError.invalid("Log decode needs a Metal render context") }
    let buffer = source.buffer
    let resources = try lock.withLock { () throws -> Resources in
      if let cached = devices[command.device.registryID] { return cached }
      let created = try Resources(command.device)
      devices[command.device.registryID] = created
      return created
    }
    var y: CVMetalTexture?
    var uv: CVMetalTexture?
    guard
      CVMetalTextureCacheCreateTextureFromImage(
        kCFAllocatorDefault, resources.cache, buffer, nil, ten ? .r16Unorm : .r8Unorm,
        CVPixelBufferGetWidthOfPlane(buffer, 0), CVPixelBufferGetHeightOfPlane(buffer, 0), 0, &y)
        == kCVReturnSuccess,
      CVMetalTextureCacheCreateTextureFromImage(
        kCFAllocatorDefault, resources.cache, buffer, nil, ten ? .rg16Unorm : .rg8Unorm,
        CVPixelBufferGetWidthOfPlane(buffer, 1), CVPixelBufferGetHeightOfPlane(buffer, 1), 1, &uv)
        == kCVReturnSuccess,
      let y, let uv, let yt = CVMetalTextureGetTexture(y), let uvt = CVMetalTextureGetTexture(uv)
    else { throw EditError.invalid("Log decode source planes unavailable") }
    let siting=CVBufferCopyAttachment(buffer,kCVImageBufferChromaLocationTopFieldKey,nil) as? String
    var offset: SIMD2<Float>
    if siting == (kCVImageBufferChromaLocation_Center as String) { offset=SIMD2(0.5,0.5) }
    else if siting == (kCVImageBufferChromaLocation_TopLeft as String) { offset=SIMD2(0,0) }
    else if siting == (kCVImageBufferChromaLocation_Top as String) { offset=SIMD2(0.5,0) }
    else if siting == (kCVImageBufferChromaLocation_BottomLeft as String) { offset=SIMD2(0,1) }
    else if siting == (kCVImageBufferChromaLocation_Bottom as String) { offset=SIMD2(0.5,1) }
    else if siting == nil || siting == (kCVImageBufferChromaLocation_Left as String) { offset=SIMD2(0,0.5) }
    else { throw EditError.invalid("Unsupported log chroma siting: \(siting!)") }

    if rows == 1 { offset.y = 0 }
    let group = arguments["receipts"] as? DecoderReceiptGroup

    guard let encoder=command.makeComputeCommandEncoder() else { throw EditError.invalid("Log decode encoder unavailable") }
    var p = Parameters(
      yLow: full ? 0 : ten ? 64 : 16, yRange: full ? (ten ? 1023 : 255) : (ten ? 876 : 219),
      cMid: ten ? 512 : 128, cRange: full ? (ten ? 1023 : 255) : (ten ? 896 : 224),
      kr: matrix.contains("2020") ? 0.2627 : matrix.contains("601") ? 0.299 : 0.2126,
      kb: matrix.contains("2020") ? 0.0593 : matrix.contains("601") ? 0.114 : 0.0722,
      level: ten ? 65535 : 255, wordDivisor: ten ? 64 : 1, originX: Int32(output.region.minX),
      originY: Int32(CVPixelBufferGetHeight(buffer)) - Int32(output.region.maxY),
      sourceHeight: Int32(CVPixelBufferGetHeight(buffer)),reconstruct:reconstruct ? 1 : 0,chromaX:offset.x,chromaY:offset.y,chromaRows:Float(rows))
    encoder.setComputePipelineState(resources.pipeline)
    encoder.setTexture(yt, index: 0)
    encoder.setTexture(uvt, index: 1)
    encoder.setTexture(destination, index: 2)
    encoder.setBytes(&p, length: MemoryLayout<Parameters>.stride, index: 0)
    let w = resources.pipeline.threadExecutionWidth
    let h = max(1, resources.pipeline.maxTotalThreadsPerThreadgroup / w)
    encoder.dispatchThreads(
      MTLSize(width: destination.width, height: destination.height, depth: 1),
      threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
    let dispatchID = group?.dispatched(chromaRows: rows)
    encoder.endEncoding()
    // Pin the planes through GPU execution, then let the cache release aged entries
    // (every other texture cache in the app flushes; 10-30 min timelines must not grow).
    let cache = resources.cache
    command.addCompletedHandler { command in
      if let group, let dispatchID {
        group.finished(dispatchID, completed: command.status == .completed, error: command.error)
      }
      withExtendedLifetime((buffer, y, uv)) {}
      CVMetalTextureCacheFlush(cache, 0)
    }
    // Core Image commits and synchronizes its own command buffer. Never commit/wait here.
  }
}
