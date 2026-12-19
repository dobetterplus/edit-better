import Accelerate
import Darwin
import Foundation
import CoreML
import CoreImage
import CoreVideo
import Metal

// QUITCRASH: admission and lifetime shared by the Final Cut and legacy readers.
// Count the whole call, including buffer/model-lock waits and autorelease cleanup.
public enum TeethPredictionLifetime {
  private static let condition=NSCondition()
  private nonisolated(unsafe) static var active=0,closing=false
  private nonisolated(unsafe) static var activeFaces=0,faceDrainObserved=false
  static func begin() throws {
    condition.lock();defer {condition.unlock()}
    guard !closing else {throw CancellationError()};active+=1
  }
  static func end() { condition.lock();active-=1;condition.broadcast();condition.unlock() }
  // The same admission lock covers face reads, including detached single-frame callers.
  // Retire only after synchronous Vision work and its autorelease cleanup finish.
  static func withFaceRead<T>(_ read: () throws -> T) throws -> T {
    condition.lock()
    guard !closing else {condition.unlock();throw CancellationError()}
    activeFaces+=1;condition.unlock()
    defer {condition.lock();activeFaces-=1;condition.broadcast();condition.unlock()}
    return try autoreleasepool(invoking:read)
  }
  @_spi(Checks) public static var activeFacesForChecks: Int {condition.lock();defer {condition.unlock()};return activeFaces}
  @_spi(Checks) public static func waitForFaceDrainForChecks() {
    condition.lock();defer {condition.unlock()}
    while !faceDrainObserved {condition.wait()}
  }
  @_spi(Checks) public nonisolated(unsafe) static var beforeFaceReadForChecks: (@Sendable () -> Void)?
  /// Only after quit is confirmed and the app has finished saving. Predictions
  /// and the release hook need no main-actor work, so this wait cannot strand them.
  public static func prepareForExit() {
    // SELFTEST HOOK: restore main's unsafe exit for lean qualification only.
    let env=ProcessInfo.processInfo.environment
    if env["EDITBETTER_QUITCRASH_SELFTEST"] == "1",env["EB_FAULT_QUIT_DRAIN"] == "1" {return}
    // 51.725 ms measured on bef22c84 + barrier instrumentation (qc03, 11/7).
    // Face request measured 0.65 ms on main + instrumentation (qf04, 11/8).
    // Two seconds is shared by both readers; a stalled GPU never enters exit's
    // static destructors. This fallback runs only after the app's quit work.
    let deadline=Date(timeIntervalSinceNow:2)
    condition.lock();closing=true;condition.broadcast();condition.unlock()
    FaceAnalysisQueue.shared.stopForQuit()
    condition.lock()
    while active > 0 || activeFaces > 0 {
      // SELFTEST handshake: release only after this drain observes a held face read.
      if activeFaces > 0 {faceDrainObserved=true;condition.broadcast()}
      if !condition.wait(until:deadline) {break}
    }
    let remaining=active,remainingFaces=activeFaces;condition.unlock()
    FileHandle.standardError.write(Data("TEETH QUIT active=\(remaining) face_active=\(remainingFaces) bound_seconds=2\n".utf8))
    if remaining > 0 || remainingFaces > 0 {
      FileHandle.standardError.write(Data("TEETH QUIT drain bound hit; bypassing static teardown\n".utf8))
      _exit(0)
    }
  }
  @_spi(Checks) public static var activeForChecks: Int {condition.lock();defer {condition.unlock()};return active}
  @_spi(Checks) public static func waitForShutdownForChecks() {
    condition.lock();defer {condition.unlock()}
    while !closing {condition.wait()}
  }
  @_spi(Checks) public nonisolated(unsafe) static var beforePredictionForChecks: (@Sendable () -> Void)?
}

/// The installed model is read in place. One locked model is shared by every
/// clip and worker; a fixed input pool lets workers render independently.
public final class FinalCutTeethModel: @unchecked Sendable {
  public static let fallbackNote="Final Cut's teeth model wasn't found, so Edit Better used its own teeth reader."
  /// Final Cut's own model, read in place. Tested with "Final Cut Pro Creator Studio" 13.0; the plain "Final Cut Pro" app is
  /// tried second. Either way the identity check below decides: a different model is never used.
  public static let directory: URL = {
    let inside="Contents/Frameworks/ProTracker.framework/Versions/A/Frameworks/ANSTKitVideoApps.framework/Versions/A/Resources/anst_large_v29.mlmodelc"
    let found=["/Applications/Final Cut Pro Creator Studio.app","/Applications/Final Cut Pro.app"].map { URL(fileURLWithPath:$0).appendingPathComponent(inside) }
    return found.first { FileManager.default.fileExists(atPath:$0.path) } ?? found[0]
  }()
  // evidence.json, Auto Mask Investigation, 2026-10-27. Updating FCP does not
  // silently change the reader that generated a saved version-5 record.
  private static let identity=[
    "model.mil":"5608b7d45ca98f959a5639c0e062fe136dbe2c6c5decb98ecdc1c14f0b4f9179",
    "weights/weight.bin":"3e9b9ac94539a64e3967f75671cf609ee2c3a9eaf50c69e9acf58bbd02333f3e"]
  private static let singleton: Result<FinalCutTeethModel,Error> = Result {try FinalCutTeethModel(directory:directory)}
  public static func shared() throws -> FinalCutTeethModel {
    // SELFTEST HOOK: exercise a missing installation without poisoning the shared
    // production instance, or changing which model another clip will use.
    if ProcessInfo.processInfo.processName == "ebcheck",let path=ProcessInfo.processInfo.environment["EB_FCP_TEETH_PATH"] {
      try verifyIdentity(directory:URL(fileURLWithPath:path))
    }
    return try singleton.get()
  }
  /// Lean speed-up 11/29/2026: up to two model copies (GPU, and Neural Engine when it reads identically) predict in
  /// parallel; inputs render into a small fixed pool, so a scan can decode the next frame while the models run.
  private final class Engine: @unchecked Sendable { let model: MLModel,name: String;init(_ m: MLModel,_ n: String) {model=m;name=n} }
  private let engines: [Engine]
  private let engineGate=NSCondition()
  private var freeEngines: [Int]
  private let inputs=NSCondition()
  private var availableInputs: [CVPixelBuffer]
  /// Frames that may be rendered and waiting for a model at once (bounded memory: 1024 x 768 BGRA each).
  public static let pipelineDepth=4
  static var identityDigest: String {identity.sorted {$0.key < $1.key}.map {$0.key+"="+$0.value}.joined(separator:",")}
  static func verify(directory: URL) throws {try verifyIdentity(directory:directory)}
  private static func verifyIdentity(directory: URL) throws {
    for (path,hash) in identity {
      guard TeethModels.hex(try Data(contentsOf:directory.appendingPathComponent(path),options:.mappedIfSafe)) == hash else {throw TeethReadError.unavailable("Final Cut model identity changed")}
    }
  }
  /// Which compute units run the extra model copy (nil = GPU only). Set from measurement; see GEAR.md lean log.
  static let secondEngine: MLComputeUnits? = .cpuAndNeuralEngine
  private init(directory: URL) throws {
    try Self.verifyIdentity(directory:directory)
    var buffers=[CVPixelBuffer]();buffers.reserveCapacity(Self.pipelineDepth)
    for _ in 0..<Self.pipelineDepth {
      var made: CVPixelBuffer?
      guard CVPixelBufferCreate(nil,1024,768,kCVPixelFormatType_32BGRA,[kCVPixelBufferIOSurfacePropertiesKey:[:]] as CFDictionary,&made) == kCVReturnSuccess,let made else {throw TeethReadError.prediction("Final Cut input buffer")}
      buffers.append(made)
    }
    availableInputs=buffers
    let gpu=MLModelConfiguration();gpu.computeUnits = .cpuAndGPU
    var list=[Engine(try autoreleasepool {try MLModel(contentsOf:directory,configuration:gpu)},"gpu")]
    if let units=Self.secondEngine {
      let config=MLModelConfiguration();config.computeUnits=units
      if let second=try? autoreleasepool(invoking:{try MLModel(contentsOf:directory,configuration:config)}) {list.append(Engine(second,"ane"))}
    }
    engines=list;freeEngines=Array(list.indices)
  }
  public struct Prediction: Sendable {
    /// Cropped probabilities in the model's 1024 x 768 coordinate space.
    public var teeth: TeethBitmap?,mouth: TeethBitmap?
    public var layers: FinalCutLayers? = nil
    public var layersFailure: String? = nil
  }
  /// A rendered model input that owns one pool buffer until `infer` (or `discard`) returns it.
  public final class Input: @unchecked Sendable {
    fileprivate let buffer: CVPixelBuffer;fileprivate weak var owner: FinalCutTeethModel?;fileprivate var returned=false
    fileprivate init(_ b: CVPixelBuffer,_ o: FinalCutTeethModel) {buffer=b;owner=o}
    public func discard() {owner?.giveBack(self)}
    deinit {if !returned {owner?.giveBack(self)}}
  }
  fileprivate func giveBack(_ input: Input) {
    inputs.lock();if !input.returned {input.returned=true;availableInputs.append(input.buffer);inputs.signal()};inputs.unlock()
  }
  /// No Core ML result escapes this per-prediction pool. Without this pool the
  /// independent 10/27 probe retained about 70 MB per frame (0.87 GB with it).
  public func predict(_ image: CIImage,context: CIContext,includingMouth: Bool=false,soft: Bool=false,includingLayers: Bool=false) throws -> Prediction {
    let input=try render(image,context:context)
    return try infer(input,includingMouth:includingMouth,soft:soft,includingLayers:includingLayers)
  }
  /// The whole picture, origin-normalized, resized independently in X and Y to the model's 1024 x 768 input.
  /// Blocks while every pool buffer is in flight (this is the pipeline's memory bound).
  public func render(_ image: CIImage,context: CIContext) throws -> Input {
    try TeethPredictionLifetime.begin();defer {TeethPredictionLifetime.end()}
    return try autoreleasepool {
      inputs.lock()
      while availableInputs.isEmpty {inputs.wait()}
      let buffer=availableInputs.removeLast()
      inputs.unlock()
      let input=Input(buffer,self)
      let scaled=image.transformed(by:CGAffineTransform(translationX:-image.extent.minX,y:-image.extent.minY))
        .transformed(by:.init(scaleX:1024/image.extent.width,y:768/image.extent.height))
      context.render(scaled,to:buffer,bounds:CGRect(x:0,y:0,width:1024,height:768),colorSpace:nil)
      return input
    }
  }
  public func infer(_ input: Input,includingMouth: Bool=false,soft: Bool=false,includingLayers: Bool=false) throws -> Prediction {
    try TeethPredictionLifetime.begin();defer {TeethPredictionLifetime.end()}
    defer {giveBack(input)}
    return try autoreleasepool {
      let start=CFAbsoluteTimeGetCurrent()
      defer {TeethTracker.timingForChecks?("FCPinclusive",CFAbsoluteTimeGetCurrent()-start)}
      engineGate.lock()
      while freeEngines.isEmpty {engineGate.wait()}
      let slot=freeEngines.removeFirst()
      engineGate.unlock()
      let result: MLFeatureProvider
      do {
        defer {engineGate.lock();freeEngines.insert(slot,at:0);freeEngines.sort();engineGate.signal();engineGate.unlock()}
        TeethPredictionLifetime.beforePredictionForChecks?()
        let predictionStart=CFAbsoluteTimeGetCurrent()
        result=try engines[slot].model.prediction(from:MLDictionaryFeatureProvider(dictionary:["input_image":MLFeatureValue(pixelBuffer:input.buffer)]))
        // SELFTEST HOOK: TI-FCP-SPEED fail-first (ebcheck only): a 60 ms slower model.
        if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_FCP_MASK"] == "slow" {Thread.sleep(forTimeInterval:0.06)}
        TeethTracker.timingForChecks?("FCPpredict",CFAbsoluteTimeGetCurrent()-predictionStart)
      }
      // The model is free for the next frame; this frame's output is copied out below (lean fix: was under the lock).
      let copyStart=CFAbsoluteTimeGetCurrent()
      defer {TeethTracker.timingForChecks?("FCPcopy",CFAbsoluteTimeGetCurrent()-copyStart)}
        guard let output=result.featureValue(for:"output")?.multiArrayValue,
          output.shape.map(\.intValue) == [1,23,768,1024] else {throw TeethReadError.prediction("Final Cut output shape")}
        let strides=output.strides.map(\.intValue),type=output.dataType
        guard type == .float32 || type == .float16 else {throw TeethReadError.prediction("Final Cut output type")}
        let pointer=output.dataPointer,p32=pointer.assumingMemoryBound(to:Float.self),p16=pointer.assumingMemoryBound(to:Float16.self)
        func channel(_ channel: Int) throws -> TeethBitmap? {
          var bytes=[UInt8](repeating:0,count:1024*768),x0=1024,y0=768,x1 = -1,y1 = -1
          for y in 0..<768 {for x in 0..<1024 {
            let offset=channel*strides[1]+y*strides[2]+x*strides[3]
            let v=type == .float32 ? p32[offset] : Float(p16[offset])
            guard v.isFinite else {throw TeethReadError.prediction("Final Cut non-finite probability")}
            let b=UInt8(min(255,max(0,(v*255).rounded())))
            bytes[y*1024+x]=b
            // Soft (normal FCP route): the bounding box of EVERY non-zero value, so no soft
            // tail is lost. Legacy agreement keeps its original >=0.2 box and padding.
            if b >= (soft ? 1 : 51) {x0=min(x0,x);x1=max(x1,x);y0=min(y0,y);y1=max(y1,y)}
          }}
          guard x1 >= x0 else {return nil}
          if !soft {x0=max(0,x0-2);x1=min(1023,x1+2);y0=max(0,y0-2);y1=min(767,y1+2)}
          var data=Data();for y in y0...y1 {data.append(contentsOf:bytes[y*1024+x0...y*1024+x1])}
          return TeethBitmap(width:x1-x0+1,height:y1-y0+1,x:Double(x0),y:Double(y0),scale:1,bytes:data)
        }
        // Vectorized copy (Accelerate): the same bytes and box as `channel` with soft = true, about 10x faster.
        // Lean fix 11/29: teeth now use it too (it was only the extra layers). Float16 outputs convert first.
        // Round the Float product in Double so +0.5 cannot round a value just below a half-integer up.
        func layerChannel(_ index: Int) throws -> TeethBitmap? {
          guard strides[2] == 1024,strides[3] == 1 else {return try channel(index)}
          let count=1024*768,n=vDSP_Length(count)
          var values=[Float](repeating:0,count:count),precise=[Double](repeating:0,count:count)
          var sum: Float=0,low: Float=0,high: Float=1,scale: Float=255,half: Double=0.5
          if type == .float32 {
            let source=p32.advanced(by:index*strides[1])
            vDSP_sve(source,1,&sum,n)
            guard sum.isFinite else {throw TeethReadError.prediction("Final Cut non-finite probability")}
            vDSP_vclip(source,1,&low,&high,&values,1,n)
          } else {
            let ok=values.withUnsafeMutableBufferPointer {d -> Bool in
              var src=vImage_Buffer(data:UnsafeMutableRawPointer(mutating:p16.advanced(by:index*strides[1])),height:1,width:vImagePixelCount(count),rowBytes:count*2)
              var dst=vImage_Buffer(data:d.baseAddress!,height:1,width:vImagePixelCount(count),rowBytes:count*4)
              return vImageConvert_Planar16FtoPlanarF(&src,&dst,0) == kvImageNoError
            }
            guard ok else {return try channel(index)}
            vDSP_sve(values,1,&sum,n)
            guard sum.isFinite else {throw TeethReadError.prediction("Final Cut non-finite probability")}
            values.withUnsafeMutableBufferPointer {p in vDSP_vclip(p.baseAddress!,1,&low,&high,p.baseAddress!,1,n)}
          }
          values.withUnsafeMutableBufferPointer {p in vDSP_vsmul(p.baseAddress!,1,&scale,p.baseAddress!,1,n)}
          vDSP_vspdp(values,1,&precise,1,n)
          precise.withUnsafeMutableBufferPointer {p in vDSP_vsaddD(p.baseAddress!,1,&half,p.baseAddress!,1,n)}
          var bytes=[UInt8](repeating:0,count:count)
          vDSP_vfixu8D(precise,1,&bytes,1,n)
          var x0=1024,y0=768,x1 = -1,y1 = -1
          bytes.withUnsafeBufferPointer {p in
            for y in 0..<768 {
              let row=y*1024;var left=0
              while left < 1024 && p[row+left] == 0 {left+=1}
              guard left < 1024 else {continue}
              var right=1023
              while p[row+right] == 0 {right-=1}
              x0=min(x0,left);x1=max(x1,right);y0=min(y0,y);y1=y
            }
          }
          guard x1 >= x0 else {return nil}
          var data=Data(capacity:(x1-x0+1)*(y1-y0+1))
          for y in y0...y1 {data.append(contentsOf:bytes[y*1024+x0...y*1024+x1])}
          return TeethBitmap(width:x1-x0+1,height:y1-y0+1,x:Double(x0),y:Double(y0),scale:1,bytes:data)
        }
        // SELFTEST HOOK: TI-FCP-MASK fail-firsts (ebcheck only): wrong channel / hard-thresholded output.
        let fault=ProcessInfo.processInfo.processName == "ebcheck" ? ProcessInfo.processInfo.environment["EB_FAULT_FCP_MASK"] : nil
        var teeth=try soft ? layerChannel(fault == "channel" ? 7 : 12) : channel(fault == "channel" ? 7 : 12)
        if fault == "hard",let t=teeth {teeth=TeethBitmap(width:t.width,height:t.height,x:t.x,y:t.y,scale:t.scale,bytes:Data(t.bytes.map {$0 >= 128 ? 255 : 0}))}
        // TI-FCP-FOOTPRINT fail-first: the mask displaced 25 model pixels (about 145 source pixels) to the right.
        if fault == "shift",let t=teeth {teeth=TeethBitmap(width:t.width,height:t.height,x:min(1024-Double(t.width),t.x+25),y:t.y,scale:t.scale,bytes:t.bytes)}
        // WT-NOFLASH fail-first: every 9th prediction reads empty.
        if fault == "drop" {FinalCutTeeth.dropCounter+=1;if FinalCutTeeth.dropCounter%9 == 0 {teeth=nil}}

        var layers: FinalCutLayers?,layersFailure: String?
        if soft && includingLayers {
          let extraStart=CFAbsoluteTimeGetCurrent()
          defer {TeethTracker.timingForChecks?("FCPlayersCopy",CFAbsoluteTimeGetCurrent()-extraStart)}
          let personChannel=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_FCPL"] == "channel" ? 13 : 10
          do {layers=try FinalCutLayers(skin:layerChannel(2),eyes:layerChannel(4),person:layerChannel(personChannel),clothing:layerChannel(13))}
          catch {layersFailure=String(describing:error)} // Extra channels can never take down a tooth read.
        }
        return try Prediction(teeth:teeth,mouth:includingMouth ? channel(7) : nil,layers:layers,layersFailure:layersFailure)
    }
  }
}

/// Normal Whiten Teeth route (TEETH-FCP, Chris 10/28): Final Cut's channel-12 soft mask of the WHOLE picture
/// entering Whiten Teeth IS the mask. One operation serves the viewer, the read-ahead and export.
public enum FinalCutTeeth {
  public static let readerVersion="6"
  /// Bump when the model input recipe (resize, domain, orientation) changes.
  /// "2" (11/29/2026): the scan grades a 1024-class copy of the frame instead of the full 6K picture.
  public static let preprocessRevision="2"
  private static let lock=NSLock()
  private nonisolated(unsafe) static var verified=[String:Bool]()
  /// True when the installed model is present with the verified identity (no Core ML load; one hash per process).
  /// Missing or identity-changed models select the legacy reader and its visible note.
  public static var available: Bool {
    var path=FinalCutTeethModel.directory.path
    // SELFTEST HOOK: the same override shared() honours (ebcheck only).
    if ProcessInfo.processInfo.processName == "ebcheck" {
      if ProcessInfo.processInfo.environment["EB_TEETH_ROUTE"] == "legacy" {return false}
      if let p=ProcessInfo.processInfo.environment["EB_FCP_TEETH_PATH"] {path=p}
    }
    if let known=lock.withLock({verified[path]}) {return known}
    let ok=(try? FinalCutTeethModel.verify(directory:URL(fileURLWithPath:path))) != nil
    lock.withLock {verified[path]=ok}
    return ok
  }
  /// Warm identity + Core ML load off the main thread, once per process (the menu proof states whether this ran first).
  private nonisolated(unsafe) static var warming=false
  nonisolated(unsafe) static var dropCounter=0
  public static func warm() {
    guard lock.withLock({ let first = !warming;warming=true;return first }) else { return }
    DispatchQueue.global(qos:.utility).async {_ = available;if available {_ = try? FinalCutTeethModel.shared();FaceAnalyzer.warmOneFrameRead()}}
  }
  /// Waits until the warm-up has loaded the model (checks state "warm" explicitly).
  public static func warmed() async { warm();await Task.detached(priority:.utility) {_ = available;if available {_ = try? FinalCutTeethModel.shared();FaceAnalyzer.warmOneFrameRead()}}.value }
  private static let context: CIContext = {
    let device=MTLCreateSystemDefaultDevice()
    let options: [CIContextOption:Any]=[.workingColorSpace:NSNull(),.outputColorSpace:NSNull(),.cacheIntermediates:false]
    return device.map {CIContext(mtlDevice:$0,options:options)} ?? CIContext(options:options)
  }()
  /// The picture exactly as it enters Whiten Teeth, display-encoded. Above a conversion (log
  /// domain) the entry picture is the camera code picture, as Final Cut's Auto Mask would see it.
  static func modelInput(_ image: CIImage,logDomain: Bool,profile: InputProfile,state: ColorKernelRenderState) throws -> CIImage {
    logDomain ? try GradeKernel.run(image,ops:[.basic(2,profile:profile)],state:state) : image
  }
  /// Model-space (1024 x 768) soft mask; nil = a completed read with no teeth. Throws on any prediction failure.
  public static func mask(entry image: CIImage) throws -> TeethBitmap? {
    try prediction(entry:image).teeth
  }
  static func prediction(entry image: CIImage,includingLayers: Bool=false) throws -> FinalCutTeethModel.Prediction {
    guard image.extent.width > 0,image.extent.height > 0,image.extent.width.isFinite,image.extent.height.isFinite else {throw TeethReadError.prediction("Final Cut input extent")}
    // SELFTEST HOOK: TI-FCP-FRAME / WT-EXPORT failure leg (ebcheck only).
    if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_FCP_PREDICT"] == "throw" {throw TeethReadError.prediction("planted failure")}
    let start=CFAbsoluteTimeGetCurrent();defer {TeethTracker.timingForChecks?("FCPmask",CFAbsoluteTimeGetCurrent()-start)}
    return try FinalCutTeethModel.shared().predict(image,context:context,soft:true,includingLayers:includingLayers)
  }
  /// Lean speed-up 11/29: render `entry` into a pooled model input now; `FinalCutTeethModel.infer` predicts later.
  static func render(entry image: CIImage,model: FinalCutTeethModel) throws -> FinalCutTeethModel.Input {
    guard image.extent.width > 0,image.extent.height > 0,image.extent.width.isFinite,image.extent.height.isFinite else {throw TeethReadError.prediction("Final Cut input extent")}
    return try model.render(image,context:context)
  }
  /// A model-space mask placed over a picture of `size` (independent X / Y mapping, pixel centres aligned).
  public static func placed(_ bitmap: TeethBitmap,size: CGSize) -> TeethBitmap {
    let sx=Double(size.width)/1024,sy=Double(size.height)/768
    var b=TeethBitmap(width:bitmap.width,height:bitmap.height,x:bitmap.x*sx,y:bitmap.y*sy,scale:sx,bytes:bitmap.bytes)
    b.yScale=sy;return b
  }
  /// Recipe identity of the picture entering Whiten Teeth: the enabled entries above it (payloads,
  /// masks, LUT digests ride in the payloads) and the input profile. Downstream edits never enter.
  public static func inputDigest(_ effects: [Effect],profile: InputProfile) -> String? {
    guard let index=effects.firstIndex(where:{e in if case .whitenTeeth=e.payload {return e.enabled};return false}) else {return nil}
    struct Entry: Encodable {var payload: EffectPayload;var masks: MaskSet?}
    struct Recipe: Encodable {var entries: [Entry];var profile: InputProfile;var model: String;var preprocess: String}
    // Lean fix 11/29: plain color tweaks above Whiten Teeth (wheels, curves, hue/sat, match, heal, smoothing) no longer
    // key the scan, so nudging a slider keeps the finished teeth read. The LUT/conversion/look boundary, keyers,
    // mattes and custom filters still do: they change what the picture IS, not just its color.
    func keys(_ p: EffectPayload) -> Bool {
      switch p { case .colorWheels,.hueSatCurves,.colorCurves,.matchColor,.heal,.skinSmooth:return false;default:return true }
    }
    let entries=effects[..<index].filter { $0.enabled && keys($0.payload) }.map {Entry(payload:$0.payload,masks:$0.masks)}
    // SELFTEST HOOK: TI-FCP-ENTRY fail-first: a key that ignores the stack above Whiten Teeth.
    let ignore=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_FCP_ENTRY"] == "key"
    return FaceCanonical.digest(Recipe(entries:ignore ? [] : entries,profile:profile,model:FinalCutTeethModel.identityDigest,preprocess:preprocessRevision))
  }
  // In-process memo for masks whose key is not (yet) a durable demand (live preview drags).
  private nonisolated(unsafe) static var memo=[String:TeethBitmap?](),memoOrder=[String]()
  static func memoized(_ key: String) -> TeethBitmap?? {lock.withLock {memo[key]}}
  static func remember(_ key: String,_ value: TeethBitmap?) {
    lock.withLock {
      if memo.updateValue(value,forKey:key) == nil {memoOrder.append(key)}
      while memoOrder.count > 600 {memo[memoOrder.removeFirst()]=nil}
    }
  }
  /// The saved E+ look's face-height scale (one apply-time face read). Rows saved before TEETH-FCP have none:
  /// they use a third of the picture height (a chest-up talking head), never a per-frame face read.
  public static func faceHeight(_ p: WhitenTeethParams,planeHeight: Double) -> Double { p.faceHeight ?? planeHeight/3 }
  /// THE shared operation (viewer, skim, playback, export): the saved record for this source frame, else a
  /// prediction from exactly `entry`, the picture entering Whiten Teeth. A prediction failure throws; an unread
  /// frame never renders unwhitened and never borrows another frame's mask.
  static func resolve(effects: [Effect],profile: InputProfile,entry: CIImage,logDomain: Bool,context: FaceFrameContext,target: FaceTarget,state: ColorKernelRenderState) throws -> TeethBitmap? {
    guard let digest=inputDigest(effects,profile:profile),
      let (key,durable)=context.resources.finalCutTeethKey(itemID:context.itemID,target:target,inputDigest:digest),
      let shown=context.resources.finalCutTeethFrame(itemID:context.itemID,at:context.time) else { throw TeethReadError.unavailable("Whiten Teeth frame has no source picture") }
    var frame=shown
    // SELFTEST HOOK: TI-FCP-FRAME fail-first (ebcheck only): label the requested frame as its neighbour.
    if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_FCP_FRAME"] == "neighbour",let next=try? frame.time+frame.duration { frame.time=next;frame.index+=1 }
    if let saved=context.resources.finalCutTeethRecord(key,itemID:context.itemID,at:frame.time) { return saved.bitmap }
    let memoKey=memoKey(key,frame.time)
    if let known=memoized(memoKey) { return known }
    // SELFTEST HOOK: TI-FCP-FRAME fail-first (ebcheck only): an unread frame rendered as an empty mask.
    if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_FCP_FRAME"] == "empty" { return nil }
    let input=try modelInput(entry,logDomain:logDomain,profile:profile,state:state)
    let layerKey=context.resources.finalCutLayersKey(itemID:context.itemID,inputDigest:digest)
    let needsLayers=layerKey.map {context.resources.keys.contains(.teeth($0))} ?? false
    let result=try prediction(entry:input,includingLayers:needsLayers),bitmap=result.teeth
    if let layers=result.layers,let layerKey,
      let row=try? FinalCutLayerRecord(index:frame.index,time:frame.time,duration:frame.duration,layers:layers) {
      FinalCutAutoMask.remember(row,key:layerKey)
      FaceAnalysisQueue.shared.landFinalCutLayers(row,key:layerKey)
    }
    remember(memoKey,bitmap)
    observeForChecks?(key,frame.time,bitmap,input)
    if durable {
      var row=TeethRecord(index:frame.index,time:frame.time,duration:frame.duration,metrics:.init(),bitmap:bitmap)
      row.finalCutReaderVersion=readerVersion
      FaceAnalysisQueue.shared.landFinalCutTeeth(row,key:key)
    }
    return bitmap
  }
  static func memoKey(_ key: FaceTeethKey,_ time: Time) -> String { FaceCanonical.digest(key)+"|\(time.value)/\(time.timescale)" }
  /// Remember the apply-time mask under the key/frame the new row's render will ask for (planner -> first render).
  @MainActor static func seed(item: TimelineItem,project: Project,target: FaceTarget,look: TeethLookK,time: Time,bitmap: TeethBitmap) {
    guard let base=FacePrerequisites.frameKey(item:item,project:project),case .asset(let clip)=item.content,
      let asset=project.assets.first(where:{$0.id == clip.assetID}) else { return }
    let position=ColorEdits.resolvedIndex(ColorEdits.defaultPlacement(for:"whiten_teeth",effects:item.effects),item:item,project:project)
    let effects=ColorDomains.expanded(Array(item.effects.prefix(position)),looks:project.looks)+[Effect(name:"Whiten Teeth",payload:.whitenTeeth(.init(target:target,look:look)))]
    guard let digest=inputDigest(effects,profile:item.effectiveInputProfile(in:project)),let frame=try? (asset.frameRate ?? project.settings.frameRate).floor(time) else { return }
    remember(memoKey(.finalCut(target:.init(frames:base,target:target),inputDigest:digest),frame),bitmap)
  }
  /// The already read mask (saved or remembered) for the CPU reference twin; nil = not read yet, .some(nil) = empty.
  static func known(effects: [Effect],profile: InputProfile,context: FaceFrameContext,target: FaceTarget) throws -> TeethBitmap?? {
    guard let digest=inputDigest(effects,profile:profile),
      let (key,_)=context.resources.finalCutTeethKey(itemID:context.itemID,target:target,inputDigest:digest),
      let frame=context.resources.finalCutTeethFrame(itemID:context.itemID,at:context.time) else { return nil }
    if let saved=context.resources.finalCutTeethRecord(key,itemID:context.itemID,at:frame.time) { return .some(saved.bitmap) }
    return memoized(memoKey(key,frame.time))
  }
  /// SELFTEST observation: main's tooth extraction, before storage (on demand or read-ahead).
  @_spi(Checks) public nonisolated(unsafe) static var observeForChecks: (@Sendable (FaceTeethKey,Time,TeethBitmap?,CIImage) -> Void)?
  @_spi(Checks) public static func clearMemoForChecks() { lock.withLock { memo.removeAll();memoOrder.removeAll() } }
}

/// Extra Auto Mask layers share the teeth predictor, input recipe and source-frame clock.
/// No tooth record is used as evidence that these independent records have been read.
public enum FinalCutAutoMask {
  public static let missingNote="Needs Final Cut Pro's Auto Mask (not found)"
  public static let fallbackNote="Final Cut Pro's Auto Mask wasn't available, so Eyes and Skin used Edit Better's face points."
  private static let lock=NSLock()
  private nonisolated(unsafe) static var memo=[String:FinalCutLayerRecord]()
  private nonisolated(unsafe) static var order=[String]()
  private nonisolated(unsafe) static var failures=Set<FaceMediaKey>()
  /// A teeth row supplies the proven recipe verbatim. With no teeth row, stop after
  /// the clip's last LUT/conversion; model masks never feed their own correction back into the reader.
  public static func recipe(effects: [Effect],profile: InputProfile) -> (effects: [Effect],before: Int,digest: String) {
    if let index=effects.firstIndex(where:{e in if case .whitenTeeth=e.payload {return e.enabled};return false}),
      let digest=FinalCutTeeth.inputDigest(effects,profile:profile) {
      return (Array(effects[...index]),index,digest)
    }
    let end=effects.lastIndex(where:{e in
      guard e.enabled else {return false}
      switch e.payload {case .customLUT,.conversion:return true;default:return false}
    }).map {$0+1} ?? 0
    let entries=Array(effects.prefix(end))
    // Match the picture keySource actually samples; slider-only face corrections are bypassed.
    let bypass=ColorPipeline.samplingBypass(entries,boundary:ColorDomains.boundary(entries,profile:profile,looks:[]))
    // SELFTEST: F3 restores the old digest's bypassed slider rows.
    let keyFault=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_FCPL"] == "slider-key"
    struct Entry: Encodable {var payload: EffectPayload;var masks: MaskSet?}
    struct Recipe: Encodable {var entries: [Entry];var profile: InputProfile;var model: String;var preprocess: String}
    return (entries,end,FaceCanonical.digest(Recipe(entries:entries.filter {$0.enabled && (keyFault || !bypass.contains($0.id))}.map {Entry(payload:$0.payload,masks:$0.masks)},profile:profile,model:FinalCutTeethModel.identityDigest,preprocess:FinalCutTeeth.preprocessRevision)))
  }
  public static func key(frames: FaceFrameKey,inputDigest: String) -> FaceTeethKey {
    let target=FaceTarget(media:frames.media,seeds:[.init(time:.zero,box:[0,0,1,1])])
    return .finalCutLayers(target:.init(frames:frames,target:target),inputDigest:inputDigest)
  }
  public static func note(media: FaceMediaKey? = nil,region: FaceRegionKind) -> String? {
    guard region.usesAutoMask else {return nil}
    if !FinalCutTeeth.available || media.map({key in lock.withLock {failures.contains(key)}}) == true {
      return region.modelOnly ? missingNote : fallbackNote
    }
    return nil
  }
  static func failed(media: FaceMediaKey) {lock.withLock {_ = failures.insert(media)}}
  /// SELFTEST HOOK (PERSON-MATTE C3-NOTE): the state a failed Auto Mask read leaves for this media (its visible note), without a read.
  @_spi(Checks) public static func failForChecks(media: FaceMediaKey) {failed(media:media)}
  static func remember(_ record: FinalCutLayerRecord,key: FaceTeethKey) {
    let k=FinalCutTeeth.memoKey(key,record.time)
    lock.withLock {
      if memo[k] == nil {order.append(k)}
      memo[k]=record
      // Compressed records only, bounded independently of footage length.
      while order.count > 60 {memo.removeValue(forKey:order.removeFirst())}
    }
  }
  public static func resolve(input: CIImage,inputDigest: String,context: FaceFrameContext,teethTarget: FaceTarget? = nil) throws -> FinalCutLayers {
    guard let key=context.resources.finalCutLayersKey(itemID:context.itemID,inputDigest:inputDigest),
      let frame=context.resources.finalCutTeethFrame(itemID:context.itemID,at:context.time) else {throw TeethReadError.unavailable("Auto Mask frame has no source picture")}
    if let saved=context.resources.finalCutLayersRecord(key,itemID:context.itemID,at:frame.time) {return try saved.layers}
    if let known=lock.withLock({memo[FinalCutTeeth.memoKey(key,frame.time)]}) {return try known.layers}
    let prediction: FinalCutTeethModel.Prediction
    do {
      prediction=try FinalCutTeeth.prediction(entry:input,includingLayers:true)
      guard prediction.layers != nil else {throw TeethReadError.prediction(prediction.layersFailure ?? "Auto Mask layers missing")}
    } catch {
      failed(media:key.media)
      let row=FinalCutLayerRecord(index:frame.index,time:frame.time,duration:frame.duration,failure:String(describing:error))
      remember(row,key:key);FaceAnalysisQueue.shared.landFinalCutLayers(row,key:key)
      throw error
    }
    let layers=prediction.layers!
    if let teethTarget,let (toothKey,durable)=context.resources.finalCutTeethKey(itemID:context.itemID,target:teethTarget,inputDigest:inputDigest) {
      let memoKey=FinalCutTeeth.memoKey(toothKey,frame.time)
      if FinalCutTeeth.memoized(memoKey) == nil {FinalCutTeeth.remember(memoKey,prediction.teeth)}
      if durable {
        var tooth=TeethRecord(index:frame.index,time:frame.time,duration:frame.duration,metrics:.init(),bitmap:prediction.teeth)
        tooth.finalCutReaderVersion=FinalCutTeeth.readerVersion
        FaceAnalysisQueue.shared.landFinalCutTeeth(tooth,key:toothKey)
      }
    }
    let row=try FinalCutLayerRecord(index:frame.index,time:frame.time,duration:frame.duration,layers:layers)
    remember(row,key:key)
    FaceAnalysisQueue.shared.landFinalCutLayers(row,key:key)
    return layers
  }
}
