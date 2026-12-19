import CoreGraphics
import AppKit
import QuartzCore
import CoreVideo
import EditBetterCore
import Darwin

struct KeptIdentity: Equatable {
  let generation: UInt64, kind: ViewerRenderContext.Kind, time: Time
  let sequencePath: [UUID], package: URL?, digests: Set<String>, project: Project
  init(_ context: ViewerRenderContext) {
    generation=context.generation; kind=context.kind; time=context.time
    sequencePath=context.sequencePath; package=context.package
    digests=Set(context.resources.cubes.keys)
    // Kept sources are always decoded originals. Proxy availability/status is
    // irrelevant; colour input/profile, paths and every edit remain in the key.
    var original=context.project
    for i in original.assets.indices {
      original.assets[i].proxy=nil;original.assets[i].proxyFailure=nil;original.assets[i].proxyCancelled=nil;original.assets[i].proxyRequestedSize=nil
    }
    project=original
  }
}
@MainActor final class ViewerSettle {
  private var task: Task<Void,Never>?
  private var token: UInt64 = 0
  private var kept: (identity: KeptIdentity, recompositor: PreviewRecompositor)?
  // scheduleViewerSettle always offers recomposite with its current backing size
  // before a keep request, even when there are no sources yet.
  private var viewerOutputSize: CGSize?
  private var landing: (generations: PreviewGenerations, time: Double, actual: Bool)?
  private var rejectedFrame: (frame: SettledFrame, display: (SettledFrame) -> Void)?
  private var landingTimer: Task<Void,Never>?
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  static var proofDelayMS:UInt64=0
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  static var proofRequestCount:UInt64=0
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  static var proofRecompositeCount:UInt64=0
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  static var proofRecompositeDelayMS:UInt64=0
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  static var proofHeldRequestGenerations: PreviewGenerations?
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  static var proofHeldRecompositeGenerations: PreviewGenerations?
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  static var proofAntiFreezeMS:Double=50
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  static var proofLastRecompositeMS:Double=0
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  static var proofRecompositeRenderMS=[Double]()
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  static weak var proofInstance: ViewerSettle?
  var hasKept: Bool { kept != nil }
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofKeptIdentity: KeptIdentity? { kept?.identity }
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofRecompositor: PreviewRecompositor? { kept?.recompositor }
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofPending = false
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofRejectedCount: UInt64 = 0
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofRejected: (() -> Void)?
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofLanding: ((SettledFrame) -> Void)?
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  init() { Self.proofInstance = self }
  func noteBaseline(_ g: PreviewGenerations, at time: Double = ProcessInfo.processInfo.systemUptime) {
    if landing == nil { landing=(g,time,false) }
  }
  func noteLanded(_ g: PreviewGenerations) {
    clearRejectedFrame(); landing=(g,ProcessInfo.processInfo.systemUptime,true)
  }
  func landingAllows(_ g: PreviewGenerations, now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
    guard let landing, (now-landing.time)*1000 >= Self.proofAntiFreezeMS else { return false }
    // R3-01: the first coherent snapshot can equal its own request baseline.
    return landing.actual ? g.isNewer(than:landing.generations)
      : g.motion >= landing.generations.motion && g.color >= landing.generations.color && g.kit >= landing.generations.kit
  }
  private func clearRejectedFrame() {
    rejectedFrame=nil; landingTimer?.cancel(); landingTimer=nil
  }
  func keepRejected(_ frame: SettledFrame, display: @escaping (SettledFrame) -> Void) {
    guard let g=frame.previewGenerations, let landing else { return }
    if let old=rejectedFrame?.frame.previewGenerations, !g.isNewer(than:old) { return }
    rejectedFrame=(frame,display)
    guard landingTimer == nil else { return }
    let waitMS=max(0,landing.time*1000+Self.proofAntiFreezeMS-ProcessInfo.processInfo.systemUptime*1000)
    landingTimer=Task { [weak self] in
      do { try await Task.sleep(for:.milliseconds(Int64(ceil(waitMS)))) } catch { return }
      guard let self, !Task.isCancelled else { return }
      let ready=self.rejectedFrame
      self.rejectedFrame=nil; self.landingTimer=nil
      if let ready { ready.display(ready.frame) }
    }
  }
  func resetLanding() { clearRejectedFrame(); landing=nil }
  func dropKept() { clearRejectedFrame(); kept=nil }
  func request(_ context: ViewerRenderContext, keepSources: Bool = false,
    completion: @escaping (Result<SettledFrame, Error>) -> Void) {
    cancel()
    let requestToken=token, delay=Self.proofDelayMS, began=ProcessInfo.processInfo.systemUptime
    let size=viewerOutputSize ?? CGSize(width:context.project.settings.width,height:context.project.settings.height)
    if keepSources { noteBaseline(PreviewFrameSnapshot.capture().generations) }
    Self.proofRequestCount &+= 1; proofPending=true
    task=Task { [weak self] in
      // A detached owner builds, uses AND releases the generator away from main.
      let worker=Task.detached(priority:.userInitiated) { () throws -> ComposedViewerFrame in
        if !keepSources, delay > 0 { try await Task.sleep(for:.milliseconds(Int64(delay))) }
        try Task.checkCancellation()
        let package=try await CompositionBuilder().build(context.project,viewerSize:keepSources ? size : nil,sequencePath:context.sequencePath,media:.original,resources:context.resources,previewPolicy:.allowLivePreview)
        try Task.checkCancellation()
        let renderer=try HeadlessFrameRenderer(package,keepSources:keepSources)
        let frame=try await renderer.presentationFrame(at:context.time)
        // Hold completed pixels, rather than moving the snapshot after the hold.
        if keepSources, delay > 0 {
          await MainActor.run { Self.proofHeldRequestGenerations=frame.previewGenerations }
          try await Task.sleep(for:.milliseconds(Int64(delay)))
        }
        try Task.checkCancellation()
        return frame
      }
      do {
        let frame=try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        guard let self,self.token == requestToken,!Task.isCancelled else { return }
        if keepSources, let sources=frame.kept {
          if self.landing?.actual == false, let g=frame.previewGenerations { self.landing=(g,began,false) }
          self.kept = try? (KeptIdentity(context), PreviewRecompositor(sources,outputSize:size))
        }
        self.proofPending=false
        completion(.success(SettledFrame(context:context,image:frame.image,floatBuffer:frame.buffer,
          previewGenerations:keepSources ? frame.previewGenerations : nil,
          compositorGenerations:PFK4Trace.enabled ? frame.previewGenerations : nil,faceStatus:frame.faceStatus)))
      } catch {
        guard let self,self.token == requestToken,!Task.isCancelled else { return }
        self.proofPending=false; completion(.failure(error))
      }
    }
  }
  func recomposite(_ context: ViewerRenderContext, outputSize: CGSize,
    completion: @escaping (Result<SettledFrame, Error>) -> Void) -> Bool {
    viewerOutputSize=outputSize
    guard let kept, kept.identity == KeptIdentity(context), kept.recompositor.outputSize == outputSize else {
      dropKept(); return false
    }
    cancel()
    let requestToken=token, delay=Self.proofRecompositeDelayMS, renderer=kept.recompositor
    // SELFTEST HOOK: ViewerFeelSelfTest
    let recordRenders=ProcessInfo.processInfo.environment["EDITBETTER_VIEWER_FEEL_SELFTEST"] == "1"
    Self.proofRecompositeCount &+= 1; proofPending=true
    task=Task { [weak self] in
      let worker=Task.detached(priority:.userInitiated) { () throws -> (ComposedViewerFrame,Double) in
        try Task.checkCancellation()
        let began=ProcessInfo.processInfo.systemUptime
        let frame=try renderer.render()
        let renderedMS=(ProcessInfo.processInfo.systemUptime-began)*1000
        if recordRenders {
          await MainActor.run { Self.proofRecompositeRenderMS.append(renderedMS) }
        }
        if delay > 0 {
          await MainActor.run { Self.proofHeldRecompositeGenerations=frame.previewGenerations }
          try await Task.sleep(for:.milliseconds(Int64(delay)))
        }
        try Task.checkCancellation()
        return (frame,renderedMS)
      }
      do {
        let (frame,renderedMS)=try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        guard let self,self.token == requestToken,!Task.isCancelled else { return }
        Self.proofLastRecompositeMS=renderedMS
        self.proofPending=false
        completion(.success(SettledFrame(context:context,image:frame.image,floatBuffer:frame.buffer,
          previewGenerations:frame.previewGenerations,
          compositorGenerations:PFK4Trace.enabled ? frame.previewGenerations : nil,faceStatus:frame.faceStatus)))
      } catch {
        guard let self,self.token == requestToken,!Task.isCancelled else { return }
        self.proofPending=false; completion(.failure(error))
      }
    }
    return true
  }
  func cancel() { token &+= 1; task?.cancel(); task=nil; proofPending=false }
}
struct SettledFrame {
  let context: ViewerRenderContext
  let image: CGImage
  let floatBuffer: CVPixelBuffer
  var previewGenerations: PreviewGenerations? = nil
  /// Night A I-3 (PF-K4 trace, check-only): the compositor's OWN preview-generation capture for these pixels, kept
  /// even where `previewGenerations` is withheld (non-live settle, proxy). Set only while EDITBETTER_PFK4_TRACE=1
  /// (else nil); read only by PFK4Trace; never drives the viewer.
  var compositorGenerations: PreviewGenerations? = nil
  var faceStatus: FaceFrameStatus? = nil
}

/// App-only proof door extends H4 without changing its frozen signatures. The
/// adapter calls existing public/internal Workspace actions; Workspace.swift
/// and its receipt/settle implementation remain owned by lane 3.
// SELFTEST HOOK: ViewerSelfTest, ViewerFeelSelfTest
@MainActor protocol ViewerProofHost: CommandHost, CommandViewerContextProviding {
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofViewer:ViewerView { get }
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofScope:ScopeFrame? { get }
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofGeneration:UInt64 { get }
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofKind:ViewerRenderContext.Kind { get }
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofTime:Time { get }
  func proofParkTimeline(_ time:Time)
  func proofParkSource(_ time:Time)
  func proofOpenSource(_ asset:UUID)
  func proofShowTimeline()
  func proofReload() async throws
}
// SELFTEST HOOK: ViewerSelfTest, ViewerFeelSelfTest
extension Workspace: ViewerProofHost {
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofViewer:ViewerView { root.viewer }
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofScope:ScopeFrame? { root.scopes.scopeFrame }
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofGeneration:UInt64 { viewerContextGeneration }
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofKind:ViewerRenderContext.Kind {
    activeSource.map { .source(assetID:$0,range:sourceRanges[$0]) } ?? .timeline
  }
  // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
  var proofTime:Time { activeSource == nil ? commandPlayhead : currentSession.requestedPosition }
  func proofParkTimeline(_ time:Time) {
    currentSession.pause(); showTimeline(rebuildNow:false)
    beginRulerGesture(); commandSeek(time); endRulerGesture()
  }
  func proofParkSource(_ time:Time) { currentSession.pause(); currentSession.navigate(time) }
  func proofOpenSource(_ asset:UUID) { openSource(asset) }
  func proofShowTimeline() { showTimeline() }
  func proofReload() async throws {
    if let package=commandPackage { await openProject(package) }
    else { try configure(commandProject,package:nil) }
  }
}
