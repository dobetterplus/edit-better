import AppKit
import EditBetterCore

@MainActor final class BrowserView: NSView, NSDraggingSource {
  override var isFlipped: Bool { true }
  weak var workspace: Workspace?
  /// Captures the menu command in the app proof without presenting an open panel.
  var proofCommandSink: ((EditorCommand) -> Void)?
  private let painter = TimelinePainter()
  private var pressed: UUID?, pressPoint: CGPoint?
  /// WO-06 Night B (TB-01): the left browser is Media · Titles. Transitions live in the lower-right pane.
  enum Mode: Int { case media = 0, titles = 1 }
  private(set) var mode: Mode = .media
  private var pressedTitle: Int?, selectedTitle: Int?
  private var pressedSavedTitle: String?, selectedSavedTitle: String?, titleDocument: UInt64?
  private let titlesCatalogue = TitlesBrowserCatalogue()
  private var savedTiles: [String: SavedTitleTile] = [:]
  private var thumbnailRequest: Task<Void, Never>?
  // Below the three frozen built-in rows in All Titles; My Titles alone uses the full document view.
  let titlesGroup = NSPopUpButton(frame: .zero, pullsDown: false)
  private var builtInsVisible: Bool { titlesGroup.indexOfSelectedItem < 2 }
  private var savedTitlesVisible: Bool { titlesGroup.indexOfSelectedItem != 1 }
  private var groupY: CGFloat { builtInsVisible ? CGFloat(Self.titleTemplates.count) * 74 : 0 }
  static let titleTemplates: [(String, TitleTemplate)] = [("Basic Title", .basic), ("Lower Third", .lowerThird), ("Title Card", .card)]
  /// The two-segment switch. EditorRoot hangs it on the scroll view, above the list, so it stays put while the list scrolls.
  let switcher = NSSegmentedControl(labels: ["Media", "Titles"], trackingMode: .selectOne, target: nil, action: nil)
  static let switcherHeight: CGFloat = 28
  override init(frame: NSRect) {
    super.init(frame: frame)
    registerForDraggedTypes([.fileURL])
    let tabs = NightBrowserTabsCell()
    tabs.segmentCount = 2; tabs.trackingMode = .selectOne
    tabs.setLabel("Media", forSegment: 0); tabs.setLabel("Titles", forSegment: 1)
    switcher.cell = tabs
    switcher.target = self; switcher.action = #selector(modeChanged(_:))
    switcher.selectedSegment = 0; switcher.controlSize = .small; switcher.segmentStyle = .texturedSquare
    switcher.segmentDistribution = .fillEqually
    switcher.font = Night.labelFont(size: 12) as NSFont
    switcher.toolTip = "Media · Titles"
    titlesGroup.addItems(withTitles: ["All Titles", "Built-in Titles", "My Titles", "Backgrounds"])
    titlesGroup.identifier = NSUserInterfaceItemIdentifier("titles-group")
    titlesGroup.controlSize = .small; titlesGroup.target = self; titlesGroup.action = #selector(groupChanged(_:))
    titlesGroup.toolTip = "Show all titles, built-in titles, My Titles, or backgrounds"
    titlesGroup.isHidden = true; addSubview(titlesGroup)
    titlesCatalogue.changed = { [weak self] in self?.updateTitleTiles() }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic browser") }
  override var acceptsFirstResponder: Bool { true }
  override func menu(for event: NSEvent) -> NSMenu? {
    guard mode == .media else { return super.menu(for: event) }
    let menu = NSMenu()
    // Right-click acts on the row under the pointer, so pick it first (Finder's rule).
    let row = Int(convert(event.locationInWindow, from: nil).y / 74)
    if let w = workspace, w.project.assets.indices.contains(row) {
      window?.makeFirstResponder(self)
      w.browserSelection = w.project.assets[row].id; w.refreshSelection()
      let remove = menu.addItem(withTitle: "Remove from Project", action: #selector(removeFromProject(_:)), keyEquivalent: "")
      remove.target = self
      menu.addItem(.separator())
    }
    let item = menu.addItem(withTitle: "Import Media…", action: #selector(importMedia(_:)), keyEquivalent: "")
    item.target = self
    return menu
  }
  @objc private func removeFromProject(_ sender: NSMenuItem) {
    guard let w = workspace, let id = w.browserSelection else { return }
    w.removeMedia(id)
  }
  @objc private func importMedia(_ sender: NSMenuItem) {
    if let proofCommandSink { proofCommandSink(.importMedia) }
    else { workspace?.command(.importMedia) }
  }
  @objc private func modeChanged(_ sender: NSSegmentedControl) { setMode(Mode(rawValue: sender.selectedSegment) ?? .media) }
  func setMode(_ new: Mode) {
    guard new != mode else { return }
    mode = new; switcher.selectedSegment = new.rawValue
    pressed = nil; pressPoint = nil; pressedTitle = nil; pressedSavedTitle = nil
    thumbnailRequest?.cancel(); thumbnailRequest = nil
    if new == .media {
      titlesCatalogue.cancel(); savedTiles.values.forEach { $0.removeFromSuperview() }; savedTiles.removeAll()
    }
    refresh()
    if new == .titles { reloadTitles(force: true) }
    enclosingScrollView?.contentView.scroll(to: NSPoint(x: 0, y: -(enclosingScrollView?.contentInsets.top ?? 0)))
    enclosingScrollView?.reflectScrolledClipView(enclosingScrollView!.contentView)
  }
  func refresh() {
    if titleDocument != workspace?.documentGeneration {
      titleDocument = workspace?.documentGeneration
      pressedTitle = nil; selectedTitle = nil; pressedSavedTitle = nil; selectedSavedTitle = nil; pressPoint = nil
      titlesCatalogue.cancel(); savedTiles.values.forEach { $0.removeFromSuperview() }; savedTiles.removeAll()
    }
    titlesGroup.isHidden = mode != .titles
    if mode == .titles {
      updateTitleTiles()
      reloadTitles()
    } else {
      let count = workspace?.project.assets.count ?? 0
      setFrameSize(CGSize(width: superview?.bounds.width ?? 280, height: max(superview?.bounds.height ?? 200, CGFloat(count) * 74 + 8)))
    }
    needsDisplay = true
  }
  private func reloadTitles(force: Bool = false) {
    guard mode == .titles, let w = workspace, let library = w.s3Library else { return }
    titlesCatalogue.reload(project: w.project, library: library, document: w.documentGeneration, force: force)
  }
  @objc private func groupChanged(_ sender: NSPopUpButton) {
    pressedTitle = nil; pressedSavedTitle = nil; pressPoint = nil
    updateTitleTiles()
    enclosingScrollView?.contentView.scroll(to: CGPoint(x: 0, y: -(enclosingScrollView?.contentInsets.top ?? 0)))
    if let scroll = enclosingScrollView { scroll.reflectScrolledClipView(scroll.contentView) }
    requestTitlePictures()
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
    if let clip = enclosingScrollView?.contentView {
      clip.postsBoundsChangedNotifications = true
      NotificationCenter.default.addObserver(self, selector: #selector(titlesScrolled(_:)), name: NSView.boundsDidChangeNotification, object: clip)
    }
  }
  @objc private func titlesScrolled(_ notification: Notification) { requestTitlePictures() }
  private func updateTitleTiles() {
    guard mode == .titles else { return }
    let width = superview?.bounds.width ?? 280
    let columns = max(1, min(3, Int(width / 90))), tileWidth = (width - 12) / CGFloat(columns)
    let backgroundNames = Set(MotionGraphics.backgrounds.map(\.name))
    var entries = titlesCatalogue.entries.filter { $0.name != MotionGraphics.setA5Name && (titlesGroup.titleOfSelectedItem != "Backgrounds" || backgroundNames.contains($0.name)) }
    // A finished background movie kept outside the app: its tile shows only where that movie is.
    if FileManager.default.fileExists(atPath: MotionGraphics.setA5Movie.path) { entries.append(TitlesBrowserCatalogue.Entry(name: MotionGraphics.setA5Name, plan: nil, problem: nil)) }
    let names = Set(entries.map(\.name))
    for name in Array(savedTiles.keys) where !names.contains(name) { savedTiles.removeValue(forKey: name)?.removeFromSuperview() }
    for (index, entry) in entries.enumerated() {
      let tile: SavedTitleTile
      if let existing = savedTiles[entry.name] { tile = existing }
      else {
        tile = SavedTitleTile(name: entry.name); savedTiles[entry.name] = tile
        tile.retry.target = self; tile.retry.action = #selector(retryTitle(_:)); tile.retry.identifier = NSUserInterfaceItemIdentifier(entry.name)
        addSubview(tile)
      }
      tile.isHidden = !savedTitlesVisible
      tile.frame = CGRect(x: 6 + CGFloat(index % columns) * tileWidth, y: groupY + 36 + CGFloat(index / columns) * 94, width: tileWidth, height: 92)
      tile.selected = selectedSavedTitle == entry.name
      if entry.name == MotionGraphics.setA5Name,
        let image = NSImage(contentsOf: MotionGraphicActions.resources.appendingPathComponent("PanelKit/MotionAssets/backgrounds/reading-reddit-set-a5.png")) {
        tile.update(.ready(image))
      } else { tile.update(titlesCatalogue.picture(entry)) }
      tile.needsLayout = true
    }
    titlesGroup.frame = CGRect(x: max(9, width - 145), y: groupY + 4, width: min(136, width - 18), height: 24)
    let rows = savedTitlesVisible ? (entries.count + columns - 1) / columns : 0
    setFrameSize(CGSize(width: width, height: max(superview?.bounds.height ?? 200, groupY + 36 + CGFloat(rows) * 94 + 8)))
    needsDisplay = true
    requestTitlePictures()
  }
  private func requestTitlePictures() {
    guard mode == .titles else { return }
    thumbnailRequest?.cancel()
    thumbnailRequest = Task { @MainActor [weak self] in
      await Task.yield()
      guard !Task.isCancelled, let self, self.mode == .titles else { return }
      self.thumbnailRequest = nil
      let visible = self.titlesCatalogue.entries.filter { entry in
        entry.name != MotionGraphics.setA5Name && self.savedTiles[entry.name].map { !$0.isHidden && $0.frame.intersects(self.visibleRect.insetBy(dx: 0, dy: -94)) } ?? false
      }
      self.titlesCatalogue.request(visible)
    }
  }
  @objc private func retryTitle(_ sender: NSButton) {
    guard let name = sender.identifier?.rawValue, let w = workspace, let library = w.s3Library else { return }
    titlesCatalogue.retry(name, project: w.project, library: library, document: w.documentGeneration)
    w.s3Status("Retrying the preview for " + name + "…")
  }
  private var loggedContext = false
  override func draw(_ dirtyRect: NSRect) {
    guard let context = NSGraphicsContext.current?.cgContext, let w = workspace else { return }
    if !loggedContext {
      print("LIVE CTM browser \(context.ctm) textMatrix=\(context.textMatrix)")
      loggedContext = true
    }
    context.setFillColor(Night.panel)
    context.fill(dirtyRect)
    if mode == .titles { drawTitles(context, dirtyRect); return }
    if w.project.assets.isEmpty {
      painter.text(
        "Import media with ⌘I", in: CGRect(x: 20, y: 30, width: bounds.width - 40, height: 25),
        context: context, flipped: isFlipped)
      painter.text(
        "or drop files here", in: CGRect(x: 20, y: 53, width: bounds.width - 40, height: 25),
        context: context, flipped: isFlipped)
    }
    for (index, asset) in w.project.assets.enumerated() {
      let row = CGRect(x: 0, y: CGFloat(index) * 74, width: bounds.width, height: 73)
      if !row.intersects(dirtyRect) { continue }
      if w.browserSelection == asset.id {
        context.setFillColor(Night.raised)
        context.fill(row)
        context.setFillColor(Night.gold)
        context.fill(CGRect(x:row.minX,y:row.minY,width:1.5,height:row.height))
      }
      let thumb = CGRect(x: 9, y: row.minY + 8, width: 88, height: 52)
      context.setFillColor(NSColor.black.cgColor)
      context.fill(thumb)
      if let image = w.previews[asset.id]?.thumbnails.first {
        context.saveGState()
        context.translateBy(x: thumb.minX, y: thumb.maxY)
        context.scaleBy(x: 1, y: -1)
        let scale = min(thumb.width / CGFloat(image.width), thumb.height / CGFloat(image.height))
        let size = CGSize(
          width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        context.draw(
          image,
          in: CGRect(
            x: (thumb.width - size.width) / 2,
            y: (thumb.height - size.height) / 2, width: size.width, height: size.height))
        context.restoreGState()
      }
      painter.text(
        URL(fileURLWithPath: asset.path).lastPathComponent,
        in: CGRect(x: 103, y: row.minY + 8, width: bounds.width - 107, height: 20),
        context: context, flipped: isFlipped
      )
      painter.text(
        w.timecode(
          (try? BrowserMetadata.duration(asset, rate: w.project.settings.frameRate))
            ?? asset.duration),
        in: CGRect(x: 103, y: row.minY + 29, width: bounds.width - 107, height: 19),
        context: context, flipped: isFlipped)
      context.setFillColor(
        asset.status == .online ? TimelinePainter.roleColor(asset.role) : NSColor.systemRed.cgColor)
      context.fill(CGRect(x: 109, y: row.minY + 53, width: 5, height: 5))
      if let progress = w.proxyProgress[asset.id] {
        context.setFillColor(NSColor.lightGray.cgColor)
        context.fill(
          CGRect(
            x: 103, y: row.minY + 28, width: max(0, bounds.width - 112) * CGFloat(progress),
            height: 2))
      }
      painter.text(
        asset.status == .online ? asset.role.rawValue.capitalized : "Media offline",
        in: CGRect(x: 116, y: row.minY + 45, width: bounds.width - 120, height: 20),
        context: context, flipped: isFlipped)
    }
  }
  private func drawTitles(_ context: CGContext, _ dirtyRect: NSRect) {
    painter.text(titlesGroup.titleOfSelectedItem == "Backgrounds" ? "Backgrounds" : "My Titles", in: CGRect(x: 9, y: groupY + 6, width: max(0, bounds.width - 160), height: 20), context: context, flipped: isFlipped)
    guard builtInsVisible else { return }
    for (index, entry) in Self.titleTemplates.enumerated() {
      let row = CGRect(x: 0, y: CGFloat(index) * 74, width: bounds.width, height: 73)
      if !row.intersects(dirtyRect) { continue }
      if selectedTitle == index {
        context.setFillColor(Night.raised);context.fill(row)
        context.setFillColor(Night.gold);context.fill(CGRect(x:row.minX,y:row.minY,width:1.5,height:row.height))
      }
      Self.drawTitleIcon(entry.1, in: CGRect(x: 9, y: row.minY + 8, width: 88, height: 52))
      painter.text(entry.0, in: CGRect(x: 103, y: row.minY + 8, width: bounds.width - 107, height: 20), context: context, flipped: isFlipped)
      painter.text(entry.1 == .lowerThird ? "Name and role" : entry.1 == .card ? "Full-screen card" : "One line of text",
        in: CGRect(x: 103, y: row.minY + 29, width: bounds.width - 107, height: 19), context: context, flipped: isFlipped)
    }
  }
  /// Static drawn icons (the "but": not a live preview). DoBetter navy and gold.
  static func drawTitleIcon(_ template: TitleTemplate, in rect: CGRect) {
    let navy = NSColor(calibratedRed: 8 / 255, green: 72 / 255, blue: 143 / 255, alpha: 1), gold = NSColor(calibratedRed: 252 / 255, green: 188 / 255, blue: 4 / 255, alpha: 1)
    NSColor(calibratedWhite: 0.16, alpha: 1).setFill(); rect.fill()
    switch template {
    case .basic:
      let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 16), .foregroundColor: NSColor.white]
      ("Title" as NSString).draw(in: CGRect(x: rect.minX + 6, y: rect.minY + 6, width: rect.width - 12, height: 22), withAttributes: attrs)
    case .lowerThird:
      navy.setFill(); CGRect(x: rect.minX + 6, y: rect.maxY - 22, width: rect.width * 0.62, height: 16).fill()
      gold.setFill(); CGRect(x: rect.minX + 6, y: rect.maxY - 22, width: 3, height: 16).fill()
      NSColor.white.setFill(); CGRect(x: rect.minX + 14, y: rect.maxY - 19, width: rect.width * 0.38, height: 3).fill()
      NSColor.white.withAlphaComponent(0.6).setFill(); CGRect(x: rect.minX + 14, y: rect.maxY - 13, width: rect.width * 0.24, height: 2).fill()
    case .card:
      navy.setFill(); rect.insetBy(dx: 5, dy: 5).fill()
      NSColor.white.setFill(); CGRect(x: rect.midX - 22, y: rect.midY - 4, width: 44, height: 4).fill()
      gold.setFill(); CGRect(x: rect.midX - 14, y: rect.midY + 6, width: 28, height: 2).fill()
    }
    NSColor(calibratedWhite: 0.3, alpha: 1).setStroke(); NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
  }
  private func titleDrag(_ payload: KitPasteboardPayload, _ event: NSEvent, start: CGPoint, template: TitleTemplate) {
    guard let data = try? JSONEncoder().encode(payload) else { return }
    let image = NSImage(size: NSSize(width: 88, height: 52), flipped: true) { rect in Self.drawTitleIcon(template, in: rect); return true }
    beginTitleDrag(data, event, start: start, image: image)
  }
  private func savedTitleDrag(_ name: String, _ event: NSEvent, start: CGPoint) {
    let image = savedTiles[name]?.picture.image ?? NSImage(size: NSSize(width: 88, height: 52))
    if name == MotionGraphics.setA5Name {
      let item = NSPasteboardItem()
      item.setString(MotionGraphics.setA5Movie.absoluteString, forType: .fileURL)
      beginTitleDrag(item, event, start: start, image: image)
    } else {
      guard let data = try? JSONEncoder().encode(SavedTitlePasteboardPayload(name: name)) else { return }
      beginTitleDrag(data, event, start: start, image: image)
    }
  }
  private func beginTitleDrag(_ data: Data, _ event: NSEvent, start: CGPoint, image: NSImage) {
    let item = NSPasteboardItem()
    item.setData(data, forType: NSPasteboard.PasteboardType(KitPasteboardPayload.pasteboardType))
    beginTitleDrag(item, event, start: start, image: image)
  }
  private func beginTitleDrag(_ item: NSPasteboardItem, _ event: NSEvent, start: CGPoint, image: NSImage) {
    if let sink = Self.proofTitleDragSink { sink(item); return }
    let dragging = NSDraggingItem(pasteboardWriter: item)
    dragging.setDraggingFrame(CGRect(x: start.x - 44, y: start.y - 26, width: 88, height: 52), contents: image)
    beginDraggingSession(with: [dragging], event: event, source: self)
  }
  /// Proof only (TWK-TITLE-DROP-CLIP): set, a title drag hands its pasteboard item here instead of starting a system drag session,
  /// which a hidden check window can't run.
  static var proofTitleDragSink: ((NSPasteboardItem) -> Void)?
  /// Proof access: the pasteboard payload a drag of this title would carry.
  static func payload(for template: TitleTemplate) -> KitPasteboardPayload { KitPasteboardPayload(kind: "title", template: template) }
  func proofSelectTitle(_ index: Int) { selectedTitle = index }
  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    let p = convert(event.locationInWindow, from: nil)
    let index = Int(p.y / 74)
    if mode == .titles {
      guard let w = workspace else { return }
      titleDocument = w.documentGeneration
      if let tile = savedTiles.values.first(where: { !$0.isHidden && $0.frame.contains(p) }) {
        selectedTitle = nil; pressedTitle = nil; selectedSavedTitle = tile.name; pressedSavedTitle = tile.name; pressPoint = p
        savedTiles.values.forEach { $0.selected = $0.name == tile.name }; needsDisplay = true
        if event.clickCount == 2 {
          pressedSavedTitle = nil; pressPoint = nil
          if tile.name == MotionGraphics.setA5Name { w.importFiles([MotionGraphics.setA5Movie], drop: (w.playhead, 1)) }
          else { MotionGraphicSection.place(name: tile.name, at: w.playhead, workspace: w) }
        }
        return
      }
      selectedSavedTitle = nil; pressedSavedTitle = nil; savedTiles.values.forEach { $0.selected = false }
      guard builtInsVisible, Self.titleTemplates.indices.contains(index), p.y >= 0 else { selectedTitle = nil; pressedTitle = nil; pressPoint = nil; needsDisplay = true; return }
      selectedTitle = index; pressedTitle = index; pressPoint = p; needsDisplay = true
      if event.clickCount == 2 { w.kitConnectTitle(Self.titleTemplates[index].1) }
      return
    }
    guard let w = workspace, w.project.assets.indices.contains(index) else { return }
    let asset = w.project.assets[index]
    pressed = asset.id
    pressPoint = p
    w.browserSelection = asset.id
    w.refreshSelection()
    needsDisplay = true
    if event.clickCount == 2 { w.openSource(asset.id) }
  }
  override func mouseDragged(with event: NSEvent) {
    if mode == .titles {
      guard titleDocument == workspace?.documentGeneration, let start = pressPoint else { pressedTitle = nil; pressedSavedTitle = nil; pressPoint = nil; return }
      let point = convert(event.locationInWindow, from: nil)
      guard abs(point.x - start.x) + abs(point.y - start.y) > 5 else { return }
      let saved = pressedSavedTitle, index = pressedTitle
      pressedTitle = nil; pressedSavedTitle = nil; pressPoint = nil
      if let saved { savedTitleDrag(saved, event, start: start) }
      else if let index, Self.titleTemplates.indices.contains(index) {
        titleDrag(Self.payload(for: Self.titleTemplates[index].1), event, start: start, template: Self.titleTemplates[index].1)
      }
      return
    }
    guard let id = pressed, let asset = workspace?.project.assets.first(where: { $0.id == id }),
      let start = pressPoint
    else { return }
    let point = convert(event.locationInWindow, from: nil)
    guard abs(point.x - start.x) + abs(point.y - start.y) > 5 else { return }
    let item = NSPasteboardItem()
    item.setString(id.uuidString, forType: NSPasteboard.PasteboardType("EditBetter.asset"))
    item.setString(URL(fileURLWithPath: asset.path).absoluteString, forType: .fileURL)
    let dragging = NSDraggingItem(pasteboardWriter: item)
    let image =
      workspace?.previews[id]?.thumbnails.first.map {
        NSImage(cgImage: $0, size: NSSize(width: 88, height: 52))
      } ?? NSImage(size: NSSize(width: 88, height: 52))
    dragging.setDraggingFrame(
      CGRect(x: start.x - 44, y: start.y - 26, width: 88, height: 52), contents: image)
    beginDraggingSession(with: [dragging], event: event, source: self)
    pressPoint = nil
  }
  override func mouseUp(with event: NSEvent) {
    pressedTitle = nil; pressedSavedTitle = nil; pressPoint = nil
  }
  func draggingSession(
    _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
  ) -> NSDragOperation { .copy }
  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    let urls =
      sender.draggingPasteboard.readObjects(
        forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    guard !urls.isEmpty else { return false }
    workspace?.importFiles(urls)
    return true
  }
}

/// Custom ink on the existing segmented control; AppKit still owns tracking, keys and accessibility.
@MainActor private final class NightBrowserTabsCell: NSSegmentedCell {
  override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
    NSColor(cgColor: Night.panel)!.setFill(); cellFrame.fill()
    // Match the control's native fillEqually distribution; AppKit keeps every event/selection path.
    guard segmentCount > 0 else { return }
    let width = cellFrame.width / CGFloat(segmentCount)
    for segment in 0..<segmentCount {
      drawSegment(segment, inFrame: NSRect(x: cellFrame.minX + CGFloat(segment) * width, y: cellFrame.minY, width: width, height: cellFrame.height), with: controlView)
    }
  }
  override func drawSegment(_ segment: Int, inFrame frame: NSRect, with controlView: NSView) {
    let text = (label(forSegment: segment) ?? "") as NSString
    let attrs: [NSAttributedString.Key: Any] = [
      .font: font ?? Night.labelFont(size: 12) as NSFont,
      .foregroundColor: NSColor(cgColor: isSelected(forSegment: segment) ? Night.white : Night.textSecondary)!,
    ]
    let size = text.size(withAttributes: attrs)
    let x = frame.midX - size.width / 2
    text.draw(at: NSPoint(x: x, y: frame.midY - size.height / 2), withAttributes: attrs)
    if isSelected(forSegment: segment) {
      NSColor(cgColor: Night.gold)!.setFill()
      NSRect(x: x, y: controlView.isFlipped ? frame.maxY - 2 : frame.minY, width: size.width, height: 2).fill()
    }
  }
}
