import CoreImage
import CryptoKit
import Foundation
import Metal

/// Compile failures remain loud and permanent, scoped to their kernel users. Item failures belong to
/// the exact (item, expanded-list digest) that failed. A first failure blocks that
/// key until the next composition rebuild grants ONE retry; a failure of that
/// retry makes it sticky for the session (until the list's digest changes). A
/// successful retry clears it and leaves the retry's generation as that key's
/// watermark (N2-F1-R03). Late results from frames begun before a retry never
/// count as the retry's outcome and never re-block a recovered key; they still
/// reach the export ledger. Counts include processor tiles/passes.
public final class ColorKernelDiagnostics: @unchecked Sendable {
  public static let shared=ColorKernelDiagnostics()
  public init() {}
  public struct Snapshot: Sendable {
    public let failure: String?, guardedPixels: UInt64, dispatches: UInt64, maximumProgramBytes: Int
  }
  /// One item's expanded effect list as rendered; the digest includes the effective profile.
  public struct ItemKey: Hashable, Sendable {
    public let itemID: UUID, digest: String
    /// Dependency annotation only; ledger identity remains (item, digest).
    public let usesImageKernel: Bool
    public init(itemID: UUID, digest: String, usesImageKernel: Bool = false) {
      self.itemID=itemID;self.digest=digest;self.usesImageKernel=usesImageKernel
    }
    public static func == (a: Self,b: Self) -> Bool { a.itemID == b.itemID && a.digest == b.digest }
    public func hash(into hasher: inout Hasher) { hasher.combine(itemID);hasher.combine(digest) }
  }
  /// Ledger entry: never cleared by a retry, so an export can see a failure that
  /// happened (and was later retried) while it was running. `key == nil` = compile failure.
  public struct FailureRecord: Sendable {
    public let key: ItemKey?, message: String, sequence: UInt64
  }
  private struct ItemFailure { var message: String, strikes: Int, retrying: Bool, retryGeneration: UInt64 }
  private let lock=NSLock()
  private var failure: String?, failureSequence: UInt64=0, guarded: UInt64=0, dispatched: UInt64=0, pending: Int=0, maximumProgramBytes: Int=0
  private var itemDigests: [UUID:String]=[:], itemFailures: [ItemKey:ItemFailure]=[:], ledger: [ItemKey:FailureRecord]=[:]
  private var imageCompileFailure: FailureRecord?
  private var sequence: UInt64=0, generation: UInt64=0, injected: [UUID:Int]=[:]
  /// N2-F1-R03: per key, the generation of the retry that recovered it. A failure from a
  /// frame begun before it is stale: it reaches the export ledger, never the blocking state.
  private var recovered: [ItemKey:UInt64]=[:]
  private var sourceFormats: [UUID:UInt32]=[:]
  public func recordSourceFormat(_ format: UInt32,itemID: UUID) { lock.withLock { sourceFormats[itemID]=format } }
  public func sourceFormat(_ itemID: UUID) -> UInt32? { lock.withLock { sourceFormats[itemID] } }
  public static func digest(_ effects: [Effect],profile: InputProfile) throws -> String {
    let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
    return profile.rawValue+":"+SHA256.hash(data:try encoder.encode(effects)).map { String(format:"%02x",$0) }.joined()
  }
  /// Records the most recently rendered digest per item (snapshot/assertHealthy only).
  /// Blocking decisions use explicit digests, never this shared map.
  public func beginItem(_ id: UUID,digest: String) { lock.withLock { itemDigests[id]=digest } }
  func currentDigest(_ id: UUID) -> String? { lock.withLock { itemDigests[id] } }
  public func currentGeneration() -> UInt64 { lock.withLock { generation } }
  private func blocking(_ key: ItemKey) -> ItemFailure? { itemFailures[key].flatMap { $0.retrying ? nil : $0 } }
  private func currentFailure() -> String? {
    failure ?? itemDigests.compactMap { id,digest in blocking(ItemKey(itemID:id,digest:digest))?.message }.sorted().first
  }
  public func snapshot() -> Snapshot { lock.withLock { Snapshot(failure:currentFailure(),guardedPixels:guarded,dispatches:dispatched,maximumProgramBytes:maximumProgramBytes) } }
  public func failed(_ error: Error, itemID: UUID? = nil,digest: String? = nil,generation born: UInt64? = nil) {
    let message=String(describing:error).replacingOccurrences(of:"\n",with:" ").replacingOccurrences(of:"\r",with:" ")
    let line=lock.withLock { () -> String? in
      sequence &+= 1
      if let itemID,let digest=digest ?? itemDigests[itemID] {
        let key=ItemKey(itemID:itemID,digest:digest)
        // A blocked key keeps its root-cause message; the ledger still advances so an
        // export that rendered the red picture for it sees a failure after its mark.
        let root=itemFailures[key].flatMap { $0.retrying ? nil : $0.message } ?? message
        ledger[key]=FailureRecord(key:key,message:root,sequence:sequence)
        if ledger.count>1024 { ledger=ledger.filter { $0.value.sequence+512>sequence } }
        let started=born ?? generation
        if var existing=itemFailures[key] {
          if existing.retrying {
            // A frame begun before the retry was granted is not the retry's outcome.
            guard started>=existing.retryGeneration else { return nil }
            existing.strikes+=1;existing.retrying=false;existing.message=message;itemFailures[key]=existing
            return "COLOR KERNEL FAILED AGAIN (kept off for this clip's current color list until it changes): \(message)"
          }
          return nil
        }
        // N2-F1-R03: the retry already succeeded and removed the failure; a frame begun
        // before that retry must not turn the recovered grade red again. Checked before
        // any blocking state changes (the ledger above already kept it for exports).
        if let watermark=recovered[key],started<watermark { return nil }
        itemFailures[key]=ItemFailure(message:message,strikes:1,retrying:false,retryGeneration:0)
        return "COLOR KERNEL FAILED: \(message)"
      }
      failureSequence=sequence
      if failure != nil { return nil };failure=message;return "COLOR KERNEL FAILED: \(message)"
    }
    if let line { FileHandle.standardError.write(Data((line+"\n").utf8)) }
  }
  /// One permanent record, not one entry per item/frame; warm-up has no item.
  func imageKernelFailed(_ error: Error) {
    let message=String(describing:error).replacingOccurrences(of:"\n",with:" ").replacingOccurrences(of:"\r",with:" ")
    let first=lock.withLock { () -> Bool in
      guard imageCompileFailure == nil else { return false }
      sequence &+= 1;imageCompileFailure=FailureRecord(key:nil,message:message,sequence:sequence);return true
    }
    if first { FileHandle.standardError.write(Data(("KEYER/MASK KERNEL FAILED: "+message+"\n").utf8)) }
  }
  /// A completed, unfailed pass of a retry clears that key's first strike and records
  /// the retry's generation as the key's watermark (N2-F1-R03). Public for the checks only;
  /// the app reports outcomes through its GPU completion receipts.
  public func succeeded(_ key: ItemKey,generation born: UInt64) {
    lock.withLock {
      guard let existing=itemFailures[key],existing.retrying,born>=existing.retryGeneration else { return }
      itemFailures.removeValue(forKey:key)
      recovered[key]=max(recovered[key] ?? 0,existing.retryGeneration)
      // Only frames still in flight from before a recent retry need it; bounded like the ledger.
      if recovered.count>1024 { recovered=recovered.filter { $0.value &+ 64>generation } }
    }
  }
  /// Called on every composition rebuild (CompositionBuilder.build): each first-strike
  /// failure gets one retry. Second strikes and compile failures are not retried.
  public func retryTransientFailures() {
    lock.withLock {
      generation &+= 1
      for (key,value) in itemFailures where value.strikes == 1 && !value.retrying {
        itemFailures[key]?.retrying=true;itemFailures[key]?.retryGeneration=generation
      }
    }
  }
  func addGuarded(_ pixels: UInt32) { lock.withLock { guarded &+= UInt64(pixels) } }
  func programBytes(_ bytes: Int) { lock.withLock { maximumProgramBytes=max(maximumProgramBytes,bytes) } }
  func dispatchedOne() { lock.withLock { dispatched &+= 1;pending += 1 } }
  func completed() { lock.withLock { pending -= 1 } }
  /// Check-only (N2-F1-R05): a viewer-side GPU receipt that has not come back, and its
  /// eventual return. Never used by the app.
  public func holdReceiptForChecks() { lock.withLock { pending += 1 } }
  public func releaseReceiptForChecks() { completed() }
  /// Waits for outstanding GPU completion receipts without judging health.
  @discardableResult public func waitForPending(timeout: TimeInterval = 2) -> Bool {
    let deadline=Date().addingTimeInterval(timeout)
    while lock.withLock({ pending>0 }) {
      if Date()>deadline { return false }
      Thread.sleep(forTimeInterval:0.001)
    }
    return true
  }
  public func waitForChecks() throws {
    guard waitForPending() else { throw EditError.invalid("Color GPU completion receipt timed out") }
    try assertHealthy()
  }
  /// Legacy query: the item's most recently rendered digest.
  public func itemFailed(_ id: UUID) -> Bool { lock.withLock { itemDigests[id].flatMap { blocking(ItemKey(itemID:id,digest:$0)) } != nil } }
  public func itemFailed(_ id: UUID,digest: String) -> Bool { lock.withLock { blocking(ItemKey(itemID:id,digest:digest)) != nil } }
  /// True when this frame's own keys (or the global compiler) are failed.
  public func anyFailed(_ keys: [ItemKey]) -> Bool {
    guard !keys.isEmpty else { return false }
    return lock.withLock { failure != nil || keys.contains { blocking($0) != nil || ($0.usesImageKernel && imageCompileFailure != nil) } }
  }
  public func assertHealthy() throws {
    if let failure=snapshot().failure { throw EditError.invalid("COLOR KERNEL FAILED: \(failure)") }
  }
  /// Export guard: a sequence mark taken before the export's composition is built.
  public func mark() -> UInt64 { lock.withLock { sequence } }
  /// Every failure that could have put the red unavailable picture into a frame of
  /// these keys since `mark`, plus any key still blocked and the global compiler failure.
  public func failures(since mark: UInt64,keys: Set<ItemKey>) -> [FailureRecord] {
    guard !keys.isEmpty else { return [] }
    return lock.withLock {
      var result=keys.compactMap { key -> FailureRecord? in
        if let record=ledger[key],record.sequence>mark { return record }
        if let open=blocking(key) { return FailureRecord(key:key,message:open.message,sequence:0) }
        if key.usesImageKernel,let scoped=imageCompileFailure {
          return FailureRecord(key:key,message:scoped.message,sequence:scoped.sequence)
        }
        return nil
      }
      if let failure { result.append(FailureRecord(key:nil,message:failure,sequence:failureSequence)) }
      return result.sorted { $0.sequence<$1.sequence }
    }
  }
  /// Check-only fault injection: after `afterPasses` color passes for this item have
  /// begun, the next one throws inside the production processor, exercising the real
  /// failure path (fallback copy, ledger, retry). Never armed by the app.
  public func injectFailureForChecks(itemID: UUID,afterPasses: Int = 0) { lock.withLock { injected[itemID]=max(0,afterPasses) } }
  func consumeInjectedFailure(_ itemID: UUID?) -> Bool {
    guard let itemID else { return false }
    return lock.withLock {
      guard let remaining=injected[itemID] else { return false }
      if remaining == 0 { injected.removeValue(forKey:itemID);return true }
      injected[itemID]=remaining-1;return false
    }
  }
}

/// N2-F1-R05: the GPU completion receipts of ONE export's own color passes. The export
/// stamps it on the RenderResources it builds its composition with, so every color pass
/// rendered for that export registers here (as well as in the shared counters). The
/// export's final gate waits for exactly these receipts: viewer, scope or thumbnail work
/// can neither hold it up nor time it out. A failed receipt is remembered for the export.
public final class ColorReceiptGroup: @unchecked Sendable {
  public struct Failure: Sendable { public let key: ColorKernelDiagnostics.ItemKey?, message: String }
  private let lock=NSLock()
  private var pending=0, failure: Failure?
  private let completionDelay: TimeInterval
  private static let injectionLock=NSLock()
  nonisolated(unsafe) private static var injectedDelay: TimeInterval=0
  public init() { completionDelay=Self.injectionLock.withLock { let delay=Self.injectedDelay;Self.injectedDelay=0;return delay } }
  /// Check-only: the NEXT group created (the next export) reports each of its receipts
  /// `seconds` late, as a slow or stuck graphics card would. Never armed by the app.
  public static func delayNextGroupForChecks(_ seconds: TimeInterval) { injectionLock.withLock { injectedDelay=max(0,seconds) } }
  public var pendingReceipts: Int { lock.withLock { pending } }
  public var firstFailure: Failure? { lock.withLock { failure } }
  func dispatched() { lock.withLock { pending += 1 } }
  func completed() {
    if completionDelay>0 { DispatchQueue.global().asyncAfter(deadline:.now()+completionDelay) { self.lock.withLock { self.pending -= 1 } } }
    else { lock.withLock { pending -= 1 } }
  }
  func failed(_ key: ColorKernelDiagnostics.ItemKey?,_ error: Error) {
    let message=String(describing:error).replacingOccurrences(of:"\n",with:" ").replacingOccurrences(of:"\r",with:" ")
    lock.withLock { if failure == nil { failure=Failure(key:key,message:message) } }
  }
  /// Waits until every receipt dispatched so far has come back. Throws CancellationError
  /// if the export is cancelled while waiting, and a plain error when the graphics card
  /// has not answered within `timeout`; the caller must then deliver nothing.
  public func drain(timeout: TimeInterval) async throws {
    let deadline=ContinuousClock.now.advanced(by:.seconds(timeout))
    try Task.checkCancellation()
    while lock.withLock({ pending>0 }) {
      guard ContinuousClock.now<deadline else {
        throw EditError.invalid("The graphics card did not confirm this export's color correction within \(Int(timeout.rounded())) seconds, so the export was stopped and no file was delivered. Try the export again.")
      }
      try await Task.sleep(for:.milliseconds(2))
    }
  }
}

final class ColorKernelRenderState: NSObject, @unchecked Sendable {
  let itemID: UUID?, digest: String?, generation: UInt64
  /// The export this pass renders for (N2-F1-R05); nil for viewer, scope and check renders.
  let receipts: ColorReceiptGroup?
  private let lock=NSLock()
  private var error: Error?
  init(itemID: UUID? = nil,digest: String? = nil,receipts: ColorReceiptGroup? = nil) {
    self.itemID=itemID;self.digest=digest ?? itemID.flatMap { ColorKernelDiagnostics.shared.currentDigest($0) }
    self.generation=ColorKernelDiagnostics.shared.currentGeneration();self.receipts=receipts
  }
  var failed: Bool { lock.withLock { error != nil } }
  func fail(_ error: Error) {
    lock.withLock { self.error=error }
    receipts?.failed(itemID.flatMap { id in digest.map { ColorKernelDiagnostics.ItemKey(itemID:id,digest:$0) } },error)
    ColorKernelDiagnostics.shared.failed(error,itemID:itemID,digest:digest,generation:generation)
  }
  func succeeded() {
    guard !failed,let itemID,let digest else { return }
    ColorKernelDiagnostics.shared.succeeded(.init(itemID:itemID,digest:digest),generation:generation)
  }
}

enum ColorKernelCompiler {
  enum FailureScope { case global, imageKernel, local }
  private static let lock=NSLock()
  nonisolated(unsafe) private static var results: [String: Result<MTLComputePipelineState,Error>] = [:]
  static func cached(_ device: MTLDevice,name: String) throws -> MTLComputePipelineState {
    guard let result=lock.withLock({ results["\(device.registryID)|\(name)"] }) else { throw EditError.invalid("Color kernel \(name) was not prepared before rendering") }
    return try result.get()
  }
  static func prepare(_ device: MTLDevice,name: String,source: String,scope: FailureScope = .global) throws -> MTLComputePipelineState {
    let result=lock.withLock { () -> Result<MTLComputePipelineState,Error> in
      let key="\(device.registryID)|\(name)"
      if let cached=results[key] { return cached }
      let built=Result {
        // Check-only injector enters the real Metal compiler and its cached Result.
        let injected=name == "wo07_image" && KeyerKernel.compileFailureForChecks
        if injected { KeyerKernel.acted("compile_injector") }
        let source=injected ? source+"\n#error Injected_wo07_image_compile_failure_for_ebcheck\n" : source
        let options=MTLCompileOptions();options.fastMathEnabled=false
        guard let function=try device.makeLibrary(source:source,options:options).makeFunction(name:name) else { throw EditError.invalid("Missing color function \(name)") }
        return try device.makeComputePipelineState(function:function)
      }
      results[key]=built;return built
    }
    do { return try result.get() }
    catch {
      switch scope {
      case .global: ColorKernelDiagnostics.shared.failed(error)
      case .imageKernel: ColorKernelDiagnostics.shared.imageKernelFailed(error)
      case .local: break // The consuming face layer owns its render diagnostic.
      }
      throw error
    }
  }
}

/// Copy the existing unavailable picture into CI's own tile, even when a processor
/// throws. Final guard runs after spatial/color stages, so later ops cannot turn
/// that red fallback into a black/graded picture. No private queue or CPU readback.
enum ColorKernelFallback {
  /// Reuse the layer plane's one unavailable slate; region callers crop it.
  static func image(plane: CGRect) throws -> CIImage {
    try image(for:CIImage(color:CIColor(red:0,green:0,blue:0,alpha:1)).cropped(to:plane))
  }
  static func image(for image: CIImage) throws -> CIImage {
    let engine=try MetalFrameEngine.shared()
    let fallback=engine.unavailableImage(size:image.extent.size)
    let encoded=fallback.matchedFromWorkingSpace(to:engine.colorSpace) ?? fallback
    return encoded.transformed(by:CGAffineTransform(translationX:image.extent.minX,y:image.extent.minY))
  }
  static func copy(_ input: CIImageProcessorInput?,to output: CIImageProcessorOutput) throws {
    guard let input,let source=input.metalTexture,let destination=output.metalTexture,
      let command=output.metalCommandBuffer,let encoder=command.makeBlitCommandEncoder() else { throw EditError.invalid("Unavailable-frame fallback storage missing") }
    let x=Int(output.region.minX-input.region.minX),y=Int(input.region.maxY-output.region.maxY)
    guard x>=0,y>=0,x+destination.width<=source.width,y+destination.height<=source.height else {
      encoder.endEncoding();throw EditError.invalid("Unavailable-frame fallback region mismatch")
    }
    encoder.copy(from:source,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOrigin(x:x,y:y,z:0),sourceSize:MTLSize(width:destination.width,height:destination.height,depth:1),to:destination,destinationSlice:0,destinationLevel:0,destinationOrigin:MTLOrigin(x:0,y:0,z:0))
    encoder.endEncoding()
  }
}

/// One float32 processor per contiguous color run. CI owns execution and storage.
/// Operations 20/21/22 carry exact Hermite knots and the exact conversion.
public final class GradeKernel: CIImageProcessorKernel {
  public struct Op: Sendable {
    // 13 vec4s = 208 bytes, layout identical to Metal. Rows, not SIMD matrix columns.
    var values = [SIMD4<Float>](repeating: .zero, count: 13)
    var splines: [ColorMath.Spline] = []
    var byteCount: Int { 208+splines.reduce(0) { $0+$1.knots.count*16 } }
    static func basic(_ code: Float, profile: InputProfile = .vLog) -> Op {
      var o=Op(); o.values[0]=SIMD4(code,profile == .appleLog ? 1 : 0,0,0)
      if code == 1 { o.matrix(profile == .appleLog ? ColorMath.rec2020ToDWG : ColorMath.vGamutToDWG) }
      if code == 2 { o.matrix(profile == .appleLog ? ColorMath.dwgTo2020 : ColorMath.dwgToVGamut) }
      return o
    }
    mutating func matrix(_ m: ColorMath.Matrix) {
      for i in 0..<3 { values[1+i]=SIMD4(Float(m.rows[i].x),Float(m.rows[i].y),Float(m.rows[i].z),0) }
    }
    static func wheels(_ p: WheelsParams, logDomain: Bool) -> Op {
      var o=Op(); o.values[0]=SIMD4(5,logDomain ? 1 : 0,Float(p.mix/100),Float(p.exposure))
      o.matrix(ColorMath.whiteBalance(temperature:p.temperature,tint:p.tint,space:logDomain ? .dwg : .rec709))
      o.values[4]=SIMD4(Float(ColorMath.periodicDegrees(p.hue) * .pi/180),Float(p.spanStops),p.temperature == 6504 && p.tint == 0 ? 0 : 1,0)
      let zones=[p.global,p.shadows,p.midtones,p.highlights]
      for (i,z) in zones.enumerated() {
        let e=z.saturation > Double(Float.greatestFiniteMagnitude)/4 ? max(0,z.saturation.exponent) : 0
        o.values[12][i]=Float(e)
        let raw=ColorMath.zoneOffset(z),direction=ColorMath.direction(z.angle)
        for channel in 0..<3 {
          if raw[channel].isFinite && abs(raw[channel])<=Double(Float.greatestFiniteMagnitude)/4 {
            o.values[5+i][channel]=Float(raw[channel])
          } else {
            let offsetExponent=max(0,abs(z.amount).exponent)
            let scale=Double(sign:.plus,exponent:-offsetExponent,significand:1)
            o.values[9+channel][i]=Float(offsetExponent)
            o.values[5+i][channel]=Float(ColorMath.renderBrightness(z.brightness)*scale+direction[channel]*(z.amount*scale))
          }
        }
        o.values[5+i].w=Float(z.saturation*Double(sign:.plus,exponent:-e,significand:1))
      }
      return o
    }
    static func hueSat(_ raw: HueSatParams, logDomain: Bool) -> Op {
      let p=ColorMath.effective(raw) // inert curves pack as empty, exactly as the oracle evaluates them
      var o=Op();o.values[0]=SIMD4(20,logDomain ? 1 : 0,Float(p.mix/100),Float(p.chromaGate))
      o.splines=[.init(p.hueVsHue,defaultValue:0,periodic:true),.init(p.hueVsSat,defaultValue:1,periodic:true),.init(p.hueVsLuma,defaultValue:0,periodic:true),.init(p.lumaVsSat,defaultValue:1),.init(p.satVsSat,defaultValue:1)]
      return o
    }
    static func curves(_ raw: CurvesParams, logDomain: Bool) -> Op {
      let p=ColorMath.effective(raw)
      var o=Op();o.values[0]=SIMD4(21,logDomain ? 1 : 0,Float(p.mix/100),0)
      o.splines=[p.red,p.green,p.blue,p.luma].map { .init($0,defaultValue:0,linearExtension:true) };return o
    }
    public static func matchColor(_ p: MatchColorParams,logDomain: Bool) throws -> Op {
      guard [p.source.mean,p.source.sd,p.target.mean,p.target.sd].allSatisfy({ $0.count == 3 && $0.allSatisfy(\.isFinite) }) else {
        throw EditError.invalid("invalid Match Color statistics")
      }
      var o=Op();o.values[0]=SIMD4(23,logDomain ? 1 : 0,Float(p.mix/100),0)
      o.matrix(logDomain ? ColorMath.dwgTo709 : .identity)
      for i in 0..<3 { let r=ColorMath.rec709ToDWG.rows[i];o.values[4+i]=SIMD4(Float(r.x),Float(r.y),Float(r.z),0) }
      let ratios=MatchColorMath.ratios(source:p.source,target:p.target)
      for (i,a) in [p.source.mean,p.target.mean,ratios].enumerated() {
        o.values[7+i]=SIMD4(Float(a[0]),Float(a[1]),Float(a[2]),0)
      }
      o.values[10]=SIMD4(Float(p.light/100),Float(p.color/100),Float(p.color/100),0)
      // The last two existing vec4s carry low components, not another program
      // layout. Compensated arithmetic keeps near-zero, out-of-gamut channels.
      for i in 0..<3 {
        o.values[11][i]=Float(p.source.mean[i]-Double(o.values[7][i]))
        o.values[12][i]=Float(p.target.mean[i]-Double(o.values[8][i]))
        o.values[7+i].w=Float(ratios[i]-Double(o.values[9][i]))
      }
      o.values[10].w=Float(p.light/100-Double(o.values[10].x))
      o.values[11].w=Float(p.color/100-Double(o.values[10].y))
      o.values[12].w=Float(p.mix/100-Double(o.values[0].z))
      return o
    }
    static func exactConversion() -> Op { var o=Op.basic(22);o.matrix(ColorMath.dwgTo709);return o }
    public static func input(profile: InputProfile) -> Op { .basic(1,profile:profile) }
    /// Proof-only prefix of the same production wheel implementation.
    public static func wheelStage(_ p: WheelsParams, logDomain: Bool, stage: Int) -> Op {
      var o=wheels(p,logDomain:logDomain);o.values[4].w=Float(stage);return o
    }
  }

  private final class Program: NSObject {
    let bytes: Data
    let count: Int
    init(_ ops: [Op]) {
      count=ops.count
      var packed=[SIMD4<Float>](),knots=[SIMD4<Float>]()
      for var op in ops {
        for (i,spline) in op.splines.enumerated() {
          op.values[5+i]=SIMD4(Float(knots.count),Float(spline.knots.count),Float(spline.defaultValue),spline.linearExtension ? 1 : 0)
          knots += spline.knots.map { SIMD4(Float($0.x),Float($0.y),Float($0.z),0) }
        }
        packed += op.values
      }
      packed += knots
      bytes=packed.withUnsafeBytes { Data($0) }
      precondition(bytes.count<=65536,"Color program exceeds allocation limit")
      ColorKernelDiagnostics.shared.programBytes(bytes.count)
    }
  }

  // Match L1ImageKernel's immutable Foundation state handle: an opaque state
  // object must not invalidate CI's identity for the program bytes and count.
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

  private struct Region { var dx: Int32, dy: Int32, count: UInt32, pad: UInt32 = 0 }
  private struct Cached {
    var programs: [Data: MTLBuffer] = [:]
  }
  private static let lock=NSLock()
  nonisolated(unsafe) private static var devices: [UInt64: Cached] = [:]
  public override class var outputFormat: CIFormat { .RGBAf }
  public override class func formatForInput(at input: Int32) -> CIFormat { .RGBAf }
  public override class var synchronizeInputs: Bool { false }
  public override class func roi(forInput input: Int32, arguments: [String:Any]?, outputRect: CGRect) -> CGRect { outputRect }
  public static func prepare() throws {
    guard let device=MTLCreateSystemDefaultDevice() else { throw RenderError.noMetal }
    _ = try ColorKernelCompiler.prepare(device,name:"grade",source:metal)
    try FloatCubeKernel.prepare(device)
  }
  static func prepared(_ device: MTLDevice) throws -> MTLComputePipelineState {
    // A cached result only. prepare() ran before CIImage construction.
    try ColorKernelCompiler.cached(device,name:"grade")
  }
  public static func run(_ image: CIImage, ops: [Op]) throws -> CIImage {
    try run(image,ops:ops,state:ColorKernelRenderState())
  }
  static func guardLayer(_ image: CIImage,state: ColorKernelRenderState) throws -> CIImage {
    try apply(withExtent:image.extent,inputs:[image,ColorKernelFallback.image(for:image)],arguments:["state":state,"guardOnly":true])
  }
  static func run(_ image: CIImage, ops: [Op],state: ColorKernelRenderState) throws -> CIImage {
    if ops.isEmpty { return image }
    // Bounded programs, never a >64 KB per-frame allocation. Each chunk stays in
    // float32; programs are cached by their complete immutable contents.
    try prepare()
    var result=image
    var chunk=[Op](),bytes=0
    for op in ops {
      if bytes+op.byteCount>61440 {
        result=try processorImage(result,arguments:["program":Program(chunk),"state":state],fallback:true)
        chunk.removeAll(keepingCapacity:true);bytes=0
      }
      chunk.append(op);bytes+=op.byteCount
    }
    if !chunk.isEmpty { result=try processorImage(result,arguments:["program":Program(chunk),"state":state],fallback:true) }
    return result
  }
  private static func processorImage(_ image: CIImage,arguments: [String:Any],fallback: Bool) throws -> CIImage {
    // CI cannot distinguish opaque NSObject programs reliably. Include their
    // immutable contents in the argument identity, as the image kernels do.
    var identified=arguments
    if let program=identified.removeValue(forKey:"program") as? Program {
      identified["programBytes"]=program.bytes
      identified["programCount"]=program.count
    }
    if let state=identified["state"] as? ColorKernelRenderState { identified["state"]=StateHandle(state) }
    return try apply(withExtent:image.extent,inputs:[image,ColorKernelFallback.image(for:image)],arguments:identified)
  }
  public override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String:Any]?, output: CIImageProcessorOutput) throws {
    let state=(arguments?["state"] as? StateHandle)?.state ?? arguments?["state"] as? ColorKernelRenderState ?? ColorKernelRenderState()
    do {
      if state.failed || arguments?["guardOnly"] as? Bool == true {
        try ColorKernelFallback.copy(inputs?.dropFirst(state.failed ? 1 : 0).first,to:output);return
      }
      guard let input=inputs?.first,let source=input.metalTexture,
        let destination=output.metalTexture,let command=output.metalCommandBuffer,
        let programBytes=arguments?["programBytes"] as? Data,
        let programCount=arguments?["programCount"] as? Int else { throw EditError.invalid("Grade needs CI's Metal context") }
      let pipeline=try prepared(command.device)
      if ColorKernelDiagnostics.shared.consumeInjectedFailure(state.itemID) { throw EditError.invalid("Injected transient color kernel failure (check only)") }
      let key=Data(SHA256.hash(data:programBytes))
      let buffer=try lock.withLock { () throws -> MTLBuffer in
        let id=command.device.registryID
        var cache=devices[id] ?? Cached()
        if let b=cache.programs[key] { return b }
        let b=programBytes.withUnsafeBytes { command.device.makeBuffer(bytes:$0.baseAddress!,length:$0.count,options:.storageModeShared) }
        guard let b else { throw EditError.invalid("Grade program allocation failed") }
        if cache.programs.count>=64 { cache.programs.removeAll() }
        cache.programs[key]=b;devices[id]=cache;return b
      }
      guard let counter=command.device.makeBuffer(length:16,options:.storageModeShared) else { throw EditError.invalid("Grade finite counter allocation failed") }
      memset(counter.contents(),0,16)
      guard let encoder=command.makeComputeCommandEncoder() else { throw EditError.invalid("Grade encoder unavailable") }
      var region=Region(dx:Int32(output.region.minX-input.region.minX),dy:Int32(input.region.maxY-output.region.maxY),count:UInt32(programCount))
      encoder.setComputePipelineState(pipeline);encoder.setTexture(source,index:0);encoder.setTexture(destination,index:1)
      encoder.setBuffer(buffer,offset:0,index:0);encoder.setBytes(&region,length:MemoryLayout<Region>.stride,index:1);encoder.setBuffer(counter,offset:0,index:2)
      let w=pipeline.threadExecutionWidth,h=max(1,pipeline.maxTotalThreadsPerThreadgroup/w)
      encoder.dispatchThreads(MTLSize(width:destination.width,height:destination.height,depth:1),threadsPerThreadgroup:MTLSize(width:w,height:h,depth:1));encoder.endEncoding()
      ColorKernelDiagnostics.shared.dispatchedOne();state.receipts?.dispatched()
      command.addCompletedHandler { command in
        if command.status == .error { state.fail(command.error ?? EditError.invalid("Color command buffer failed")) }
        else { state.succeeded() }
        ColorKernelDiagnostics.shared.addGuarded(counter.contents().load(as:UInt32.self))
        ColorKernelDiagnostics.shared.completed();state.receipts?.completed()
        withExtendedLifetime((buffer,counter,state)) {}
      }
    } catch {
      state.fail(error)
      do { try ColorKernelFallback.copy(inputs?.dropFirst().first,to:output) }
      catch { ColorKernelDiagnostics.shared.failed(error,itemID:state.itemID,digest:state.digest);throw error }
    }
  }
  private static func matchMatrix(_ name: String,_ rows: [[Double]],low: Bool=false) -> String {
    let columns=(0..<3).map { c in "float3("+(0..<3).map { r in
      let high=Float(rows[r][c]),value=low ? Float(rows[r][c]-Double(high)) : high
      return String(value)+"f"
    }.joined(separator:",")+")" }
    return "constant float3x3 \(name)=float3x3("+columns.joined(separator:",")+");"
  }
  private static func matchScalar(_ value: Double) -> String {
    let high=Float(value),low=Float(value-Double(high))
    return "float2(\(high)f,\(low)f)"
  }
  private static func matchComposition(_ a: [[Double]],_ b: ColorMath.Matrix) -> [[Double]] {
    let matrix=ColorMath.Matrix(a.map { ColorMath.RGB($0[0],$0[1],$0[2]) })*b
    return matrix.rows.map { [$0.x,$0.y,$0.z] }
  }
  private static let metal = """
  #include <metal_stdlib>
  using namespace metal;
  \(matchMatrix("matchLMS",MatchColorMath.lms))
  \(matchMatrix("matchLMSLow",MatchColorMath.lms,low:true))
  \(matchMatrix("matchLMSInverse",MatchColorMath.lmsInverse))
  \(matchMatrix("matchLMSInverseLow",MatchColorMath.lmsInverse,low:true))
  \(matchMatrix("matchAxes",MatchColorMath.axes))
  \(matchMatrix("matchAxesLow",MatchColorMath.axes,low:true))
  \(matchMatrix("matchAxesInverse",MatchColorMath.axesInverse))
  \(matchMatrix("matchAxesInverseLow",MatchColorMath.axesInverse,low:true))
  \(matchMatrix("matchFromDWG",matchComposition(MatchColorMath.lms,ColorMath.dwgTo709)))
  \(matchMatrix("matchFromDWGLow",matchComposition(MatchColorMath.lms,ColorMath.dwgTo709),low:true))
  \(matchMatrix("matchToDWG",(ColorMath.rec709ToDWG*ColorMath.Matrix(MatchColorMath.lmsInverse.map { ColorMath.RGB($0[0],$0[1],$0[2]) })).rows.map { [$0.x,$0.y,$0.z] }))
  \(matchMatrix("matchToDWGLow",(ColorMath.rec709ToDWG*ColorMath.Matrix(MatchColorMath.lmsInverse.map { ColorMath.RGB($0[0],$0[1],$0[2]) })).rows.map { [$0.x,$0.y,$0.z] },low:true))
  constant float2 mc_ln2=\(matchScalar(log(2.0)));
  constant float2 mc_ln10=\(matchScalar(log(10.0)));
  constant float2 mc_invln10=\(matchScalar(1/log(10.0)));
  constant float2 mc_floor=\(matchScalar(1e-6));
  struct Op { float4 v[13]; };
  struct Region { int dx,dy; uint count,pad; };
  float vd(float x) { return x<0.181f ? (x-0.125f)/5.6f : pow(10.0f,(x-0.598206f)/0.241514f)-0.00873f; }
  float ve(float x) { return x<0.01f ? 5.6f*x+0.125f : 0.241514f*log10(x+0.00873f)+0.598206f; }
  float ad(float x) { float pt=47.28711236f*pow(0.06641088f,2.0f); return x>=pt ? exp2((x-0.69336945f)/0.08550479f)-0.00964052f : (x>=0 ? sqrt(x/47.28711236f)-0.05641088f : -0.05641088f); }
  float ae(float x) { return x>=0.01f ? 0.08550479f*log2(x+0.00964052f)+0.69336945f : (x>=-0.05641088f ? 47.28711236f*pow(x+0.05641088f,2.0f) : 0); }
  float di(float x) { return x>0.00262409f ? (log2(x+0.0075f)+7)*0.07329248f : x*10.44426855f; }
  float id(float x) { return x>0.02740668f ? exp2(min(log2(65504.0f+0.0075f),x/0.07329248f-7))-0.0075f : max(-65504.0f,x/10.44426855f); }
  float wdi(float x) { return x<0 ? -di(-x) : di(x); }
  float wid(float x) { return x<0 ? -id(-x) : id(x); }
  float3 finiteRGB(float3 v,thread bool& guarded) {
    for(uint c=0;c<3;c++) { if(isnan(v[c])) {v[c]=0;guarded=true;} else if(abs(v[c])>65504.0f) {v[c]=copysign(65504.0f,v[c]);guarded=true;} }
    return v;
  }
  float3 dd(float3 x) { return sign(x)*pow(abs(x),float3(2.4f)); }
  float3 de(float3 x) { return sign(x)*pow(abs(x),float3(1.0f/2.4f)); }
  float3 applyMatrix(float3 x,constant Op& o) { return float3(dot(o.v[1].xyz,x),dot(o.v[2].xyz,x),dot(o.v[3].xyz,x)); }
  float lum(float3 x) { return dot(x,float3(0.2126f,0.7152f,0.0722f)); }
  float spline(float x,float4 spec,constant float4* knots,bool periodic) {
    uint count=uint(spec.y),offset=uint(spec.x);
    if(count==0)return spec.z;
    // One knot: hue/sat curves are that constant (HS-03); Color Curves are an offset
    // through the knot with slope 1 (linear extension, N2-I1-04).
    if(count==1)return knots[offset].y+(spec.w>0 ? x-knots[offset].x : 0.0f);
    if(periodic)x=x-floor(x/360.0f)*360.0f;
    float3 first=knots[offset].xyz,last=knots[offset+count-1].xyz;
    if(x<=first.x)return first.y+(spec.w>0 ? (x-first.x)*first.z : 0);
    if(x>=last.x)return last.y+(spec.w>0 ? (x-last.x)*last.z : 0);
    uint i=0;while(i+1<count-1 && x>knots[offset+i+1].x)i++;
    float3 a=knots[offset+i].xyz,b=knots[offset+i+1].xyz;
    float h=b.x-a.x,t=(x-a.x)/h,t2=t*t,t3=t2*t;
    return (2*t3-3*t2+1)*a.y+(t3-2*t2+t)*h*a.z+(-2*t3+3*t2)*b.y+(t3-t2)*h*b.z;
  }
  float3 rgc(float3 rgb) {
    float a=max(rgb.r,max(rgb.g,rgb.b));if(a==0)return rgb;
    float3 limits=float3(1.147f,1.264f,1.312f),thresholds=float3(0.815f,0.803f,0.880f);
    for(uint i=0;i<3;i++) {
      float d=(a-rgb[i])/abs(a),t=thresholds[i],l=limits[i];
      if(d>t) { float scale=(l-t)/pow(pow((1-t)/(l-t),-1.2f)-1,1.0f/1.2f);rgb[i]=a-(t+(d-t)/pow(1+pow((d-t)/scale,1.2f),1.0f/1.2f))*abs(a); }
    }
    return rgb;
  }

  float2 mc_norm(float a,float b) { float s=a+b;return float2(s,b-(s-a)); }
  float2 mc_add(float2 a,float2 b) { float s=a.x+b.x,v=s-a.x;return mc_norm(s,(a.x-(s-v))+(b.x-v)+a.y+b.y); }
  float2 mc_sub(float2 a,float2 b) { return mc_add(a,-b); }
  float2 mc_mul(float2 a,float2 b) { float p=a.x*b.x;return mc_norm(p,fma(a.x,b.x,-p)+a.x*b.y+a.y*b.x+a.y*b.y); }
  float2 mc_div(float2 a,float2 b) { float q=a.x/b.x;float2 r=mc_sub(a,mc_mul(float2(q,0),b));return mc_add(float2(q,0),float2((r.x+r.y)/b.x,0)); }
  float2 mc_log10(float2 x) {
    int e=0;frexp(x.x,e);float2 m=float2(ldexp(x.x,-e),ldexp(x.y,-e));
    float2 z=mc_div(mc_sub(m,float2(1,0)),mc_add(m,float2(1,0))),z2=mc_mul(z,z),term=z,sum=z;
    for(int k=1;k<=17;k++) { term=mc_mul(term,z2);sum=mc_add(sum,mc_div(term,float2(2*k+1,0))); }
    return mc_mul(mc_add(mc_mul(float2(2,0),sum),mc_mul(float2(e,0),mc_ln2)),mc_invln10);
  }
  float2 mc_exp10(float2 x) {
    float2 t=mc_mul(x,mc_ln10);
    if(!isfinite(t.x))return float2(t.x,0);
    if(t.x>88)return float2(INFINITY,0);
    if(t.x < -104)return float2(0);
    int e=int(round(t.x/mc_ln2.x));
    float2 r=mc_sub(t,mc_mul(float2(e,0),mc_ln2)),term=float2(1,0),sum=term;
    for(int k=1;k<=18;k++) { term=mc_div(mc_mul(term,r),float2(k,0));sum=mc_add(sum,term); }
    return float2(ldexp(sum.x,e),ldexp(sum.y,e));
  }
  void mc_matrix(constant float3x3& high,constant float3x3& low,thread const float2* x,thread float2* result) {
    for(int row=0;row<3;row++) { float2 sum=float2(0);for(int col=0;col<3;col++)sum=mc_add(sum,mc_mul(float2(high[col][row],low[col][row]),x[col]));result[row]=sum; }
  }
  float3 mc_apply(float3 x,constant Op& o) {
    bool logDomain=o.v[0].y>0;float3 c=logDomain ? x : dd(x);
    float2 input[3],q[3],positive[3],logs[3],lab[3],next[3],exponents[3],delta[3],correction[3];
    for(int i=0;i<3;i++)input[i]=float2(c[i],0);
    if(logDomain)mc_matrix(matchFromDWG,matchFromDWGLow,input,q);else mc_matrix(matchLMS,matchLMSLow,input,q);
    float2 floorQ=mc_floor;
    for(int i=0;i<3;i++) {
      positive[i]=(q[i].x<floorQ.x || (q[i].x==floorQ.x && q[i].y<floorQ.y)) ? floorQ : q[i];
      logs[i]=mc_log10(positive[i]);
    }
    mc_matrix(matchAxes,matchAxesLow,logs,lab);
    float3 lowK=float3(o.v[7].w,o.v[8].w,o.v[9].w);
    for(int i=0;i<3;i++) {
      float2 source=float2(o.v[7][i],o.v[11][i]),target=float2(o.v[8][i],o.v[12][i]),k=float2(o.v[9][i],lowK[i]);
      float2 mapped=mc_add(target,mc_mul(k,mc_sub(lab[i],source)));
      float2 weight=float2(o.v[10][i],i==0 ? o.v[10].w : o.v[11].w);
      next[i]=mc_add(lab[i],mc_mul(weight,mc_sub(mapped,lab[i])));
    }
    mc_matrix(matchAxesInverse,matchAxesInverseLow,next,exponents);
    for(int i=0;i<3;i++)delta[i]=mc_sub(mc_exp10(exponents[i]),positive[i]);
    if(logDomain)mc_matrix(matchToDWG,matchToDWGLow,delta,correction);else mc_matrix(matchLMSInverse,matchLMSInverseLow,delta,correction);
    float3 result;
    for(int i=0;i<3;i++) { float2 value=mc_add(input[i],mc_mul(float2(o.v[0].z,o.v[12].w),correction[i]));result[i]=value.x+value.y; }
    return logDomain ? result : de(result);
  }

  kernel void grade(texture2d<float,access::read> src [[texture(0)]],texture2d<float,access::write> dst [[texture(1)]],constant Op* ops [[buffer(0)]],constant Region& r [[buffer(1)]],device atomic_uint* counter [[buffer(2)]],uint2 at [[thread_position_in_grid]]) {
    if(at.x>=dst.get_width()||at.y>=dst.get_height())return;
    int2 pos=int2(at)+int2(r.dx,r.dy);
    if(any(pos<0)||pos.x>=int(src.get_width())||pos.y>=int(src.get_height())) { dst.write(float4(0),at); return; }
    float4 pixel=src.read(uint2(pos));bool guarded=false;
    float alpha=pixel.a; if(!isfinite(alpha)){alpha=0;guarded=true;}
    float3 x=finiteRGB(alpha>0 ? pixel.rgb/alpha : float3(0),guarded);
    constant float4* knots=reinterpret_cast<constant float4*>(ops+r.count);
    for(uint i=0;i<r.count;i++) {
      constant Op& o=ops[i]; int code=int(o.v[0].x); bool apple=o.v[0].y>0;
      if(code==1) { x=apple ? float3(ad(x.r),ad(x.g),ad(x.b)) : float3(vd(x.r),vd(x.g),vd(x.b)); x=applyMatrix(x,o); }
      else if(code==2) { x=applyMatrix(x,o); x=apple ? float3(ae(x.r),ae(x.g),ae(x.b)) : float3(ve(x.r),ve(x.g),ve(x.b)); }
      else if(code==3) { x=dd(x); }
      else if(code==4) { x=de(x); }
      else if(code==6) {
        float limit=pow(65504.0f,1.0f/2.4f);
        for(uint c=0;c<3;c++) { if(abs(x[c])>limit) {x[c]=copysign(limit,x[c]);guarded=true;} }
      }
      else if(code==5) {
        bool logDomain=o.v[0].y>0; float3 original=x;
        x=finiteRGB(x*exp2(o.v[0].w),guarded);if(o.v[4].w==1)continue; if(o.v[4].z>0)x=finiteRGB(applyMatrix(x,o),guarded);if(o.v[4].w==2)continue;
        x=logDomain ? float3(wdi(x.r),wdi(x.g),wdi(x.b)) : de(x);if(o.v[4].w==3)continue;
        float t=clamp(logDomain ? 0.5f+(lum(x)-0.336043f)/(2*o.v[4].y*0.07329248f) : lum(x),0.0f,1.0f);
        float3 weights=float3((1-t)*(1-t),2*t*(1-t),t*t);
        if(all(o.v[9]==float4(0)) && all(o.v[10]==float4(0)) && all(o.v[11]==float4(0))) {
          x=finiteRGB(x+o.v[5].xyz+weights.x*o.v[6].xyz+weights.y*o.v[7].xyz+weights.z*o.v[8].xyz,guarded);
        } else {
          // Each channel carries its own exponent: a huge blue offset must not
          // erase an ordinary red brightness offset. Rebase after cancellation
          // so a later small zone contribution retains the original op order.
          float4 ws=float4(1,weights);
          for(uint c=0;c<3;c++) {
            float sum=x[c];int e=0;
            for(uint z=0;z<4;z++) if(ws[z]!=0) {
              float term=o.v[5+z][c]*ws[z];int te=int(o.v[9+c][z]);
              if(term==0)continue;
              if(sum==0) { sum=term;e=te; }
              else { int next=max(e,te);sum=ldexp(sum,e-next)+ldexp(term,te-next);e=next; }
            }
            x[c]=ldexp(sum,e);
          }
          x=finiteRGB(x,guarded);
        }
        if(o.v[4].w==4)continue;
        float zoneSat=(o.v[6].w==1 && o.v[7].w==1 && o.v[8].w==1 && o.v[12].y==0 && o.v[12].z==0 && o.v[12].w==0)
          ? 1 : dot(weights,float3(o.v[6].w,o.v[7].w,o.v[8].w));
        float sat=o.v[5].w==0 ? 0 : o.v[5].w*zoneSat; float y=lum(x);
        // Float arithmetic's equivalent residue scale is 1e-6 (about eight
        // Float ulps at unity); the Double oracle uses 1e-12. Both paths pivot
        // on this step's luma, before any large saturation multiplication.
        bool neutral=all(abs(x-y)<=float3(1e-6f*max(1.0f,abs(y))));
        if(neutral) { x=float3(y); }
        else if(all(o.v[12]==float4(0)) && isfinite(sat)) { if(sat!=1) x=finiteRGB(y+sat*(x-y),guarded); }
        else {
          // Reconstruct each nonzero chroma product only after multiplication.
          // Exact neutrals avoid 0*infinity, including zero-weight zones.
          int e=0;
          for(uint z=0;z<3;z++) if(weights[z]!=0) e=max(e,int(o.v[12][z+1]));
          float weighted=0;
          for(uint z=0;z<3;z++) if(weights[z]!=0) weighted+=weights[z]*ldexp(o.v[6+z].w,int(o.v[12][z+1])-e);
          sat=o.v[5].w==0 ? 0 : o.v[5].w*weighted;
          float3 delta=x-y,result;
          for(uint c=0;c<3;c++) result[c]=delta[c]==0 ? x[c] : y+ldexp(sat*delta[c],int(o.v[12].x)+e);
          x=finiteRGB(result,guarded);
        }
        if(o.v[4].w==5)continue;
        if(o.v[4].x!=0) {
          y=lum(x); float cb=(x.b-y)/1.8556f,cr=(x.r-y)/1.5748f,c=cos(o.v[4].x),s=sin(o.v[4].x);
          float b=y+1.8556f*(cb*c-cr*s),red=y+1.5748f*(cb*s+cr*c); x=float3(red,(y-0.2126f*red-0.0722f*b)/0.7152f,b);
        }
        x=finiteRGB(x,guarded);if(o.v[4].w==6)continue;
        if(logDomain && any(abs(x)>(log2(65504.0f+0.0075f)+7)*0.07329248f))guarded=true;
        x=finiteRGB(logDomain ? float3(wid(x.r),wid(x.g),wid(x.b)) : dd(x),guarded);if(o.v[4].w==7)continue;
        x=o.v[0].z>=1 ? x : (1-o.v[0].z)*original+o.v[0].z*x;
      }
      else if(code==20 || code==21) {
        bool logDomain=o.v[0].y>0;
        float displayLimit=pow(65504.0f,1.0f/2.4f);
        if(!logDomain)for(uint c=0;c<3;c++)if(abs(x[c])>displayLimit){x[c]=copysign(displayLimit,x[c]);guarded=true;}
        float3 original=x;
        if(code==20 && x.r==x.g && x.g==x.b)continue;
        // Display curves read D directly, preserving exact grey at full Mix.
        // Only a partial Mix enters BT.1886-linear; log entries enter signed DI.
        if(logDomain)x=float3(wdi(x.r),wdi(x.g),wdi(x.b));
        if(code==20) {
          float y=lum(x),cb=(x.b-y)/1.8556f,cr=(x.r-y)/1.5748f,c=length(float2(cb,cr));
          float hue=c>0 ? atan2(cr,cb)*180.0f/M_PI_F : 0.0f;if(hue<0)hue+=360;
          float t=o.v[0].w==0 ? (c>0 ? 1.0f : 0.0f) : clamp(c/o.v[0].w,0.0f,1.0f),gate=t*t*(3-2*t);
          float angle=(hue+gate*spline(hue,o.v[5],knots,true))*M_PI_F/180.0f;
          float magnitude=c*(1+gate*(spline(hue,o.v[6],knots,true)-1))*spline(y,o.v[8],knots,false)*spline(c/0.5f,o.v[9],knots,false);
          float yy=y+gate*spline(hue,o.v[7],knots,true);
          if(c!=0 || yy!=y) { float red=yy+1.5748f*magnitude*sin(angle),b=yy+1.8556f*magnitude*cos(angle);x=float3(red,(yy-0.2126f*red-0.0722f*b)/0.7152f,b); }
        } else {
          for(uint c=0;c<3;c++)if(o.v[5+c].y>0)x[c]=spline(x[c],o.v[5+c],knots,false);
          float y=lum(x);if(o.v[8].y>0)x+=spline(y,o.v[8],knots,false)-y;
        }
        x=finiteRGB(x,guarded);
        if(logDomain && any(abs(x)>(log2(65504.0f+0.0075f)+7)*0.07329248f))guarded=true;
        if(logDomain) {
          x=finiteRGB(float3(wid(x.r),wid(x.g),wid(x.b)),guarded);
          x=o.v[0].z>=1 ? x : (1-o.v[0].z)*original+o.v[0].z*x;
        } else {
          for(uint c=0;c<3;c++)if(abs(x[c])>displayLimit){x[c]=copysign(displayLimit,x[c]);guarded=true;}
          if(o.v[0].z<1) {
          float3 outLinear=finiteRGB(dd(x),guarded),inLinear=finiteRGB(dd(original),guarded);
          x=de(finiteRGB((1-o.v[0].z)*inLinear+o.v[0].z*outLinear,guarded));
          }
        }
      }
      else if(code==23) { x=mc_apply(x,o); }
      else if(code==22) {
        x=finiteRGB(rgc(applyMatrix(x,o)),guarded);
        float n=max(0.0f,max(x.r,max(x.g,x.b))),v=pow(n,1.22596374f),f=0.9109035f*v/(v+0.9907413f);
        x=n>0 ? pow(max(x*(f/n),float3(0)),float3(1.0f/2.4f)) : float3(0);
      }
      x=finiteRGB(x,guarded);
    }
    if(guarded)atomic_fetch_add_explicit(counter,1u,memory_order_relaxed);
    dst.write(float4(x*alpha,alpha),at);
  }
  """
}

/// Separate float32 cube pass, avoiding Core Image's half working format inside
/// an island. Table buffers belong to the cube snapshot, not a per-frame cache.
final class FloatCubeKernel: CIImageProcessorKernel {
  private final class Cube: NSObject { let value: CubeLUT;let mix: Double;init(_ value: CubeLUT,mix: Double) { self.value=value;self.mix=mix } }
  private struct P { var lo: SIMD4<Float>, hi: SIMD4<Float>, region: SIMD4<Int32>, size: UInt32, oneD: UInt32, pad0: UInt32=0, pad1: UInt32=0 }
  override class var outputFormat: CIFormat { .RGBAf }
  override class func formatForInput(at input: Int32) -> CIFormat { .RGBAf }
  override class var synchronizeInputs: Bool { false }
  override class func roi(forInput input: Int32,arguments: [String:Any]?,outputRect: CGRect) -> CGRect { outputRect }
  static func prepare(_ device: MTLDevice) throws {
    _ = try ColorKernelCompiler.prepare(device,name:"cube",source:metal)
  }
  static func image(_ image: CIImage,cube: CubeLUT,mix: Double,state: ColorKernelRenderState = ColorKernelRenderState()) throws -> CIImage {
    guard let device=MTLCreateSystemDefaultDevice() else { throw RenderError.noMetal }
    try prepare(device)
    return try apply(withExtent:image.extent,inputs:[image,ColorKernelFallback.image(for:image)],arguments:["cube":Cube(cube,mix:mix),"state":state])
  }
  override class func process(with inputs: [CIImageProcessorInput]?,arguments: [String:Any]?,output: CIImageProcessorOutput) throws {
    let state=arguments?["state"] as? ColorKernelRenderState ?? ColorKernelRenderState()
    do {
    if state.failed { try ColorKernelFallback.copy(inputs?.dropFirst().first,to:output);return }
    guard let input=inputs?.first,let src=input.metalTexture,let dst=output.metalTexture,let command=output.metalCommandBuffer,let wrapper=arguments?["cube"] as? Cube else { throw EditError.invalid("Float cube needs CI's Metal context") }
    let cube=wrapper.value
    let pipeline=try ColorKernelCompiler.cached(command.device,name:"cube")
    let table=try cube.floatTable(device:command.device)
    guard let counter=command.device.makeBuffer(length:16,options:.storageModeShared) else { throw EditError.invalid("LUT diagnostics allocation failed") }
    memset(counter.contents(),0,16)
    guard let encoder=command.makeComputeCommandEncoder() else { throw EditError.invalid("Float cube encoder unavailable") }
    var p=P(lo:SIMD4(Float(cube.minimum.x),Float(cube.minimum.y),Float(cube.minimum.z),Float(wrapper.mix/100)),hi:SIMD4(Float(cube.maximum.x),Float(cube.maximum.y),Float(cube.maximum.z),0),region:SIMD4(Int32(output.region.minX-input.region.minX),Int32(input.region.maxY-output.region.maxY),0,0),size:UInt32(cube.size),oneD:cube.is1D ? 1 : 0)
    encoder.setComputePipelineState(pipeline);encoder.setTexture(src,index:0);encoder.setTexture(dst,index:1)
    encoder.setBuffer(table,offset:0,index:0);encoder.setBytes(&p,length:MemoryLayout<P>.stride,index:1);encoder.setBuffer(counter,offset:0,index:2)
    let w=pipeline.threadExecutionWidth,h=max(1,pipeline.maxTotalThreadsPerThreadgroup/w)
    encoder.dispatchThreads(MTLSize(width:dst.width,height:dst.height,depth:1),threadsPerThreadgroup:MTLSize(width:w,height:h,depth:1));encoder.endEncoding()
    ColorKernelDiagnostics.shared.dispatchedOne();state.receipts?.dispatched()
    command.addCompletedHandler { command in
      if command.status == .error { state.fail(command.error ?? EditError.invalid("Cube command buffer failed")) }
      else { state.succeeded() }
      cube.recordClampedPixels(counter.contents().load(as:UInt32.self))
      ColorKernelDiagnostics.shared.addGuarded(counter.contents().advanced(by:4).load(as:UInt32.self))
      ColorKernelDiagnostics.shared.completed();state.receipts?.completed()
      withExtendedLifetime((cube,table,counter,state)) {}
    }
    } catch { state.fail(error);try ColorKernelFallback.copy(inputs?.dropFirst().first,to:output) }
  }
  private static let metal = """
  #include <metal_stdlib>
  using namespace metal;
  struct P { float4 lo,hi; int4 region; uint size,oneD,pad0,pad1; };
  float3 readCube(device const float4* table,int3 v,uint n) { return table[(v.z*n+v.y)*n+v.x].xyz; }
  kernel void cube(texture2d<float,access::read> src [[texture(0)]],texture2d<float,access::write> dst [[texture(1)]],device const float4* table [[buffer(0)]],constant P& p [[buffer(1)]],device atomic_uint* counter [[buffer(2)]],uint2 at [[thread_position_in_grid]]) {
    if(at.x>=dst.get_width()||at.y>=dst.get_height())return;
    int2 pos=int2(at)+p.region.xy;
    if(any(pos<0)||pos.x>=int(src.get_width())||pos.y>=int(src.get_height())) { dst.write(float4(0),at);return; }
    float4 pixel=src.read(uint2(pos));bool guarded=false;
    if(!isfinite(pixel.a)){pixel.a=0;guarded=true;}
    float3 rgb=pixel.a>0 ? pixel.rgb/pixel.a : float3(0);
    for(uint c=0;c<3;c++){if(isnan(rgb[c])){rgb[c]=0;guarded=true;}else if(abs(rgb[c])>65504.0f){rgb[c]=copysign(65504.0f,rgb[c]);guarded=true;}}
    if(pixel.a>0 && (any(rgb<p.lo.xyz)||any(rgb>p.hi.xyz)))atomic_fetch_add_explicit(counter,1u,memory_order_relaxed);
    float3 v=clamp((rgb-p.lo.xyz)/(p.hi.xyz-p.lo.xyz),0.0f,1.0f)*float(p.size-1);
    int3 i=min(int3(floor(v)),int3(p.size-2));float3 f=v-float3(i),out;
    if(p.oneD) { out=float3(mix(table[i.x].x,table[i.x+1].x,f.x),mix(table[i.y].y,table[i.y+1].y,f.y),mix(table[i.z].z,table[i.z+1].z,f.z)); }
    else {
      int a,b,c;
      if(f.x>=f.y) { if(f.y>=f.z){a=0;b=1;c=2;} else if(f.x>=f.z){a=0;b=2;c=1;} else {a=2;b=0;c=1;} }
      else { if(f.x>=f.z){a=1;b=0;c=2;} else if(f.y>=f.z){a=1;b=2;c=0;} else {a=2;b=1;c=0;} }
      int3 o1=int3(0);o1[a]=1;int3 o2=o1;o2[b]=1;
      float3 v0=readCube(table,i,p.size),v1=readCube(table,i+o1,p.size),v2=readCube(table,i+o2,p.size),v3=readCube(table,i+int3(1),p.size);
      out=v0+(v1-v0)*f[a]+(v2-v1)*f[b]+(v3-v2)*f[c];
    }
    out=p.lo.w>=1 ? out : (1-p.lo.w)*rgb+p.lo.w*out;
    for(uint c=0;c<3;c++) { if(isnan(out[c])) {out[c]=0;guarded=true;} else if(abs(out[c])>65504.0f) {out[c]=copysign(65504.0f,out[c]);guarded=true;} }
    if(guarded)atomic_fetch_add_explicit(counter+1,1u,memory_order_relaxed);
    dst.write(float4(out*pixel.a,pixel.a),at);
  }
  """
}
