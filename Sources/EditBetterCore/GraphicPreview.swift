import CoreGraphics
import Foundation

/// Optional app capability. The frozen StepThreeHost and the bound movie job remain the edit door.
@MainActor public protocol GraphicPreviewHost: AnyObject {
  func offerGraphicPreview(plan: MotionGraphics.RenderPlan, job: JobID, binding: JobBinding)
  func graphicPreviewPlan(asset: UUID) -> MotionGraphics.RenderPlan?
  func finishGraphicPreview(job: JobID)
  func acceptGraphicChange(asset: UUID, plan: MotionGraphics.RenderPlan, title: String) throws
  /// Read the composition's authored length with the same page and values used for preview.
  func graphicPlacementDuration(plan: MotionGraphics.RenderPlan) async throws -> Double
  /// A read owns its capture lifetime and never changes the viewer's preview store or playhead.
  /// A rendered movie may finish without changing the inspected edit. Timeline/knob edits still invalidate a look.
  func graphicInspectionCurrent(project: Project, binding: DocumentBinding?, asset: UUID, values: [String: VariableValue]) -> Bool
  func captureGraphic(project: Project, item: UUID, plan: MotionGraphics.RenderPlan, times: [Time], maxEdge: Int) async throws -> [GraphicInspectionFrame]
}

public struct GraphicInspectionFrame: @unchecked Sendable {
  public let time: Time, image: CGImage, graphic: CGImage
  public init(time: Time, image: CGImage, graphic: CGImage) { self.time=time; self.image=image; self.graphic=graphic }
}

extension GraphicPreviewHost {
  public func graphicInspectionCurrent(project: Project, binding: DocumentBinding?, asset: UUID, values: [String: VariableValue]) -> Bool {
    binding == (self as? MasterPlanHost)?.masterDocument
  }
  public func acceptGraphicChange(asset: UUID, plan: MotionGraphics.RenderPlan, title: String) throws {}
  public func graphicPreviewPlan(asset: UUID) -> MotionGraphics.RenderPlan? { nil }
  public func captureGraphic(project: Project, item: UUID, plan: MotionGraphics.RenderPlan, times: [Time], maxEdge: Int) async throws -> [GraphicInspectionFrame] {
    throw ColorCommandError("not_available", "Graphic inspection needs the app's preview capture")
  }
}

/// Provisional pixels only. No WebKit, asset mutation, history or export input lives here.
public final class GraphicPreviewStore: @unchecked Sendable {
  public static let shared = GraphicPreviewStore()
  public struct Frame: @unchecked Sendable {
    public let job: JobID, asset: Asset, timelineTime: Time, mediaFrame: Int64, fps: Int, image: CGImage
    public init(job: JobID, asset: Asset, timelineTime: Time, mediaFrame: Int64, fps: Int, image: CGImage) {
      self.job=job; self.asset=asset; self.timelineTime=timelineTime; self.mediaFrame=mediaFrame; self.fps=fps; self.image=image
    }
  }
  public struct Snapshot: Sendable {
    public let generation: UInt64
    public let frames: [UUID: Frame]
    public let drafts: [UUID: [Int64: Frame]]
    public func draftImage(asset: Asset, itemID: UUID, mediaTime: Time) -> CGImage? {
      guard let samples=drafts[itemID], let sample=samples.values.first, sample.fps > 0,
        let frame=samples[Int64((mediaTime.cmTime.seconds * Double(sample.fps) + 1e-7).rounded(.down))],
        frame.asset.id == asset.id, frame.asset.identity == asset.identity, frame.asset.path == asset.path,
        frame.asset.generated == asset.generated, asset.generated != nil else { return nil }
      return frame.image
    }
    public func image(asset: Asset, itemID: UUID, at time: Time, mediaTime: Time) -> CGImage? {
      guard let frame=frames[itemID], frame.asset.generated == asset.generated,
        frame.asset.identity == asset.identity, frame.asset.path == asset.path, frame.timelineTime == time,
        asset.generated != nil, frame.fps > 0,
        frame.mediaFrame == Int64((mediaTime.cmTime.seconds * Double(frame.fps) + 1e-7).rounded(.down)) else { return nil }
      return frame.image
    }
  }
  private let lock=NSLock()
  private var owner: UUID?, counter: UInt64=0, frames: [UUID: Frame]=[:]
  private var drafts: [UUID: [Int64: Frame]]=[:]
  public init() {}
  public var generation: UInt64 { lock.withLock { counter } }
  public func snapshot() -> Snapshot {
    if self === Self.shared, let bound=PreviewFrameSnapshot.current { return bound.graphic }
    return lock.withLock { Snapshot(generation:counter,frames:frames,drafts:drafts) }
  }
  public func replace(owner: UUID, frames: [UUID: Frame], drafts: [UUID: [Int64: Frame]] = [:]) {
    lock.withLock { self.owner=owner; self.frames=frames; self.drafts=drafts; counter &+= 1 }
  }
  /// Draft arrivals do not invalidate a full-size paused recomposition already in flight.
  public func replaceDrafts(owner: UUID, drafts: [UUID: [Int64: Frame]]) {
    lock.withLock { guard self.owner == owner else { return }; self.drafts=drafts }
  }
  public func clear(owner: UUID) {
    lock.withLock { guard self.owner == owner else { return }; frames.removeAll(); drafts.removeAll(); self.owner=nil; counter &+= 1 }
  }
}


extension MotionGraphicActions {
  /// Inspector values use the same pending-plan validation as set (including document and expected source).
  @MainActor public static func editingValues(for asset:Asset,host:StepThreeHost) -> [String:VariableValue] {
    let asset=host.s3Project.assets.first(where:{$0.id == asset.id}) ?? asset
    if let provisional=(host as? any GraphicPreviewHost)?.graphicPreviewPlan(asset:asset.id) { return provisional.values }
    if let generated=asset.generated, generated.pendingPlan != nil { return generated.values }
    return pendingPlan(asset,host:host)?.plan.values ?? asset.generated?.values ?? [:]
  }
}

extension MotionGraphicActions {
  /// Shared validated input for provisional colour and the existing committed set path.
  @MainActor public static func changePlan(item: UUID, explicit: [String: Any], host: StepThreeHost) throws -> (Asset, MotionGraphics.RenderPlan) {
    let (_, asset) = try generatedClip(item, project: host.s3Project)
    let g = asset.generated!
    let lib = try library(host)
    let base: (source: URL, seconds: Double?)
    if let provisional=(host as? any GraphicPreviewHost)?.graphicPreviewPlan(asset:asset.id) { base=(provisional.source,provisional.seconds) }
    else if let accepted = g.pendingPlan { base = (lib.appendingPathComponent(accepted.relativeFolder()).appendingPathComponent("src"), accepted.seconds) }
    else if let pending = pendingPlan(asset, host: host) { base = (pending.job.appendingPathComponent("src"), pending.plan.seconds) }
    else { base = (lib.appendingPathComponent(g.folder).appendingPathComponent("src"), secondsOverride(g, library: lib)) }
    var plan = try MotionGraphics.plan(source: base.source, project: host.s3Project, explicit: explicit, seconds: base.seconds, purpose: g.purpose, keepValues: editingValues(for: asset, host: host))
    if explicit.keys.contains("text") { try ListicleSet.refuseTooLongText(plan) }   // F47: Add a List's fit rule, before any render
    plan.sourceDigest = MotionGraphics.sha256(Data((plan.sourceDigest + "\u{0}" + displayName(asset)).utf8))
    return (asset, plan)
  }
}

// A private read can bind its captured pixels while reusing the viewer's existing recompositor.
// No replacement is published to the workspace or to any other rendering thread.
extension PreviewFrameSnapshot {
  public func replacingGraphic(_ frame: GraphicPreviewStore.Frame, item: UUID) -> Self {
    let store=GraphicPreviewStore()
    var frames=graphic.frames; frames[item]=frame
    store.replace(owner:UUID(),frames:frames)
    return Self(motion:motion,color:color,kit:kit,graphic:store.snapshot())
  }
}
