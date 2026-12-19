import AppKit
import EditBetterCore

@MainActor final class EditorRoot: NSView, NSSplitViewDelegate {
  weak var workspace: Workspace?
  let top = StableSplitView(), viewerSplit = StableSplitView(), browserScroll = NSScrollView(),
    timelineScroll = NSScrollView()
  let browser = BrowserView(frame: .zero), viewer = ViewerView(frame: .zero),
    scopes = WaveformView(frame: .zero), inspector = InspectorView(frame: .zero),
    timeline = TimelineView(frame: .zero), ruler = TimelineRulerView(frame: .zero)
  let brand = NSTextField(labelWithString: "EditBetter")
  private let brandPlus = NightBrandPlus(frame: .zero)
  let shareButton = NSButton(frame: .zero)
  let title = NSTextField(labelWithString: "Edit Better"),
    status = NSTextField(labelWithString: "Import media to begin"),
    crumbs = BreadcrumbView(frame: .zero),
    tool = NSPopUpButton(), snap = NSButton(), skim = NSButton(), fit = NSButton(),
    importButton = NSButton(), projectButton = NSButton(), timelineButton = NSButton()
  // WO-06 Night B (amendment): the three pane toggles at the right end of the control row, and the pane they open.
  let effectsToggle = NSButton(), transitionsToggle = NSButton(), claudeToggle = NSButton()
  let lowerRightPane = LowerRightPane(frame: .zero)
  let lowerPaneDivider = LowerPaneDividerHandle(frame: .zero)
  /// LP-H2: the open pane (read-only). nil = none.
  private(set) var openLowerPane: LowerPane?
  private var lowerPaneWidth = LowerPaneGeometry.defaultWidth
  private var lowerPaneDrag: CGFloat?, lowerPaneDragMoved = false
  private let lowerStore = LowerPaneMemory.store(
    environment: ProcessInfo.processInfo.environment, arguments: ProcessInfo.processInfo.arguments)
  private var savedLowerPane: LowerPaneMemory?
  /// Test-only (LR-R04): `EDITBETTER_PANE_REPORT=<file>` gets one JSON line after each layout that changed the open pane or a pane rect.
  private let paneReportURL = ProcessInfo.processInfo.environment["EDITBETTER_PANE_REPORT"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
  private var paneReportHandle: FileHandle?, paneReportSeq = 0, lastReportKey = ""
  /// The bottom of the lower region: the Video Animation strip's bottom while it shows, else the timeline's.
  var lowerRegionBottom: CGFloat { videoAnimationShown ? animationEditor.frame.maxY : timelineScroll.frame.maxY }
  let animationEditor = AnimationEditorView(frame: .zero)
  /// WO-08 H10 (S0-B): lane 2-B's caption strip, carved between ruler and timeline while the project has a caption
  /// track (LP-10), and the PN-03 "Claude is working" bar across the top of the timeline.
  let captionLane = CaptionLaneView(frame: .zero)
  static let captionStripHeight: CGFloat = 22
  var captionStripHeight: CGFloat { workspace?.project.captions != nil ? Self.captionStripHeight : 0 }
  let claudeBanner = NSTextField(labelWithString: "Claude is working on your request · Esc to stop")
  static let animationHeight: CGFloat = 160
  var videoAnimationShown: Bool { !animationEditor.isHidden }
  // Keep the normal pane plan byte-for-byte while hidden. In a short window, showing the fixed
  // strip borrows only the space needed from the viewer row to retain an 80 pt timeline.
  private var paneTopFraction: CGFloat {
    guard videoAnimationShown else { return topFraction }
    let maximumTop = bounds.height - 145 - Self.animationHeight - 80
    return min(topFraction, maximumTop / max(1, bounds.height - EditorPaneLayout.splitChrome))
  }
  func toggleVideoAnimation() {
    animationEditor.isHidden.toggle()
    needsLayout = true
    layoutSubtreeIfNeeded()
    if videoAnimationShown { animationEditor.refresh() }
  }
  let appearanceButton = NSButton()
  let documentAction = NSButton(), documentCopy = NSButton()
  let audioSkim = NSButton()
  var appearanceWindow: NSWindow? { appearancePopover?.contentViewController?.view.window }
  private var appearancePopover: NSPopover?
  /// The viewer/timeline line's grab strip; added last so it sits above its neighbours.
  let divider = PaneDividerHandle(frame: .zero)
  private var topFraction = EditorLayoutMemory.standard.topFraction,
    dividerDrag: EditorDividerDrag?, dividerMoved = false
  private var browserWidth = EditorLayoutMemory.standard.browserWidth,
    inspectorWidth = EditorLayoutMemory.standard.inspectorWidth,
    scopeWidth = EditorLayoutMemory.standard.scopeWidth
  private var enforcingPanes = false
  /// Where pane sizes are remembered between launches; nil for tests, self-tests and offscreen or
  /// live-capture launches, which never read or write Chris's layout.
  private let layoutStore = EditorLayoutMemory.store(
    environment: ProcessInfo.processInfo.environment, arguments: ProcessInfo.processInfo.arguments)
  private var savedLayout: EditorLayoutMemory?
  private var currentLayout: EditorLayoutMemory {
    EditorLayoutMemory(
      topFraction: topFraction, browserWidth: browserWidth, inspectorWidth: inspectorWidth,
      scopeWidth: scopeWidth)
  }
  override var isFlipped: Bool { true }
  /// Night's 44-pt top bar is our own view (full-size content), so AppKit's title-bar double-click never fires there.
  /// A double-click on the bar that no control took does what System Settings › Desktop & Dock says a title bar does
  /// (Chris 11/9: "go ahead and throw it in"). Single clicks are untouched, so dragging the window stays native.
  enum TitleBarDoubleClick: Equatable { case zoom, minimize, nothing
    static func current() -> TitleBarDoubleClick {
      let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain) ?? [:]
      switch global["AppleActionOnDoubleClick"] as? String {
      case "Minimize": return .minimize
      case "None", "Do Nothing": return .nothing
      case "Maximize", "Fill", "Zoom": return .zoom
      default: return (global["AppleMiniaturizeOnDoubleClick"] as? Bool) == true ? .minimize : .zoom
      }
    }
  }
  var lastTitleBarDoubleClick: TitleBarDoubleClick?   // read by TOPBAR-DBLCLICK (WO06L2BSelfTest)
  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    if event.clickCount == 2, point.y >= 0, point.y < 44, let window,
       ProcessInfo.processInfo.environment["EB_TWK_DBLCLICK_FAULT"] != "off" {
      let action = TitleBarDoubleClick.current()
      lastTitleBarDoubleClick = action
      switch action {
      case .zoom: window.performZoom(nil)
      case .minimize: window.performMiniaturize(nil)
      case .nothing: break
      }
      return
    }
    super.mouseDown(with: event)
  }
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.backgroundColor = Night.ground
    brand.attributedStringValue = NSAttributedString(string: "EditBetter", attributes: [
      .font: Night.brandFont(size: 17) as NSFont, .kern: Night.brandTracking,
      .foregroundColor: NSColor(cgColor: Night.text)!,
    ])
    brandPlus.identifier = NSUserInterfaceItemIdentifier("night-brand-plus")
    title.font = .systemFont(ofSize: 13, weight: .semibold)
    title.textColor = NSColor(cgColor: Night.text)!
    title.alignment = .center
    title.lineBreakMode = .byTruncatingTail
    status.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    status.textColor = .secondaryLabelColor
    top.delegate = self
    viewerSplit.delegate = self
    top.isVertical = true
    top.dividerStyle = .thin
    viewerSplit.isVertical = true
    viewerSplit.dividerStyle = .thin
    viewerSplit.addArrangedSubview(scopes)
    viewerSplit.addArrangedSubview(viewer)
    browserScroll.documentView = browser
    browserScroll.hasVerticalScroller = true
    browserScroll.autohidesScrollers = true
    browserScroll.borderType = .noBorder
    top.addArrangedSubview(browserScroll)
    top.addArrangedSubview(viewerSplit)
    top.addArrangedSubview(inspector)
    timelineScroll.documentView = timeline
    timelineScroll.hasVerticalScroller = true
    timelineScroll.hasHorizontalScroller = true
    timelineScroll.autohidesScrollers = true
    timelineScroll.borderType = .noBorder
    for view in [
      brand, brandPlus, title, shareButton, status, top, crumbs, tool, snap, skim, fit, importButton, projectButton,
      timelineButton, appearanceButton, documentAction, documentCopy, ruler, timelineScroll, audioSkim,
      effectsToggle, transitionsToggle, claudeToggle, lowerRightPane,
    ] { addSubview(view) }
    animationEditor.isHidden = true
    addSubview(animationEditor)
    captionLane.isHidden = true
    addSubview(captionLane)
    claudeBanner.font = .systemFont(ofSize: 11, weight: .medium); claudeBanner.textColor = .black
    claudeBanner.drawsBackground = true; claudeBanner.backgroundColor = .systemOrange; claudeBanner.alignment = .center
    claudeBanner.isHidden = true
    addSubview(claudeBanner)
    addSubview(divider)
    addSubview(lowerPaneDivider)
    lowerPaneDivider.isHidden = true
    lowerPaneDivider.pressed = { [weak self] x, clicks in self?.lowerPaneDividerPressed(x, clickCount: clicks) }
    lowerPaneDivider.dragged = { [weak self] x in self?.lowerPaneDividerDragged(x) }
    lowerPaneDivider.released = { [weak self] in self?.lowerPaneDividerReleased() }
    lowerRightPane.willInteract = { [weak self] in self?.workspace?.handOffFocusToTimeline() ?? true }
    // The Media · Titles switch hangs on the browser's scroll view, above the list.
    browserScroll.automaticallyAdjustsContentInsets = false
    browserScroll.contentInsets = NSEdgeInsets(top: BrowserView.switcherHeight, left: 0, bottom: 0, right: 0)
    browserScroll.drawsBackground = true
    browserScroll.backgroundColor = NSColor(cgColor: Night.panel)!
    browserScroll.addSubview(browser.switcher)
    browserScroll.contentView.scroll(to: NSPoint(x: 0, y: -BrowserView.switcherHeight))
    divider.styleSource = top
    divider.pressed = { [weak self] y, clicks in self?.dividerPressed(y, clickCount: clicks) }
    divider.dragged = { [weak self] y in self?.dividerDragged(y) }
    divider.released = { [weak self] in self?.dividerReleased() }
    restoreLayout()
    documentAction.target = self; documentAction.action = #selector(documentActionClicked)
    documentCopy.target = self; documentCopy.action = #selector(documentCopyClicked)
    documentCopy.title = "Save a copy"; documentAction.isHidden = true; documentCopy.isHidden = true
    // LR-03: the tool menu stays a pop-up (indices 0-3 unchanged); its closed button shows the current tool's icon.
    for (title, key, symbol) in Self.toolRows {
      let image = RailIcons.named(symbol)
      tool.addItem(withTitle: title)
      guard let item = tool.lastItem else { continue }
      item.image = image
      let tab = NSMutableParagraphStyle(); tab.tabStops = [NSTextTab(textAlignment: .right, location: 120)]
      let text = NSMutableAttributedString(string: title + "\t", attributes: [.font: NSFont.menuFont(ofSize: 0), .paragraphStyle: tab])
      text.append(NSAttributedString(string: key, attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: tab]))
      item.attributedTitle = text
    }
    tool.target = self
    tool.action = #selector(toolChanged)
    (tool.cell as? NSPopUpButtonCell)?.imagePosition = .imageOnly
    (tool.cell as? NSPopUpButtonCell)?.arrowPosition = .arrowAtBottom
    tool.bezelStyle = .texturedRounded
    tool.toolTip = RailTips.select
    snap.setButtonType(.toggle)
    snap.target = self
    snap.action = #selector(snapChanged)
    skim.setButtonType(.toggle)
    skim.target = self
    skim.action = #selector(skimChanged)
    audioSkim.title = "Audio ⇧S"
    audioSkim.setButtonType(.toggle)
    audioSkim.target = self
    audioSkim.action = #selector(audioSkimChanged)
    appearanceButton.target = self
    appearanceButton.action = #selector(appearanceChanged)
    fit.target = self
    fit.action = #selector(fitChanged)
    importButton.title = "Import ⌘I"
    importButton.target = self
    importButton.action = #selector(importChanged)
    projectButton.title = "New ⌘N"
    projectButton.target = self
    projectButton.action = #selector(projectChanged)
    timelineButton.title = "Project Viewer"
    timelineButton.target = self
    timelineButton.action = #selector(timelineChanged)
    for button in [snap, skim, fit, importButton, projectButton, timelineButton, appearanceButton] {
      button.bezelStyle = .texturedRounded
      button.font = .systemFont(ofSize: 11)
    }
    // LR-01: icons instead of words on the SAME buttons (same actions, same keys). Toggles light with the accent tint.
    for (button, symbol, tip) in [(snap, "snapping", RailTips.snapping), (skim, "skimming", RailTips.skimming), (fit, "fit", RailTips.fit),
      (appearanceButton, "appearance", RailTips.appearance), (effectsToggle, "effects", RailTips.effects),
      (transitionsToggle, "transitions", RailTips.transitions), (claudeToggle, "claude", RailTips.claude)] {
      button.title = ""; button.image = RailIcons.named(symbol); button.imagePosition = .imageOnly; button.imageScaling = .scaleProportionallyDown
      button.bezelStyle = .texturedRounded; button.toolTip = tip
      button.setAccessibilityLabel(tip)
    }
    for (button, action) in [(effectsToggle, #selector(effectsToggled)), (transitionsToggle, #selector(transitionsToggled)), (claudeToggle, #selector(claudeToggled))] {
      button.setButtonType(.toggle); button.target = self; button.action = action
    }
    // Same button objects and actions; only their chrome changes.
    for (button, symbol, fallback, tip, name) in [
      (projectButton, "plus.square", "plus", "New ⌘N", "New project"),
      (importButton, "arrow.down.to.line", "arrow.down", "Import ⌘I", "Import media"),
      (audioSkim, "speaker.wave.2", "speaker", "Audio ⇧S", "Audio skimming"),
      (timelineButton, "display", "rectangle", "Project Viewer", "Project Viewer"),
    ] {
      button.title = ""; button.imagePosition = .imageOnly
      button.image = RailIcons.symbol(symbol, fallback: fallback, label: name, size: 16)
      button.imageScaling = .scaleProportionallyDown
      button.isBordered = false; button.toolTip = tip; button.setAccessibilityLabel(name)
      button.contentTintColor = NSColor(cgColor: Night.textControl)!
    }
    shareButton.title = "Share"; shareButton.font = .systemFont(ofSize: 12, weight: .semibold)
    shareButton.isBordered = false; shareButton.toolTip = "Share ⌘E"; shareButton.setAccessibilityLabel("Share")
    shareButton.wantsLayer = true; shareButton.layer?.backgroundColor = Night.blueDeep; shareButton.layer?.cornerRadius = 6
    shareButton.attributedTitle = NSAttributedString(string: "Share", attributes: [.font: shareButton.font!, .foregroundColor: NSColor(cgColor: Night.white)!])
    shareButton.target = self; shareButton.action = #selector(shareChanged)
    restoreLowerPane()
    updateRailTint()
  }
  /// The four tools: title, key hint, icon key.
  static let toolRows: [(String, String, String)] = [("Select", "A", "select"), ("Blade", "B", "blade"), ("Trim", "T", "trim"), ("Position", "P", "position")]
  private func updateRailTint() {
    for (button, on) in [(snap, snap.state == .on), (skim, skim.state == .on), (effectsToggle, openLowerPane == .effects),
      (transitionsToggle, openLowerPane == .transitions), (claudeToggle, openLowerPane == .claude)] {
      button.contentTintColor = on ? .controlAccentColor : .secondaryLabelColor
    }
    for button in [fit, appearanceButton] { button.contentTintColor = .secondaryLabelColor }
    tool.contentTintColor = .secondaryLabelColor
    effectsToggle.state = openLowerPane == .effects ? .on : .off
    transitionsToggle.state = openLowerPane == .transitions ? .on : .off
    claudeToggle.state = openLowerPane == .claude ? .on : .off
  }
  required init?(coder: NSCoder) { fatalError("Programmatic workspace") }
  func bind(_ workspace: Workspace) {
    self.workspace = workspace
    top.enforceFrames = { [weak self] in self?.layoutPanes() }
    viewerSplit.enforceFrames = { [weak self] in self?.layoutPanes() }
    crumbs.workspace = workspace
    browser.workspace = workspace
    timeline.workspace = workspace
    ruler.workspace = workspace
    browserScroll.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(
      forName: NSView.boundsDidChangeNotification, object: browserScroll.contentView, queue: .main
    ) { [weak workspace] _ in
      Task { @MainActor in workspace?.warmCaches() }
    }
    timelineScroll.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(
      forName: NSView.boundsDidChangeNotification,
      object: timelineScroll.contentView, queue: .main
    ) { [weak workspace] _ in
      Task { @MainActor in
        workspace?.root.timeline.scrollChanged()
        workspace?.root.updateRulerWidth()
        workspace?.root.ruler.needsDisplay = true
        workspace?.warmCaches()
      }
    }
    inspector.workspace = workspace
    lowerRightPane.workspace = workspace
    if openLowerPane == .effects { lowerRightPane.effects.refresh() }
  }
  private var accessoryObservation: NSKeyValueObservation?
  private weak var chromeWindow: NSWindow?
  private var observedTrailingAccessoryWidth: CGFloat = 0
  private var trailingAccessoryWidth: CGFloat {
    guard let window, window.styleMask.contains(.titled) else { return 0 }
    return window.titlebarAccessoryViewControllers
      .filter { $0.layoutAttribute == .right || $0.layoutAttribute == .trailing }
      .reduce(CGFloat(0)) { $0 + $1.view.frame.width }
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    accessoryObservation?.invalidate(); accessoryObservation = nil
    if let old = chromeWindow {
      for name in [NSWindow.didUpdateNotification, NSWindow.didResizeNotification, NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
        NotificationCenter.default.removeObserver(self, name: name, object: old)
      }
    }
    chromeWindow = window
    observedTrailingAccessoryWidth = trailingAccessoryWidth
    guard let window, window.styleMask.contains(.titled) else { return }
    accessoryObservation = window.observe(\.titlebarAccessoryViewControllers, options: [.new]) { [weak self] _, _ in
      MainActor.assumeIsolated { self?.titlebarAccessoriesChanged() }
    }
    NotificationCenter.default.addObserver(self, selector: #selector(titlebarAccessoriesChanged), name: NSWindow.didUpdateNotification, object: window)
    for name in [NSWindow.didResizeNotification, NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(windowChromeChanged), name: name, object: window)
    }
    windowChromeChanged()
  }
  /// AppKit does not reliably notify KVO for accessory removal. Compare on its normal update too.
  /// Also called by ExportSheet right after it adds or removes the export ring: AppKit sends no window update until the
  /// next event, so an export that ends while Chris isn't touching the app left Share shifted left (night batch LOW 3).
  @objc func titlebarAccessoriesChanged() {
    let width = trailingAccessoryWidth
    guard width != observedTrailingAccessoryWidth else { return }
    // Fail-first for EXP-RING's slide-back step only: the bar never gives the space back when the ring goes away.
    if width < observedTrailingAccessoryWidth, ProcessInfo.processInfo.environment["EB_RING_SLIDE_FAULT"] == "stay" { return }
    observedTrailingAccessoryWidth = width
    needsLayout = true
    windowChromeChanged()
  }
  /// AppKit has laid out its title bar by the next main-queue turn. Keep its native x/spacing.
  @objc private func windowChromeChanged() {
    DispatchQueue.main.async { [weak self] in
      guard let self, let window = self.window else { return }
      if !window.styleMask.contains(.fullScreen) {
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
          guard let button = window.standardWindowButton(kind), let host = button.superview else { continue }
          let target = host.convert(NSPoint(x: 0, y: 22), from: self).y
          button.setFrameOrigin(NSPoint(x: button.frame.minX, y: target - button.frame.height / 2))
        }
      }
      self.needsLayout = true
    }
  }
  override func layout() {
    super.layout()
    let width = bounds.width
    let height = bounds.height
    let panePlan = try? EditorPaneLayout.make(
      size: bounds.size, scopesVisible: !scopes.isHidden, topFraction: paneTopFraction,
      lowerPane: openLowerPane, lowerPaneWidth: lowerPaneWidth)
    let topHeight = panePlan?.top.height ?? 180
    let controlsY = panePlan?.controlsY ?? 48 + topHeight
    // Native traffic-light space is measured in content coordinates, including their AppKit titlebar host.
    let lightRight = window?.styleMask.contains(.fullScreen) == true ? 0
      : (window?.standardWindowButton(.zoomButton).map { convert($0.bounds, from: $0).maxX } ?? 0)
    let brandWidth = ceil(brand.intrinsicContentSize.width) + 4
    brand.frame = NSRect(x: lightRight + 14, y: 11, width: brandWidth, height: 22)
    let plusSize = NSSize(width: 15 * Night.plusBox.width / Night.plusBox.height, height: 15)
    brandPlus.frame = NSRect(x: brand.frame.maxX + 5, y: (44 - plusSize.height) / 2, width: plusSize.width, height: plusSize.height)
    let shareWidth = ceil((shareButton.title as NSString).size(withAttributes: [.font: shareButton.font!]).width) + 28
    let trailingWidth = trailingAccessoryWidth
    shareButton.frame = NSRect(x: width - trailingWidth - 14 - shareWidth, y: 7, width: shareWidth, height: 30)
    timelineButton.frame = NSRect(x: shareButton.frame.minX - 6 - 34, y: 7, width: 34, height: 30)
    audioSkim.frame = NSRect(x: timelineButton.frame.minX - 4 - 34, y: 7, width: 34, height: 30)
    importButton.frame = NSRect(x: audioSkim.frame.minX - 4 - 34, y: 7, width: 34, height: 30)
    projectButton.frame = NSRect(x: importButton.frame.minX - 4 - 34, y: 7, width: 34, height: 30)
    let titleLeft = brandPlus.frame.maxX + 16, titleRight = projectButton.frame.minX - 16
    let titleWidth = min(max(0, titleRight - titleLeft), ceil(title.attributedStringValue.size().width) + 8)
    title.frame = NSRect(x: (titleLeft + titleRight - titleWidth) / 2, y: 13, width: titleWidth, height: 18)
    top.frame = NSRect(x: 0, y: 44, width: width, height: topHeight)
    layoutPanes()
    // LR-04: from the right edge, 12 pt in: Claude, Transitions, Effects (4 pt apart), a 12 pt gap, then Appearance, Fit,
    // Skimming, Snapping (4 pt apart); the tool menu sits 16 pt left of Snapping; the breadcrumbs end 12 pt before it.
    let iconW: CGFloat = 30, iconH: CGFloat = 26, iconY = controlsY + 1.5, gap: CGFloat = 4
    claudeToggle.frame = NSRect(x: width - 12 - iconW, y: iconY, width: iconW, height: iconH)
    transitionsToggle.frame = NSRect(x: claudeToggle.frame.minX - gap - iconW, y: iconY, width: iconW, height: iconH)
    effectsToggle.frame = NSRect(x: transitionsToggle.frame.minX - gap - iconW, y: iconY, width: iconW, height: iconH)
    appearanceButton.frame = NSRect(x: effectsToggle.frame.minX - 12 - iconW, y: iconY, width: iconW, height: iconH)
    fit.frame = NSRect(x: appearanceButton.frame.minX - gap - iconW, y: iconY, width: iconW, height: iconH)
    skim.frame = NSRect(x: fit.frame.minX - gap - iconW, y: iconY, width: iconW, height: iconH)
    snap.frame = NSRect(x: skim.frame.minX - gap - iconW, y: iconY, width: iconW, height: iconH)
    tool.frame = NSRect(x: snap.frame.minX - 16 - 44, y: iconY, width: 44, height: iconH)
    crumbs.frame = NSRect(x: 12, y: controlsY + 2, width: max(180, tool.frame.minX - 12 - 12), height: 26)
    ruler.frame = panePlan?.ruler ?? .zero
    var timelineFrame = panePlan?.timeline ?? .zero
    let strip = captionStripHeight
    captionLane.isHidden = strip == 0
    if strip > 0 {
      captionLane.frame = CGRect(x: timelineFrame.minX, y: timelineFrame.minY, width: timelineFrame.width, height: strip)
      timelineFrame.origin.y += strip; timelineFrame.size.height = max(0, timelineFrame.height - strip)
    }
    if videoAnimationShown {
      timelineFrame.size.height -= Self.animationHeight
      animationEditor.frame = CGRect(x: timelineFrame.minX, y: timelineFrame.maxY,
        width: timelineFrame.width, height: Self.animationHeight)
    }
    timelineScroll.frame = timelineFrame
    claudeBanner.frame = CGRect(x: timelineFrame.minX, y: timelineFrame.minY, width: timelineFrame.width, height: 18)
    // LP-02: the pane spans ruler + timeline + the Video Animation strip; its bottom is the unsplit timeline's bottom.
    lowerRightPane.frame = panePlan?.lowerPane ?? .zero
    lowerRightPane.isHidden = openLowerPane == nil || panePlan?.lowerPane == nil
    lowerPaneDivider.isHidden = lowerRightPane.isHidden
    if !lowerRightPane.isHidden { lowerPaneDivider.frame = LowerPaneGeometry.strip(pane: lowerRightPane.frame) }
    status.frame = NSRect(x: 15, y: height - 25, width: width - (documentAction.isHidden ? 30 : 270), height: 20)
    documentAction.frame = NSRect(x: width - 250, y: height - 29, width: 115, height: 28)
    documentCopy.frame = NSRect(x: width - 130, y: height - 29, width: 115, height: 28)
    browser.refresh()
    timeline.refresh()
    updateRulerWidth()
    reportPanesIfChanged()
  }
  func reviewTopFraction(_ value: Double) {
    topFraction = min(0.78, max(0.28, CGFloat(value)))
    needsLayout = true
    layoutSubtreeIfNeeded()
  }
  func updateRulerWidth() {
    let width = timelineScroll.contentView.bounds.width
    if width > 0 && ruler.frame.width != width {
      ruler.setFrameSize(CGSize(width: width, height: TimelineLayout.ruler))
    }
  }
  func layoutPanes() {
    guard !enforcingPanes,
      let p = try? EditorPaneLayout.make(
        size: bounds.size, scopesVisible: !scopes.isHidden,
        topFraction: paneTopFraction, browserWidth: browserWidth, inspectorWidth: inspectorWidth,
        scopeWidth: scopeWidth, lowerPane: openLowerPane, lowerPaneWidth: lowerPaneWidth)
    else { return }
    enforcingPanes = true
    defer { enforcingPanes = false }
    top.frame = p.top
    divider.frame = p.divider
    browserScroll.frame = p.browser
    viewerSplit.frame = p.middle
    inspector.frame = p.inspector
    scopes.frame = p.scope
    viewer.frame = p.viewer
    browser.switcher.frame = NSRect(x: 8, y: 4, width: max(40, p.browser.width - 16), height: 20)
  }
  /// The closed-state dictionary is identical to before; "lowerPane" appears only while a pane is open (LP-04).
  var actualPanes: [String: CGRect] {
    var all: [String: CGRect] = [
      "browser": browserScroll.frame, "scope": scopes.frame,
      "viewer": viewer.frame, "inspector": inspector.frame, "timeline": timelineScroll.frame,
      // The ruler's column is as wide as the timeline's; the drawn ruler is shortened by a visible legacy scroller (17 pt),
      // which is not a pane-size matter (with the pane open the timeline can be 560, and 543 would read as a collapsed pane).
      "ruler": CGRect(x: ruler.frame.minX, y: ruler.frame.minY, width: max(ruler.frame.width, timelineScroll.frame.width), height: ruler.frame.height),
    ]
    if openLowerPane != nil { all["lowerPane"] = lowerRightPane.frame }
    return all
  }
  func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool { false }
  func splitView(
    _ splitView: NSSplitView, constrainMinCoordinate proposedMinimum: CGFloat,
    ofSubviewAt dividerIndex: Int
  ) -> CGFloat {
    if splitView === viewerSplit { return 220 }
    return dividerIndex == 0 ? 200 : browserScroll.frame.maxX + 541
  }
  func splitView(
    _ splitView: NSSplitView, constrainMaxCoordinate proposedMaximum: CGFloat,
    ofSubviewAt dividerIndex: Int
  ) -> CGFloat {
    if splitView === viewerSplit { return splitView.bounds.width - 321 }
    return dividerIndex == 0 ? inspector.frame.minX - 542 : splitView.bounds.width - 201
  }
  func splitViewDidResizeSubviews(_ notification: Notification) {
    // Chris 12/12: a window-edge drag never changes (or remembers) pane widths; the viewer takes the change.
    guard !enforcingPanes, NSApp.currentEvent?.type == .leftMouseDragged, window?.inLiveResize != true
    else { return }
    browserWidth = browserScroll.frame.width
    inspectorWidth = inspector.frame.width
    // Hidden scopes get a zero-width frame; keep the last visible width so it is what's remembered.
    if !scopes.isHidden, scopes.frame.width > 0 { scopeWidth = scopes.frame.width }
    layoutPanes()
    // The split view tracks its own drag (event-tracking run-loop mode), so this fires once the
    // drag is over: one write per drag, not one per mouse move.
    NSObject.cancelPreviousPerformRequests(
      withTarget: self, selector: #selector(rememberLayoutAfterPaneDrag), object: nil)
    perform(#selector(rememberLayoutAfterPaneDrag), with: nil, afterDelay: 0.25)
  }
  private func dividerPressed(_ pointerY: CGFloat, clickCount: Int) {
    switch EditorDivider.press(clickCount: clickCount, pointerY: pointerY, boundary: top.frame.maxY) {
    case .drag(let drag):
      dividerDrag = drag
      dividerMoved = false
    case .reset(let fraction):
      dividerDrag = nil
      if setTopFraction(fraction) { rememberLayout() }
    }
  }
  private func dividerDragged(_ pointerY: CGFloat) {
    guard let drag = dividerDrag else { return }
    if setTopFraction(drag.fraction(pointerY: pointerY, height: bounds.height)) { dividerMoved = true }
  }
  private func dividerReleased() {
    guard dividerDrag != nil else { return }
    dividerDrag = nil
    // A click that didn't move the line writes nothing.
    if dividerMoved { rememberLayout() }
  }
  /// True when the line actually moved.
  @discardableResult private func setTopFraction(_ fraction: CGFloat) -> Bool {
    guard fraction != topFraction else { return false }
    topFraction = fraction
    needsLayout = true
    return true
  }
  /// Launch: the remembered layout, fitted to this window (defaults when none or not allowed).
  private func restoreLayout() {
    // Chris 11/30: scopes start OFF and keep whatever he last chose with View > Video Scopes (Cmd-7).
    if let store = layoutStore { scopes.isHidden = !store.bool(forKey: Self.scopesVisibleKey) }
    guard let store = layoutStore, let saved = EditorLayoutMemory.load(from: store) else { return }
    savedLayout = saved
    let fitted = saved.clamped(to: bounds.size, scopesVisible: !scopes.isHidden)
    topFraction = fitted.topFraction
    browserWidth = fitted.browserWidth
    inspectorWidth = fitted.inspectorWidth
    scopeWidth = fitted.scopeWidth
  }
  static let scopesVisibleKey = "EditBetterScopesVisible"
  func rememberScopes() { layoutStore?.set(!scopes.isHidden, forKey: Self.scopesVisibleKey) }
  @objc private func rememberLayoutAfterPaneDrag() { rememberLayout() }
  private func rememberLayout() {
    guard let store = layoutStore else { return }
    let layout = currentLayout
    guard layout != savedLayout else { return }
    layout.save(to: store)
    savedLayout = layout
  }
  // MARK: lower-right pane (WO-06 Night B amendment)

  /// LP-H2: opens, switches or closes the pane. Not an edit: no undo step, no project change, no playback stop, no viewer
  /// rebuild; only the timeline's width changes (LP-08). Remembered (LP-06) unless this launch must not touch Chris's layout.
  func showLowerPane(_ pane: LowerPane?) {
    guard pane != openLowerPane else { return }
    openLowerPane = pane
    lowerRightPane.show(pane)
    updateRailTint()
    rememberLowerPane()
    needsLayout = true
    layoutSubtreeIfNeeded()
  }
  /// Launch: the remembered pane and width, fitted to this window (LP-06). Missing or unreadable = closed / 400.
  private func restoreLowerPane() {
    guard let store = lowerStore else { return }
    let saved = LowerPaneMemory.load(from: store)
    savedLowerPane = saved
    lowerPaneWidth = LowerPaneGeometry.clampWidth(saved.width, windowWidth: bounds.width)
    openLowerPane = saved.open
    lowerRightPane.show(saved.open)
  }
  private func rememberLowerPane() {
    guard let store = lowerStore else { return }
    let memory = LowerPaneMemory(open: openLowerPane, width: lowerPaneWidth)
    guard memory != savedLowerPane else { return }
    memory.save(to: store)
    savedLowerPane = memory
  }
  private func lowerPaneDividerPressed(_ x: CGFloat, clickCount: Int) {
    // LP-07b: the grab strip counts as a pane click.
    guard workspace?.handOffFocusToTimeline() ?? true else { lowerPaneDrag = nil; return }
    if clickCount >= 2 {
      lowerPaneDrag = nil
      setLowerPaneWidth(LowerPaneGeometry.defaultWidth); rememberLowerPane()
      return
    }
    lowerPaneDrag = x - lowerRightPane.frame.minX
    lowerPaneDragMoved = false
  }
  private func lowerPaneDividerDragged(_ x: CGFloat) {
    guard let grab = lowerPaneDrag else { return }
    if setLowerPaneWidth(LowerPaneGeometry.width(pointerX: x, grabOffset: grab, windowWidth: bounds.width)) { lowerPaneDragMoved = true }
  }
  private func lowerPaneDividerReleased() {
    guard lowerPaneDrag != nil else { return }
    lowerPaneDrag = nil
    if lowerPaneDragMoved { rememberLowerPane() }  // one write per drag, on release
  }
  /// Test and proof access: sets the width exactly as a drag would (clamped to the window); true when it changed.
  @discardableResult func setLowerPaneWidth(_ requested: CGFloat) -> Bool {
    let width = LowerPaneGeometry.clampWidth(requested, windowWidth: bounds.width)
    guard width != lowerPaneWidth else { return false }
    lowerPaneWidth = width
    needsLayout = true
    layoutSubtreeIfNeeded()
    return true
  }
  var lowerPaneWidthForProof: CGFloat { lowerPaneWidth }
  /// LR-R04: one JSON line after each completed layout whose open pane or any pane rect changed. Flushed before the next event.
  private func reportPanesIfChanged() {
    guard let url = paneReportURL else { return }
    let panes = actualPanes
    let rects = panes.keys.sorted().map { name -> String in
      let r = panes[name]!
      return "\(name)=\(r.minX),\(r.minY),\(r.width),\(r.height)"
    }
    let key = (openLowerPane?.rawValue ?? "none") + "|" + (videoAnimationShown ? "strip" : "") + "|\(bounds.size.width)x\(bounds.size.height)|" + rects.joined(separator: ";")
    guard key != lastReportKey else { return }
    lastReportKey = key
    paneReportSeq += 1
    var paneJSON: [String: [Double]] = [:]
    for (name, r) in panes { paneJSON[name] = [Double(r.minX), Double(r.minY), Double(r.width), Double(r.height)] }
    let line: [String: Any] = ["seq": paneReportSeq, "open": openLowerPane?.rawValue ?? "none", "strip": videoAnimationShown,
      "window": [Double(bounds.width), Double(bounds.height)], "panes": paneJSON, "lowerRegionBottom": Double(lowerRegionBottom),
      "root": ObjectIdentifier(self).hashValue]  // extra field: which editor window wrote it (a self-test process holds two)
    guard var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
    data.append(0x0A)
    if paneReportHandle == nil {
      if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
      paneReportHandle = try? FileHandle(forWritingTo: url)
      _ = try? paneReportHandle?.seekToEnd()
    }
    try? paneReportHandle?.write(contentsOf: data)
    try? paneReportHandle?.synchronize()
  }
  /// PN-03 hook: the thin amber bar while Claude works (lane 1 calls it through the turn; Esc stops, C3).
  func claudeWorkingBanner(_ visible: Bool) {
    guard claudeBanner.isHidden == visible else { return }
    claudeBanner.isHidden = !visible
    needsLayout = true
  }
  /// The caption track appeared or went away: re-carve the strip (no change to any other pane).
  func layoutCaptionStrip() { needsLayout = true; layoutSubtreeIfNeeded() }
  func refreshDocumentBanner() {
    let readOnly = workspace?.documentSession?.readOnly == true
    let changed = workspace?.documentSession?.outsideChanged == true
    let hidden = !readOnly && !changed
    let title = readOnly ? "Take over" : "Reload"
    status.textColor = readOnly || changed ? .systemOrange : .secondaryLabelColor
    // Called on every status update (proxy progress, every playback tick): relayout the window
    // only when the banner actually changes, or the timeline scroll bars blink (Chris 10/3).
    guard documentAction.isHidden != hidden || documentAction.title != title else { return }
    documentAction.isHidden = hidden
    documentCopy.isHidden = hidden
    documentAction.title = title
    needsLayout = true
  }
  @objc private func documentActionClicked() {
    if workspace?.documentSession?.readOnly == true { workspace?.takeOverDocument() }
    else { workspace?.reloadOutsideProject() }
  }
  @objc private func documentCopyClicked() { _ = workspace?.saveMineAsCopy() }
  /// Both visible and native document identity follow the same dirty state, including autosave.
  func refreshDocumentTitle() {
    guard let w = workspace else { return }
    let name = w.project.name + (w.dirty ? " •" : "")
    if title.stringValue != name { title.stringValue = name; needsLayout = true }
    w.window.title = "Edit Better — " + name
  }
  override func draw(_ dirtyRect: NSRect) {
    NSColor(cgColor: Night.panel)!.setFill()
    NSRect(x: 0, y: 0, width: bounds.width, height: 44).fill()
    NSColor(cgColor: Night.hairline)!.setFill()
    NSRect(x: 0, y: 43, width: bounds.width, height: 1).fill()
  }
  func refresh() {
    guard let w = workspace else { return }
    refreshDocumentTitle()
    tool.selectItem(
      at: [TimelineTool.select, .blade, .trim, .position].firstIndex(of: w.tool) ?? 0)
    snap.state = w.snapping ? .on : .off
    skim.state = w.skimming ? .on : .off
    updateRailTint()
    tool.toolTip = [RailTips.select, RailTips.blade, RailTips.trim, RailTips.position][max(0, min(3, tool.indexOfSelectedItem))]
    audioSkim.state = w.audioSkimming ? .on : .off
    audioSkim.contentTintColor = NSColor(cgColor: w.audioSkimming ? Night.gold : Night.textControl)!
    (appearancePopover?.contentViewController as? AppearanceView)?.refresh()
    crumbs.refresh()
    browser.refresh()
    timeline.refresh()
    ruler.needsDisplay = true
    inspector.refresh()
    inspector.refreshLUTSection()
    // WO-05 lane 2 (hook M5): the viewer's motion overlay follows the selection, the playhead and edits.
    viewer.transformOverlay.refresh()
    if videoAnimationShown { animationEditor.refresh() }
    if openLowerPane == .effects { lowerRightPane.effects.refresh() }
  }
  /// LP-07b: every rail / tool icon first hands the keyboard to the timeline; a field that refuses to let go stops the action.
  private func handOff() -> Bool { workspace?.handOffFocusToTimeline() ?? true }
  @objc func appearanceChanged() {
    guard let w = workspace, handOff() else { return }
    let popover = NSPopover()
    popover.behavior = .transient
    popover.contentViewController = AppearanceView(w)
    appearancePopover = popover
    popover.show(relativeTo: appearanceButton.bounds, of: appearanceButton, preferredEdge: .maxY)
  }
  @objc func toolChanged() {
    guard handOff() else { refresh(); return }
    workspace?.tool = [.select, .blade, .trim, .position][tool.indexOfSelectedItem]
  }
  @objc func snapChanged() { guard handOff() else { refresh(); return }; workspace?.command(.snap) }
  @objc func skimChanged() { guard handOff() else { refresh(); return }; workspace?.command(.skim) }
  @objc func fitChanged() { guard handOff() else { return }; workspace?.command(.fit) }
  @objc func effectsToggled() { workspace?.toggleLowerPane(.effects); updateRailTint() }
  @objc func transitionsToggled() { workspace?.toggleLowerPane(.transitions); updateRailTint() }
  @objc func claudeToggled() { workspace?.toggleLowerPane(.claude); updateRailTint() }
  @objc func shareChanged() { workspace?.command(.export) }
  @objc func importChanged() { workspace?.command(.importMedia) }
  @objc func audioSkimChanged() { workspace?.toggleAudioSkimming() }
  @objc func projectChanged() { workspace?.command(.newProject) }
  @objc func timelineChanged() { workspace?.showTimeline() }

}
@MainActor final class NewProjectPanel: NSWindowController, NSTextFieldDelegate {
  let errorLabel = NSTextField(labelWithString: ""), accept = NSButton()
  var cancel: (() -> Void)?
  let name = NSTextField(string: "Untitled"), preset = NSPopUpButton(), fps = NSPopUpButton(),
    width = NSTextField(string: "1920"), height = NSTextField(string: "1080")
  var create: ((String, Settings?) -> Void)?
  private let rates = [
    FrameRate(24000, 1001), FrameRate(24), FrameRate(25), FrameRate.ntsc, FrameRate(30),
    FrameRate(60),
  ]
  init(parent: NSWindow) {
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 430, height: 270), styleMask: [.titled],
      backing: .buffered, defer: false)
    super.init(window: panel)
    panel.title = "New Project"
    let view = NSView(frame: panel.contentView!.bounds)
    panel.contentView = view
    for (text, y) in [
      ("Name", 220.0), ("Format", 176.0), ("Frame rate", 132.0), ("Custom size", 89.0),
    ] {
      let label = NSTextField(labelWithString: text)
      label.frame = NSRect(x: 20, y: y, width: 90, height: 20)
      view.addSubview(label)
    }
    name.frame = NSRect(x: 118, y: 217, width: 290, height: 25)
    preset.frame = NSRect(x: 118, y: 174, width: 290, height: 25)
    fps.frame = NSRect(x: 118, y: 130, width: 290, height: 25)
    width.frame = NSRect(x: 118, y: 87, width: 126, height: 24)
    height.frame = NSRect(x: 268, y: 87, width: 140, height: 24)
    preset.addItems(withTitles: [
      "Automatic · Match first video", "Wide · 1920 × 1080", "Wide · 3840 × 2160",
      "Camera native · 5952 × 3136",
      "Vertical · 1080 × 1920", "Square · 1080 × 1080", "Custom",
    ])
    preset.target = self
    preset.action = #selector(presetChanged)
    fps.addItems(withTitles: ["23.976", "24", "25", "29.97", "30", "60"])
    fps.selectItem(at: 3)
    for field in [name, preset, fps, width, height] { view.addSubview(field) }
    let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelled))
    cancel.frame = NSRect(x: 206, y: 22, width: 90, height: 30)
    cancel.keyEquivalent = "\u{1b}"
    accept.title = "Create"
    accept.target = self
    accept.action = #selector(accepted)
    accept.frame = NSRect(x: 310, y: 22, width: 100, height: 30)
    accept.keyEquivalent = "\r"
    view.addSubview(cancel)
    view.addSubview(accept)
    name.delegate = self
    errorLabel.frame = NSRect(x: 20, y: 60, width: 390, height: 20)
    errorLabel.font = .systemFont(ofSize: 11)
    errorLabel.textColor = .systemRed
    view.addSubview(errorLabel)
    validateName()
    presetChanged()
    panel.initialFirstResponder = name
    parent.beginSheet(panel)
  }
  required init?(coder: NSCoder) { fatalError("Programmatic new project") }
  @objc func presetChanged() {
    let sizes = [(1920, 1080), (3840, 2160), (5952, 3136), (1080, 1920), (1080, 1080)]
    let n = preset.indexOfSelectedItem
    if n > 0 && n <= 5 {
      width.integerValue = sizes[n - 1].0
      height.integerValue = sizes[n - 1].1
    }
    width.isEnabled = n == 6
    height.isEnabled = n == 6
    fps.isEnabled = n != 0
  }
  func controlTextDidChange(_ obj: Notification) { validateName() }
  private func validateName() {
    do {
      _ = try LibraryProjects.name(name.stringValue)
      errorLabel.stringValue = ""
      accept.isEnabled = true
    } catch {
      errorLabel.stringValue = String(describing: error)
      accept.isEnabled = false
    }
  }
  @objc func cancelled() {
    cancel?()
    window?.sheetParent?.endSheet(window!)
    window?.orderOut(nil)
  }
  @objc func accepted() {
    guard width.integerValue > 0, height.integerValue > 0,
      !name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
      Feedback.beep(reason:"project name or dimensions are missing")
      return
    }
    let settings = Settings(
      width: width.integerValue, height: height.integerValue,
      frameRate: rates[fps.indexOfSelectedItem])
    let value: String
    do { value = try LibraryProjects.name(name.stringValue) } catch {
      validateName()
      return
    }
    if let destination = try? LibraryProjects.destination(value),
      FileManager.default.fileExists(atPath: destination.path)
    {
      let suggestion = LibraryProjects.collisionName(value)
      let alert = NSAlert()
      alert.messageText = "That project already exists"
      alert.addButton(withTitle: "Use '\(suggestion)'")
      alert.addButton(withTitle: "Rename")
      if alert.runModal() == .alertFirstButtonReturn {
        name.stringValue = suggestion
      } else {
        return
      }
    }
    window?.sheetParent?.endSheet(window!)
    window?.orderOut(nil)
    create?(
      name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
      preset.indexOfSelectedItem == 0 ? nil : settings)
  }
}

/// Interface vector only; the shared path preserves the DoBetter plus proportions.
@MainActor private final class NightBrandPlus: NSView {
  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func draw(_ dirtyRect: NSRect) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    context.setFillColor(Night.gold); context.addPath(Night.plusPath(in: bounds)); context.fillPath()
  }
}
