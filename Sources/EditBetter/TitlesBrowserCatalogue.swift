import AppKit
import EditBetterCore

/// Browser-only payload, deliberately decoded before KitPasteboardPayload. Legacy bytes stay unchanged.
struct SavedTitlePasteboardPayload: Codable {
  let savedTitle: String
  let version: Int
  init(name: String) { savedTitle = name; version = 1 }
  @MainActor static func read(_ pasteboard: NSPasteboard) -> SavedTitlePasteboardPayload? {
    pasteboard.data(forType: NSPasteboard.PasteboardType(KitPasteboardPayload.pasteboardType)).flatMap(decode)
  }
  static func decode(_ data: Data) -> SavedTitlePasteboardPayload? {
    guard let payload = try? JSONDecoder().decode(Self.self, from: data), payload.version == 1,
      !payload.savedTitle.isEmpty, payload.savedTitle.count <= 80,
      !payload.savedTitle.contains("/"), !payload.savedTitle.contains("\\"), !payload.savedTitle.hasPrefix(".") else { return nil }
    return payload
  }
}

/// Inventory and thumbnail work are asynchronous, owned by the browser and discarded on document/mode changes.
/// RenderPlan.key already includes composition/dependency bytes, saved defaults, caption defaults, canvas and rate.
@MainActor final class TitlesBrowserCatalogue {
  struct Entry: Sendable, Equatable {
    let name: String
    let plan: MotionGraphics.RenderPlan?
    let problem: String?
    var identity: String { plan.map { $0.key + ":middle:320" } ?? "invalid:" + name + ":" + (problem ?? "") }
  }
  enum Picture {
    case loading, ready(NSImage), failed(String)
  }
  private(set) var entries: [Entry] = []
  private var cache: [String: Picture] = [:], ages: [String] = []
  private var wanted: [Entry] = []
  private var retries: Set<String> = []
  private var scan: Task<Void, Never>?, worker: Task<Void, Never>?
  private var rescanAfter: (Project, URL, UInt64)?
  private var generation: UInt64 = 0
  private var document: UInt64?, library: URL?, lastScan = -Double.infinity
  var changed: (() -> Void)?
  static let cacheLimit = 32, queueLimit = 24

  func reload(project: Project, library: URL, document: UInt64, force: Bool = false) {
    if self.document != document || self.library != library {
      cancel(); self.document = document; self.library = library
    }
    guard scan == nil else {
      rescanAfter = (project, library, document)
      return
    }
    let now = ProcessInfo.processInfo.systemUptime
    // Coalesce frequent refreshes without dropping the last one after a title is saved.
    let delay = force ? 0 : max(0, 0.5 - (now - lastScan))
    lastScan = now + delay
    let epoch = generation
    scan = Task { @MainActor [weak self] in
      do { if delay > 0 { try await Task.sleep(for: .seconds(delay)) } }
      catch { return }
      await Task.yield()
      guard !Task.isCancelled else { return }
      // Kit titles a new build adds (Day Label, Confetti…) reach My Titles before the browser lists them. Main actor on
      // purpose: ensureSeeded owns the once-per-launch set the panel's title commands share, and keeps hand-edited copies.
      // EB_TITLES_SEED_FAULT is the GFX2A-SEED fail-first only.
      if ProcessInfo.processInfo.environment["EB_TITLES_SEED_FAULT"] == nil { MotionGraphicActions.ensureSeeded(library: library) }
      let reader = Task.detached(priority: .utility) {
        let titles = MotionGraphics.myTitles(library: library)
        var entries: [Entry] = []
        for title in titles {
          guard !Task.isCancelled else { break }
          do { entries.append(Entry(name: title.name, plan: try MotionGraphics.plan(source: title.folder, project: project), problem: nil)) }
          catch { entries.append(Entry(name: title.name, plan: nil, problem: String(describing: error))) }
        }
        // myTitles deliberately omits unreadable HTML. Keep those folders visible as local errors, too.
        let root = MotionGraphics.myTitlesFolder(library: library)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        let known = Set(titles.map(\.name))
        for name in names.sorted() where !name.hasPrefix(".") && !known.contains(name) && FileManager.default.fileExists(atPath: root.appendingPathComponent(name).appendingPathComponent("index.html").path) {
          entries.append(Entry(name: name, plan: nil, problem: "The title's index.html couldn't be read. Repair the title and retry its preview."))
        }
        return entries
      }
      let result = await withTaskCancellationHandler { await reader.value } onCancel: { reader.cancel() }
      guard !Task.isCancelled, let self, epoch == self.generation else { return }
      self.scan = nil
      var notify = result != self.entries
      if notify {
        self.entries = result
        let live = Set(result.map(\.identity))
        self.cache = self.cache.filter { live.contains($0.key) }
        self.ages.removeAll { !live.contains($0) }
        self.wanted.removeAll { !live.contains($0.identity) }
      }
      // A retry waits for the fresh scan, including a forced follow-up if an older scan was already running.
      if self.rescanAfter == nil && !self.retries.isEmpty {
        for entry in self.entries where self.retries.contains(entry.name) {
          self.cache.removeValue(forKey: entry.identity); self.ages.removeAll { $0 == entry.identity }
        }
        self.retries.removeAll(); notify = true
      }
      if notify { self.changed?() }
      if let next = self.rescanAfter {
        self.rescanAfter = nil
        self.reload(project: next.0, library: next.1, document: next.2)
      }
    }
  }
  func picture(_ entry: Entry) -> Picture {
    if retries.contains(entry.name) { return .loading }
    if let problem = entry.problem { return .failed(problem) }
    return cache[entry.identity] ?? .loading
  }
  func request(_ visible: [Entry]) {
    wanted = Array(visible.filter { !retries.contains($0.name) && cache[$0.identity] == nil && $0.plan != nil }.prefix(Self.queueLimit))
    pump()
  }
  func retry(_ name: String, project: Project, library: URL, document: UInt64) {
    retries.insert(name)
    reload(project: project, library: library, document: document, force: true)
    changed?()
  }
  private func pump() {
    guard worker == nil, let entry = wanted.first else { return }
    wanted.removeFirst()
    guard let plan = entry.plan, cache[entry.identity] == nil else { pump(); return }
    let epoch = generation
    cache[entry.identity] = .loading
    worker = Task { @MainActor [weak self] in
      await Task.yield()
      guard let self else { return }
      defer { self.worker = nil; self.pump() }
      do {
        try Task.checkCancellation()
        // H1: supplied by the GFX-1 owner. No install, movie render, job or timeline preview mutation.
        let began = ProcessInfo.processInfo.systemUptime
        let captured = try await self.captureThumbnail(plan: plan)
        let preparation = Task.detached(priority: .utility) { try Self.preparePicture(captured, purpose: plan.purpose) }
        let image = try await withTaskCancellationHandler { try await preparation.value } onCancel: { preparation.cancel() }
        try Task.checkCancellation()
        guard epoch == self.generation, self.entries.contains(where: { $0.identity == entry.identity }) else { return }
        self.cache[entry.identity] = .ready(NSImage(cgImage: image, size: CGSize(width: image.width, height: image.height)))
        if ProcessInfo.processInfo.environment["EB_GFX2A_CASE"] != nil { print("GFX2A THUMBNAIL " + entry.name + " ms=\((ProcessInfo.processInfo.systemUptime - began) * 1000) pixels=\(image.width)x\(image.height)"); fflush(nil) }
      } catch {
        guard !Task.isCancelled, epoch == self.generation else { return }
        self.cache[entry.identity] = .failed(MotionGraphicSection.plain(error))
      }
      self.ages.removeAll { $0 == entry.identity }; self.ages.append(entry.identity)
      while self.ages.count > Self.cacheLimit {
        let oldest = self.ages.removeFirst(); self.cache.removeValue(forKey: oldest)
      }
      self.changed?()
    }
  }
  /// Cap retained pixels as well as entry count, and refuse an empty finished picture. File decoding/capture is elsewhere.
  nonisolated private static func preparePicture(_ image: CGImage, purpose: GeneratedPurpose) throws -> CGImage {
    let factor = min(1, 320 / Double(max(image.width, image.height)))
    let width = max(1, Int(Double(image.width) * factor)), height = max(1, Int(Double(image.height) * factor))
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
      let data = bitmap.data else { throw EditError.invalid("The preview's picture buffer couldn't be prepared. Retry Preview.") }
    bitmap.clear(CGRect(x: 0, y: 0, width: width, height: height))
    bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let bytes = data.assumingMemoryBound(to: UInt8.self)
    var first: UInt32?, varied = false, hasInk = false, opaque = true
    for y in 0..<height {
      try Task.checkCancellation()
      for x in 0..<width {
        let i = (y * width + x) * 4
        let value = UInt32(bytes[i]) << 24 | UInt32(bytes[i + 1]) << 16 | UInt32(bytes[i + 2]) << 8 | UInt32(bytes[i + 3])
        if let first { varied = varied || value != first } else { first = value }
        hasInk = hasInk || bytes[i + 3] > 0
        opaque = opaque && bytes[i + 3] == 255
        if varied && hasInk {
          guard let picture = bitmap.makeImage() else { throw EditError.invalid("The preview's picture couldn't be retained. Retry Preview.") }
          return picture
        }
      }
    }
    // A transition's midpoint may intentionally be a solid hold covering the entire frame.
    if purpose == .transition && opaque, let picture = bitmap.makeImage() { return picture }
    throw EditError.invalid("This preview has no visible graphic. Check the title's saved defaults, then Retry Preview.")
  }
  private func captureThumbnail(plan: MotionGraphics.RenderPlan) async throws -> CGImage {
    try await GraphicPreviewCoordinator.thumbnail(plan: plan, source: plan.source, size: CGSize(width: 320, height: 320))
  }
  func cancel() {
    generation &+= 1; scan?.cancel(); scan = nil; worker?.cancel()
    // The worker keeps its serial slot until the capture's cancellation cleanup has unwound.
    wanted.removeAll(); retries.removeAll(); cache.removeAll(); ages.removeAll(); entries.removeAll(); rescanAfter = nil; document = nil; library = nil; lastScan = -Double.infinity
  }
}

/// A native accessible tile; all title gestures still enter BrowserView's existing mouse handlers.
@MainActor final class SavedTitleTile: NSView {
  override var isFlipped: Bool { true }
  let name: String
  let picture = NSImageView(), caption = NSTextField(wrappingLabelWithString: ""), state = NSTextField(labelWithString: "Preparing…")
  let retry = NSButton(title: "Retry Preview", target: nil, action: nil)
  var selected = false { didSet { needsDisplay = true } }
  init(name: String) {
    self.name = name; super.init(frame: .zero)
    identifier = NSUserInterfaceItemIdentifier("saved-title:" + name)
    setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel(name)
    picture.imageScaling = .scaleProportionallyUpOrDown
    caption.stringValue = name; caption.font = .systemFont(ofSize: 10); caption.textColor = NSColor(cgColor:Night.text)!
    caption.maximumNumberOfLines = 2; caption.alignment = .center
    state.font = .systemFont(ofSize: 10); state.textColor = NSColor(cgColor:Night.textSecondary)!; state.alignment = .center
    retry.controlSize = .mini; retry.bezelStyle = .rounded; retry.isHidden = true
    for view in [picture, caption, state, retry] { addSubview(view) }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic title tile") }
  override func layout() {
    super.layout()
    picture.frame = CGRect(x: 5, y: 4, width: bounds.width - 10, height: 53)
    caption.frame = CGRect(x: 3, y: 61, width: bounds.width - 6, height: 28)
    state.frame = retry.isHidden ? picture.frame.insetBy(dx: 2, dy: 17) : CGRect(x: 4, y: 8, width: bounds.width - 8, height: 17)
    retry.frame = CGRect(x: 2, y: 30, width: bounds.width - 4, height: 22)
  }
  func update(_ value: TitlesBrowserCatalogue.Picture) {
    switch value {
    case .loading: picture.image = nil; state.stringValue = "Preparing…"; state.isHidden = false; retry.isHidden = true; toolTip = name
    case .ready(let image): picture.image = image; state.isHidden = true; retry.isHidden = true; toolTip = name
    case .failed(let message): picture.image = nil; state.stringValue = "Preview unavailable"; state.isHidden = false; retry.isHidden = false; toolTip = message
    }
    needsDisplay = true
  }
  override func draw(_ dirtyRect: NSRect) {
    NSColor(cgColor:Night.panel)!.setFill();bounds.fill()
    NSColor(cgColor:Night.hairline)!.setFill();NSRect(x:0,y:bounds.height-1,width:bounds.width,height:1).fill()
    if selected { NSColor(cgColor:Night.gold)!.setFill();NSRect(x:0,y:0,width:1.5,height:bounds.height).fill() }
  }
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !isHidden, frame.contains(point) else { return nil }
    let local = convert(point, from: superview)
    if !retry.isHidden && retry.frame.contains(local) { return retry }
    return self
  }
  override func mouseDown(with event: NSEvent) { (superview as? BrowserView)?.mouseDown(with: event) }
  override func mouseDragged(with event: NSEvent) { (superview as? BrowserView)?.mouseDragged(with: event) }
  override func mouseUp(with event: NSEvent) { (superview as? BrowserView)?.mouseUp(with: event) }
}

