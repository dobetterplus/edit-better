import AppKit
import EditBetterCore

/// WO-09 L4a (IN-04, FM-08): the face view under the effects list, shown only for a clip that holds a face fix. Line 1
/// is how far Edit Better has read the clip; under it one prompt per face target that needs Chris: frames where the face
/// was not confirmed ("click the face to continue") or a fix made on another clip ("click a face to use it here").
/// Every time printed or sought is TIMELINE time; face data is looked up in the clip's CONTENT time (PL-L4-25).
@MainActor final class FaceInspectorStatus: NSView {
  enum PromptKind: Equatable { case missing(contentStart: Time), otherMedia }
  struct Prompt: Equatable {
    var itemID: UUID, effectID: UUID, maskID: UUID?
    var kind: PromptKind
    var text: String, owner: String
  }
  static let noteText = "Thumbnails show clips without face fixes."
  static let otherMediaText = "This face fix was made on another clip: click a face to use it here"
  /// Production: the workspace. Checks: a recording fake. Weak: the workspace owns this view through its inspector (F4).
  weak var host: (any FaceColorHost)?
  /// Called when `contentHeight` changes outside the inspector's own refresh (a face-data event): the inspector lays out
  /// again so this view's frame and the scroll height fit the new prompts (F1). Production: InspectorView's mount.
  var onHeightChange: (() -> Void)?
  /// Moves the playhead (production: `Workspace.setPlayhead`).
  var seek: ((Time) -> Void)?
  /// Injectable for checks; production reads lane 1's queue.
  var statusProvider: (FaceAnalysisKey) -> FaceAnalysisStatus = { FaceAnalysisQueue.shared.status(key: $0) }
  var changeSource: any FaceDataChangeSource = FaceAnalysisQueue.shared
  /// W6: durable teeth coverage of a clip's content range (production: the queue's landed coverage). Injectable for checks.
  var teethCoverageProvider: (FaceFrameKey, FaceRange) -> Double? = { FaceAnalysisQueue.shared.teethCoverage(frames: $0, range: $1) }
  private var subscription: UUID?
  let statusLine = NSTextField(labelWithString: ""), retry = NSButton(title: "Retry", target: nil, action: nil)
  let note = NSTextField(labelWithString: noteText)
  private(set) var prompts: [Prompt] = []
  private var promptViews: [(owner: NSTextField, text: NSTextField, button: NSButton)] = []
  private(set) var shownItems: [UUID] = []
  private var lastStatusText: String?
  // TI1027-C: separate from the progress/footer owned by TI1027-A.
  private let teethReaderNote=NSTextField(wrappingLabelWithString:"")
  private var deliveredTeethReaderNote: String?
  private var teethReaderNoteHeight: CGFloat {teethReaderNote.isHidden ? 0 : 54}
  override var isFlipped: Bool { true }
  override init(frame: NSRect) {
    super.init(frame: frame)
    for label in [statusLine, note] { InspectorStyle.label(label) }
    note.font = .systemFont(ofSize: 10); note.textColor = InspectorStyle.unit
    retry.bezelStyle = .inline; retry.controlSize = .small; retry.target = self; retry.action = #selector(retryClicked)
    for v in [statusLine, retry, note] as [NSView] { addSubview(v) }
    isHidden = true
    configureTeethReaderNote()
  }
  required init?(coder: NSCoder) { fatalError("Programmatic face status") }
  isolated deinit { if let subscription { changeSource.unsubscribe(subscription) } }

  // MARK: pure text
  /// IN-04: a clip still being read never shows 100 %; 100 is "Face: done".
  nonisolated static func line(_ s: FaceAnalysisStatus?) -> String? {
    switch s {
    case nil: return nil
    case .queued?: return "Face: waiting to read…"
    case .running(let progress)?: return "Face: reading your clip (\(min(99, Int((progress * 100).rounded(.down)))) %)"
    case .skimming?: return "Face: reading frames as you skim"
    case .noneFound?: return "Face: no face found in this clip"
    case .done?: return "Face: done"
    // Lean fix 11/29: say WHY it failed instead of a bare "reading failed".
    case .failed(let reason)?: return reason.hasPrefix("teeth reader unavailable") ? "Face: "+reason : "Face: reading failed (\(reason.count > 90 ? String(reason.prefix(90))+"…" : reason))"
    }
  }
  /// W6: teeth reading's own line, on the face view (Video and Color tabs) and the pending click's notice. Floored and
  /// capped at 99: 100 is only ever shown as the existing "Face: done".
  nonisolated static func teethLine(_ fraction: Double, whitening: Bool = true) -> String {
    "\(whitening ? "Reading teeth" : "Reading the clip")… \(min(99, max(0, Int((fraction * 100).rounded(.down))))) %"
  }
  /// Whole seconds, floored: M:SS under an hour, H:MM:SS from an hour.
  nonisolated static func clock(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.rounded(.down)))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
  }
  nonisolated static func missingText(from start: Double, to last: Double) -> String {
    "Face not confirmed from \(clock(start)) to \(clock(last)): click the face to continue"
  }

  // MARK: refresh (the only place text is set)
  /// The face targets on `item`, one per target (the first entry / mask holding it).
  static func targets(_ item: TimelineItem) -> [(effect: Effect, mask: EffectMask?, target: FaceTarget)] {
    var result: [(effect: Effect, mask: EffectMask?, target: FaceTarget)] = []
    func add(_ e: Effect, _ m: EffectMask?, _ t: FaceTarget) { if !result.contains(where: { $0.target == t }) { result.append((e, m, t)) } }
    for effect in item.effects {
      for mask in effect.masks?.masks ?? [] where mask.enabled { if case .face(let p) = mask.shape { add(effect, mask, p.target) } }
      switch effect.payload {
      case .heal(let p): add(effect, nil, p.target)
      case .skinSmooth(let p): add(effect, nil, p.target)
      case .whitenTeeth(let p): add(effect,nil,p.target)
      case .matchColor(let p): if p.region == .face, let t = p.sourceTarget { add(effect, nil, t) }
      default: break
      }
    }
    return result
  }
  var hasFaceFix: Bool { !shownItems.isEmpty }
  var contentHeight: CGFloat { !hasFaceFix ? 0 : 4 + (statusLine.stringValue.isEmpty ? 0 : 24) + 18 + CGFloat(prompts.count) * 72 + 4 + teethReaderNoteHeight }
  /// `items`: the inspector's selected items. Hidden (height 0) when none holds a face fix.
  func refresh(items ids: [UUID]) {
    guard let host, let sequence = try? Editor.current(host.faceProject) else { show([], status: nil); return }
    let project = host.faceProject
    let items = ids.compactMap { TimelineAccess.item($0, in: sequence) }.filter { !Self.targets($0).isEmpty }
    var list: [Prompt] = []
    let faces = Self.liveForChecks ? Self.liveResources(project, items: items, sequence: sequence) : host.faceResources
    for item in items {
      guard case .asset(let clip) = item.content, let asset = project.assets.first(where: { $0.id == clip.assetID }),
        let placement = MotionTime.placement(of: item.id, in: sequence) else { continue }
      let media = FaceMediaKey.of(asset), rate = asset.frameRate ?? project.settings.frameRate
      let d = Double(rate.denominator) / Double(rate.numerator)
      for (effect, mask, target) in Self.targets(item) {
        var owner = effect.name
        if let mask { if case .face(let p) = mask.shape { owner = FaceColorMenu.regionTitle(p.region) + " mask on " + owner } else { owner = mask.name + " on " + owner } }
        guard target.media == media else {
          list.append(Prompt(itemID: item.id, effectID: effect.id, maskID: mask?.id, kind: .otherMedia, text: Self.otherMediaText, owner: owner)); continue
        }
        guard let first = placement.content(at: placement.visibleStart), let start = try? rate.floor(first),
          let end = placement.content(at: placement.visibleEnd), end > start else { continue }
        // Chris 11/30: stretches with no face on screen (his title open, cards) need no click; only warn where a face
        // IS on screen but couldn't be confirmed as his.
        for gap in faces.missingMoments(itemID: item.id, target: target, range: FaceRange(start: start, end: end), frameDuration: d) where gap.reason != FaceMissingReason.notDetected.rawValue
          && MotionTime.seconds(gap.range.end) - MotionTime.seconds(gap.range.start) >= 0.5 {  // and no nag for a blip under half a second (a fade/transition)
          guard let last = try? gap.range.end - rate.frame, let a = placement.timeline(at: gap.range.start), let b = placement.timeline(at: last) else { continue }
          list.append(Prompt(itemID: item.id, effectID: effect.id, maskID: mask?.id, kind: .missing(contentStart: gap.range.start),
            text: Self.missingText(from: MotionTime.seconds(a), to: MotionTime.seconds(b)), owner: owner))
        }
      }
    }
    var status: FaceAnalysisStatus?,teeth: Double?
    if let item=items.first,let key=FacePrerequisites.frameKey(item:item,project:project) {
      // Normal FCP route: a clip whose only face fix is Whiten Teeth has no face reading to report.
      status=Self.liveForChecks ? .running(0.42) : (FacePrerequisites.faceTargets(item).isEmpty ? nil : statusProvider(.frames(key)))
      if !Self.liveForChecks {
        for demand in FacePrerequisites.ranges(for:item,project:project) {
          guard case .teeth=demand.key else {continue}
          let reading=statusProvider(demand.key)
          switch reading {case .queued,.running,.failed:status=reading;default:break}
          // W6: while the clip's teeth are still being read, say so with the clip's real landed share.
          if case .failed = reading {} else if let bounds=try? MotionTime.contentBounds(of:item),
            let covered=teethCoverageProvider(key,FaceRange(start:bounds.lowerBound,end:bounds.upperBound)),covered < 1 { teeth=covered }
        }
      }
    }
    shownItems = items.map(\.id)
    let whitening=items.first?.effects.contains { if case .whitenTeeth=$0.payload { return $0.enabled }; return false } == true
    show(list, status: status, teeth: teeth, whitening: whitening)
    refreshTeethReaderNote(items:items,project:project)
  }
  private func show(_ list: [Prompt], status: FaceAnalysisStatus?, teeth: Double? = nil, whitening: Bool = true) {
    let oldHeight = contentHeight, shown = !shownItems.isEmpty, wasHidden = isHidden
    isHidden = !shown
    if shown, subscription == nil { subscription = changeSource.subscribe { [weak self] _ in self?.dataChanged() } }
    if !shown { teardown() }
    let text = shown ? teeth.map { Self.teethLine($0, whitening: whitening) } ?? Self.line(status) : nil
    statusLine.stringValue = text ?? ""
    retry.isHidden = !(shown && { if case .failed? = status { return true }; return false }())
    note.isHidden = !shown
    prompts = shown ? list : []
    for row in promptViews { row.owner.removeFromSuperview(); row.text.removeFromSuperview(); row.button.removeFromSuperview() }
    promptViews = prompts.enumerated().map { index, prompt in
      let owner = NSTextField(labelWithString: prompt.owner), label = NSTextField(wrappingLabelWithString: prompt.text)
      InspectorStyle.label(owner); InspectorStyle.label(label); owner.font = .systemFont(ofSize: 10); owner.textColor = InspectorStyle.unit
      label.textColor = .systemYellow
      label.lineBreakMode = .byWordWrapping; label.maximumNumberOfLines = 2   // the whole sentence on two lines (fix 1 drive: it was cut)
      let button = NSButton(title: prompt.kind == .otherMedia ? "Pick a Face" : "Go There and Pick Face", target: self, action: #selector(promptClicked(_:)))
      button.bezelStyle = .inline; button.controlSize = .small; button.tag = index
      button.isEnabled = host?.facePreviewGateOpen != false
      for v in [owner, label, button] as [NSView] { addSubview(v) }
      return (owner, label, button)
    }
    // The teeth line stays on this view: the footer keeps the click's outcome ("Whiten Teeth added").
    if let text, text != lastStatusText, teeth == nil { host?.faceStatus(text) }
    lastStatusText = text
    needsLayout = true
    // The inspector decides where this shows (Video under the effects list, Color under the editors, W6): a refresh that
    // un-hid it re-runs that layout, so a face-data event never leaves the lines drawn over other controls.
    if contentHeight != oldHeight || (isHidden != wasHidden && !L4BFault.on("face-status-stray")) { onHeightChange?() }
  }
  private func dataChanged() { refresh(items: shownItems) }
  /// Removes the face-data subscription (the view hides, or the inspector goes away).
  func teardown() { if let subscription { changeSource.unsubscribe(subscription); self.subscription = nil } }
  override func viewWillMove(toSuperview newSuperview: NSView?) { super.viewWillMove(toSuperview: newSuperview); if newSuperview == nil { teardown() } }
  override func layout() {
    super.layout()
    let w = bounds.width
    var y: CGFloat = 4
    if !statusLine.stringValue.isEmpty {
      statusLine.frame = NSRect(x: 21, y: y + 2, width: max(20, w - 21 - 70), height: 18)
      retry.frame = NSRect(x: w - 66, y: y, width: 60, height: 22)
      y += 24
    }
    note.frame = NSRect(x: 21, y: y, width: max(20, w - 27), height: 16); y += 18
    for row in promptViews {
      row.owner.frame = NSRect(x: 21, y: y, width: max(20, w - 27), height: 16)
      row.text.frame = NSRect(x: 21, y: y + 16, width: max(20, w - 27), height: 30)
      row.button.frame = NSRect(x: 21, y: y + 47, width: min(200, max(60, w - 27)), height: 22)
      y += 72
    }
    teethReaderNote.frame=NSRect(x:21,y:y,width:max(20,w-27),height:teethReaderNoteHeight)
  }

  // MARK: TI1027-C fallback delivery (kept outside the progress/tab implementation)
  private func configureTeethReaderNote() {
    InspectorStyle.label(teethReaderNote)
    teethReaderNote.font = .systemFont(ofSize:11)
    teethReaderNote.textColor = InspectorStyle.unit
    teethReaderNote.lineBreakMode = .byWordWrapping
    teethReaderNote.maximumNumberOfLines=4
    teethReaderNote.isHidden=true
    addSubview(teethReaderNote)
  }
  private func refreshTeethReaderNote(items: [TimelineItem],project: Project) {
    let oldHeight=contentHeight,text=FaceColorMenu.teethReaderNote(items:items,project:project)
    teethReaderNote.stringValue=text ?? ""
    teethReaderNote.isHidden=text == nil || L4BFault.on("pmatte-hide-note")
    if let text,text != deliveredTeethReaderNote {host?.faceStatus(text);deliveredTeethReaderNote=text}
    needsLayout=true
    if contentHeight != oldHeight {onHeightChange?()}
  }

  /// SELFTEST HOOK: EB_WO09L4_LIVE=1, set only by this lane's real-window drive (IN-C1 captures): lanes 1-2 are not built,
  /// so the view shows a mid-read status and an injected MISSING range (content frames +60…+119 of each visible range)
  /// on every face target it lists. Never set in production.
  private static let liveForChecks = ProcessInfo.processInfo.environment["EB_WO09L4_LIVE"] == "1"
  private static func liveResources(_ project: Project, items: [TimelineItem], sequence: EditBetterCore.Sequence) -> FaceResources {
    let store = InMemoryFaceStore()
    for item in items {
      guard case .asset(let clip) = item.content, let asset = project.assets.first(where: { $0.id == clip.assetID }),
        let base = FacePrerequisites.frameKey(item: item, project: project), let placement = MotionTime.placement(of: item.id, in: sequence),
        let start = placement.content(at: placement.visibleStart), let end = placement.content(at: placement.visibleEnd) else { continue }
      let rate = asset.frameRate ?? project.settings.frameRate
      guard let first = try? rate.floor(start) else { continue }
      for (_, _, target) in targets(item) {
        let key = FaceTargetKey(frames: base, target: target)
        var n: Int64 = 0
        while let t = try? first + rate.time(n), t < end {
          let lookup: FaceLookup = (60..<120).contains(n) ? .missing(FaceMissingReason.notConfirmed.rawValue)
            : .found(FaceFrame(time: t, box: target.seeds.first?.box ?? [0, 0, 1, 1], landmarks: FaceLandmarks()))
          store.put(lookup, key: key, at: t); n += 1
        }
      }
    }
    return FaceResources.capture(project, store: store)
  }

  // MARK: actions
  /// The prompt's OWN item (never the current selection), looked up when clicked.
  @objc func promptClicked(_ sender: NSButton) {
    guard let host, prompts.indices.contains(sender.tag) else { return }
    let prompt = prompts[sender.tag]
    switch prompt.kind {
    case .otherMedia:
      host.faceArmPick(.face(item: prompt.itemID, effect: prompt.effectID, mask: prompt.maskID))
    case .missing(let contentStart):
      guard let sequence = try? Editor.current(host.faceProject), let placement = MotionTime.placement(of: prompt.itemID, in: sequence),
        let time = placement.timeline(at: contentStart) else { return }
      seek?(time)
      host.faceArmPick(.continueFace(item: prompt.itemID, effect: prompt.effectID, mask: prompt.maskID))
    }
  }
  @objc func retryClicked() {
    guard let host, !shownItems.isEmpty else { return }
    let ids = Set(shownItems)
    Task { @MainActor in
      let reply = await host.faceService(.analyzeFaces(items: ids, from: nil))
      if let message = LUTSheets.SaveLUTSheet.errorMessage(reply) { host.faceStatus(FaceColorMenu.plainText(message)) }
    }
  }
}
