@preconcurrency import AVFoundation
import CoreImage
import CoreVideo
import Metal
import Vision
import Foundation

/// L1 is the original-media analysis record. No look LUT or face correction is ever applied.
public struct FaceAnalyzedFace: Codable, Equatable, Sendable {
  public var frame: FaceFrame
  public var print: [Float]?
  public var teethY: Double?
  public var skinMedian: [Double]
  public init(frame: FaceFrame,print: [Float]?=nil,teethY: Double?=nil,skinMedian: [Double]=[]) {
    self.frame=frame;self.print=print;self.teethY=teethY;self.skinMedian=skinMedian
  }
}
public struct FaceAnalyzedFrame: Codable, Equatable, Sendable {
  public var index: Int
  public var time, duration: Time
  public var faces: [FaceAnalyzedFace]
  public var histogram: [Double]
  public var cutScore: Double
  public init(index: Int,time: Time,duration: Time,faces: [FaceAnalyzedFace],histogram: [Double]=[],cutScore: Double=0) {
    self.index=index;self.time=time;self.duration=duration;self.faces=faces;self.histogram=histogram;self.cutScore=cutScore
  }
}
public enum FaceReadError: Error, CustomStringConvertible {
  case offline, unreadable, vision(String), hands(String), cancelled, pool, exhausted
  public var description: String {
    switch self {
    case .offline:return "its media is offline"
    case .unreadable:return "the video could not be read"
    case .vision(let detail):return "its face could not be read (\(detail))"
    case .hands(let detail):return "the hand check could not be read (\(detail))"
    case .cancelled:return "face reading was cancelled"
    case .pool:return "the face reading buffer limit was reached"
    case .exhausted:return "the video repeatedly stopped while being read"
    }
  }
}
/// Used exclusively by one utility job. Requests, context and buffer pool live for that job.
public final class FaceAnalyzer: @unchecked Sendable {
  public struct Metrics: Sendable {
    public var frames=0, decode=0.0, convert=0.0, vision=0.0, prints=0.0, histogram=0.0, stats=0.0
    // CI constructs a lazy graph; render includes the GPU work for the preceding stages.
    public var codeImage=0.0, transform=0.0, apply=0.0, lanczos=0.0, materialize=0.0
    public var reopens=0, poolBuffers=0, cropPoolBuffers=0
    public init() {}
  }
  // SELFTEST HOOK: WO09L1. Synthetic records use the same consumer/cache path; nil in production.
  public nonisolated(unsafe) static var framesForChecks: (@Sendable (Asset,FaceFrameKey,Int) -> FaceAnalyzedFrame?)?
  public nonisolated(unsafe) static var throttleForChecks: Double=0
  public nonisolated(unsafe) static var readerFaultForChecks: (@Sendable (Int) -> Int?)?
  private static let countLock=NSLock()
  private nonisolated(unsafe) static var calls=0, warmed=false
  public static var visionCallCount: Int { countLock.withLock { calls } }
  // SELFTEST HOOK: WO09L1 FF-C1. Read the same frame's rectangle observations without another Vision call.
  public var rectangleBoxesForChecks: [[Double]] {
    (rectangles.results ?? []).map { box in let b=box.boundingBox;return [b.minX*plane.width,(1-b.maxY)*plane.height,b.width*plane.width,b.height*plane.height] }
  }
  // SELFTEST HOOK: WO09L1. A tiny known-answer picture exercises the production kernels.
  public static func statisticsIdentityForChecks() throws {
    guard let device=MTLCreateSystemDefaultDevice() else { throw RenderError.noMetal }
    var allocated: CVPixelBuffer?
    guard CVPixelBufferCreate(nil,60,16,kCVPixelFormatType_32BGRA,
      [kCVPixelBufferMetalCompatibilityKey:true,kCVPixelBufferIOSurfacePropertiesKey:[:]] as CFDictionary,&allocated) == kCVReturnSuccess,
      let pixels=allocated else { throw FaceReadError.pool }
    let statistics=try FacePictureStatistics(device:device,width:60,height:16)
    func fill(_ value: (Int) -> UInt8) {
      CVPixelBufferLockBaseAddress(pixels,[])
      defer { CVPixelBufferUnlockBaseAddress(pixels,[]) }
      let data=CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to:UInt8.self),stride=CVPixelBufferGetBytesPerRow(pixels)
      for y in 0..<16 { for x in 0..<60 { let i=y*stride+x*4,v=value(x);data[i]=v;data[i+1]=v;data[i+2]=v;data[i+3]=255 } }
    }
    fill { $0 < 30 ? 0 : 255 }
    let histogram=try statistics.histogram(pixels)
    guard histogram[0] == 0.5,histogram[63] == 0.5,histogram.reduce(0,+) == 1 else { throw EditError.invalid("GPU histogram identity: black/white must be exactly bins 0/63, half each; got \(histogram)") }
    fill { [UInt8(64),128,192][$0/20] }
    let polygon=[FacePoint(x:0,y:0),.init(x:60,y:0),.init(x:60,y:16),.init(x:0,y:16)]
    let stats=try statistics.colorStats(pixels,polygons:[polygon,polygon,polygon])
    func components(_ code: Double) -> [Double] {
      let rgb=code/255,y=0.2126*rgb+0.7152*rgb+0.0722*rgb
      return [y,(rgb-y)/1.8556,(rgb-y)/1.5748]
    }
    guard stats.teeth == Double(64)/255,stats.low == components(64),stats.median == components(128),stats.high == components(192) else {
      throw EditError.invalid("GPU color statistics identity: three equal gray bands must retain Otsu 64 and P5/median/P95 sample codes 64/128/192; got \(stats)")
    }
  }
  public let asset: Asset, key: FaceFrameKey
  public private(set) var metrics=Metrics()
  public private(set) var preferredTransform=CGAffineTransform.identity
  public private(set) var plane=CGSize.zero, analysisSize=CGSize.zero
  public private(set) var sourceTimes=[Time]()
  private let context: CIContext
  private let conversionEffects: [Effect]
  private let colorSpace: CGColorSpace
  private let rectangles=VNDetectFaceRectanglesRequest()
  private let landmarks=VNDetectFaceLandmarksRequest()
  private let feature=VNGenerateImageFeaturePrintRequest()
  private let handRequest=VNDetectHumanHandPoseRequest()
  private nonisolated(unsafe) static var handsWarmed=false
  private nonisolated(unsafe) static var handCalls=0
  public static var handRequestCount: Int { countLock.withLock { handCalls } }
  private var handConsumer: ((HandFrame) throws -> Void)?
  private var cropConsumer: ((CIImage,Int,Time) throws -> Void)?
  private var cropPool: CVPixelBufferPool?,cropSize=CGSize.zero
  /// Upright display coordinates; RGB values are display-encoded ANALYSIS values.
  public struct Crop: Sendable {
    public var width,height: Int
    public var x,y: Int
    public var rgb: [Double]
    public init(width: Int,height: Int,x: Int,y: Int,rgb: [Double]) { self.width=width;self.height=height;self.x=x;self.y=y;self.rgb=rgb }
  }
  // SELFTEST HOOK: WO09L1B. Image fixtures enter before the production Lab/signal path.
  public nonisolated(unsafe) static var cropsForChecks: (@Sendable (Int,CGRect) throws -> Crop)?
  public nonisolated(unsafe) static var handsForChecks: (@Sendable (Int) throws -> HandFrame)?
  private var track: AVAssetTrack?, media: AVURLAsset?, metadata: VideoColorMetadata?
  private var pool: CVPixelBufferPool?
  private var pictureStatistics: FacePictureStatistics?
  private var reader: AVAssetReader?, output: AVAssetReaderTrackOutput?
  private var previousHistogram=[Double](), previousFaceCount = -1, cutPrintThrough = -1
  private var faulted=Set<Int>()
  private let cancelLock=NSLock()
  private var cancelled=false
  private var still: CIImage?
  private var step: Time { (try? asset.frameRate?.frame) ?? (try! Time(1,30)) }
  public init(asset: Asset,key: FaceFrameKey) async throws {
    self.asset=asset;self.key=key
    conversionEffects=key.profile.isLog ? [Effect(name:"Exact conversion",payload:.conversion(.ebExactV1))] : []
    colorSpace=try CompositorDisplayImage.native709()
    guard FileManager.default.fileExists(atPath:asset.path) || Self.framesForChecks != nil else { throw FaceReadError.offline }
    guard let device=MTLCreateSystemDefaultDevice() else { throw RenderError.noMetal }
    context=CIContext(mtlDevice:device,options:[.workingColorSpace:NSNull(),.outputColorSpace:NSNull(),.cacheIntermediates:false])
    rectangles.revision=3;landmarks.revision=3;landmarks.constellation = .constellation76Points;feature.revision=2
    if Self.framesForChecks != nil { plane=CGSize(width:asset.width,height:asset.height);return }
    if asset.kind == .stillImage {
      guard let image=CIImage(contentsOf:URL(fileURLWithPath:asset.path),options:[.applyOrientationProperty:true]) else { throw FaceReadError.unreadable }
      still=image;plane=image.extent.size
    } else {
      let movie=AVURLAsset(url:URL(fileURLWithPath:asset.path));media=movie
      guard let video=try await movie.loadTracks(withMediaType:.video).first else { throw FaceReadError.unreadable }
      track=video;preferredTransform=try await video.load(.preferredTransform)
      let size=try await video.load(.naturalSize)
      plane=CGRect(origin:.zero,size:size).applying(preferredTransform).standardized.size
      guard let format=try await video.load(.formatDescriptions).first else { throw FaceReadError.unreadable }
      metadata=VideoColorMetadata(format)
      // Sample-table cursors give exact source ordinals without decoding payloads.
      // Nominal-rate rounding merges distinct VFR pictures and cannot align L2 blocks.
      guard try await video.load(.canProvideSampleCursors),let cursor=video.makeSampleCursor(presentationTimeStamp:.zero) else { throw FaceReadError.unreadable }
      let mappings=try await video.load(.segments).filter { !$0.isEmpty }.map(\.timeMapping)
      // Reordered movies can choose the first decode sample at +2 frames for a zero-time cursor.
      // Walk back to the first presentation sample before assigning source ordinals (FA-C2/FA-C7).
      while cursor.stepInPresentationOrder(byCount:-1) == -1 {}
      repeat {
        let mediaTime=cursor.presentationTimeStamp
        // Cursors use media timestamps; AVAssetReader and clip commands use the edited track timeline.
        let mapped=mappings.filter { CMTimeRangeContainsTime($0.source,time:mediaTime) }.map {
          CMTimeMapTimeFromRangeToRange(mediaTime,fromRange:$0.source,toRange:$0.target)
        }
        for timestamp in (mappings.isEmpty ? [mediaTime] : mapped) {
          let time=try Time(timestamp);if time >= .zero { sourceTimes.append(time) }
        }
      } while cursor.stepInPresentationOrder(byCount:1) == 1
      sourceTimes=Array(Set(sourceTimes)).sorted()
      guard !sourceTimes.isEmpty else { throw FaceReadError.unreadable }
    }
    guard plane.width > 0,plane.height > 0 else { throw FaceReadError.unreadable }
    let scale=Double(key.analysisWidth)/max(plane.width,plane.height)
    let width=max(1,Int((plane.width*scale).rounded())),height=max(1,Int((plane.height*scale).rounded()))
    analysisSize=CGSize(width:width,height:height)
    var allocated: CVPixelBufferPool?
    let rc=CVPixelBufferPoolCreate(nil,[kCVPixelBufferPoolMinimumBufferCountKey:3] as CFDictionary,
      [kCVPixelBufferPixelFormatTypeKey:kCVPixelFormatType_32BGRA,kCVPixelBufferWidthKey:width,kCVPixelBufferHeightKey:height,kCVPixelBufferMetalCompatibilityKey:true,kCVPixelBufferIOSurfacePropertiesKey:[:]] as CFDictionary,&allocated)
    guard rc == kCVReturnSuccess,let allocated else { throw FaceReadError.pool }
    pool=allocated
    pictureStatistics=try FacePictureStatistics(device:device,width:width,height:height)
    // Warm exactly this pool to its bounded size, then release all three buffers.
    try autoreleasepool {
      var warm=[CVPixelBuffer]()
      for _ in 0..<3 { warm.append(try buffer()) }
      metrics.poolBuffers=warm.count
    }
  }
  private func buffer() throws -> CVPixelBuffer {
    guard let pool else { throw FaceReadError.pool }
    var result: CVPixelBuffer?
    let rc=CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil,pool,[kCVPixelBufferPoolAllocationThresholdKey:3] as CFDictionary,&result)
    guard rc == kCVReturnSuccess,let result else { throw FaceReadError.pool }
    return result
  }
  // Independent teeth workers share only immutable prepared media metadata.
  // Every reader, output, CI context, crop pool, consumer, metric and decode cursor belongs to this copy.
  func teethWorkerCopy() throws -> FaceAnalyzer {try FaceAnalyzer(teethWorkerOf:self)}
  /// Background warm-up of the one-frame face read Whiten Teeth's apply uses (Metal statistics kernels, Vision's face
  /// rectangle + landmark models), so the first click of a session does not pay their first-use cost.
  public static func warmOneFrameRead() {
    try? TeethPredictionLifetime.withFaceRead {
    guard let device=MTLCreateSystemDefaultDevice() else { return }
    _ = try? FacePictureStatistics(device:device,width:64,height:36)
    let rectangles=VNDetectFaceRectanglesRequest(),landmarks=VNDetectFaceLandmarksRequest()
    rectangles.revision=3;landmarks.revision=3;landmarks.constellation = .constellation76Points
    try? VNImageRequestHandler(ciImage:CIImage(color:CIColor(red:0.5,green:0.5,blue:0.5)).cropped(to:CGRect(x:0,y:0,width:256,height:256)),options:[:]).perform([rectangles,landmarks])
    }
  }
  func finalCutTeeth(_ model: FinalCutTeethModel,image: CIImage) throws -> FinalCutTeethModel.Prediction {
    try model.predict(image,context:context)
  }
  private init(teethWorkerOf source: FaceAnalyzer) throws {
    asset=source.asset;key=source.key;conversionEffects=source.conversionEffects;colorSpace=source.colorSpace
    guard let device=MTLCreateSystemDefaultDevice() else {throw RenderError.noMetal}
    context=CIContext(mtlDevice:device,options:[.workingColorSpace:NSNull(),.outputColorSpace:NSNull(),.cacheIntermediates:false])
    media=source.media;track=source.track;metadata=source.metadata;still=source.still
    sourceTimes=source.sourceTimes;preferredTransform=source.preferredTransform;plane=source.plane;analysisSize=source.analysisSize
  }
  var teethReadCancelled: Bool {cancelLock.withLock {cancelled}}
  public func cancel() { cancelLock.withLock { cancelled=true;reader?.cancelReading() } }
  deinit { cancel();if let pool { CVPixelBufferPoolFlush(pool,.excessBuffers) } }
  private func checkCancelled() throws { if cancelLock.withLock({cancelled}) || Task.isCancelled { throw FaceReadError.cancelled } }
  private func nextSample() throws -> CMSampleBuffer? {
    try cancelLock.withLock {
      guard !cancelled,!Task.isCancelled else { throw FaceReadError.cancelled }
      // AVFoundation's output uses reader-owned state: cancelReading must not race this call,
      // and a cancelled output must never be asked for another sample.
      return output?.copyNextSampleBuffer()
    }
  }
  private func open(at time: Time) throws {
    // W6 profile (inert unless a teeth check installed the timer): reader opens and their cost.
    let trace=TeethTracker.timingForChecks,opened=trace == nil ? 0 : CFAbsoluteTimeGetCurrent()
    defer { trace?("readerOpen",CFAbsoluteTimeGetCurrent()-opened) }
    try checkCancelled();cancelLock.withLock { reader?.cancelReading() }
    guard let media,let track else { throw FaceReadError.unreadable }
    let next=try AVAssetReader(asset:media)
    let sink=AVAssetReaderTrackOutput(track:track,outputSettings:[kCVPixelBufferPixelFormatTypeKey as String:asset.alpha == nil ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_64RGBAHalf,kCVPixelBufferMetalCompatibilityKey as String:true])
    sink.alwaysCopiesSampleData=false;next.add(sink)
    next.timeRange=CMTimeRange(start:time.cmTime,duration:CMTimeSubtract(asset.duration.cmTime,time.cmTime))
    guard next.startReading() else { throw FaceReadError.unreadable }
    cancelLock.withLock { reader=next;output=sink;if cancelled { next.cancelReading() } }
  }
  /// Streaming scan. The caller lands bounded chunks; no image or sample escapes its autorelease pool.
  public func read(range: FaceRange,consume: (FaceAnalyzedFrame) throws -> Void) throws {
    try checkCancelled()
    if let synthetic=Self.framesForChecks {
      let rate=Double(asset.frameRate?.numerator ?? 30)/Double(asset.frameRate?.denominator ?? 1)
      let first=max(0,Int((MotionTime.seconds(range.start)*rate).rounded()))
      let last=Int(ceil(MotionTime.seconds(range.end)*rate))
      for index in first..<last {
        try checkCancelled()
        guard let frame=synthetic(asset,key,index) else { throw FaceReadError.unreadable }
        try consume(frame);metrics.frames+=1
      }
      return
    }
    if let still {
      let frame=try autoreleasepool { try analyze(image:still,index:0,time:.zero,duration:asset.duration,previous:[]) }
      try consume(frame);metrics.frames+=1;return
    }
    // Three predecessors establish the cut and the two post-cut print frames.
    // State is local to this source window, never inherited from an earlier sweep.
    let first=sourceTimes.firstIndex(where:{$0 >= range.start}) ?? sourceTimes.count
    let start=sourceTimes[max(0,min(sourceTimes.count-1,first-3))]
    try open(at:start)
    previousHistogram=[];previousFaceCount = -1;cutPrintThrough = -1
    var lastTime=start, reopenCount=0,delivered=false
    defer { cancelLock.withLock { reader?.cancelReading();output=nil;reader=nil } }
    while true {
      try checkCancelled()
      let decodeStart=ProcessInfo.processInfo.systemUptime
      var ended=false
      try autoreleasepool {
        guard let sample=try nextSample(),let pixels=CMSampleBufferGetImageBuffer(sample) else {
          let failure=cancelLock.withLock { reader?.status == .failed ? (reader?.error as NSError?)?.code ?? 0 : nil }
          if let code=failure {
            if [-11821,-12137].contains(code),reopenCount < 2 {
              reopenCount+=1;metrics.reopens+=1;log("reader \(code): reopen at \(lastTime)");try open(at:lastTime);return
            }
            throw FaceReadError.unreadable
          }
          ended=true;return
        }
        metrics.decode+=ProcessInfo.processInfo.systemUptime-decodeStart
        TeethTracker.timingForChecks?("decodeWait",ProcessInfo.processInfo.systemUptime-decodeStart)
        let time=try Time(CMSampleBufferGetPresentationTimeStamp(sample))
        if time >= range.end { ended=true;return }
        let index=try sourceIndex(at:time)
        let duration=try presentationDuration(index:index,sampleDuration:CMSampleBufferGetDuration(sample))
          // Reopen resumes after the last delivered sample; that sample's histogram/pose state remains live.
          if delivered && metrics.reopens > 0 && time <= lastTime { return }
        if let code=Self.readerFaultForChecks?(index),!faulted.contains(index) {
          faulted.insert(index);metrics.reopens+=1;log("injected reader \(code): reopen at \(lastTime)");try open(at:lastTime);return
        }
        guard let metadata else { throw FaceReadError.unreadable }
          let conversionStart=ProcessInfo.processInfo.systemUptime
          let image=try upright(pixels,metadata:metadata)
        let frame=try analyze(image:image,index:index,time:time,duration:duration,previous:previousHistogram)
        metrics.convert+=ProcessInfo.processInfo.systemUptime-conversionStart-lastAnalysisWork
        previousHistogram=frame.histogram;previousFaceCount=frame.faces.count
          if time >= range.start { try consume(frame);metrics.frames+=1;lastTime=time;delivered=true }
        if Self.throttleForChecks > 0 { Thread.sleep(forTimeInterval:Self.throttleForChecks) }
      }
      if ended { break }
    }
  }
  private var lastAnalysisWork=0.0
  /// The streaming and single-frame paths use the same original-media picture recipe.
  private func upright(_ pixels: CVPixelBuffer,metadata: VideoColorMetadata) throws -> CIImage {
    let start=ProcessInfo.processInfo.systemUptime
    var image=key.profile.isLog ? try VideoColorPolicy.codeImage(pixels,declared:metadata) : VideoColorPolicy.image(pixels,declared:metadata)
    if asset.alpha != nil { image=AlphaDecode.prepare(image,asset:asset) }
    let transformStart=ProcessInfo.processInfo.systemUptime
    metrics.codeImage+=transformStart-start
    if !FaceEngineFault.enabled("rotation-transform") { image=image.transformed(by:MetalFrameEngine.coreImageTransform(preferredTransform,size:image.extent.size)) }
    image=image.transformed(by:.init(translationX:-image.extent.minX,y:-image.extent.minY))
    metrics.transform+=ProcessInfo.processInfo.systemUptime-transformStart
    return image
  }
  /// Exact FA-01 picture, also used for a seed print on a frame outside the sampling cadence.
  private func analyze(image source: CIImage,index: Int,time: Time,duration: Time,previous: [Double],forcePrint: Bool=false,picture: ((CGImage) throws -> Void)?=nil) throws -> FaceAnalyzedFrame {
    if let cropConsumer {
      try cropConsumer(source,index,time)
      return .init(index:index,time:time,duration:duration,faces:[])
    }
    return try TeethPredictionLifetime.withFaceRead {
    let lanczosStart=ProcessInfo.processInfo.systemUptime
    let scale=analysisSize.width/source.extent.width
    var image=source.applyingFilter("CILanczosScaleTransform",parameters:[kCIInputScaleKey:scale,kCIInputAspectRatioKey:analysisSize.height/(source.extent.height*scale)])
    let applyStart=ProcessInfo.processInfo.systemUptime
    metrics.lanczos+=applyStart-lanczosStart
    // PL-L10 revision 1, foreman 10/12: downscale BEFORE EB's own conversion.
    if !conversionEffects.isEmpty {
      image=try ColorPipeline.apply(conversionEffects,profile:key.profile,to:image,unmanaged:true,resources:.empty,colorSpace:colorSpace,spatialScale:scale,plane:plane)
    }
    let renderStart=ProcessInfo.processInfo.systemUptime
    metrics.apply+=renderStart-applyStart
    // SELFTEST HOOK: WO09L1 FR-R1. Feed a genuinely blank analysis picture to the same Vision requests.
    if FaceEngineFault.enabled("detector-blank") { image=CIImage(color:.black).cropped(to:CGRect(origin:.zero,size:analysisSize)) }
    let pixels=try buffer()
    context.render(image,to:pixels,bounds:CGRect(origin:.zero,size:analysisSize),colorSpace:nil)
    metrics.materialize+=ProcessInfo.processInfo.systemUptime-renderStart
    if let handConsumer {
      let handler=VNImageRequestHandler(cgImage:try Self.picture(pixels,copy:false),orientation:.up,options:[:])
      handRequest.revision=1;handRequest.maximumHandCount=6
      let warm=Self.countLock.withLock { let needed = !Self.handsWarmed;Self.handsWarmed=true;return needed }
      if warm { do { try handler.perform([handRequest]) } catch { log("Hand warm-up failed; normal read will still be attempted: \(error)") } }
      do { Self.countLock.withLock { Self.handCalls+=1 };try handler.perform([handRequest]) }
      catch { throw FaceReadError.hands(String(describing:error)) }
      let hulls=try (handRequest.results ?? []).map { observation in
        let joints=try observation.recognizedPoints(.all).values.filter { $0.confidence > 0 }
        return FaceRegions.hull(joints.map { FacePoint(x:Double(Float($0.location.x*plane.width)),y:Double(Float((1-$0.location.y)*plane.height))) })
      }
      try handConsumer(.init(time:time,hulls:hulls))
      return .init(index:index,time:time,duration:duration,faces:[])
    }
    if let picture {
      try picture(Self.picture(pixels))
    }
    let start=ProcessInfo.processInfo.systemUptime
    let hist=try histogram(pixels),cut=Self.cutScore(previous,hist)
    let histEnd=ProcessInfo.processInfo.systemUptime;metrics.histogram+=histEnd-start
    // Use the same exact-byte CGImage door as FaceFinder. Vision's CV-buffer and CG-image doors differ on F1 f883.
    let handler=VNImageRequestHandler(cgImage:try Self.picture(pixels,copy:false),orientation:.up,options:[:])
    TeethPredictionLifetime.beforeFaceReadForChecks?()
    let needsWarm=Self.countLock.withLock { let should = !Self.warmed;Self.warmed=true;return should }
    if needsWarm {
      do { try handler.perform([rectangles]);landmarks.inputFaceObservations=rectangles.results;try handler.perform([landmarks]) }
      catch { log("Vision warm-up failed; normal read will still be attempted: \(error)") }
    }
    let visionStart=ProcessInfo.processInfo.systemUptime
    do {
      Self.countLock.withLock { Self.calls+=1 }
      try handler.perform([rectangles]);landmarks.inputFaceObservations=rectangles.results;try handler.perform([landmarks])
    } catch {
      // Lean fix 11/29: a one-frame Vision hiccup never fails the clip. Retry this frame once on a fresh handler;
      // if it still throws, keep the frame with no faces (the identity follower bridges short misses).
      do {
        let again=VNImageRequestHandler(cgImage:try Self.picture(pixels,copy:false),orientation:.up,options:[:])
        try again.perform([rectangles]);landmarks.inputFaceObservations=rectangles.results;try again.perform([landmarks])
      } catch {
        log("Vision failed twice on frame \(index) (\(error)); keeping it as a frame with no face")
        return .init(index:index,time:time,duration:duration,faces:[],histogram:hist,cutScore:cut)
      }
    }
    TeethTracker.timingForChecks?("faceRequest",ProcessInfo.processInfo.systemUptime-visionStart)
    metrics.vision+=ProcessInfo.processInfo.systemUptime-visionStart
    let detected=landmarks.results ?? [],poses=rectangles.results ?? []
    if cut > 0.05 { cutPrintThrough=index+2 }
    let makePrint=forcePrint || index%15 == 0 || index <= cutPrintThrough || detected.count != previousFaceCount
    var faces=[FaceAnalyzedFace]()
    for observation in detected {
      let box=observation.boundingBox
      let pose=poses.max { Self.boxIoU($0.boundingBox,box) < Self.boxIoU($1.boundingBox,box) } ?? observation
      func points(_ region: VNFaceLandmarkRegion2D?) -> [FacePoint] {
        (region?.pointsInImage(imageSize:analysisSize) ?? []).map { .init(x:Double(Float($0.x*plane.width/analysisSize.width)),y:Double(Float((analysisSize.height-$0.y)*plane.height/analysisSize.height))) }
      }
      let l=observation.landmarks
      let regions=FaceLandmarks(faceContour:points(l?.faceContour),leftEye:points(l?.leftEye),rightEye:points(l?.rightEye),leftEyebrow:points(l?.leftEyebrow),rightEyebrow:points(l?.rightEyebrow),nose:points(l?.nose),noseCrest:points(l?.noseCrest),medianLine:points(l?.medianLine),outerLips:points(l?.outerLips),innerLips:points(l?.innerLips),leftPupil:points(l?.leftPupil),rightPupil:points(l?.rightPupil))
      var frame=FaceFrame(time:time,box:[box.minX*plane.width,(1-box.maxY)*plane.height,box.width*plane.width,box.height*plane.height].map { Double(Float($0)) },landmarks:regions,roll:(pose.roll?.doubleValue ?? 0)*180 / .pi,yaw:(pose.yaw?.doubleValue ?? 0)*180 / .pi,pitch:pose.pitch.map { $0.doubleValue*180 / .pi },confidence:Double(observation.confidence))
      // SELFTEST HOOK: WO09L1 FR-R3. Exchange stored arrays, keeping Vision's region names unchanged.
      if FaceEngineFault.enabled("eye-swap") { let eye=frame.landmarks.leftEye;frame.landmarks.leftEye=frame.landmarks.rightEye;frame.landmarks.rightEye=eye }
      let statsStart=ProcessInfo.processInfo.systemUptime
    let stats=try colorStats(frame,pixels:pixels)
      frame.skinLow=stats.low;frame.skinHigh=stats.high
    if let teeth=stats.teeth { frame.teethY=teeth;frame.teethYMeasured=true }
      metrics.stats+=ProcessInfo.processInfo.systemUptime-statsStart
      var print: [Float]?
      if makePrint {
        let t=ProcessInfo.processInfo.systemUptime
        feature.regionOfInterest=CGRect(x:box.midX-box.width*0.6,y:box.midY-box.height*0.6,width:box.width*1.2,height:box.height*1.2).intersection(CGRect(x:0,y:0,width:1,height:1))
        do { try handler.perform([feature]);if let result=feature.results?.first { print=result.data.withUnsafeBytes { Array($0.bindMemory(to:Float.self)) } } }
        catch { log("Face print failed on frame \(index) (\(error)); continuing without it") }
        metrics.prints+=ProcessInfo.processInfo.systemUptime-t
      }
      faces.append(.init(frame:frame,print:print,teethY:stats.teeth,skinMedian:stats.median))
    }
    lastAnalysisWork=ProcessInfo.processInfo.systemUptime-start
    return .init(index:index,time:time,duration:duration,faces:faces,histogram:hist,cutScore:cut)
    }
  }
  public func frameTimes() throws -> [Time] {
    if !sourceTimes.isEmpty { return sourceTimes }
    let numerator=asset.frameRate?.numerator ?? 30,denominator=asset.frameRate?.denominator ?? 1
    let rate=Double(numerator)/Double(denominator)
    let count=Int(ceil(MotionTime.seconds(asset.duration)*rate))
    return try (0..<count).map { try Time(Int64($0)*Int64(denominator),numerator) }
  }
  /// Uses the same source reader, conversion, analysis pool and request for this job.
  public func readHands(range: FaceRange,consume: (HandFrame) throws -> Void) throws {
    var aligned=range
    if let previous=try frameTimes().last(where:{$0 <= range.start}) { aligned.start=previous }
    if let fixture=Self.handsForChecks {
      try read(range:aligned) { row in try consume(fixture(row.index)) };return
    }
    try withoutActuallyEscaping(consume) { callback in
      handConsumer={ row in if aligned.contains(row.time) { try callback(row) } };defer { handConsumer=nil }
      try read(range:aligned) { _ in }
    }
  }
  /// W6: the teeth reader's crop, as the integer analysis codes it actually uses (interleaved RGB, row-major, top-left).
  /// Each code is EXACTLY the pre-W6 conversion: Float sample → Double, ×255, round half-even, clamp to 0…255.
  public struct CropCodes: Sendable {
    public var width,height: Int
    public var x,y: Int
    public var codes: [UInt8]
    public init(width: Int,height: Int,x: Int,y: Int,codes: [UInt8]) { self.width=width;self.height=height;self.x=x;self.y=y;self.codes=codes }
    @inline(__always) public static func code(_ value: Double) -> UInt8 {
      // The same expression the tracker used on Crop.rgb: NaN and negatives → 0, above 1 → 255.
      let v=min(255,max(0,(value*255).rounded(.toNearestOrEven)));return UInt8(v)
    }
    /// Compatibility door (fixture crops, legacy callers): identical codes from a Double crop.
    public init(_ crop: Crop) {
      self.init(width:crop.width,height:crop.height,x:crop.x,y:crop.y,codes:crop.rgb.map(Self.code))
    }
  }
  /// One crop pool per analyzer, sized once to the largest rectangle the caller will request.
  /// The full-resolution conversion is lazy and materializes only into the bounded crop.
  public func readCrops(range: FaceRange,maximumSize: CGSize,rectangle: (Int,Time) throws -> CGRect?,consume: (Int,Time,Crop) throws -> Void) throws {
    if let fixture=Self.cropsForChecks {
      try read(range:range) { row in if let rect=try rectangle(row.index,row.time) { try consume(row.index,row.time,fixture(row.index,rect)) } };return
    }
    try readCropRows(range:range,maximumSize:maximumSize,rectangles:{ i,t in try rectangle(i,t).map { [$0] } ?? [] }) { index,time,_,rows in
      let copied=TeethTracker.timingForChecks == nil ? 0 : CFAbsoluteTimeGetCurrent()
      var rgb=[Double](repeating:0,count:rows.width*rows.height*3)
      for y in 0..<rows.height { let row=rows.row(y);for x in 0..<rows.width { for c in 0..<3 { rgb[(y*rows.width+x)*3+c]=Double(row[x*4+c]) } } }
      TeethTracker.timingForChecks?("cropCopyDouble",CFAbsoluteTimeGetCurrent()-copied)
      try consume(index,time,.init(width:rows.width,height:rows.height,x:rows.x,y:rows.y,rgb:rgb))
    }
  }
  /// W6 (teeth): the same lazy crops, delivered as their integer analysis codes straight from the borrowed RGBA Float rows;
  /// no three-channel Double crop is built. Fixture crops enter through `CropCodes(_:)` with the identical conversion.
  public func readCropCodes(range: FaceRange,maximumSize: CGSize,rectangle: (Int,Time) throws -> CGRect?,consume: (Int,Time,CropCodes) throws -> Void) throws {
    try readCropCodes(range:range,maximumSize:maximumSize,rectangles:{ i,t in try rectangle(i,t).map { [$0] } ?? [] }) { i,t,_,c in try consume(i,t,c) }
  }
  /// W6 decode-once: several crops of each decoded frame (e.g. the EP square and the block's mouth superset), rendered one
  /// after another from the same decoded picture; `consume` gets the rectangle's position in the list.
  public func readCropCodes(range: FaceRange,maximumSize: CGSize,rectangles: (Int,Time) throws -> [CGRect],wholeFrame: ((Int,Time,CIImage) throws -> Void)?=nil,consume: (Int,Time,Int,CropCodes) throws -> Void) throws {
    if let fixture=Self.cropsForChecks {
      try read(range:range) { row in for (slot,rect) in try rectangles(row.index,row.time).enumerated() { try consume(row.index,row.time,slot,CropCodes(fixture(row.index,rect))) } };return
    }
    let fault=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_W6_ROUNDING"] == "1"
    try readCropRows(range:range,maximumSize:maximumSize,rectangles:rectangles,wholeFrame:wholeFrame) { index,time,slot,rows in
      let copied=TeethTracker.timingForChecks == nil ? 0 : CFAbsoluteTimeGetCurrent()
      let width=rows.width,height=rows.height
      var codes=[UInt8](repeating:0,count:width*height*3)
      codes.withUnsafeMutableBufferPointer { out in
        for y in 0..<height {
          let row=rows.row(y),o=y*width*3
          for x in 0..<width { for c in 0..<3 {
            // SELFTEST HOOK: W6 EB_FAULT_W6_ROUNDING (ebcheck only): truncate instead of rounding half-even.
            out[o+x*3+c]=fault ? UInt8(min(255,max(0,(Double(row[x*4+c])*255).rounded(.towardZero)))) : CropCodes.code(Double(row[x*4+c]))
          } }
        }
      }
      TeethTracker.timingForChecks?("cropCodes",CFAbsoluteTimeGetCurrent()-copied)
      try consume(index,time,slot,.init(width:width,height:height,x:rows.x,y:rows.y,codes:codes))
    }
  }
  /// A rendered crop's RGBA Float rows, borrowed from the pooled buffer for the duration of the consumer call only.
  struct CropRows {
    var width,height,x,y,stride: Int
    var base: UnsafePointer<Float>
    var flipped: Bool
    /// Row `y` (top-left origin) as RGBA floats; the legacy viewport fault stores rows bottom-up.
    @inline(__always) func row(_ y: Int) -> UnsafePointer<Float> { base+(flipped ? height-1-y : y)*stride }
  }
  private func readCropRows(range: FaceRange,maximumSize: CGSize,rectangles: (Int,Time) throws -> [CGRect],wholeFrame: ((Int,Time,CIImage) throws -> Void)?=nil,consume: (Int,Time,Int,CropRows) throws -> Void) throws {
    guard maximumSize.width > 0,maximumSize.height > 0 else { throw FaceReadError.pool }
    if cropPool == nil {
      cropSize=CGSize(width:ceil(maximumSize.width),height:ceil(maximumSize.height))
      var made: CVPixelBufferPool?
      let attributes=[kCVPixelBufferPixelFormatTypeKey:kCVPixelFormatType_128RGBAFloat,kCVPixelBufferWidthKey:Int(cropSize.width),kCVPixelBufferHeightKey:Int(cropSize.height),kCVPixelBufferMetalCompatibilityKey:true,kCVPixelBufferIOSurfacePropertiesKey:[:]] as CFDictionary
      guard CVPixelBufferPoolCreate(nil,[kCVPixelBufferPoolMinimumBufferCountKey:3] as CFDictionary,attributes,&made) == kCVReturnSuccess,let made else { throw FaceReadError.pool }
      cropPool=made
      try autoreleasepool {
        var warm=[CVPixelBuffer]()
        for _ in 0..<3 {
          var pixels: CVPixelBuffer?
          guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil,made,[kCVPixelBufferPoolAllocationThresholdKey:3] as CFDictionary,&pixels) == kCVReturnSuccess,let pixels else { throw FaceReadError.pool }
          warm.append(pixels)
        }
        metrics.cropPoolBuffers=warm.count
      }
    }
    guard maximumSize.width <= cropSize.width,maximumSize.height <= cropSize.height,let cropPool else { throw FaceReadError.pool }
    try withoutActuallyEscaping(rectangles) { rectangles in try withoutActuallyEscaping(consume) { consume in
      cropConsumer={ source,index,time in
       if let wholeFrame {
         var image=source
         if !self.conversionEffects.isEmpty {
           image=try ColorPipeline.apply(self.conversionEffects,profile:self.key.profile,to:image,unmanaged:true,resources:.empty,colorSpace:self.colorSpace,plane:self.plane)
         }
         try wholeFrame(index,time,image)
       }
       for (slot,requested) in try rectangles(index,time).enumerated() { try autoreleasepool {
        let rect=requested.integral
        guard rect.width <= self.cropSize.width,rect.height <= self.cropSize.height else { throw FaceReadError.pool }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil,cropPool,[kCVPixelBufferPoolAllocationThresholdKey:3] as CFDictionary,&buffer) == kCVReturnSuccess,let buffer else { throw FaceReadError.pool }
        var image=source
        if !self.conversionEffects.isEmpty {
          image=try ColorPipeline.apply(self.conversionEffects,profile:self.key.profile,to:image,unmanaged:true,resources:.empty,colorSpace:self.colorSpace,plane:self.plane)
        }
        // Plane coordinates are y-down; CI bounds are y-up. Bitmap readback is top-left
        // (the existing KeySourceProbe.readRGBTopLeft host marker pins this convention).
        let ciRect=CGRect(x:rect.minX,y:self.plane.height-rect.maxY,width:rect.width,height:rect.height)
        image=image.clampedToExtent().cropped(to:ciRect)
        // SELFTEST HOOK: WO09L1B. Reproduce the measured variable-CV-viewport bug.
        let legacy=BlemishTracker.fault("crop-viewport")
        if legacy {
          CVPixelBufferLockBaseAddress(buffer,[])
          if let base=CVPixelBufferGetBaseAddress(buffer) { memset(base,0,CVPixelBufferGetDataSize(buffer)) }
          CVPixelBufferUnlockBaseAddress(buffer,[])
          let translated=image.transformed(by:CGAffineTransform(translationX:-ciRect.minX,y:-ciRect.minY))
          self.context.render(translated,to:buffer,bounds:CGRect(origin:.zero,size:rect.size),colorSpace:nil)
        }
        CVPixelBufferLockBaseAddress(buffer,[]);defer { CVPixelBufferUnlockBaseAddress(buffer,[]) }
        guard let base=CVPixelBufferGetBaseAddress(buffer) else { throw FaceReadError.pool }
        // Render explicit bitmap rows, not a variable viewport into the larger CV surface.
        // The latter maps against the pool's full height when the requested crop is smaller.
        let trace=TeethTracker.timingForChecks,rendered=trace == nil ? 0 : CFAbsoluteTimeGetCurrent()
        if !legacy { self.context.render(image,toBitmap:base,rowBytes:CVPixelBufferGetBytesPerRow(buffer),bounds:ciRect,format:.RGBAf,colorSpace:nil) }
        trace?("cropRender",CFAbsoluteTimeGetCurrent()-rendered)
        let rows=CropRows(width:Int(rect.width),height:Int(rect.height),x:Int(rect.minX),y:Int(rect.minY),stride:CVPixelBufferGetBytesPerRow(buffer)/MemoryLayout<Float>.stride,
          base:UnsafePointer(base.assumingMemoryBound(to:Float.self)),flipped:legacy)
        try consume(index,time,slot,rows)
       } }
      }
      defer { cropConsumer=nil }
      try read(range:range) { _ in }
    } }
  }
  /// Normal FCP teeth route: every decoded source frame as the renderer's upright input picture (camera codes for
  /// log footage, no conversion), with its exact decoder PTS and duration. No Vision work runs.
  public func readWholeFrames(range: FaceRange,consume: (Int,Time,Time,CIImage) throws -> Void) throws {
    final class Slot { var image: CIImage? }
    let slot=Slot()
    cropConsumer={ source,_,_ in slot.image=source }
    defer { cropConsumer=nil }
    try read(range:range) { frame in
      guard let image=slot.image else { throw FaceReadError.unreadable }
      slot.image=nil
      try consume(frame.index,frame.time,frame.duration,image)
    }
  }
  public func singleFrame(at time: Time,forcePrint: Bool=false,picture: ((CGImage) throws -> Void)?=nil) throws -> FaceAnalyzedFrame {
    if let synthetic=Self.framesForChecks {
      let index=Int((MotionTime.seconds(time)/MotionTime.seconds(step)).rounded())
      guard let row=synthetic(asset,key,index) else { throw FaceReadError.unreadable };return row
    }
    if let still { return try autoreleasepool { try analyze(image:still,index:0,time:.zero,duration:asset.duration,previous:[],forcePrint:forcePrint,picture:picture) } }
    guard let chosen=sourceTimes.min(by:{ abs(MotionTime.seconds($0)-MotionTime.seconds(time)) < abs(MotionTime.seconds($1)-MotionTime.seconds(time)) }) else { throw FaceReadError.unreadable }
    try open(at:max(.zero,chosen))
    defer { cancelLock.withLock { reader?.cancelReading();output=nil;reader=nil } }
    return try autoreleasepool {
      guard let sample=try nextSample(),let pixels=CMSampleBufferGetImageBuffer(sample),let metadata else { throw FaceReadError.unreadable }
      let pts=try Time(CMSampleBufferGetPresentationTimeStamp(sample))
        let image=try upright(pixels,metadata:metadata)
        let index=try sourceIndex(at:pts)
        let duration=try presentationDuration(index:index,sampleDuration:CMSampleBufferGetDuration(sample))
        return try analyze(image:image,index:index,time:pts,duration:duration,previous:[],forcePrint:forcePrint,picture:picture)
    }
  }
  /// Exact analysis bytes through one CG-image door. Requested exports copy; Vision retains/locks the pooled buffer.
  /// The provider releases that ownership when the synchronous requests release their image.
  private static func picture(_ pixels: CVPixelBuffer,copy: Bool=true) throws -> CGImage {
    CVPixelBufferLockBaseAddress(pixels,.readOnly)
    let width=CVPixelBufferGetWidth(pixels),height=CVPixelBufferGetHeight(pixels),stride=CVPixelBufferGetBytesPerRow(pixels)
    guard let base=CVPixelBufferGetBaseAddress(pixels) else { CVPixelBufferUnlockBaseAddress(pixels,.readOnly);throw FaceReadError.unreadable }
    let provider: CGDataProvider?
    if copy {
      provider=CGDataProvider(data:Data(bytes:base,count:stride*height) as CFData)
      CVPixelBufferUnlockBaseAddress(pixels,.readOnly)
    } else {
      let held=Unmanaged.passRetained(pixels)
      provider=CGDataProvider(dataInfo:held.toOpaque(),data:base,size:stride*height,releaseData:{ info,_,_ in
        guard let info else { return }
        let buffer=Unmanaged<CVPixelBuffer>.fromOpaque(info).takeRetainedValue()
        CVPixelBufferUnlockBaseAddress(buffer,.readOnly)
      })
      if provider == nil { held.release();CVPixelBufferUnlockBaseAddress(pixels,.readOnly) }
    }
    guard let provider,
      let image=CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:stride,space:CGColorSpaceCreateDeviceRGB(),
        bitmapInfo:CGBitmapInfo(rawValue:CGBitmapInfo.byteOrder32Little.rawValue|CGImageAlphaInfo.premultipliedFirst.rawValue),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent) else { throw FaceReadError.unreadable }
    return image
  }
  private func sourceIndex(at time: Time) throws -> Int {
    var lo=0,hi=sourceTimes.count
    while lo < hi { let mid=(lo+hi)/2;if sourceTimes[mid] < time { lo=mid+1 } else { hi=mid } }
    guard lo < sourceTimes.count,sourceTimes[lo] == time else { throw FaceReadError.unreadable }
    return lo
  }
  public static func cutScore(_ p: [Double],_ q: [Double]) -> Double {
    guard p.count == 64,q.count == 64 else { return 0 }
    return zip(p,q).reduce(0) { r,pair in let d=pair.0-pair.1,s=pair.0+pair.1;return r+(s > 0 ? d*d/s/2 : 0) }
  }
  /// Each picture lasts to the next presentation, and the final picture lasts to the
  /// declared movie end. Lumix timecode can outlast its last nominal sample by 0.5 ms;
  /// VFR likewise cannot use nominal sample duration to define complete picture coverage.
  private func presentationDuration(index: Int,sampleDuration: CMTime) throws -> Time {
    // SELFTEST HOOK: WO09L1 FA-C8. The old nominal duration leaves P1000401's tail uncovered.
    if FaceEngineFault.enabled("source-duration") { return sampleDuration.isNumeric && sampleDuration.value > 0 ? try Time(sampleDuration) : step }
    let end=index+1 < sourceTimes.count ? sourceTimes[index+1] : asset.duration
    let duration=try end-sourceTimes[index]
    guard duration > .zero else { throw FaceReadError.unreadable }
    return duration
  }
  private static func boxIoU(_ a: CGRect,_ b: CGRect) -> Double {
    let i=a.intersection(b);let area=i.isNull ? 0 : i.width*i.height
    return area/max(Double.leastNonzeroMagnitude,a.width*a.height+b.width*b.height-area)
  }
  private func histogram(_ pixels: CVPixelBuffer) throws -> [Double] {
    guard let pictureStatistics else { throw FaceReadError.unreadable }
    return try pictureStatistics.histogram(pixels)
  }
  private func colorStats(_ f: FaceFrame,pixels: CVPixelBuffer) throws -> (teeth: Double?,low: [Double],median: [Double],high: [Double]) {
    guard let pictureStatistics else { throw FaceReadError.unreadable }
    let w=CVPixelBufferGetWidth(pixels),h=CVPixelBufferGetHeight(pixels)
    func polygon(_ points: [FacePoint]) -> [FacePoint] { points.map { .init(x:$0.x*Double(w)/plane.width,y:$0.y*Double(h)/plane.height) } }
    func cheek(_ eye: [FacePoint],_ corner: FacePoint?) -> [FacePoint] {
      guard eye.count >= 4,let corner else { return [] }
      let lower=eye.sorted { $0.y > $1.y }.prefix(3)
      var p=Array(lower);p.append(corner)
      let cx=p.map(\.x).reduce(0,+)/Double(p.count),cy=p.map(\.y).reduce(0,+)/Double(p.count)
      return p.map { .init(x:cx+($0.x-cx)*0.85,y:cy+($0.y-cy)*0.85) }
    }
    let mouth=f.landmarks.outerLips
    let left=mouth.min { $0.x < $1.x },right=mouth.max { $0.x < $1.x }
    return try pictureStatistics.colorStats(pixels,polygons:[polygon(f.landmarks.innerLips),polygon(cheek(f.landmarks.leftEye,left)),polygon(cheek(f.landmarks.rightEye,right))])
  }
  static func contains(_ poly: [FacePoint],x: Double,y: Double) -> Bool {
    var inside=false,j=poly.count-1
    for i in poly.indices { let a=poly[i],b=poly[j];if (a.y > y) != (b.y > y),x < (b.x-a.x)*(y-a.y)/(b.y-a.y)+a.x { inside.toggle() };j=i }
    return inside
  }
  static func otsu(_ samples: [Double]) -> Double {
    var histogram=[Int](repeating:0,count:256);for value in samples { histogram[min(255,max(0,Int(value*255)))]+=1 }
    let total=Double(samples.count),sum=histogram.enumerated().reduce(0.0) { $0+Double($1.offset*$1.element) }
    var weight=0.0,left=0.0,best = -1.0,threshold=0
    for i in 0..<256 { weight+=Double(histogram[i]);left+=Double(i*histogram[i]);let right=total-weight;guard weight > 0,right > 0 else { continue };let delta=left/weight-(sum-left)/right,variance=weight*right*delta*delta;if variance > best { best=variance;threshold=i } }
    return Double(threshold)/255
  }
  private func log(_ s: String) { FileHandle.standardError.write(Data("Face analysis: \(s)\n".utf8)) }
}

/// Statistics of the already converted BGRA8 analysis picture, never an alternate converter.
/// Job-owned pipelines and bounded buffers; no image, observation or buffer enters a global.
private final class FacePictureStatistics {
  private let queue: MTLCommandQueue
  private let histogramPipeline, samplePipeline, selectPipeline: MTLComputePipelineState
  private let histogramBuffer, lipBuffer, sampleBuffer, countBuffer, pointBuffer, resultBuffer: MTLBuffer
  private let width, height: Int
  private var textureCache: CVMetalTextureCache?
  init(device: MTLDevice,width: Int,height: Int) throws {
    self.width=width;self.height=height
    guard let queue=device.makeCommandQueue() else { throw FaceReadError.unreadable };self.queue=queue
    // SELFTEST HOOK: WO09L1. The child's known-bad shifts real histogram bins.
    let source=ProcessInfo.processInfo.environment["EB_FA_STATISTICS_FAULT"] == "1" ? Self.shader.replacingOccurrences(of:"faceCodes(image,p).x*64/2550000",with:"faceCodes(image,p).x*64/2550000+1u") : Self.shader
    let library=try device.makeLibrary(source:source,options:nil)
    func pipeline(_ name: String) throws -> MTLComputePipelineState {
      guard let function=library.makeFunction(name:name) else { throw FaceReadError.unreadable }
      return try device.makeComputePipelineState(function:function)
    }
    histogramPipeline=try pipeline("faceHistogram");samplePipeline=try pipeline("faceSamples");selectPipeline=try pipeline("faceQuantiles")
    func buffer(_ bytes: Int) throws -> MTLBuffer {
      guard let buffer=device.makeBuffer(length:bytes,options:.storageModeShared) else { throw FaceReadError.pool };return buffer
    }
    histogramBuffer=try buffer(64*4);lipBuffer=try buffer(256*4);countBuffer=try buffer(4)
    // At most two skin samples per analysis pixel (two cheek patches, including overlap).
    sampleBuffer=try buffer(width*height*2*16)
    pointBuffer=try buffer(128*MemoryLayout<SIMD2<Float>>.stride);resultBuffer=try buffer(18*4)
    guard CVMetalTextureCacheCreate(nil,nil,device,nil,&textureCache) == kCVReturnSuccess else { throw FaceReadError.pool }
  }
  private func texture(_ pixels: CVPixelBuffer) throws -> (CVMetalTexture,MTLTexture) {
    guard let textureCache else { throw FaceReadError.pool }
    var wrapped: CVMetalTexture?
    guard CVMetalTextureCacheCreateTextureFromImage(nil,textureCache,pixels,nil,.bgra8Unorm,width,height,0,&wrapped) == kCVReturnSuccess,
      let wrapped,let texture=CVMetalTextureGetTexture(wrapped) else { throw FaceReadError.pool }
    return (wrapped,texture)
  }
  private func run(_ encode: (MTLComputeCommandEncoder) -> Void) throws {
    guard let command=queue.makeCommandBuffer(),let encoder=command.makeComputeCommandEncoder() else { throw FaceReadError.unreadable }
    encode(encoder);encoder.endEncoding();command.commit();command.waitUntilCompleted()
    guard command.status == .completed else { throw FaceReadError.unreadable }
  }
  func histogram(_ pixels: CVPixelBuffer) throws -> [Double] {
    let (wrapped,image)=try texture(pixels)
    memset(histogramBuffer.contents(),0,histogramBuffer.length)
    try run { e in
      e.setComputePipelineState(histogramPipeline);e.setTexture(image,index:0);e.setBuffer(histogramBuffer,offset:0,index:0)
      e.dispatchThreadgroups(.init(width:(width+15)/16,height:(height+15)/16,depth:1),threadsPerThreadgroup:.init(width:16,height:16,depth:1))
    }
    withExtendedLifetime(wrapped) {}
    let bins=histogramBuffer.contents().assumingMemoryBound(to:UInt32.self)
    return (0..<64).map { Double(bins[$0])/Double(width*height) }
  }
  func colorStats(_ pixels: CVPixelBuffer,polygons: [[FacePoint]]) throws -> (teeth: Double?,low: [Double],median: [Double],high: [Double]) {
    let vertices=polygons.flatMap { $0 }.map { SIMD2<Float>(Float($0.x),Float($0.y)) }
    guard vertices.count*MemoryLayout<SIMD2<Float>>.stride <= pointBuffer.length else { throw FaceReadError.unreadable }
    vertices.withUnsafeBytes { if let base=$0.baseAddress { memcpy(pointBuffer.contents(),base,$0.count) } }
    let points=polygons.flatMap { $0 }
    guard !points.isEmpty else { return (nil,[],[],[]) }
    let x0=max(0,min(width,Int(floor(points.map(\.x).min()!)))),y0=max(0,min(height,Int(floor(points.map(\.y).min()!))))
    let x1=max(0,min(width,Int(ceil(points.map(\.x).max()!))+1)),y1=max(0,min(height,Int(ceil(points.map(\.y).max()!))+1))
    guard x0 < x1,y0 < y1 else { return (nil,[],[],[]) }
    var parameters=[UInt32(polygons[0].count),UInt32(polygons[1].count),UInt32(polygons[2].count),UInt32(x0),UInt32(y0),UInt32(x1-x0),UInt32(y1-y0)]
    let (wrapped,image)=try texture(pixels)
    memset(lipBuffer.contents(),0,lipBuffer.length);memset(countBuffer.contents(),0,countBuffer.length)
    try run { e in
      e.setComputePipelineState(samplePipeline);e.setTexture(image,index:0)
      e.setBuffer(pointBuffer,offset:0,index:0);e.setBuffer(sampleBuffer,offset:0,index:1);e.setBuffer(countBuffer,offset:0,index:2);e.setBuffer(lipBuffer,offset:0,index:3)
      parameters.withUnsafeMutableBytes { e.setBytes($0.baseAddress!,length:$0.count,index:4) }
      e.dispatchThreads(.init(width:x1-x0,height:y1-y0,depth:1),threadsPerThreadgroup:.init(width:16,height:16,depth:1))
    }
    withExtendedLifetime(wrapped) {}
    let lips=lipBuffer.contents().assumingMemoryBound(to:UInt32.self)
    let lipCount=(0..<256).reduce(UInt64(0)) { $0+UInt64(lips[$1]) }
    let teeth: Double?
    if lipCount == 0 { teeth=nil } else {
      let sum=(0..<256).reduce(0.0) { $0+Double($1)*Double(lips[$1]) },total=Double(lipCount)
      var weight=0.0,left=0.0,best = -1.0,threshold=0
      for i in 0..<256 {
        weight+=Double(lips[i]);left+=Double(i)*Double(lips[i]);let right=total-weight
        guard weight > 0,right > 0 else { continue }
        let delta=left/weight-(sum-left)/right,variance=weight*right*delta*delta
        if variance > best { best=variance;threshold=i }
      }
      teeth=Double(threshold)/255
    }
    let count=Int(countBuffer.contents().assumingMemoryBound(to:UInt32.self).pointee)
    guard count > 0 else { return (teeth,[],[],[]) }
    try run { e in
      e.setComputePipelineState(selectPipeline);e.setBuffer(sampleBuffer,offset:0,index:0);e.setBuffer(countBuffer,offset:0,index:1);e.setBuffer(resultBuffer,offset:0,index:2)
      e.dispatchThreadgroups(.init(width:18,height:1,depth:1),threadsPerThreadgroup:.init(width:256,height:1,depth:1))
    }
    let selected=resultBuffer.contents().assumingMemoryBound(to:UInt32.self)
    func component(_ rgb: UInt32,_ c: Int) -> Double {
      let r=Double((rgb>>16)&255)/255,g=Double((rgb>>8)&255)/255,b=Double(rgb&255)/255
      let y=0.2126*r+0.7152*g+0.0722*b
      return c == 0 ? y : c == 1 ? (b-y)/1.8556 : (r-y)/1.5748
    }
    func percentile(_ q: Int) -> [Double] {
      let fraction=[0.05,0.5,0.95][q]*Double(count-1),blend=fraction-floor(fraction)
      return (0..<3).map { c in
        let offset=(c*3+q)*2,a=component(selected[offset],c),b=component(selected[offset+1],c)
        return a+(b-a)*blend
      }
    }
    return (teeth,percentile(0),percentile(1),percentile(2))
  }
  private static let shader="""
  #include <metal_stdlib>
  using namespace metal;
  // Decimal coefficients expressed exactly as integers; no histogram approximation.
  uint4 faceCodes(texture2d<float,access::read> image,uint2 p) {
    uint3 rgb=uint3(round(image.read(p).rgb*255.0f));
    uint y=2126*rgb.r+7152*rgb.g+722*rgb.b;
    return uint4(y,uint(int(10000*rgb.b)-int(y)+2550000),uint(int(10000*rgb.r)-int(y)+2550000),(rgb.r<<16)|(rgb.g<<8)|rgb.b);
  }
  kernel void faceHistogram(texture2d<float,access::read> image [[texture(0)]],device atomic_uint *bins [[buffer(0)]],
    uint2 p [[thread_position_in_grid]],uint tid [[thread_index_in_threadgroup]]) {
    threadgroup atomic_uint local[64];
    if(tid<64) atomic_store_explicit(&local[tid],0,memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if(p.x<image.get_width() && p.y<image.get_height()) {
      uint bin=min(63u,faceCodes(image,p).x*64/2550000);
      atomic_fetch_add_explicit(&local[bin],1,memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if(tid<64) atomic_fetch_add_explicit(&bins[tid],atomic_load_explicit(&local[tid],memory_order_relaxed),memory_order_relaxed);
  }
  bool faceContains(device const float2 *points,uint offset,uint count,float2 p) {
    if(count<3) return false;
    bool inside=false;uint j=count-1;
    for(uint i=0;i<count;i++) {
      float2 a=points[offset+i],b=points[offset+j];
      if((a.y>p.y)!=(b.y>p.y) && p.x<(b.x-a.x)*(p.y-a.y)/(b.y-a.y)+a.x) inside=!inside;
      j=i;
    }
    return inside;
  }
  kernel void faceSamples(texture2d<float,access::read> image [[texture(0)]],device const float2 *points [[buffer(0)]],
    device uint4 *samples [[buffer(1)]],device atomic_uint *count [[buffer(2)]],device atomic_uint *lips [[buffer(3)]],
    constant uint *params [[buffer(4)]],uint2 local [[thread_position_in_grid]]) {
    if(local.x>=params[5] || local.y>=params[6]) return;
    uint2 p=local+uint2(params[3],params[4]);float2 centre=float2(p)+0.5f;
    uint4 codes=faceCodes(image,p);
    if(faceContains(points,0,params[0],centre)) atomic_fetch_add_explicit(&lips[min(255u,codes.x/10000)],1,memory_order_relaxed);
    if(codes.x<204000 || codes.x>2422500) return; // Y' in [0.08,0.95].
    uint offset=params[0];
    for(uint cheek=1;cheek<3;cheek++) {
      if(faceContains(points,offset,params[cheek],centre)) {
        uint index=atomic_fetch_add_explicit(count,1,memory_order_relaxed);samples[index]=codes;
      }
      offset+=params[cheek];
    }
  }
  // Exact order statistics: binary rank selection over integer Y'/Cb/Cr keys.
  // Returns the selected original RGB8 sample; Double reconstruction/interpolation
  // preserves FA-06 precision without requiring unsupported GPU Double arithmetic.
  kernel void faceQuantiles(device const uint4 *samples [[buffer(0)]],device const uint *count [[buffer(1)]],device uint *result [[buffer(2)]],
    uint group [[threadgroup_position_in_grid]],uint tid [[thread_index_in_threadgroup]],uint lane [[thread_index_in_simdgroup]],uint simd [[simdgroup_index_in_threadgroup]]) {
    threadgroup uint partial[8];
    uint c=group/6,q=(group/2)%3,side=group%2,n=*count;
    uint percentage=q==0 ? 5 : q==1 ? 50 : 95;
    uint numerator=(n-1)*percentage,rank=min(n-1,numerator/100+(side && numerator%100 ? 1 : 0));
    uint low=0,high=c==0 ? 2550000 : 5100000;
    while(low<high) {
      uint mid=(low+high)/2,found=0;
      for(uint i=tid;i<n;i+=256) found+=samples[i][c]<=mid;
      uint sum=simd_sum(found);if(lane==0) partial[simd]=sum;
      threadgroup_barrier(mem_flags::mem_threadgroup);
      uint total=0;for(uint i=0;i<8;i++) total+=partial[i];
      threadgroup_barrier(mem_flags::mem_threadgroup);
      if(total>rank) high=mid;else low=mid+1;
    }
    uint rgb=0xffffffff;
    for(uint i=tid;i<n;i+=256) if(samples[i][c]==low) rgb=min(rgb,samples[i].w);
    uint selected=simd_min(rgb);if(lane==0) partial[simd]=selected;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if(tid==0) { uint answer=0xffffffff;for(uint i=0;i<8;i++) answer=min(answer,partial[i]);result[group]=answer; }
  }
  """
}
