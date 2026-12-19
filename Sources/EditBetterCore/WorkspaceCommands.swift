import Foundation
import CoreVideo
import CoreMedia

/// Optional H12: the frozen CommandHost has a receipt but no source-viewer
/// project/context. Lane 3 may adopt this without changing CommandHost.
@MainActor public protocol CommandViewerContextProviding: CommandHost {
  var commandViewerContext: ViewerRenderContext? { get }
}
/// The Step 0 endpoint registration gives view state the same stable document
/// identity on open, reload and Save As, even when command transport is OFF.
@MainActor public enum ScopeProjectBinding {
  public static weak var host:CommandHost?
  public static func synchronize() {
    if let host { ScopeRegionStore.shared.activate(projectKey:host.commandProject.id.uuidString) }
  }
}
/// Optional provenance for a LUT row deliberately replaced by the exact conversion.
@MainActor public protocol CommandComparePairProviding:CommandHost {
  var commandComparePairs:[ColorPreviewStore.Key:LUTReference] { get }
  func commandCompareLUTAvailable(_ ref:LUTReference) -> Bool
}
/// WO-07 AB-1: the matte measurement the dispatcher runs off the main actor. `nonisolated(nonsending)`: it runs on its
/// CALLER's executor (inside `Task.detached` a worker; awaited straight from the main actor, the main thread).
public typealias MatteMeasuring = nonisolated(nonsending) @Sendable (Project, MatteMeasureIntent) async throws -> MatteSummary
/// One request's LUT lookups, each digest asked of the host once (the old inline cache, shared by the planner's children).
@MainActor final class LUTLookupCache {
  private let host:CommandHost
  private var references=[String:LUTReference?]()
  init(host:CommandHost) { self.host=host }
  func lookup(_ digest:String) -> LUTReference? {
    if let cached=references[digest] { return cached }
    let reference=host.commandLUTReference(digest:digest); references[digest] = .some(reference); return reference
  }
}
@MainActor public enum WorkspaceCommands {
  /// `source` (WO-08 BR-04/TU-01): `.external` = the WO-04 socket and self-tests, unchanged; `.panel(session)` = the
  /// Claude panel's private socket. A panel request's edits go through `StepThreeHost.s3Apply` (the turn gate: the
  /// OPEN turn's session = the lock owner); while a turn holds the lock every other request gets `busy`/`claude_turn`.
  public static func execute(_ data:Data,host:CommandHost,source:CommandSource = .external) async -> Data {
    var id:Any=NSNull()
    do {
      var q=try ColorCommandRouter.object(data); id=q["id"]!
      if let message=CommandKeys.refusal(q) { throw ColorCommandError("bad_request",message) }
      let s3=host as? StepThreeHost
      let ownTurn=source.panelSession != nil && source.panelSession == s3?.s3TurnSession
      if let reason=host.commandBusyReason { throw ColorCommandError(reason == "read_only" ? "read_only" : "busy",reason) }
      // TU-02: while a turn holds the lock, every request but that turn's own gets busy / claude_turn.
      if s3?.s3TurnHoldsGate == true && !ownTurn { throw ColorCommandError("busy","claude_turn") }
      try (host as? MasterPlanHost)?.masterAuthorize(q,source:source)
      ScopeProjectBinding.host=host; ScopeProjectBinding.synchronize()
      let cmd=q["cmd"] as! String
      var result:[String:Any]=[:]
      // One door for every edit this request makes (H8): the panel's go through the turn; the rest as before.
      func apply(_ operation:EditOperation) throws {
        applyDoorCountForChecks += 1
        guard source.panelSession != nil else { try host.commandApply(operation); return }
        guard let s3 else { throw ColorCommandError("not_available","This Edit Better window can't take Claude panel edits") }
        try s3.s3Apply(operation,source:source)
      }
      switch cmd {
      case "master_plan":
        guard source.panelSession != nil, let master = host as? MasterPlanHost else { throw ColorCommandError("panel_only","master_plan is available only in this panel conversation") }
        result = try await master.masterPropose(q,source:source)
      case "state":result=try ColorCommandRouter.state(q,project:host.commandProject,selection:host.commandSelection,playhead:host.commandPlayhead)
        result["kit"] = KitCommandRouter.state(project:host.commandProject,sequencePath:host.commandProject.timelineHistory,items:Array(host.commandSelection),at:host.commandEditTarget)
        // WO-08: captions / notes / generated blocks, only once their lanes answer (stubs return [:], replies unchanged).
        let ctx=stepThreeContext(host:host,s3:s3,source:source)
        for (key,router) in [("captions",CaptionCommandRouter.self as any StepThreeRouter.Type),("notes",NoteCommandRouter.self),("generated",MediaCommandRouter.self)] {
          let block=router.state(ctx); if !block.isEmpty { result[key]=block }
        }
        // WO-07 (KC-01): the keyer block, only once lane 3 answers (the stub returns [:], reply unchanged).
        let keyer=KeyerCommandRouter.state(keyerContext(host:host,s3:s3,source:source)); if !keyer.isEmpty { result["keyer"]=keyer }
        let face=FaceColorCommandRouter.state(faceContext(host:host,source:source));if !face.isEmpty { result["face"]=face }
      case "copy", "cut", "paste":
        result=try ClipCommandAdapter.execute(q,ctx:stepThreeContext(host:host,s3:s3,source:source),apply:apply)
      case _ where StepThreeRouters.names.contains(cmd):
        result=try await stepThree(cmd,q,host:host,s3:s3,source:source,apply:apply)
      case _ where KitCommandRouter.names.contains(cmd):
        switch KitCommandRouter.route(q,project:host.commandProject,selection:host.commandSelection,editTarget:host.commandEditTarget,sequencePath:host.commandProject.timelineHistory,selectedEdge:host.commandSelectedEdge) {
        case .apply(let operation,let reply): try apply(operation); result=reply
        case .reply(let reply): result=reply
        case .error(let code,let message): throw ColorCommandError(code,message)
        }
      // WO-05 hook M7: motion commands route to MotionCommandRouter (lane 3 fills); an edit applies
      // through the same commandApply path (one undo step) and returns the router's reply.
      case _ where MotionCommandRouter.names.contains(cmd):
        switch MotionCommandRouter.route(q,project:host.commandProject,selection:host.commandSelection,playhead:host.commandPlayhead,sequencePath:host.commandProject.timelineHistory) {
        case .apply(let operation,let reply): try apply(operation); result=reply
        case .reply(let reply): result=reply
        case .error(let code,let message): throw ColorCommandError(code,message)
        }
      // WO-07 S0-B (KC-01): keyer and mask commands, and add_effect keyer/matte, route to KeyerCommandRouter (lane 3 fills).
      case _ where cmd == "add_mask" && ["face","color"].contains(q["shape"] as? String ?? ""):
        result=try await faceRoute(q,host:host,s3:s3,source:source,apply:apply)
      case _ where KeyerCommandRouter.names.contains(cmd) || (cmd == "add_effect" && ["keyer","matte"].contains(q["kind"] as? String ?? "")):
        guard let kh=host as? KeyerHost else { throw ColorCommandError("not_available","This Edit Better window can't take keyer commands") }
        result=try await keyer(q,kh:kh,s3:s3,source:source,apply:apply)
      case _ where FaceColorCommandRouter.names.contains(cmd):
        result=try await faceRoute(q,host:host,s3:s3,source:source,apply:apply)
      case "measure":
        let committedProject=host.commandProject
        let source=q["source"] as? String ?? "render"
        let viewerReceipt=host.commandViewerTap
        let viewerContext=(host as? CommandViewerContextProviding)?.commandViewerContext
        let matches=viewerContext?.generation == viewerReceipt?.contextGeneration
        let project:Project
        if source == "viewer",let context=viewerContext,matches {
          if case .timeline=context.kind,context.project == committedProject { project=committedProject }
          else { project=context.project }
        } else { project=committedProject }
        let time=try commandTime(q["time"],host:host)
        let faceRegion: (ScopeRegion,[String:Any])?
        if let name=q["region"] as? String,["face","forehead","teeth"].contains(name) { faceRegion=try await faceMeasureRegion(name,host:host,project:project,time:time) } else { faceRegion=nil }
        let region=q["region"] as? String == "view" ? ScopeRegionStore.shared.region : try regionValue(q["region"],face:faceRegion?.0)
        let buffer:CVPixelBuffer, media:ViewerMedia, measuredTime:Time
        var viewerPreview:ColorPreviewStore.Snapshot?
        if source == "viewer" {
          guard !host.commandIsMoving else { throw ColorCommandError("busy","moving") }
          guard let receipt=viewerReceipt,receipt.media == .original else { throw ColorCommandError("busy","original frame not settled") }
          if q["time"] != nil && q["time"] as? String != "playhead" && receipt.time != time { throw ColorCommandError("busy","viewer is showing a different time") }
          buffer=receipt.floatBuffer; media=receipt.media; measuredTime=receipt.time
          // N2-F1-R04: the Compare state that goes with this buffer, read in the same main-actor
          // turn as the receipt (no await since commandViewerTap); never re-read after measuring.
          viewerPreview=ColorPreviewStore.shared.snapshot()
        } else if source == "render" {
          let resources=RenderResources.capture(project,package:host.commandPackage)
          let package=try await CompositionBuilder().build(project,sequencePath:project.timelineHistory,media:.original,resources:resources,previewPolicy:.committedOnly,captions:CaptionFrameTable())
          let frame=try await HeadlessFrameRenderer(package).presentationFrame(at:time)
          buffer=frame.buffer; media = .original; measuredTime=time
        } else { throw ColorCommandError("out_of_bounds","source must be render or viewer") }
        var frame=ScopeSummary.Frame(); frame.time=measuredTime.cmTime.seconds; frame.tc=Timecode.format(measuredTime,rate:project.settings.frameRate); frame.source=source; frame.media=media
        var metadataProject=project
        if source == "viewer",let viewerContext { metadataProject.timelineHistory=viewerContext.sequencePath }
        let sequence=try Editor.current(metadataProject)
        if (source != "viewer" || viewerContext?.generation == viewerReceipt?.contextGeneration), let loc=try sequence.location(at:measuredTime) {
          let item=sequence.items[loc.index]; frame.item=item.id; frame.inputProfile=item.effectiveInputProfile(in:project)
          if let b=ColorDomains.boundary(item.effects,profile:frame.inputProfile,looks:project.looks) {
            let e=ColorDomains.expanded(item.effects,looks:project.looks)[b]
            if case .customLUT(let ref)=e.payload { frame.conversion="lut:"+ref.digest } else { frame.conversion="eb_exact_v1" }
          } else { frame.conversion=frame.inputProfile.isLog ? "flat" : "none" }
        }
        let measuring=Task.detached(priority:.userInitiated) { try await ScopeMeasure.measuredSummary(buffer,frame:frame,region:region) }
        if let hook=measureInFlightHookForChecks { await hook() } // check-only: acts while the measurement is in flight
        var summary=try await measuring.value
        // N2-F1-R04: these numbers describe the receipt and Compare state captured above. If the
        // viewer picture or the live preview (Compare, a drag) moved while measuring, they no
        // longer describe what is on screen: reply busy instead of stats.
        if source == "viewer",let captured=viewerReceipt,let viewerPreview {
          let same=host.commandViewerTap.map { $0.floatBuffer === captured.floatBuffer && $0.media == captured.media && $0.time == captured.time
            && $0.contextGeneration == captured.contextGeneration && $0.motionGeneration == captured.motionGeneration } ?? false
          guard same,ColorPreviewStore.shared.generation == viewerPreview.generation else {
            throw ColorCommandError("busy","viewer_context_unavailable: the viewer picture or Compare changed while measuring; measure again")
          }
        }
        if source == "viewer",viewerContext?.generation != viewerReceipt?.contextGeneration {
          summary.frame.conversion="unavailable"
          summary.validity["frame.item"]="viewer_context_unavailable"
          summary.validity["frame.input_profile"]="viewer_context_unavailable"
          summary.validity["frame.conversion"]="viewer_context_unavailable"
        } else if summary.frame.item == nil { summary.validity["frame.item"]="no_video_item" }
        else { labelCompare(&summary,source:source,compare:viewerPreview?.compareConversion) }
        result=try JSONSerialization.jsonObject(with:ScopeMeasure.encoded(summary)) as! [String:Any]
        result["stats_scope"]="frame"
        if let faceRegion { result["face_region"]=faceRegion.1 }
      case "scope":
        if let value=q["mode"] as? String {
          let modes:[String:ScopeMode]=["parade_luma":.paradeLuma,"parade":.parade,"luma":.luma,"vectorscope":.vectorscope]
          guard let mode=modes[value] else { throw ColorCommandError("out_of_bounds","Invalid scope mode") }; ScopeSettings.mode=mode
        }
        if let skin=q["skin_line"] { guard let b=skin as? Bool else { throw ColorCommandError("bad_request","skin_line must be bool") }; ScopeSettings.skinLine=b }
        if let targets=q["targets"] as? String { guard ["75","100","both"].contains(targets) else { throw ColorCommandError("out_of_bounds","Invalid targets") }; ScopeSettings.targets=targets }
        if let value=q["region"] { ScopeRegionStore.shared.set(try regionValue(value)); ScopeRegionStore.shared.setEnabled(!(value is NSNull)) }
      case "select":host.commandSelect(try ColorCommandRouter.targets(q,project:host.commandProject,selection:host.commandSelection))
      case "playhead":host.commandSeek(try commandTime(q["time"],host:host))
      case "undo" where source.panelSession != nil,"redo" where source.panelSession != nil:   // a where clause binds per pattern
        // TU-04: inside the turn only (above the baseline / the turn's own undone steps), else outside_turn.
        guard let s3,let session=source.panelSession else { throw ColorCommandError("not_available","No Claude panel here") }
        result=["undo_title":try s3.s3TurnHistory(redo:cmd == "redo",session:session) as Any? ?? NSNull()]
      case "undo","redo":
        let before=host.commandUndoDepth, allowed=cmd == "undo" ? host.commandCanUndo : host.commandCanRedo
        guard allowed else { throw ColorCommandError("out_of_bounds","Nothing to "+cmd) }
        let title=cmd == "undo" ? host.commandUndo() : host.commandRedo()
        guard host.commandUndoDepth != before else { throw ColorCommandError("busy","History did not move") }
        result=["undo_title":title as Any? ?? NSNull()]
      case "compare_conversion":
        if let message=CommandKeys.refusal(q,accepted:CommandKeys.color[cmd]!) { throw ColorCommandError("bad_request",message) }
        guard let on=q["on"] as? Bool else { throw ColorCommandError("bad_request","on must be bool") }
        let next = on ? try ColorCommandRouter.compareConversion(project:host.commandProject,
          selection:host.commandSelection,chosen:(host as? CommandComparePairProviding)?.commandComparePairs ?? [:]) : nil
        if case .customLUT(let ref)=next {
          guard (host as? CommandComparePairProviding)?.commandCompareLUTAvailable(ref) ?? (host.commandLUTReference(digest:ref.digest) != nil) else { throw ColorCommandError("lut_missing",ref.digest) }
        }
        host.commandSetCompare(next)
      default:
        if let lut=q["lut"] as? [String:Any],let builtin=lut["builtin"] as? String {
          guard builtin == "eb_exact_v1" else { throw ColorCommandError("out_of_bounds","Unknown builtin conversion") }
          q["kind"]="conversion"
        }
        // Path form is resolved and installed before committing a LUT entry.
        if cmd == "add_effect", q["kind"] as? String == "custom_lut", var lut=q["lut"] as? [String:Any],let path=lut["path"] as? String {
          let url=URL(fileURLWithPath:path)
          // D3: a LUT path from a panel conversation must pass PathPolicy (library, package, LUT Folders).
          if source.panelSession != nil, !PathPolicy.current(project:host.commandProject,package:host.commandPackage).allowed(url,for:.readLUT) {
            throw ColorCommandError("path_not_allowed","That LUT isn't in your library, this project or a LUT folder")
          }
          let cube=try LUTStore.snapshot(url)
          let ref=try LUTCatalogue.reference(cube,entry:LUTCatalogue.entry(url),url:url)
          if let package=host.commandPackage { try LUTStore.install(cube,package:package,reference:ref) }
          else { try LUTStore.install(cube,into:try LUTStore.libraryFolder(),reference:ref) }
          lut["digest"]=ref.digest; q["lut"]=lut
        }
        let references=LUTLookupCache(host:host)
        if cmd == "batch" {
          // WO-07 S0-B (D-B): EVERY batch goes through the one shared planner (CommandBatchPlanner), children routed in
          // today's order: kit, step three, motion, keyer, colour. The planner commits ONCE through the request's door.
          let dryRun=q["dry_run"] as? Bool == true
          let operation=try await batch(q,host:host,s3:s3,source:source,lutLookup:references.lookup,dryRun:dryRun,apply:apply)
          if dryRun {
            // Delta C4: the SAME plan the real batch runs, applied to a throwaway Editor to prove it applies; nothing commits.
            var trial=try Editor(host.commandProject)
            try trial.apply(operation)
            let children=(q["commands"] as? [[String:Any]]) ?? []
            result=["valid":true,"would_change":children.map { ClaudeToolCatalog.summary($0,project:host.commandProject) }]
            if dryRunTrialForChecks { result["trial_project"]=try ProjectStore.encoded(trial.project).base64EncodedString() }
          } else { result=[:] }
        } else {
          let plan=try ColorCommandRouter.plan(q,project:host.commandProject,selection:host.commandSelection,lutLookup:references.lookup)
          try apply(plan.operation); result=plan.result
        }
      }
      // The asset-list contract is an array; other commands keep their existing object result.
      let payload:Any = cmd == "list_assets" ? (result["assets"] ?? []) : result
      return try JSONSerialization.data(withJSONObject:["v":1,"id":id,"ok":true,"result":payload],options:[.sortedKeys])
    } catch {
      let typed:ColorCommandError
      if let e=error as? ColorCommandError { typed=e }
      else if case ScopeMeasureError.busy = error { typed = .init("busy","measurement engine busy") }
      // WO-08: the turn's and step-3 refusals keep their own codes (TU-02: a refused hand edit = busy / claude_turn).
      else if case EditError.invalid(let m) = error, stepThreeCodes.contains(m) { typed = .init(m == "claude_turn" ? "busy" : m,m) }
      else if case ScopeMeasureError.internalNonfinite = error { typed = .init("internal_nonfinite",String(describing:error)) }
      else {
        let message=String(describing:error)
        if message == "read_only" { typed = .init("read_only",message) }
        else if message.hasPrefix("busy") { typed = .init("busy",message) }
        else { typed = .init("internal_error",message) }
      }
      return (try? JSONSerialization.data(withJSONObject:["v":1,"id":id,"ok":false,"error":["code":typed.code,"message":typed.message]],options:[.sortedKeys])) ?? Data("{\"ok\":false,\"error\":{\"code\":\"internal_nonfinite\"}}".utf8)
    }
  }
  /// Check-only (DR-C1): the dry run also returns the trial project's bytes (`trial_project`, base64). Never set by the app.
  public static var dryRunTrialForChecks=false
  /// Check-only (WO-07 S0-B): the key-source probe and the keyer route the dispatcher uses (nil = the real ones). Set only by
  /// ebcheck and `WO07S0BSelfTest`; a normal launch leaves both nil (S0B-FAULT).
  public static var faceRouteForChecks: (@MainActor ([String:Any],FaceColorCommandContext) -> FaceColorRoute)?
  public private(set) static var faceTargetingForChecks: FaceTargeting.Resolve?
  public static func withFaceTargetingForChecks<T>(_ resolver: @escaping FaceTargeting.Resolve,_ body: () async throws -> T) async rethrows -> T {
    let previous=faceTargetingForChecks;faceTargetingForChecks=resolver
    defer { faceTargetingForChecks=previous }
    return try await body()
  }
  private static func faceContext(host: CommandHost,source: CommandSource) -> FaceColorCommandContext {
    let face=host as? FaceColorCommandHost
    return .init(project:host.commandProject,selection:host.commandSelection,playhead:host.commandPlayhead,sequencePath:host.commandProject.timelineHistory,document:face?.faceDocument ?? constantBinding(host),source:source,faces:face?.faceResources ?? .empty,displayedStatus:face?.faceDisplayedStatus)
  }
  private static func faceRoute(_ q: [String:Any],host: CommandHost,s3: StepThreeHost?,source: CommandSource,apply: (EditOperation) throws -> Void) async throws -> [String:Any] {
    switch (faceRouteForChecks ?? FaceColorCommandRouter.route)(q,faceContext(host:host,source:source)) {
    case .apply(let op,let reply):try apply(op);return reply
    case .reply(let reply):return reply
    case .error(let code,let message):throw ColorCommandError(code,message)
    case .service(let intent):
      guard let face=host as? FaceColorCommandHost else { throw ColorCommandError("not_available","This Edit Better window can't take face commands") }
      let reply=await face.faceService(intent)
      if let e=reply.fields["error"] as? [String:String] { throw ColorCommandError(e["code"] ?? "bad_request",e["message"] ?? "") }
      return reply.fields
    case .plan(let intent):
      guard let face=host as? FaceColorCommandHost else { throw ColorCommandError("not_available","This Edit Better window can't take face commands") }
      let outcome=await ColorPlanRunner.run(intent,host:face,door:apply,gate:{
        let own=source.panelSession != nil && source.panelSession == s3?.s3TurnSession
        if s3?.s3TurnHoldsGate == true && !own { return "claude_turn" }
        return host.commandBusyReason
      },targeting:FaceTargeting.resolverForCommands())
      switch outcome {
      case .applied(let note):var reply:[String:Any]=["applied":true];if let note { reply["note"]=note };return KeyerCommandRouter.decorateReply(reply,project:host.commandProject,items:intent.items)
      case .unchanged(let message):var reply:[String:Any]=["applied":false];if let message { reply["message"]=message };return reply
      case .cancelled:throw ColorCommandError("plan_cancelled",ColorPlanning.cancelledText)
      case .refused(let code,let message):throw ColorCommandError(code,message)
      }
    }
  }
  public static var keyerProbeForChecks:KeySourceProbing?
  public static var keyerRouteForChecks:(@MainActor ([String:Any],KeyerCommandContext) -> KeyerRoute)?
  /// Check-only (AB-1): the matte measurement (nil = `MatteMetrics.measure`).
  public static var keyerMeasureForChecks:MatteMeasuring?
  /// Check-only (AB-0): counts every pass through a request's one edit door. Product code never reads it.
  public static var applyDoorCountForChecks=0
  /// The binding a host without the keyer door gets (old probes, `CommandHost` fakes): no sample can ever rely on it.
  static func constantBinding(_ host:CommandHost) -> DocumentBinding {
    DocumentBinding(generation:0,revision:0,sequencePath:host.commandProject.timelineHistory)
  }
  static func keyerContext(host:CommandHost,s3:StepThreeHost?,source:CommandSource) -> KeyerCommandContext {
    KeyerCommandContext(project:host.commandProject,selection:host.commandSelection,playhead:host.commandPlayhead,
      sequencePath:host.commandProject.timelineHistory,source:source,document:(host as? KeyerHost)?.keyerDocument ?? constantBinding(host),host:s3,faces:(host as? FaceColorCommandHost)?.faceResources ?? .empty)
  }
  static let notKeyerHost=ColorCommandError("not_available","This Edit Better window can't take keyer commands")
  /// WO-07 S0-B (D-B): a `batch` through `CommandBatchPlanner`, sampling children under ONE `KeySampleLease`.
  static func batch(_ q:[String:Any],host:CommandHost,s3:StepThreeHost?,source:CommandSource,lutLookup:@escaping (String)->LUTReference?,
    dryRun:Bool,apply:@escaping (EditOperation) throws -> Void) async throws -> EditOperation {
    let kh=host as? KeyerHost
    let lease=kh.map { KeySampleLease(host:$0,probe:keyerProbeForChecks ?? KeySourceProbe.frame) }
    defer { lease?.end() }
    let constant=constantBinding(host)
    // Re-read on EVERY call: never a binding captured before the planner's await (KC6 mutant (a)).
    let live:@MainActor () -> DocumentBinding={ kh?.keyerDocument ?? constant }
    let keyerAdapter:any BatchChildRouting
    if kh != nil { keyerAdapter=KeyerBatchChildRouting(document:live(),route:keyerRouteForChecks ?? KeyerCommandRouter.route) }
    else {
      // A host without the keyer door refuses every keyer child, matte included (the adapter builds matte itself).
      keyerAdapter=ClosureBatchChildRouting(names:KeyerCommandRouter.names.union(["add_effect"])) { child,_ in
        guard let name=child["cmd"] as? String,KeyerCommandRouter.names.contains(name) || (name == "add_effect" && ["keyer","matte"].contains(child["kind"] as? String ?? "")) else { return nil }
        throw notKeyerHost
      }
    }
    var holdsFacePlan=false
    let faceAdapter=FaceBatchChildRouting(document:live(),route:{ child,context in
      let route=(faceRouteForChecks ?? FaceColorCommandRouter.route)(child,context)
      if case .plan=route { holdsFacePlan=true }
      return route
    })
    let table:[any BatchChildRouting]=[KitBatchChildRouting(),StepThreeBatchChildRouting(host:s3),MotionBatchChildRouting(),faceAdapter,keyerAdapter,ColorBatchChildRouting(lutLookup:lutLookup)]
    let context=BatchContext(selection:host.commandSelection,playhead:host.commandPlayhead,editTarget:host.commandEditTarget,
      selectedEdge:host.commandSelectedEdge,sequencePath:host.commandProject.timelineHistory,source:source)
    let refuse:KeySourceProbing={ @MainActor _,_,_,_ in throw ColorCommandError("not_available","This Edit Better window can't take keyer commands") }
    let probe:KeySourceProbing=lease?.probe ?? refuse
    let plan:BatchPlan
    do {
      plan=try await CommandBatchPlanner.plan(q,project:host.commandProject,document:live(),source:.hand,context:context,table:table,
        probe:probe,liveDocument:live,
        commit:dryRun ? nil : { op in
          try lease?.checkNotCancelled();lease?.end()
          let own=source.panelSession != nil && source.panelSession == s3?.s3TurnSession
          if holdsFacePlan && s3?.s3TurnHoldsGate == true && !own { throw ColorCommandError("busy","claude_turn") }
          try apply(op)
        },targeting:FaceTargeting.resolverForCommands())
    } catch let failure as BatchChildFailure {
      // Fix round 1 (P1-b): a cancelled sample answers the cancel before any child error is mapped.
      try lease?.checkNotCancelled()
      throw batchError(failure)
    }
    if dryRun { try lease?.checkNotCancelled() }
    return plan.operation
  }
  /// L3-A DECISION 3 (foreman ACCEPT 10/9): KeySampler's KY-08 / KY-09 refusals as their KC-03 codes (single command,
  /// non-sampling batch child and, fix round 1, the inner code of a sampling batch child); nil for every other error.
  static func keyRefusal(_ error:(any Error)?) -> ColorCommandError? {
    guard case EditError.invalid(let m)?=error else { return nil }
    if m == KeySampler.noGreenMessage { return ColorCommandError("key_not_found",m) }
    if m == KeySampler.neutralMessage { return ColorCommandError("key_too_neutral",m) }
    return nil
  }
  /// FR-2: a child's own error replies exactly as before the planner (no wrapper); only a sampling failure or a
  /// binding mismatch inside the planner replies `batch_child_failed` (index + the inner code in the message).
  static func batchError(_ f:BatchChildFailure) -> ColorCommandError {
    // L3-A fix round 1 (item 4): a sampling child's KY-08 / KY-09 refusal carries its own KC-03 code as the inner code.
    if f.sampled { return ColorCommandError("batch_child_failed","child \(f.childIndex): \(keyRefusal(f.inner)?.code ?? f.code): \(f.message)") }
    if let e=f.inner as? ColorCommandError { return e }
    if let k=keyRefusal(f.inner) { return k }
    if let inner=f.inner { return ColorCommandRouter.mapPlanError(inner) }
    return ColorCommandError(f.code,f.message)
  }
  /// WO-07 S0-B (KC-01, KC-02, AB-1): one keyer request through `KeyerCommandRouter.route` (or the check seam).
  static func keyer(_ q:[String:Any],kh:KeyerHost,s3:StepThreeHost?,source:CommandSource,apply:(EditOperation) throws -> Void) async throws -> [String:Any] {
    let ctx=keyerContext(host:kh,s3:s3,source:source)
    switch (keyerRouteForChecks ?? KeyerCommandRouter.route)(q,ctx) {
    case .apply(let operation,let reply): try apply(operation); return reply
    case .reply(let reply): return reply
    case .error(let code,let message): throw ColorCommandError(code,message)
    case .sample(let intent):
      let before=kh.keyerProject
      let request:KeySampleRequest
      do { (_,request)=try await KeyerSampleRunner.run(intent,host:kh,source:.hand,door:apply,probe:keyerProbeForChecks ?? KeySourceProbe.frame) }
      catch let e as ColorCommandError { throw e }
      catch {
        // L3-A DECISION 3 (foreman ACCEPT 10/9): KeySampler's KY-08 / KY-09 refusals reach Claude with their own KC-03 code.
        if let k=keyRefusal(error) { throw k }
        throw ColorCommandRouter.mapPlanError(error)
      }
      return keyerSampleReply(intent,request,before:before,after:kh.keyerProject)
    case .measure(let intent):
      // AB-1: capture on the main actor BEFORE any await; measure on a worker; re-check the LIVE binding after.
      let project=kh.keyerProject, bound=kh.keyerDocument
      let measure:MatteMeasuring=keyerMeasureForChecks ?? { p,i in try await MatteMetrics.measure(project:p,itemID:i.itemID,effectID:i.effectID,at:i.at,regions:i.regions) }
      let summary:MatteSummary
      do { summary=try await Task.detached(priority:.userInitiated) { try await measure(project,intent) }.value }
      catch let e as ColorCommandError { throw e }
      catch { throw ColorCommandRouter.mapPlanError(error) }
      if let m=bound.mismatch(live:kh.keyerDocument) { throw ColorCommandError("edit_refused","The project changed while measuring ("+m+"). Measure again.") }
      return try keyerMeasureReply(summary,intent,project)
    case .view(let intent):
      // Viewer only: never an edit, never through any edit door.
      let plane=try keyerPlane(intent.itemID,project:kh.keyerProject)
      kh.keyerSetView(item:intent.itemID,effect:intent.effectID,intent.mode)
      return ["item":intent.itemID.uuidString,"effect":intent.effectID.uuidString,"view":intent.mode.rawValue,"units":KeyerCommandRouter.units,"plane":plane]
    }
  }
  static func keyerPlane(_ item:UUID,project:Project) throws -> [Double] {
    guard let found=TimelineAccess.item(item,in:try Editor.current(project)) else { throw ColorCommandError("unknown_item",item.uuidString) }
    let size=KeyerEdits.plane(item:found,project:project)
    return [Double(size.width),Double(size.height)]
  }
  /// KC-02: `{effect_id, keys: {item: {u, v} | null}, failed?: [item]}`.
  static func keyerSampleReply(_ intent:KeySampleIntent,_ request:KeySampleRequest,before:Project,after:Project) -> [String:Any] {
    var effectID=intent.effectID?.uuidString
    if effectID == nil,let old=try? Editor.current(before),let new=try? Editor.current(after) {
      for id in intent.items.sorted(by:{ $0.uuidString < $1.uuidString }) {
        let known=Set(TimelineAccess.item(id,in:old)?.effects.map(\.id) ?? [])
        if let added=TimelineAccess.item(id,in:new)?.effects.first(where:{ !known.contains($0.id) }) { effectID=added.id.uuidString; break }
      }
    }
    var keys=[String:Any](),failed=[String]()
    for outcome in request.outcomes {
      if let key=outcome.key,key.count == 2 { keys[outcome.itemID.uuidString]=["u":key[0],"v":key[1]] }
      else { keys[outcome.itemID.uuidString]=NSNull(); failed.append(outcome.itemID.uuidString) }
    }
    var reply:[String:Any]=["effect_id":effectID as Any? ?? NSNull(),"keys":keys]
    if !failed.isEmpty { reply["failed"]=failed.sorted() }
    return reply
  }
  /// AB-1: KC-02's `measure_matte` keys exactly, plus `units` and `plane` (from the CAPTURED project).
  static func keyerMeasureReply(_ s:MatteSummary,_ intent:MatteMeasureIntent,_ project:Project) throws -> [String:Any] {
    func n(_ v:Double?) -> Any { v as Any? ?? NSNull() }
    var regions=[String:Any]()
    for (name,r) in s.regions {
      regions[name]=["alpha_mean":n(r.alphaMean),"residual_pct":n(r.residualPct),"hole_pct":n(r.holePct),
        "green_excess_median_before":n(r.greenExcessMedianBefore),"green_excess_median_after":n(r.greenExcessMedianAfter)]
    }
    let key:Any=s.key.flatMap { $0.count == 2 ? ["u":$0[0],"v":$0[1]] as [String:Any] : nil } ?? NSNull()
    return ["transparent_pct":n(s.transparentPct),"opaque_pct":n(s.opaquePct),"mixed_pct":n(s.mixedPct),"boundary_px":n(s.boundaryPx),
      "mean_edge_width_px":n(s.meanEdgeWidthPx),"regions":regions,"key":key,"source":s.source,"media":s.media,
      "units":KeyerCommandRouter.units,"plane":try keyerPlane(intent.itemID,project:project)]
  }
  static let stepThreeCodes:Set<String>=["claude_turn","outside_turn","cant_take_back","stale_turn","history_interference","path_not_allowed",StepThreeStub.notBuilt]
  static func stepThreeContext(host:CommandHost,s3:StepThreeHost?,source:CommandSource) -> StepThreeContext {
    StepThreeContext(project:host.commandProject,selection:host.commandSelection,playhead:host.commandPlayhead,
      sequencePath:host.commandProject.timelineHistory,source:source,host:s3)
  }
  /// WO-08 H8: the step-3 commands. Routers answer with a `StepThreeRoute`; the dispatcher executes it: `.apply`
  /// through the request's one edit door, `.async` awaited like `measure`, `.job` replied at once.
  static func stepThree(_ cmd:String,_ q:[String:Any],host:CommandHost,s3:StepThreeHost?,source:CommandSource,
    apply:(EditOperation) throws -> Void) async throws -> [String:Any] {
    switch cmd {
    case "take_back":
      // Delta 3.5: panel conversations only; an ordinary undo of that conversation's last closed step, when eligible.
      guard let session=source.panelSession else { throw ColorCommandError("cant_take_back","Take back works only from a Claude conversation") }
      guard let s3 else { throw ColorCommandError("not_available","No Claude panel here") }
      return ["undo_title":try s3.s3TakeBack(session:session) as Any? ?? NSNull()]
    case "job_wait","job_status","job_cancel":
      guard let s3 else { throw ColorCommandError("not_available","No background jobs here") }
      guard let text=q["job"] as? String,let job=UUID(uuidString:text) else { throw ColorCommandError("bad_request","job must be a job id") }
      if cmd == "job_cancel" { s3.s3Jobs.cancel(job) }
      var status=s3.s3Jobs.status(job)
      if cmd == "job_wait" {
        let seconds=(q["seconds"] as? NSNumber)?.doubleValue ?? 20
        guard seconds.isFinite,seconds >= 0,seconds <= 120 else { throw ColorCommandError("out_of_bounds","seconds must be 0 to 120 (wait in slices)") }
        status=try await s3.s3Jobs.wait(job,seconds:seconds)
      }
      guard let status else { throw ColorCommandError("unknown_job","No job with that id") }
      return ["job":job.uuidString,"kind":status.kind.rawValue,"label":status.label,"state":status.state.rawValue,
        "progress":status.progress,"message":status.message]
    default:
      guard let router=StepThreeRouters.router(for:cmd) else { throw ColorCommandError("bad_request","Unknown command "+cmd) }
      var route=router.route(q,ctx:stepThreeContext(host:host,s3:s3,source:source))
      while true {
        switch route {
        case .apply(let operation,let reply):
          let before=host.commandProject
          try apply(operation)
          return try EditCommandRouter.committedReply(q,reply:reply,before:before,after:host.commandProject)
        case .reply(let reply): return reply
        case .job(let job,let reply): var r=reply; r["job"]=job.uuidString; return r
        case .error(let code,let message): throw ColorCommandError(code,message)
        case .async(let work): route=try await work()
        }
      }
    }
  }
  /// Check-only (H13): runs on the main actor while a measurement is in flight. Never set by the app.
  public static var measureInFlightHookForChecks:(@MainActor () async -> Void)?
  /// N2-L3-02: with Compare on, the viewer picture uses the swapped conversion (never
  /// saved or exported): report what was measured and say so. Render-source measure is
  /// committed-only and is never relabelled.
  public static func labelCompare(_ summary:inout ScopeSummary,source:String,compare:EffectPayload?) {
    guard source == "viewer",let compare,summary.frame.item != nil,
      summary.frame.conversion.hasPrefix("lut:") || summary.frame.conversion == "eb_exact_v1" else { return }
    switch compare {
    case .conversion: summary.frame.conversion="eb_exact_v1"
    case .customLUT(let ref): summary.frame.conversion="lut:"+ref.digest
    default: return
    }
    summary.validity["frame.conversion"]="compare_active"
  }
  private static func faceMeasureRegion(_ name: String,host: CommandHost,project: Project,time: Time) async throws -> (ScopeRegion,[String:Any]) {
    let sequence=try Editor.current(project)
    let candidates=ColorInspectorActions.items(project:project,selection:host.commandSelection)
    let item=candidates.first(where:{ MotionTime.placement(of:$0.id,in:sequence)?.contains(time) == true })
      ?? FacePrerequisites.items(project).first(where:{ MotionTime.placement(of:$0.id,in:sequence)?.contains(time) == true && $0.hasVideo(in:project) })
    guard let item,let placement=MotionTime.placement(of:item.id,in:sequence),placement.contains(time),let tau=placement.content(at:time) else { throw ColorCommandError("time_outside_item","The time is outside the item") }
    let target: FaceTarget
    if let existing=FacePrerequisites.targets(item).first { target=existing }
    else { target=try await (FaceTargeting.resolverForCommands())(item,tau,nil,project) }
    let lookup=(host as? FaceColorCommandHost)?.faceResources.faceFrame(itemID:item.id,target:target,at:tau) ?? .uncovered
    let frame: FaceFrame
    switch lookup { case .found(let f):frame=f;case .missing(let reason):throw ColorCommandError("no_face_at_time",reason);case .uncovered:throw ColorCommandError("analysis_incomplete","Read the face at this moment first") }
    let box=try FaceRegions.measureBox(region:name,frame:frame)
    let corners=[CGPoint(x:box.minX,y:box.minY),CGPoint(x:box.maxX,y:box.minY),CGPoint(x:box.maxX,y:box.maxY),CGPoint(x:box.minX,y:box.maxY)].map { PlaneMapping.toCanvas($0,item:item,project:project,at:tau) }
    let width=Double(project.settings.width),height=Double(project.settings.height)
    let region=ScopeRegion(x0:max(0,Double(corners.map(\.x).min()!)/width),y0:max(0,Double(corners.map(\.y).min()!)/height),x1:min(1,Double(corners.map(\.x).max()!)/width),y1:min(1,Double(corners.map(\.y).max()!)/height))
    guard region.x1 > region.x0,region.y1 > region.y0 else { throw ColorCommandError("no_face_at_time","The face region is outside the picture") }
    return (region,["region":name,"box":[box.minX,box.minY,box.width,box.height],"target":try JSONSerialization.jsonObject(with:JSONEncoder().encode(target))])
  }
  static func regionValue(_ value:Any?,face: ScopeRegion?=nil) throws -> ScopeRegion? {
    if let name=value as? String,["face","forehead","teeth"].contains(name) {
      guard let face else { throw ColorCommandError("bad_request","A tracked face region needs measure") };return face
    }
    guard let value,!(value is NSNull) else { return nil }
    do { return try JSONDecoder().decode(ScopeRegion.self,from:JSONSerialization.data(withJSONObject:value)) }
    catch { throw ColorCommandError("out_of_bounds","Invalid region box") }
  }
  static func commandTime(_ value:Any?,host:CommandHost) throws -> Time {
    try ColorCommandRouter.time(value,playhead:host.commandPlayhead,rate:host.commandProject.settings.frameRate)
  }
}
