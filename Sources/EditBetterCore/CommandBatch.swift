import Foundation

public protocol BatchChildRouting {
  func names() -> Set<String>
  @MainActor func route(_ child: [String: Any], trial: Project, context: BatchContext) throws -> BatchChildRoute
}
public enum BatchChildRoute {
  case apply(EditOperation)
  case sample(KeySampleIntent)
  case plan(ColorPlanIntent)
  case refuse(code: String, message: String)
}
public struct BatchContext: Sendable {
  public var selection: Set<UUID>
  public var playhead: Time, editTarget: Time
  public var selectedEdge: TimelineHit
  public var sequencePath: [UUID]
  public var source: CommandSource
  public init(selection: Set<UUID>, playhead: Time, editTarget: Time, selectedEdge: TimelineHit, sequencePath: [UUID], source: CommandSource) {
    self.selection=selection;self.playhead=playhead;self.editTarget=editTarget;self.selectedEdge=selectedEdge;self.sequencePath=sequencePath;self.source=source
  }
}
public struct BatchPlan {
  public let operation: EditOperation
  public let committed: Bool
  public init(operation: EditOperation, committed: Bool) { self.operation=operation;self.committed=committed }
}
public struct BatchChildFailure: Error, CustomStringConvertible {
  /// Zero-based index; S0-B maps this typed failure into the socket reply.
  public let childIndex: Int
  public let code: String, message: String
  /// WO-07 S0-B (FR-2): the child's original error (nil when the planner made the failure itself), so the dispatcher
  /// replies exactly what the old recursive branch replied; `sampled` = raised inside the `.sample` branch (sampling or
  /// its binding check), planned face children also use this asynchronous failure path.
  public let inner: (any Error)?
  public let sampled: Bool
  public init(childIndex: Int, code: String, message: String, inner: (any Error)? = nil, sampled: Bool = false) {
    self.childIndex=childIndex;self.code=code;self.message=message;self.inner=inner;self.sampled=sampled
  }
  public var description: String { "batch_child_failed: child \(childIndex): \(code): \(message)" }
}
public struct ClosureBatchChildRouting: BatchChildRouting {
  private let claimedNames: Set<String>
  private let body: ([String: Any], Project) throws -> EditOperation?
  public init(names: Set<String> = ["*"], _ body: @escaping ([String: Any], Project) throws -> EditOperation?) { claimedNames=names;self.body=body }
  public func names() -> Set<String> { claimedNames }
  @MainActor fileprivate func optionalRoute(_ child: [String: Any], trial: Project) throws -> BatchChildRoute? { try body(child,trial).map(BatchChildRoute.apply) }
  @MainActor public func route(_ child: [String: Any], trial: Project, context: BatchContext) throws -> BatchChildRoute {
    try optionalRoute(child,trial:trial) ?? .refuse(code:"unknown_command",message:"Unknown batch child")
  }
}
public struct KitBatchChildRouting: BatchChildRouting {
  private let selection: Set<UUID>?
  private let editTarget: Time?
  private let selectedEdge: TimelineHit?
  public init(selection: Set<UUID>? = nil, editTarget: Time? = nil, selectedEdge: TimelineHit? = nil) {
    self.selection=selection;self.editTarget=editTarget;self.selectedEdge=selectedEdge
  }
  public func names() -> Set<String> { KitCommandRouter.names }
  @MainActor public func route(_ child: [String: Any], trial: Project, context: BatchContext) throws -> BatchChildRoute {
    .apply(try KitCommandRouter.batchExternal(child,project:trial,selection:selection ?? context.selection,editTarget:editTarget ?? context.editTarget,sequencePath:trial.timelineHistory,selectedEdge:selectedEdge ?? context.selectedEdge) ?? .batch([]))
  }
}
public struct StepThreeBatchChildRouting: BatchChildRouting {
  private let claimedNames: Set<String>
  private let routing: @MainActor ([String: Any], StepThreeContext) -> StepThreeRoute
  private weak var host: (any StepThreeHost)?
  @MainActor public init(host: (any StepThreeHost)? = nil) {
    self.host=host;claimedNames=StepThreeRouters.all.reduce([]) { $0.union($1.names) }
    routing={ child,ctx in
      guard let name=child["cmd"] as? String,let router=StepThreeRouters.router(for:name) else { return .error(code:"unknown_command",message:"Unknown step-three child") }
      return router.route(child,ctx:ctx)
    }
  }
  public init(names: Set<String>, route: @escaping @MainActor ([String: Any], StepThreeContext) -> StepThreeRoute) { claimedNames=names;routing=route;host=nil }
  public func names() -> Set<String> { claimedNames }
  @MainActor public func route(_ child: [String: Any], trial: Project, context: BatchContext) throws -> BatchChildRoute {
    let ctx=StepThreeContext(project:trial,selection:context.selection,playhead:context.playhead,sequencePath:trial.timelineHistory,source:context.source,host:host)
    switch routing(child,ctx) {
    case .apply(let operation,_): return .apply(operation)
    case .error(let code,let message): return .refuse(code:code,message:message)
    default: return .refuse(code:"not_batchable",message:"Only edit commands can be batched: "+(child["cmd"] as? String ?? ""))
    }
  }
}
public struct MotionBatchChildRouting: BatchChildRouting {
  private let selection: Set<UUID>?
  private let playhead: Time?
  public init(selection: Set<UUID>? = nil, playhead: Time? = nil) { self.selection=selection;self.playhead=playhead }
  public func names() -> Set<String> { MotionCommandRouter.names }
  @MainActor public func route(_ child: [String: Any], trial: Project, context: BatchContext) throws -> BatchChildRoute {
    switch MotionCommandRouter.routeBatchChild(child,project:trial,selection:selection ?? context.selection,playhead:playhead ?? context.playhead,sequencePath:trial.timelineHistory) {
    case .apply(let operation,_): return .apply(operation)
    case .error(let code,let message): return .refuse(code:code,message:message)
    case .reply: return .refuse(code:"bad_request",message:"Only edit commands can be batched: "+(child["cmd"] as? String ?? ""))
    }
  }
}
public struct KeyerBatchChildRouting: BatchChildRouting {
  public let document: DocumentBinding
  private let routing: @MainActor ([String: Any], KeyerCommandContext) -> KeyerRoute
  // A check injects a tripwire; this synchronous adapter must never invoke measurement.
  private let measureForChecks: (@MainActor (MatteMeasureIntent) async throws -> MatteSummary)?
  public init(document: DocumentBinding, route: @escaping @MainActor ([String: Any], KeyerCommandContext) -> KeyerRoute = KeyerCommandRouter.route, measureForChecks: (@MainActor (MatteMeasureIntent) async throws -> MatteSummary)? = nil) { self.document=document;routing=route;self.measureForChecks=measureForChecks }
  public func names() -> Set<String> { KeyerCommandRouter.names.union(["add_effect"]) }
  fileprivate func claims(_ child: [String: Any]) -> Bool {
    guard let name=child["cmd"] as? String else { return false }
    return KeyerCommandRouter.names.contains(name) || (name == "add_effect" && ["keyer","matte"].contains(child["kind"] as? String ?? ""))
  }
  @MainActor public func route(_ child: [String: Any], trial: Project, context: BatchContext) throws -> BatchChildRoute {
    let ctx=KeyerCommandContext(project:trial,selection:context.selection,playhead:context.playhead,sequencePath:trial.timelineHistory,source:context.source,document:document)
    // The synchronous matte edit needs no sample and never visits the unfilled router.
    if child["cmd"] as? String == "add_effect",child["kind"] as? String == "matte" {
      let items=try ColorCommandRouter.targets(child,project:trial,selection:context.selection)
      return .apply(try KeyerEdits.addMatte(items:items,project:trial,shape:child["shape"] as? String ?? "rectangle"))
    }
    switch routing(child,ctx) {
    case .apply(let operation,_): return .apply(operation)
    case .sample(let intent): return .sample(intent)
    case .error(let code,let message): return .refuse(code:code,message:message)
    case .reply,.measure,.view: return .refuse(code:"not_batchable",message:"Only edit commands can be batched: "+(child["cmd"] as? String ?? ""))
    }
  }
}
public struct FaceBatchChildRouting: BatchChildRouting {
  public let document: DocumentBinding
  private let routing: @MainActor ([String:Any],FaceColorCommandContext) -> FaceColorRoute
  public init(document: DocumentBinding,route: @escaping @MainActor ([String:Any],FaceColorCommandContext) -> FaceColorRoute = FaceColorCommandRouter.route) { self.document=document;self.routing=route }
  public func names() -> Set<String> { FaceColorCommandRouter.names.union(["add_mask"]) }
  fileprivate func claims(_ child: [String:Any]) -> Bool {
    let name=child["cmd"] as? String ?? ""
    return FaceColorCommandRouter.names.contains(name) || (name == "add_mask" && ["face","color"].contains(child["shape"] as? String ?? ""))
  }
  @MainActor public func route(_ child: [String:Any],trial: Project,context: BatchContext) throws -> BatchChildRoute {
    let ctx=FaceColorCommandContext(project:trial,selection:context.selection,playhead:context.playhead,sequencePath:trial.timelineHistory,document:document,source:context.source)
    switch routing(child,ctx) {
    case .apply(let op,_):return .apply(op)
    case .plan(let intent):return .plan(intent)
    case .error(let code,let message):return .refuse(code:code,message:message)
    case .service:return .refuse(code:"batch_child_failed",message:"Services cannot be batched")
    case .reply:return .refuse(code:"batch_child_failed",message:"Only edit commands can be batched")
    }
  }
}
public struct ColorBatchChildRouting: BatchChildRouting {
  private let lutLookup: (String) -> LUTReference?
  public init(lutLookup: @escaping (String) -> LUTReference? = { _ in nil }) { self.lutLookup=lutLookup }
  public func names() -> Set<String> { Set(CommandKeys.color.keys).subtracting(["batch"]) }
  @MainActor public func route(_ child: [String: Any], trial: Project, context: BatchContext) throws -> BatchChildRoute {
    // Direct synchronous callers can still classify an unsampled keyer.
    if child["cmd"] as? String == "add_effect",child["kind"] as? String == "keyer" {
      return .sample(KeySampleIntent(purpose:.add,items:try ColorCommandRouter.targets(child,project:trial,selection:context.selection)))
    }
    if child["cmd"] as? String == "add_effect",child["kind"] as? String == "matte" {
      return .apply(try KeyerEdits.addMatte(items:ColorCommandRouter.targets(child,project:trial,selection:context.selection),project:trial,shape:child["shape"] as? String ?? "rectangle"))
    }
    return .apply(try ColorCommandRouter.plan(child,project:trial,selection:context.selection,lutLookup:lutLookup).operation)
  }
}
@MainActor public enum CommandBatchPlanner {
  private static func children(_ q: [String: Any]) throws -> (String,[[String:Any]]) {
    guard q["cmd"] as? String == "batch",let name=q["name"] as? String,!name.isEmpty,
      let children=q["commands"] as? [[String:Any]],children.count <= 1000 else { throw ColorCommandError("bad_request","Batch needs a name and command array (maximum 1000)") }
    return (name,children)
  }
  private static func route(_ child: [String: Any],trial: Project,context: BatchContext,table: [any BatchChildRouting]) throws -> BatchChildRoute {
    guard let name=child["cmd"] as? String else { throw ColorCommandError("bad_request","Missing cmd") }
    guard name != "batch" else { throw ColorCommandError("bad_request","Nested batches are not supported") }
    for router in table where router.names().contains(name) || router.names().contains("*") {
      if let keyer=router as? KeyerBatchChildRouting,!keyer.claims(child) { continue }
      if let face=router as? FaceBatchChildRouting,!face.claims(child) { continue }
      if let closure=router as? ClosureBatchChildRouting {
        if let result=try closure.optionalRoute(child,trial:trial) { return result };continue
      }
      return try router.route(child,trial:trial,context:context)
    }
    // S0-B fix round 1 (P1-a): a child no router claims takes the colour path, exactly as the old recursive branch did
    // (base d402960: `build(child)`; e.g. `not_video` on an empty selection), dispatch and direct paths, dry run included.
    if let color=table.last(where:{ $0 is ColorBatchChildRouting }) { return try color.route(child,trial:trial,context:context) }
    throw ColorCommandError("unknown_command","Unknown batch child: "+name)
  }
  private static func failure(_ error: Error,index: Int,sampled: Bool = false) -> BatchChildFailure {
    if let e=error as? ColorCommandError { return .init(childIndex:index,code:e.code,message:e.message,inner:error,sampled:sampled) }
    // S0-C2 inspection MED-2: a cancelled task and a not-built stub keep their own codes (typed, never a substring guess).
    if error is CancellationError { return .init(childIndex:index,code:"sampling_cancelled",message:"Sampling cancelled: the project changed.",inner:error,sampled:sampled) }
    if case EditError.invalid(let m)=error,m == "not_built" { return .init(childIndex:index,code:"not_built",message:String(describing:error),inner:error,sampled:sampled) }
    let message=String(describing:error)
    // Builders throw EditError; preserve its explicit refusal rather than a generic batch code.
    let code=message.contains("media_offline") ? "media_offline" : message.contains("time_outside_item") ? "time_outside_item" : "out_of_bounds"
    return .init(childIndex:index,code:code,message:message,inner:error,sampled:sampled)
  }
  public static func plan(_ request: [String: Any], project: Project, document: DocumentBinding, source: HistorySource, context: BatchContext,
    table: [any BatchChildRouting], probe: KeySourceProbing = KeySourceProbe.frame,
    liveDocument: @MainActor () -> DocumentBinding, commit: ((EditOperation) throws -> Void)?, targeting: FaceTargeting.Resolve = FaceTargeting.resolve) async throws -> BatchPlan {
    let (name,children)=try children(request)
    var trial=try Editor(project),operations=[EditOperation]()
    for (index,child) in children.enumerated() {
      var sampling=false
      do {
        let operation: EditOperation
        switch try route(child,trial:trial.project,context:context,table:table) {
        case .apply(let op): operation=op
        case .refuse(let code,let message): throw ColorCommandError(code,message)
        case .plan(let intent):
          sampling=true
          let snapshot=trial.project
          let (op,capture)=try await ColorPlanning.plan(intent,project:snapshot,document:document,targeting:targeting)
          guard ColorPlanBinding.mismatch(capture,document:nil,project:snapshot) == nil else { throw ColorCommandError("plan_cancelled",ColorPlanning.cancelledText) }
          sampling=false
          operation=op
        case .sample(let intent):
          sampling=true
          let snapshot=trial.project
          let (op,capture)=try await KeySampling.plan(intent,project:snapshot,document:document,source:source,probe:probe,playhead:context.playhead)
          guard KeySampleBinding.mismatch(capture,document:nil,project:snapshot) == nil else { throw ColorCommandError("sampling_cancelled","Sampling cancelled: the project changed.") }
          sampling=false
          operation=op
        }
        try trial.apply(operation);operations.append(operation)
      } catch { throw failure(error,index:index,sampled:sampling) }
    }
    // S0-C2 inspection MED-2: a cancelled task commits nothing.
    do { try Task.checkCancellation() } catch { throw ColorCommandError("sampling_cancelled","Sampling cancelled: the project changed.") }
    guard document.mismatch(live:liveDocument()) == nil else { throw ColorCommandError("sampling_cancelled","Sampling cancelled: the project changed.") }
    let operation=EditOperation.named(name,.batch(operations))
    let shouldCommit=request["dry_run"] as? Bool != true && commit != nil
    if shouldCommit { try commit?(operation) }
    return BatchPlan(operation:operation,committed:shouldCommit)
  }
  public static func planSynchronous(_ request: [String: Any], project: Project, context: BatchContext, table: [any BatchChildRouting]) throws -> EditOperation {
    let (name,children)=try children(request)
    var trial=try Editor(project),operations=[EditOperation]()
    for (index,child) in children.enumerated() {
      do {
        switch try route(child,trial:trial.project,context:context,table:table) {
        case .apply(let op): try trial.apply(op);operations.append(op)
        case .plan: throw ColorCommandError("batch_child_failed","needs measuring; send it through the socket batch")
        case .sample: throw ColorCommandError("needs_sampling","This batch child needs asynchronous key sampling")
        case .refuse(let code,let message): throw ColorCommandError(code,message)
        }
      } catch { throw failure(error,index:index) }
    }
    return .named(name,.batch(operations))
  }
}
