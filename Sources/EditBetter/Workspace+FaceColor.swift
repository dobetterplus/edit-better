import AppKit
import EditBetterCore
import ObjectiveC

private nonisolated(unsafe) var faceWorkspaceStateKey: UInt8=0
@MainActor private final class FaceWorkspaceState: NSObject {
  var token: ColorPlanToken?
  var pick: FacePickMode?
  var demand: FaceDemandLease?
  var subscription: UUID?
  var lastRefresh: Double=0
  var refreshTask: Task<Void,Never>?
  var changes=[FaceDataChange]()
  var services=[UUID:ColorServiceExecutor]()
  var serviceWorkForChecks: ColorServiceWork?
  /// W6: the ONE pending Whiten Teeth request (an identical click while it is pending re-uses it) and its last notice line.
  var teethRequest: ColorPlanIntent?
  var teethLine: String?
  var teethAwaitingOutcome=false
  isolated deinit {
    token?.cancel();demand?.release();refreshTask?.cancel()
    if let subscription { FaceAnalysisQueue.shared.unsubscribe(subscription) }
    services.values.forEach { $0.cancelAll() }
  }
}
extension Workspace {
  private var faceState: FaceWorkspaceState {
    if let state=objc_getAssociatedObject(self,&faceWorkspaceStateKey) as? FaceWorkspaceState { return state }
    let state=FaceWorkspaceState()
    objc_setAssociatedObject(self,&faceWorkspaceStateKey,state,.OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    return state
  }
  private var existingFaceState: FaceWorkspaceState? { objc_getAssociatedObject(self,&faceWorkspaceStateKey) as? FaceWorkspaceState }
  var facePlanInFlight: Bool { existingFaceState?.token != nil }
  var faceArmedPick: FacePickMode? { existingFaceState?.pick }
  // SELFTEST HOOK: window-free ebcheck probe of the real owner table.
  var faceServiceOwnerCountForChecks: Int { existingFaceState?.services.count ?? 0 }
  var faceServiceWorkForChecks: ColorServiceWork? {
    get { existingFaceState?.serviceWorkForChecks }
    set { faceState.serviceWorkForChecks=newValue }
  }
  func faceWaitForServiceForChecks(_ id: UUID) async { _=await existingFaceState?.services[id]?.waitForService(id) }
  func faceReleaseDocument() {
    guard let state=existingFaceState else { return }
    state.services.values.forEach { $0.cancelAll() };state.services.removeAll()
    state.token?.cancel();state.token=nil;state.pick=nil
    state.demand?.release();state.demand=nil
    if let subscription=state.subscription { FaceAnalysisQueue.shared.unsubscribe(subscription);state.subscription=nil }
    state.refreshTask?.cancel();state.refreshTask=nil
    objc_setAssociatedObject(self,&faceWorkspaceStateKey,nil,.OBJC_ASSOCIATION_RETAIN_NONATOMIC)
  }
  func faceCancelPlan() { existingFaceState?.token?.cancel();existingFaceState?.token=nil;existingFaceState?.pick=nil }
  func faceDemandChanged(from: Project,to: Project) {
    // Opening or editing a project warms Final Cut's teeth model in the background (once), so the first Whiten Teeth
    // click does not wait on a model load.
    FinalCutTeeth.warm()
    let before=FacePrerequisites.demands(from),after=FacePrerequisites.demands(to)
    guard before != after else { return }
    // A pending Whiten Teeth request re-checks its row on every demand change (Undo, a deleted clip).
    if after.isEmpty { existingFaceState?.demand?.release();existingFaceState?.demand=nil;faceTeethProgressChanged(force:true);return }
    let state=faceState
    if let lease=state.demand { lease.replace(demands:after) } else { state.demand=FaceAnalysisQueue.shared.lease(consumer:.document,demands:after) }
    if state.subscription == nil {
      state.subscription=FaceAnalysisQueue.shared.subscribe { [weak self] changes in self?.faceDataChanged(changes) }
    }
    faceTeethProgressChanged(force:true)
  }
  /// W6: owner of the pending Whiten Teeth request. Setting one also makes sure the existing face-data subscription is
  /// live, so the request's "Reading teeth… N %" notice follows real landings (the row's own demand has no lease yet).
  var faceTeethRequest: ColorPlanIntent? {
    get { existingFaceState?.teethRequest }
    set {
      let state=faceState;state.teethRequest=newValue;state.teethLine=nil;state.teethAwaitingOutcome = newValue != nil
      if newValue != nil,state.subscription == nil {
        state.subscription=FaceAnalysisQueue.shared.subscribe { [weak self] changes in self?.faceDataChanged(changes) }
      }
    }
  }
  var faceTeethAwaitingOutcome: Bool { get { existingFaceState?.teethAwaitingOutcome ?? false } set { faceState.teethAwaitingOutcome=newValue } }
  var faceTeethLine: String? { get { existingFaceState?.teethLine } set { faceState.teethLine=newValue } }
  func faceDataChanged(_ changes: [FaceDataChange]) {
    if existingFaceState?.teethRequest != nil { faceTeethProgressChanged() }
    let keys=lutResources.faces.keys
    let relevant=changes.filter { keys.contains($0.key) }
    guard !relevant.isEmpty else { return }
    let state=faceState,now=ProcessInfo.processInfo.systemUptime
    state.changes.append(contentsOf:relevant)
    guard state.refreshTask == nil else { return }
    let delay=max(0,0.25-(now-state.lastRefresh))
    state.refreshTask=Task { [weak self,weak state] in
      if delay > 0 { do { try await Task.sleep(for:.seconds(delay)) } catch { return } }
      guard let self,let state,!Task.isCancelled else { return }
      let pending=state.changes;state.changes.removeAll();state.lastRefresh=ProcessInfo.processInfo.systemUptime
      self.lutResources=self.lutResources.replacing(faces:self.lutResources.liveFaces())
      do {
        let mapped=try pending.flatMap { try FaceRangeMapping.sequenceRanges($0,project:self.project,sequencePath:self.project.timelineHistory) }
        if self.project.timelineHistory.isEmpty, mapped.contains(where: { r in
          self.renderUI.spans.contains { $0.state == .rendered && $0.start < r.upperBound && r.lowerBound < $0.end }
        }) { self.rebuild(preserve: true) }
        if let skimmer=self.skimRenderer { await skimmer.invalidate(ranges:mapped,belowFaceGeneration:pending.map(\.generation).max() ?? 0) }
        guard !Task.isCancelled else { return }
        if let displayed=self.displayedFrame,displayed.faceStatus?.final != true,mapped.contains(where:{ $0.contains(displayed.time) }) {
          self.colorPreviewChanged()
        }
      } catch { self.faceStatus(String(describing:error)) }
      state.refreshTask=nil
      if !state.changes.isEmpty { let more=state.changes;state.changes.removeAll();self.faceDataChanged(more) }
    }
  }
  // SELFTEST HOOK (WO09S0BSelfTest APP-MAP-INVAL, inspection F3): the throttled face refresh in flight, read-only, so a check
  // waits for the drain itself instead of racing the 250 ms throttle with a fixed sleep.
  var faceRefreshTaskForChecks: Task<Void,Never>? { existingFaceState?.refreshTask }
}
extension Workspace: FaceColorHost {
  var faceProject: Project { editor.project }
  var faceDocument: DocumentBinding { .init(generation:documentGeneration,revision:editor.revision,sequencePath:editor.project.timelineHistory) }
  var faceSelection: Set<UUID> { selection }
  var facePlayhead: Time { playhead }
  var faceSequencePath: [UUID] { editor.project.timelineHistory }
  var facePreviewGateOpen: Bool { mutationsAllowed && commandBusyReason == nil && !facePlanInFlight && faceArmedPick == nil }
  var faceViewerPictureRect: CGRect { viewerPictureRect }
  var faceResources: FaceResources { lutResources.faces }
  var faceDisplayedStatus: FaceFrameStatus? { displayedFrame?.faceStatus }
  func facePlanBegan(_ token: ColorPlanToken) { faceState.token?.cancel();faceState.token=token }
  func facePlanEnded(_ token: ColorPlanToken) { if existingFaceState?.token === token { existingFaceState?.token=nil } }
  func faceApply(_ op: EditOperation) throws { try applyReporting(op) }
  func facePreviewChanged() { colorPreviewChanged() }
  func faceStatus(_ message: String) {
    // Selection and the first plan's added notice cannot steal a whole-clip read's progress.
    if faceTeethRequest != nil, (message.hasPrefix("Face:") || message.hasPrefix("Whiten Teeth added")) {
      if message.hasPrefix("Whiten Teeth added") { faceTeethAwaitingOutcome=false }
      faceTeethProgressChanged(force:true);return
    }
    motionStatus(message)
  }
  func facePlan(_ intent: ColorPlanIntent) async -> ColorPlanOutcome {
    // HOOK H1 (pair-3 foreman, L5b): a nil time means the playhead only for kinds that don't measure; Match / Re-match /
    // Balance keep nil so B21 measures each piece's middle frame (Clip › Balance outside the selected clip never refuses).
    // B13a (Chris 10/18): and only when the playhead is inside EVERY item; otherwise nil stays nil, so each piece is planned at
    // its own first frame (NB4-21's rule) instead of all 38 refusing because the playhead sits in one of them.
    let requested=intent
    var intent=intent
    let sequence=try? Editor.current(editor.project)
    let inside=sequence.map { seq in intent.items.allSatisfy { MotionTime.placement(of:$0,in:seq)?.contains(facePlayhead) == true } } ?? false
    if intent.requestedTime == nil, L5BFault.on("h1-fill-all") || (!ColorPlanning.measuresMiddle(intent.kind) && inside) { intent.requestedTime=facePlayhead }
    let before=editor.project
    let outcome=await ColorPlanRunner.run(intent,host:self,door:faceApply,gate:{ mutationsAllowed ? nil : "read_only" },
      targeting:FaceTargeting.resolverForCommands())
    if case .applied=outcome { faceOpenAddedEditor(items:intent.items,before:before) }
    // An applied row keeps the request alive until all its teeth blocks land.
    if faceTeethRequest == requested {
      switch outcome {
      case .applied: break // Its added status publishes progress, or the final done line.
      default: faceTeethRequest=nil
      }
    }
    if case .whitenTeeth = intent.kind {
      switch outcome {
      case .applied:
        FaceColorMenu.log("FACE ROW ADDED whiten_teeth item=\(intent.items.map(\.uuidString).sorted().joined(separator:","))")
      default:
        FaceColorMenu.log("FACE ROW REFUSED whiten_teeth: \(FaceColorMenu.statusText(outcome,label:"Whiten Teeth") ?? FaceColorMenu.genericText)")
      }
    }
    return outcome
  }
  func faceService(_ intent: ColorServiceIntent) async -> ColorServiceReply {
    switch intent {
    case .serviceState(let id),.cancelService(let id):
      guard let state=existingFaceState,let service=state.services[id] else { return .error(EditError.invalid("unknown_service")) }
      let reply=await service.execute(intent)
      if let status=reply.fields["state"] as? String,["done","cancelled","failed"].contains(status) { state.services[id]=nil }
      return reply
    default:
      let state=faceState,owner=UUID()
      let service=ColorServiceExecutor(project:editor.project,package:commandPackage,work:state.serviceWorkForChecks ?? ColorServiceWork())
      // Own even a synchronous save before its await; close can cancel it before its id/reply exists.
      state.services[owner]=service
      let reply=await service.execute(intent)
      state.services[owner]=nil
      guard existingFaceState === state else { service.cancelAll();return .error(CancellationError()) }
      if let text=reply.fields["service_id"] as? String,let id=UUID(uuidString:text) { state.services[id]=service }
      return reply
    }
  }
  func faceSetMaskView(item: UUID,effect: UUID,_ on: Bool) { FaceMaskViewStore.shared.set(on ? .tint : .off,itemID:item,effectID:effect);facePreviewChanged() }
  @discardableResult func faceArmBlemish(item: UUID,effectID: UUID?,spotID: UUID?) -> Bool { root.viewer.faceOverlay.armBlemish(item:item,effectID:effectID,spotID:spotID) }
  func faceArmPick(_ mode: FacePickMode) { if root.viewer.faceOverlay.armPick(mode) { faceState.pick=mode } }
}
