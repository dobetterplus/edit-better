@preconcurrency import AVFoundation
import AppKit
import CoreImage
import EditBetterCore
import UniformTypeIdentifiers

// TIDY T-C: viewer size, skim, trim preview, settle, colour/motion/kit previews, compare.
// Moved unchanged from Workspace.swift; an extension of the one Workspace class (TIDY order D2).
extension Workspace {
  // SELFTEST HOOK: WO09S0BSelfTest; nil in production.
  var skimRenderedForChecks: ((SkimRequest) -> Void)? {
    get { root.viewer.faceOverlay.skimRenderedForChecks }
    set { root.viewer.faceOverlay.skimRenderedForChecks=newValue }
  }
  // SELFTEST HOOK: WO09S0BSelfTest; nil in production.
  var settleLandingForChecks: ((ViewerSettleKey) -> Void)? {
    get { root.viewer.faceOverlay.settleLandingForChecks }
    set { root.viewer.faceOverlay.settleLandingForChecks=newValue }
  }
  func viewerSize() -> CGSize {
    let frame = CGSize(width: project.settings.width, height: project.settings.height)  // VZOOM fix 1 (P1-a): every zoom renders as Fit
    return ViewerConfiguration.renderSize(
      project: frame, backing: root.viewer.renderBacking(project: frame, document: documentGeneration, copy: zoomQuickPlayCopy()))
  }
  func resized() {
    viewport.modelOrSizeChanged()
    root.timeline.refresh()
    guard !snapshotMode else { return }
    let size = viewerSize()
    guard size != lastSize else { return }
    resizeTask?.cancel()
    resizeTask = Task {
      do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
      if let id = activeSource { openSource(id) } else { rebuild() }
    }
  }
  func retainFrame() {
    guard !root.viewer.holdingSkimForNavigation else { return }
    let session = currentSession
    let buffer =
      session.videoOutput?.copyPixelBuffer(
        forItemTime: session.player.currentTime(), itemTimeForDisplay: nil) ?? lastBuffer
    if let buffer, let engine = try? MetalFrameEngine.shared(),
      let image = engine.context.createCGImage(
        CIImage(cvPixelBuffer: buffer),
        from: CGRect(
          x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)),
        format: .RGBA8, colorSpace: engine.colorSpace)
    {
      root.viewer.lastFrame = image
    }
  }
  func invalidateSkim() {
    skimGeneration &+= 1
    skimCompositionGeneration &+= 1
    skimPipeline.replace(
      SkimEpoch(
        document: documentGeneration, composition: skimCompositionGeneration,
        media: motionMedia))
    for delay in mainQueueProbe?.drain() ?? [] { skimStatistics.mainQueueDelay(seconds: delay) }
    mainQueueProbe = nil
    skimTask?.cancel()
    skimTask = nil
    skimPending = []
    lastSkimImage = nil
    lastSkimBuffer = nil
    displayLinkActive = false
    scopeRestPending = false
    pointerOverlayDirty = false
    skimDisplayLink?.isPaused = true
    audioSkimmer.configure(project: project, media: motionMedia)
    root.viewer.navigationFailed()
  }
  func queuePointerOverlay() {
    pointerOverlayDirty = true
    resumeSkimDisplayLink()
  }
  func skim(_ time: Time, received: Double? = nil, countMove: Bool = true) {
    let handlerBegan = skimStatsEnabled ? ProcessInfo.processInfo.systemUptime : 0
    let sampleHandler = countMove && sampledSkimTiming() != nil
    defer { if sampleHandler { skimStatistics.handler(seconds: ProcessInfo.processInfo.systemUptime - handlerBegan) } }
    guard skimming, mutationsAllowed else { return }
    if skimStatsEnabled, mainQueueProbe == nil { mainQueueProbe = MainQueueProbe() }
    beginViewerMotion()
    pointerOverTimeline = true
    skimmer = time
    let now = received ?? ProcessInfo.processInfo.systemUptime
    pointerOverlayDirty = true
    scopeRestPending = true
    lastPointerAt = ProcessInfo.processInfo.systemUptime
    if countMove && skimStatsEnabled { skimStatistics.received(now) }
    guard activeSource == nil, playback.effectiveRate == 0, !isRebuilding,
      let package = playback.package
    else { return }
    // Sound follows every pointer move on its own, never waiting for the picture (12/11: on heavy footage the sound
    // only got a new grain when a frame finished drawing, so it starved and broke up).
    if audioSkimming { audioSkimmer.move(time, now: now) }
    skimPipeline.enqueue(time, received: now, handlerBegan: handlerBegan)
    resumeSkimDisplayLink()
    guard skimTask == nil else { return }
    let renderer = skimRenderer
    let epoch = skimPipeline.epoch
    let contextToken = viewerContextGeneration, motionToken = motionGeneration
    skimTask = Task {
      defer {
        if epoch == skimPipeline.epoch {
          skimTask = nil
          pauseIdleSkimDisplayLink()
        }
      }
      do {
        let last = try max(.zero, package.plan.duration - project.settings.frameRate.frame)
        let renderer = renderer ?? SkimFrameRenderer(package, collectStatistics: skimStatsEnabled)
        while let request = skimPipeline.pull() {
          let rendered = try await renderer.timedFrame(at: min(request.time, last))
          skimRenderedForChecks?(request)
          guard !Task.isCancelled, contextToken == viewerContextGeneration, motionToken == motionGeneration, skimPipeline.accepts(request), skimmer != nil else { return }
          deliverSkim(request, rendered: rendered)

        }
      } catch let stalled as SkimReaderStalled {
        // No reader slot (two hung readers, SkimFrameRenderer): forget the presented skim so the viewer settles on the
        // playhead through its normal path, and say so in the status line, without a beep on every pointer move.
        guard epoch == skimPipeline.epoch else { return }
        lastPresentedSkim = nil
        lastSkimImage = nil
        lastSkimBuffer = nil
        root.viewer.navigationFailed()
        noticeState.show(stalled.description, now: ProcessInfo.processInfo.systemUptime)
        updateStatus()
      } catch {
        if skimStatsEnabled || ProcessInfo.processInfo.environment["EDITBETTER_NAV_TRACE"] == "1" {
          print("SKIM ERROR epoch=\(epoch) \(error)")
          fflush(nil)
        }
      }
    }
  }
  private func resumeSkimDisplayLink() {
    if skimDisplayLink == nil {
      skimDisplayLink = window.displayLink(target: self, selector: #selector(displaySkim(_:)))
      skimDisplayLink?.preferredFrameRateRange = CAFrameRateRange(
        minimum: 60, maximum: 120, preferred: 60)
      skimDisplayLink?.add(to: .main, forMode: .common)
    }
    if !displayLinkActive {
      displayLinkActive = true
      skimDisplayLink?.isPaused = false
    }
  }
  private func pauseIdleSkimDisplayLink() {
    if skimPending.isEmpty && skimTask == nil && !pointerOverlayDirty && !scopeRestPending {
      displayLinkActive = false
      skimDisplayLink?.isPaused = true
      for delay in mainQueueProbe?.drain() ?? [] { skimStatistics.mainQueueDelay(seconds: delay) }
      mainQueueProbe = nil
    }
  }
  private func deliverSkim(_ request: SkimRequest, rendered: TimedSkimFrame) {
    let frame = rendered.frame
    guard viewerIsMoving, playback.effectiveRate == 0, activeSource == nil,
      !rulerMoving, !trimMoving, skimPipeline.accepts(request), request.epoch.media == motionMedia else { return }
    if skimStatsEnabled, rendered.imageConversionSeconds >= 0 {
      skimStatistics.task("imageConversion", seconds: rendered.imageConversionSeconds)
    }
    if let lastPresentedSkim, lastPresentedSkim.0 == request.epoch,
      lastPresentedSkim.1 == frame.time, lastPresentedSkim.2 == frame.faceStatus?.digest
    {
      return
    }
    lastPresentedSkim = (request.epoch, frame.time, frame.faceStatus?.digest)
    // Commit before the coming refresh, rather than waiting for its callback
    // and assigning contents too late for that refresh.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    root.viewer.showSkim(frame.image)
    CATransaction.commit()
    let delivered = ProcessInfo.processInfo.systemUptime
    lastSkimImage = frame.image
    lastSkimBuffer = frame.buffer
    acceptMovingFrame(frame.buffer, time: frame.time, context: movingFrameContext, motion: motionGeneration, faceStatus:frame.faceStatus)
    onSkimPresented?(request.epoch, frame.time)
    skimPending.append((request, rendered, delivered))
  }
  @objc private func displaySkim(_ link: CADisplayLink) {
    for delay in mainQueueProbe?.drain() ?? [] { skimStatistics.mainQueueDelay(seconds: delay) }
    // timestamp names the refresh which just occurred. Contents were already
    // committed before it; targetTimestamp would add a whole extra interval.
    if pointerOverlayDirty {
      pointerOverlayDirty = false
      root.timeline.flushPointerOverlay()
      root.timeline.overlayChanged()
    }
    if scopeRestPending, skimTask == nil,
      ProcessInfo.processInfo.systemUptime - lastPointerAt >= 1.0/60
    {
      scopeRestPending = false
      synchronizeViewerMotion()
      scheduleViewerSettle()
      refreshScope()
      if deferredWarm { deferredWarm = false; warmCaches() }
      if deferredAutosave { deferredAutosave = false; autosave() }
      if !deferredProxyProgress.isEmpty {
        let started = sampledSkimTiming()
        proxyProgress.merge(deferredProxyProgress) { _, latest in latest }
        deferredProxyProgress = [:]
        updateStatus()
        root.browser.needsDisplay = true
        recordSkimTask("proxyProgress", began: started)
      }
    }
    let refresh = link.timestamp
    let eligible = skimPending.last(where: { $0.2 <= refresh })
    skimPending.removeAll { $0.2 <= refresh }
    if skimStatsEnabled, let (request, rendered, delivered) = eligible, skimPipeline.accepts(request), skimmer != nil
    {
      skimStatistics.presented(
        request, started: rendered.started, finished: rendered.finished, delivered: delivered,
        at: refresh)
    }
    pauseIdleSkimDisplayLink()
  }
  func endSkim(navigating: Bool = false) {
    cancelViewerSettle(clear: false)
    invalidateDisplayedReceipt()
    skimGeneration &+= 1
    skimCompositionGeneration &+= 1
    skimPipeline.replace(
      SkimEpoch(
        document: documentGeneration, composition: skimCompositionGeneration,
        media: motionMedia))
    skimmer = nil
    pointerOverTimeline = false
    lastSkimImage = nil
    lastSkimBuffer = nil
    for delay in mainQueueProbe?.drain() ?? [] { skimStatistics.mainQueueDelay(seconds: delay) }
    mainQueueProbe = nil
    skimTask?.cancel()
    skimTask = nil
    skimPending = []
    displayLinkActive = false
    scopeRestPending = false
    pointerOverlayDirty = false
    skimDisplayLink?.isPaused = true
    audioSkimmer.stop()
    root.viewer.endSkim(navigating: navigating)
    synchronizeViewerMotion()
    scheduleViewerSettle()
    if !root.viewer.holdingSkimForNavigation { refreshScope() }
    root.timeline.overlayChanged()
    if deferredWarm { deferredWarm = false; warmCaches() }
    if deferredAutosave { deferredAutosave = false; autosave() }
  }
  func toggleAudioSkimming() {
    finishSkimSegment()
    audioSkimming.toggle()
    UserDefaults.standard.set(audioSkimming, forKey: "AudioSkimming")
    if !audioSkimming { audioSkimmer.stop() }
    root.refresh()
  }
  func finishSkimSegment() {
    if skimStatsEnabled {
      for delay in mainQueueProbe?.drain() ?? [] { skimStatistics.mainQueueDelay(seconds: delay) }
      mainQueueProbe = nil
      print(
        "SKIM SEGMENT media=\(viewerMedia.rawValue) audio=\(audioSkimming) "
          + skimStatistics.report + " " + audioSkimmer.report)
      fflush(nil)
      skimStatistics = SkimStatistics()
      audioSkimmer.resetStatistics()
    }
  }
  func printSkimStatistics() {
    if skimStatsEnabled { print(skimStatistics.report + " \(audioSkimmer.report)") }
  }
  func previewTrim(_ feedback: TrimFeedback) {
    trimMoving = true; beginViewerMotion()
    pendingTrim = (feedback, project)
    guard trimTask == nil else { return }
    playback.pause()
    audioSkimmer.stop()
    trimToken &+= 1
    let token = trimToken
    trimTask = Task {
      defer { if token == trimToken { trimTask = nil } }
      while let (feedback, snapshot) = pendingTrim {
        pendingTrim = nil
        do {
          var trial = try Editor(snapshot)
          try trial.apply(feedback.operation)
          let next = trial.project
          let package = try await builder.build(
            next, viewerSize: viewerSize(), sequencePath: next.timelineHistory,
            media: motionMedia, resources:RenderResources.capture(next,package:self.package))
          let renderer = try HeadlessFrameRenderer(package)
          let first = try await renderer.frame(at: feedback.outgoing)
          var second: CGImage?
          if let time = feedback.incoming { second = try await renderer.frame(at: time) }
          guard token == trimToken, !Task.isCancelled else { return }
          root.viewer.showTrim(first, second, names: feedback.names)
        } catch is CancellationError { return } catch {}
      }
    }
  }
  func endTrim() {
    trimMoving = false
    trimToken &+= 1
    pendingTrim = nil
    trimTask?.cancel()
    trimTask = nil
    root.viewer.endTrim()
    if isRebuilding { explicitSeek = playhead } else { playback.navigate(playhead) }
    synchronizeViewerMotion(); scheduleViewerSettle()
  }
}


extension Workspace {
  /// H12: the context is the one saved with this receipt, never rebuilt from live state.
  var commandViewerContext: ViewerRenderContext? {
    ViewerReceiptPolicy.contextForDisplay(receipt:displayedFrame,
      captured:displayedFrameContext,generation:viewerContextGeneration)
  }
  /// Exposed for the coordinator's scope-readout hook; app status also draws it.
  var viewerSettleStatus: String? {
    guard restState.failed == wantedSettleKey, !viewerIsMoving else { return nil }
    return displayedFrame?.media == .proxy ? "showing proxy (original unavailable)" : "original unavailable"
  }
  func refreshViewerAvailabilityReadout() {
    let text=viewerSettleStatus ?? ""
    if viewerAvailabilityReadout.stringValue != text { viewerAvailabilityReadout.stringValue=text }
    viewerAvailabilityReadout.isHidden=text.isEmpty
    let frame=NSRect(x:8,y:root.scopes.isFlipped ? max(0,root.scopes.bounds.height-32) : 0,
      width:max(1,root.scopes.bounds.width-16),height:32)
    if viewerAvailabilityReadout.frame != frame { viewerAvailabilityReadout.frame=frame }
  }
  /// WO-05 R1-01 (ME-03b): cancels the active motion drag, if any: clears MotionPreviewStore, calls
  /// motionPreviewChanged() and says "Drag cancelled: the project changed." The session's own commit
  /// is marked `isCommitting` and bypasses this. Called next to every finishVolume(commit: false).
  func cancelMotionPreview(reason: String? = MotionEditSession.cancelledMessage) {
    guard let session = motionSession, !session.isCommitting else { return }
    session.cancel(reason: reason)
    if motionSession === session { motionSession = nil }
  }
  /// WO-05 hook M4: EMPTY in step 0; lane 2 fills it with the same paused-frame and scope re-render as
  /// colorPreviewChanged() (no composition rebuild, no undo step).
  func motionPreviewChanged() {
    // The session clears itself (and this property) BEFORE asking for this re-render, so no session
    // here = the drag just ended without a commit (Esc, an outside change, a stale release, a refusal).
    if motionSession == nil { motionPreviewEnded(); return }
    // Same paused-frame and scope re-render as a color drag (WO-04 H8): the live-preview settle reads
    // MotionPreviewStore; no composition rebuild, no undo step. While the picture plays, the live
    // player item (allowLivePreview) picks the preview up on its next frame by itself.
    colorPreviewChanged()
  }
  /// Fix round 1 (WO05-L2-IR03), the motion twin of `colorPreviewEnded`: a render already started with
  /// the cancelled preview can never land afterwards (cancelling the settle bumps its request token, so
  /// its completion is refused); the picture on screen stays until the committed replacement arrives.
  func motionPreviewEnded() {
    guard !viewerIsMoving else { return }
    cancelViewerSettle(clear: false)
    scheduleViewerSettle()
  }
  enum PreviewKind { case color, volume, motion, kit, mask }
  /// One predicate for commands and every preview entry point. A colour field may replace its own session.
  var previewBlockedReason: String? { previewBlockedReason(excluding: nil) }
  func previewBlockedReason(excluding own: PreviewKind?) -> String? {
    // WO-07 S0-B (D-G): a key sample in flight blocks everything, then the mask drag joins the shared drag gate.
    if keySample != nil { return "sampling" }
    if facePlanInFlight { return "measuring" }
    if faceArmedPick != nil { return "analyzing_frame" }
    if own != .mask && maskSession != nil { return "preview_drag" }
    if (own != .color && colorSession != nil) || (own != .volume && volumePreviewActive)
      || (own != .motion && motionSession != nil) || (own != .kit && kitSession != nil) { return "preview_drag" }
    return nil
  }
  /// WO-08 TU-02 (fix round 1, HIGH): a NEW colour, motion, kit or volume preview never starts while Claude's turn
  /// holds the lock (it would change the picture/sound on screen and turn Claude's next request into `preview_drag`).
  /// Refused with `claude_turn`. Commands keep `previewBlockedReason` (the dispatcher's own turn gate lets the open
  /// turn's requests through), so this is checked only where a preview STARTS.
  func previewStartRefusal(_ kind: PreviewKind) -> String? {
    if editor.historyOwner != nil { return "claude_turn" }
    return nil
  }
  /// The entry points that start a preview from a hand gesture say why they refused (the working status line).
  func previewStartAllowed(_ kind: PreviewKind) -> Bool {
    guard let reason = previewStartRefusal(kind) else { return true }
    notice(EditError.invalid(reason)); return false
  }
  func cancelKitPreview(reason: String? = KitEditSession.cancelledMessage) {
    guard let session = kitSession, !session.isCommitting else { return }
    session.cancel(reason: reason)
    if kitSession === session { kitSession = nil }
  }
  /// K4: the same paused-frame and scope re-render as a colour or motion drag; no composition rebuild, no undo step.
  func kitPreviewChanged() {
    // The session clears itself BEFORE asking for this re-render, so no session = the drag/typing just ended
    // without a commit (Esc, an outside change, a stale release, a refusal).
    if kitSession == nil { kitPreviewEnded(); return }
    colorPreviewChanged()
  }
  /// K5: the "not enough extra footage" sheet (never shown for Claude).
  func kitChooseOverlap(_ plan: TransitionPlan, completion: @escaping (TransitionPlan.Choice?) -> Void) {
    KitSheets.presentOverlap(self, plan: plan, completion: completion)
  }
  func kitStatus(_ message: String) {
    noticeState.show(message, now: ProcessInfo.processInfo.systemUptime)
    updateStatus()
  }
  /// Ending a kit preview invalidates an in-flight frame even before K4 gains its redraw body.
  func kitPreviewEnded() { motionPreviewEnded() }
  /// The viewer settle's request token (self-test evidence that ending a drag refuses older renders).
  var viewerSettleToken: UInt64 { settleRequestGeneration }
  /// MotionHost status line (needs the private notice state, so it lives here).
  func motionStatus(_ message: String) {
    noticeState.show(message, now: ProcessInfo.processInfo.systemUptime)
    updateStatus()
  }
  func colorDragCancelled(_ reason: String) {
    noticeState.show("Color drag cancelled: " + reason + ".",now:ProcessInfo.processInfo.systemUptime)
    updateStatus()
  }
  func retainColorPreviewUntilDisplay(_ keys: [ColorPreviewStore.Key]) {
    for key in keys {
      if let effect=ColorPreviewStore.shared.effect(itemID:key.itemID,effectID:key.effectID) { retainedColorPreviews[key]=effect }
    }
  }
  func discardColorPreview(_ keys: [ColorPreviewStore.Key]) {
    for key in keys {
      retainedColorPreviews.removeValue(forKey:key)
      ColorPreviewStore.shared.remove(itemID:key.itemID,effectID:key.effectID)
    }
  }
  func reconcileRetainedColorPreviews() {
    // A subsequent committed edit must never be overridden by an older held preview.
    guard let sequence=try? Editor.current(editor.project) else { return }
    for key in Array(retainedColorPreviews.keys) {
      if let effect=TimelineAccess.item(key.itemID,in:sequence)?.effects.first(where: { $0.id == key.effectID }) {
        retainedColorPreviews[key]=effect
        ColorPreviewStore.shared.set(effect,itemID:key.itemID,effectID:key.effectID)
      } else { discardColorPreview([key]) }
    }
  }
  func releaseDisplayedColorPreviews() {
    let active=Set(colorSession?.previewKeys ?? [])
    for (key,effect) in retainedColorPreviews where !active.contains(key) {
      if ColorPreviewStore.shared.effect(itemID:key.itemID,effectID:key.effectID) == effect {
        ColorPreviewStore.shared.remove(itemID:key.itemID,effectID:key.effectID)
      }
      retainedColorPreviews.removeValue(forKey:key)
    }
  }
  func colorPreviewEnded() {
    guard !viewerIsMoving else { return }
    cancelViewerSettle(clear:false)
    scheduleViewerSettle()
  }
  private var pictureMoving: Bool {
    currentSession.effectiveRate != 0 || rulerMoving || trimMoving
      || (skimmer != nil && (skimTask != nil || scopeRestPending))
      || currentSession.awaitingNavigationFrame
  }
  private var viewerKind: ViewerRenderContext.Kind {
    activeSource.map { .source(assetID:$0,range:sourceRanges[$0]) } ?? .timeline
  }
  var graphicPreviewTime: Time { viewerTime }
  private var viewerTime: Time { activeSource == nil ? viewerTimelineTime : sourcePlayback.requestedPosition }
  private var wantedSettleKey: ViewerSettleKey {
    ViewerSettleKey(contextGeneration:viewerContextGeneration,motionGeneration:motionGeneration,
      kind:viewerKind,time:viewerTime)
  }
  func invalidateDisplayedReceipt() {
    displayedFrame=nil; displayedFrameContext=nil; receiptGeneration &+= 1
  }
  func cancelViewerSettle(clear: Bool = true) {
    settleRequestGeneration &+= 1
    settleTask?.cancel(); settleTask=nil; settlePending=false; colorRefreshQueued=false
    viewerSettle.cancel(); viewerSettle.dropKept(); viewerSettle.resetLanding(); restState.cancel(clearOverlay:clear)
    if clear { root.viewer.clearSettledOriginal() }
  }
  func viewerContextChanged() {
    stepThreeState.graphicPreview?.synchronize()
    if let session=colorSession, session.context != viewerContextGeneration {
      session.cancel()
      noticeState.show("Color drag cancelled: the clip or displayed context changed.",now:ProcessInfo.processInfo.systemUptime)
    }
    let key=wantedSettleKey
    let keep = !viewerIsMoving && restState.displayed?.samePictureBasis(as:key) == true
    cancelViewerSettle(clear:!keep)
    invalidateDisplayedReceipt()
    restState.advance(to:key,preserveOverlay:keep)
    // Bookkeeping changes were rebased in editor.didSet; other context switches drop holds.
    // Held committed values remain through replacement even if the first rest
    // overlay has not landed yet; configure clears holds on a document change.
    scheduleViewerSettle()
  }
  func viewerTimeChanged() {
    stepThreeState.graphicPreview?.synchronize()
    guard !viewerIsMoving else { return }
    let key=wantedSettleKey
    guard restState.current != key else { return }
    let keep=restState.displayed?.kind == key.kind
    cancelViewerSettle(clear:!keep)
    invalidateDisplayedReceipt()
    restState.advance(to:key,preserveOverlay:keep)
    scheduleViewerSettle()
  }
  func beginViewerMotion() {
    guard !viewerIsMoving else { return }
    motionGeneration &+= 1; viewerIsMoving=true
    stepThreeState.graphicPreview?.synchronize()
    skimCompositionGeneration &+= 1
    skimPipeline.replace(SkimEpoch(document:documentGeneration,composition:skimCompositionGeneration,media:motionMedia))
    lastPresentedSkim=nil
    cancelViewerSettle() // clears automatic AND forced-proxy rest overlays, never a skim cover
    invalidateDisplayedReceipt()
    restState.advance(to:wantedSettleKey,preserveOverlay:false)
  }
  func synchronizeViewerMotion() {
    if pictureMoving { beginViewerMotion() }
    else if viewerIsMoving {
      viewerIsMoving=false; motionGeneration &+= 1
      cancelViewerSettle(clear:false)
      invalidateDisplayedReceipt()
      restState.advance(to:wantedSettleKey,preserveOverlay:true)
      scheduleViewerSettle()
    } else { viewerTimeChanged() }
  }
  private func loadedContext(at time: Time) -> ViewerRenderContext? {
    guard let loaded=currentSession.package else { return nil }
    let snapshot=activeSource == nil ? timelinePlayerSnapshot : sourceViewerProject
    guard let snapshot else { return nil }
    let resources=(loaded.videoComposition.instructions.first as? FrameInstruction)?.resources ?? .empty
    return ViewerRenderContext(kind:viewerKind,project:snapshot,sequencePath:loaded.sequencePath,time:time,
      resources:resources,package:activeSource == nil ? timelinePlayerPackageURL : sourcePlayerPackageURL,
      generation:activeSource == nil ? timelinePlayerContext : sourcePlayerContext)
  }
  /// B7: the context of the player item feeding the viewer. Skim and playback frames come from it, so they stay valid scope
  /// input when a change bumps viewerContextGeneration without a reload (Save As, back from a source clip, a background
  /// job, a clip-appearance or proxy-size change); a replaced item carries a new context, so its late frames still fail.
  var movingFrameContext: UInt64 { activeSource == nil ? timelinePlayerContext : sourcePlayerContext }
  /// The context a displayed receipt must carry: the loaded player's while moving, the latest viewer context at rest.
  var receiptContext: UInt64 { viewerIsMoving ? movingFrameContext : viewerContextGeneration }
  /// App-side provenance only: the player does not expose whether it reused composedPicture.
  /// Available previews are reported separately, rather than claiming an unobserved renderer cache hit.
  private func titleFlashPicture(time:Time,width:Int,height:Int,previewGeneration:UInt64?,phase:String) {
    guard GraphicPreviewCoordinator.titleFlashLogging,activeSource == nil,
      let plan=try? RenderPlan.make(project,sequencePath:project.timelineHistory) else { return }
    let snapshot=GraphicPreviewStore.shared.snapshot()
    for segment in plan.segments where segment.asset.generated != nil && segment.start<=time && ((try? segment.end) ?? .zero)>time {
      guard let media=try? segment.mediaTime(at:time) else { continue }
      let available=snapshot.image(asset:segment.asset,itemID:segment.itemID,at:time,mediaTime:media) != nil ? "full-preview" :
        snapshot.draftImage(asset:segment.asset,itemID:segment.itemID,mediaTime:media) != nil ? "draft" : "decoded"
      print("TITLE-FLASH item=\(segment.itemID) time=\(time.cmTime.seconds) source=unattributed-composite previewGen=\(previewGeneration.map(String.init) ?? "unknown") currentGen=\(snapshot.generation) pixels=\(width)x\(height) phase=\(phase) available=\(available) origin=app-side-only")
      fflush(nil)
    }
  }
  func acceptMovingFrame(_ buffer: CVPixelBuffer, time: Time, context: UInt64, motion: UInt64, faceStatus: FaceFrameStatus? = nil) {
    guard ViewerReceiptPolicy.accepts(context:context,motion:motion,
      currentContext:movingFrameContext,currentMotion:motionGeneration,moving:viewerIsMoving,settled:false),
      let renderContext=loadedContext(at:time), renderContext.generation == context else { return }
    let playerMedia=activeSource == nil ? timelinePlayerMedia : sourcePlayerMedia
    let media=playerMedia == .original ? ViewerMedia.original : mediaForFrame(at:time,moving:true)
    displayedFrame=DisplayedFrameReceipt(media:media,time:time,contextGeneration:context,motionGeneration:motion,floatBuffer:buffer,faceStatus:faceStatus ?? currentSession.scopeReceipt(at:time)?.faceStatus)
    displayedFrameContext=renderContext
    titleFlashPicture(time:time,width:CVPixelBufferGetWidth(buffer),height:CVPixelBufferGetHeight(buffer),previewGeneration:nil,phase:"moving")
    receiptGeneration &+= 1; refreshScope()
  }
  private func viewerRenderContext() -> ViewerRenderContext? {
    let snapshot: Project, path: [UUID]
    if activeSource != nil {
      guard sourceViewerReady, let sourceViewerProject else { return nil }
      snapshot=sourceViewerProject; path=[]
    } else {
      guard !isRebuilding, playback.package != nil else { return nil }
      snapshot=project; path=snapshot.timelineHistory
    }
    return ViewerRenderContext(kind:viewerKind,project:snapshot,sequencePath:path,time:viewerTime,
      resources:viewerColorResources(snapshot),package:package,generation:viewerContextGeneration)
  }
  private func requestStillCurrent(_ key: ViewerSettleKey, token: UInt64) -> Bool {
    !viewerIsMoving && token == settleRequestGeneration && key == wantedSettleKey && restState.accepts(key)
  }
  private func displayRestFrame(_ frame: SettledFrame, key: ViewerSettleKey,
    token: UInt64, media: ViewerMedia, afterFailure: Bool = false) {
    guard requestStillCurrent(key,token:token), frame.context.generation == key.contextGeneration,
      frame.context.time == key.time, frame.context.kind == key.kind else { return }
    // A graphic may arrive while an ordinary (non-live) rest request is finishing.
    // Reject its old pixels, but release the request so the pending graphic can land.
    if hasGraphicPreview && frame.previewGenerations?.graphic != GraphicPreviewStore.shared.generation {
      settlePending=false;restState.cancel(clearOverlay:false);scheduleViewerSettle();return
    }
    // WO-07 Q-F: the check-only swap_delay hook before the proxy → original swap (inert in the app).
    if media == .original { KeyerFaults.swapDelay() }
    if afterFailure { restState.displayProxyAfterFailure(key) }
    else { restState.complete(key) }
    settlePending=false
    if colorRefreshQueued { colorRefreshQueued=false; scheduleViewerSettle() }
    // Foreman 10/4 (L3I2-01): the receipt says "this frame is on screen" only when the viewer actually showed it.
    guard root.viewer.showSettledOriginal(frame) else { return }
    titleFlashPicture(time:frame.context.time,width:frame.image.width,height:frame.image.height,previewGeneration:frame.previewGenerations?.graphic,phase:"rest")
    stepThreeState.graphicPreview?.notePresented(frame.previewGenerations) // a rest overlay for either media; never showSkim
    if PFK4Trace.enabled { PFK4Trace.committed(frame, on: root.viewer) }   // Night A I-3: a candidate; timed only once presented
    displayedFrame=DisplayedFrameReceipt(media:media,time:frame.context.time,
      contextGeneration:key.contextGeneration,motionGeneration:key.motionGeneration,floatBuffer:frame.floatBuffer,faceStatus:frame.faceStatus)
    displayedFrameContext=frame.context
    receiptGeneration &+= 1; refreshScope(); releaseDisplayedColorPreviews(); updateStatus()
  }
  private func renderProxyRest(_ context: ViewerRenderContext, key: ViewerSettleKey,
    token: UInt64, afterFailure: Bool) {
    lastProxyPreviewGeneration=ColorPreviewStore.shared.generation
    guard let loaded=currentSession.package, let renderContext=loadedContext(at:key.time),
      renderContext.generation == key.contextGeneration else {
      recordSettleFailure(EditError.invalid("Loaded viewer context is not ready"),key:key,token:token,tryProxy:false)
      return
    }
    settleTask=Task { [weak self] in
      guard let self else { return }
      do {
        let frame=try await SkimFrameRenderer(loaded).frame(at:key.time)
        guard !Task.isCancelled else { return }
        displayRestFrame(SettledFrame(context:renderContext,image:frame.image,floatBuffer:frame.buffer,
          previewGenerations:hasGraphicPreview ? frame.previewGenerations : nil,
          compositorGenerations:PFK4Trace.enabled ? frame.previewGenerations : nil,faceStatus:frame.faceStatus),
          key:key,token:token,media:.proxy,afterFailure:afterFailure)
      } catch {
        guard !Task.isCancelled, requestStillCurrent(key,token:token) else { return }
        recordSettleFailure(error,key:key,token:token,tryProxy:false)
      }
    }
  }
  private func recordSettleFailure(_ error: Error, key: ViewerSettleKey, token: UInt64, tryProxy: Bool) {
    guard requestStillCurrent(key,token:token) else { return }
    let alreadyReported=restState.failed == key
    restState.fail(key); settlePending=false
    if !alreadyReported {
      noticeState.show("Original unavailable: " + String(describing:error),now:ProcessInfo.processInfo.systemUptime)
      // No notice(error) / beep; one notification for this exact failed identity.
      updateStatus()
    }
    if tryProxy, motionMedia == .proxy, restState.requestProxyAfterFailure(key),
      let context=viewerRenderContext() {
      settlePending=true
      renderProxyRest(context,key:key,token:token,afterFailure:true)
    }
  }
  func scheduleViewerSettle() {
    let live = (motionSession.map { $0.isActive && !$0.isCommitting } ?? false) || colorSession != nil || (kitSession.map { $0.isActive && !$0.isCommitting } ?? false) || hasGraphicPreview
    if !live { viewerSettle.dropKept() }
    guard !snapshotMode, !viewerIsMoving, !settlePending else { return }
    let key=wantedSettleKey
    if restState.current != key { restState.advance(to:key,preserveOverlay:true) }
    let failed=restState.failed == key
    if failed {
      guard motionMedia == .proxy, !ColorPreviewStore.shared.snapshot().effects.isEmpty,
        ColorPreviewStore.shared.generation != lastProxyPreviewGeneration else { return }
    }
    guard let context=viewerRenderContext() else { return }
    if failed {
      // The timer never retries the failed original. Only a NEW colour preview may
      // refresh its proxy fallback; the original remains suppressed for this identity.
      guard motionMedia == .proxy, !ColorPreviewStore.shared.snapshot().effects.isEmpty,
        ColorPreviewStore.shared.generation != lastProxyPreviewGeneration,
        restState.requestProxyAfterFailure(key) else { return }
    } else { guard restState.request(key) else { return } }
    settlePending=true
    let token=settleRequestGeneration
    let fast = live && !failed && viewerMedia != .proxy
    settleTask=Task { [weak self] in
      guard let self else { return }
      if !fast { do { try await Task.sleep(for:.milliseconds(17)) } catch { return } }
      guard !Task.isCancelled, requestStillCurrent(key,token:token) else { return }
      if failed || (viewerMedia == .proxy && !hasGraphicPreview) { renderProxyRest(context,key:key,token:token,afterFailure:failed); return }
      let done: (Result<SettledFrame, Error>) -> Void = { [weak self] result in
        guard let self else { return }
        self.settleLandingForChecks?(key)
        guard self.requestStillCurrent(key,token:token) else { return }
        switch result {
        case .success(let frame):
          if live {
            let stillLive = (self.motionSession.map { $0.isActive && !$0.isCommitting } ?? false) || self.colorSession != nil || (self.kitSession.map { $0.isActive && !$0.isCommitting } ?? false) || self.hasGraphicPreview
            guard stillLive else {
              self.settlePending=false; self.restState.cancel(clearOverlay:false); self.scheduleViewerSettle(); return
            }
            guard let generations=frame.previewGenerations else {
              self.recordSettleFailure(RenderError.invalidInstruction,key:key,token:token,tryProxy:true); return
            }
            // Graphic generations never use the anti-freeze allowance for an older value.
            if generations.graphic != GraphicPreviewStore.shared.generation {
              self.settlePending=false;self.restState.cancel(clearOverlay:false);self.scheduleViewerSettle();return
            }
            let current=PreviewGenerations(motion:MotionPreviewStore.shared.generation,color:ColorPreviewStore.shared.generation,kit:KitPreviewStore.shared.generation,graphic:GraphicPreviewStore.shared.generation)
            if generations != current && !self.viewerSettle.landingAllows(generations) {
              self.viewerSettle.keepRejected(frame) { [weak self] ready in
                guard let self, token == self.settleRequestGeneration, key == self.wantedSettleKey,
                  !self.viewerIsMoving,
                  (self.motionSession.map { $0.isActive && !$0.isCommitting } ?? false) || self.colorSession != nil || (self.kitSession.map { $0.isActive && !$0.isCommitting } ?? false) || self.hasGraphicPreview,
                  let g=ready.previewGenerations, g.graphic == GraphicPreviewStore.shared.generation, self.viewerSettle.landingAllows(g),
                  ready.context.generation == key.contextGeneration,
                  ready.context.time == key.time, ready.context.kind == key.kind else { return }
                // This is only the display half: another recomposite may still be pending.
                guard self.root.viewer.showSettledOriginal(ready) else { return }
                if PFK4Trace.enabled { PFK4Trace.committed(ready, on: self.root.viewer) }   // Night A I-3: timed only once presented
                self.displayedFrame=DisplayedFrameReceipt(media:.original,time:ready.context.time,
                  contextGeneration:key.contextGeneration,motionGeneration:key.motionGeneration,floatBuffer:ready.floatBuffer,faceStatus:ready.faceStatus)
                self.displayedFrameContext=ready.context
                self.receiptGeneration &+= 1; self.refreshScope(); self.releaseDisplayedColorPreviews(); self.updateStatus()
                // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
                self.viewerSettle.noteLanded(g); self.viewerSettle.proofLanding?(ready)
              }
              // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
              self.viewerSettle.proofRejectedCount &+= 1
              self.settlePending=false; self.restState.cancel(clearOverlay:false)
              // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
              self.viewerSettle.proofRejected?()
              self.colorRefreshQueued=false; self.scheduleViewerSettle(); return
            }
            // Obsolete-but-newer landings always service the newest tick.
            if generations != current { self.colorRefreshQueued=true }
          }
          self.displayRestFrame(frame,key:key,token:token,media:.original)
          if self.root.viewer.settledFrameForProof?.image === frame.image {
            if live, let g=frame.previewGenerations { self.viewerSettle.noteLanded(g) }
            // SELFTEST HOOK: WO05H1SelfTest, ViewerFeelSelfTest
            self.viewerSettle.proofLanding?(frame)
          }
        case .failure(let error): self.recordSettleFailure(error,key:key,token:token,tryProxy:true)
        }
      }
      if live {
        if !viewerSettle.recomposite(context,outputSize:viewerSize(),completion:done) {
          viewerSettle.request(context,keepSources:true,completion:done)
        }
      } else { viewerSettle.request(context,completion:done) }
    }
  }
}


extension Workspace {
  var compareNotice:String? {
    switch ColorPreviewStore.shared.compareConversion {
    case .conversion?:return "Comparing: exact math. Not saved."
    case .customLUT(let ref)?:return "Comparing: " + (ref.fileName.isEmpty ? ref.title : ref.fileName) + ". Not saved."
    default:return nil
    }
  }
  func setCompare(_ on:Bool) {
    do {
      let next=on ? try ColorCommandRouter.compareConversion(project:editor.project,selection:selection,chosen:commandComparePairs) : nil
      if case .customLUT(let ref)=next,!commandCompareLUTAvailable(ref) { throw ColorCommandError("lut_missing",ref.digest) }
      commandSetCompare(next)
    } catch { notice(error);root.inspector.refreshLUTSection() } // N2-L3-06: the toggle shows the real (off) state
  }
  /// Replace only the selected row, preserving identity, name, enabled and position.
  func chooseExactConversion(effect:Effect?,items:[TimelineItem]) {
    do {
      guard let effect else { addColorCorrection(kind:"conversion");return }
      var pairs=commandComparePairs
      let ops=try ColorInspectorActions.targets(effect:effect,items:items).compactMap { itemID,effectID -> EditOperation? in
        guard let own=items.first(where:{$0.id==itemID})?.effects.first(where:{$0.id==effectID}) else { return nil }
        if case .customLUT(let ref)=own.payload { pairs[.init(itemID:itemID,effectID:effectID)]=ref }
        return try ColorEdits.replaceConversion(items:[itemID],effectID:effectID,payload:.conversion(.ebExactV1),project:project)
      }
      commandSetCompare(nil)
      let previousPairs=commandComparePairs
      commandComparePairs=pairs
      do { try applyReporting(.named("Choose Edit Better Conversion",.batch(ops))) }
      catch { commandComparePairs=previousPairs;throw error }
      root.inspector.selectEffect(effect.id)
    } catch { notice(error) }
  }
}


extension Workspace {
  /// Pairing resources are captured only for the live player/settled viewer context.
  /// This neither adds effects to the saved project nor supplies resources to export/measure.
  func viewerColorResources(_ snapshot:Project) -> RenderResources {
    let began=ProcessInfo.processInfo.systemUptime
    // SELFTEST HOOK: WO05H1SelfTest
    defer { Self.h1Measure("LUT resources",began) }
    let rows=LUTUsage.entries(items:snapshot.root.items,looks:snapshot.looks).compactMap { entry -> H1LUTIdentity? in
      guard case .customLUT=entry.effect.payload else { return nil }
      return H1LUTIdentity(itemID:entry.item.id,name:entry.item.name,effect:entry.effect,profile:entry.item.effectiveInputProfile(in:snapshot))
    }
    let references=LUTUsage.references(items:snapshot.root.items,looks:snapshot.looks).map(\.1)+Array(commandComparePairs.values)
    var stamps=[String:SourceFileStamp](),missing=Set<String>(),urls=Set<URL>()
    for ref in references {
      if let package { urls.insert(package.appendingPathComponent(ref.path)) }
      if let folder=try? LUTStore.libraryFolder() { urls.insert(folder.appendingPathComponent(ref.digest+".cube")) }
    }
    for url in urls {
      if let stamp=try? SourceFileStamp.read(url) { stamps[url.path]=stamp } else { missing.insert(url.path) }
    }
    let key=H1ResourceKey(package:package,rows:rows,pairs:commandComparePairs,stamps:stamps,missing:missing)
    let faces=FaceResources.capture(snapshot,store:FaceStoreRegistry.current)
    if let cached=h1ResourceCache,cached.0 == key {
      let resources=cached.1.replacing(faces:faces);h1ResourceCache=(key,resources);return resources
    }
    let committed=RenderResources.capture(snapshot,package:package)
    var cubes=committed.cubes
    // N2-L3-04: once per digest, and never for a digest the committed capture already
    // resolved (no per-row file stamps per drag tick on a bladed timeline). Disabled
    // rows and remembered Compare tables still resolve, so Compare can show them.
    var tried=Set(cubes.keys)
    for ref in LUTUsage.references(items:snapshot.root.items,looks:snapshot.looks).map(\.1) + Array(commandComparePairs.values) where !tried.contains(ref.digest) {
      tried.insert(ref.digest)
      if let cube=compareCube(ref) { cubes[ref.digest]=cube }
    }
    let resources=committed.replacing(cubes:cubes)
    h1ResourceCache=(key,resources)
    return resources
  }
  private func compareCube(_ ref:LUTReference) -> CubeLUT? {
    var urls:[URL]=[]
    if let package { urls.append(package.appendingPathComponent(ref.path)) }
    if let folder=try? LUTStore.libraryFolder() { urls.append(folder.appendingPathComponent(ref.digest+".cube")) }
    for url in urls {
      if let cube=try? LUTStore.snapshot(url),cube.digest==ref.digest,
        (cube.inputDomain==nil || cube.inputDomain==ref.inputDomain),
        (cube.outputDomain==nil || cube.outputDomain==ref.outputDomain) { return cube }
    }
    return nil
  }
  func commandCompareLUTAvailable(_ ref:LUTReference) -> Bool { compareCube(ref) != nil }
}
