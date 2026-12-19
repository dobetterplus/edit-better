@preconcurrency import AVFoundation
import AppKit
import EditBetterCore

@MainActor final class ViewerView: NSView {
  private var settledOriginal: SettledFrame?
  private var settledGeneration: UInt64 = 0
  private(set) var replacementCountForProof=0, readyHeldCountForProof=0
  let regionOverlay = ScopeRegionOverlay(frame: .zero)
  /// WO-05 hook M5 (lane 3 fills): the top subview; idle it passes every event through.
  let transformOverlay = TransformOverlay()
  /// WO-08 H10: lane 4's note pins, above the transform overlay; never hit-tests while idle.
  let noteOverlay = NoteOverlay()
  /// WO-07 S0-B (D-O, hook K8): lane 3's mask layer, between the transform and note overlays; never hit-tests while idle.
  let maskOverlay = MaskOverlay()
  var faceOverlay = FaceOverlay()
  private var regionObserver: NSObjectProtocol?
  /// Motion-token validation belongs to the immutable-context caller (H9).
  /// Foreman 10/4 (inspection L3I2-01): a settled skim (pointer still) must swap to the original, so a live skim
  /// cover no longer blocks it; showSkim clears settledOriginal on the next skim frame. Returns whether it was shown.
  @discardableResult func showSettledOriginal(_ f: SettledFrame) -> Bool {
    guard f.context.generation >= settledGeneration, (videoLayer.player?.rate ?? 0) == 0, (videoLayer.player?.timeControlStatus ?? .paused) == .paused, !skimCover.holding else { return false }
    if let old=settledOriginal,old.context.generation == f.context.generation,
      old.context.kind == f.context.kind,old.context.time == f.context.time,
      let previous=old.previewGenerations,let next=f.previewGenerations,!next.isNewer(than:previous) {
      if ProcessInfo.processInfo.environment["EDITBETTER_COLOR_TRACE"] == "1" { print("COLOR FRAME REJECT generation=\(next) held=\(previous)") }
      return false
    }
    if ProcessInfo.processInfo.environment["EDITBETTER_COLOR_TRACE"] == "1" {
      print("COLOR FRAME SHOW context=\(f.context.generation) generation=\(String(describing:f.previewGenerations)) requested=\(ColorPreviewStore.shared.generation)")
    }
    settledGeneration = f.context.generation
    settledOriginal = f
    lastFrame = f.image
    retainedFrame.contents = f.image
    reconcile()
    onSettledPresentationForProof?(f.context)
    return true
  }
  func clearSettledOriginal() { settledOriginal = nil; reconcile() }
  /// Read-only proof access; the layer still changes only through normal H9 APIs.
  var settledFrameForProof:SettledFrame? { settledOriginal }
  var onSettledPresentationForProof:((ViewerRenderContext)->Void)?
  /// Observe actual reload hand-offs synchronously, before a later settle can mask
  /// a wrong visible cover. This hook reads the layer; it never supplies a picture.
  var onHeldReplacementForProof:((String, Bool)->Void)?
  private func recordHeldReplacementForProof(_ phase:String) {
    guard let frame=settledOriginal,frame.previewGenerations != nil,
      let observe=onHeldReplacementForProof else { return }
    let contentsMatch=retainedFrame.contents.map { ($0 as AnyObject) === frame.image } ?? false
    observe(phase,contentsMatch && lastFrame === frame.image && !retainedFrame.isHidden)
  }
  func currentSettledForProof(generation:UInt64,kind:ViewerRenderContext.Kind,time:Time)->Bool {
    guard let frame=settledOriginal,frame.context.generation == generation,frame.context.kind == kind,frame.context.time == time,
      let contents=retainedFrame.contents else { return false }
    return (contents as AnyObject) === frame.image
  }
  func coverProofDescription(generation:UInt64,kind:ViewerRenderContext.Kind,time:Time)->String {
    let current=currentSettledForProof(generation:generation,kind:kind,time:time)
    return "settledOriginal=\(settledOriginal != nil) current=\(current) settledGeneration=\(settledOriginal?.context.generation.description ?? "nil") settledTime=\(settledOriginal?.context.time.cmTime.seconds.description ?? "nil") expectedGeneration=\(generation) expectedTime=\(time.cmTime.seconds)"
  }
  override var acceptsFirstResponder: Bool { true }
  override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self); handDown(event) }
  let videoLayer = AVPlayerLayer(), retainedFrame = CALayer()
  private let lutBanner=NSTextField(labelWithString:"")
  var lutWarning:String? { didSet { lutBanner.stringValue=lutWarning ?? "";lutBanner.isHidden=lutWarning == nil } }
  private let trimPreview = TrimPreview(frame: .zero)
  func showTrim(_ first: CGImage, _ second: CGImage?, names: [String]) {
    trimPreview.images = [first] + (second.map { [$0] } ?? [])
    trimPreview.names = names
    trimPreview.isHidden = false
    trimPreview.needsDisplay = true
  }
  func endTrim() {
    trimPreview.isHidden = true
    trimPreview.images = []
  }
  var lastFrame: CGImage? { didSet { if !zoomNavigator.isHidden { needsLayout = true } } }
  var onBackingSizeChanged: (() -> Void)?
  private var backingSize = CGSize.zero
  private var replacementGeneration: UInt64 = 0
  private var cover = ReplacementCover()
  private var skimCover = SkimCoverState()
  var holdingSkimForNavigation: Bool { skimCover.holding }
  /// A presented picture keeps covering the layer for one display cycle and until
  /// AVPlayerLayer can show it. Cleared only by reconcile().
  private var presentPending: (generation: UInt64, after: ContinuousClock.Instant)?
  private var readyObservation: NSKeyValueObservation?
  private var playerObservation: NSKeyValueObservation?
  private var playerRateObservation: NSKeyValueObservation?
  private var playerStatusObservation: NSKeyValueObservation?
  private func observePlayer() {
    if settledOriginal?.previewGenerations == nil { clearSettledOriginal() }
    playerRateObservation=nil; playerStatusObservation=nil
    guard let player=videoLayer.player else { return }
    playerRateObservation=player.observe(\.rate) { [weak self,weak player] _,_ in
      Task { @MainActor [weak self,weak player] in
        guard let self,let player,self.videoLayer.player === player else { return }
        if player.rate != 0 { self.clearSettledOriginal() }
        self.refreshPlayButton()
      }
    }
    playerStatusObservation=player.observe(\.timeControlStatus) { [weak self,weak player] _,_ in
      Task { @MainActor [weak self,weak player] in
        guard let self,let player,self.videoLayer.player === player else { return }
        if player.timeControlStatus != .paused { self.clearSettledOriginal() }
      }
    }
    if player.rate != 0 || player.timeControlStatus != .paused { clearSettledOriginal() }
    refreshPlayButton()
  }
  /// The ONLY writer of retainedFrame.isHidden: the still cover is visible exactly while
  /// some state needs it. 10/3: a skim used to cancel the one task that would release a
  /// load's cover; the cover then sat over live playback for the rest of the session.
  private func reconcile() {
    if let pending = presentPending, videoLayer.isReadyForDisplay, ContinuousClock.now >= pending.after {
      _ = cover.releasePresentedFrame(pending.generation, ready: true)
      presentPending = nil
    }
    retainedFrame.isHidden = snapshotMode
      || !(settledOriginal != nil || skimCover.skimming || skimCover.holding || cover.token != nil || presentPending != nil)
    updateQuickPlayLabel()  // VZOOM D9: the label follows whether a settled original or the copy is on screen
  }
  func beginReplacement(_ token: UInt64) {
    replacementCountForProof += 1
    if settledOriginal?.previewGenerations == nil { settledOriginal = nil }
    reconcile()
    cover.begin(token)
    replacementGeneration = token
    presentPending = nil
    if let held=settledOriginal,held.previewGenerations != nil {
      // retainFrame captured the player's pre-drag composition. The proven
      // preview is the visible picture until a current committed settle arrives.
      lastFrame=held.image
      retainedFrame.contents=held.image
    } else if !skimCover.holding { retainedFrame.contents = lastFrame }
    reconcile()
    recordHeldReplacementForProof("begin")
  }
  func endReplacement(_ token: UInt64) {
    guard cover.end(token) else { return }
    reconcile()
  }
  /// `showPicture: false` (TEETH-FCP): the rebuilt player's first frame is not the playhead frame, so the current
  /// picture stays; the replacement cover release is armed exactly as always (Play must never stay covered).
  var coverHiddenForProof: Bool { retainedFrame.isHidden }
  func firstFrameReady(_ image: CGImage,showPicture: Bool = true) {
    // A player load has no live-preview provenance. Keep the proven preview
    // until the normal settled render supplies the current committed context.
    let heldPreview=settledOriginal?.previewGenerations != nil
    if heldPreview { readyHeldCountForProof += 1 }
    else { settledOriginal = nil }
    presentPending = (replacementGeneration, .now + .milliseconds(32))
    if showPicture && !heldPreview && !skimCover.skimming && !skimCover.holding {
      lastFrame = image
      retainedFrame.contents = image
    }
    // Readiness arrives by observation; this tick covers the one-display-cycle minimum.
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(33))
      self?.reconcile()
    }
    reconcile()
    recordHeldReplacementForProof("ready")
  }
  func navigationFrameReady(_ image: CGImage) {
    settledOriginal = nil
    reconcile()
    skimCover.resolved()
    firstFrameReady(image)
    CATransaction.flush()
  }
  var snapshotMode = false {
    didSet {
      videoLayer.isHidden = snapshotMode
      wantsLayer = !snapshotMode
      zoomPopup.isHidden = snapshotMode; zoomNavigator.isHidden = true; playButton.isHidden = snapshotMode
      reconcile()
    }
  }
  var snapshotImage: CGImage? { didSet { needsDisplay = true } }
  func endAnyReplacement() {
    settledOriginal = nil
    reconcile()
    skimCover.resolved()
    cover = ReplacementCover()
    presentPending = nil
    reconcile()
  }
  func showSkim(_ image: CGImage) {
    settledOriginal = nil
    reconcile()
    skimCover.shown()
    lastFrame = image
    retainedFrame.contents = image
    reconcile()
  }
  func endSkim(navigating: Bool = false) {
    _ = skimCover.ended(navigating: navigating)
    reconcile()
  }
  func navigationFailed() {
    skimCover.resolved()
    reconcile()
  }
  override func draw(_ dirtyRect: NSRect) {
    NSColor.black.setFill()
    bounds.fill()
    guard snapshotMode else { return }
    if let image = snapshotImage, let context = NSGraphicsContext.current?.cgContext {
      let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
      let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
      context.draw(
        image,
        in: CGRect(
          x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
          width: size.width, height: size.height))
    } else {
      let label = NSAttributedString(
        string: "Viewer",
        attributes: [
          .foregroundColor: NSColor(cgColor:Night.textSecondary)!, .font: NSFont.systemFont(ofSize: 18),
        ])
      label.draw(at: CGPoint(x: (bounds.width - label.size().width) / 2, y: bounds.midY))
    }
  }
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.backgroundColor = NSColor.black.cgColor
    videoLayer.videoGravity = .resizeAspect
    layer?.addSublayer(videoLayer)
    retainedFrame.actions = [
      "contents": NSNull(), "hidden": NSNull(), "bounds": NSNull(), "position": NSNull(),
    ]
    retainedFrame.contentsGravity = .resizeAspect
    reconcile()
    layer?.addSublayer(retainedFrame)
    readyObservation = videoLayer.observe(\.isReadyForDisplay) { [weak self] _, _ in
      Task { @MainActor [weak self] in self?.reconcile() }
    }
    playerObservation=videoLayer.observe(\.player) { [weak self] _,_ in
      Task { @MainActor [weak self] in self?.observePlayer() }
    }
    observePlayer()
    trimPreview.isHidden = true
    addSubview(trimPreview)
    addSubview(regionOverlay)
    regionOverlay.pictureRect = { [weak self] in
      guard let self else { return .zero }
      // VZOOM: videoRect is in the video layer's own space; offset it by the layer's frame (the zoomed picture rect;
      // in Fit the frame is `bounds`, origin zero, so the rect is exactly today's).
      let box = self.videoLayer.frame
      var rect = self.videoLayer.videoRect.offsetBy(dx: box.minX, dy: box.minY)
      if self.videoLayer.videoRect.isEmpty, let image = self.lastFrame {
        let scale = min(box.width / CGFloat(image.width), box.height / CGFloat(image.height))
        rect = CGRect(x:box.minX+(box.width-CGFloat(image.width)*scale)/2,y:box.minY+(box.height-CGFloat(image.height)*scale)/2,width:CGFloat(image.width)*scale,height:CGFloat(image.height)*scale)
      }
      rect.origin.y = self.bounds.height - rect.maxY
      return rect
    }
    regionObserver = NotificationCenter.default.addObserver(forName:.editBetterScopeRegionChanged,object:nil,queue:.main) { [weak self] _ in
      Task { @MainActor [weak self] in self?.regionOverlay.needsDisplay = true }
    }
    lutBanner.textColor = .white;lutBanner.backgroundColor = .systemRed;lutBanner.drawsBackground = true
    lutBanner.font = .systemFont(ofSize:11);lutBanner.isHidden=true;addSubview(lutBanner)
    transformOverlay.frame = bounds
    transformOverlay.autoresizingMask = [.width, .height]
    addSubview(transformOverlay)
    noteOverlay.frame = bounds
    noteOverlay.autoresizingMask = [.width, .height]
    addSubview(noteOverlay, positioned: .above, relativeTo: transformOverlay)
    maskOverlay.frame = bounds; maskOverlay.autoresizingMask = [.width, .height]
    addSubview(maskOverlay, positioned: .below, relativeTo: noteOverlay)
    faceOverlay.frame=bounds;faceOverlay.autoresizingMask=[.width,.height]
    addSubview(faceOverlay,positioned:.above,relativeTo:noteOverlay)
    installZoomControls()
  }
  required init?(coder: NSCoder) { fatalError("Programmatic viewer") }
  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    videoLayer.frame = zoomLayerFrame
    retainedFrame.frame = zoomLayerFrame
    // Zoomed, the layer frame IS the picture rect (project aspect), and every render is the whole frame at an integer
    // size whose aspect can differ by a fraction of a pixel; fill the frame exactly so the picture and the overlays
    // agree (fix round 1). Fit keeps today's aspect fit untouched.
    let gravity: AVLayerVideoGravity = layersZoomed ? .resize : .resizeAspect
    if videoLayer.videoGravity != gravity { videoLayer.videoGravity = gravity }
    let contents: CALayerContentsGravity = layersZoomed ? .resize : .resizeAspect
    if retainedFrame.contentsGravity != contents { retainedFrame.contentsGravity = contents }
    trimPreview.frame = bounds
    regionOverlay.frame = bounds
    lutBanner.frame=NSRect(x:8,y:max(0,bounds.height-26),width:max(1,bounds.width-16-zoomPopupReserve),height:20)
    layoutZoomControls()
    CATransaction.commit()
    let pixels = convertToBacking(bounds).size
    if pixels != backingSize {
      backingSize = pixels
      onBackingSizeChanged?()
    }
  }
  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
    onBackingSizeChanged?()
  }

  // MARK: VZOOM: Final Cut's viewer zoom (view state only: never saved, never the colour maths, never an export)
  /// D1-D9 in edit-better-runs/orders/VZOOM-seed.md. Fit is today's viewer exactly (layer frames = bounds); a level
  /// only sizes the picture layers to the zoomed picture rect. The render size never follows the zoom (fix round 1,
  /// P1-a), so a zoom or pan never re-renders; it repaints the picture-rect overlays (P1-b).
  private(set) var zoom = ViewerZoomState()
  /// The open project's size, as last given to renderBacking by Workspace.viewerSize().
  private(set) var zoomProject = CGSize.zero
  private var zoomDocument: UInt64?
  let zoomPopup = NSPopUpButton(frame: .zero, pullsDown: false)
  /// B14 (Chris 10/18): play/pause under the picture, same small style as the Note / Notes buttons. `onPlay` is the
  /// workspace's togglePlayback (the Space key's own command); the glyph follows the attached player's rate.
  let playButton = NSButton(title: "▶", target: nil, action: nil)
  var onPlay: (() -> Void)?
  @objc private func playButtonPressed() { onPlay?(); refreshPlayButton() }
  func refreshPlayButton() {
    let playing = (videoLayer.player?.rate ?? 0) != 0
    let title = playing ? "❚❚" : "▶"
    if playButton.title != title { playButton.title = title }
    playButton.toolTip = playing ? "Pause (Space)" : "Play (Space)"
    playButton.setAccessibilityLabel(playing ? "Pause" : "Play")
  }
  let zoomNavigator = ViewerNavigatorView()
  private(set) var handArmed = false
  private var handLast: CGPoint?
  /// D9: the player's quick-play copy size (nil = originals), from Workspace.zoomQuickPlayCopy() via renderBacking.
  private(set) var quickPlayCopy: CGSize?
  let quickPlayLabel = NSTextField(labelWithString: "Quick-play copy")
  /// D9: shown while the zoomed picture asks for more pixels than the quick-play copy has AND the copy is what is on
  /// screen (playing / skimming / before the settle; a settled frame at rest is always the original, ViewerSettle).
  func updateQuickPlayLabel() {
    var show = false
    if case .level(let z) = zoom.mode, !snapshotMode, settledOriginal == nil, let copy = quickPlayCopy {
      show = zoomProject.width * CGFloat(z) > copy.width + 0.5 || zoomProject.height * CGFloat(z) > copy.height + 0.5
    }
    if quickPlayLabel.isHidden == show { quickPlayLabel.isHidden = !show }
  }
  private var appliedZoomFilter = CALayerContentsFilter.linear
  /// Backing pixels per point for this view (2 on a Retina screen).
  var backingScale: CGFloat { convertToBacking(NSRect(x: 0, y: 0, width: 1, height: 1)).width }
  /// The backing size Workspace.viewerSize() renders for: this view's backing size at EVERY zoom, exactly as before
  /// VZOOM (fix round 1, P1-a: the player, skim, settle and live-preview renders all feed the scopes, so the render
  /// never follows the zoom and scope readings never change with it; detail at 100% comes from the settled original,
  /// which is already the full project size). Also records the project size, and a new document (D7) resets to Fit.
  func renderBacking(project: CGSize, document: UInt64, copy: CGSize? = nil) -> CGSize {
    let backing = convertToBacking(bounds).size
    if quickPlayCopy != copy { quickPlayCopy = copy; updateQuickPlayLabel() }
    if zoomDocument != document {
      zoomDocument = document
      if zoom != ViewerZoomState() { zoom = ViewerZoomState(); zoomChanged() }
    }
    if zoomProject != project { zoomProject = project; if !zoom.mode.isFit { needsLayout = true } }
    guard !snapshotMode else { return backing }
    return ViewerZoom.renderBacking(project: project, viewerBacking: backing, zoom: zoom.mode)
  }
  /// The picture's rect in this view's points (y up) at the current zoom and pan.
  var zoomPictureRect: CGRect {
    let w = convert(NSPoint.zero, to: nil), s = backingScale  // the viewer's origin on the window's backing-pixel grid (D2: 1:1 at 100%)
    let origin = CGPoint(x: w.x * s, y: w.y * s)
    return ViewerZoom.pictureRect(project: zoomProject, viewerPoints: bounds.size, backingScale: backingScale, zoom: zoom.mode, pan: zoom.pan,
      backingOrigin: CGPoint(x: origin.x - origin.x.rounded(.down), y: origin.y - origin.y.rounded(.down)))
  }
  private var layersZoomed: Bool { !(zoom.mode.isFit || snapshotMode || zoomProject.width <= 0 || zoomProject.height <= 0) }
  private var zoomLayerFrame: CGRect { layersZoomed ? zoomPictureRect : bounds }
  private var zoomPopupReserve: CGFloat { zoomPopup.isHidden ? 0 : zoomPopup.frame.width + 6 + (quickPlayLabel.isHidden ? 0 : quickPlayLabel.frame.width + 6) }
  func setZoom(_ mode: ViewerZoomState.Mode) {
    guard !snapshotMode, zoomProject.width > 0, zoomProject.height > 0 else { updateZoomPopup(); return }
    let old = zoom
    zoom.pan = ViewerZoom.rescaledPan(zoom.pan, from: old.mode, to: mode)
    zoom.mode = mode
    clampZoomPan()
    guard zoom != old else { updateZoomPopup(); return }
    zoomChanged()
  }
  /// Command-= / Command--: the next D1 level above / below the displayed scale.
  func stepZoom(up: Bool) {
    let fitScale = ViewerZoom.fitScale(project: zoomProject, viewerBacking: convertToBacking(bounds).size)
    setZoom(ViewerZoom.step(zoom.mode, fitScale: fitScale, up: up))
  }
  /// Moves the picture by `d` points (y up), clamped (D5). Pan never re-renders: only the layer frames move.
  func panZoom(by d: CGPoint) {
    guard !zoom.mode.isFit else { return }
    let old = zoom.pan
    zoom.pan = CGPoint(x: old.x + d.x, y: old.y + d.y)
    clampZoomPan()
    if zoom.pan != old { zoomChanged() }
  }
  /// D5: H arms the viewer hand (drag pans), A disarms it.
  func armHand() {
    guard !handArmed else { return }
    handArmed = true
    window?.invalidateCursorRects(for: self)
  }
  func disarmHand() {
    guard handArmed else { return }
    handArmed = false
    if handLast != nil { handLast = nil; NSCursor.pop() }
    window?.invalidateCursorRects(for: self)
  }
  private func clampZoomPan() {
    guard case .level(let z) = zoom.mode else { zoom.pan = .zero; return }
    zoom.pan = ViewerZoom.clampPan(
      zoom.pan, picture: ViewerZoom.pictureSize(project: zoomProject, backingScale: backingScale, level: z), viewer: bounds.size)
  }
  private func zoomChanged() {
    updateZoomPopup()
    needsLayout = true
    layoutSubtreeIfNeeded()
    refreshPictureConsumers()
  }
  /// Fix round 1, P1-b: a zoom or pan moves the picture rect, so every overlay that paints or hit-tests against it
  /// (scope region, note pins, transform handles and focus target, and any overlay installed later) is invalidated in
  /// the same turn; the next display pass repaints them at the new mapping.
  /// Fix round 2: repainting is not enough for state an overlay keeps between paints, so every `ViewerPictureFollower`
  /// also re-derives it from the new picture rect SYNCHRONOUSLY, before another event can reach it: the transform
  /// controls' hit targets and an open title text box (TransformOverlay), an open note text box (NoteOverlay).
  func refreshPictureConsumers() {
    for view in subviews where view !== zoomPopup && view !== quickPlayLabel && view !== playButton {
      view.needsDisplay = true
      (view as? ViewerPictureFollower)?.pictureRectChanged()
    }
  }
  private func updateZoomPopup() {
    switch zoom.mode {
    case .fit: zoomPopup.selectItem(at: 0)
    case .level(let z): zoomPopup.selectItem(at: (ViewerZoomLevel.levels.firstIndex(of: z) ?? -1) + 1)
    }
  }
  private func installZoomControls() {
    zoomPopup.addItems(withTitles: ["Fit"] + ViewerZoomLevel.levels.map(ViewerZoomLevel.title))
    zoomPopup.controlSize = .small
    zoomPopup.font = .systemFont(ofSize: 11)
    zoomPopup.appearance = NSAppearance(named: .darkAqua)
    zoomPopup.target = self
    zoomPopup.action = #selector(zoomPopupChose)
    zoomPopup.setAccessibilityLabel("Viewer Zoom")
    zoomPopup.toolTip = "Viewer zoom (Command-Plus, Command-Minus, Shift-Z = Fit)"
    zoomPopup.sizeToFit()
    // Readable over any picture (a bright zoomed frame washed the bare pop-up out in the 10/8 live capture).
    zoomPopup.wantsLayer = true
    zoomPopup.layer?.backgroundColor = Night.panel
    zoomPopup.layer?.borderColor = Night.hairlineStrong;zoomPopup.layer?.borderWidth=1
    zoomPopup.contentTintColor=NSColor(cgColor:Night.textControl)!
    zoomPopup.layer?.cornerRadius = 4
    zoomPopup.isHidden = snapshotMode
    addSubview(zoomPopup, positioned: .above, relativeTo: noteOverlay)
    quickPlayLabel.font = .systemFont(ofSize: 10); quickPlayLabel.textColor = NSColor(cgColor:Night.text)!
    quickPlayLabel.backgroundColor = NSColor(cgColor:Night.panel)!; quickPlayLabel.drawsBackground = true
    quickPlayLabel.isHidden = true; quickPlayLabel.sizeToFit()
    addSubview(quickPlayLabel, positioned: .above, relativeTo: noteOverlay)
    zoomNavigator.isHidden = true
    zoomNavigator.onDrag = { [weak self] d in self?.navigatorDragged(d) }
    addSubview(zoomNavigator, positioned: .above, relativeTo: noteOverlay)
    playButton.bezelStyle = .rounded; playButton.controlSize = .small; playButton.font = .systemFont(ofSize: 10)
    playButton.contentTintColor=NSColor(cgColor:Night.textControl)!
    playButton.target = self; playButton.action = #selector(playButtonPressed); playButton.refusesFirstResponder = true
    playButton.isHidden = snapshotMode
    refreshPlayButton()
    addSubview(playButton, positioned: .above, relativeTo: noteOverlay)
  }
  @objc private func zoomPopupChose() {
    let i = zoomPopup.indexOfSelectedItem
    window?.makeFirstResponder(self)
    setZoom(i <= 0 || i > ViewerZoomLevel.levels.count ? .fit : .level(ViewerZoomLevel.levels[i - 1]))
  }
  private func layoutZoomControls() {
    clampZoomPan()
    let size = zoomPopup.frame.size
    zoomPopup.frame = NSRect(x: max(0, bounds.width - size.width - 6), y: max(0, bounds.height - size.height - 4), width: size.width, height: size.height)
    // Bottom centre, on the Note / Notes buttons' row (NoteOverlay: 22 pt tall, 6 pt from the bottom; this view is not flipped).
    playButton.frame = NSRect(x: (bounds.width - 40) / 2, y: 6, width: 40, height: 22)
    let label = quickPlayLabel.frame.size
    quickPlayLabel.frame = NSRect(x: max(0, zoomPopup.frame.minX - label.width - 6), y: zoomPopup.frame.midY - label.height / 2, width: label.width, height: label.height)
    updateQuickPlayLabel()
    var filter = CALayerContentsFilter.linear
    if case .level(let z) = zoom.mode, z > 1, !snapshotMode { filter = .nearest }
    if filter != appliedZoomFilter || filter == .nearest {
      appliedZoomFilter = filter
      for l in [retainedFrame, videoLayer] + (videoLayer.sublayers ?? []) { l.magnificationFilter = filter }
    }
    let picture = zoomPictureRect
    let show = !snapshotMode && !zoom.mode.isFit && ViewerZoom.needsNavigator(picture: picture.size, viewer: bounds.size)
    zoomNavigator.isHidden = !show
    guard show else { return }
    let r = ViewerZoom.navigatorRects(project: zoomProject, viewer: bounds.size, picture: picture)
    // Bottom-right, above the Note / Notes buttons (NoteOverlay: 22 pt tall, 6 pt from the bottom).
    zoomNavigator.frame = NSRect(x: max(0, bounds.width - r.navigator.width - 8), y: 36, width: r.navigator.width, height: r.navigator.height)
    zoomNavigator.show(image: lastFrame, red: r.red)
  }
  private func navigatorDragged(_ d: CGPoint) {
    let r = ViewerZoom.navigatorRects(project: zoomProject, viewer: bounds.size, picture: zoomPictureRect)
    panZoom(by: ViewerZoom.panDelta(navigatorDrag: d, picture: zoomPictureRect.size, navigator: r.navigator.size))
  }
  /// The hand owns every click on the picture while armed (so a drag never reaches the transform or note overlays);
  /// the pop-up and the navigator keep their own clicks.
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    guard handArmed, let hit, !hit.isDescendant(of: zoomPopup), !hit.isDescendant(of: zoomNavigator), !hit.isDescendant(of: playButton) else { return hit }
    return self
  }
  private func handDown(_ event: NSEvent) {
    guard handArmed else { return }
    if handLast == nil { NSCursor.closedHand.push() }
    handLast = convert(event.locationInWindow, from: nil)
  }
  override func mouseDragged(with event: NSEvent) {
    guard handArmed, let last = handLast else { super.mouseDragged(with: event); return }
    let p = convert(event.locationInWindow, from: nil)
    handLast = p
    panZoom(by: CGPoint(x: p.x - last.x, y: p.y - last.y))
  }
  override func mouseUp(with event: NSEvent) {
    guard handLast != nil else { super.mouseUp(with: event); return }
    handLast = nil
    NSCursor.pop()
  }
  override func resetCursorRects() {
    super.resetCursorRects()
    if handArmed { addCursorRect(bounds, cursor: .openHand) }
  }
  /// D5: two-finger scroll pans while the picture is larger than the viewer; otherwise today's behaviour.
  override func scrollWheel(with event: NSEvent) {
    guard !zoom.mode.isFit, ViewerZoom.needsNavigator(picture: zoomPictureRect.size, viewer: bounds.size) else {
      super.scrollWheel(with: event); return
    }
    let k: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
    panZoom(by: CGPoint(x: event.scrollingDeltaX * k, y: -event.scrollingDeltaY * k))
  }
}
/// VZOOM D4: the whole frame in miniature with a red box over the visible part; drag it to pan.
@MainActor final class ViewerNavigatorView: NSView {
  var onDrag: ((CGPoint) -> Void)?
  private let imageLayer = CALayer(), redLayer = CALayer()
  private var last: CGPoint?
  private(set) var redRectForProof = CGRect.zero
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.backgroundColor = Night.panel.copy(alpha:0.9)!
    layer?.borderColor = Night.hairlineStrong
    layer?.borderWidth = 1
    for l in [imageLayer, redLayer] { l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]; layer?.addSublayer(l) }
    imageLayer.contentsGravity = .resize
    redLayer.borderColor = NSColor.systemRed.cgColor
    redLayer.borderWidth = 1.5
  }
  required init?(coder: NSCoder) { fatalError("Programmatic navigator") }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  func show(image: CGImage?, red: CGRect) {
    CATransaction.begin(); CATransaction.setDisableActions(true)
    imageLayer.frame = bounds
    imageLayer.contents = image
    redLayer.frame = red
    CATransaction.commit()
    redRectForProof = red
  }
  override func mouseDown(with event: NSEvent) { last = convert(event.locationInWindow, from: nil) }
  override func mouseDragged(with event: NSEvent) {
    guard let a = last else { return }
    let p = convert(event.locationInWindow, from: nil)
    last = p
    onDrag?(CGPoint(x: p.x - a.x, y: p.y - a.y))
  }
  override func mouseUp(with event: NSEvent) { last = nil }
}
@MainActor final class WaveformView: NSView {
  let viewPopup = NSPopUpButton()
  private let regionButton = NSButton(title:"Region",target:nil,action:nil)
  private let settingsPopup = NSPopUpButton()
  private var settingsObserver:NSObjectProtocol?
  var isMoving = false { didSet { needsDisplay = true } }
  var mode: ScopeMode = .paradeLuma
  var scopeFrame: ScopeFrame? { didSet { needsDisplay = true } }
  var waveform: LumaWaveform? {
    didSet {
      if waveform == nil { scopeFrame = nil }
      needsDisplay = true
    }
  }
  override init(frame: NSRect) {
    super.init(frame: frame)
    viewPopup.pullsDown = true
    viewPopup.addItems(withTitles: ["View"] + ScopeMode.allCases.map(\.title))
    viewPopup.target = self
    viewPopup.action = #selector(modeChanged)
    viewPopup.font = .systemFont(ofSize: 10)
    addSubview(viewPopup)
    regionButton.setButtonType(.toggle); regionButton.target=self; regionButton.action=#selector(toggleRegion); regionButton.font = .systemFont(ofSize:10); addSubview(regionButton)
    settingsPopup.pullsDown=true; settingsPopup.addItems(withTitles:["⚙", "Show Skin Tone Indicator", "75% targets", "100% targets", "Both targets"])
    settingsPopup.target=self; settingsPopup.action=#selector(settingsChanged); settingsPopup.font = .systemFont(ofSize:10); addSubview(settingsPopup)
    for button in [viewPopup,regionButton,settingsPopup] {
      styleInspectorAction(button,background:Night.black)
      button.contentTintColor=NSColor(cgColor:Night.textControl)!
      button.layer?.cornerRadius=0
    }
    mode = ScopeSettings.mode
    settingsObserver=NotificationCenter.default.addObserver(forName:.editBetterScopeRegionChanged,object:nil,queue:.main) { [weak self] _ in
      Task { @MainActor [weak self] in self?.mode=ScopeSettings.mode; self?.needsDisplay=true }
    }
  }
  required init?(coder: NSCoder) { fatalError("Scope view") }
  @objc func modeChanged() {
    let index = max(0, viewPopup.indexOfSelectedItem - 1)
    mode = ScopeMode.allCases[index]
    ScopeSettings.mode = mode
    needsDisplay = true
  }
  @objc private func toggleRegion() { ScopeProjectBinding.synchronize(); ScopeRegionStore.shared.setEnabled(!ScopeRegionStore.shared.enabled) }
  @objc private func settingsChanged() {
    switch settingsPopup.indexOfSelectedItem {
    case 1: ScopeSettings.skinLine.toggle()
    case 2: ScopeSettings.targets="75"
    case 3: ScopeSettings.targets="100"
    case 4: ScopeSettings.targets="both"
    default: break
    }
    needsDisplay=true
  }
  override func layout() {
    super.layout()
    settingsPopup.frame=CGRect(x:bounds.width-35,y:bounds.height-27,width:32,height:24)
    regionButton.frame=CGRect(x:bounds.width-100,y:bounds.height-27,width:62,height:24)
    viewPopup.frame = CGRect(
      x: max(65, bounds.width - 245), y: bounds.height - 27, width: min(145, bounds.width - 165),
      height: 24)
  }
  override func draw(_ dirtyRect: NSRect) {
    NSColor(cgColor:Night.black)!.setFill()
    bounds.fill()
    let attrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 11),
      .foregroundColor: NSColor(cgColor:Night.textSecondary)!,
    ]
    NSString(string: ScopeRegionStore.shared.region == nil ? "Rec. 709" : "Region").draw(at: CGPoint(x: 9, y: bounds.maxY - 23), withAttributes: attrs)
    guard let c = NSGraphicsContext.current?.cgContext else { return }
    ScopeProjectBinding.synchronize()
    regionButton.state = ScopeRegionStore.shared.enabled ? .on : .off
    settingsPopup.item(at:1)?.state = ScopeSettings.skinLine ? .on : .off
    let moving=isMoving || ScopeProjectBinding.host?.commandIsMoving == true
    let hasReadout = scopeFrame?.summary?.region != nil || moving
    if moving { NSString(string:"moving: " + (ScopeProjectBinding.host?.commandViewerMedia.rawValue ?? "proxy")).draw(at:CGPoint(x:9,y:5),withAttributes:attrs) }
    else if let summary=scopeFrame?.summary,let r=summary.region {
      func number(_ v:Double?,_ format:String,_ field:String) -> String {
        if let v { return String(format:format,v) }
        switch summary.validity["region."+field] {
        case "too_few_pixels":return "too few pixels"
        case "insufficient_chroma","zero_resultant":return "no color to measure"
        default:return "no clear direction"
        }
      }
      let text="Region · Y′ " + number(r.yMean,"%.1f","Y_mean") + " · hue " + number(r.hue,"%.1f°","hue") + " · " + number(r.deltaToSkinLine,"%.1f° off the skin line","delta_to_skin_line") + " · chroma " + number(r.chroma,"%.3f","chroma") + " · spread " + number(r.hueSpread,"%.1f°","hue_spread") + " · \(r.n) px"
      NSString(string:text).draw(at:CGPoint(x:9,y:5),withAttributes:attrs)
    }
    let area = CGRect(x: 0, y: hasReadout ? 24 : 0, width: bounds.width, height: max(1, bounds.height - (hasReadout ? 56 : 32)))
    func waveform(_ rect: CGRect, image: CGImage?, parade: Bool) {
      let graph = rect.insetBy(dx: 30, dy: 23)
      if let image {
        c.interpolationQuality = .high
        c.draw(image, in: graph)
      }
      c.setStrokeColor(CGColor(gray: 0.25, alpha: 0.75))
      c.setLineWidth(1 / max(1, window?.backingScaleFactor ?? 1))
      for v in [-20, 0, 25, 50, 75, 100, 120] {
        let y = graph.minY + CGFloat(v + 20) / 140 * graph.height
        c.move(to: CGPoint(x: graph.minX, y: y))
        c.addLine(to: CGPoint(x: graph.maxX, y: y))
        c.strokePath()
        NSString(string: String(v)).draw(at: CGPoint(x: 4, y: y - 5), withAttributes: attrs)
      }
      c.stroke(graph)
      NSString(string: parade ? "RGB Parade" : "Luma").draw(
        at: CGPoint(x: graph.minX, y: rect.maxY - 16), withAttributes: attrs)
      if parade {
        for (n, label) in ["Red", "Green", "Blue"].enumerated() {
          let x = graph.minX + CGFloat(n) * graph.width / 3
          c.move(to: CGPoint(x: x, y: graph.minY))
          c.addLine(to: CGPoint(x: x, y: graph.maxY))
          c.strokePath()
          NSString(string: label).draw(
            at: CGPoint(x: x + graph.width / 6 - 12, y: rect.minY + 5), withAttributes: attrs)
        }
      }
    }
    switch mode {
    case .paradeLuma:
      waveform(
        CGRect(x: 0, y: area.minY + area.height / 2, width: area.width, height: area.height / 2),
        image: scopeFrame?.parade, parade: true)
      waveform(
        CGRect(x: 0, y: area.minY, width: area.width, height: area.height / 2), image: scopeFrame?.luma,
        parade: false)
    case .parade: waveform(area, image: scopeFrame?.parade, parade: true)
    case .luma: waveform(area, image: scopeFrame?.luma, parade: false)
    case .vectorscope:
      let side = max(1, min(area.width - 30, area.height - 40))
      let r = CGRect(
        x: (area.width - side) / 2, y: area.minY + (area.height - side) / 2, width: side, height: side)
      if let image = scopeFrame?.vectorscope { c.draw(image, in: r) }
      c.setStrokeColor(CGColor(gray: 0.3, alpha: 1))
      c.setLineWidth(0.5)
      c.strokeEllipse(in: r.insetBy(dx: side / 12, dy: side / 12))
      c.move(to: CGPoint(x: r.midX, y: r.minY))
      c.addLine(to: CGPoint(x: r.midX, y: r.maxY))
      c.move(to: CGPoint(x: r.minX, y: r.midY))
      c.addLine(to: CGPoint(x: r.maxX, y: r.midY))
      c.strokePath()
      let targets = (ScopeSettings.targets == "75" ? [] : ScopeHistogram.targets) + (ScopeSettings.targets == "100" ? [] : ScopeHistogram.targets75)
      for (label, cb, cr) in targets {
        let p = CGPoint(x: r.midX + CGFloat(cb) / 1.2 * side, y: r.midY + CGFloat(cr) / 1.2 * side)
        c.stroke(CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6))
        NSString(string: label).draw(at: CGPoint(x: p.x + 4, y: p.y + 2), withAttributes: attrs)
      }
      if ScopeSettings.skinLine {
      let angle = 123 * Double.pi / 180
      c.move(to: CGPoint(x: r.midX, y: r.midY))
      c.addLine(
        to: CGPoint(x: r.midX + cos(angle) * side * 0.45, y: r.midY + sin(angle) * side * 0.45))
      c.strokePath()
      }
    }
  }
}
@MainActor final class TransportWindow: NSWindow {
  var command: ((NSEvent, Bool) -> Bool)?
  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown || event.type == .keyUp,
      command?(event, event.type == .keyDown) == true
    {
      return
    }
    super.sendEvent(event)
  }
}

@MainActor private final class TrimPreview: NSView {
  var images: [CGImage] = [], names: [String] = []
  override func draw(_ dirty: NSRect) {
    NSColor.black.setFill()
    bounds.fill()
    guard let c = NSGraphicsContext.current?.cgContext, !images.isEmpty else { return }
    for (n, image) in images.enumerated() {
      let slot = CGRect(
        x: CGFloat(n) * bounds.width / CGFloat(images.count), y: 26,
        width: bounds.width / CGFloat(images.count), height: max(1, bounds.height - 26))
      let scale = min(slot.width / CGFloat(image.width), slot.height / CGFloat(image.height))
      let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
      c.draw(
        image,
        in: CGRect(
          x: slot.midX - size.width / 2, y: slot.midY - size.height / 2, width: size.width,
          height: size.height))
      let text = NSAttributedString(
        string: names.indices.contains(n) ? names[n] : "",
        attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.white])
      text.draw(at: CGPoint(x: slot.minX + 8, y: 5))
    }
  }
}

/// VZOOM fix round 2: an overlay that keeps geometry derived from the viewer's picture rect between paints (hit targets,
/// an open text box). ViewerView.refreshPictureConsumers calls it in the same turn as every zoom or pan, so that state
/// is never stale while the repaint is pending. It must only re-derive from the current picture rect (never render).
@MainActor protocol ViewerPictureFollower: AnyObject {
  func pictureRectChanged()
}
