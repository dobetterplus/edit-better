@preconcurrency import AVFoundation
import CoreImage
import CoreText
import Foundation
import IOSurface
import ImageIO
import Metal

public enum RenderError: Error, CustomStringConvertible {
  case noMetal, missingFrame, invalidInstruction
  public var description: String {
    switch self {
    case .noMetal: return "No Metal device — composed-frame GPU rendering unavailable"
    case .missingFrame: return "Source frame unavailable"
    case .invalidInstruction: return "Invalid custom compositor instruction"
    }
  }
}
public struct CompositorLayer: @unchecked Sendable {
  public var segment: RenderSegment
  public var trackID: CMPersistentTrackID
  public var preferred: CGAffineTransform
  public var offline: Bool
  public var blank: Bool
  public var coverageStart: Time
  public var color: VideoColorMetadata
  public var originalPlaneSize: CGSize?
  public var sourceStamp: SourceFileStamp?
  public init(segment:RenderSegment,trackID:CMPersistentTrackID,preferred:CGAffineTransform = .identity,offline:Bool=false,blank:Bool=false,coverageStart:Time = .zero,color:VideoColorMetadata,originalPlaneSize:CGSize? = nil,sourceStamp:SourceFileStamp? = nil) {
    self.segment=segment;self.trackID=trackID;self.preferred=preferred;self.offline=offline;self.blank=blank;self.coverageStart=coverageStart;self.color=color;self.originalPlaneSize=originalPlaneSize;self.sourceStamp=sourceStamp
  }
}
public struct CompositorNode: @unchecked Sendable {
  public var node: RenderNode
  public var layer: CompositorLayer?
  public var children: [CompositorNode]
  public init(node:RenderNode,layer:CompositorLayer?,children:[CompositorNode]=[]) { self.node=node;self.layer=layer;self.children=children }
  public var layers: [CompositorLayer] { (layer.map { [$0] } ?? []) + children.flatMap(\.layers) }
}
/// P4 path B. The normal compositor format list is deliberately untouched.
/// Serial access keeps decoder cursors coherent across viewer/export requests;
/// each returned image owns a DIFFERENT pooled surface until its draw finishes.
fileprivate final class AlphaSideReader: @unchecked Sendable {
  private struct Cursor {
    let reader: AVAssetReader
    let output: AVAssetReaderTrackOutput
    let trackID: CMPersistentTrackID
    var current: CMSampleBuffer?
    var next: CMSampleBuffer?
    var used: UInt64
  }
  private struct Size: Hashable { let width: Int, height: Int }
  private struct SourceKey: Hashable {
    let path: String, size: Int64, modified: Date, volume: String?, inode: UInt64?, duration: Time, rate: FrameRate?
    let revision: String?
    init(_ asset: Asset, stamp: SourceFileStamp?) {
      path = asset.path; size = asset.identity.fileSize; modified = asset.identity.modificationDate
      volume = asset.identity.volumeUUIDString; inode = asset.identity.fileIdentifier
      duration = asset.duration; rate = asset.frameRate; revision = stamp.map { String(reflecting: $0) }
    }
  }
  private struct HoldKey: Hashable { let source: SourceKey, buildIn: Time? }
  private struct Settled { let sample: CMSampleBuffer, track: CMPersistentTrackID; var used: UInt64 }
  private let lock = NSLock()
  private var cursors: [SourceKey: Cursor] = [:]
  private var settled: [HoldKey: Settled] = [:]
  private var pools: [Size: CVPixelBufferPool] = [:]
  private var clock: UInt64 = 0
  deinit { for cursor in cursors.values { cursor.reader.cancelReading() } }

  /// Retire unused size pools at instruction boundaries, so four historic
  /// project sizes cannot permanently exhaust the singleton engine's cache.
  /// Images from an in-flight draw keep their own surfaces alive independently.
  func beginFrame(layers: [CompositorLayer]) {
    lock.withLock {
      let active = layers.filter { ($0.segment.asset.alpha != nil || $0.segment.usesMappedFrames) && !$0.blank && !$0.offline
        && $0.segment.asset.kind != .stillImage }
      let sizes = Set(active.filter { $0.segment.asset.alpha != nil }.map { Size(width:$0.segment.asset.width,height:$0.segment.asset.height) })
      pools = pools.filter { sizes.contains($0.key) }
      // GLASS: a glass title's shape-pass movie keeps its cursor too (read every frame beside the title).
      let paths = Set(active.map { $0.segment.asset.path } + active.compactMap { GlassTitles.companionPath(of: $0.segment.asset) })
      settled = settled.filter { paths.contains($0.key.source.path) }
      for key in Array(cursors.keys) where !paths.contains(key.path) {
        cursors.removeValue(forKey:key)?.reader.cancelReading()
      }
    }
  }

  func frame(asset: Asset, at time: Time, stamp: SourceFileStamp? = nil) throws -> CVPixelBuffer {
    try lock.withLock {
      try autoreleasepool {
        let (sample, track) = try cursorSample(asset: asset, at: time, stamp: stamp)
        return try copy(sample: sample, asset: asset, trackID: track)
      }
    }
  }
  /// GLASS: the decoded frame read in place (no pooled copy, nothing retained), for the glass shape pass's alpha.
  func read<T>(asset: Asset, at time: Time, _ body: (CVPixelBuffer) throws -> T) throws -> T {
    try lock.withLock {
      try autoreleasepool {
        let (sample, _) = try cursorSample(asset: asset, at: time, stamp: nil)
        guard let decoded = CMSampleBufferGetImageBuffer(sample) else { throw RenderError.missingFrame }
        return try body(decoded)
      }
    }
  }
  /// The cursor walk shared by `frame` and `read`; caller holds `lock`.
  private func cursorSample(asset: Asset, at time: Time, stamp: SourceFileStamp?) throws -> (CMSampleBuffer, CMPersistentTrackID) {
        let key = SourceKey(asset, stamp: stamp), heldKey = HoldKey(source: key, buildIn: asset.buildMarks?.buildIn)
        if time == asset.buildMarks?.buildIn, var held = settled[heldKey] {
          clock &+= 1; held.used = clock; settled[heldKey] = held
          return (held.sample, held.track)
        }
        // Loading the track only when opening a cursor avoids metadata I/O per frame.
        var cursor = cursors.removeValue(forKey: key)
        let requested = max(.zero, time.cmTime)
        if let old = cursor, let current = old.current {
          let currentTime = CMSampleBufferGetPresentationTimeStamp(current)
          if requested < currentTime || CMTimeSubtract(requested, currentTime).seconds > 1 {
            old.reader.cancelReading(); cursor = nil
          }
        }
        if cursor == nil {
          let source = AVURLAsset(url: URL(fileURLWithPath: asset.path))
          guard let track = source.tracks(withMediaType: .video).first else { throw RenderError.missingFrame }
          let reader = try AVAssetReader(asset: source)
          // GLASS: a glass title's shape pass is read in ProRes 4444's own format (alpha only is used; no colour conversion).
          let glassShape = asset.alpha != nil && asset.path.hasSuffix(GlassTitles.companionSuffix)
          let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: asset.alpha == nil ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
              : glassShape ? kCVPixelFormatType_4444AYpCbCr16 : kCVPixelFormatType_64RGBAHalf,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
          ])
          output.alwaysCopiesSampleData = false
          guard reader.canAdd(output) else { throw EditError.invalid("Alpha half-float reader unavailable") }
          reader.add(output)
          let step = track.minFrameDuration.isNumeric && track.minFrameDuration > .zero
            ? track.minFrameDuration : CMTime(value: 1, timescale: 30)
          let start: CMTime
          if asset.buildMarks != nil, let rate = asset.frameRate {
            // Exact media-rate seeking also handles a partial final video frame
            // and an audio stream whose duration extends beyond the picture.
            let end = try Time(CMTimeRangeGetEnd(track.timeRange))
            let last = try rate.isAligned(end) ? end - rate.frame : rate.floor(end)
            let target = min(requested, max(.zero,last.cmTime))
            start = try rate.floor(Time(target)).cmTime
          } else {
            // Preserve the pre-TP seek path byte-for-byte for unmarked movies.
            let last = max(.zero, CMTimeSubtract(CMTimeRangeGetEnd(track.timeRange), step))
            let target = min(requested, last)
            let frame = floor(target.seconds / step.seconds)
            start = CMTimeMultiplyByFloat64(step, multiplier: frame)
          }
          reader.timeRange = CMTimeRange(start: start, end: CMTimeRangeGetEnd(track.timeRange))
          guard reader.startReading() else { throw reader.error ?? RenderError.missingFrame }
          let current = output.copyNextSampleBuffer()
          guard current != nil else { throw reader.error ?? RenderError.missingFrame }
          cursor = Cursor(reader: reader, output: output, trackID: track.trackID, current: current,
            next: output.copyNextSampleBuffer(), used: 0)
        }
        guard var active = cursor else { throw RenderError.missingFrame }
        while let next = active.next, CMSampleBufferGetPresentationTimeStamp(next) <= requested {
          active.current = next
          active.next = active.output.copyNextSampleBuffer()
        }
        if active.reader.status == .failed { throw active.reader.error ?? RenderError.missingFrame }
        guard let sample = active.current, let decoded = CMSampleBufferGetImageBuffer(sample),
          (asset.alpha == nil || CVPixelBufferGetPixelFormatType(decoded) == kCVPixelFormatType_64RGBAHalf
            || (asset.path.hasSuffix(GlassTitles.companionSuffix) && CVPixelBufferGetPixelFormatType(decoded) == kCVPixelFormatType_4444AYpCbCr16))
          else { throw RenderError.missingFrame }
        clock &+= 1; active.used = clock
        if cursors.count >= 4, let oldest = cursors.min(by: { $0.value.used < $1.value.used })?.key {
          cursors.removeValue(forKey: oldest)?.reader.cancelReading()
        }
        cursors[key] = active
        if time == asset.buildMarks?.buildIn {
          if settled.count >= 4, let oldest = settled.min(by: { $0.value.used < $1.value.used })?.key { settled.removeValue(forKey: oldest) }
          settled[heldKey] = Settled(sample: sample, track: active.trackID, used: clock)
        }
        return (sample, active.trackID)
  }
  /// Cache owns the decoder sample, while each draw gets a distinct capped pooled copy.
  /// Alpha preparation mutates only that copy, never the read-only settled frame.
  private func copy(sample: CMSampleBuffer, asset: Asset, trackID: CMPersistentTrackID) throws -> CVPixelBuffer {
    guard let decoded = CMSampleBufferGetImageBuffer(sample) else { throw RenderError.missingFrame }
    if asset.alpha == nil {
      // Normal video is read-only. CI retains this native YUV surface; only alpha
      // preparation needs the existing distinct pooled copy below.
      if SourceFrameObserver.isActive {
        SourceFrameObserver.stamp(decoded, pts: CMSampleBufferGetPresentationTimeStamp(sample), path: asset.path, track: trackID)
      }
      return decoded
    }
    let size = Size(width: CVPixelBufferGetWidth(decoded), height: CVPixelBufferGetHeight(decoded))
    let pool: CVPixelBufferPool
    if let cached = pools[size] { pool = cached }
    else {
      var made: CVPixelBufferPool?
      let attrs: CFDictionary = [kCVPixelBufferWidthKey: size.width, kCVPixelBufferHeightKey: size.height,
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_64RGBAHalf,
        kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
      guard CVPixelBufferPoolCreate(nil, nil, attrs, &made) == kCVReturnSuccess, let made else {
        throw EditError.invalid("Alpha pool unavailable")
      }
      guard pools.count < 4 else { throw EditError.invalid("Alpha pool size cap exceeded") }
      pools[size] = made; pool = made
    }
    var copied: CVPixelBuffer?
    let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool,
      [kCVPixelBufferPoolAllocationThresholdKey: 8] as CFDictionary, &copied)
    guard status == kCVReturnSuccess, let copied else {
      // NO unpooled fallback: a cap violation is a render error.
      throw EditError.invalid("Alpha pool capped/unavailable: \(status)")
    }
    guard CVPixelBufferLockBaseAddress(decoded, .readOnly) == kCVReturnSuccess else { throw RenderError.missingFrame }
    defer { CVPixelBufferUnlockBaseAddress(decoded, .readOnly) }
    guard CVPixelBufferLockBaseAddress(copied, []) == kCVReturnSuccess else { throw RenderError.missingFrame }
    defer { CVPixelBufferUnlockBaseAddress(copied, []) }
    guard let src = CVPixelBufferGetBaseAddress(decoded), let dst = CVPixelBufferGetBaseAddress(copied) else {
      throw RenderError.missingFrame
    }
    for row in 0..<size.height {
      memcpy(dst + row * CVPixelBufferGetBytesPerRow(copied),
        src + row * CVPixelBufferGetBytesPerRow(decoded), size.width * 8)
    }
    CVBufferRemoveAllAttachments(copied)
    CVBufferPropagateAttachments(decoded, copied)
    AlphaDecode.prepare(copied, asset: asset)
    // Check evidence only (one atomic load otherwise): what THIS surface was copied from.
    if SourceFrameObserver.isActive {
      SourceFrameObserver.stamp(copied, pts: CMSampleBufferGetPresentationTimeStamp(sample),
        path: asset.path, track: trackID)
    }
    return copied
  }
}

/// Centered project-to-delivery geometry, shared by final framing and face processing.
public struct ExportGeometry: Sendable {
  public let source: CGSize, canvas: CGSize, scale: CGFloat
  public let transform: CGAffineTransform
  public init(source: CGSize,canvas: CGSize,fill: Bool = true) {
    self.source=source;self.canvas=canvas
    let x=canvas.width/source.width,y=canvas.height/source.height
    scale=fill ? max(x,y) : min(x,y)
    transform=CGAffineTransform(a:scale,b:0,c:0,d:scale,
      tx:(canvas.width-source.width*scale)/2,ty:(canvas.height-source.height*scale)/2)
  }
  public func mapped(_ image: CIImage) -> CIImage {
    image.transformed(by:transform).cropped(to:CGRect(origin:.zero,size:canvas))
  }
}

public final class FrameInstruction: NSObject, AVVideoCompositionInstructionProtocol,
  @unchecked Sendable
{
  public let timeRange: CMTimeRange
  public let enablePostProcessing = false
  public let containsTweening = true
  public let passthroughTrackID = kCMPersistentTrackID_Invalid
  public let fitOutput: Bool
  public let exportCanvas: CGSize?
  public let finalExport: Bool
  public let captions: CaptionFrameTable?
  public let previewPolicy: PreviewPolicy
  public let resources: RenderResources
  public let rendered: RenderedLayer?
  public let timelineOffset:Time
  private let analysisErrorLock=NSLock()
  private var analysisErrors=[Time:String]()
  private var renderUnavailableReported = false
  fileprivate func reportRenderUnavailable() {
    let first = analysisErrorLock.withLock { () -> Bool in
      if renderUnavailableReported { return false }; renderUnavailableReported = true; return true
    }
    if first { FileHandle.standardError.write(Data("Render frame unavailable; playing live: \(rendered?.key.hex ?? "unknown")\n".utf8)) }
  }
  fileprivate func recordAnalysisFailure(_ message: String,at time: Time) {
    analysisErrorLock.withLock {
      analysisErrors[time]=message
      if analysisErrors.count > 12,let oldest=analysisErrors.keys.min() { analysisErrors.removeValue(forKey:oldest) }
    }
  }
  fileprivate func analysisFailure(at time: Time) -> String? { analysisErrorLock.withLock { analysisErrors[time] } }
  public func globalTime(_ local:CMTime) throws -> Time { try Time(local) + timelineOffset }
  public func window(range:CMTimeRange,offset:Time,delivery:CompositorFrameDelivery) -> FrameInstruction {
    FrameInstruction(range:range,roots:roots,projectSize:projectSize,delivery:delivery,
      clockTrackID:clockTrackID,fitOutput:fitOutput,exportCanvas:exportCanvas,finalExport:finalExport,timelineOffset:offset, resources:resources, previewPolicy:previewPolicy, captions:captions, rendered:rendered)
  }
  public func forcingMatrix(_ matrix: String) -> FrameInstruction {
    func change(_ n: CompositorNode) -> CompositorNode {
      var node = n
      if var layer = node.layer {
        layer.color = layer.color.resolved
        layer.color.matrix = matrix
        node.layer = layer
      }
      node.children = node.children.map(change)
      return node
    }
    return FrameInstruction(
      range: timeRange, roots: roots.map(change), projectSize: projectSize,
      clockTrackID: clockTrackID, fitOutput: fitOutput, exportCanvas: exportCanvas,finalExport:finalExport,timelineOffset:timelineOffset, resources:resources, previewPolicy:previewPolicy, captions:captions, rendered:rendered)
  }
  public var requiredSourceTrackIDs: [NSValue]? {
    Array(
      Set(
        ([clockTrackID] + (rendered.map { [$0.trackID] } ?? [])).filter { $0 != kCMPersistentTrackID_Invalid }
          + layers.filter { !$0.offline && !$0.blank && !$0.segment.usesMappedFrames && $0.trackID != kCMPersistentTrackID_Invalid }
          .map(\.trackID))
    )
    .sorted().map { NSNumber(value: $0) }
  }
  public var layers: [CompositorLayer] { roots.flatMap(\.layers) }
  public let roots: [CompositorNode]
  public let projectSize: CGSize
  public let delivery: CompositorFrameDelivery?
  public let clockTrackID: CMPersistentTrackID
  public func delivering(to box: CompositorFrameDelivery) -> FrameInstruction {
    FrameInstruction(
      range: timeRange, roots: roots, projectSize: projectSize, delivery: box,
      clockTrackID: clockTrackID, fitOutput: fitOutput, exportCanvas: exportCanvas,finalExport:finalExport,timelineOffset:timelineOffset, resources:resources, previewPolicy:previewPolicy, captions:captions, rendered:rendered)
  }
  public func withoutDelivery() -> FrameInstruction {
    FrameInstruction(
      range: timeRange, roots: roots, projectSize: projectSize, delivery: nil,
      clockTrackID: clockTrackID, fitOutput: fitOutput, exportCanvas: exportCanvas,finalExport:finalExport,timelineOffset:timelineOffset, resources:resources, previewPolicy:previewPolicy, captions:captions, rendered:rendered)
  }
  public func fittedOutput(canvas: CGSize? = nil,finalExport: Bool = false) -> FrameInstruction {
    FrameInstruction(range: timeRange, roots: roots, projectSize: projectSize,
      clockTrackID: clockTrackID, fitOutput: true, exportCanvas: canvas,finalExport:finalExport,timelineOffset:timelineOffset, resources:resources, previewPolicy:previewPolicy, captions:captions, rendered:rendered)
  }
  public init(
    range: CMTimeRange, roots: [CompositorNode], projectSize: CGSize,
    delivery: CompositorFrameDelivery? = nil,
    clockTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid, fitOutput: Bool = false, exportCanvas: CGSize? = nil, finalExport: Bool = false, timelineOffset:Time = .zero, resources:RenderResources = .empty, previewPolicy:PreviewPolicy = .committedOnly, captions: CaptionFrameTable? = nil, rendered: RenderedLayer? = nil
  ) {
    self.rendered = rendered
    self.captions = captions
    self.previewPolicy = previewPolicy
    self.resources = resources
    self.timelineOffset = timelineOffset
    self.timeRange = range
    self.roots = roots
    self.projectSize = projectSize
    self.delivery = delivery
    self.clockTrackID = clockTrackID
    self.fitOutput = fitOutput
    self.exportCanvas = exportCanvas
    self.finalExport = finalExport
    super.init()
  }
}

/// Generation tokens allow cancellation without draining/rendering stale queued requests.
public final class CancellationGeneration: @unchecked Sendable {
  private let lock = NSLock()
  private var generation: UInt64 = 0
  public init() {}
  public func token() -> UInt64 { lock.withLock { generation } }
  public func isCurrent(_ token: UInt64) -> Bool { lock.withLock { token == generation } }
  public func cancel() { lock.withLock { generation &+= 1 } }
}

/// The one shared image pipeline used by AVVideoCompositing, PNG generation, and viewer scopes.
public final class MetalFrameEngine: @unchecked Sendable {
  public static var isAvailable: Bool { MTLCreateSystemDefaultDevice() != nil }
  public let context: CIContext
  /// Layers carrying Whiten Teeth render through this twin of `context` with Core Image's
  /// render-task memory bounded to 2 GB (WO11 MEMDIAG 10/21: without it a 6K teeth frame let
  /// CI's Metal intermediates swing to ~10 GB and, with the GPU busy, climb to the 16 GB cap at
  /// >10 s a frame). Every other render stays on `context`, unbounded as before WO11: on the
  /// shared context the bound made CI tile every 6K render, raising the keyer's peak ~2.7 GB and
  /// moving CIGaussianBlur by one half-float step at tile seams (DIAG-MEM, DIAG-S0P4 10/22).
  private let teethContext: CIContext
  public let colorSpace: CGColorSpace
  public let floatColorSpace: CGColorSpace
  private struct LayerSize: Hashable { var width: Int, height: Int }
  private let layerPoolLock = NSLock()
  private var layerPools: [LayerSize: CVPixelBufferPool] = [:]
  private var measuringLayerPools = false
  private var measuredLayerBuffers: [LayerSize: [UInt: Int]] = [:]
  private var measuredLayerFallbacks = 0
  /// Check-only observation of the existing materialized colour sides; nil in production.
  public var materializedLayerForChecks: ((UUID,CVPixelBuffer) -> Void)?
  public struct LayerPoolMeasurement: Sendable {
    public let width: Int, height: Int, buffers: Int, bytesPerBuffer: Int
  }
  /// Opt-in proof counters retain only identities and sizes, never a surface.
  /// Counts are observed pooled surfaces, not the eight-buffer ceiling; a
  /// recycled/aged pool is reported conservatively and cannot authorize a cap.
  public func beginLayerPoolMeasurement() {
    layerPoolLock.withLock {
      measuredLayerBuffers.removeAll(); measuredLayerFallbacks = 0; measuringLayerPools = true
    }
  }
  public func endLayerPoolMeasurement() -> (pools: [LayerPoolMeasurement], fallbacks: Int) {
    layerPoolLock.withLock {
      measuringLayerPools = false
      return (measuredLayerBuffers.map { size, buffers in
        LayerPoolMeasurement(width:size.width,height:size.height,buffers:buffers.count,
          bytesPerBuffer:buffers.values.max() ?? 0)
      }.sorted { ($0.width,$0.height) < ($1.width,$1.height) },measuredLayerFallbacks)
    }
  }
  private var lastLayerPoolDiagnostic: Date = .distantPast
  private static let layerSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
  private static let baseExportForChecks=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_EXPFACE_BASE"] == "1"
  /// A frame may cross CPU/Metal queues only after its render has completed successfully.
  private func renderAndWait(_ image: CIImage,to buffer: CVPixelBuffer,bounds: CGRect,colorSpace: CGColorSpace,using renderer: CIContext? = nil) throws {
    let renderer=renderer ?? context
    // SELFTEST HOOK: restore the former void render for the frozen-picture fail-first.
    if Self.baseExportForChecks {
      renderer.render(image,to:buffer,bounds:bounds,colorSpace:colorSpace);return
    }
    let destination=CIRenderDestination(pixelBuffer:buffer)
    destination.colorSpace=colorSpace
    let task=try renderer.startTask(toRender:image,from:bounds,to:destination,at:.zero)
    let info=try task.waitUntilCompleted()
    TeethTracker.timingForChecks?("CI kernels",info.kernelExecutionTime)
  }
  /// Pools coexist for Lumix, screen-recording and phone sizes. CIImage retains its surface through the draw.
  func materializedLayer(_ image: CIImage, strict: Bool = false,itemID: UUID? = nil,teeth: Bool = false,stage: String = "export materialize") throws -> CIImage {
    let extent = image.extent
    guard !extent.isEmpty && !extent.isInfinite else { return image }
    let size = LayerSize(width:Int(ceil(extent.width)),height:Int(ceil(extent.height)))
    let attrs: CFDictionary = [kCVPixelBufferWidthKey:size.width,kCVPixelBufferHeightKey:size.height,
      kCVPixelBufferPixelFormatTypeKey:kCVPixelFormatType_128RGBAFloat,
      kCVPixelBufferMetalCompatibilityKey:true,kCVPixelBufferIOSurfacePropertiesKey:[:]] as CFDictionary
    let buffer: CVPixelBuffer = try layerPoolLock.withLock {
      let pool: CVPixelBufferPool
      if let cached = layerPools[size] { pool = cached }
      else {
        var created: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault,nil,attrs,&created)
        guard status == kCVReturnSuccess, let created else { throw EditError.invalid("Layer pool unavailable: \(status)") }
        layerPools[size] = created; pool = created
      }
      var pixel: CVPixelBuffer?
      let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault,pool,
        [kCVPixelBufferPoolAllocationThresholdKey:8] as CFDictionary,&pixel)
      let forceFallback=strict && WO07Fault.value("pool_fallback") != nil
      if status == kCVReturnWouldExceedAllocationThreshold || forceFallback {
        if strict && !forceFallback { throw EditError.invalid("layer_pool_exhausted") }
        if forceFallback { KeyerKernel.acted("pool_fallback") }
        // A busy viewer/export/scope must still get its frame. This surface is
        // never added to the pool and is released with the consuming CIImage.
        let fallback = CVPixelBufferCreate(kCFAllocatorDefault,size.width,size.height,kCVPixelFormatType_128RGBAFloat,attrs,&pixel)
        guard fallback == kCVReturnSuccess, let pixel else { throw EditError.invalid("Layer fallback unavailable: \(fallback)") }
        if measuringLayerPools { measuredLayerFallbacks += 1 }
        let now = Date()
        if now.timeIntervalSince(lastLayerPoolDiagnostic) >= 60 {
          lastLayerPoolDiagnostic = now
          FileHandle.standardError.write(Data("Layer pool busy; using a one-frame surface (\(size.width)x\(size.height))\n".utf8))
        }
        return pixel
      }
      guard status == kCVReturnSuccess, let pixel else { throw EditError.invalid("Layer surface unavailable: \(status)") }
      if measuringLayerPools {
        // Core Video may create a new wrapper each time it reuses storage.
        // Count the IOSurface, whose ID identifies the actual allocation.
        if let surface = CVPixelBufferGetIOSurface(pixel)?.takeUnretainedValue() {
          measuredLayerBuffers[size,default:[:]][UInt(IOSurfaceGetID(surface))] = IOSurfaceGetAllocSize(surface)
        }
      }
      return pixel
    }
    let bounds = CGRect(x:0,y:0,width:size.width,height:size.height)
    let translated = image.transformed(by:CGAffineTransform(translationX:-extent.minX,y:-extent.minY))
    let cleared = translated.composited(over:CIImage(color:.clear).cropped(to:bounds)).cropped(to:bounds)
    let materializeStart=CFAbsoluteTimeGetCurrent()
    try renderAndWait(cleared,to:buffer,bounds:bounds,colorSpace:Self.layerSpace,using:teeth ? teethContext : context)
    TeethTracker.timingForChecks?(stage,CFAbsoluteTimeGetCurrent()-materializeStart)
    if let itemID { materializedLayerForChecks?(itemID,buffer) }
    return CIImage(cvPixelBuffer:buffer,options:[.colorSpace:Self.layerSpace])
      .cropped(to:CGRect(origin:.zero,size:extent.size))
      .transformed(by:CGAffineTransform(translationX:extent.minX,y:extent.minY))
  }
  private let scopePoolLock = NSLock()
  private var scopePools: [String: CVPixelBufferPool] = [:]
  private let lock = NSLock()
  private var runtimeProblems: [UUID: CompositionDiagnostic] = [:]
  public var diagnostics: [CompositionDiagnostic] {
    lock.withLock { Array(runtimeProblems.values) }
  }
  private func reportUnavailable(_ layer: CompositorLayer) {
    let diagnostic = CompositionDiagnostic(
      itemID: layer.segment.itemID, message: "Source frame/format unavailable; picture offline")
    let first = lock.withLock {
      guard runtimeProblems[diagnostic.itemID] == nil else { return false }
      runtimeProblems[diagnostic.itemID] = diagnostic
      return true
    }
    if first { FileHandle.standardError.write(Data("Media degraded: \(diagnostic)\n".utf8)) }
  }
  fileprivate let alphaReader = AlphaSideReader()
  private var stills: [String: CIImage] = [:], offlineImages: [String: CIImage] = [:]
  private static let instance: Result<MetalFrameEngine, Error> = Result { try MetalFrameEngine() }
  public static func shared() throws -> MetalFrameEngine { try instance.get() }
  private init() throws {
    guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.noMetal }
    // Warm-up only. Lazy run paths still throw and refuse the affected item.
    try? GradeKernel.prepare();try? KeyerKernel.prepare();try? MaskKernel.prepare()
    do { try FaceSpatialKernel.prepare() }
    catch { FileHandle.standardError.write(Data("Face spatial warm-up unavailable: \(error)\n".utf8)) }
    do { try FaceMaskKernel.prepare() }
    catch { FileHandle.standardError.write(Data("Face mask warm-up unavailable: \(error)\n".utf8)) }
    let color = try CompositorDisplayImage.native709()
    guard let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
    else { throw EditError.invalid("Rec.709 color space unavailable") }
    colorSpace = color
    guard let extended = CGColorSpaceCreateExtended(color) else {
      throw EditError.invalid("Extended Rec.709 unavailable")
    }
    floatColorSpace = extended
    let options: [CIContextOption: Any] = [
      .workingFormat: NSNumber(value: CIFormat.RGBAh.rawValue), .workingColorSpace: linear,
      .outputColorSpace: color,
      .cacheIntermediates: false,
    ]
    context = CIContext(mtlDevice: device, options: options)
    teethContext = CIContext(mtlDevice: device,
      options: options.merging([.memoryTarget: NSNumber(value: 2048)]) { $1 })
  }
  public static func tag(_ buffer: CVPixelBuffer) {
    CVBufferSetAttachment(
      buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
      .shouldPropagate)
    CVBufferSetAttachment(
      buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2,
      .shouldPropagate)
    CVBufferSetAttachment(
      buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    if let color = try? CompositorDisplayImage.native709() {
      let space = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_64RGBAHalf
        ? (CGColorSpaceCreateExtended(color) ?? color) : color
      CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
    }
  }
  /// AVFoundation matrices use top-left coordinates. Conjugate through the
  /// input/output height flips before normalizing the Core Image extent.
  public static func coreImageTransform(_ preferred: CGAffineTransform, size: CGSize)
    -> CGAffineTransform
  {
    let upright = CGRect(origin: .zero, size: size).applying(preferred)
    let inputFlip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: size.height)
    let outputFlip = CGAffineTransform(
      a: 1, b: 0, c: 0, d: -1, tx: 0, ty: upright.minY + upright.maxY)
    return inputFlip.concatenating(preferred).concatenating(outputFlip)
  }
  /// The profile `image` grades a node in: compounds grade their composite in Rec.709.
  private static func colorProfile(_ node: CompositorNode) -> InputProfile { node.layer == nil ? .rec709 : node.node.inputProfile }
  private static func legacyRefuses(_ effects: [Effect]) -> Bool {
    effects.contains { $0.enabled && ($0.payload.kind == "keyer" || $0.payload.kind == "matte" || $0.masks?.masks.contains(where: { $0.enabled }) == true) }
  }
  /// Every (item, digest) whose color pass a frame of this instruction can run, computed
  /// exactly as `image` computes them (export guard, N2-I1-02). Legacy lists with keyer/matte entries must also report their refusal.
  public static func colorKeys(_ instruction: FrameInstruction) throws -> Set<ColorKernelDiagnostics.ItemKey> {
    var keys=Set<ColorKernelDiagnostics.ItemKey>()
    func visit(_ node: CompositorNode) throws {
      let effects=ColorPipeline.effects(node.node,policy:instruction.previewPolicy)
      if node.node.legacyEffectOrder == true ? legacyRefuses(effects) : (ColorPipeline.active(effects) || ColorPipeline.refuses(effects,profile:colorProfile(node))) {
        keys.insert(.init(itemID:node.node.itemID,digest:try ColorKernelDiagnostics.digest(effects,profile:colorProfile(node)),usesImageKernel:ColorPipeline.usesImageKernel(effects,profile:Self.colorProfile(node))))
      }
      try node.children.forEach(visit)
    }
    try instruction.roots.forEach(visit)
    return keys
  }
  /// WO-05 MR-01 (deprecated for production): evaluates at `globalTime(timeRange.start)`, so it is
  /// right only for static content. Kept for static-content checks; no file outside Sources/ebcheck calls it.
  @available(*, deprecated, message: "Pass the frame's timeline time: image(_:at:source:) (WO-05 MR-01)")
  public func image(
    _ instruction: FrameInstruction,
    source: (CMPersistentTrackID) -> CVPixelBuffer?
  ) throws -> CIImage {
    try image(instruction, at: instruction.globalTime(instruction.timeRange.start), source: source)
  }
  /// WO-05 MR-01 / hook M10: `time` = timeline time in the instruction's own basis
  /// (`instruction.globalTime(...)`), so a skim window evaluates the same value as the full
  /// composition. Step 0 threads it to the per-node render; lane 1 evaluates motion with it.
  public func image(
    _ instruction: FrameInstruction, at time: Time,
    source: (CMPersistentTrackID) -> CVPixelBuffer?, outputSize: CGSize? = nil,
    colorInputsForChecks: ((UUID, Double, CGSize) -> Void)? = nil
  ) throws -> CIImage {
    try composed(instruction,at:time,source:source,outputSize:outputSize,
      colorInputsForChecks:colorInputsForChecks.map { callback in { id,scale,plane,_,phase in if phase == "apply" { callback(id,scale,plane) } } }).image
  }
  /// Explicit observation on the existing check callback; never installed by the app.
  public func image(
    _ instruction: FrameInstruction, at time: Time,
    source: (CMPersistentTrackID) -> CVPixelBuffer?, outputSize: CGSize? = nil,
    colorInputsForChecks: @escaping (UUID, Double, CGSize, FaceFrameContext?, String) -> Void
  ) throws -> CIImage {
    try composed(instruction,at:time,source:source,outputSize:outputSize,colorInputsForChecks:colorInputsForChecks).image
  }
  /// WO-05 MR-04: the node's FITTED PICTURE inside the canvas, in Core Image (y-up) canvas
  /// coordinates: the asset's upright size (`MotionModel.uprightSize`, orientation-aware) fitted
  /// and centred exactly as `fit` places an original-media layer; the canvas for a compound.
  /// Built from the asset (never the decoded buffer), so proxy, original and the edit math
  /// (`MotionModel.fittedPicture`: crop bounds, the crop-pair clamp) share one rectangle.
  public static func pictureRect(_ node: CompositorNode, in bounds: CGRect) -> CGRect {
    guard let layer = node.layer else { return bounds }
    let size = MotionModel.uprightSize(layer.segment.asset)
    let fitted = MotionModel.fittedPicture(width: size.width, height: size.height, canvas: bounds.size)
    return CGRect(
      x: bounds.minX + (bounds.width - fitted.width) / 2, y: bounds.minY + (bounds.height - fitted.height) / 2,
      width: fitted.width, height: fitted.height)
  }
  /// WO-05 MR-03 / MR-05: the Transform a node renders with at timeline time `time` (the
  /// instruction's own basis). A live drag preview (`preview`, only ever passed under
  /// `.allowLivePreview`) replaces the node's own motion. A node with no animation skips
  /// evaluation only (MR-05 fast path); every node gets the same MM-02 render clamps (crop pairs
  /// against its fitted picture) and goes through the one `apply`. O(log keys) per animated path,
  /// no allocation (MR-07).
  public static func motionTransform(_ node: RenderNode, at time: Time, preview: MotionState?, picture: CGSize) throws -> Transform {
    let preview = preview.map { state in
      guard let moves = node.moves, !W3Fault.on("EB_FAULT_W3_PREVIEW_BASE") else { return state }
      return MoveRows.resolved(base: state, rows: state.moves, context: moves.context).0
    }
    let transform = preview?.transform ?? node.transform
    let animation = preview?.animation ?? node.animation
    guard !animation.isEmpty else { return MotionEval.clamped(transform, picture: picture) }
    // MM-03: τ = contentStart + (T − node.start), exact rational.
    let tau = try RetimeFault.on("EB_FAULT_MOTION_LINEAR") ? node.contentStart + RetimeMap.content(nil, atLocal: time - node.start) : node.contentTime(at: time)
    return MotionEval.state(transform: transform, animation: animation, at: tau, picture: picture)
  }
  /// A preview replaces the whole state, including an explicitly removed frame (hook M1).
  public static func motionFrame(_ node: RenderNode, preview: MotionState?) -> PictureFrame? {
    preview.map { $0.frame } ?? node.frame
  }
  /// `keys` are this frame's own color keys; `render` re-checks only those (N2-I1-08).
  /// `time` is threaded to the per-node render exactly as `image(_:at:source:)` documents (WO-05 MR-01).
  private func composed(
    _ instruction: FrameInstruction, at time: Time,
    source: (CMPersistentTrackID) -> CVPixelBuffer?, outputSize: CGSize? = nil,
    observe: ((CVPixelBuffer, CMPersistentTrackID) -> Void)? = nil,
    colorInputsForChecks: ((UUID, Double, CGSize, FaceFrameContext?, String) -> Void)? = nil
  ) throws -> (image: CIImage, keys: [ColorKernelDiagnostics.ItemKey], faceStatus: () -> FaceFrameStatus) {
    return try autoreleasepool {
    let requestedTime=time
    let faces = instruction.previewPolicy == .allowLivePreview ? instruction.resources.liveFaces() : instruction.resources.faces
    let overriddenFaceStatus = FaceStatusProbe.override?(time)
    var faceItems=[FaceItemFrameStatus]()
    var faceFinal=true
    KeyerKernel.frameFaults(export:instruction.exportCanvas != nil)
    alphaReader.beginFrame(layers:instruction.layers)
    let bounds = CGRect(origin: .zero, size: instruction.projectSize)
    let outputCanvas = instruction.exportCanvas ?? outputSize ?? instruction.projectSize
    let outputScale = min(outputCanvas.width / bounds.width, outputCanvas.height / bounds.height)
    let tuck = max(1, 1 / max(outputScale, Double.leastNormalMagnitude))
    let clear = CIImage(color: .clear).cropped(to: bounds)
    var keys: [ColorKernelDiagnostics.ItemKey] = []
    // Hook M1: live drag previews are read ONLY for the live player item and ViewerSettle
    // (`.allowLivePreview`); export, PNG, headless, measure, proxies and thumbnails are
    // `.committedOnly` and never see them (ME-03, ME-C4). One snapshot per frame.
    let motionPreview = instruction.previewPolicy == .allowLivePreview ? MotionPreviewStore.shared.snapshot().states : [:]
    let kitPreview = instruction.previewPolicy == .allowLivePreview ? KitPreviewStore.shared.snapshot().states : [:]
    // Full-size stills remain paused-only. Playing/skimming may use an exact cached draft;
    // a missing index keeps the decoded finished movie. Exports never read this store.
    let graphicPreview = instruction.previewPolicy == .allowLivePreview ? GraphicPreviewStore.shared.snapshot() : nil
    let pausedGraphic = instruction.delivery == nil || instruction.delivery?.capturesSources == true
    // GLASS: each glass title's bodies on this frame (found in render()); drawn where that title meets what lies beneath it.
    // A glass problem never costs the frame: the words still draw, and the viewer's problem list names the title.
    var glassFrames: [UUID: GlassTitles.Frame] = [:]
    func glassProblem(_ id: UUID, _ error: Error) {
      lock.withLock { runtimeProblems[id] = CompositionDiagnostic(itemID: id, message: "Glass unavailable; words shown without it: \(error)") }
    }
    func glassBeneath(_ id: UUID, _ backdrop: CIImage) -> CIImage {
      guard let glass = glassFrames.removeValue(forKey: id) else { return backdrop }
      do { return try GlassTitles.apply(glass, to: backdrop, bounds: bounds) } catch { glassProblem(id, error); return backdrop }
    }
    func render(_ node: CompositorNode, at time: Time) throws -> CIImage {
      guard time >= node.node.start, time < (try node.node.end) else { return clear }
      // F5: an opaque primary gap occludes lower local lanes. A constant image
      // uses the existing CI graph/output pool, with no new per-frame surface.
      if node.node.opaqueBlack { return CIImage(color: .black).cropped(to: bounds) }
      if let transition = node.node.transition {
        // FX-ZOOM: a zoom-through shows ONE side per frame (the cut is at its midpoint), so only that side is drawn.
        let zoomShowsIncoming: Bool? = transition.kind == .zoomThrough
          ? TransitionRenderer.zoom(transition, progress: try TransitionRenderer.progress(transition, at: time)).incoming : nil
        func side(_ id: UUID?, incoming: Bool) throws -> CIImage? {
          if let shows = zoomShowsIncoming, shows != incoming { return nil }
          guard let child = node.children.first(where: { $0.node.itemID == id }) else { return nil }
          let picture = try render(child, at:time)
          // New moving presets own separate cleared canvas buffers. Keep the
          // existing dissolve/dip graph byte-identical to the Night A baseline.
          // The zoom-through uses the STRICT pool (transition rule: capped, throws at the cap, never a one-frame surface).
          if transition.kind == .zoomThrough {
            let layer = try materializedLayer(picture.composited(over:clear).cropped(to:bounds),strict:true)
            if W3Fault.on("EB_FAULT_FXZ_RETAIN") { TransitionRenderer.retainForCheck(layer) }   // FXZ-MEMORY fail-first only
            return layer
          }
          return transition.kind == .slide || transition.kind == .push ? try materializedLayer(picture.composited(over:clear).cropped(to:bounds)) : picture
        }
        let outgoing = try side(transition.outgoingID, incoming: false)
        let incoming = try side(transition.incomingID, incoming: true)
        return try TransitionRenderer.image(transition, outgoing: outgoing, incoming: incoming, at: time, bounds: bounds, colorSpace: colorSpace)
      }
      KeyerKernel.nodeFaults(itemID:node.node.itemID)
      let title = kitPreview[node.node.itemID]?.title ?? node.node.title
      var image=clear
      let effects=ColorPipeline.effects(node.node,policy:instruction.previewPolicy)
      let picture=Self.pictureRect(node,in:bounds)
      var effective=try Self.motionTransform(node.node,at:time,preview:motionPreview[node.node.itemID],picture:picture.size)
      let keyViews: [UUID:KeyerView]=instruction.previewPolicy == .allowLivePreview ?
        Dictionary(uniqueKeysWithValues:KeyerViewStore.shared.snapshot().views.filter { $0.key.itemID == node.node.itemID }.map { ($0.key.effectID,$0.value) }) : [:]
      // One digest per node per frame, with the profile color() actually uses.
      let digest=try ColorKernelDiagnostics.digest(effects,profile:Self.colorProfile(node))
      // WO06 fix 1 (P4 placement): each video layer's LAST processor output (log decoder or
      // grade guard) is materialised at source size in its own encoded space, BEFORE the
      // pointwise working-space conversion, fit and motion. Resampling therefore stays in the
      // encoded domain exactly as before (P4 goldens), while every layer owns its surface.
      var stableError: Error?
      func stable(_ processed: CIImage) -> CIImage {
        let teeth=effects.contains { e in if case .whitenTeeth=e.payload { return e.enabled };return false }
        do { return try materializedLayer(processed,itemID:node.node.itemID,teeth:teeth) } catch { stableError=error; return processed }
      }
      func unavailable(_ error: Error,image: CIImage) -> CIImage {
        ColorKernelDiagnostics.shared.failed(error,itemID:node.node.itemID,digest:digest)
        instruction.resources.receipts?.failed(.init(itemID:node.node.itemID,digest:digest),error)
        lock.withLock { runtimeProblems[node.node.itemID]=CompositionDiagnostic(itemID:node.node.itemID,message:"Color kernel unavailable: \(error)") }
        return offline(size:image.extent.size).transformed(by:CGAffineTransform(translationX:image.extent.minX,y:image.extent.minY))
      }
      var faceContext: FaceFrameContext?
      var faceLookups=[(target:FaceTarget,lookup:FaceLookup)]()
      var faceApplied=false
      var faceUnavailable=false
      var providerRead=false
      func color(_ image: CIImage,profile: InputProfile,unmanaged: Bool,effects: [Effect],at tau: Time,spatialScale: Double,plane: CGSize,stable: ((CIImage) -> CIImage)? = nil) -> CIImage {
        colorInputsForChecks?(node.node.itemID,spatialScale,plane,faceContext,"apply")
        if !providerRead,instruction.previewPolicy == .allowLivePreview,let faceContext {
          providerRead=true
          for pair in faceLookups {
            if case .uncovered=pair.lookup {
              // Priority/status only. Never use a provider result as written data.
              _=faceContext.onDemand?.read(image:image,plane:plane,target:pair.target,at:tau)
            }
          }
        }
        do {
          let faceGeometry: ExportGeometry? = instruction.finalExport && outputCanvas.width < instruction.projectSize.width &&
            outputCanvas.height < instruction.projectSize.height && image.extent.size == instruction.projectSize &&
            (effective == Transform() || (ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_EXPFACE_NATIVE"] == "transform")) &&
            !(ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_EXPFACE_NATIVE"] == "1")
            ? ExportGeometry(source:instruction.projectSize,canvas:outputCanvas) : nil
          let result=try ColorPipeline.apply(effects,profile:profile,to:image,unmanaged:unmanaged,resources:instruction.resources,colorSpace:colorSpace,itemID:node.node.itemID,digest:digest,at:tau,spatialScale:spatialScale,plane:plane,faces:faceContext,stable:stable,views:keyViews,materializeKeySource:WO07Fault.value("pool_fallback") == nil ? nil : { try self.materializedLayer($0,strict:true) },previewPolicy:instruction.previewPolicy,faceGeometry:faceGeometry)
          faceUnavailable=ColorKernelDiagnostics.shared.itemFailed(node.node.itemID,digest:digest)
          // Ordinary colour/LUT entries cannot prove a face mask was applied.
          // Reuse the same effective-entry/zero/identity rules as the render walk.
          let faceBoundary=ColorDomains.boundary(effects,profile:profile,looks:[])
          let faceEntries=effects.enumerated().compactMap { index,effect -> Effect? in
            guard effect.enabled,index != faceBoundary else { return nil }
            if case .whitenTeeth=effect.payload,let context=faceContext,!MaskCombine.provablyZero(effect,at:tau,faces:context) {return effect}
            if case .skinSmooth(let p)=effect.payload,p.amount != 0,p.mix != 0,
              let context=faceContext,ColorPipeline.active([effect],at:tau,faces:context,profile:profile) {
              if FinalCutTeeth.available {return effect}
              if case .found=context.lookup(p.target) {return effect}
            }
            guard effect.masks?.masks.contains(where:{ mask in
                guard mask.enabled else { return false };if case .face=mask.shape { return true };return false
              }) == true,let context=faceContext,let effective=FaceMath.effectiveEntry(effect,context:context),
              !MaskCombine.provablyZero(effective,at:tau,faces:context) else { return nil }
            return effective
          }
          faceApplied = !faceUnavailable && ColorPipeline.active(faceEntries)
          return result
        }
        catch {
          faceUnavailable=true
          return unavailable(error,image:image)
        }
      }
      ColorKernelDiagnostics.shared.beginItem(node.node.itemID,digest:digest)
      if !ColorKernelDiagnostics.shared.itemFailed(node.node.itemID,digest:digest) {
        lock.withLock {
          if runtimeProblems[node.node.itemID]?.message.hasPrefix("Color kernel unavailable:") == true { runtimeProblems.removeValue(forKey:node.node.itemID) }
        }
      }
      let legacy=node.node.legacyEffectOrder == true
      let tau=try node.node.contentTime(at: time)
      var targets=[FaceTarget]()
      func addTarget(_ target: FaceTarget) { if !targets.contains(target) { targets.append(target) } }
      let boundary=ColorDomains.boundary(effects,profile:Self.colorProfile(node),looks:[])
      for (index,effect) in effects.enumerated() where effect.enabled && index != boundary {
        if ColorPipeline.maskedIdentity(effect),!ColorPipeline.showsFaceTint(effect,previewItem:instruction.previewPolicy == .allowLivePreview ? node.node.itemID : nil) { continue }
        switch effect.payload {
        case .heal(let p):addTarget(p.target)
        case .skinSmooth(let p):if p.amount != 0 && p.mix != 0 && !FinalCutTeeth.available { addTarget(p.target) }
        // Normal FCP route: Whiten Teeth needs no face lookup (its mask comes from the entry picture).
        case .whitenTeeth(let p):if p.mix != 0 && !FinalCutTeeth.available {addTarget(p.target)}
        default:break
        }
        for mask in effect.masks?.masks ?? [] where mask.enabled {
          if case .face(let p)=mask.shape {
            if p.region.modelOnly || (p.region == .eyes && FinalCutTeeth.available) {continue}
            addTarget(p.target)
          }
        }
      }
      var healPending=false
      if node.layer != nil,!targets.isEmpty {
        faceLookups=targets.map { (target:$0,lookup:faces.faceFrame(itemID:node.node.itemID,target:$0,at:tau)) }
        for effect in effects where effect.enabled {
          guard case .heal(let p)=effect.payload,!ColorPipeline.maskedIdentity(effect),
            let pair=faceLookups.first(where:{ $0.target == p.target }) else { continue }
          guard case .found=pair.lookup else { continue } // foreign/missing targets never read spots
          for spot in p.spots where spot.enabled {
            switch faces.spotFrame(itemID:node.node.itemID,effectID:effect.id,spotID:spot.id,at:tau) {
            case .uncovered:healPending=true
            case .found(_,let header):if header == nil { healPending=true }
            case .missing:break
            }
          }
        }
        if instruction.previewPolicy == .committedOnly,(healPending || faceLookups.contains(where:{ if case .uncovered=$0.lookup { return true };return false })) {
          let message="analysis_incomplete: face reading not finished at \(requestedTime)"
          instruction.recordAnalysisFailure(message,at:requestedTime)
          throw EditError.invalid(message)
        }
        faceContext=FaceFrameContext(lookups:faceLookups,itemID:node.node.itemID,at:tau,resources:faces,
          onDemand:instruction.previewPolicy == .allowLivePreview ? FaceOnDemand() : nil)
      } else if node.layer != nil,effects.contains(where:{ effect in
        if case .whitenTeeth(let p)=effect.payload,effect.enabled,p.mix != 0,FinalCutTeeth.available { return true }
        if case .skinSmooth(let p)=effect.payload,effect.enabled,p.amount != 0,p.mix != 0,FinalCutTeeth.available { return true }
        return effect.enabled && effect.masks?.masks.contains(where:{ mask in
          guard mask.enabled else { return false };if case .face=mask.shape { return true };return false
        }) == true
      }) {
        // An inert face-masked entry still has an attached footage context, but
        // performs no target lookup, priority request or pixel work.
        faceContext=FaceFrameContext(lookups:[],itemID:node.node.itemID,at:tau,resources:faces)
      }
      colorInputsForChecks?(node.node.itemID,1,node.layer?.originalPlaneSize ?? .zero,faceContext,"active")
      let active=ColorPipeline.active(effects,at:tau,faces:faceContext,profile:Self.colorProfile(node))
      if legacy ? Self.legacyRefuses(effects) : (active || ColorPipeline.refuses(effects,profile:Self.colorProfile(node))) { keys.append(.init(itemID:node.node.itemID,digest:digest,usesImageKernel:ColorPipeline.usesImageKernel(effects,profile:Self.colorProfile(node)))) }
      let legacyLUT=legacy && effects.contains { e in
        if case .customLUT(let r)=e.payload { return e.enabled && r.enabled };return false
      }
      var unmanaged=false
      var spatialScale=1.0
      var fittedCrop: CGRect?
      var glassPreviewed=false,glassFit=CGAffineTransform.identity
      var glassRead: (bodies: [GlassTitles.Body], width: Int, height: Int, extent: CGRect)?
      if let layer=node.layer {
        let plane = layer.originalPlaneSize ?? {
          let size = MotionModel.uprightSize(layer.segment.asset)
          return CGSize(width: size.width, height: size.height)
        }()
        if layer.blank { image=clear }
        else if layer.offline { image=offline(size:instruction.projectSize) }
        else if layer.segment.asset.kind == .stillImage {
          // New still lists use managed decoding. The migrated LUT-first
          // mode alone preserves the old unmanaged still input.
          lock.lock()
          let key="\(legacyLUT)|\(layer.segment.asset.path)|\(layer.segment.asset.identity.fileSize)|\(layer.segment.asset.identity.modificationDate.timeIntervalSinceReferenceDate)|\(layer.segment.asset.identity.volumeUUIDString ?? "")|\(layer.segment.asset.identity.fileIdentifier ?? 0)|\(String(describing: layer.sourceStamp))"
          let cached=stills[key];lock.unlock()
          if let cached { image=cached }
          else if let loaded=CIImage(contentsOf:URL(fileURLWithPath:layer.segment.asset.path),options:legacyLUT ? [.applyOrientationProperty:true,.colorSpace:NSNull()] : [.applyOrientationProperty:true]) {
            image=loaded;lock.lock();stills[key]=loaded;lock.unlock()
          } else { reportUnavailable(layer);image=offline(size:instruction.projectSize) }
        } else if let pixels = try layer.segment.asset.alpha == nil && !layer.segment.usesMappedFrames ? source(layer.trackID)
          : { (side: CVPixelBuffer) in observe?(side, layer.trackID); return side }(
            try alphaReader.frame(asset: layer.segment.asset,
              at: layer.segment.usesMappedFrames ? layer.segment.frameTime(at: time) : layer.segment.mediaTime(at: time), stamp: layer.sourceStamp)) {
          ColorKernelDiagnostics.shared.recordSourceFormat(CVPixelBufferGetPixelFormatType(pixels),itemID:node.node.itemID)
          let managedAB=ProcessInfo.processInfo.environment["EDITBETTER_LOG_DECODE"] == "managed"
          // Compatibility mode reproduces the historical single-LUT decode.
          // New normal-video lists NEVER select unmanaged chroma reconstruction.
          unmanaged = !managedAB && (node.node.inputProfile.isLog || legacyLUT)
          let raw=unmanaged ? try VideoColorPolicy.codeImage(pixels,declared:layer.color,reconstructChroma:active && !legacy)
            : VideoColorPolicy.image(pixels,declared:layer.color)
          let prepared = layer.segment.asset.alpha == nil ? raw : AlphaDecode.prepare(raw, asset: layer.segment.asset)
          if legacy {
            let decoded=unmanaged ? try materializedLayer(prepared) : prepared
            image=try ColorPipeline.legacyLUT(effects,profile:node.node.inputProfile,to:decoded,unmanaged:unmanaged,resources:instruction.resources,colorSpace:colorSpace)
            unmanaged=false
          } else { image=prepared }
          image=image.transformed(by:Self.coreImageTransform(layer.preferred,size:raw.extent.size))
          let upright=plane
          if upright.width > 0 && upright.height > 0 {
            let sx=Double(image.extent.width)/Double(upright.width),sy=Double(image.extent.height)/Double(upright.height)
            faceContext=faceContext?.rescaled(x:sx,y:sy)
            if sx.isFinite && sy.isFinite && sx > 0 && abs(sx-sy) <= 0.01*max(sx,sy) { spatialScale=sx }
            else {
              FileHandle.standardError.write(Data("Spatial scale disagrees across axes for \(node.node.itemID); using 1.\n".utf8))
            }
          }
        } else { reportUnavailable(layer);image=offline(size:instruction.projectSize) }
        if layer.segment.asset.kind == .stillImage, layer.segment.asset.alpha != nil { image = AlphaDecode.prepare(image, asset: layer.segment.asset) }
        if let preview = try pausedGraphic
          ? graphicPreview?.image(asset:layer.segment.asset,itemID:node.node.itemID,at:time,mediaTime:layer.segment.mediaTime(at:time))
          : graphicPreview?.draftImage(asset:layer.segment.asset,itemID:node.node.itemID,mediaTime:layer.segment.mediaTime(at:time)) {
          // Keep the ordinary decoded source for recomposition after cancel/commit. Replace only its
          // upright input; grading, fit, transform/crop/opacity and lane order continue below.
          image=CIImage(cgImage:preview);unmanaged=false;glassPreviewed=true
          spatialScale=Double(preview.width)/max(1,Double(plane.width))
        }
        if legacy && layer.segment.asset.kind == .stillImage {
          image=try ColorPipeline.legacyLUT(effects,profile:node.node.inputProfile,to:image,unmanaged:legacyLUT,resources:instruction.resources,colorSpace:colorSpace)
        }
        if !legacy {
          if !faceLookups.isEmpty { FaceMaskKernel.frameFaults() }
          image=color(image,profile:node.node.inputProfile,unmanaged:unmanaged,effects:effects,at:tau,spatialScale:spatialScale,plane:plane,stable:(layer.segment.asset.kind == .videoAudio || layer.segment.asset.kind == .videoOnly) && !layer.blank && !layer.offline ? stable : nil)
          if let stableError { throw stableError }
        }
        if !faceLookups.isEmpty {
          let state: FaceItemFrameState
          if healPending || faceLookups.contains(where:{ if case .uncovered=$0.lookup { return true };return false }) {
            state = .pending("not_confirmed");faceFinal=false
          } else if let missing=faceLookups.compactMap({ pair -> String? in
            if case .missing(let reason)=pair.lookup { return reason };return nil
          }).first { state = .missing(missing) }
          else if faceUnavailable { state = .missing("failed") }
          else if effects.contains(where:{ effect in
            guard case .heal=effect.payload else { return false }
            return ColorPipeline.active([effect],at:tau,faces:faceContext,profile:Self.colorProfile(node))
          }) { state = .applied }
          else { state = faceApplied ? .applied : .notNeeded }
          faceItems.append(.init(itemID:node.node.itemID,state:state))
        }
        let extent=image.extent
        if extent.width > 0 && extent.height > 0 {
          image=image.transformed(by:CGAffineTransform(translationX:-extent.minX,y:-extent.minY))
          let fit=min(bounds.width/extent.width,bounds.height/extent.height)
          let fitted = CGRect(x: (bounds.width-extent.width*fit)/2, y: (bounds.height-extent.height*fit)/2,
            width: extent.width*fit, height: extent.height*fit)
          // Exact fits retain main's finite path, including its sampling at rotated edges.
          // Otherwise extend decoded edges, but defer the crop until AFTER motion so CI
          // can concatenate fit and motion into one sampling operation.
          if fit != 1 || fitted != bounds {
            image=image.clampedToExtent()
            fittedCrop=fitted
          }
          image=image.transformed(by:CGAffineTransform(scaleX:fit,y:fit))
            .transformed(by:CGAffineTransform(translationX:fitted.minX,y:fitted.minY))
          glassFit=CGAffineTransform(translationX:-extent.minX,y:-extent.minY).concatenating(CGAffineTransform(scaleX:fit,y:fit))
            .concatenating(CGAffineTransform(translationX:fitted.minX,y:fitted.minY))
        }
        // GLASS: a glass title's shape pass at the SAME source time; never under a provisional (draft/preview) picture,
        // whose words may differ from the finished movie's: those frames show the words without glass until it lands.
        if !glassPreviewed,!layer.blank,!layer.offline,extent.width > 0,extent.height > 0,let companion=GlassTitles.companion(of:layer.segment.asset) {
          let at=try layer.segment.usesMappedFrames ? layer.segment.frameTime(at:time) : layer.segment.mediaTime(at:time)
          do {
            let read=try GlassTitles.bodies(companion,at:at) { scan in
              try alphaReader.read(asset:companion,at:at) { (scan($0),CVPixelBufferGetWidth($0),CVPixelBufferGetHeight($0)) }
            }
            glassRead=(read.bodies,read.width,read.height,extent)
          } catch { glassProblem(node.node.itemID,error) }
        }
      } else {
        if let title {
          image = try TitleRenderer.image(title, canvas: bounds.size,
            elapsed: MotionTime.seconds(try time - node.node.itemStart), remaining: MotionTime.seconds(try node.node.itemEnd - time), colorSpace: colorSpace)
        } else {
          for child in node.children {
            // GLASS: a glass title inside a compound refracts the compound's own picture beneath it (H3).
            let picture=try render(child, at: time)
            image=picture.composited(over:glassBeneath(child.node.itemID,image)).cropped(to:bounds)
          }
        }
        if legacy {
          image=try ColorPipeline.legacyLUT(effects,profile:.rec709,to:image,unmanaged:false,resources:instruction.resources,colorSpace:colorSpace)
        } else {
          image=color(image,profile:.rec709,unmanaged:false,effects:effects,at:tau,spatialScale:1,plane:bounds.size,stable:TransitionRenderer.h4OffForCheck ? nil : stable)
          if let stableError { throw stableError }
        }
      }
      // WO-05 D2 block order: crop in picture space, then scale/rotation/position, then opacity,
      // with the Transform evaluated at this frame's time (MR-03, MR-04).
      let matteView=effects.contains { keyViews[$0.id] == .matte && $0.enabled && $0.payload.kind == "keyer" } && !keyViews.values.contains(.original)
      let fades = kitPreview[node.node.itemID].map { $0.videoFades } ?? node.node.videoFades
      if !matteView && fades != nil {
        effective.opacity *= FadeMath.gain(fades, start: node.node.itemStart, end: node.node.itemEnd, at: time, suspended: node.node.suspendedEdges)
      }
      if !matteView,let title {
        effective.opacity *= TitleBuildMath.factors(title,
          elapsed: MotionTime.seconds(try time - node.node.itemStart), remaining: MotionTime.seconds(try node.node.itemEnd - time)).alpha
      }
      if matteView { effective.opacity=1 }
      if !matteView,let g=glassRead {
        let matrix=Self.blockMatrix(effective,in:bounds)
        let crop=Self.blockCrop(effective,picture:picture,fittedCrop:fittedCrop)
        // Crop and opacity (fades included) apply to the FINISHED glass; a rotated crop leaves the glass uncropped (LATER).
        if crop.map({ !$0.isNull && !$0.isEmpty }) ?? true {
          glassFrames[node.node.itemID]=GlassTitles.frame(g.bodies,maskSize:(g.width,g.height),extent:g.extent,toCanvas:glassFit.concatenating(matrix),
            opacity:effective.opacity,crop:crop.flatMap { effective.rotation.truncatingRemainder(dividingBy:90) == 0 ? $0.applying(matrix) : nil },bounds:bounds)
        }
      }
      image=apply(effective,picture:picture,fittedCrop:fittedCrop,frame:Self.motionFrame(node.node,preview:motionPreview[node.node.itemID]),to:image,in:bounds,tuck:tuck)
      // FX-PUNCH: a Blur Punch-In row's look (blur, red/blue split, desaturation) on the moved layer, inside its
      // ~1 s window only; everywhere else nothing here runs and the frame is exactly what it was.
      if !matteView,let moves=node.node.moves,
        let look=BlurPunchIn.look(rows:motionPreview[node.node.itemID]?.moves ?? moves.rows,context:moves.context,at:tau) {
        image=try BlurPunchIn.apply(look,to:image,bounds:bounds)
      }
      if legacy {
        do { image=try applyEffects(effects,to:image) }
        catch { image=unavailable(error,image:image) }
      }
      if WO07Fault.value("fastpath_offset") != nil,!effects.contains(where: { e in if case .keyer(let p)=e.payload { return e.enabled && p.key != nil };return false }) { image=try KeyerKernel.fastpathFault(image) }
      return image.cropped(to:bounds)
    }
    var canvas = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: bounds)
    for root in instruction.roots {
      if WO07Fault.value("display_blend") != nil,root.node.effects.contains(where: { if case .keyer(let p)=$0.payload { return $0.enabled && p.key != nil };return false }) {
        KeyerKernel.acted("display_blend")
        let foreground=try render(root,at:time)
        let f=foreground.matchedFromWorkingSpace(to:colorSpace) ?? foreground
        let b=canvas.matchedFromWorkingSpace(to:colorSpace) ?? canvas
        let d=f.composited(over:b).cropped(to:bounds)
        canvas=d.matchedToWorkingSpace(from:colorSpace) ?? d
      } else {
        // Preserve the original graph's evaluation/ownership on the real path.
        let picture = try render(root, at: time)
        // GLASS: a glass title first draws its glass into the picture beneath it, then its own movie goes on top.
        canvas = picture.composited(over: glassBeneath(root.node.itemID, canvas)).cropped(to: bounds)
      }
    }
    if let table = instruction.captions, let overlay = CaptionRenderer.overlay(table, time: time, canvas: instruction.projectSize) {
      if table.style.usesDisplayBlend {
        let foreground = overlay.matchedFromWorkingSpace(to: colorSpace) ?? overlay
        let background = canvas.matchedFromWorkingSpace(to: colorSpace) ?? canvas
        let display = foreground.composited(over: background).cropped(to: bounds)
        canvas = display.matchedToWorkingSpace(from: colorSpace) ?? display
      } else {
        canvas = overlay.composited(over: canvas).cropped(to: bounds)
      }
    }

    let completedItems=faceItems,completedKeys=keys,completedFinal=faceFinal,generation=faces.generationID
    return (canvas,keys,{
      if let overriddenFaceStatus { return overriddenFaceStatus }
      guard !completedItems.isEmpty else { return .notNeeded }
      let neededItems=completedItems.filter { $0.state != .notNeeded }
      guard !neededItems.isEmpty else { return .notNeeded }
      let items=neededItems.map { item -> FaceItemFrameStatus in
        if item.state == .applied,ColorKernelDiagnostics.shared.anyFailed(completedKeys.filter { $0.itemID == item.itemID }) {
          return .init(itemID:item.itemID,state:.missing("failed"))
        }
        return item
      }
      return FaceFrameStatus(faceDataGeneration:generation,final:completedFinal,items:items)
    })
    }
  }
  private func applyEffects(_ effects: [Effect], to input: CIImage) throws -> CIImage {
    guard !Self.legacyRefuses(effects) else { throw EditError.invalid("Keyer / matte requires positional effect order; legacy order cannot render it") }
    return effects.reduce(input) { ColorPipeline.spatial($1,to:$0) }
  }
  /// WO-05 MR-01 (deprecated for production): static-content checks only, see `image(_:source:)`.
  @available(*, deprecated, message: "Pass the frame's timeline time: render(_:at:source:to:captureScope:) (WO-05 MR-01)")
  @discardableResult public func render(
    _ instruction: FrameInstruction, source: (CMPersistentTrackID) -> CVPixelBuffer?,
    to output: CVPixelBuffer, captureScope: Bool = false
  ) throws -> CVPixelBuffer? {
    try render(instruction, at: instruction.globalTime(instruction.timeRange.start), source: source, to: output, captureScope: captureScope)
  }
  @discardableResult public func render(
    _ instruction: FrameInstruction, at time: Time, source: (CMPersistentTrackID) -> CVPixelBuffer?,
    to output: CVPixelBuffer, captureScope: Bool = false,
    observe: ((CVPixelBuffer, CMPersistentTrackID) -> Void)? = nil,
    faceStatus: ((FaceFrameStatus) -> Void)? = nil
  ) throws -> CVPixelBuffer? {
    return try autoreleasepool {
    let outputSize=CGSize(width:CVPixelBufferGetWidth(output),height:CVPixelBufferGetHeight(output))
    let (sourceImage,colorKeys,status)=try composed(instruction,at:time,source:source,outputSize:outputSize,observe:observe)
    // Resolve only after CI has completed the actual output and unavailable
    // replacement. Late mask/tint failures can never produce an applied badge.
    defer { faceStatus?(status()) }
    return try drawOutput(instruction, image: sourceImage, to: output, captureScope: captureScope,
      failed: { ColorKernelDiagnostics.shared.anyFailed(colorKeys) },
      replacement: { try self.composed(instruction,at:time,source:source,outputSize:outputSize,observe:observe).image })
    }
  }
  /// Shared output conversion, scaling, float scope tap and pixel-buffer tagging.
  private func drawOutput(_ instruction: FrameInstruction, image sourceImage: CIImage, to output: CVPixelBuffer,
    captureScope: Bool, failed: () -> Bool, replacement: () throws -> CIImage) throws -> CVPixelBuffer? {
    let outputSize = CGSize(width: CVPixelBufferGetWidth(output), height: CVPixelBufferGetHeight(output))
    func outputImage(_ source: CIImage) -> CIImage {
      var image=source
    if instruction.fitOutput {
      let canvas = instruction.exportCanvas ?? outputSize
      let fill=instruction.finalExport && !(ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_SHARE_FIT"] == "1")
      let geometry=ExportGeometry(source:instruction.projectSize,canvas:canvas,fill:fill)
      image = geometry.mapped(image).transformed(by:CGAffineTransform(translationX:0,y:outputSize.height-canvas.height))
      image = image.composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: outputSize)))
    } else {
      image = image.transformed(by: CGAffineTransform(scaleX: outputSize.width / instruction.projectSize.width,
        y: outputSize.height / instruction.projectSize.height))
    }
      return image
    }
    let image=outputImage(sourceImage)
    Self.tag(output)
    if captureScope {
      let width = CVPixelBufferGetWidth(output), height = CVPixelBufferGetHeight(output)
      let key = "\(width)x\(height)"
      let pool = try scopePoolLock.withLock { () throws -> CVPixelBufferPool in
        if let pool = scopePools[key] { return pool }
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil,
          [kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_64RGBAHalf,
            kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
          &pool) == kCVReturnSuccess, let pool else { throw RenderError.missingFrame }
        if scopePools.count >= 4 { scopePools.removeAll() }
        scopePools[key] = pool; return pool
      }
      var tapped: CVPixelBuffer?
      guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &tapped) == kCVReturnSuccess,
        let tapped else { throw RenderError.missingFrame }
      Self.tag(tapped)
      // This owned float surface precedes all AVFoundation output conversion.
      try renderAndWait(image, to: tapped, bounds: CGRect(origin: .zero, size: outputSize),
        colorSpace: floatColorSpace)
      if failed() {
        let replacement=try replacement()
        let unavailable=outputImage(replacement)
        try renderAndWait(unavailable,to:tapped,bounds:CGRect(origin:.zero,size:outputSize),colorSpace:floatColorSpace)
      }
      if CVPixelBufferGetPixelFormatType(output) == kCVPixelFormatType_64RGBAHalf {
        CVPixelBufferLockBaseAddress(tapped, .readOnly)
        CVPixelBufferLockBaseAddress(output, [])
        defer { CVPixelBufferUnlockBaseAddress(output, []); CVPixelBufferUnlockBaseAddress(tapped, .readOnly) }
        guard let src = CVPixelBufferGetBaseAddress(tapped), let dst = CVPixelBufferGetBaseAddress(output)
        else { throw RenderError.missingFrame }
        for row in 0..<height {
          memcpy(dst.advanced(by: row * CVPixelBufferGetBytesPerRow(output)),
            src.advanced(by: row * CVPixelBufferGetBytesPerRow(tapped)), width * 8)
        }
      } else {
        try renderAndWait(image, to: output, bounds: CGRect(origin: .zero, size: outputSize), colorSpace: floatColorSpace)
      }
      return tapped
    }
    try renderAndWait(
      image, to: output, bounds: CGRect(origin: .zero, size: outputSize), colorSpace: floatColorSpace)
    if failed() {
      let replacement=try replacement()
      try renderAndWait(outputImage(replacement),to:output,bounds:CGRect(origin:.zero,size:outputSize),colorSpace:floatColorSpace)
    }
    return nil
  }
  fileprivate func drawRendered(_ pixels: CVPixelBuffer, instruction: FrameInstruction,
    to output: CVPixelBuffer, captureScope: Bool) throws -> CVPixelBuffer? {
    try autoreleasepool {
      let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
      let metadata = VideoColorMetadata(width: Int(size.width), height: Int(size.height),
        primaries: AVVideoColorPrimaries_ITU_R_709_2, transfer: AVVideoTransferFunction_ITU_R_709_2, matrix: AVVideoYCbCrMatrix_ITU_R_709_2)
      let image = VideoColorPolicy.image(pixels, declared: metadata).transformed(by:
        CGAffineTransform(scaleX: instruction.projectSize.width / size.width, y: instruction.projectSize.height / size.height))
      return try drawOutput(instruction, image: image, to: output, captureScope: captureScope, failed: { false }, replacement: { image })
    }
  }
  /// The one built-in block (WO-05 D2, MR-04): crop inward from the FITTED PICTURE edges
  /// (`picture`, Core Image y-up, so `cropBottom` lifts `minY`), then scale and rotation about the
  /// canvas centre and position (+Y up), then opacity. Static and animated nodes alike.
  /// The block's crop in picture space (nil = uncropped); shared by `apply` and the glass of a glass title.
  static func blockCrop(_ t: Transform, picture: CGRect, fittedCrop: CGRect?) -> CGRect? {
    var crop = fittedCrop
    if t.cropLeft != 0 || t.cropRight != 0 || t.cropTop != 0 || t.cropBottom != 0 {
      let userCrop = CGRect(
          x: picture.minX + t.cropLeft, y: picture.minY + t.cropBottom,
          width: max(0, picture.width - t.cropLeft - t.cropRight),
          height: max(0, picture.height - t.cropTop - t.cropBottom))
      crop = crop.map { $0.intersection(userCrop) } ?? userCrop
    }
    return crop
  }
  /// Scale and rotation about the canvas centre, then position; shared by `apply` and the glass of a glass title.
  static func blockMatrix(_ t: Transform, in bounds: CGRect) -> CGAffineTransform {
    CGAffineTransform(translationX: -bounds.midX, y: -bounds.midY).concatenating(
      CGAffineTransform(scaleX: t.scaleX, y: t.scaleY)
    ).concatenating(CGAffineTransform(rotationAngle: t.rotation * .pi / 180)).concatenating(
      CGAffineTransform(translationX: bounds.midX + t.x, y: bounds.midY + t.y))
  }
  private func apply(_ t: Transform, picture: CGRect, fittedCrop: CGRect?, frame: PictureFrame?, to input: CIImage, in bounds: CGRect, tuck: Double) -> CIImage {
    var image = input
    let crop = Self.blockCrop(t, picture: picture, fittedCrop: fittedCrop)
    let matrix = Self.blockMatrix(t, in: bounds)
    image = image.transformed(by: matrix)
    if let crop {
      if crop.isNull || crop.isEmpty {
        image = CIImage.empty()
      } else if t.rotation.truncatingRemainder(dividingBy: 90) == 0 {
        image = image.cropped(to: crop.applying(matrix))
      } else {
        // A bounding rectangle would leak the clamped source outside a rotated picture.
        // Transform only its alpha outline; the source itself is sampled once above.
        let mask = CIImage(color: .white).cropped(to: crop).transformed(by: matrix)
        image = image.applyingFilter("CIBlendWithAlphaMask", parameters: [
          kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: crop.applying(matrix)),
          kCIInputMaskImageKey: mask])
          .cropped(to: crop.applying(matrix))
      }
    }
    // No active frame takes EXACTLY the old path: no extra crop, composite or filter.
    if let frame, frame.borderWidth > 0 || frame.shadowOpacity > 0 {
      let outline = CGRect(x: picture.minX + t.cropLeft, y: picture.minY + t.cropBottom,
        width: max(0, picture.width - t.cropLeft - t.cropRight),
        height: max(0, picture.height - t.cropTop - t.cropBottom))
      if frame.borderWidth > 0 {
        // Outward ring in local space; independent axis insets keep screen thickness constant.
        let outer = outline.insetBy(dx: -frame.borderWidth / t.scaleX, dy: -frame.borderWidth / t.scaleY)
        let color = CIColor(red: frame.borderColor[0], green: frame.borderColor[1], blue: frame.borderColor[2])
        // Tuck one project/output pixel under the picture so fractional raster coverage
        // cannot leave a transparent hairline between two independently sampled edges.
        let inside = CIImage(color: .white).cropped(to: outline.insetBy(dx: tuck / t.scaleX, dy: tuck / t.scaleY))
        let ring = CIImage(color: color).cropped(to: outer)
          .applyingFilter("CISourceOutCompositing", parameters: [kCIInputBackgroundImageKey: inside])
          .transformed(by: matrix)
        image = image.composited(over: ring)
      }
      if frame.shadowOpacity > 0 {
        // Alpha of picture + ring, in project space AFTER the transform; never clamp its edges.
        var shadow = image.applyingFilter("CIColorMatrix", parameters: [
          "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
          "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
          "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
          "inputAVector": CIVector(x: 0, y: 0, z: 0, w: frame.shadowOpacity)])
        if frame.shadowBlur > 0 {
          shadow = shadow.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: frame.shadowBlur])
        }
        let angle = frame.shadowAngle * .pi / 180
        shadow = shadow.transformed(by: CGAffineTransform(
          translationX: frame.shadowDistance * cos(angle), y: frame.shadowDistance * sin(angle)))
        image = image.composited(over: shadow)
      }
    }
    if t.opacity != 1 {
      image = image.applyingFilter(
        "CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: t.opacity)])
    }
    return image
  }
  /// Read-only observation for the offline-slate cache regression check.
  public var offlineCacheCountForChecks: Int { lock.withLock { offlineImages.count } }
  public func unavailableImage(size: CGSize) -> CIImage { offline(size:size) }
  private func offline(size: CGSize) -> CIImage {
    let key = "\(Int(size.width))x\(Int(size.height))"
    lock.lock()
    let cached = offlineImages[key]
    lock.unlock()
    if let cached { return cached }
    let width = Int(size.width)
    let height = Int(size.height)
    guard
      let bitmap = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else {
      return CIImage(color: CIColor(red: 0.65, green: 0.03, blue: 0.03)).cropped(
        to: CGRect(origin: .zero, size: size))
    }
    bitmap.setFillColor(CGColor(colorSpace: colorSpace, components: [0.65, 0.03, 0.03, 1])!)
    bitmap.fill(CGRect(origin: .zero, size: size))
    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, max(24, size.height / 15), nil)
    let string = NSAttributedString(
      string: "Media offline",
      attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(
          gray: 1, alpha: 1),
      ])
    let line = CTLineCreateWithAttributedString(string)
    let text = CTLineGetBoundsWithOptions(line, [])
    bitmap.textPosition = CGPoint(
      x: (size.width - text.width) / 2, y: (size.height - text.height) / 2)
    CTLineDraw(line, bitmap)
    let result = CIImage(cgImage: bitmap.makeImage()!)
    lock.lock()
    offlineImages[key] = result
    lock.unlock()
    return result
  }
  public func waveform(_ buffer: CVPixelBuffer, columns: Int = 128, rows: Int = 101) -> LumaWaveform
  {
    let width = columns
    let height = 144
    let image = CIImage(cvPixelBuffer: buffer).transformed(
      by: CGAffineTransform(
        scaleX: Double(width) / Double(CVPixelBufferGetWidth(buffer)),
        y: Double(height) / Double(CVPixelBufferGetHeight(buffer))))
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    pixels.withUnsafeMutableBytes {
      context.render(
        image, toBitmap: $0.baseAddress!, rowBytes: width * 4,
        bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBA8,
        colorSpace: colorSpace)
    }
    var bins = [UInt32](repeating: 0, count: columns * rows)
    for y in 0..<height {
      for x in 0..<width {
        let p = (y * width + x) * 4
        let luma =
          (0.2126 * Double(pixels[p]) + 0.7152 * Double(pixels[p + 1]) + 0.0722
            * Double(pixels[p + 2])) / 255
        let row = min(rows - 1, max(0, Int((luma * Double(rows - 1)).rounded())))
        bins[row * columns + x] += 1
      }
    }
    return LumaWaveform(columns: columns, rows: rows, bins: bins)
  }
}
public struct LumaWaveform: Sendable {
  public var columns: Int
  public var rows: Int
  public var bins: [UInt32]
}

public final class FrameCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
  public var sourcePixelBufferAttributes: [String: any Sendable]? {
    [
      kCVPixelBufferPixelFormatTypeKey as String: [
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_32BGRA,
      ], kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
  }
  public var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
    [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf,
      kCVPixelBufferMetalCompatibilityKey as String: true,
      kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int](),
    ]
  }
  public var supportsWideColorSourceFrames: Bool { true }
  public var supportsHDRSourceFrames: Bool { true }
  private let queue = DispatchQueue(label: "EditBetter.compositor", autoreleaseFrequency: .workItem)
  private let cancellation = CancellationGeneration()
  private let engine = try? MetalFrameEngine.shared()
  public func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}
  public func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
    let token = cancellation.token()
    let observed = SourceFrameObserver.isActive ? SourceFrameObserver.shared.beginRequest() : nil
    let requested = ContinuousClock.now
    queue.async { [self] in
      guard cancellation.isCurrent(token) else {
        if let observed { SourceFrameObserver.shared.finishRequest(observed, state: .failed) }
        request.finishCancelledRequest()
        return
      }
      do {
        guard let engine else { throw RenderError.noMetal }
        guard let instruction = request.videoCompositionInstruction as? FrameInstruction else {
          throw RenderError.invalidInstruction
        }
        guard let output = request.renderContext.newPixelBuffer() else {
          throw RenderError.missingFrame
        }
        let renderStarted = ContinuousClock.now
        let compositionTime = try instruction.globalTime(request.compositionTime)
        let start = RenderMetrics.shared.measuring ? renderStarted : nil
        let keep = instruction.delivery?.capturesSources == true
        var kept: [CMPersistentTrackID: CVPixelBuffer] = [:]
        var frameSnapshot = instruction.previewPolicy == .allowLivePreview ? PreviewFrameSnapshot.capture() : nil
        let previewGenerations = frameSnapshot?.generations
        var bound = frameSnapshot.map(PreviewFrameSnapshot.bind)
        defer { if let bound { PreviewFrameSnapshot.unbind(bound) } }
        // WO-05 MR-01: the frame's own timeline time reaches the engine.
        var faceStatus: FaceFrameStatus?
        var fromRender: RenderKey?
        let scope: CVPixelBuffer?
        let layer = instruction.rendered
        let generationMatches = layer.map { RenderInputs.generation == $0.generation } ?? false
        if let layer, instruction.previewPolicy == .allowLivePreview,
          (generationMatches || RenderFault.on("EB_FAULT_RENDER_IGNORE_GENERATION")), !RenderOverrides.active(instruction),
          let pixels = request.sourceFrame(byTrackID: layer.trackID) {
          if keep {
            for live in instruction.layers where !live.offline && !live.blank {
              if live.segment.asset.alpha != nil || live.segment.usesMappedFrames {
                let at = try live.segment.usesMappedFrames ? live.segment.frameTime(at: compositionTime) : live.segment.mediaTime(at: compositionTime)
                kept[live.trackID] = try engine.alphaReader.frame(asset: live.segment.asset, at: at, stamp: live.sourceStamp)
              } else if let source = request.sourceFrame(byTrackID: live.trackID) { kept[live.trackID] = source }
            }
          }
          scope = try engine.drawRendered(pixels, instruction: instruction, to: output, captureScope: instruction.delivery != nil)
          fromRender = layer.key
        } else {
          if layer != nil, instruction.previewPolicy == .allowLivePreview, generationMatches, !RenderOverrides.active(instruction) { instruction.reportRenderUnavailable() }
          scope = try engine.render(instruction, at: compositionTime, source: { trackID in
            let buffer = request.sourceFrame(byTrackID: trackID)
            if let observed, let buffer {
              SourceFrameObserver.shared.record(buffer, request: observed, instruction: instruction,
                at: compositionTime, trackID: trackID)
            }
            if keep, let buffer { kept[trackID] = buffer }
            return buffer
          }, to: output, captureScope: instruction.delivery != nil,
          // L3a path B: alpha layers never call request.sourceFrame; their side-read
          // buffer is the picture's source, so it carries the same request-scoped receipt.
          observe: (keep || observed != nil) ? { buffer, trackID in
            if let observed {
              SourceFrameObserver.shared.record(buffer, request: observed, instruction: instruction,
                at: compositionTime, trackID: trackID)
            }
            if keep { kept[trackID] = buffer }
          } : nil, faceStatus: { faceStatus=$0 })
        }
        if let binding = bound { PreviewFrameSnapshot.unbind(binding); bound = nil }
        frameSnapshot = nil
        if let start { RenderMetrics.shared.record(start.duration(to: .now)) }
        guard cancellation.isCurrent(token) else {
          if let observed { SourceFrameObserver.shared.finishRequest(observed, state: .failed) }
          request.finishCancelledRequest()
          return
        }
        if let observed { SourceFrameObserver.shared.finishRequest(observed, state: .rendered) }
        let rendered = ContinuousClock.now
        instruction.delivery?.publish(
          ComposedFrameReceipt(
            time: compositionTime, buffer: scope ?? output,
            requestStarted: requested, renderStarted: renderStarted, rendered: rendered,
            sources: kept, instruction: keep ? instruction.withoutDelivery() : nil,
            previewGenerations: previewGenerations, faceStatus: faceStatus, fromRender: fromRender))
        request.finish(withComposedVideoFrame: output)
      } catch {
        if let observed { SourceFrameObserver.shared.finishRequest(observed, state: .failed) }
        if cancellation.isCurrent(token) {
          request.finish(with: error)
        } else {
          request.finishCancelledRequest()
        }
      }
    }
  }
  public func cancelAllPendingVideoCompositionRequests() {
    cancellation.cancel()
  }
}

public struct ComposedViewerFrame: @unchecked Sendable {
  public var time: Time, image: CGImage, buffer: CVPixelBuffer
  public var previewGenerations: PreviewGenerations? = nil
  public var kept: PreviewSources? = nil
  public var faceStatus: FaceFrameStatus? = nil
}
public actor HeadlessFrameRenderer {
  private let package: CompositionPackage
  private let generator: AVAssetImageGenerator
  private let floatDelivery: CompositorFrameDelivery
  private var floatGeneration: UInt64 = 0
  private var cachedFrames: [ComposedViewerFrame] = []
  public init(_ package: CompositionPackage, keepSources: Bool = false) throws {
    guard MetalFrameEngine.isAvailable else { throw RenderError.noMetal }
    self.package = package
    // Returned PreviewSources own the capture. Keeping historic source receipts
    // as well exhausts the alpha pool when a title overlaps a multi-clip list.
    floatDelivery = CompositorFrameDelivery(historyLimit: keepSources ? 0 : 12, capturesSources: keepSources)
    generator = AVAssetImageGenerator(asset: package.composition)
    let delivered = package.delivering(to: floatDelivery)
    generator.videoComposition = delivered
    floatDelivery.proofInstruction = delivered.instructions.first as? FrameInstruction
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
  }
  /// Shares the generator/compositor used for skimming; the float result is
  /// retained before CGImage readback clamps the display image to eight bits.
  public func presentationFrame(at time: Time) async throws -> ComposedViewerFrame {
    if !floatDelivery.capturesSources, let cached = cachedFrames.first(where: { $0.time == time }) { return cached }
    floatGeneration &+= 1
    let generation = floatGeneration
    floatDelivery.arm(generation, at: time)
    defer { floatDelivery.disarm(generation, discardHistory: floatDelivery.capturesSources) }
    _ = try await frame(at: time)
    guard generation == floatGeneration else { throw CancellationError() }
    if floatDelivery.frame(generation, at: time) == nil {
      // A generator may reuse a CGImage whose float receipt was evicted.
      // A fresh request recreates it; never synthesize scopes from RGBA8.
      let fresh = AVAssetImageGenerator(asset: package.composition)
      fresh.videoComposition = package.delivering(to: floatDelivery)
      fresh.requestedTimeToleranceBefore = .zero
      fresh.requestedTimeToleranceAfter = .zero
      _ = try await withTaskCancellationHandler { try await fresh.image(at: time.cmTime).image }
        onCancel: { fresh.cancelAllCGImageGeneration() }
    }
    try Task.checkCancellation()
    guard generation == floatGeneration, let receipt = floatDelivery.frame(generation, at: time) else {
      throw RenderError.missingFrame
    }
    let display = try CompositorDisplayImage.make(receipt.buffer,engine:MetalFrameEngine.shared(),deferred:false)
    var frame = ComposedViewerFrame(time: time, image: display, buffer: receipt.buffer)
    frame.previewGenerations = receipt.previewGenerations
    frame.faceStatus = receipt.faceStatus
    if floatDelivery.capturesSources {
      guard let instruction = receipt.instruction, instruction.delivery == nil else { throw RenderError.missingFrame }
      let kept = PreviewSources(instruction: instruction, time: receipt.time, sources: receipt.sources)
      try kept.validate()
      frame.kept = kept
    } else {
      cachedFrames.append(frame)
      if cachedFrames.count > 2 { cachedFrames.removeFirst() }
    }
    return frame
  }
  public func frame(at time: Time) async throws -> CGImage {
    let priority = ThumbnailBudget.shared.beginInteractive()
    defer { ThumbnailBudget.shared.endInteractive(priority) }
    let generator = generator
    do {
      let result = try await withTaskCancellationHandler {
        try await generator.image(at: time.cmTime)
      } onCancel: {
        generator.cancelAllCGImageGeneration()
      }
      try Task.checkCancellation()
      return result.image
    } catch {
      // AVFoundation replaces a compositor's error with generic "Cannot Open".
      // Preserve the actual failure from this frame and this instruction without
      // another face lookup or a second preflight/demand walk.
      throw renderFailure(error,composition:generator.videoComposition,at:time)
    }
  }
  private func renderFailure(_ error: Error,composition: AVVideoComposition?,at time: Time) -> Error {
    for raw in composition?.instructions ?? [] {
      if let instruction=raw as? FrameInstruction,let global=try? instruction.globalTime(time.cmTime),
        let failure=instruction.analysisFailure(at:global) { return EditError.invalid(failure) }
    }
    return error
  }
  public func png(at time: Time, to url: URL) async throws {
    let instruction=package.videoComposition.instructions.first as? FrameInstruction
    if package.usesProxies || instruction?.previewPolicy == .allowLivePreview {
      var resources=instruction?.resources ?? .empty
      if instruction?.previewPolicy == .allowLivePreview { resources=resources.replacing(faces:resources.liveFaces()) }
      let original = try await CompositionBuilder().build(
        package.sourceProject, sequencePath: package.sequencePath, media: .original, resources:resources,previewPolicy:.committedOnly)
      try await HeadlessFrameRenderer(original).png(at: time, to: url)
      return
    }
    // PNGs always preserve project pixels, even if this renderer also benchmarks
    // a player package configured at a smaller backing-pixel size.
    let delivery = CompositorFrameDelivery(historyLimit: 1)
    delivery.arm(1, at: time)
    defer { delivery.disarm(1) }
    let full = package.delivering(to: delivery)
    full.renderSize = CGSize(
      width: package.plan.settings.width, height: package.plan.settings.height)
    let pngGenerator = AVAssetImageGenerator(asset: package.composition)
    pngGenerator.videoComposition = full
    pngGenerator.requestedTimeToleranceBefore = .zero
    pngGenerator.requestedTimeToleranceAfter = .zero
    do {
      _ = try await withTaskCancellationHandler {
        try await pngGenerator.image(at: time.cmTime).image
      } onCancel: {
        pngGenerator.cancelAllCGImageGeneration()
      }
    } catch {
      throw renderFailure(error,composition:full,at:time)
    }
    try Task.checkCancellation()
    guard let receipt = delivery.frame(1, at: time) else { throw RenderError.missingFrame }
    let image = try CompositorDisplayImage.make(receipt.buffer, engine: MetalFrameEngine.shared(), deferred: false)
    guard
      let destination = CGImageDestinationCreateWithURL(
        url as CFURL, "public.png" as CFString, 1, nil)
    else { throw EditError.invalid("Cannot create PNG") }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
      throw EditError.invalid("PNG write failed")
    }
  }
  /// Consecutive frames go through AVAssetReaderVideoCompositionOutput and the same AVVideoCompositing class.
  public func playbackBenchmark(warmup: Int = 30, frames: Int = 300) async throws -> Double {
    let tracks = package.videoTracks
    let reader = try AVAssetReader(asset: package.composition)
    let output = AVAssetReaderVideoCompositionOutput(
      videoTracks: tracks,
      videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf])
    output.videoComposition = package.videoComposition
    output.alwaysCopiesSampleData = false
    reader.add(output)
    reader.timeRange = CMTimeRange(
      start: .zero,
      duration: try package.plan.settings.frameRate.time(Int64(warmup + frames)).cmTime)
    guard reader.startReading() else { throw reader.error ?? RenderError.missingFrame }
    for _ in 0..<warmup {
      guard let sample = output.copyNextSampleBuffer(), CMSampleBufferGetNumSamples(sample) > 0
      else { throw EditError.invalid("Warmup ended early") }
    }
    let clock = ContinuousClock()
    let start = clock.now
    for _ in 0..<frames {
      guard let sample = output.copyNextSampleBuffer(), CMSampleBufferGetNumSamples(sample) > 0
      else { throw EditError.invalid("Playback ended before 300 frames") }
    }
    let end = clock.now
    reader.cancelReading()
    let duration = start.duration(to: end)
    let seconds =
      Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    return Double(frames) / seconds
  }
}

// SELFTEST HOOK: WO09S0BSelfTest and WO09S0; nil in production.
public enum FaceStatusProbe {
  private static let lock = NSLock()
  private nonisolated(unsafe) static var value: (@Sendable (Time) -> FaceFrameStatus?)?
  public static var override: (@Sendable (Time) -> FaceFrameStatus?)? {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
}
