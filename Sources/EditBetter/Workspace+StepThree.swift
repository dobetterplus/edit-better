import AppKit
import CoreImage
import EditBetterCore

// WO-08 step 0 part B (S0-B; FROZEN after merge): the app's step-3 door. `StepThreeHost` conformance, the turn
// (TU-01..05 over S0-C's `ClaudeTurnState` + the `Editor` lock), `JobCommitHost`, the installable panel hooks
// (delta §1.4, review #3), and the Claude slot install (LP-H1). No lane re-declares a `StepThreeHost` member; lane 1's
// `ClaudePanel` installs the hook bodies when its view is created.

/// Installable closures (lane 1 fills them). `open` = show these referenced clips in the conversation; `focusInput`
/// = make the panel's text input first responder; `turnChanged` = a turn began, changed or ended.
@MainActor final class StepThreePanelHooks {
  var open: ((Set<UUID>?) -> Void)?
  var focusInput: (() -> Void)?
  var turnChanged: (() -> Void)?
}

/// The workspace's step-3 runtime state (stored on `Workspace` as one `let`).
@MainActor final class StepThreeState {
  /// The document's turns (Core: S0-C's `ClaudeTurnState` + the Editor lock; the owner token never leaves it).
  let turns = StepThreeTurns()
  let jobs = JobCenter()
  var configured = false
  var graphicPreview: GraphicPreviewCoordinator?
}

extension Workspace: StepThreeTurnDocument {
  var turnEditor: Editor { get { editor } set { editor = newValue } }
  var turnDocumentGeneration: UInt64 { UInt64(documentGeneration) }
}

extension Workspace: StepThreeHost {
  var s3Project: Project { editor.project }
  var s3Package: URL? { package }
  var s3Library: URL? { LibraryLocator.shared.location }
  var s3Selection: Set<UUID> { selection }
  var s3Playhead: Time { playhead }
  var s3SequencePath: [UUID] { editor.project.timelineHistory }
  var s3Jobs: JobCenter {
    if !stepThreeState.configured { stepThreeState.jobs.configure(host: self); stepThreeState.configured = true }
    return stepThreeState.jobs
  }
  var s3TurnSession: UUID? { stepThreeState.turns.session }
  var s3TurnHoldsGate: Bool { editor.historyOwner != nil }

  func s3Apply(_ op: EditOperation, source: CommandSource) throws {
    guard let session = source.panelSession else { try applyReporting(op); return }
    try claudePanel?.session.masterWillApply(session: session)
    let wasLocked = editor.historyOwner != nil
    try stepThreeState.turns.apply(op, session: session, document: self)
    claudePanel?.session.masterApplied(session: session)
    if !wasLocked && editor.historyOwner != nil { root.claudeWorkingBanner(true) }
    panelHooks.turnChanged?()
  }
  func s3ApplyAnalysis(_ op: EditOperation) throws {
    guard op.historyless else { throw EditError.invalid("Only analysis results can be applied without a step") }
    try editor.apply(op)
    claudePanel?.session.masterAnalysisChanged()
    root.refresh()
  }
  func s3Import(_ url: URL, purpose: PathPurpose) async throws -> Asset {
    try PathPolicy.current(project: editor.project, package: package).check(url, for: purpose)
    return try await MediaImporter.importAsset(at: url, into: package)
  }
  func s3Render(project: Project, at time: Time, maxEdge: Int, captions: Bool) async throws -> CGImage {
    var picture = project
    if !captions { picture.captions = nil }
    let resources = RenderResources.capture(picture, package: package)
    let built = try await CompositionBuilder().build(picture, sequencePath: picture.timelineHistory, media: .original, resources: resources, previewPolicy: .committedOnly)
    let frame = try await HeadlessFrameRenderer(built).presentationFrame(at: time)
    let image = frame.image
    let longest = max(image.width, image.height)
    guard maxEdge > 0, longest > maxEdge else { return image }
    let scale = CGFloat(maxEdge) / CGFloat(longest)
    let scaled = CIImage(cgImage: image).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    guard let out = CIContext().createCGImage(scaled, from: scaled.extent.integral) else { throw EditError.invalid("look render failed") }
    return out
  }
  func s3TurnBegin(session: UUID, request: String) throws {
    try stepThreeState.turns.begin(session: session, request: request)
    panelHooks.turnChanged?()
  }
  @discardableResult func s3TurnEnd(session: UUID, stopped: Bool) async -> String? {
    guard stepThreeState.turns.session == session else { return nil }
    let jobs = s3Jobs
    if stopped { jobs.cancel(turn: session) }
    else { await settleTurnJobs(session) }
    return closeOpenTurn(session: session, stopped: stopped)
  }
  /// How long a FINISHED but uncommitted job of the turn may wait for its lane's commit before turn end drops it.
  /// Source: a lane commits from `JobCenter.wait`, whose poll is 20 ms (Jobs.swift); the hidden-app check measures the
  /// completed→committed latency (TU-03 line, printed) and requires it under this mark; margin = 250 / 20 = 12.5x the poll.
  static let finishedJobCommitGrace: Duration = .milliseconds(250)
  /// TU-03 (fix round 1, HIGH): a turn never closes with a pending mutating job ("Finishing Claude's render…"; Esc still
  /// stops). Every pass SLEEPS (a real suspension, so Stop, the UI and the jobs' own main-actor work keep running): a
  /// queued/running job is waited for; a job that finished but was never committed gets `finishedJobCommitGrace`, then
  /// is cancelled (its binding then refuses any late commit), so a completed-uncommitted job can't hold the turn open.
  /// Stop (the session changes) or a cancelled task ends the wait at once.
  private func settleTurnJobs(_ session: UUID) async {
    let jobs = s3Jobs
    var finishedSince: ContinuousClock.Instant?
    while stepThreeState.turns.session == session, !Task.isCancelled {
      let pending = jobs.pending(turn: session)
      if pending.isEmpty { return }
      let running = pending.contains { id in jobs.status(id).map { [.queued, .running, .waiting].contains($0.state) } ?? false }
      if running { finishedSince = nil }
      else if let since = finishedSince, ContinuousClock.now - since >= Self.finishedJobCommitGrace {
        for id in pending where jobs.status(id)?.state == .completed {
          NSLog("Edit Better: Claude's turn ended; finished job %@ was never applied (dropped)", id.uuidString)
          jobs.cancel(id)
        }
        return
      } else if finishedSince == nil { finishedSince = .now }
      do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
    }
  }
  /// Every CONFIRMED quit stops the jobs (S0-C hook: no job commits after quit), on both paths: the immediate reply
  /// (AppDelegate.applicationShouldTerminate) and the deferred one after an export was cancelled (.terminateLater).
  /// A cancelled quit keeps them running (fix round 1, MED).
  func quitDecided(_ confirmed: Bool) { if confirmed { s3Jobs.shutdown(); TranscriptionService.stopAllForQuit() } }   // WO-08 L2-B fix 1: transcriptions stopped + job folders gone before exit (bounded 5 s)
  /// The .terminateLater half of `quit()` (the export finished cancelling): ask again, settle the jobs, answer AppKit.
  /// `decide`/`reply` default to the real quit and NSApp's reply (the hidden-app check passes its own sinks).
  func finishDeferredQuit(decide: (() -> NSApplication.TerminateReply)? = nil,
    reply: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }) {
    let allowed = (decide ?? { self.quit() })() == .terminateNow
    print("QUIT deferred reply=\(allowed)"); fflush(nil)
    quitDecided(allowed)
    reply(allowed)
  }
  /// Synchronous close (Stop, quit, document close): cancels the turn's jobs first, then ONE step or none.
  @discardableResult func closeOpenTurn(session: UUID? = nil, stopped: Bool) -> String? {
    guard let open = stepThreeState.turns.session, session == nil || open == session else { return nil }
    if stopped { s3Jobs.cancel(turn: open) }
    let outcome: TurnOutcome?
    do { outcome = try stepThreeState.turns.close(session: open, stopped: stopped, document: self) }
    catch { notice(error); return nil }   // history_interference: the lock is kept and the status says so (S0-C)
    root.claudeWorkingBanner(false)
    s3Jobs.resumeWaitingCommits()
    if let outcome, outcome != .none { dirty = true; rebuild() }
    root.refresh(); updateStatus()
    panelHooks.turnChanged?()
    if case .step(let title)? = outcome { return title }
    return nil
  }
  func s3TurnHistory(redo: Bool, session: UUID) throws -> String? {
    let title = try stepThreeState.turns.history(redo: redo, session: session, document: self)
    historyMovedRefresh()
    return title
  }
  func s3TakeBack(session: UUID) throws -> String? {
    let title = try stepThreeState.turns.takeBack(session: session, document: self)
    historyMovedRefresh()
    return title
  }
  /// What Edit › Undo does around `editor.undo()` (Workspace.command .undo), for the panel's history moves.
  private func historyMovedRefresh() {
    finishVolume(commit: false); cancelMotionPreview(); cancelKitPreview()
    viewport.modelOrSizeChanged(); lutRevision &+= 1
    audioSkimmer.configure(project: project, media: motionMedia)
    startProxies(); try? alignWorkspaceGrid()
    dirty = true; root.refresh(); showTimeline(rebuildNow: false); rebuild()
  }
  func s3CaptionsChanged() { root.layoutCaptionStrip(); rebuild() }
  func s3NotesChanged() { root.viewer.noteOverlay.needsDisplay = true; root.ruler.needsDisplay = true }
  func s3ArmNote() { root.viewer.noteOverlay.arm() }
  func s3Status(_ message: String) { motionStatus(message) }
  /// Delta §1.4 frozen body (C2 path (a)): show the pane (no timeline hand-off on this path), hand the items to the
  /// panel, focus its input SYNCHRONOUSLY so an already-visible panel is focused too.
  func s3OpenPanel(referencing items: Set<UUID>?) {
    root.showLowerPane(.claude)
    panelHooks.open?(items)
    panelHooks.focusInput?()
  }
  /// LP-H1, at set-up: the Claude slot shows lane 1's panel view (the step-0 stub until lane 1 merges).
  func installClaudePanel() {
    let panel = ClaudePanel(workspace: self)
    root.lowerRightPane.claudeSlot.install(panel)
    root.lowerRightPane.installClaudeHeaderControls(model: panel.modelPopup, new: panel.newButton)
  }
}

extension Workspace: JobCommitHost {
  var jobDocumentGeneration: UInt64 { UInt64(documentGeneration) }
  var jobProject: Project { editor.project }
  func jobOwner(turn session: UUID) -> HistoryOwner? { stepThreeState.turns.owner(for: session) }
  func jobHistoryPermits(_ source: HistorySource) -> Bool { editor.permits(source) }
  func jobApply(_ operation: EditOperation, source: HistorySource) throws {
    if operation.historyless { try editor.apply(operation, source: source); root.refresh(); return }
    switch source {
    case .hand: try applyReporting(operation)
    case .turn(let owner):
      guard let session = stepThreeState.turns.session, stepThreeState.turns.owner(for: session) == owner else { throw EditError.invalid("closed_turn") }
      try s3Apply(operation, source: .panel(session))
    }
  }
}

// The read uses the viewer's source-retaining composition and existing recompositor. Its private
// snapshot never replaces the live preview store, moves the playhead, or enters project history.
extension Workspace {
  func graphicInspectionCurrent(project snapshot: Project, binding: DocumentBinding?, asset: UUID, values: [String: VariableValue]) -> Bool {
    guard let binding, binding.generation == masterDocument.generation,
      binding.sequencePath == masterDocument.sequencePath else { return false }
    if binding.revision == editor.revision { return true }
    guard let old = snapshot.assets.first(where: { $0.id == asset }),
      let index = project.assets.firstIndex(where: { $0.id == asset }),
      project.assets[index].generated?.values == values else { return false }
    var current = project
    current.assets[index] = old
    return current == snapshot
  }
  func captureGraphic(project:Project,item:UUID,plan:MotionGraphics.RenderPlan,times:[Time],maxEdge:Int) async throws -> [GraphicInspectionFrame] {
    let binding=masterDocument
    let (_,asset)=try MotionGraphicActions.generatedClip(item,project:project)
    // Keep the accepted picture and its substitution decision in the same snapshot. A cached
    // movie can commit while build suspends, but it cannot update this captured project.
    let pendingAtStart=graphicPreviewPlan(asset:asset.id) != nil || plan.values != asset.generated!.values
    let previews=PreviewFrameSnapshot.capture()
    let built=try await CompositionBuilder().build(project,sequencePath:project.timelineHistory,media:.original,
      resources:RenderResources.capture(project,package:package),previewPolicy:.allowLivePreview)
    guard let segment=built.plan.segments.first(where:{$0.itemID == item}) else { throw EditError.invalid("The graphic has no picture in this timeline") }
    // Qualification only: reproduce b654dd2's decision against the later workspace state.
    let pending:Bool
    if ProcessInfo.processInfo.environment["EDITBETTER_PARITY_SELFTEST"] == "1",
      ProcessInfo.processInfo.environment["EB_GFX4_FAULT"] == "stale-color" {
      pending=graphicPreviewPlan(asset:segment.asset.id) != nil || MotionGraphicActions.editingValues(for:segment.asset,host:self) != segment.asset.generated!.values
    } else { pending=pendingAtStart }
    let mediaTimes=try times.map { try segment.mediaTime(at:$0) }
    let start=try segment.mediaTime(at:segment.start).cmTime.seconds
    let end=try segment.mediaTime(at:segment.end).cmTime.seconds
    guard start<=end else { throw EditError.invalid("The graphic has no forward settled interval") }
    let canvas=CGSize(width:project.settings.width,height:project.settings.height)
    let images=try await GraphicPreviewCoordinator.captureFrames(plan:plan,source:plan.source,mediaTimes:mediaTimes,mediaRange:start...end,size:canvas)
    let inspectedTimes=try times.isEmpty ? images.map { sample -> Time in
      guard let at=try segment.timelineTime(ofContent:sample.mediaTime) else { throw EditError.invalid("The settled graphic frame is outside this trim") }
      return try project.settings.frameRate.floor(at)
    } : times
    let renderer=try HeadlessFrameRenderer(built,keepSources:true)
    var result:[GraphicInspectionFrame]=[]
    for (index,time) in inspectedTimes.enumerated() {
      try Task.checkCancellation()
      guard graphicInspectionCurrent(project:project,binding:binding,asset:asset.id,values:plan.values) else { throw EditError.invalid("The timeline changed while I looked; looking again is required.") }
      let base: ComposedViewerFrame
      do { base=try await renderer.presentationFrame(at:time) }
      catch { throw EditError.invalid("Graphic composite capture failed at timeline \(time.cmTime.seconds)s for \(item): \(error)") }
      guard let kept=base.kept else { throw EditError.invalid("Graphic inspection could not retain the footage") }
      let image=images[index].image
      // Qualification fault: emulate an inspection that silently omits the pending graphic.
      let inspectionImage:CGImage
      if ProcessInfo.processInfo.environment["EDITBETTER_PARITY_SELFTEST"] == "1",
        ProcessInfo.processInfo.environment["EB_GFX4_FAULT"] == "bare",
        let blank=CGContext(data:nil,width:image.width,height:image.height,bitsPerComponent:8,bytesPerRow:image.width*4,
          space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage() { inspectionImage=blank }
      else { inspectionImage=image }
      let frame=GraphicPreviewStore.Frame(job:JobID(),asset:segment.asset,timelineTime:time,
        mediaFrame:Int64((images[index].mediaTime.cmTime.seconds*Double(plan.fps)+1e-7).rounded(.down)),fps:plan.fps,image:inspectionImage)
      let snapshot=previews.replacingGraphic(frame,item:item)
      let task=Task.detached(priority:.userInitiated) { () throws -> CGImage in
        try Task.checkCancellation()
        let binding=PreviewFrameSnapshot.bind(snapshot)
        defer { PreviewFrameSnapshot.unbind(binding) }
        let composite=pending ? try PreviewRecompositor(kept,outputSize:canvas).render().image : base.image
        let scale=min(1,CGFloat(maxEdge)/CGFloat(max(composite.width,composite.height)))
        let scaled=CIImage(cgImage:composite).transformed(by:CGAffineTransform(scaleX:scale,y:scale))
        let bounds=CGRect(x:0,y:0,width:max(1,Int((CGFloat(composite.width)*scale).rounded(.down))),height:max(1,Int((CGFloat(composite.height)*scale).rounded(.down))))
        guard let output=CIContext().createCGImage(scaled,from:bounds) else { throw EditError.invalid("Graphic inspection picture unavailable") }
        return output
      }
      let composite=try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
      result.append(GraphicInspectionFrame(time:time,image:composite,graphic:image))
    }
    guard graphicInspectionCurrent(project:project,binding:binding,asset:asset.id,values:plan.values) else { throw EditError.invalid("The timeline changed while I looked; looking again is required.") }
    return result
  }
}

// The existing private panel socket forwards authorization/proposals to its conversation, never to a second editor.
extension Workspace: MasterPlanHost {
  var masterDocument: DocumentBinding { DocumentBinding(generation: UInt64(documentGeneration), revision: editor.revision, sequencePath: s3SequencePath) }
  func masterAuthorize(_ request: [String: Any], source: CommandSource) throws { try claudePanel?.session.masterAuthorize(request, source: source) }
  func masterPropose(_ request: [String: Any], source: CommandSource) async throws -> [String: Any] {
    guard let session = claudePanel?.session else { throw EditError.invalid("Open the Claude panel first.") }
    return try await session.masterPropose(request, source: source)
  }
}
