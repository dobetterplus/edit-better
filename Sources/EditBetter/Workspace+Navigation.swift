@preconcurrency import AVFoundation
import AppKit
import CoreImage
import EditBetterCore
import UniformTypeIdentifiers

// TIDY T-C: navigation, timeline view operations, rebuild, scope.
// Moved unchanged from Workspace.swift; an extension of the one Workspace class (TIDY order D2).
extension Workspace {
  func scrollTimeline(_ origin: CGPoint) {
    root.timelineScroll.contentView.scroll(to: origin)
    root.timelineScroll.reflectScrolledClipView(root.timelineScroll.contentView)
    root.ruler.needsDisplay = true
  }
  func changeZoom(_ newZoom: CGFloat) {
    let visible = root.timeline.visibleRect
    let old = root.timeline.geometry
    let anchor = TimelineNavigation.anchor(playhead: playhead, skimmer: skimmer, skimming: skimming)
    fitMode = false
    zoom = newZoom
    root.timeline.refresh()
    if let old, let new = root.timeline.geometry {
      scrollTimeline(TimelineNavigation.zoom(old: old, new: new, anchor: anchor, visible: visible))
    }
    warmCaches()
  }
  func followPlayhead(_ time: Time, kind: TimelineFollowKind = .continuous) {
    guard let layout = root.timeline.geometry else { return }
    let visible = root.timeline.visibleRect
    let decision = TimelineNavigation.follow(layout, time: time, visible: visible, kind: kind)
    if decision.origin != visible.origin { scrollTimeline(decision.origin) }
  }
  func revealStoryline(reason: String = "navigation") {
    guard let layout = root.timeline.geometry else { return }
    let origin = TimelineNavigation.storylineOrigin(layout, visible: root.timeline.visibleRect)
    if origin != root.timeline.visibleRect.origin { scrollTimeline(origin) }
    if driveTraceEnabled {
      let visible = root.timeline.visibleRect
      print("DRIVE STORYLINE reason=\(reason) bandMinY=\(layout.band.minY) bandMaxY=\(layout.band.maxY) visibleMinY=\(visible.minY) visibleMaxY=\(visible.maxY) contained=\(layout.band.minY >= visible.minY && layout.band.maxY <= visible.maxY)")
    }
  }
  func fit() {
    do {
      let plan = try viewport.fit(project: project, visible: root.timeline.visibleRect)
      root.timeline.refresh()
      scrollTimeline(plan.origin)
      revealStoryline()
      warmCaches()
    } catch { notice(error) }
  }
  func beginRulerGesture() { rulerMoving = true; beginViewerMotion(); playback.beginNavigationGesture() }
  func endRulerGesture() { rulerMoving = false; playback.endNavigationGesture(); synchronizeViewerMotion() }
  func dragRuler(x: CGFloat, range: Bool) {
    guard let layout = root.timeline.geometry else { return }
    do {
      let decision = try TimelineNavigation.rulerDrag(
        layout, x: x, visible: root.timeline.visibleRect)
      scrollTimeline(decision.origin)
      let target = try TimelineClick.frame(
        layout: layout, x: layout.x(decision.time), snapping: snapping, playhead: playhead)
      if range {
        updateRange(to: target)
      } else {
        setPlayhead(target, kind: .rulerDrag)
      }
    } catch { notice(error) }
  }
  func openItem(_ id: UUID) {
    guard let seq = try? Editor.current(project), let item = TimelineAccess.item(id, in: seq) else {
      return
    }
    switch item.content {
    case .compound, .storyline: apply(.openCompound(id), navigation: true)
    default:
      if let g = root.timeline.geometry?.clips.first(where: { $0.id == id }) {
        setPlayhead(g.start)
      }
    }
  }
  func setPlayhead(_ time: Time, kind: TimelineFollowKind = .discrete) {
    guard mutationsAllowed else { return }
    beginViewerMotion()
    positionKind = kind
    endSkim(navigating: true)
    showTimeline(rebuildNow: false)
    playhead = time
    followPlayhead(time, kind: kind)
    if isRebuilding { explicitSeek = time } else { playback.navigate(time) }
    root.timeline.overlayChanged()
    updateStatus()
  }
  func beginRange(at time: Time) {
    rangeAnchor = time
    setPlayhead(time)
    playback.markIn()
  }
  func updateRange(to time: Time) {
    guard let anchor = rangeAnchor else { return }
    playback.setRange(
      inPoint: min(anchor, time),
      outPoint: try? max(anchor, time) + project.settings.frameRate.frame)
    root.timeline.overlayChanged()
    updateStatus()
  }
  func showTimeline(rebuildNow: Bool = true) {
    if activeSource != nil {
      viewerContextGeneration &+= 1
      sourcePlayback.pause()
      activeSource = nil
      root.viewer.videoLayer.player = playback.player
      root.viewer.lastFrame = nil
      root.viewer.endAnyReplacement()
      if rebuildNow { rebuild() }
    }
    updateStatus()
  }
  func openSource(_ id: UUID, preserve: Bool = false) {
    guard let asset = project.assets.first(where: { $0.id == id }) else { return }
    viewerContextGeneration &+= 1
    if !preserve {
      playback.pause()
      sourcePlayback.pause()
    }
    buildTask?.cancel()
    isRebuilding = false
    explicitSeek = nil
    endSkim()
    browserSelection = id
    activeSource = id
    sourceViewerReady = false
    sourceViewerProject = nil
    root.viewer.videoLayer.player = sourcePlayback.player
    if !preserve { root.viewer.endAnyReplacement() }
    updateStatus()
    generation &+= 1
    let token = generation
    Task {
      do {
        var p = Project(
          name: URL(fileURLWithPath: asset.path).lastPathComponent, settings: project.settings)
        p.assets = [asset]
        p.root.items = [try TimelineItem.clip(asset, rate: p.settings.frameRate)]
        let playerMedia = motionMedia
        let package = try await builder.build(
          p, viewerSize: viewerSize(), media: playerMedia, resources:viewerColorResources(p))
        guard token == generation, activeSource == id else { return }
        for resolved in package.resolvedProfileAssets {
          if let index = p.assets.firstIndex(where: { $0.id == resolved.id }) { p.assets[index] = resolved }
        }
        sourceViewerProject = p
        sourcePlayerPackageURL = self.package
        sourcePlayerContext = viewerContextGeneration; sourcePlayerMedia = playerMedia
        try await sourcePlayback.load(package, preservingTransport: preserve)
        guard token == generation, activeSource == id else { return }
        sourceViewerReady = true
        synchronizeViewerMotion(); scheduleViewerSettle()
        if let range = sourceRanges[id] {
          sourcePlayback.setRange(inPoint: range.inPoint, outPoint: range.outPoint)
        }
      } catch { if token == generation { notice(error) } }
    }
  }
  func rebuild(preserve: Bool = true, refreshInspector: Bool = true) {
    let h1Start=ProcessInfo.processInfo.systemUptime
    // SELFTEST HOOK: WO05H1SelfTest
    defer { Self.h1Measure("rebuild synchronous", h1Start) }
    guard !snapshotMode else { return }
    generation &+= 1
    let token = generation
    invalidateSkim()
    let snapshot = project
    lutResources = viewerColorResources(snapshot)
    let resources = lutResources
    var visibleIssues=resources.issues
    if let sequence=try? Editor.current(snapshot) {
      func hasMissing(_ item:TimelineItem)->Bool {
        if resources.issues.contains(where:{$0.itemID == item.id}) { return true }
        switch item.content {
        case .compound(let s),.storyline(let s):if s.items.contains(where:hasMissing) { return true }
        default:break
        }
        return item.connected.contains { hasMissing($0.item) }
      }
      for item in sequence.items where item.customLUT(for: item.effectiveInputProfile(in: snapshot)) == nil && hasMissing(item) {
        visibleIssues.append(LUTIssue(itemID:item.id,name:item.name,reason:"LUT missing"))
      }
    }
    lutIssueRanges=[]
    if let plan=try? RenderPlan.make(snapshot,sequencePath:snapshot.timelineHistory) {
      func issueRanges(_ nodes:[RenderNode]) {
        for node in nodes {
          if let issue=resources.issues.first(where:{$0.itemID == node.itemID}),let end=try? node.end { lutIssueRanges.append((node.start,end,issue)) }
          issueRanges(node.children)
        }
      }
      issueRanges(plan.roots)
    }
    root.timeline.lutIssues = visibleIssues
    if refreshInspector {
      root.inspector.refresh()
      root.inspector.refreshLUTSection()
    }
    updateStatus()
    let size = viewerSize()
    lastSize = size
    isRebuilding = true
    buildTask?.cancel()
    buildTask = Task {
      defer { if token == generation { isRebuilding = false; synchronizeViewerMotion(); scheduleViewerSettle() } }
      do {
        try await Task.sleep(for: .milliseconds(25))
        let playerMedia = motionMedia
        let package = try await builder.build(
          snapshot, viewerSize: size, sequencePath: snapshot.timelineHistory,
          media: playerMedia, resources:resources, previewPolicy:.allowLivePreview, renders: renderStoreForPlayer)   // WO10-P4: the timeline player only
        guard token == generation, !Task.isCancelled else { return }
        if !package.resolvedProfileAssets.isEmpty {
          if mutationsAllowed {
            let before=editor.project
            try editor.apply(.inputProfiles(package.resolvedProfileAssets))
            if editor.project != before { lutRevision &+= 1;dirty=true;autosave() }
          }
          lutResources=RenderResources.capture(project,package:self.package)
          root.timeline.lutIssues=lutResources.issues
          lutIssueRanges=[]
          @MainActor func resolvedRanges(_ nodes:[RenderNode]) {
            for node in nodes { if let issue=lutResources.issues.first(where:{$0.itemID == node.itemID}),let end=try? node.end { lutIssueRanges.append((node.start,end,issue)) };resolvedRanges(node.children) }
          }
          resolvedRanges(package.plan.roots);root.inspector.refreshLUTSection();updateStatus()
        }
        for diagnostic in package.diagnostics { print("Media degraded: \(diagnostic)") }
        root.status.toolTip = package.diagnostics.map(\.description).joined(separator: "\n")
        guard MetalFrameEngine.isAvailable else {
          root.status.stringValue =
            "Viewer unavailable: no Metal device. Timeline editing remains available."
          return
        }
        skimRenderer = SkimFrameRenderer(package, collectStatistics: skimStatsEnabled)
        if skimStatsEnabled || ProcessInfo.processInfo.environment["EDITBETTER_NAV_TRACE"] == "1" {
          print("SKIM PACKAGE renderSize=\(package.videoComposition.renderSize.width)x\(package.videoComposition.renderSize.height) viewerSize=\(size.width)x\(size.height) projectSize=\(snapshot.settings.width)x\(snapshot.settings.height) " + SkimPrefetchConfiguration.receipt())
          fflush(nil)
        }
        var renderedSnapshot=package.sourceProject
        for resolved in package.resolvedProfileAssets {
          if let i=renderedSnapshot.assets.firstIndex(where: { $0.id == resolved.id }) { renderedSnapshot.assets[i]=resolved }
        }
        timelinePlayerSnapshot=renderedSnapshot; timelinePlayerPackageURL=self.package
        timelinePlayerContext = viewerContextGeneration; timelinePlayerMedia = playerMedia
        let h1Load=ProcessInfo.processInfo.systemUptime
        try await playback.load(package, preservingTransport: preserve)
        // SELFTEST HOOK: WO05H1SelfTest
        Self.h1Measure("player load wall", h1Load)
        guard token == generation else { return }
        if let target = explicitSeek {
          explicitSeek = nil
          playback.navigate(target)
        } else if !preserve
          && SeekPolicy.rebuildSeek(position: playback.position, playhead: playhead)
        {
          playback.seek(playhead)
        }
        audioSkimmer.configure(project: project, media: motionMedia)
        isRebuilding = false
        if let skimmer, skimming { skim(skimmer, countMove: false) }
        updateStatus()
      } catch is CancellationError {} catch { if token == generation { notice(error) } }
    }
  }
  func refreshScope() {
    let began = sampledSkimTiming()
    defer { recordSkimTask("scopeRefresh", began: began) }
    guard !root.scopes.isHidden, let engine = scopeEngine else { return }
    let scale = root.scopes.window?.backingScaleFactor ?? 2
    let columns = max(16, Int((root.scopes.bounds.width - 60) * scale))  // 12/11: full width (luma had a third)
    let height = max(64, Int(root.scopes.bounds.height * scale / 2))
    guard let receipt = displayedFrame,
      receipt.contextGeneration == receiptContext,
      receipt.motionGeneration == motionGeneration else { return }
    let context = receiptContext, motion = motionGeneration, serial = receiptGeneration
    let callback: @Sendable (Result<ScopeFrame, Error>) -> Void = { [weak self] result in
      Task { @MainActor in
        guard let self, self.receiptContext == context,
          self.motionGeneration == motion, self.receiptGeneration == serial else { return }
        if case .success(let frame) = result { self.root.scopes.scopeFrame = frame }
      }
    }
    engine.submit(receipt.floatBuffer, columns: columns, height: height, completion: callback)
  }

  func scope() {
    synchronizeViewerMotion()
    let session = currentSession
    guard skimmer == nil || session.effectiveRate != 0 || activeSource != nil else { return }
    guard !root.viewer.holdingSkimForNavigation,
      !session.isPreparing, !session.awaitingNavigationFrame,
      let output = session.videoOutput
    else { return }
    let time = session.player.currentTime()
    var displayed = CMTime.invalid
    guard output.hasNewPixelBuffer(forItemTime: time),
      output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &displayed) != nil,
      let frameTime = try? session.frameRate.floor(Time(displayed.isNumeric ? displayed : time)),
      let receipt = session.scopeReceipt(at: frameTime)
    else { return }
    lastBuffer = receipt.buffer
    acceptMovingFrame(receipt.buffer, time: frameTime, context: activeSource == nil ? timelinePlayerContext : sourcePlayerContext, motion: motionGeneration)
  }
}
