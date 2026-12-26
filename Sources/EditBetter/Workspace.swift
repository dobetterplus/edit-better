@preconcurrency import AVFoundation
import AppKit
import CoreImage
import EditBetterCore
import UniformTypeIdentifiers

@MainActor final class Workspace: NSObject {
  /// SELFTEST counters (W6-USER, TEETH-FCP flash fix): rebuilt-player first frames that were not the playhead frame,
  /// and how many of those reached the viewer (must be 0).
  static var firstFrameElsewhereForChecks=0,firstFrameElsewherePresentedForChecks=0
  let window: TransportWindow, root: EditorRoot
  /// WO-08 (S0-B): lane 1's installable panel hooks, and the step-3 runtime state (turn, jobs). Workspace+StepThree.
  let panelHooks = StepThreePanelHooks(), stepThreeState = StepThreeState()
  private let mediaProtection = MediaProtection.shared.pin([])
  var viewerIsMoving = false
  var viewerContextGeneration: UInt64 = 0 {
    didSet { if oldValue != viewerContextGeneration { viewerContextChanged() } }
  }
  var colorSession: ColorEditSession?
  /// WO-05 R1-01 (ME-03b): the active motion drag, if any. Set and cleared only through the
  /// MotionHost conformance (MotionHost.swift) and `cancelMotionPreview(reason:)`.
  var motionSession: MotionEditSession?
  var kitSession: KitEditSession?
  /// WO-07 S0-B (K4, KY-10): the open mask drag and the in-flight key sample (the preview gate's `preview_drag` / `sampling`).
  var maskSession: MaskEditSession?, keySample: KeySampleToken?
  /// WO-05 lane 2 (MV-08): where Move Settings are remembered (`MoveRequest.defaultsKey`). The motion
  /// self-test swaps in a private suite so it never reads or writes Chris's settings.
  var moveDefaultsStore: UserDefaults = .standard
  /// WO-05 lane 2 (VI-04, VI-05): the one Moves menu behind the inspector popup and Clip ▸ Moves.
  lazy var movesMenu = MovesMenuController(self)
  /// WO-05 lane 2: the saved-moves library every lane-2 control reads and writes. Always
  /// `SavedMoveStore.shared` in the app; the motion self-test injects a store rooted in its own fresh
  /// temporary folder before anything runs (fix round 1, WO05-L2-IR01), so a test can never touch
  /// Chris's real My Moves library.
  var movesStore: SavedMoveStore = .shared
  struct H1LUTIdentity: Equatable {
    let itemID:UUID, name:String, effect:Effect, profile:InputProfile
  }
  struct H1ResourceKey: Equatable {
    let package:URL?, rows:[H1LUTIdentity], pairs:[ColorPreviewStore.Key:LUTReference], stamps:[String:SourceFileStamp]
    let missing:Set<String>
  }
  var h1ResourceCache:(H1ResourceKey,RenderResources)?
  var commandComparePairs:[ColorPreviewStore.Key:LUTReference] = [:]
  let viewerSettle = ViewerSettle()
  var motionGeneration: UInt64 = 0, receiptGeneration: UInt64 = 0, settleRequestGeneration: UInt64 = 0
  var colorRefreshQueued = false
  var restState=ViewerRestState()
  var displayedFrameContext: ViewerRenderContext?
  let viewerAvailabilityReadout=NSTextField(wrappingLabelWithString: "")
  var lastProxyPreviewGeneration: UInt64 = 0
  var retainedColorPreviews: [ColorPreviewStore.Key:Effect] = [:]
  var timelinePlayerSnapshot: Project?
  var timelinePlayerPackageURL: URL?, sourcePlayerPackageURL: URL?
  var timelinePlayerContext: UInt64 = 0, sourcePlayerContext: UInt64 = 0
  var timelinePlayerMedia: ViewerMedia = .original, sourcePlayerMedia: ViewerMedia = .original
  var settleTask: Task<Void, Never>?, settlePending = false
  var sourceViewerProject: Project?
  var sourceViewerReady = false, rulerMoving = false, trimMoving = false
  private var motionObservers: [NSKeyValueObservation] = []
  var displayedFrame: DisplayedFrameReceipt? { didSet { root.viewer.faceOverlay.setPresentation(displayedFrame?.faceStatus) } }
  var scopeRegionRefreshPending = false
  // SELFTEST HOOK: WO05H1SelfTest
  static var h1Timing = false
  // SELFTEST HOOK: WO05H1SelfTest
  static var h1Stages: [String: Double] = [:]
  static func h1Measure(_ name: String, _ start: Double) {
    if h1Timing { h1Stages[name, default: 0] += (ProcessInfo.processInfo.systemUptime-start)*1000 }
  }
  var editor = try! Editor(Project()) {
    didSet {
      seamClick = nil
      let h1Start=ProcessInfo.processInfo.systemUptime
      // SELFTEST HOOK: WO05H1SelfTest
      defer { Self.h1Measure("change handler", h1Start) }
      mediaProtection.replace(editor.protectedMediaURLs)
      if oldValue.project != editor.project && !originalProxyBookkeeping(from:oldValue.project,to:editor.project) {
        let next=viewerContextGeneration &+ 1
        if ColorProjectChange.isBookkeeping(from:oldValue.project,to:editor.project) {
          colorSession?.rebase(generation:next)
        }
        reconcileRetainedColorPreviews()
        viewerContextGeneration=next
        // N2-L3-06: Compare stays on only while it is still the pair for the selection's
        // current conversion; Undo back to the LUT row, or editing/removing the
        // conversion, turns it off instead of leaving a stale "Comparing" notice.
        if let compare=ColorPreviewStore.shared.compareConversion,
          (try? ColorCommandRouter.compareConversion(project:editor.project,selection:selection,chosen:commandComparePairs)) != compare {
          commandSetCompare(nil)
        }
      }
    }
  }
  /// Proxy bookkeeping does not alter an already-loaded original picture.
  /// Input-profile, path, root/effect, settings and document changes still invalidate.
  private func originalProxyBookkeeping(from old:Project,to new:Project) -> Bool {
    guard !isRebuilding,currentSession.package != nil,motionMedia == .original,
      (activeSource == nil ? timelinePlayerMedia : sourcePlayerMedia) == .original else { return false }
    func originalBasis(_ p:Project) -> Project {
      var p=p
      for i in p.assets.indices {
        p.assets[i].proxy=nil;p.assets[i].proxyFailure=nil;p.assets[i].proxyCancelled=nil;p.assets[i].proxyRequestedSize=nil
      }
      return p
    }
    let unchanged=old != new && originalBasis(old) == originalBasis(new)
    if unchanged, ProcessInfo.processInfo.environment["EDITBETTER_VIEWER_FEEL_CASE"] == "S-1c" {
      print("S1c BOOKKEEPING original picture unchanged; context and decoded sources retained")
    }
    return unchanged
  }
  var project: Project { volumePreviewProject ?? editor.project }
  private var volumePreviewProject: Project?, volumeSession: VolumeEditPreview?
  let driveTraceEnabled = ProcessInfo.processInfo.environment["EDITBETTER_NAV_TRACE"] == "1"
  var expandingDropReserve = false
  var volumePreviewActive: Bool { volumeSession != nil }
  @discardableResult func beginVolume(_ ids: Set<UUID>) -> Bool {
    guard mutationsAllowed, previewBlockedReason == nil, window.attachedSheet == nil, NSApp.modalWindow == nil, previewStartAllowed(.volume), let seq = try? Editor.current(editor.project) else { return false }
    let resolved = AudioVolume.targets(in: seq, selection: ids)
    guard !resolved.isEmpty else { volumeReceipt("notApplied=emptyAudioTargets"); return false }
    volumeSession = VolumeEditPreview(project: editor.project, selection: ids)
    volumeReceipt("begin=true", targets: ids)
    return true
  }
  func previewVolume(delta: Double? = nil, value: Double? = nil) {
    guard var session = volumeSession, mutationsAllowed else { return }
    do {
      if let delta { volumePreviewProject = try session.preview(delta: delta) }
      else if let value { volumePreviewProject = try session.preview(value: value) }
      volumeSession = session
      audioSkimmer.configure(project: project, media: motionMedia)
      root.timeline.refresh()
      root.inspector.refresh()
      volumeReceipt("preview=true operation=\(session.operation)")
    } catch { notice(error) }
  }
  func finishVolume(commit: Bool) {
    guard let session = volumeSession else { return }
    volumePreviewProject = nil
    volumeSession = nil
    if commit { apply(session.operation) }
    else {
      audioSkimmer.configure(project: project, media: motionMedia)
      root.timeline.refresh()
      root.inspector.refresh()
      volumeReceipt("cancelled=true")
    }
    if deferredAutosave { deferredAutosave = false; autosave() }
    if deferredWarm { deferredWarm = false; warmCaches() }
  }
  func volumeReceipt(_ message: String, targets ids: Set<UUID>? = nil) {
    guard driveTraceEnabled || skimStatsEnabled else { return }
    let ids = ids ?? volumeSession?.selection ?? selection
    let targets = (try? Editor.current(project)).map { AudioVolume.targets(in: $0, selection: ids) } ?? []
    let receipt: [String: Any] = [
      "selection": selection.map(\.uuidString).sorted(), "mutationsAllowed": mutationsAllowed,
      "focus": String(describing: focus), "message": message,
      "targetIDs": targets.map { $0.0.uuidString },
      "values": targets.map { ["id": $0.0.uuidString, "db": $0.1] as [String: Any] },
    ]
    if let data = try? JSONSerialization.data(withJSONObject: receipt, options: .sortedKeys) {
      print("VOLUME " + String(decoding: data, as: UTF8.self))
      fflush(nil)
    }
  }
  var documentSession: ProjectDocumentSession?
  var documentWatcher: ProjectFileWatcher?
  var backupTimer: Timer?
  var backupClock = BackupClock()
  var backupGate = AutosaveReportGate(), retentionGate = AutosaveReportGate()
  var backendUnattended = false, outsideSheetPending = false, upgradeBackupReady = true
  var selectedLegacyFolders: [URL] = []
  var pendingClipboardBookmarks: [UUID: Data] = [:]
  var lastBackupFailure: String?
  var quitAfterOutsideResolution = false, quitRequested = false
  var latestBackupURL: URL?
  var deletingGenerated = false
  var lutIssueRanges:[(Time,Time,LUTIssue)]=[]
  var lutResources = RenderResources.empty
  var lutRevision: UInt64 = 0
  var lutRequests = LUTRequestBook()
  var lutSelectionTask: Task<Void,Never>?
  var lutDocumentGeneration: UInt64 { documentGeneration }

  let audioSkimmer = AudioSkimmer()
  var audioSkimming = UserDefaults.standard.object(forKey: "AudioSkimming") as? Bool ?? true
  var skimStatsEnabled = false
  var skimStatistics = SkimStatistics()
  private var skimTimingSample = 0
  func sampledSkimTiming() -> Double? {
    guard skimStatsEnabled else { return nil }
    skimTimingSample += 1
    return skimTimingSample % 16 == 1 ? ProcessInfo.processInfo.systemUptime : nil
  }
  func recordSkimTask(_ name: String, began: Double?) {
    guard skimStatsEnabled, let began else { return }
    skimStatistics.task(name, seconds: ProcessInfo.processInfo.systemUptime - began)
  }
  var mainQueueProbe: MainQueueProbe?
  var deferredWarm = false, deferredAutosave = false
  var deferredProxyProgress: [UUID: Double] = [:]
  var sweeping: Bool { skimmer != nil && ProcessInfo.processInfo.systemUptime - lastPointerAt < 0.05 }
  var libraryTimer: Timer?
  var libraryWasAvailable = false
  var proxyRetry = ProxyRetryBackoff()
  var cachedLibraryRoutes: LibraryManifest?
  private func proxyReady(at time: Time) -> Bool {
    if let id = activeSource, let asset = project.assets.first(where: { $0.id == id }) {
      return ProxyPolicy.displayAsset(asset, mode: .proxy).path != asset.path
    }
    guard let plan = playback.package?.plan else { return false }
    return plan.segments.contains { segment in
      guard segment.components != .audioOnly, segment.start <= time,
        (try? segment.end).map({ time < $0 }) == true,
        let original = project.assets.first(where: { $0.id == segment.asset.id }) else { return false }
      // RenderPlan's segment.asset already has its proxy path substituted. Validate
      // against the original identity, never against that substituted identity.
      return ProxyPolicy.displayAsset(original, mode: .proxy).path != original.path
    }
  }
  func mediaForFrame(at time: Time, moving: Bool) -> ViewerMedia {
    ViewerMediaPolicy.decide(moving: moving, proxyReady: proxyReady(at: time),
      libraryConnected: LibraryAvailability.shared.available,
      override: ProcessInfo.processInfo.environment["EDITBETTER_VIEWER_MEDIA"])
  }
  var viewerTimelineTime: Time {
    // Review fixtures can draw a skimmer without displaying a skim frame.
    // Settle the actual viewer basis, not that decorative timeline overlay.
    if lastPresentedSkim?.0 == skimPipeline.epoch, let skimmer { return skimmer }
    return playhead
  }
  var viewerMedia: ViewerMedia {
    mediaForFrame(at: activeSource == nil ? viewerTimelineTime : sourcePlayback.requestedPosition, moving: viewerIsMoving)
  }
  // Keep a proxy-capable player composition for the whole timeline: individual
  // layers fall back to their originals. Starting motion never reloads the player.
  var motionMedia: ViewerMedia {
    let assets = activeSource.flatMap { id in project.assets.first { $0.id == id }.map { [$0] } } ?? project.assets
    return ViewerMediaPolicy.decide(moving: true,
      proxyReady: assets.contains { ProxyPolicy.displayAsset($0, mode: .proxy).path != $0.path },
      libraryConnected: LibraryAvailability.shared.available,
      override: ProcessInfo.processInfo.environment["EDITBETTER_VIEWER_MEDIA"])
  }
  var skimCompositionGeneration: UInt64 = 0
  var skimPipeline = SkimPipeline(
    epoch: SkimEpoch(document: 0, composition: 0, media: .proxy))
  var skimPending: [(SkimRequest, TimedSkimFrame, Double)] = []
  var skimDisplayLink: CADisplayLink?
  var pointerOverlayDirty = false, scopeRestPending = false, lastPointerAt: Double = 0,
    displayLinkActive = false
  var lastPresentedSkim: (SkimEpoch, Time, String?)?
  var trimTask: Task<Void, Never>?
  var trimToken: UInt64 = 0
  var pendingTrim: (TrimFeedback, Project)?
  var beforeOpening: ((URL) async -> Void)?
  var beforeRelinking: ((Asset, URL) async -> Void)?
  var onSkimPresented: ((SkimEpoch, Time) -> Void)?
  var currentSkimEpoch: SkimEpoch { skimPipeline.epoch }
  var hasUndo: Bool { editor.canUndo }
  var replacementRequests = ReplacementRequests()
  var mutationsAllowed: Bool { !replacementRequests.pending && documentSession?.readOnly != true }
  var documentGeneration: UInt64 = 0
  var renderUI = RenderUIState()   // WO10-P4: the render dots' cache and the render jobs (Workspace+Render)
  var skimRenderer: SkimFrameRenderer?
  var isRebuilding = false
  var explicitSeek: Time?
  var package: URL?, dirty = false, snapshotMode: Bool
  var xmlReportPanel: NSPanel?
  var preparingExport=false
  var exportController: ExportSheet?
  let playback = PlaybackSession(), sourcePlayback = PlaybackSession(),
    builder = CompositionBuilder(), cache = MediaCache()
  var selection: Set<UUID> = [] {
    didSet {
      if oldValue != selection {
        seamClick = nil
        colorSession?.cancel()
        keyerSelectionChanged()
        if ColorPreviewStore.shared.compareConversion != nil { commandSetCompare(nil) }
        // Picking a clip hands the inspector back to that clip (a selected caption holds its top).
        if !selection.isEmpty { root.captionLane.selectedPage = nil }
      }
    }
  }
  var seamClick: UUID?
  var edge: TimelineHit = .empty { didSet { seamClick = nil } }
  var browserSelection: UUID?,
    sourceRanges: [UUID: SourceRange] = [:], activeSource: UUID?
  var viewport = TimelineViewportState()
  var fitMode: Bool {
    get { viewport.fitted }
    set { viewport.setFitted(newValue) }
  }
  var zoom: CGFloat {
    get { viewport.zoom }
    set { viewport.setZoom(newValue) }
  }
  func viewportLayout(_ size: CGSize) throws -> TimelineLayout {
    try TimelineLayout.make(project, zoom: zoom, size: size, fitted: fitMode, expandedReserve: expandingDropReserve || snapshotMode)
  }
  var pointerOverTimeline = false
  var positionKind: TimelineFollowKind = .discrete
  var tool: TimelineTool = .select, snapping = true, skimming = true
  var playhead = Time.zero { didSet { if oldValue != playhead { viewerTimeChanged() } } }
  var skimmer: Time? { didSet { if oldValue != skimmer { viewerTimeChanged() } } }
  var proxyProgress: [UUID: Double] = [:]
  var proxyJobs: [UUID: Task<Void, Never>] = [:]
  var proxyJobState = ProxyJobBookkeeping()
  var proxyReconcileSequence: UInt64 = 0
  var proxyStatus: String?
  var scopeEngine = try? MetalScopes()
  var previews: [UUID: MediaPreview] = [:], keys = ShuttleKeys()
  private var captureNavigationError = false
  var hasActiveNotice: Bool { noticeState.isActive(now: ProcessInfo.processInfo.systemUptime) }
  func requireCleanCapture() throws {
    if hasActiveNotice || captureNavigationError {
      let reason =
        "activeNotice=\(hasActiveNotice) notice=\(noticeState.text ?? "none") navigationError=\(captureNavigationError) playhead=\(playhead) session=\(playback.navigationDiagnostic)"
      FileHandle.standardError.write(Data("LIVE CAPTURE REFUSED: \(reason)\n".utf8))
      throw EditError.invalid("Live capture refused: \(reason)")
    }
    try CaptureIntegrity.validate(activeNotice: false)
  }
  var noticeState = NoticeState(), lastScopeImage: CGImage?, lastSkimImage: CGImage?
  private var events = WorkspaceEvents()
  var rewarm = ThumbnailRewarm()
  var rewarmTask: Task<Void, Never>?
  private var noticeTask: Task<Void, Never>?
  var snapshotRange: ClosedRange<Time>?
  var timelineRange: ClosedRange<Time>? {
    if let snapshotRange { return snapshotRange }
    if let a = playback.rangeIn, let b = playback.rangeOut, b >= a { return a...b }
    return nil
  }
  var generation: UInt64 = 0, skimGeneration: UInt64 = 0, cacheGeneration: UInt64 = 0
  var buildTask: Task<Void, Never>?, skimTask: Task<Void, Never>?,
    resizeTask: Task<Void, Never>?, newPanel: NewProjectPanel?
  var warmTask: Task<Void, Never>?
  var lastSize: CGSize?, rangeAnchor: Time?, lastBuffer: CVPixelBuffer?
  private var timer: Timer?,
    scopeTimer: Timer?
  var gate = AutosaveReportGate()
  var lastSkimBuffer: CVPixelBuffer?
  let requestedContentSize: NSSize
  init(size: NSSize, snapshot: Bool, liveCapture: Bool = false, registerServices: Bool = true) {
    requestedContentSize = size
    snapshotMode = snapshot
    backendUnattended = snapshot || liveCapture
    window = TransportWindow(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: snapshot ? [.borderless] : [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    root = EditorRoot(frame: NSRect(origin: .zero, size: size))
    super.init()
    NotificationCenter.default.addObserver(self, selector: #selector(scopeRegionChanged), name: .editBetterScopeRegionChanged, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(inspectorTextDidEndEditing(_:)), name: NSControl.textDidEndEditingNotification, object: nil)
    window.isReleasedWhenClosed = false
    window.title = "Edit Better"
    window.appearance = NSAppearance(named: .darkAqua)
    window.backgroundColor = NSColor(cgColor: Night.ground)!
    if !snapshot {
      window.titlebarAppearsTransparent = true
      window.titleVisibility = .hidden
      window.titlebarSeparatorStyle = .none
    }
    // The layout needs 1000x650 of CONTENT; a frame minimum would let the title bar eat into it (pane vanished, timeline collapsed).
    window.contentMinSize = NSSize(width: 1000, height: 650)
    window.contentView = root
    root.bind(self)
    installClaudePanel()   // WO-08 LP-H1: the Claude slot shows lane 1's panel (the step-0 stub until then)
    viewerAvailabilityReadout.font = .systemFont(ofSize:10)
    viewerAvailabilityReadout.textColor = .systemOrange
    viewerAvailabilityReadout.backgroundColor = NSColor(calibratedWhite:0.045,alpha:1)
    viewerAvailabilityReadout.drawsBackground=true; viewerAvailabilityReadout.isHidden=true
    root.scopes.addSubview(viewerAvailabilityReadout)
    window.command = { [weak self] event, down in self?.key(event, down: down) ?? false }
    for session in [playback, sourcePlayback] {
      motionObservers.append(session.player.observe(\.rate, options: [.new]) { [weak self] _, _ in
        Task { @MainActor in self?.synchronizeViewerMotion() }
      })
      session.onNavigationCancelled = { [weak self] in self?.invalidateSkim() }
      session.onWillReplace = { [weak self, weak session] token in
        guard let self, let session, self.currentSession === session else { return }
        self.retainFrame()
        self.root.viewer.beginReplacement(token)
      }
      session.onReplacementAborted = { [weak self, weak session] token in
        guard let self, let session, self.currentSession === session else { return }
        self.root.viewer.endReplacement(token)
      }
      session.onFirstFrame = { [weak self, weak session] image in
        guard let self, let session, self.currentSession === session else { return }
        self.lastBuffer = nil
        self.lastSkimImage = nil
        // TEETH-FCP drive 10/28 (flash on row landing): a rebuilt player's first frame sits at the player's OWN
        // transport position, which can be another frame than the paused playhead. Keep the current picture then;
        // the settle below renders the playhead frame. SELFTEST HOOK: EB_FAULT_VIEWER_FIRSTFRAME=1 restores the flash.
        let rate=self.project.settings.frameRate
        let elsewhere=self.displayedFrame != nil && (try? rate.floor(session.position)) != (try? rate.floor(self.playhead))
        if elsewhere { Self.firstFrameElsewhereForChecks += 1;print("VIEWER FIRST FRAME at \(MotionTime.seconds(session.position)) s, playhead \(MotionTime.seconds(self.playhead)) s: kept the current picture");fflush(nil) }
        let show = !elsewhere || ProcessInfo.processInfo.environment["EB_FAULT_VIEWER_FIRSTFRAME"] == "1"
        if elsewhere && show { Self.firstFrameElsewherePresentedForChecks += 1 }
        // Always arm the cover release (Sol read r2 HIGH): only the picture swap is skipped.
        self.root.viewer.firstFrameReady(image,showPicture:show)
        if show { self.lastScopeImage = image }
        self.releaseDisplayedColorPreviews()
        self.scheduleViewerSettle()
        self.refreshScope()
      }
      session.onNavigationFrame = { [weak self, weak session] _, image in
        guard let self, let session, self.currentSession === session else { return }
        self.lastBuffer = nil
        self.lastSkimImage = nil
        self.lastScopeImage = image
        if self.viewerIsMoving || self.displayedFrame == nil { self.root.viewer.navigationFrameReady(image) }
        self.scheduleViewerSettle()
        self.refreshScope()
      }
      session.onPresentedBuffer = { [weak self, weak session] time, buffer in
        guard let self, let session, self.currentSession === session,
          !self.root.viewer.holdingSkimForNavigation
        else { return }
        self.lastBuffer = buffer
        self.lastSkimBuffer = nil
        self.synchronizeViewerMotion()
        self.acceptMovingFrame(buffer, time: time, context: session === self.playback ? self.timelinePlayerContext : self.sourcePlayerContext, motion: self.motionGeneration)
      }
      let tracing =
        liveCapture || ProcessInfo.processInfo.environment["EDITBETTER_NAV_TRACE"] == "1"
      if tracing {
        session.onNavigationDiagnostic = { message in
          FileHandle.standardError.write(Data((CaptureIntegrity.traceLine(message) + "\n").utf8))
        }
      }
      session.onError = { [weak self, weak session] error in
        if tracing {
          FileHandle.standardError.write(
            Data((CaptureIntegrity.traceLine(String(describing: error), error: true) + "\n").utf8))
        }
        guard let self, let session else { return }
        if self.currentSession === session { self.root.viewer.navigationFailed() }
        if liveCapture { self.captureNavigationError = true }
        if self.currentSession === session, session === self.playback,
          let item = session.player.currentItem, let actual = try? Time(item.currentTime())
        {
          self.playhead = (try? session.frameRate.floor(actual)) ?? actual
          self.root.timeline.overlayChanged()
        }
        self.notice(error)
      }
    }
    playback.onPosition = { [weak self] time in
      guard let self else { return }
      if self.isRebuilding || self.explicitSeek != nil { return }
      let decision = self.events.playback(time)
      self.playhead = decision.position ?? time
      self.followPlayhead(
        self.playhead, kind: self.playback.player.rate != 0 ? .continuous : self.positionKind)
      self.root.timeline.receive(decision.timelineChange ?? .transport)
      self.root.ruler.needsDisplay = true
      self.synchronizeViewerMotion()
      self.updateStatus()
    }
    sourcePlayback.onPosition = { [weak self] _ in self?.synchronizeViewerMotion(); self?.viewerTimeChanged(); self?.updateStatus() }
    root.viewer.videoLayer.player = playback.player
    root.viewer.onBackingSizeChanged = { [weak self] in self?.resized() }
    root.viewer.onPlay = { [weak self] in self?.togglePlayback() }
    NotificationCenter.default.addObserver(
      forName: NSWindow.didResignKeyNotification, object: window, queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        self?.keys = ShuttleKeys()
        self?.currentSession.pause()
      }
    }
    if !snapshot && !liveCapture {
      timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
        Task { @MainActor in self?.refreshDocumentLock(); self?.autosave() }
      }
      RunLoop.main.add(timer!, forMode: .common)
    }
    if !snapshot {
      scopeTimer = Timer(timeInterval: 1.0/60, repeats: true) { [weak self] _ in
        Task { @MainActor in
          guard let self else { return }
          self.scope()
          if !self.viewerIsMoving, self.displayedFrame == nil { self.scheduleViewerSettle() }
        }
      }
      RunLoop.main.add(scopeTimer!, forMode: .common)
    }
    if registerServices { startBackupTimer() }
    root.needsLayout = true
    root.layoutSubtreeIfNeeded()
    root.refresh()
    restoreInitialFocus()
    if registerServices { CommandEndpoint.startIfEnabled(host: self) }
    // WO-08 lane M hook (delta 3.6): the four starter camera moves, offered once (never overwrites, never re-adds one
    // Chris deleted). Not in snapshot / live-capture launches (checks use their own moves folders).
    if registerServices && !snapshot && !liveCapture {
      do { let added = try StarterMoves.seedIfNeeded(store: SavedMoveStore.shared, rate: editor.project.settings.frameRate)
        if !added.isEmpty { print("STARTER MOVES added: \(added.joined(separator: ", "))") } }
      catch { print("STARTER MOVES not seeded: \(error)") }
    }
    updateStatus()
  }
  var currentSession: PlaybackSession { activeSource == nil ? playback : sourcePlayback }
  var sourceRange: SourceRange? {
    guard let id = browserSelection else { return nil }
    return sourceRanges[id] ?? SourceRange(assetID: id)
  }
  func restoreInitialFocus() {
    let decision = events.requestFocus()
    if decision.focus == .timeline {
      window.initialFirstResponder = root.timeline
      events.focusResult(window.makeFirstResponder(root.timeline))
    }
  }
  func configure(_ project: Project, package: URL?, diskIdentity: ProjectDiskIdentity? = nil) throws {
    // WO-08 TU-05: a document replaced mid-turn closes the turn on the OLD editor first (jobs cancelled first).
    closeOpenTurn(stopped: true)
    colorSession?.cancel()
    // WO-05 ME-03b: cancel a motion drag first (silently: the document is being replaced), BEFORE the
    // viewer settle is cancelled, so its re-render request can never outlive this configure.
    cancelMotionPreview(reason: nil)
    cancelKitPreview(reason: nil)
    keyerCancelMaskPreview(); keyerCancelKeySample()
    cancelViewerSettle(clear:true)
    invalidateDisplayedReceipt()
    viewerContextGeneration &+= 1
    ColorPreviewStore.shared.clear()
    // ME-03b(5): a reopened project with the same item ids never shows an old preview.
    MotionPreviewStore.shared.clear()
    keyerDocumentReplaced()
    retainedColorPreviews.removeAll()
    commandComparePairs.removeAll()
    finishVolume(commit: false)
    cancelMotionPreview(reason: nil)
    cancelKitPreview(reason: nil)
    keyerCancelMaskPreview(); keyerCancelKeySample()
    root.viewer.transformOverlay.host = self
    root.animationEditor.host = self
    var project = project
    let originalEditor = try Editor(project)
    var upgraded = project; upgraded.version = Project.currentVersion
    let upgradedEditor = try Editor(upgraded)
    try prepareDocument(project, package: package, expectedIdentity: diskIdentity)
    if documentSession?.readOnly != true, upgradeBackupReady { project.version = Project.currentVersion }
    for job in proxyJobs.values { job.cancel() }
    proxyJobs = [:]
    proxyJobState = ProxyJobBookkeeping()
    proxyProgress = [:]
    lutSelectionTask?.cancel()
    lutRequests.removeAll()
    lutRevision &+= 1
    documentGeneration &+= 1
    generation &+= 1
    cacheGeneration &+= 1
    warmTask?.cancel()
    rewarmTask?.cancel()
    rewarm = ThumbnailRewarm()
    buildTask?.cancel()
    skimTask?.cancel()
    resizeTask?.cancel()
    playback.pause()
    sourcePlayback.unload()
    skimRenderer = nil
    root.viewer.endAnyReplacement()
    root.viewer.videoLayer.player = playback.player
    lastBuffer = nil
    sourceRanges = [:]
    explicitSeek = nil
    isRebuilding = false
    editor = project.version == upgraded.version ? upgradedEditor : originalEditor
    pendingClipboardBookmarks = [:]
    selectedLegacyFolders = []
    self.package = package
    lutResources = RenderResources.capture(project,package:package)
    root.timeline.lutIssues = lutResources.issues
    dirty = false
    selection = []
    playhead = .zero
    positionKind = .discrete
    snapshotRange = nil
    activeSource = nil
    previews = [:]
    browserSelection = project.assets.first?.id
    root.refresh()
    fit()
    noticeTask?.cancel()
    noticeState = NoticeState()
    lastScopeImage = nil
    lastSkimImage = nil
    lastSkimBuffer = nil
    root.scopes.waveform = nil
    root.layoutSubtreeIfNeeded()
    root.timeline.refresh()
    revealStoryline(reason: "configure")
    root.status.stringValue = WorkspaceConfiguration.make(project).initialStatus
    restoreInitialFocus()
    updateStatus()
    showMigrationNotes(editor.project.migrationNotes)
    if !snapshotMode {
      invalidateSkim()
      rebuild(preserve: false)
      warmCaches()
      startProxies()
      resumeGraphicChanges()
    }
  }
  func notice(_ error: Error) {
    // WO-08 TU-02: a hand edit refused because Claude holds the turn says so in plain words.
    if case EditError.invalid(let code) = error, code == "claude_turn" {
      noticeState.show(ClaudeTurnState.workingStatus, now: ProcessInfo.processInfo.systemUptime); updateStatus(); return
    }
    noticeState.show(String(describing: error), now: ProcessInfo.processInfo.systemUptime)
    updateStatus()
    Feedback.beep(reason:String(describing:error),snapshot:snapshotMode)
    if !snapshotMode {
      noticeTask?.cancel()
      noticeTask = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
        self?.updateStatus()
      }
    }
  }
  func report(_ error: Error) {
    if backendUnattended {
      print("Unattended: \(error)")
      return
    }
    if String(describing: error).contains("Original inventory") { showInventoryRefusal(error); return }
    let alert = NSAlert()
    alert.messageText = "Edit Better"
    alert.informativeText = String(describing: error)
    alert.runModal()
  }
  func timecode(_ time: Time) -> String {
    Timecode.format(time, rate: project.settings.frameRate)
  }
  func updateStatus() {
    synchronizeViewerMotion()
    refreshViewerAvailabilityReadout()
    // WO-05 lane 2 (VI-02): the video inspector shows the values AT THE PLAYHEAD.
    root.inspector.effectStack.video.playheadMayHaveMoved(moving: viewerIsMoving)
    root.inspector.volumeKeysPlayheadMoved(moving: viewerIsMoving)  // WO-06 Night B: the Volume diamond follows the playhead
    root.inspector.editors.maskSection.playheadMayHaveMoved(moving: viewerIsMoving)  // F83: mask fields + ◆ follow the playhead
    syncFocusTarget()
    let target=skimmer ?? playhead
    root.viewer.lutWarning=lutIssueRanges.first { $0.0 <= target && target < $0.1 }.map { "\($0.2.name): \($0.2.reason) — showing flat" }
    let session = currentSession
    let mode =
      activeSource.flatMap { id in
        project.assets.first { $0.id == id }.map { URL(fileURLWithPath: $0.path).lastPathComponent }
      } ?? "Project"
    let inTime = snapshotRange?.lowerBound ?? session.rangeIn
    let outTime = snapshotRange?.upperBound ?? session.rangeOut
    let transport = TransportStatus.make(
      project: project,
      position: activeSource == nil ? playhead : session.requestedPosition,
      selectionCount: selection.count, mode: mode, inPoint: inTime, outPoint: outTime)
    if documentSession?.sourceUnavailable == true {
      root.status.stringValue = "Project drive isn't connected · autosave paused"
      root.refreshDocumentBanner(); return
    }
    if let documentSession, documentSession.readOnly || documentSession.outsideChanged {
      let documentNotice = documentSession.readOnly ? "Read-only · another instance owns this project. Take over or Save a copy." : "Changed outside Edit Better · autosave suspended. Reload or resolve when saving."
      root.status.stringValue = documentSession.readOnly ? noticeState.displayed(documentNotice,now:ProcessInfo.processInfo.systemUptime) : documentNotice
      if documentSession.readOnly { root.status.toolTip = noticeState.text }
      root.refreshDocumentBanner()
      return
    }
    root.refreshDocumentBanner()
    if replacementRequests.pending {
      root.status.stringValue = "Opening…"
      return
    }
    // N2-I1-09 / N2-L3-03: the Compare notice joins the normal status text instead of
    // hiding proxy progress, settle failures and notices for as long as Compare is on.
    let compare=compareNotice.map { "    " + $0 } ?? ""
    if let running = proxyProgress.first,
      let asset = project.assets.first(where: { $0.id == running.key })
    {
      proxyStatus =
        "Making quick-play copy · \(URL(fileURLWithPath:asset.path).lastPathComponent) · \(Int(running.value*100))%"
    }
    if let status=viewerSettleStatus {
      root.status.stringValue=status+compare
      root.status.toolTip=noticeState.text
      return
    }
    root.status.stringValue = noticeState.displayed(
      transport + (proxyStatus.map { "    " + $0 } ?? "") + (viewerSettleStatus.map { "    " + $0 } ?? "") + (viewerIsMoving && viewerMedia == .original ? "    Moving on original (no available proxy or check override)" : "") + compare, now: ProcessInfo.processInfo.systemUptime
    )
  }
  func refreshSelection() {
    root.inspector.refresh()
    root.inspector.refreshLUTSection()
    root.timeline.invalidate()
    root.browser.needsDisplay = true
    updateStatus()
  }
  func alignWorkspaceGrid() throws {
    let grid = try WorkspaceFrameGrid(playhead: playhead, range: snapshotRange, anchor: rangeAnchor)
      .aligned(to: project.settings.frameRate)
    playhead = grid.playhead
    snapshotRange = grid.range
    rangeAnchor = grid.anchor
  }
  func menuEnabled(_ command: EditorCommand) -> Bool {
    guard DocumentDecisions.commandAllowed(command, replacementPending: replacementRequests.pending, readOnly: documentSession?.readOnly == true, sheetActive: window.attachedSheet != nil, historyLocked: editor.historyOwner != nil) else { return false }
    if command == .reloadProject { return documentSession?.outsideChanged == true }
    if command == .saveFrame { return stillFrameTime != nil }
    if [.copy, .cut, .paste, .pasteConnected].contains(command), !FocusPolicy.allows(command, focus: focus) { return false }
    // WO-05 lane 2: keyframe and move commands act on the selected picture clips.
    if [.toggleKeyframe, .previousKeyframe, .nextKeyframe, .punchIn, .pushIn, .snapZoom].contains(command), motionTargets.isEmpty { return false }
    // Integration 11: Delete with a selected volume key has no clip selection, but it is a live command.
    if command == .delete, root.timeline.hasSelectedVolumeKey { return true }
    if EditorCommand.faceColorCommands.contains(command) { return faceColorMenuEnabled(command) }
    return CommandRouter.menuEnabled(
      command, canUndo: editor.canUndo, canRedo: editor.canRedo, selection: selection, outsideChanged: documentSession?.outsideChanged == true)
  }
  var focus: EditorFocus {
    guard let view = window.firstResponder as? NSView else { return .other }
    if view === root.timeline || view.isDescendant(of: root.timeline) { return .timeline }
    if view === root.viewer || view.isDescendant(of: root.viewer) { return .viewer }
    if view === root.browser || view.isDescendant(of: root.browser) { return .browser }
    if view === root.inspector || view.isDescendant(of: root.inspector) { return .inspector }
    return .other
  }
  var editTime: Time {
    TimelineEditTarget.time(
      playhead: playhead, skimmer: skimmer, enabled: skimming, pointerInside: pointerOverTimeline)
  }
  func editContext() -> EditContext {
    var context = TimelineEditTarget.context(
      project: project, selection: selection, playhead: playhead,
      skimmer: skimmer, enabled: skimming, pointerInside: pointerOverTimeline, source: sourceRange,
      edge: edge)
    context.seamClick = seamClick
    return context
  }
  func command(_ command: EditorCommand, origin: CommandOrigin = .menu) {
    let volumeKey = command == .volumeUp || command == .volumeDown
    guard DocumentDecisions.commandAllowed(command, replacementPending: replacementRequests.pending, readOnly: documentSession?.readOnly == true, sheetActive: window.attachedSheet != nil, historyLocked: editor.historyOwner != nil) else {
      if volumeKey { volumeReceipt("notApplied=mutationsAllowed") }
      // WO-08 TU-02: Undo / Redo / edits refused during Claude's turn say why.
      if editor.historyOwner != nil { motionStatus(ClaudeTurnState.workingStatus); return }
      updateStatus()
      return
    }
    guard
      CommandRouter.route(
        command, origin: origin, focus: focus, canUndo: editor.canUndo, canRedo: editor.canRedo)
        == .execute
    else {
      if volumeKey { volumeReceipt("notApplied=focusPolicyOrCommandRouter") }
      Feedback.beep(reason:"command refused by focus or history",snapshot:snapshotMode)
      return
    }
    do {
      if let appearance = project.clipAppearance.applying(command) {
        apply(.appearance(appearance))
        return
      }
      switch command {
      case .undo:
        stepThreeState.graphicPreview?.clear(cancel:true)
        finishVolume(commit: false)
        cancelMotionPreview()
        cancelKitPreview()
        keyerCancelMaskPreview(); keyerCancelKeySample()
        viewport.modelOrSizeChanged()
        lutRevision &+= 1
        let oldRate = project.settings.frameRate
        editor.undo()
        resumeGraphicChanges()
        audioSkimmer.configure(project: project, media: motionMedia)
        volumeReceipt("undo=true")
        startProxies()
        if project.settings.frameRate != oldRate { try alignWorkspaceGrid() }
        dirty = true
        root.refresh()
        showTimeline(rebuildNow: false)
        rebuild()
      case .redo:
        stepThreeState.graphicPreview?.clear(cancel:true)
        finishVolume(commit: false)
        cancelMotionPreview()
        cancelKitPreview()
        keyerCancelMaskPreview(); keyerCancelKeySample()
        viewport.modelOrSizeChanged()
        lutRevision &+= 1
        let oldRate = project.settings.frameRate
        editor.redo()
        resumeGraphicChanges()
        audioSkimmer.configure(project: project, media: motionMedia)
        volumeReceipt("redo=true")
        startProxies()
        if project.settings.frameRate != oldRate { try alignWorkspaceGrid() }
        dirty = true
        root.refresh()
        showTimeline(rebuildNow: false)
        rebuild()
      case .selectTool:
        tool = .select
        root.refresh()
      case .bladeTool:
        tool = .blade
        root.refresh()
      case .trimTool:
        tool = .trim
        root.refresh()
      case .positionTool:
        tool = .position
        root.refresh()
      case .snap:
        snapping.toggle()
        root.refresh()
      case .toggleAudioSkimming: toggleAudioSkimming()
      case .skim:
        skimming.toggle()
        if !skimming { endSkim() }
        root.refresh()
      case .zoomIn: zoomInFocused()
      case .zoomOut: zoomOutFocused()
      case .fit: fitFocused()
      case .importMedia: importDialog()
      case .newProject: newProject()
      case .openProject: openDialog()
      case .save: saveManual()
      case .copy: try copyClips()
      case .cut: try copyClips(); apply(.named("Cut", .delete(selection)))
      case .paste: try pasteClips(asConnected: false)
      case .pasteConnected: try pasteClips(asConnected: true)
      case .openBackup: openBackupSheet()
      case .deleteGenerated: deleteGeneratedSheet()
      case .duplicateProject: duplicateProject(snapshot: false)
      case .snapshotProject: duplicateProject(snapshot: true)
      case .exportXML: exportXML()
      case .saveFrame: saveFrame()
      case .reloadProject: reloadOutsideProject()
      case .takeOver: takeOverDocument()
      case .saveCopy: _ = saveMineAsCopy()
      case .removeRecent: removeUnavailableRecent()
      case .export:
        if let exportController, exportController.bringToFrontIfActive() { return }
        requestExport()
      case .scopes:
        root.scopes.isHidden.toggle()
        root.rememberScopes()
        root.viewerSplit.adjustSubviews()
        refreshScope()
        resized()
      // WO-05 lane 2 (VI-05): UI-dispatched motion commands (EditContext.operation returns nil for them).
      case .toggleKeyframe: toggleTransformKeyframes()
      case .previousKeyframe: stepAnyKeyframe(forward: false)
      case .nextKeyframe: stepAnyKeyframe(forward: true)
      case .punchIn: applyMove(moveDefaults.request(.punchIn))
      case .pushIn: applyMove(moveDefaults.request(.pushIn))
      case .snapZoom: applyMove(moveDefaults.request(.snapZoom))
      case .showVideoAnimation:
        root.toggleVideoAnimation()
      // WO-06 lane 2 (CT-04): UI-dispatched kit commands (EditContext.operation returns nil for them).
      case .addTransition: kitAddTransition()
      case .connectBasicTitle: kitConnectTitle(.basic)
      case .connectLowerThird: kitConnectTitle(.lowerThird)
      case .crossfadeAudio: kitCrossfadeSelection()
      case .delete where root.timeline.hasSelectedVolumeKey: root.timeline.removeSelectedVolumeKey()
      case .delete where kitSelectedTransitionID != nil: _ = kitRemoveSelectedTransition()
      case .whitenTeeth,.brightenEyes,.removeBlemish,.smoothSkin,.matchColor,.balance,.skinToLine,.saveAsLUT,.makeLUTFromPair: faceColorMenuCommand(command)
      case _ where RetimeCommands.commands.contains(command): retimeCommand(command)   // WO10-P2 (Workspace+Retime)
      case .renderSelection, .renderAll: renderCommand(command)   // WO10-P4 (Workspace+Render)
      default:
        if let operation = try editContext().operation(command) {
          if let feedback = try keyboardTrimFeedback(operation) {
            if let seconds = feedback.graphicLength {
              guard let id = feedback.graphicItem else { return }
              try MotionGraphics.retime(item: id, to: seconds, host: self, startEdge: feedback.graphicStartEdge)
            } else {
              apply(feedback.operation)
              showTrimReadout(feedback.graphicStatus ?? feedback.readout(rate: project.settings.frameRate))
            }
          } else {
            apply(operation, navigation: command == .back || command == .forward)
            if command == .volumeUp || command == .volumeDown { root.timeline.showVolumeForSelection() }
          }
        }
      }
    } catch { notice(error) }
  }
  private func keyboardTrimFeedback(_ operation: EditOperation) throws -> TrimFeedback? {
    try TrimFeedback.keyboard(project: project, operation: operation)
  }
  private func showTrimReadout(_ text: String) {
    root.status.stringValue = text
    noticeTask?.cancel()
    noticeTask = Task {
      try? await Task.sleep(for: .seconds(1))
      guard !Task.isCancelled else { return }
      updateStatus()
    }
  }
  func assignRole(_ role: AudioRole) {
    do {
      let plan = try RoleAssignment.make(project: project, selection: selection)
      var confirmed = false
      if plan.requiresConfirmation {
        guard !snapshotMode else { return }
        let alert = NSAlert()
        alert.messageText = plan.message
        alert.addButton(withTitle: "Relabel All")
        alert.addButton(withTitle: "Cancel")
        confirmed = alert.runModal() == .alertFirstButtonReturn
      }
      if let operation = plan.operation(role, confirmed: confirmed) { apply(operation) }
    } catch { notice(error) }
  }
  func openProject(_ url: URL, unattended: Bool = false) async {
    // WO-08 TU-02: switching projects while Claude holds the turn is refused (a Finder open lands here too).
    guard editor.historyOwner == nil else { motionStatus("Opening another project waits: Claude is working on your request. Esc stops it."); return }
    let request = replacementRequests.begin()
    updateStatus()
    defer {
      replacementRequests.finish(request)
      updateStatus()
    }
    guard unattended || saveBeforeReplace(), replacementRequests.accepts(request) else { return }
    do {
      await beforeOpening?(url)
      guard replacementRequests.accepts(request) else { return }
      let opened = try await ProjectStore.open(url)
      guard replacementRequests.accepts(request) else { return }
      var result = opened
      for i in result.project.assets.indices where result.project.assets[i].inputProfile == nil {
        let asset = result.project.assets[i]
        if asset.status == .online, asset.kind == .videoAudio || asset.kind == .videoOnly {
          result.project.assets[i].inputProfile = try? await MediaImporter.inputProfile(at:URL(fileURLWithPath:asset.path))
          guard replacementRequests.accepts(request) else { return }
        }
      }
      let approved = unattended ? [] : confirmChangedMedia(opened.confirmations)
      guard replacementRequests.accepts(request) else { return }
      var refused: [String] = []
      for confirmation in opened.confirmations {
        // One clip that can't be read stays offline; it never stops the project from opening.
        do { try await ProjectStore.confirm(confirmation, accepted: approved.contains(confirmation.assetID), project: &result.project) }
        catch { refused.append(confirmation.name) }
        guard replacementRequests.accepts(request) else { return }
      }
      guard replacementRequests.accepts(request) else { return }
      try configure(result.project, package: url, diskIdentity: opened.diskIdentity)
      TranscriptionService.mediaChanged(result.project.assets.map(\.id), host: self)   // S0-C hook: lane 2-B fingerprints
      root.layoutSubtreeIfNeeded()
      root.timeline.refresh()
      revealStoryline(reason: "open")
      try? LibraryLocator.shared.addRecent(url)
      if !snapshotMode { autosave() }
      if !refused.isEmpty { motionStatus("Couldn't use \(refused.joined(separator: ", ")), so it stays offline. File > Relink Media… can find it.") }
    } catch { if replacementRequests.accepts(request) { report(error) } }
  }
  /// The clips Chris said yes to. One window covers them all (12/26: nine in a row after a drive move).
  private func confirmChangedMedia(_ asks: [MediaConfirmation]) -> Set<UUID> {
    guard !asks.isEmpty else { return [] }
    func ask(_ title: String, _ detail: String, _ buttons: [String]) -> Int {
      let alert = NSAlert()
      alert.messageText = title; alert.informativeText = detail
      buttons.forEach { alert.addButton(withTitle: $0) }
      return alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }
    func one(_ item: MediaConfirmation) -> Bool {
      ask("\(item.name) may be a different file. Use it?", item.candidatePath, ["Use File", "Keep Offline"]) == 0
    }
    if asks.count == 1 { return one(asks[0]) ? [asks[0].assetID] : [] }
    let shown = asks.prefix(12).map(\.name).joined(separator: "\n") + (asks.count > 12 ? "\nand \(asks.count - 12) more" : "")
    switch ask("\(asks.count) clips may be different files. Use them?",
      "They are the same size and length as before, but something else about each file changed.\n\n" + shown,
      ["Use All", "Choose One by One", "Keep Offline"]) {
    case 0: return Set(asks.map(\.assetID))
    case 1: return Set(asks.filter(one).map(\.assetID))
    default: return []
    }
  }
  func quit() -> NSApplication.TerminateReply {
    // WO-08 TU-03/TU-07: quitting mid-turn stops it (jobs cancelled first) and keeps its changes as ONE step.
    closeOpenTurn(stopped: true)
    kitCommitInspectorEdits()
    finishVolume(commit: false)
    cancelMotionPreview()
    cancelKitPreview()
    keyerCancelMaskPreview(); keyerCancelKeySample()
    print("QUIT workspace: exportRunning=\(exportController?.isRunning == true) sheet=\(window.attachedSheet != nil)");fflush(nil)
    if let exportController, exportController.isRunning {
      exportController.cancelThen { [weak self] in
        guard let self else {
          NSApp.reply(toApplicationShouldTerminate: true)
          return
        }
        self.finishDeferredQuit()   // WO-08 fix round 1: the jobs stop on this confirmed-quit path too
      }
      return .terminateLater
    }
    exportController?.dismissForQuit()
    guard let package else {
      if dirty && !saveAs() { return .terminateCancel }
      stopDocumentSession(); return .terminateNow
    }
    if documentSession?.readOnly == true && !sourceCannotRead() {
      if DocumentDecisions.quitNeedsCopyPrompt(readOnly: true, dirty: dirty) {
        let alert = NSAlert(); alert.messageText = "Save your changes as a copy before quitting?"
        alert.informativeText = "Another instance owns this project. Your unsaved changes can be kept in a new copy."
        alert.addButton(withTitle: "Save a copy…"); alert.addButton(withTitle: "Quit Without Saving"); alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: guard saveMineAsCopy() else { quitRequested = false; return .terminateCancel }
        case .alertSecondButtonReturn: break
        default: quitRequested = false; return .terminateCancel
        }
      }
      stopDocumentSession(); return .terminateNow
    }
    if replacementRequests.pending || documentSession == nil {
      let alert = NSAlert(); alert.messageText = "A project operation is still in progress"
      alert.informativeText = "Let it finish before quitting. Your current project has not been discarded."
      alert.addButton(withTitle: "Keep Editing"); alert.runModal()
      quitRequested = false; return .terminateCancel
    }
    quitAfterOutsideResolution = !sourceCannotRead()
    if !sourceCannotRead() {
    guard resolveBeforeWrite() else {
      CaptureWindowPolicy.orderFront(window.attachedSheet, key: true)
      print("QUIT deferred: outside-change decision; attachedSheet=\(window.attachedSheet != nil)")
      return .terminateCancel
    }
    }
    quitAfterOutsideResolution = false
    do {
      try writeCurrentDocument(to: package)
      gate.succeeded()
      stopDocumentSession()
      return .terminateNow
    } catch {
      if documentSession?.readOnly == true && !sourceCannotRead() { return quit() }
      let alert = NSAlert()
      alert.messageText = "Could not save before quitting"
      alert.informativeText = String(describing: error)
      alert.addButton(withTitle: "Quit Without Saving")
      alert.addButton(withTitle: "Save As…")
      alert.addButton(withTitle: "Cancel")
      switch alert.runModal() {
      case .alertFirstButtonReturn: stopDocumentSession(); return .terminateNow
      case .alertSecondButtonReturn:
        guard saveAs() else { return .terminateCancel }; stopDocumentSession(); return .terminateNow
      default: return .terminateCancel
      }
    }
  }
  func key(_ event: NSEvent, down: Bool) -> Bool {
    // WO-06 lane 2 (LP-09): Command-5 / Control-Command-5 / Control-Option-C toggle their lower pane exactly once per press,
    // even while text is being edited (consumed here, so the field never receives them and the menu never double-fires).
    if lowerPaneKey(event, down: down) { return true }
    // WO-08 C3 (lane 1): during a running Claude request, Esc = Stop (key down; the key up is swallowed too), ahead of
    // every other Esc meaning, unless a sheet is up or an inspector field (a field editor that isn't Claude's input) is
    // being edited: there Esc keeps today's meaning. A preview open at that moment is not cancelled by Stop.
    if event.keyCode == 53, let panel = claudePanel, panel.session.working, window.attachedSheet == nil,
      !((window.firstResponder as? NSTextView).map { $0.isFieldEditor } ?? false)
    {
      if down { panel.session.stop() }
      return true
    }
    if down, event.keyCode == 53, root.viewer.faceOverlay.isArmed, editingTextView == nil, window.attachedSheet == nil {
      root.viewer.faceOverlay.cancelArmed()   // Chris 12/12: the Match Color prompt leaves on Esc from anywhere
      return true
    }
    if down, event.keyCode == 53, colorSession != nil {
      (window.firstResponder as? ColorWheelControl)?.cancelOperation(nil)
      colorSession?.cancel(); root.inspector.refreshLUTSection()
      return true
    }
    if down, event.keyCode == 53, volumePreviewActive || root.timeline.gestureActive {
      root.timeline.cancelOperation(nil)
      return true
    }
    // WO-05 lane 2 (VI-03): Esc during a value scrub cancels it (no undo step).
    if event.keyCode == 53, motionSession != nil || kitSession != nil || maskSession != nil || keySample != nil {
      if down { root.inspector.effectStack.video.cancelScrub(); cancelMotionPreview(reason: nil); cancelKitPreview(reason: nil); keyerCancelMaskPreview(); keyerCancelKeySample() }
      return true
    }
    // WO-08 L3d R1: after L1 and existing preview Esc uses; text editing keeps its own Esc.
    if down, event.keyCode == 53, editingTextView == nil, window.attachedSheet == nil {
      if (try? MotionGraphics.retime(item: nil, to: 0, host: self, cancelPending: true)) != nil {
        motionStatus("Render stopped. Your changes are kept.")
        return true
      }
    }
    if replacementRequests.pending {
      updateStatus()
      return true
    }
    // WO-05 lane 2 (ME-04): while a text box is being edited, typing, Space, arrows, Cmd-A/C/V and
    // Cmd-Z / Shift-Cmd-Z go to the box (its own undo, never project undo); Esc and Return act inside it.
    // WO-08 F-2 (lane 1): the Claude input counts as a text box too (`editingTextView`), so its Cmd-Z / Shift-Cmd-Z undo
    // the typing (consumed even with nothing to undo), never the project, and plain keys type instead of editing.
    if let textView = editingTextView {
      switch TextFieldKeyPolicy.route(Self.editorKey(event)) {
      case .field: return false
      case .undo, .redo, .selectAll:
        if down { textFieldCommand(textView, TextFieldKeyPolicy.route(Self.editorKey(event))) }
        return true
      case .app: break
      }
    }
    if down, event.modifierFlags.contains([.command, .shift]),
      event.charactersIgnoringModifiers == ","
    {
      projectSettings()
      return true
    }
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    let text = event.charactersIgnoringModifiers?.lowercased() ?? ""
    if !down {
      switch keys.handle(text, down: false, repeatKey: false) {
      case .pause:
        currentSession.pause()
        return true
      case .ignored: return true
      default: return false
      }
    }
    if window.firstResponder is NSTextView, ["c", "x", "v"].contains(text), flags.contains(.command) { return false }
    if window.firstResponder is NSTextView, !flags.contains(.command), !flags.contains(.control) {
      return false
    }
    var modifiers: KeyModifiers = []
    if flags.contains(.command) { modifiers.insert(.command) }
    if flags.contains(.shift) { modifiers.insert(.shift) }
    if flags.contains(.option) { modifiers.insert(.option) }
    if flags.contains(.control) { modifiers.insert(.control) }
    let key =
      event.keyCode == 51 || event.keyCode == 117
      ? "delete" : event.keyCode == 126 ? "up" : event.keyCode == 125 ? "down" : text
    // Remove from Project (12/12): Delete with the Media list in front removes the highlighted media, never a timeline clip.
    if key == "delete", modifiers.isEmpty, focus == .browser, root.browser.mode == .media, window.attachedSheet == nil, let id = browserSelection {
      if !event.isARepeat { removeMedia(id) }
      return true
    }
    // Chris 12/12: empty clicks keep the selection, so Deselect All is Shift-Command-A (Final Cut's key).
    if key == "a", modifiers == [.command, .shift], window.attachedSheet == nil {
      if !event.isARepeat { selection = []; edge = .empty; refreshSelection() }
      return true
    }
    if viewerHandKey(key, modifiers: modifiers, down: down) { return true }  // VZOOM D5: H arms the viewer hand, A disarms
    if let command = EditorBindings.command(EditorKey(key, modifiers)) {
      if command != .showVideoAnimation || !event.isARepeat { self.command(command, origin: .keyboard) }
      return true
    }
    if flags.contains(.command) || flags.contains(.control) { return false }
    switch keys.handle(text, down: true, repeatKey: event.isARepeat) {
    case .ignored: return true
    case .togglePlay:
      togglePlayback()
      return true
    case .pause:
      currentSession.pause()
      return true
    case .shuttle(let n, let slow):
      endSkim()
      currentSession.shuttle(n, slow: slow)
      return true
    case .unhandled: break
    }
    switch event.keyCode {
    case 123, 124:
      positionKind = .continuous
      do {
        if let layout = root.timeline.geometry,
          let step = try TimelineNavigation.step(
            keyCode: event.keyCode, shift: flags.contains(.shift),
            requested: currentSession.requestedPosition, duration: currentSession.duration,
            layout: layout, visible: root.timeline.visibleRect)
        {
          currentSession.navigate(step.time)
          if activeSource == nil {
            playhead = step.time
            scrollTimeline(step.origin)
            root.timeline.receive(.transport)
          }
        }
      } catch { notice(error) }
    case 125:
      positionKind = .discrete
      currentSession.editPoint(forward: true)
    case 126:
      positionKind = .discrete
      currentSession.editPoint(forward: false)
    case 115:
      positionKind = .discrete
      currentSession.home()
    case 119:
      positionKind = .discrete
      currentSession.end()
    default:
      switch text {
      case "i": currentSession.markIn(at: activeSource == nil ? editTime : nil)
      case "o": currentSession.markOut(at: activeSource == nil ? editTime : nil)
      case "x" where flags.contains(.option): currentSession.clearRange()
      case "/", "?":
        if flags.contains(.shift) {
          currentSession.playAround()
        } else {
          currentSession.playSelection()
        }
      default: return false
      }
    }
    if let id = activeSource {
      sourceRanges[id] = SourceRange(
        assetID: id, inPoint: sourcePlayback.rangeIn ?? .zero, outPoint: sourcePlayback.rangeOut)
    }
    root.ruler.needsDisplay = true
    updateStatus()
    return true
  }
  func snapshotPaneGuard() throws {
    guard !root.ruler.isHidden else { throw EditError.invalid("Pinned ruler hidden") }
    print(
      "NATIVE role.autoenablesItems=\(root.inspector.role.autoenablesItems), ruler.hidden=\(root.ruler.isHidden)"
    )
    guard !root.inspector.role.autoenablesItems else {
      throw EditError.invalid("Role popup auto-enables placeholder")
    }
    let controls = AppearanceView(self)
    _ = controls.view
    print(
      "NATIVE clip-height continuous=\(controls.height.isContinuous), amplitude continuous=\(controls.amplitude.isContinuous)"
    )
    guard !controls.height.isContinuous && !controls.amplitude.isContinuous else {
      throw EditError.invalid("Appearance sliders must commit once per drag")
    }
    for name in root.actualPanes.keys.sorted() { print("PANE \(name) \(root.actualPanes[name]!)") }
    print(
      "EVENTS focus requests=\(events.focusRequests) successes=\(events.focusSuccesses), playback ticks=\(events.playbackTicks)"
    )
    try EditorPaneLayout.validate(root.actualPanes, scopesVisible: !root.scopes.isHidden,
      lowerPaneOpen: root.openLowerPane != nil, lowerRegionBottom: root.lowerRegionBottom, captionStrip: root.captionStripHeight)
  }
}


// TIDY T-C: the text-box and key members of the motion-actions extension stay beside `key` (menus/keys);
// the rest of that extension moved to Workspace+EditSession.swift.
extension Workspace {
  /// ME-04: while a text box is being edited, a menu shortcut without Command (Option-K, Option-;,
  /// Option-', Shift-S, Option-G) is typing, not a command, so its menu item stands down.
  func textEditingBlocks(_ item: NSMenuItem) -> Bool {
    // LP-09: the three View ▸ pane items stay enabled while text is edited (their keys are consumed in `key`, never typed).
    if item.action == #selector(AppDelegate.toggleLowerPane(_:)) { return false }
    return editingTextView != nil && !item.keyEquivalent.isEmpty && !item.keyEquivalentModifierMask.contains(.command)
  }
  /// ME-04: Cmd-Z / Shift-Cmd-Z / Cmd-A inside a text box act on the box only.
  func textFieldCommand(_ textView: NSTextView, _ route: TextFieldKeyPolicy.Route) {
    switch route {
    case .undo: if let undo = textView.undoManager, undo.canUndo { undo.undo() } else { Feedback.beep(reason:"text field has nothing to undo",snapshot:snapshotMode) }
    case .redo: if let undo = textView.undoManager, undo.canRedo { undo.redo() } else { Feedback.beep(reason:"text field has nothing to redo",snapshot:snapshotMode) }
    case .selectAll: textView.selectAll(nil)
    default: break
    }
  }
  /// Let the box commit Return before handing the next shortcut back to the timeline.
  @objc private func inspectorTextDidEndEditing(_ notification: Notification) {
    guard let field = notification.object as? NSTextField,
      field.window === window, field.isDescendant(of: root.inspector),
      notification.userInfo?["NSTextMovement"] as? Int == NSTextMovement.return.rawValue
    else { return }
    DispatchQueue.main.async { [weak self, weak field] in
      guard let self, let field, let editor = field.currentEditor(),
        self.window.firstResponder === editor else { return }
      self.window.makeFirstResponder(self.root.timeline)
    }
  }
  /// Lane 3's overlay draws the focus target only while the inspector's Transform section is open
  /// (a picture clip selected, the timeline in the viewer, not a browser clip). Foreman 10/4.
  func syncFocusTarget() {
    let open = root.inspector.effectStack.video.plan.visibility == .fields && activeSource == nil
    let gate: FocusTargetGating = root.viewer.transformOverlay
    if gate.focusTargetAllowed != open { gate.focusTargetAllowed = open }
  }
  /// The text box being edited in this window, if any.
  /// WO-08 F-2 / F-4b (lane 1): Claude's multi-line input counts too, so Edit ▸ Undo / Redo and the menu-key guard treat it
  /// like a field (main.swift reads this; no edit there).
  /// B14: Space, the viewer's Play button and View ▸ Playback ▸ Play all run this one command.
  func togglePlayback() {
    endSkim()
    currentSession.togglePlay()
    root.viewer.refreshPlayButton()
  }
  var editingTextView: NSTextView? { (window.firstResponder as? NSTextView).flatMap { $0.isFieldEditor || $0 is ClaudeInputView ? $0 : nil } }
  /// The Claude pane's view (lane 1), once installed in the slot.
  var claudePanel: ClaudePanel? { root.lowerRightPane.claudeSlot.installed as? ClaudePanel }
  static func editorKey(_ event: NSEvent) -> EditorKey {
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    var modifiers: KeyModifiers = []
    if flags.contains(.command) { modifiers.insert(.command) }
    if flags.contains(.shift) { modifiers.insert(.shift) }
    if flags.contains(.option) { modifiers.insert(.option) }
    if flags.contains(.control) { modifiers.insert(.control) }
    let text = event.charactersIgnoringModifiers?.lowercased() ?? ""
    let key = event.keyCode == 51 || event.keyCode == 117 ? "delete" : event.keyCode == 126 ? "up" : event.keyCode == 125 ? "down" : text
    return EditorKey(key, modifiers)
  }
}


/// The overlay's focus-target switch (lane 3's `TransformOverlay.focusTargetAllowed`, foreman 10/4).
/// Lane 3's own stored property is the witness once both lanes are merged; until then (this lane's tree,
/// step 0's stub) the default below makes it a harmless no-op, so the two lanes stay independent.
@MainActor protocol FocusTargetGating: AnyObject { var focusTargetAllowed: Bool { get set } }
extension FocusTargetGating {
  var focusTargetAllowed: Bool {
    get { true }
    set {}
  }
}
extension TransformOverlay: FocusTargetGating {}

/// One audible-feedback gate for the whole app, including secondary hidden workspaces.
@MainActor enum Feedback {
  static func isUnattended(environment: [String: String] = ProcessInfo.processInfo.environment,
    arguments: [String] = CommandLine.arguments) -> Bool {
    environment.contains { key, value in
      key.hasPrefix("EDITBETTER_") && key.contains("SELFTEST") && value == "1"
    } || arguments.contains("--snapshot") || arguments.contains("--live-capture")
  }
  private(set) static var suppressedReasons: [String] = []
  private(set) static var playedCount = 0
  static func beep(reason:String,snapshot:Bool = false) {
    let testing = isUnattended()
    if testing || snapshot {
      print("beep suppressed: " + reason)
      if testing { suppressedReasons.append(reason) }
      return
    }
    playedCount += 1
    NSSound.beep()
  }
}
