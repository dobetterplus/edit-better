import AppKit
import EditBetterCore

// WO10-P4: the render dots' cache, Clip ▸ Render Selection ^R / Render All ^⇧R, the player's render store, and the
// Render Files part of File ▸ Delete Generated Files…. Every render decision (what is plain, what a key is, which file
// is current, what gets deleted) is P3's API (RenderMap / RenderStore); nothing here plans or writes a render itself.

/// The workspace's one stored render property (`Workspace.renderUI`).
struct RenderUIState {
  /// Every input of `RenderMap.make` the workspace holds + the store's generation. Spans cover the WHOLE root timeline, so
  /// scrolling and zooming never invalidate them (Edit Better's choice: cheaper than keying on the visible range).
  struct DotKey: Equatable {
    var document: UInt64, revision: UInt64, lut: UInt64, faces: UInt64, inputs: UInt64, store: UInt64
    var history: [UUID]
  }
  var dotKey: DotKey?
  var spans: [RenderSpan] = []
  var refreshQueued = false
  /// Render jobs this workspace started that have not ended (queued or running in `s3Jobs`).
  var jobs: [JobID] = []
  /// The delete barrier (Sol seed review r1 HIGH 3): set while Delete Render Files cancels, drains and deletes.
  var deleting = false
  /// The last command's stretch and the last finished run's report (read by the checks; the status line shows the report).
  var lastRange: Range<Time>?
  var lastReport: RenderRunReport?
  /// Every chunk committed by this workspace's jobs, in commit order, with the dotted length left right after it.
  var committed: [(chunk: RenderChunk, dottedAfter: Time)] = []
  /// Why the last planned map failed (P3 inspection LOW-2: e.g. a non-finite face number the key can't encode); nil when it
  /// planned. While set, the timeline player is built without renders (plays live) instead of failing the viewer build.
  var mapError: String?
  /// The last planned map and its inputs (the dot key without the store's generation): a commit only changes which files
  /// exist, so the dots re-read the store against this map instead of planning the whole timeline again (P3 inspection
  /// MED-1: a 20-minute face-fix map costs seconds to plan).
  var map: (inputs: DotKey, map: RenderMap)?
  // SELFTEST HOOK (WO10P4SelfTest RR-C1 before ENGINE READY): hand-built spans replace the planned ones. nil in production.
  var spansForChecks: [RenderSpan]?
}

/// FAIL-FIRST seams, one per check (`EB_FAULT_RR_<name>=1`); unset in production.
enum RenderFault {
  static func on(_ name: String) -> Bool { ProcessInfo.processInfo.environment["EB_FAULT_RR_" + name] == "1" }
}

extension Workspace {
  // MARK: the dots

  var renderDotKey: RenderUIState.DotKey {
    // EB_FAULT_RR_STALE_CACHE (RR-E4): the key ignores the project's edits (only the store and the document count).
    if RenderFault.on("STALE_CACHE") { return .init(document: documentGeneration, revision: 0, lut: 0, faces: 0, inputs: 0, store: RenderStore.generation, history: []) }
    return .init(document: documentGeneration, revision: editor.revision, lut: lutRevision,
      faces: lutResources.faces.generationID, inputs: RenderInputs.generation, store: RenderStore.generation,
      history: project.timelineHistory)
  }
  /// What `TimelineRulerView.draw` paints: the cached spans, read only. A stale key queues ONE refresh on the main queue,
  /// which plans an immutable snapshot off-main after the display cycle. Only a current result updates the dots.
  var renderDotSpans: [RenderSpan] {
    if renderUI.dotKey != renderDotKey, !renderUI.refreshQueued {
      renderUI.refreshQueued = true
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        var inputs = self.renderDotKey; inputs.store = 0
        if self.renderUI.spansForChecks != nil || !self.project.timelineHistory.isEmpty
          || self.renderUI.map?.inputs == inputs {
          self.refreshRenderDots()
          return
        }
        let snapshot = self.project, resources = self.lutResources
        Task { [weak self] in
          let result = await Task.detached(priority: .userInitiated) {
            Result { try RenderMap.make(snapshot, resources: resources) }
          }.value
          guard let self else { return }
          self.renderUI.refreshQueued = false
          var current = self.renderDotKey; current.store = 0
          guard current == inputs else {
            self.root.ruler.needsDisplay = true
            return
          }
          switch result {
          case .success(let map):
            self.renderUI.map = (inputs, map)
            self.refreshRenderDots(force: true)
          case .failure(let error):
            self.renderUI.map = nil
            self.renderUI.mapError = String(describing: error)
            self.renderUI.dotKey = self.renderDotKey
            if !self.renderUI.spans.isEmpty {
              self.renderUI.spans = []
              self.root.ruler.needsDisplay = true
            }
          }
        }
      }
    }
    return renderUI.spans
  }
  /// Re-plans the spans when an input changed; redraws the ruler only when they did.
  func refreshRenderDots(force: Bool = false) {
    renderUI.refreshQueued = false
    let key = renderDotKey
    guard force || renderUI.dotKey != key else { return }
    renderUI.dotKey = key
    let spans = plannedRenderSpans()
    if spans != renderUI.spans { renderUI.spans = spans; root.ruler.needsDisplay = true }
  }
  /// The root timeline's spans (QS-13: none inside an opened compound). A map that can't be planned = no dots, never a
  /// blank or broken ruler. Without a library nothing can be rendered yet, so every non-plain span reads unrendered.
  private func plannedRenderSpans() -> [RenderSpan] {
    renderUI.mapError = nil
    if let spans = renderUI.spansForChecks { return spans }
    guard project.timelineHistory.isEmpty else { return [] }
    var inputs = renderDotKey; inputs.store = 0
    let map: RenderMap
    if let cached = renderUI.map, cached.inputs == inputs { map = cached.map }
    else {
      renderUI.map = nil
      do { map = try RenderMap.make(project, resources: lutResources) }
      catch { renderUI.mapError = String(describing: error); return [] }
      renderUI.map = (inputs, map)
    }
    guard let first = map.chunks.first, let last = map.chunks.last, let end = try? last.start + last.duration, end > first.start
    else { return [] }
    let store = (try? RenderStore.library()) ?? RenderStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("EditBetter-no-render-library"))
    return store.renderState(for: first.start..<end, in: map)
  }
  func setRenderSpansForChecks(_ spans: [RenderSpan]?) {
    renderUI.spansForChecks = spans
    refreshRenderDots(force: true)
  }

  // MARK: Clip ▸ Render Selection / Render All

  /// The stretch a render command covers, or why it is greyed, in plain words.
  func renderRange(_ command: EditorCommand) throws -> Range<Time> {
    guard !renderUI.deleting else { throw EditError.invalid("Render files are being deleted. Try again in a moment.") }
    guard project.timelineHistory.isEmpty else { throw EditError.invalid("Rendering works on the main timeline. Close the compound clip first.") }
    guard (try? RenderStore.library()) != nil else { throw EditError.invalid("The library isn't available, so nothing can be rendered.") }
    let seq = project.root
    let all = Time.zero..<(try TimelineAccess.extent(seq))
    guard all.upperBound > .zero else { throw EditError.invalid("The timeline is empty.") }
    if command == .renderAll { return all }
    if let range = timelineRange, range.upperBound > range.lowerBound { return RenderFault.on("SELECTION_ALL") ? all : range.lowerBound..<range.upperBound }
    let spans = selection.compactMap { id in MotionTime.placement(of: id, in: seq).map { $0.visibleStart..<$0.visibleEnd } }
    guard let start = spans.map(\.lowerBound).min(), let end = spans.map(\.upperBound).max(), end > start else {
      throw EditError.invalid("Select clips or a range to render.")
    }
    return RenderFault.on("SELECTION_ALL") ? all : start..<end   // the fault: Render Selection renders everything
  }
  func renderMenuEnabled(_ command: EditorCommand) -> Bool { (try? renderRange(command)) != nil }

  /// ^R / ^⇧R / the menu items: ONE `.render` job (JobCenter runs one at a time, so a second command queues behind it).
  func renderCommand(_ command: EditorCommand) {
    let range: Range<Time>, store: RenderStore
    do { range = try renderRange(command); store = try RenderStore.library() }
    catch { motionStatus(Self.plainRenderMessage(error)); Feedback.beep(reason: "render refused", snapshot: snapshotMode); return }
    let document = documentGeneration
    let work: JobCenter.Work = { [weak self] _ in
      guard let self else { return JobResult() }
      return try await self.runRender(store, range, document: document)
    }
    if RenderFault.on("PARALLEL"), !liveRenderJobs.isEmpty {
      renderUI.lastRange = range
      // Fault only: the second command is NOT queued (a second writer runs beside the first).
      Task { @MainActor in _ = try? await work { _ in } }
      return
    }
    renderUI.lastRange = range
    renderUI.jobs.append(s3Jobs.start(kind: .render, label: "Render", work: work))
    print("WO10P4 NOTE render job \(command.rawValue) \(Self.frames(range.lowerBound, project))..<\(Self.frames(range.upperBound, project))")
    motionStatus(command == .renderAll ? "Rendering the timeline…" : "Rendering the selection…")
  }
  /// The job's body (main actor): the render, then ONE player rebuild so playback picks up the new files (never per chunk).
  private func runRender(_ store: RenderStore, _ range: Range<Time>, document: UInt64) async throws -> JobResult {
    let current: @Sendable () async -> (Project, RenderResources)? = { [weak self] in
      await MainActor.run { () -> (Project, RenderResources)? in
        guard let self, self.documentGeneration == document else { return nil }
        return (self.project, self.lutResources)
      }
    }
    let committed: @Sendable (RenderChunk) async -> Void = { [weak self] chunk in
      await MainActor.run {
        guard let self, self.documentGeneration == document else { return }
        print("WO10P4 NOTE committed \(Self.frames(chunk.start, self.project))+\(Self.frames(chunk.duration, self.project))")
        self.refreshRenderDots(force: true)
        let dotted = self.renderUI.spans.filter { $0.state == .unrendered }.reduce(Time.zero) { (try? $0 + ($1.end - $1.start)) ?? $0 }
        self.renderUI.committed.append((chunk, dotted))
      }
    }
    var report: RenderRunReport?
    defer {
      if documentGeneration == document {
        renderUI.lastReport = report
        refreshRenderDots(force: true)
        rebuild(preserve: true)
      }
    }
    do {
      if RenderFault.on("REVERSE"), let map = try? RenderMap.make(project, resources: lutResources) {
        // Fault only: the job's chunks right to left.
        for chunk in map.chunks.reversed() where chunk.key != nil {
          guard let end = try? chunk.start + chunk.duration, chunk.start < range.upperBound, end > range.lowerBound else { continue }
          report = try await store.render(max(chunk.start, range.lowerBound)..<min(end, range.upperBound), current: current, committed: committed)
        }
      } else {
        report = try await store.render(range, current: current, committed: committed)
      }
    } catch {
      if documentGeneration == document, !(error is CancellationError), !Task.isCancelled { motionStatus(Self.plainRenderMessage(error)) }
      throw error
    }
    let line = report.map(Self.renderSummary) ?? "Nothing here needs rendering."
    if documentGeneration == document { motionStatus(line) }
    return JobResult(message: line)
  }
  /// ONE plain status line for a finished run; blocked stretches name why (e.g. "2 stretches wait for face reading").
  static func renderSummary(_ r: RenderRunReport) -> String {
    var parts: [String] = []
    if r.rendered > 0 { parts.append("Rendered \(r.rendered) \(r.rendered == 1 ? "stretch" : "stretches")") }
    var reasons: [String: Int] = [:]
    for reason in r.blocked { reasons[reason, default: 0] += 1 }
    for (reason, n) in reasons.sorted(by: { $0.key < $1.key }) { parts.append("\(n) \(n == 1 ? "stretch" : "stretches") not rendered: \(reason)") }
    if !r.failed.isEmpty { parts.append("\(r.failed.count) failed: \(Array(Set(r.failed)).sorted().joined(separator: "; "))") }
    if parts.isEmpty { return r.alreadyRendered > 0 ? "Everything here is already rendered." : "Nothing here needs rendering." }
    return parts.joined(separator: " · ") + "."
  }
  static func plainRenderMessage(_ error: Error) -> String {
    if case EditError.invalid(let text) = error { return text }
    return "Render failed: \(error)"
  }
  static func frames(_ t: Time, _ p: Project) -> Int64 { TimelineAccess.frames(t, rate: p.settings.frameRate) }
  /// Render jobs that have not ended (drops finished ids).
  var liveRenderJobs: [JobID] {
    renderUI.jobs = renderUI.jobs.filter { s3Jobs.status($0).map { [.queued, .running].contains($0.state) } ?? false }
    return renderUI.jobs
  }

  // MARK: the player

  /// The ONE store the timeline player's build gets (Workspace+Navigation); nil without a library. Skim, the settle frame,
  /// the source viewer and export never get one.
  /// CompositionBuilder plans the player's map off-main and handles map errors by playing live. The dot cache's
  /// background refresh is independent; asking for the store must not synchronously plan the entire timeline.
  var renderStoreForPlayer: RenderStore? {
    guard !RenderFault.on("NO_PLAYER_RENDERS"), let store = try? RenderStore.library() else { return nil }
    return store
  }

  // MARK: Delete Render Files

  /// The delete barrier: every queued and running render job is cancelled and its writer has returned (partials cleaned)
  /// before anything is deleted.
  func drainRenderJobs() async {
    if RenderFault.on("DELETE_NO_DRAIN") {
      // Fault only: the running job is cancelled, the queued one is not, and nothing waits.
      if let running = renderUI.jobs.first(where: { s3Jobs.status($0)?.state == .running }) { s3Jobs.cancel(running) }
      return
    }
    await s3Jobs.cancelAllAndDrain(kind: .render)
    renderUI.jobs = []
  }
  /// The open project's current keys from its LIVE map (unsaved edits count).
  func liveRenderKeys() throws -> Set<RenderKey> { try RenderMap.make(project, resources: lutResources).keys }
}

/// The Render Files row of Delete Generated Files (REF §2e): a checkbox, OFF by default, and radios ◉ Unused Only / ○ All,
/// greyed until the box is ticked; ticking selects Unused Only. Ticked, the sheet warns the delete is permanent and its
/// first button reads "Delete".
@MainActor final class RenderFilesOption: NSObject {
  let box = NSButton(checkboxWithTitle: "Render Files", target: nil, action: nil)
  let unused = NSButton(radioButtonWithTitle: "Unused Only", target: nil, action: nil)
  let all = NSButton(radioButtonWithTitle: "All", target: nil, action: nil)
  static let warning = "Render files are deleted permanently. They can be rendered again."
  private weak var alert: NSAlert?
  private let baseText: String, baseButton: String
  init(alert: NSAlert, in view: NSView, y: CGFloat) {
    self.alert = alert
    baseText = alert.informativeText
    baseButton = alert.buttons.first?.title ?? "Move to Trash"
    super.init()
    box.frame = NSRect(x: 0, y: y, width: 520, height: 28)
    unused.frame = NSRect(x: 22, y: y - 28, width: 140, height: 24)
    all.frame = NSRect(x: 170, y: y - 28, width: 120, height: 24)
    for b in [box, unused, all] { b.contentTintColor=NSColor(cgColor:Night.text)!;b.target = self; view.addSubview(b) }
    box.action = #selector(toggled(_:))
    unused.action = #selector(picked(_:)); all.action = #selector(picked(_:))   // same action = one radio group
    box.state = .off; unused.state = .on; all.state = .off
    sync()
  }
  var on: Bool { box.state == .on }
  var unusedOnly: Bool { unused.state == .on }
  @objc func toggled(_ sender: NSButton) {
    if on {
      let defaultAll = RenderFault.on("RADIO_DEFAULT_ALL")
      unused.state = defaultAll ? .off : .on; all.state = defaultAll ? .on : .off
    }
    sync()
  }
  @objc func picked(_ sender: NSButton) {
    unused.state = sender === unused ? .on : .off; all.state = sender === all ? .on : .off
  }
  private func sync() {
    unused.isEnabled = on; all.isEnabled = on
    guard let alert else { return }
    alert.informativeText = on ? baseText + "\n\n" + Self.warning : baseText
    alert.buttons.first?.title = on ? "Delete" : baseButton
  }
}
