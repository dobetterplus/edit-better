import Foundation
import CoreGraphics

public struct FacePick: Equatable, Sendable {
  /// Timeline time; the planner maps it to content time separately for each item.
  public var time: Time?
  public var point: CGPoint
  public init(time: Time?=nil,point: CGPoint) { self.time=time;self.point=point }
}
public struct FaceMaskSettings: Equatable, Sendable {
  public var shrinkExpand,erode,blur: Double
  public var colorTest,invert: Bool
  public var combine: MaskCombine
  public init(shrinkExpand: Double=0,erode: Double=0,blur: Double=0,colorTest: Bool=true,invert: Bool=false,combine: MaskCombine = .add) {
    self.shrinkExpand=shrinkExpand;self.erode=erode;self.blur=blur;self.colorTest=colorTest;self.invert=invert;self.combine=combine
  }
}
public struct ColorPlanIntent: Equatable, Sendable {
  public enum Kind: Equatable, Sendable {
    case addFaceMask(FaceRegionKind,FaceMaskSettings,FacePick?)
    case whitenTeeth(FacePick?), brightenEyes(FacePick?), smoothSkin(FacePick?)
    case addBlemish(CGPoint,Double), correctBlemish(UUID,CGPoint)
    case pickFace(CGPoint), continueFace(CGPoint)
    case matchColor(MatchReference,MatchRegion), rematch, balance(Bool), skinToLine
    case pickWhite(CGPoint), pickHue(String,CGPoint), pickColorMask(CGPoint)
  }
  public var kind: Kind
  public var items: Set<UUID>
  public var effectID,maskID: UUID?
  public var requestedTime: Time?
  public var undoName: String?
  public var sourceTarget: FaceTarget?
  public init(kind: Kind,items: Set<UUID>,effectID: UUID?=nil,maskID: UUID?=nil,requestedTime: Time?=nil,undoName: String?=nil,sourceTarget: FaceTarget?=nil) {
    self.kind=kind;self.items=items;self.effectID=effectID;self.maskID=maskID;self.requestedTime=requestedTime;self.undoName=undoName;self.sourceTarget=sourceTarget
  }
}
public struct ColorPlanItemBinding: Equatable, Sendable {
  public var itemID: UUID
  public var media: FaceMediaKey?
  public var profile: InputProfile
  public var profileOverride: InputProfile?
  public var contentTime,timelineTime: Time
  public var item: TimelineItem
}
public struct ColorPlanRequest: Equatable, Sendable {
  public var intent: ColorPlanIntent
  public var document: DocumentBinding
  public var items: [ColorPlanItemBinding]
  public var snapshot: Project
  public var messages: [String]
  public init(intent: ColorPlanIntent,document: DocumentBinding,items: [ColorPlanItemBinding],snapshot: Project,messages: [String]=[]) { self.intent=intent;self.document=document;self.items=items;self.snapshot=snapshot;self.messages=messages }
}
public enum ColorPlanBinding {
  public static func mismatch(_ request: ColorPlanRequest,document live: DocumentBinding?,project: Project) -> String? {
    if let live,let mismatch=request.document.mismatch(live:live) { return mismatch }
    guard project.timelineHistory == request.document.sequencePath,let sequence=try? Editor.current(project) else { return "sequencePath" }
    guard Set(request.items.map(\.itemID)) == request.intent.items else { return "itemIDs" }
    for capture in request.items {
      guard let item=TimelineAccess.item(capture.itemID,in:sequence) else { return "itemID" }
      let asset: Asset?
      if case .asset(let clip)=item.content { asset=project.assets.first { $0.id == clip.assetID } } else { asset=nil }
      if asset.map(FaceMediaKey.of) != capture.media { return "FaceMediaKey" }
      if item.effectiveInputProfile(in:project) != capture.profile || asset?.inputProfileOverride != capture.profileOverride { return "inputProfile" }
      guard let placement=MotionTime.placement(of:item.id,in:sequence),placement.contains(capture.timelineTime),placement.content(at:capture.timelineTime) == capture.contentTime else { return "sourceTime" }
      if item != capture.item { return "item" }
    }
    // Reference and upstream measurements are also bound to the complete snapshot. A quick-play copy landing (proxy
    // bookkeeping, no undo step) is not a change (PAIR3-FIXES Q2; fault plan-bookkeeping); a detected input profile still is,
    // since a reference clip outside the item bindings was measured under the old one (Sol read 10/17).
    let proxyOnly=ColorProjectChange.isBookkeeping(from:request.snapshot,to:project) && request.snapshot.assets.map(\.inputProfile) == project.assets.map(\.inputProfile)
    if project != request.snapshot && (L5BFault.on("plan-bookkeeping") || !proxyOnly) { return "project" }
    return nil
  }
}
public enum ColorPlanning {
  public static let cancelledText="Cancelled: the project changed."
  /// Kinds that measure a frame of the clip; with no time they use its middle frame (B21).
  public static func measuresMiddle(_ kind: ColorPlanIntent.Kind) -> Bool {
    switch kind { case .matchColor,.rematch,.balance: return true; default: return false }
  }
  public static func commitCheck(_ request: ColorPlanRequest,live: DocumentBinding,project: Project) throws {
    guard ColorPlanBinding.mismatch(request,document:live,project:project) == nil else { throw EditError.invalid(cancelledText) }
  }
  @MainActor public static func plan(_ intent: ColorPlanIntent,project: Project,document: DocumentBinding,targeting: FaceTargeting.Resolve = FaceTargeting.resolve, measureMatch: ColorMatchAnalysis.Measure = ColorMatchAnalysis.measure, balance: AutoBalance.Plan = AutoBalance.plan) async throws -> (EditOperation,ColorPlanRequest) {
    guard !intent.items.isEmpty else { throw EditError.invalid("unknown_item") }
    let sequence=try Editor.current(project)
    var bindings=[ColorPlanItemBinding](),operations=[EditOperation](),messages=[String]()
    let faces=FaceResources.capture(project,store:FaceStoreRegistry.current)
    TeethTracker.timingForChecks?("plan@captured",CFAbsoluteTimeGetCurrent())
    for id in intent.items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item=TimelineAccess.item(id,in:sequence),let placement=MotionTime.placement(of:id,in:sequence) else { throw EditError.invalid("unknown_item") }
      let pick: FacePick?
      switch intent.kind { case .addFaceMask(_,_,let p),.whitenTeeth(let p),.brightenEyes(let p),.smoothSkin(let p):pick=p;default:pick=nil }
      // Pair-3 foreman B21: a measuring plan (Match / Re-match / Balance) with no time measures the item's middle frame
      // (visibleStart + ⌊visible frames / 2⌋ frames), never its first frame. An explicit time is never changed.
      let timelineTime: Time
      if let given=pick?.time ?? intent.requestedTime { timelineTime=given }
      else if ColorPlanning.measuresMiddle(intent.kind) { timelineTime=try placement.visibleStart+project.settings.frameRate.floor(try (placement.visibleEnd-placement.visibleStart).scaled(by:1,over:2)) }
      else { timelineTime=placement.visibleStart }
      guard placement.contains(timelineTime),let time=placement.content(at:timelineTime) else { throw EditError.invalid("time_outside_item") }
      let asset: Asset?
      if case .asset(let clip)=item.content { asset=project.assets.first { $0.id == clip.assetID } } else { asset=nil }
      bindings.append(.init(itemID:id,media:asset.map(FaceMediaKey.of),profile:item.effectiveInputProfile(in:project),profileOverride:asset?.inputProfileOverride,contentTime:time,timelineTime:timelineTime,item:item))
      func resolve(_ point: CGPoint?=nil) async throws -> FaceTarget {
        _ = try FaceEdits.requireFootage(item,project:project)
        let target=try await targeting(item,time,point,project)
        guard target.media == asset.map(FaceMediaKey.of) else { throw EditError.invalid("other_media") }
        try FaceValidation.target(target);return target
      }
      func modelTarget() throws -> FaceTarget {
        let footage=try FaceEdits.requireFootage(item,project:project)
        let target=FaceTarget(media:.of(footage),seeds:[.init(time:time,box:[0,0,Double(footage.width),Double(footage.height)])])
        try FaceValidation.target(target);return target
      }
      // SELFTEST: restore F1's lost Eyes seed without changing model rendering.
      let eyeSeedFault=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_FCPL"] == "eye-seed"
      let operation: EditOperation
      switch intent.kind {
      case .addFaceMask(let region,let settings,_):
        guard let effect=intent.effectID else { throw EditError.invalid("unknown_effect") }
        let target: FaceTarget
        if region.modelOnly || (region == .eyes && eyeSeedFault) {target=try modelTarget()}
        else {target=try await resolve(pick?.point)}
        let params=FaceMaskParams(region:region,target:target,shrinkExpand:settings.shrinkExpand,erode:settings.erode,blur:settings.blur,colorTest:settings.colorTest)
        let op=try FaceEdits.addFaceMask(region:region,items:[id],effectID:effect,project:project,target:target,settings:params)
        // Mask-level keys stay on the mask, outside geometry.
        func options(_ op: EditOperation) -> EditOperation {
          switch op {
          case .named(let n,let child):return .named(n,options(child))
          case .batch(let children):return .batch(children.map(options))
          case .addMask(let ids,let e,var mask):mask.combine=settings.combine;mask.invert=settings.invert;return .addMask(ids,effectID:e,mask)
          default:return op
          }
        }
        operation=options(op)
      case .whitenTeeth:
        // Normal FCP route: the picture + Final Cut mask need no face, so they run alongside the target's face read.
        let began=CFAbsoluteTimeGetCurrent()
        let entry=FinalCutTeeth.available ? Task { @MainActor in try await TeethLookPlanner.entry(item:item,time:time,project:project,faces:faces) } : nil
        let target: FaceTarget
        do { target=try await resolve(pick?.point) } catch { entry?.cancel();throw error }
        TeethTracker.timingForChecks?("plan target",CFAbsoluteTimeGetCurrent()-began)
        let measured=try await TeethLookPlanner.measuredLook(item:item,target:target,time:time,project:project,faces:faces,prepared:try await entry?.value)
        TeethTracker.timingForChecks?("plan total",CFAbsoluteTimeGetCurrent()-began)
        operation=try FaceEdits.whitenTeeth(look:measured.look,target:target,item:item,project:project,faceHeight:measured.faceHeight)
      case .brightenEyes:
        let target: FaceTarget
        if eyeSeedFault {target=try modelTarget()} else {target=try await resolve(pick?.point)}
        operation=try FaceEdits.brightenEyes(items:[id],project:project,target:target)
      case .smoothSkin:
        let target=try await resolve(pick?.point)
        operation=try FaceEdits.addSkinSmoothing(items:[id],project:project,target:target)
      case .addBlemish(let point,let radius):
        let target: FaceTarget
        if let effectID=intent.effectID {
          target=try FaceEdits.target(item:item,effectID:effectID,maskID:nil)
          guard target.media == asset.map(FaceMediaKey.of) else { throw EditError.invalid("other_media") }
          switch faces.faceFrame(itemID:id,target:target,at:time) {
          case .found(let frame):
            guard FaceRegions.hitBox(frame.box)?.contains(point) == true else { throw EditError.invalid("no_face_at_time") }
          case .missing(let reason):throw EditError.invalid("face_not_confirmed: "+reason)
          case .uncovered:throw EditError.invalid("analysis_incomplete")
          }
        } else { target=try await resolve(point) }
        operation=try FaceEdits.addBlemish(item:item,project:project,reference:.init(time:time,x:point.x,y:point.y),radius:try {
          if radius > 0 { return radius }
          switch faces.faceFrame(itemID:id,target:target,at:time) {
          case .found(let frame):return 0.1*FaceRegions.height(frame)   // color-fix zone (Chris 11/30); the color picks the spot inside it
          case .missing(let reason):throw EditError.invalid("face_not_confirmed: "+reason)
          case .uncovered:
            // A first click makes a new face target the reader hasn't covered yet: size the zone from the clicked face's box
            // (brow-to-chin is about 0.8 of it; 0.08 box = 0.1 face height), so a plain click works right away instead of failing.
            if let box=target.seeds.first?.box,box.count == 4,box[3] > 0 { return 0.08*box[3] }
            throw EditError.invalid("analysis_incomplete")
          }
        }(),target:target,effectID:intent.effectID)
      case .correctBlemish(let spot,let point):
        guard let effect=intent.effectID else { throw EditError.invalid("unknown_effect") }
        operation=try FaceEdits.correctSpot(items:[id],effectID:effect,spotID:spot,anchor:.init(time:time,x:point.x,y:point.y),project:project)
      case .pickFace(let point):
        guard let effect=intent.effectID else { throw EditError.invalid("unknown_effect") }
        operation = .named("Pick Face",.setFaceTarget([id],effectID:effect,maskID:intent.maskID,try await resolve(point)))
      case .continueFace(let point):
        guard let effect=intent.effectID else { throw EditError.invalid("unknown_effect") }
        let existing=try FaceEdits.target(item:item,effectID:effect,maskID:intent.maskID)
        guard existing.media == asset.map(FaceMediaKey.of) else { throw EditError.invalid("other_media") }
        let target=try await resolve(point)
        guard let seed=target.seeds.first else { throw EditError.invalid("no_face_at_time") }
        operation=try FaceEdits.continueFace(items:[id],effectID:effect,maskID:intent.maskID,seed:seed,project:project)
      case .matchColor,.rematch:
        var measuring=intent;measuring.items=[id]
        let reference: MatchReference,region: MatchRegion
        if case .matchColor(let asked,let area)=intent.kind {
          var ref=asked;region=area
          if let effect=intent.effectID {
            guard let entry=item.effects.first(where:{ $0.id == effect }),case .matchColor(let stored)=entry.payload else { throw EditError.invalid("unknown_effect") }
            if measuring.sourceTarget == nil { measuring.sourceTarget=stored.sourceTarget }
            // Pair-3 foreman (LB3-06): an unchanged face reference keeps the person it measured; a changed reference or region resolves fresh.
            let sameReference=stored.region == area && stored.reference.itemID == ref.itemID && stored.reference.stillPath == ref.stillPath && stored.reference.time == ref.time
            if ref.target == nil && sameReference { ref.target=stored.reference.target }
          }
          reference=ref
        }
        else {
          guard let effect=intent.effectID,let e=item.effects.first(where:{ $0.id == effect }),case .matchColor(let p)=e.payload else { throw EditError.invalid("unknown_effect") }
          reference=p.reference;region=p.region;measuring.sourceTarget=p.sourceTarget
        }
        var resolvedReference=reference
        if region == .face {
          if measuring.sourceTarget == nil { measuring.sourceTarget=try await resolve(nil) }
          guard measuring.sourceTarget?.media == asset.map(FaceMediaKey.of) else { throw EditError.invalid("other_media") }
          if resolvedReference.target == nil,let refID=reference.itemID {
            guard let refItem=TimelineAccess.item(refID,in:sequence),let refPlacement=MotionTime.placement(of:refID,in:sequence),let refTimeline=refPlacement.timeline(at:reference.time),refPlacement.contains(refTimeline) else { throw EditError.invalid("time_outside_item") }
            resolvedReference.target=try await targeting(refItem,reference.time,nil,project)
            let refAsset=try FaceEdits.requireFootage(refItem,project:project)
            guard resolvedReference.target?.media == FaceMediaKey.of(refAsset) else { throw EditError.invalid("other_media") }
            try FaceValidation.target(resolvedReference.target!)
          }
          // A still reference is resolved by lane 3's still reader; it has no timeline item.
        }
        measuring.kind = .matchColor(resolvedReference,region)
        let params=try await measureMatch(measuring,project)
        if let effect=intent.effectID { operation = .named("Re-match Color",.setMatchColor([id],effectID:effect,params)) }
        else { operation=try FaceEdits.matchColor(items:[id],project:project,params:params) }
      case .balance(let whole):
        let outcome=try await balance([id],project,time,whole)
        operation=outcome.operation;if let message=outcome.message { messages.append(message) }
      case .skinToLine:operation=try await SkinToLine.plan(items:[id],project:project,at:time)
      case .pickWhite(let point):operation=try await ColorPick.white(item:item,effectID:intent.effectID,at:time,point:point,project:project)
      case .pickHue(let curve,let point):operation=try await ColorPick.hue(item:item,effectID:intent.effectID,curve:curve,at:time,point:point,project:project)
      case .pickColorMask(let point):operation=try await ColorPick.colorMaskKey(item:item,effectID:intent.effectID,maskID:intent.maskID,at:time,point:point,project:project)
      }
      operations.append(operation)
    }
    let op: EditOperation
    if operations.count == 1 { op=operations[0] }
    else {
      let name: String
      switch intent.kind {
      case .whitenTeeth:name="Whiten Teeth";case .brightenEyes:name="Brighten Eyes";case .smoothSkin:name="Smooth Skin";case .addFaceMask:name="Add Face Mask"
      case .addBlemish:name="Remove Blemish";case .correctBlemish:name="Correct Blemish";case .pickFace:name="Pick Face";case .continueFace:name="Continue Face"
      case .matchColor,.rematch:name="Match Color";case .balance:name="Balance Color";case .skinToLine:name="Skin to Line";case .pickWhite:name="White Balance";case .pickHue:name="Pick Hue";case .pickColorMask:name="Color Mask"
      }
      op = .named(name,.batch(operations))
    }
    var trial=try Editor(project);try trial.apply(op)
    return (intent.undoName.map { .named($0,op) } ?? op,.init(intent:intent,document:document,items:bindings,snapshot:project,messages:messages))
  }
}
@MainActor public protocol FaceColorCommandHost: AnyObject {
  var faceProject: Project { get }
  var faceDocument: DocumentBinding { get }
  func facePlanBegan(_ token: ColorPlanToken)
  func facePlanEnded(_ token: ColorPlanToken)
  func faceService(_ intent: ColorServiceIntent) async -> ColorServiceReply
  var faceResources: FaceResources { get }
  var faceDisplayedStatus: FaceFrameStatus? { get }
}
@MainActor public final class ColorPlanToken {
  public private(set) var cancelled=false
  public init() {}
  public func cancel() { cancelled=true }
}
public enum ColorPlanOutcome: Equatable, Sendable {
  case applied(note: String? = nil), unchanged(message: String?), cancelled, refused(code: String,message: String)
}
public enum ColorPlanRunner {
  @MainActor public static func run(_ intent: ColorPlanIntent,host: any FaceColorCommandHost,door: (EditOperation) throws -> Void,gate: () -> String?,targeting: FaceTargeting.Resolve = FaceTargeting.resolve, measureMatch: ColorMatchAnalysis.Measure = ColorMatchAnalysis.measure, balance: AutoBalance.Plan = AutoBalance.plan) async -> ColorPlanOutcome {
    let token=ColorPlanToken();host.facePlanBegan(token)
    defer { host.facePlanEnded(token) }
    do {
      TeethTracker.timingForChecks?("plan@runner-start",CFAbsoluteTimeGetCurrent())
      let (op,request)=try await ColorPlanning.plan(intent,project:host.faceProject,document:host.faceDocument,targeting:targeting,measureMatch:measureMatch,balance:balance)
      TeethTracker.timingForChecks?("plan@runner-planned",CFAbsoluteTimeGetCurrent())
      guard !token.cancelled,!Task.isCancelled else { return .cancelled }
      try ColorPlanning.commitCheck(request,live:host.faceDocument,project:host.faceProject)
      let before=host.faceProject   // the live project: bookkeeping that landed mid-plan is not this plan's change
      host.facePlanEnded(token)
      if let reason=gate() { return .refused(code:reason == "read_only" ? "read_only" : "busy",message:reason) }
      try door(op)
      TeethTracker.timingForChecks?("plan@runner-applied",CFAbsoluteTimeGetCurrent())
      return host.faceProject == before ? .unchanged(message:request.messages.first) : .applied(note:request.messages.first)
    } catch {
      if token.cancelled || Task.isCancelled { return .cancelled }
      if String(describing:error) == ColorPlanning.cancelledText { return .cancelled }
      if let e=error as? ColorCommandError { return .refused(code:e.code,message:e.message) }
      let message=String(describing:error),code=String(message.split(separator:":",maxSplits:1).first ?? "bad_request")
      return .refused(code:code,message:message)
    }
  }
}

extension EditorCommand {
  public static let faceColorCommands: Set<EditorCommand> = [.whitenTeeth,.brightenEyes,.removeBlemish,.smoothSkin,.matchColor,.balance,.skinToLine,.saveAsLUT,.makeLUTFromPair]
}

extension ColorMatchAnalysis {
  public typealias Measure = (ColorPlanIntent, Project) async throws -> MatchColorParams
}
extension AutoBalance {
  public typealias Plan = (Set<UUID>, Project, Time, Bool) async throws -> AutoBalanceOutcome
}
extension ColorPlanOutcome {
  public var note: String? { if case .applied(let note)=self { return note };return nil }
}
