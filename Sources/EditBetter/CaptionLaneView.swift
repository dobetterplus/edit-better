import AppKit
import AVFoundation
import EditBetterCore

// WO-08 lane 2-B (L2-B), CE-01: the 22 pt caption strip between ruler and timeline (EditorRoot carves it while the
// project has a caption track) and the caption menu actions (main.swift calls these). The strip NEVER runs
// `CaptionLayout` on the main thread (ADDENDUM L2-C: its global lock is held for the whole layout): every project change
// starts a detached layout; the main thread only compares the snapshot and draws the finished spans.
@MainActor final class CaptionLaneView: NSView {
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { false }
  /// Set by the hidden-app proofs; otherwise the strip's EditorRoot names its workspace.
  weak var workspaceOverride: Workspace?
  var workspace: Workspace? { workspaceOverride ?? (superview as? EditorRoot)?.workspace }

  struct Snapshot: Equatable { var project: Project; var path: [UUID]; var active: [[TranscriptKey]]; var checks: [TranscriptCheckState?]; var checked: [Set<TranscriptKey>] }
  /// A page's shown frames [first, end) on the timeline (CP-07: the frame table the picture and the .srt use).
  struct Span: Equatable { var page: Int; var first: Int64; var end: Int64 }
  /// A caption source with no CURRENT transcript (TR-07): its timeline range and the note shown on it.
  struct Note: Equatable { var first: Int64; var end: Int64; var asset: UUID; var tracks: [Int]; var text: String }
  struct Laid: Equatable { var result: CaptionLayoutResult; var spans: [Span]; var notes: [Note] }

  private(set) var requested: Snapshot?
  private(set) var shown: Snapshot?
  private(set) var laid = Laid(result: CaptionLayoutResult(), spans: [], notes: [])
  var pages: [CaptionPage] { laid.result.pages }
  var selectedPage: Int? {
    didSet { guard oldValue != selectedPage else { return }; needsDisplay = true; workspace?.root.inspector.captionEditor.refresh(); relayoutInspector() }
  }
  /// Proof counters (hidden-app check PF-S1/OFFMAIN): every strip layout records where it ran.
  nonisolated(unsafe) static var layoutsOnMain = 0, layoutsOffMain = 0
  private var task: Task<Void, Never>?
  private var generation = 0
  /// Hidden-app proofs wait on this (called after each finished layout lands).
  var onLaid: (() -> Void)?
  private var scrollObserver: NSObjectProtocol?

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    // The strip joins the window before EditorRoot.bind names the workspace; attach one main-queue turn later
    // (queued during Workspace init, so it runs before the unattended open's task).
    if window != nil, workspace == nil { DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { if let self, let w = self.workspace { self.attach(w) } } } }
    guard window != nil, let w = workspace else { return }
    attach(w)
  }
  private func attach(_ w: Workspace) {
    if scrollObserver == nil {
      w.root.timelineScroll.contentView.postsBoundsChangedNotifications = true
      scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: w.root.timelineScroll.contentView, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.needsDisplay = true }
      }
    }
    refresh()
  }
  func relayoutInspector() {
    guard let inspector = workspace?.root.inspector else { return }
    inspector.needsLayout = true
  }

  static func activeKeys(_ project: Project) -> [[TranscriptKey]] {
    project.assets.map { asset in asset.transcripts.filter { TranscriptMedia.active($0.key.media, tracks: $0.key.tracks, asset: asset) }.map(\.key) }
  }
  /// Called on every root refresh (through the caption editor's refresh) and when the track appears: compares the
  /// snapshot and, when it changed, lays out OFF the main thread.
  func refresh() {
    guard let w = workspace, w.project.captions != nil else {
      task?.cancel(); requested = nil; shown = nil; laid = Laid(result: CaptionLayoutResult(), spans: [], notes: []); selectedPage = nil; needsDisplay = true; return
    }
    let snapshot = Snapshot(project: w.project, path: w.project.timelineHistory, active: Self.activeKeys(w.project), checks: w.project.assets.map { $0.verifiedMedia.check }, checked: w.project.assets.map { $0.verifiedMedia.keys })
    if snapshot == requested { needsDisplay = true; return }
    requested = snapshot; generation += 1
    let g = generation
    task?.cancel()
    task = Task { [weak self] in
      let laid = await Task.detached(priority: .userInitiated) { CaptionLaneView.compute(snapshot) }.value
      guard let self, self.generation == g, !Task.isCancelled else { return }
      self.laid = laid; self.shown = snapshot
      if let s = self.selectedPage, !laid.result.pages.indices.contains(s) { self.selectedPage = nil }
      self.needsDisplay = true
      self.workspace?.root.inspector.captionEditor.refresh()
      self.reportGeometry()
      self.onLaid?()
    }
  }
  var isCurrent: Bool { requested != nil && requested == shown }
  /// Drive aid (real-window proof, EDITBETTER_WO08L2B_GEOMETRY=1): the first pages' blocks in window-content points
  /// (origin top-left), so a scripted drive clicks real page positions. Never set in normal use.
  private static let geometry = ProcessInfo.processInfo.environment["EDITBETTER_WO08L2B_GEOMETRY"] == "1"
  func reportGeometry() {
    guard Self.geometry, let root = workspace?.root else { return }
    root.layoutSubtreeIfNeeded()
    func r(_ rect: CGRect) -> String { let c = convert(rect, to: root); let y = root.isFlipped ? c.minY : root.bounds.height - c.maxY; return "\(Int(c.minX)),\(Int(y)),\(Int(c.width)),\(Int(c.height))" }
    let pages = laid.spans.prefix(12).map { "p\($0.page)=" + r(rect($0)) + ":" + (self.pages.indices.contains($0.page) ? self.pages[$0.page].words.map(\.word.text).joined(separator: "_") : "") }
    let t = root.timelineScroll.convert(root.timelineScroll.bounds, to: root)
    print("WO08L2B GEOMETRY strip=" + r(bounds) + " timeline=\(Int(t.minX)),\(Int(root.isFlipped ? t.minY : root.bounds.height - t.maxY)),\(Int(t.width)),\(Int(t.height)) pages=\(self.pages.count) " + pages.joined(separator: " ")); fflush(nil)
  }

  /// The strip's layout: the caption table, each page's shown frames, and the caption sources with no current
  /// transcript. Pure; runs on a detached task.
  nonisolated static func compute(_ s: Snapshot) -> Laid {
    if Thread.isMainThread { layoutsOnMain += 1 } else { layoutsOffMain += 1 }
    let result = CaptionLayout.layout(project: s.project, sequencePath: s.path)
    var spans: [Span] = []
    let frames = result.table.frames
    for (i, f) in frames.enumerated() where f.pageIndex >= 0 {
      let end = i + 1 < frames.count ? frames[i + 1].frame : f.frame + 1
      if let last = spans.last, last.page == f.pageIndex, last.end == f.frame { spans[spans.count - 1].end = end }
      else { spans.append(Span(page: f.pageIndex, first: f.frame, end: end)) }
    }
    var notes: [Note] = []
    let rate = s.project.settings.frameRate
    if let plan = try? RenderPlan.make(s.project, sequencePath: s.path), let sequence = try? TimelineAccess.sequence(s.project, path: s.path) {
      for seg in plan.segments {
        guard let item = TimelineAccess.item(seg.itemID, in: sequence), case .asset(let clip) = item.content, item.enabled,
          seg.components != .videoOnly, !seg.audioTracks.isEmpty, item.captionSource ?? (clip.effectiveRole(in: s.project) == .dialogue),
          let asset = s.project.assets.first(where: { $0.id == seg.asset.id }) else { continue }
        let tracks = seg.audioTracks.sorted()
        guard TranscriptMedia.current(asset: asset, tracks: tracks) == nil, let end = try? seg.end else { continue }
        let text: String
        if let status = TranscriptMedia.status(asset: asset, tracks: tracks),
          asset.transcripts.contains(where: { $0.key.tracks == tracks }) {
          text = status == "transcribe again: the file changed" ? "Transcribe again: the file changed" : status
        } else {
          text = asset.transcripts.isEmpty ? "Transcribe this clip" : "Transcribe this clip's new microphone track"
        }
        notes.append(Note(first: TimelineAccess.frames(seg.start, rate: rate), end: TimelineAccess.frames(end, rate: rate), asset: asset.id, tracks: tracks, text: text))
      }
    }
    return Laid(result: result, spans: spans, notes: notes)
  }

  // MARK: drawing (main thread: spans only, no layout)
  func x(frame: Int64) -> CGFloat {
    guard let w = workspace else { return 0 }
    return TimelineLayout.inset + CGFloat(frame) * w.zoom - w.root.timelineScroll.contentView.bounds.minX
  }
  func rect(_ span: Span) -> CGRect { CGRect(x: x(frame: span.first), y: 2, width: max(2, x(frame: span.end) - x(frame: span.first) - 1), height: bounds.height - 4) }
  func rect(_ note: Note) -> CGRect { CGRect(x: x(frame: note.first), y: 2, width: max(2, x(frame: note.end) - x(frame: note.first) - 1), height: bounds.height - 4).intersection(bounds) }
  nonisolated(unsafe) static var drawCount = 0
  override func draw(_ dirtyRect: NSRect) {
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSBezierPath(rect: bounds).addClip()
    Self.drawCount += 1
    NSColor(cgColor:Night.panel)!.setFill(); bounds.fill()
    guard workspace?.project.captions != nil else { return }
    let enabled = workspace?.project.captions?.enabled == true
    let font = NSFont.systemFont(ofSize: 11, weight: .medium)
    let jobs = workspace?.s3Jobs
    for note in laid.notes {
      let r = rect(note); guard r.maxX >= dirtyRect.minX, r.minX <= dirtyRect.maxX else { continue }
      NSColor(calibratedRed: 0.45, green: 0.30, blue: 0.05, alpha: 0.9).setFill(); NSBezierPath(rect: r).fill()
      let busy = jobs.flatMap { TranscriptionService.activeJob(asset: note.asset, tracks: note.tracks, jobs: $0) } != nil
      draw(busy ? "Transcribing…" : note.text, in: r.insetBy(dx: 4, dy: 0), font: font, color: NSColor(cgColor:Night.text)!)
    }
    // Spans are in frame order: start at the first one that ends after the dirty rect's left edge, stop past its right.
    let lo = firstSpan(endingAfter: dirtyRect.minX)
    for span in laid.spans[lo...] {
      let r = rect(span)
      if r.minX > dirtyRect.maxX { break }
      guard r.maxX >= dirtyRect.minX, pages.indices.contains(span.page) else { continue }
      let selected = span.page == selectedPage
      (selected ? NSColor(cgColor:Night.gold)! : NSColor(cgColor:Night.clip)!.withAlphaComponent(enabled ? 1 : 0.5)).setFill()
      NSBezierPath(rect: r).fill()
      draw(pages[span.page].words.map(\.word.text).joined(separator: " "), in: r.insetBy(dx: 3, dy: 0), font: font,
        color: selected ? NSColor(cgColor:Night.onGold)! : NSColor(cgColor:Night.text)!)
    }
  }
  func firstSpan(endingAfter x: CGFloat) -> Int {
    var a = 0, b = laid.spans.count
    while a < b { let m = (a + b) / 2; if self.x(frame: laid.spans[m].end) < x { a = m + 1 } else { b = m } }
    return a
  }
  private func draw(_ text: String, in r: CGRect, font: NSFont, color: NSColor) {
    guard r.width > 6 else { return }
    let style = NSMutableParagraphStyle(); style.lineBreakMode = .byClipping
    NSGraphicsContext.saveGraphicsState(); NSBezierPath(rect: r).addClip()
    (text as NSString).draw(at: CGPoint(x: r.minX, y: r.midY - font.pointSize * 0.62), withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    NSGraphicsContext.restoreGraphicsState()
  }

  // MARK: clicks (CE-01, TR-07, CE-04)
  func page(at point: CGPoint) -> Int? { laid.spans.last { rect($0).contains(point) }?.page }
  func note(at point: CGPoint) -> Note? { laid.notes.last { rect($0).contains(point) } }
  override func mouseDown(with event: NSEvent) {
    guard let w = workspace else { return }
    let p = convert(event.locationInWindow, from: nil)
    if let page = page(at: p) {
      selectedPage = page
      if event.clickCount >= 2 { w.root.inspector.captionEditor.beginEditing() }
      return
    }
    if let note = note(at: p) { Self.transcribe([(note.asset, note.tracks)], workspace: w); needsDisplay = true; return }
    selectedPage = nil
  }
  /// The heard word under a strip x (its timeline span holds the time, else the nearest on that page).
  func word(at point: CGPoint) -> (page: Int, word: Int)? {
    guard let w = workspace, let pageIndex = page(at: point), pages.indices.contains(pageIndex) else { return nil }
    let frame = Double(point.x + w.root.timelineScroll.contentView.bounds.minX - TimelineLayout.inset) / Double(w.zoom)
    let rate = w.project.settings.frameRate
    let seconds = frame * Double(rate.denominator) / Double(rate.numerator)
    let words = pages[pageIndex].words
    let best = words.indices.min { a, b in
      func d(_ i: Int) -> Double { let s = words[i].start.cmTime.seconds, e = words[i].end.cmTime.seconds; return seconds < s ? s - seconds : seconds > e ? seconds - e : 0 }
      return d(a) < d(b)
    }
    return best.map { (pageIndex, $0) }
  }
  override func menu(for event: NSEvent) -> NSMenu? {
    guard let w = workspace else { return nil }
    let p = convert(event.locationInWindow, from: nil)
    let menu = NSMenu()
    if let hit = word(at: p) {
      selectedPage = hit.page
      let heard = pages[hit.page].words
      let word = heard[hit.word]
      menu.addItem(withTitle: "“\(word.word.text)”", action: nil, keyEquivalent: "").isEnabled = false
      func add(_ title: String, _ at: CaptionHeardWord?, _ mode: CaptionBreakMode) {
        let item = NSMenuItem(title: title, action: #selector(breakItem(_:)), keyEquivalent: ""); item.target = self
        item.representedObject = at.map { BreakRequest(asset: $0.assetID, tracks: $0.key.tracks, at: $0.word.start, mode: mode) }
        item.isEnabled = at != nil && w.mutationsAllowed
        menu.addItem(item)
      }
      // CE-04: "Break Here" = a page starts at this word; "Join with Next" = no break before the word after it.
      let next = heard.indices.contains(hit.word + 1) ? heard[hit.word + 1] : nextPageFirstWord(after: hit.page, sameAs: word)
      add("Break Here", word, .break)
      add("Join with Next", next, .join)
      add("Automatic", word, .auto)
      menu.addItem(.separator())
    }
    let show = NSMenuItem(title: w.project.captions?.enabled == true ? "Hide Captions" : "Show Captions", action: #selector(toggleShown(_:)), keyEquivalent: "")
    show.target = self; show.isEnabled = w.mutationsAllowed; menu.addItem(show)
    return menu
  }
  private func nextPageFirstWord(after page: Int, sameAs word: CaptionHeardWord) -> CaptionHeardWord? {
    guard pages.indices.contains(page + 1), let first = pages[page + 1].words.first, first.assetID == word.assetID, first.key.tracks == word.key.tracks else { return nil }
    return first
  }
  final class BreakRequest: NSObject { let asset: UUID, tracks: [Int], at: Time, mode: CaptionBreakMode
    init(asset: UUID, tracks: [Int], at: Time, mode: CaptionBreakMode) { self.asset = asset; self.tracks = tracks; self.at = at; self.mode = mode } }
  @objc func breakItem(_ item: NSMenuItem) {
    guard let w = workspace, let r = item.representedObject as? BreakRequest else { return }
    Self.applyCaption({ try CaptionCommandRouter.breakOperation(project: $0, assetID: r.asset, tracks: r.tracks, at: r.at, mode: r.mode) }, workspace: w)
  }
  @objc func toggleShown(_ item: NSMenuItem) {
    guard let w = workspace else { return }
    Self.applyCaption({ CaptionCommandRouter.enable(!($0.captions?.enabled ?? false), project: $0) }, workspace: w)
  }

  // MARK: menu actions (main.swift H10 slots)
  enum MenuAction: String, CaseIterable { case transcribe, addCaptions, captionsOn, captionsOff, captionsAutomatic }
  static func menuEnabled(_ action: MenuAction, workspace w: Workspace) -> Bool {
    guard w.mutationsAllowed else { return false }
    let path = w.project.timelineHistory
    switch action {
    case .transcribe: return !CaptionCommandRouter.clipPairs(project: w.project, items: w.selection, sequencePath: path).isEmpty
    case .addCaptions: return !CaptionCommandRouter.captionSourcePairs(project: w.project, sequencePath: path).isEmpty
    case .captionsOn, .captionsOff, .captionsAutomatic:
      guard let sequence = try? TimelineAccess.sequence(w.project, path: path) else { return false }
      return w.selection.contains { id in TimelineAccess.item(id, in: sequence).map { if case .asset = $0.content { return true }; return false } ?? false }
    }
  }
  static func perform(_ action: MenuAction, workspace w: Workspace) {
    let path = w.project.timelineHistory
    switch action {
    case .transcribe: transcribe(CaptionCommandRouter.clipPairs(project: w.project, items: w.selection, sequencePath: path), workspace: w)
    case .addCaptions:
      // TR-05: transcribe what lacks a current transcript, then turn the track on (ONE step for the track).
      let pairs = CaptionCommandRouter.addCaptionsPairs(project: w.project, sequencePath: path)
      if w.project.captions?.enabled != true { applyCaption({ CaptionCommandRouter.enable(true, project: $0) }, workspace: w) }
      if !pairs.isEmpty { transcribe(pairs, workspace: w) }
    case .captionsOn: applyCaption({ _ in CaptionEdits.source(w.selection, true) }, workspace: w)
    case .captionsOff: applyCaption({ _ in CaptionEdits.source(w.selection, false) }, workspace: w)
    case .captionsAutomatic: applyCaption({ _ in CaptionEdits.source(w.selection, nil) }, workspace: w)
    }
  }
  /// One hand caption edit through the hand door (one step), then the strip carve + viewer rebuild.
  @discardableResult static func applyCaption(_ build: (Project) throws -> EditOperation, workspace w: Workspace) -> Bool {
    do {
      try w.applyReporting(try build(w.project))
      w.s3CaptionsChanged(); w.root.captionLane.refresh()
      return true
    } catch let e as EditError where "\(e)" == "busy" || "\(e)" == "read_only" { w.updateStatus(); return false }
    catch { w.s3Status(plain(error)); return false }
  }
  static func plain(_ error: Error) -> String {
    if let e = error as? TranscriptionFailure { return e.message }
    if let e = error as? EditError, "\(e)" == "claude_turn" { return "Claude is working on your request; captions can change when it's done." }
    return "\(error)"
  }
  /// TR-06: "Captions need WhisperX, which wasn't found at <path>. Locate…" — choose the program; it becomes the
  /// EditBetterWhisperXPath preference and the transcription starts again.
  static func locateWhisperX(_ message: String, pairs: [(UUID, [Int])], workspace w: Workspace) {
    let alert = NSAlert(); alert.messageText = "WhisperX wasn't found"; alert.informativeText = message
    alert.addButton(withTitle: "Locate…"); alert.addButton(withTitle: "Cancel")
    alert.beginSheetModal(for: w.window) { response in
      guard response == .alertFirstButtonReturn else { return }
      let panel = NSOpenPanel(); panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
      panel.message = "Choose the whisperx program (for example …/scripts/.venv/bin/whisperx)."
      panel.beginSheetModal(for: w.window) { r in
        guard r == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.path, forKey: TranscriptionSettings.pathKey)
        transcribe(pairs, workspace: w)
      }
    }
  }
  /// Hand transcription (TR-05): the jobs commit historyless and redraw captions; failures in plain words (TR-06).
  static func transcribe(_ pairs: [(UUID, [Int])], workspace w: Workspace) {
    guard !pairs.isEmpty else { w.s3Status("Nothing to transcribe: those clips have no audio."); return }
    let settings = TranscriptionSettings.current(library: w.s3Library)
    let outcome = TranscriptionService.startAll(pairs, host: w, jobs: w.s3Jobs, source: .hand, settings: settings,
      onDiscard: { [weak w] message in w?.s3Status(message) }) { [weak w] id, state in
      guard let w else { return }
      switch state {
      case .committed: w.s3CaptionsChanged(); w.root.captionLane.refresh(); w.s3Status("Transcribed.")
      case .failed: w.s3Status(w.s3Jobs.status(id)?.message ?? "Transcription failed.")
      case .dropped: w.s3Status("The clip changed while it was transcribing; transcribe it again.")
      default: break
      }
      w.root.inspector.captionEditor.refresh()
    }
    if outcome.started.isEmpty, outcome.failures.first?.hasPrefix("Captions need WhisperX") == true, !w.backendUnattended {
      locateWhisperX(outcome.failures[0], pairs: pairs, workspace: w); return
    }
    if let failure = outcome.failures.first, outcome.started.isEmpty { w.s3Status(failure) }
    else { w.s3Status(outcome.started.count == 1 ? "Transcribing… (about 9 minutes for a 20-minute clip)" : "Transcribing \(pairs.count) clips…") }
    w.root.inspector.captionEditor.refresh()
  }
}
