import AppKit
import EditBetterCore

// MARK: - Night A I-3 (PF-K4 live) check-only trace (runbook R-2, foreman ruling 10/9 23:10; fix round 1 10/10).
// OFF unless EDITBETTER_PFK4_TRACE=1 is set by a check or the foreman's Night A drive; with the flag off every hook is one
// cached Bool test and nothing else (no clock read, no store read, no allocation, no display link, no observer).
// Measures only; changes nothing: it never writes a view, a layer, the preview stores or the settle state, and is never
// called from an AppKit display-cycle override (hitTest / draw / layout / updateLayer). Its lines are printed from its
// own CADisplayLink target, never from AppKit's display cycle.
//
// (a) A preview WRITE = one live Color Wheels (ColorWheelsView.preview) or mask-handle (MaskOverlay.mouseDragged) drag
//     event whose preview reached ColorPreviewStore: the event's start time + the store generation it produced.
// (b) The first PRESENTED viewer frame that carries it. The workspace hands every frame the viewer accepted
//     (showSettledOriginal → true) to `committed` as a CANDIDATE only; accepting a frame merely assigns CALayer
//     contents. A candidate is armed once Core Animation has committed that turn (a main run-loop observer ordered
//     after CA's own commit observer), and is PRESENTED at the first display-link tick after arming that still finds
//     its image as the viewer layer's current, visible contents. A frame replaced before that tick produces NO line.
//     The latency ends at that tick (≥ the real presentation: conservative, never shorter).
// PROVENANCE (fix round 1, Sol MED 2): a frame's colour generation is ONLY the compositor's own capture for those
// pixels (SettledFrame.compositorGenerations: live recomposite, settle request, proxy/skim receipt). A presented frame
// without one is never timed: it is counted and reported as `PFK4 SKIPPED unproven=<n>` (summary, see printSummary).
// One line per presented frame at most: the OLDEST write that frame newly carries (the worst latency it closes):
//     PFK4 LATENCY ms=<n> kind=<wheels|mask>
@MainActor enum PFK4Trace {
  enum Kind: String { case wheels, mask }
  struct Start { let time: Double, generation: UInt64 }
  /// The one cached Bool every hook tests first.
  static let enabled: Bool = ProcessInfo.processInfo.environment["EDITBETTER_PFK4_TRACE"] == "1"

  private final class Candidate {
    let image: CGImage, color: UInt64?, proven: Bool
    weak var viewer: ViewerView?
    var armedTick: Int? = nil
    init(image: CGImage, color: UInt64?, proven: Bool, viewer: ViewerView) { self.image = image; self.color = color; self.proven = proven; self.viewer = viewer }
  }
  /// Display-link target (an NSObject for the selector); holds no state.
  private final class Ticker: NSObject { @objc func tick(_ link: CADisplayLink) { MainActor.assumeIsolated { PFK4Trace.tick() } } }

  private static var pending: [(generation: UInt64, time: Double, kind: Kind)] = []
  private static var candidates: [Candidate] = []
  private static var ticks = 0, unproven = 0
  private static var link: CADisplayLink?, observer: CFRunLoopObserver?, terminateObserver: NSObjectProtocol?
  private static let ticker = Ticker()

  /// Proof counters (read by the NAPFK4 self-test only).
  private(set) static var writesForProof: [Kind: Int] = [:], linesForProof: [Kind: Int] = [:]
  private(set) static var presentedForProof = 0, replacedForProof = 0, unprovenForProof = 0
  /// Which images were decided presented / replaced-before-presentation (NA-PFK4-PROV presentation case).
  private(set) static var presentedImagesForProof: Set<ObjectIdentifier> = [], replacedImagesForProof: Set<ObjectIdentifier> = []
  /// Lines whose frame carried a proven compositor generation / did NOT (the latter must stay 0: NA-PFK4-PROV).
  private(set) static var provenLinesForProof = 0, unprovenTimedForProof = 0
  /// The image of the frame the latest line was keyed to (NA-PFK4-PROV presentation case).
  private(set) static var lastLineImageForProof: ObjectIdentifier?
  static var pendingCountForProof: Int { pending.count }
  static var candidateCountForProof: Int { candidates.count }

  static func begin() -> Start { Start(time: ProcessInfo.processInfo.systemUptime, generation: ColorPreviewStore.shared.generation) }
  /// After the drag handler's preview call: records a write only when the store actually moved.
  static func wrote(_ s: Start, kind: Kind) {
    let g = ColorPreviewStore.shared.generation
    guard g != s.generation else { return }
    record(generation: g, time: s.time, kind: kind)
  }
  private static func record(generation: UInt64, time: Double, kind: Kind) {
    pending.append((generation, time, kind)); writesForProof[kind, default: 0] += 1
    if pending.count > 4096 { pending.removeFirst(pending.count - 4096) }   // bounded if the viewer never lands
  }
  /// The viewer accepted `frame` (its contents were just assigned). A candidate only: timed at confirmed presentation.
  static func committed(_ frame: SettledFrame, on viewer: ViewerView) {
    let proven = frame.compositorGenerations
    candidates.append(Candidate(image: frame.image, color: proven?.color, proven: proven != nil, viewer: viewer))
    if candidates.count > 64 { candidates.removeFirst(candidates.count - 64) }
    start(viewer)
  }
  /// Arms the machinery on first use (flag on only): the after-commit observer, the display link, the exit summary.
  private static func start(_ viewer: ViewerView) {
    if observer == nil {
      // Ordered after Core Animation's own commit observer (order 2000000) on the same activities: every candidate
      // seen here was assigned in a turn whose implicit transaction has now been committed.
      let o = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue,
        true, 2_000_100) { _, _ in MainActor.assumeIsolated { PFK4Trace.arm() } }
      CFRunLoopAddObserver(CFRunLoopGetMain(), o, .commonModes); observer = o
      terminateObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { PFK4Trace.printSummary() }
      }
    }
    if link == nil, let screen = viewer.window?.screen ?? NSScreen.main ?? NSScreen.screens.first {
      let l = screen.displayLink(target: ticker, selector: #selector(Ticker.tick(_:)))
      l.add(to: .main, forMode: .common); link = l
    }
    link?.isPaused = false
  }
  private static func arm() {
    for c in candidates where c.armedTick == nil { c.armedTick = ticks }
  }
  /// One display refresh: every candidate armed BEFORE this tick is decided now: presented (still the viewer layer's
  /// current, visible contents) or replaced before presentation (dropped, no line).
  private static func tick() {
    ticks += 1
    var keep: [Candidate] = []
    for c in candidates {
      guard let armed = c.armedTick, armed < ticks else { keep.append(c); continue }
      guard let viewer = c.viewer, !viewer.retainedFrame.isHidden,
        let contents = viewer.retainedFrame.contents, (contents as AnyObject) === c.image else {
        replacedForProof += 1; replacedImagesForProof.insert(ObjectIdentifier(c.image)); continue
      }
      presentedForProof += 1; presentedImagesForProof.insert(ObjectIdentifier(c.image))
      presented(c)
    }
    candidates = keep
    if candidates.isEmpty { link?.isPaused = true }
  }
  private static func presented(_ c: Candidate) {
    guard let color = c.color else {
      if !pending.isEmpty { unproven += 1; unprovenForProof += 1 }   // would have been timed: excluded, counted
      return
    }
    var n = 0
    while n < pending.count, pending[n].generation <= color { n += 1 }
    guard n > 0 else { return }
    let oldest = pending[0], ms = (ProcessInfo.processInfo.systemUptime - oldest.time) * 1000
    pending.removeFirst(n); linesForProof[oldest.kind, default: 0] += 1
    if c.proven { provenLinesForProof += 1 } else { unprovenTimedForProof += 1 }
    lastLineImageForProof = ObjectIdentifier(c.image)
    print("PFK4 LATENCY ms=\(String(format: "%.1f", ms)) kind=\(oldest.kind.rawValue)"); fflush(stdout)
  }
  /// The excluded-frame summary (presented frames with no proven generation while writes were pending), then reset.
  /// Printed by the self-test at the end of each case and once when the app quits.
  static func printSummary() {
    print("PFK4 SKIPPED unproven=\(unproven)"); fflush(stdout); unproven = 0
  }
  /// Self-test only: a synthetic write of `generation` now (NA-PFK4-PROV known-answer cases).
  static func recordWriteForProof(generation: UInt64, kind: Kind) { record(generation: generation, time: ProcessInfo.processInfo.systemUptime, kind: kind) }
  /// Self-test only: forget earlier writes, candidates and counters (between cases).
  static func resetForProof() {
    pending = []; candidates = []; unproven = 0; writesForProof = [:]; linesForProof = [:]
    presentedForProof = 0; replacedForProof = 0; unprovenForProof = 0; lastLineImageForProof = nil
    presentedImagesForProof = []; replacedImagesForProof = []
  }
}
