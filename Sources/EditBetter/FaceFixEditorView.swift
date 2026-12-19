import AppKit
import EditBetterCore

// WO-09 L4b (Night B UI): the Blemish Fix editor (spot rows + per-spot strip), the Skin Smoothing editor and the ONE
// shared parameter panel all Night-B editors use. Nothing here builds an `EditOperation`: sliders and typed numbers go
// through the workspace's colour doors (`beginColor` / `colorSession` / `setColor`), spot rows apply a step-0 builder's
// operation through `host.faceApply`, arms go through `FaceColorMenu`'s arm doors.
// AppKit display-cycle overrides here (`layout`, `draw`, `isFlipped`) have NO side effects: no display marks, cursor
// rects, first responder, session cancel, status, `showSpots` or store lookup. The strip's column table is computed in
// `refresh` / on publish and only READ in `draw`.

/// SELFTEST HOOK: WO09L4SelfTest's recorded fail-firsts (the L1b `EB_BLEMISH_FAULT` pattern). `EB_L4B_FAULT=<name>[,…]`
/// plants one known product mistake per name so each L4B check proves it catches it; never set in production.
enum L4BFault {
  private static let names = Set((ProcessInfo.processInfo.environment["EB_L4B_FAULT"] ?? "").split(separator: ",").map(String.init))
  static func on(_ name: String) -> Bool { names.contains(name) }
  /// fault "out-alert" counts the alerts it would have shown (an outcome is never an alert).
  @MainActor static var alertsForChecks = 0
}

/// One `InspectorColorControl` per (title, path, range, default) row, wired exactly as `ColorCurvesPanel`'s Mix control:
/// drag = one colour session (previews, then one commit), double-click = reset to the default, typed number = one step.
/// Ranges are `FaceValidation`'s public bounds and defaults come off the payload's own init, never copied numbers.
@MainActor final class FaceParamPanel: NSView {
  struct Row { let title: String, path: String, range: ClosedRange<Double>, defaultValue: Double }
  weak var workspace: Workspace?
  let rows: [Row]
  private(set) var controls: [InspectorColorControl] = []
  private var shown: [String: String] = [:]
  private(set) var effect: Effect?
  private var items: [TimelineItem] = []
  var contentHeight: CGFloat { CGFloat(rows.count) * 22 }
  override var isFlipped: Bool { true }
  init(rows: [Row]) {
    self.rows = rows
    super.init(frame: .zero)
    for row in rows {
      let slider = ColorPreviewSlider(value: row.defaultValue, minValue: row.range.lowerBound, maxValue: row.range.upperBound, target: nil, action: nil)
      let field = ColorNumberField()
      field.identifier = NSUserInterfaceItemIdentifier(row.path); field.target = self; field.action = #selector(numberChanged(_:))
      let path = row.path
      slider.began = { [weak self] in self?.begin() }
      slider.changed = { [weak self, weak field] value in
        field?.stringValue = ColorControlValue.text(value); self?.workspace?.colorSession?.preview([path: .number(value)])
      }
      slider.ended = { [weak self] commit in self?.finish(commit) }
      slider.reset = { [weak self] in self?.set(path, row.defaultValue) }
      let control = InspectorColorControl(title: row.title, slider: slider, field: field, defaultValue: row.defaultValue)
      addSubview(control); controls.append(control)
    }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic face panel") }
  func control(_ path: String) -> InspectorColorControl? { rows.firstIndex { $0.path == path }.map { controls[$0] } }
  func refresh(effect: Effect, items: [TimelineItem]) {
    // A drag on this entry owns the controls until it ends (the curves panel rule).
    if let session = workspace?.colorSession, session.effect.id == effect.id, Set(session.items.map(\.id)) == Set(items.map(\.id)) { return }
    self.effect = effect; self.items = items
    let writable = workspace?.mutationsAllowed == true
    for (row, control) in zip(rows, controls) {
      let field = control.field
      if case .number(let value) = ColorInspectorActions.value(effect: effect, items: items, path: row.path) {
        field.stringValue = ColorControlValue.text(value); field.placeholderString = nil
        control.slider.actualValue = value; control.slider.doubleValue = value
      } else {
        field.stringValue = ""; field.placeholderString = "Mixed"
        if case .number(let first) = try? EffectPath.get(effect, path: row.path) { control.slider.actualValue = first; control.slider.doubleValue = first }
      }
      shown[row.path] = field.stringValue; field.resetEditTracking()
      field.isEnabled = writable; control.slider.isEnabled = writable
    }
  }
  override func layout() {
    super.layout()
    for (i, control) in controls.enumerated() { control.frame = NSRect(x: 0, y: CGFloat(i) * 22, width: bounds.width, height: 22) }
  }
  private func begin() { if let effect { workspace?.beginColor(effect: effect, items: items) } }
  private func finish(_ commit: Bool) {
    if let session = workspace?.colorSession { session.finish(commit: commit) } else { workspace?.root.inspector.refreshLUTSection() }
  }
  /// One step through the shared colour door; a value outside the control's bound is refused in plain words, unchanged.
  func set(_ path: String, _ value: Double) {
    let path = path == "detail" && L4BFault.on("skin-detail-edge") ? "edge" : path
    guard let effect, let w = workspace, let row = rows.first(where: { $0.path == path }) else { return }
    guard value.isFinite, row.range.contains(value) else {
      w.faceStatus(FaceColorMenu.plainText("out_of_bounds")); control(path)?.field.stringValue = shown[path] ?? ""; return
    }
    w.setColor(effect: effect, items: items, values: [path: .number(value)])
  }
  @objc private func numberChanged(_ sender: NSTextField) {
    guard let effect, let path = sender.identifier?.rawValue else { return }
    let current: Double?
    if case .number(let value) = ColorInspectorActions.value(effect: effect, items: items, path: path) { current = value } else { current = nil }
    if let value = ColorControlValue.editedNumber(sender.stringValue, displayed: shown[path] ?? "", current: current,
      didChange: (sender as? ColorNumberField)?.consumeEdit() == true) { set(path, value) }
  }
  func cancelInteraction() { for c in controls { c.cancelFieldScrub(); c.slider.cancelTracking() } }
}

// MARK: the per-spot strip (PL-L4B-10)

/// The strip's data: ONE `FaceResources.spotTrack` traversal and ONE `BlemishReport.make` on that same track per
/// complete request key, run off the main actor. Colours come from the track's per-frame categories (sampled exactly as
/// `BlemishReport` samples), counts and moments ONLY from the report.
enum SpotStrip {
  /// Column priority: grey (hidden, any reason) > yellow (predicted or held) > striped (not read yet) > green (tracked
  /// or forced), so a short lost moment never vanishes inside a wide column.
  enum Category: Int, Sendable, Comparable {
    case green = 0, striped = 1, yellow = 2, grey = 3
    static func < (a: Category, b: Category) -> Bool { a.rawValue < b.rawValue }
    var name: String { switch self { case .green: "green"; case .striped: "striped"; case .yellow: "yellow"; case .grey: "grey" } }
  }
  /// The COMPLETE key a published result must still match (r2 fold): item, entry, spot, spot recipe, range, generation.
  struct Request: Hashable, Sendable {
    var itemID: UUID, effectID: UUID, spotID: UUID
    var recipe: String
    var range: Range<Time>
    var frameDuration: Time
    var generation: UInt64
  }
  struct Model: Sendable {
    var request: Request
    var categories: [Category]
    var report: SpotReport
  }
  struct Column: Equatable, Sendable { var frames: Range<Int>; var state: Category; var first: Int }
  private static let lock = NSLock()
  nonisolated(unsafe) private static var traversals = 0, mainThreadTraversals = 0
  /// SELFTEST HOOK: WO09L4SelfTest (L4B-STRIP-C2) holds a finished traversal before it publishes; nil in production.
  nonisolated(unsafe) static var publishGateForChecks: (@Sendable (Request) async -> Void)?
  // SELFTEST HOOK: WO09L4SelfTest (L4B-STRIP-C2) reads and resets these counters; production never reads them.
  static var traversalCountForChecks: Int { get { lock.withLock { traversals } } set { lock.withLock { traversals = newValue } } }
  static var mainThreadTraversalCountForChecks: Int { get { lock.withLock { mainThreadTraversals } } set { lock.withLock { mainThreadTraversals = newValue } } }

  static func category(_ frame: SpotTrackFrame?) -> Category {
    guard let frame else { return .striped }
    switch frame.state { case .tracked, .forced: return .green; case .predicted, .held: return .yellow; case .hidden: return .grey }
  }
  /// One category per frame of `range` (end exclusive), each from the track frame nearest that frame within half a frame,
  /// the same samples `BlemishReport.make` counts.
  static func categories(track: SpotTrack, range: Range<Time>, frameDuration: Time) -> [Category] {
    guard frameDuration > .zero, range.upperBound > range.lowerBound else { return [] }
    let frames = track.frames.sorted { $0.time < $1.time }, half = MotionTime.seconds(frameDuration) / 2
    var cursor = 0, out = [Category](), t = range.lowerBound
    while t < range.upperBound, let next = try? t + frameDuration {
      while cursor + 1 < frames.count && frames[cursor + 1].time <= t { cursor += 1 }
      let near = [cursor, cursor + 1].filter { frames.indices.contains($0) }.map { frames[$0] }
        .min { abs(MotionTime.seconds($0.time) - MotionTime.seconds(t)) < abs(MotionTime.seconds($1.time) - MotionTime.seconds(t)) }
      out.append(category(near.flatMap { abs(MotionTime.seconds($0.time) - MotionTime.seconds(t)) <= half ? $0 : nil }))
      t = next
    }
    return out
  }
  /// The ONE traversal for `request` (called off the main actor).
  nonisolated static func compute(_ request: Request, resources: FaceResources) -> Model {
    lock.withLock { traversals += 1; if Thread.isMainThread { mainThreadTraversals += 1 } }
    var track = resources.spotTrack(itemID: request.itemID, effectID: request.effectID, spotID: request.spotID, range: request.range, frameDuration: request.frameDuration)
    // fault: a found-only walk (a lookup refusal's sample, radius 0 + gate 0, dropped instead of kept as hidden)
    if L4BFault.on("strip-drop-missing") { track.frames.removeAll { $0.state == .hidden && $0.gate == 0 && $0.radius == 0 } }
    var report = BlemishReport.make(track: track, range: request.range, frameDuration: request.frameDuration)
    if L4BFault.on("strip-own-runs") { report.weak = ownRuns(categories(track: track, range: request.range, frameDuration: request.frameDuration), request) }
    return Model(request: request, categories: categories(track: track, range: request.range, frameDuration: request.frameDuration), report: report)
  }
  /// fault "strip-own-runs": the strip counting its own yellow runs (every run weak) instead of the report's.
  private static func ownRuns(_ c: [Category], _ r: Request) -> [SpotMoment] {
    var out = [SpotMoment](), i = 0
    while i < c.count {
      guard c[i] == .yellow else { i += 1; continue }
      var j = i; while j < c.count && c[j] == .yellow { j += 1 }
      if let a = try? r.range.lowerBound + r.frameDuration * Int64(i), let b = try? r.range.lowerBound + r.frameDuration * Int64(j) { out.append(.init(range: a..<b, reason: "yellow")) }
      i = j
    }
    return out
  }
  /// W columns over N frames: column k covers [⌊kN/W⌋, ⌊(k+1)N/W⌋) (W ≤ N, so at least one frame); its state is the
  /// highest-priority category among its frames and `first` is the first frame carrying that state.
  static func columns(_ categories: [Category], count: Int) -> [Column] {
    let n = categories.count
    guard n > 0 else { return [] }
    let w = max(1, min(count, n))
    return (0..<w).map { k in
      let lo = k * n / w, hi = max(lo + 1, (k + 1) * n / w)
      let state = L4BFault.on("strip-first-frame") ? categories[lo] : categories[lo..<hi].max()!
      return Column(frames: lo..<hi, state: state, first: categories[lo..<hi].firstIndex(of: state)!)
    }
  }
  /// The one line under a strip ("" when there is nothing to report).
  static func summary(_ report: SpotReport) -> String {
    let guessed = report.weak.count, hidden = report.hiddenMoments.count
    guard guessed > 0 || hidden > 0 else { return "" }
    return "\(guessed) guessed moment\(guessed == 1 ? "" : "s"), \(hidden) hidden"
  }
  static let legend = "green tracked · yellow guessed · grey hidden · striped not read yet"
}

/// Draws a published column table and turns a click on a yellow or grey column into `clicked(firstFrame)`.
@MainActor final class SpotStripView: NSView {
  private(set) var columns: [SpotStrip.Column] = []
  var clicked: ((Int) -> Void)?
  override var isFlipped: Bool { true }
  func show(_ columns: [SpotStrip.Column]) { self.columns = columns; needsDisplay = true }
  /// The column under view x (nil outside the strip).
  func column(at x: CGFloat) -> SpotStrip.Column? {
    guard !columns.isEmpty, bounds.width > 0, x >= 0, x < bounds.width else { return nil }
    return columns[min(columns.count - 1, Int(x * CGFloat(columns.count) / bounds.width))]
  }
  /// The view x at the middle of column `k` (checks and the drive click there).
  func midX(ofColumn k: Int) -> CGFloat { (CGFloat(k) + 0.5) * bounds.width / CGFloat(max(1, columns.count)) }
  override func mouseDown(with event: NSEvent) { click(at: convert(event.locationInWindow, from: nil).x) }
  /// A yellow or grey column seeks to its first frame of that state; green and striped do nothing.
  func click(at x: CGFloat) {
    guard let column = column(at: x), column.state == .yellow || column.state == .grey else { return }
    clicked?(column.first)
  }
  override func draw(_ dirtyRect: NSRect) {
    let n = CGFloat(max(1, columns.count))
    for (k, column) in columns.enumerated() {
      let rect = NSRect(x: CGFloat(k) * bounds.width / n, y: 0, width: bounds.width / n + 0.5, height: bounds.height)
      switch column.state {
      case .green: NSColor.systemGreen.withAlphaComponent(0.8).setFill(); rect.fill()
      case .yellow: NSColor.systemYellow.setFill(); rect.fill()
      case .grey: NSColor.systemGray.setFill(); rect.fill()
      case .striped:
        NSColor(white: 0.25, alpha: 1).setFill(); rect.fill()
        NSColor(white: 0.45, alpha: 1).setStroke()
        let path = NSBezierPath(); var x = rect.minX - bounds.height
        while x < rect.maxX { path.move(to: CGPoint(x: x, y: bounds.height)); path.line(to: CGPoint(x: x + bounds.height, y: 0)); x += 4 }
        NSGraphicsContext.saveGraphicsState(); rect.clip(); path.stroke(); NSGraphicsContext.restoreGraphicsState()
      }
    }
  }
}

/// One spot: Enable, Radius and Feather (plane px, typed only), Delete, its strip and the report line.
@MainActor final class SpotRowView: NSView {
  let spotID: UUID
  let enabled = InspectorCheckbox(checkboxWithTitle: "", target: nil, action: nil)
  let name = NSTextField(labelWithString: "")
  let radius = ColorNumberField(), feather = ColorNumberField()
  private let radiusLabel = NSTextField(labelWithString: "Radius"), featherLabel = NSTextField(labelWithString: "Feather")
  let delete = NSButton(title: "Delete", target: nil, action: nil)
  let strip = SpotStripView(frame: .zero)
  let summary = NSTextField(labelWithString: "")
  var shownRadius = "", shownFeather = ""
  static let height: CGFloat = 70
  override var isFlipped: Bool { true }
  init(spotID: UUID) {
    self.spotID = spotID
    super.init(frame: .zero)
    InspectorStyle.label(name); InspectorStyle.label(radiusLabel); InspectorStyle.label(featherLabel); InspectorStyle.label(summary)
    InspectorStyle.field(radius); InspectorStyle.field(feather)
    summary.font = .systemFont(ofSize: 10); summary.textColor = InspectorStyle.unit
    delete.bezelStyle = .inline; delete.controlSize = .small;styleInspectorAction(delete)
    for v in [enabled, name, radiusLabel, radius, featherLabel, feather, delete, strip, summary] as [NSView] { addSubview(v) }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic spot row") }
  override func layout() {
    super.layout()
    let w = bounds.width
    enabled.frame = NSRect(x: 21, y: 2, width: 18, height: 18)
    name.frame = NSRect(x: 41, y: 3, width: max(20, w - 41 - 60), height: 16)
    delete.frame = NSRect(x: max(41, w - 60), y: 1, width: 56, height: 20)
    radiusLabel.frame = NSRect(x: 21, y: 25, width: 44, height: 16); radius.frame = NSRect(x: 66, y: 23, width: 54, height: 20)
    featherLabel.frame = NSRect(x: 128, y: 25, width: 50, height: 16); feather.frame = NSRect(x: 180, y: 23, width: 54, height: 20)
    strip.frame = NSRect(x: 21, y: 46, width: max(1, w - 27), height: 10)
    summary.frame = NSRect(x: 21, y: 56, width: max(20, w - 27), height: 14)
  }
}

/// The Blemish Fix (`.heal`) editor: Strength / Mix, Add Spot, one row per spot (in `HealParams.spots` order) with its
/// strip, a legend under the first strip, and the "made on another clip" line with Pick Face for a foreign target.
@MainActor final class BlemishFixEditorView: NSView {
  weak var workspace: Workspace?
  /// The face doors (production: the workspace).
  weak var host: (any FaceColorHost)?
  /// Moves the playhead (production: `Workspace.setPlayhead`).
  var seek: ((Time) -> Void)?
  var changeSource: any FaceDataChangeSource = FaceAnalysisQueue.shared
  let params = FaceParamPanel(rows: [
    .init(title: "Strength", path: "strength", range: FaceValidation.percentage, defaultValue: BlemishFixEditorView.defaults.strength),
    .init(title: "Mix", path: "mix", range: FaceValidation.percentage, defaultValue: BlemishFixEditorView.defaults.mix)])
  private static var defaults: HealParams { HealParams(target: FaceTarget(media: FaceMediaKey(fileSize: 0, modificationDate: .distantPast, duration: .zero), seeds: [])) }
  let addSpot = NSButton(title: "Add Spot", target: nil, action: nil)
  let legend = NSTextField(labelWithString: SpotStrip.legend)
  let foreign = NSTextField(wrappingLabelWithString: "This face fix was made on another clip: click a face to use it here")
  let pickFace = NSButton(title: "Pick Face", target: nil, action: nil)
  private(set) var rows: [SpotRowView] = []
  private(set) var effect: Effect?
  private(set) var items: [TimelineItem] = []
  /// The strip's request per spot, the published model per spot and the live detached tasks.
  private(set) var requests: [UUID: SpotStrip.Request] = [:]
  private(set) var models: [UUID: SpotStrip.Model] = [:]
  private var tasks: [UUID: Task<Void, Never>] = [:]
  private var spotKeys: [FaceAnalysisKey: UUID] = [:]
  /// The face-data generation each spot's strip was last read at (a change for THAT spot moves only its own key).
  private var spotGenerations: [UUID: UInt64] = [:]
  private var subscription: UUID?
  var liveTaskCountForChecks: Int { tasks.count }
  var subscribedForChecks: Bool { subscription != nil }
  /// The strip's column budget (W): the strip's width in points (never more than the frame count).
  var stripWidth: CGFloat { max(1, bounds.width - 27) }
  /// SELFTEST HOOK: WO09L4SelfTest pins W (300 for the short pattern, 240 for the 30-minute one); nil in production.
  var columnBudgetForChecks: Int?
  /// Before the first layout (zero width) the budget is 240 columns; draw scales any table to the strip's real width.
  private var columnBudget: Int { columnBudgetForChecks ?? (bounds.width > 28 ? Int(stripWidth) : 240) }
  var contentHeight: CGFloat {
    let top = params.contentHeight + 26 + (foreign.isHidden ? 0 : 48)
    return top + CGFloat(rows.count) * SpotRowView.height + (rows.isEmpty ? 0 : 16)
  }
  override var isFlipped: Bool { true }
  override init(frame: NSRect) {
    super.init(frame: frame)
    InspectorStyle.label(legend); legend.font = .systemFont(ofSize: 10); legend.textColor = InspectorStyle.unit
    InspectorStyle.label(foreign); foreign.textColor = .systemYellow
    for b in [addSpot, pickFace] { b.bezelStyle = .inline; b.controlSize = .small }
    for button in [addSpot,pickFace] { styleInspectorAction(button) }
    addSpot.target = self; addSpot.action = #selector(addSpotClicked)
    pickFace.target = self; pickFace.action = #selector(pickFaceClicked)
    for v in [params, addSpot, foreign, pickFace, legend] as [NSView] { addSubview(v) }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic blemish editor") }
  /// (item, entry) pairs this editor writes (the shared entry id on every selected piece).
  private var targets: [(TimelineItem, Effect)] {
    guard let effect else { return [] }
    return items.compactMap { item in item.effects.first { $0.id == effect.id }.map { (item, $0) } }
  }
  private func spots(_ e: Effect) -> [HealSpot] { if case .heal(let p) = e.payload { return p.spots }; return [] }

  func refresh(effect: Effect, items: [TimelineItem]) {
    self.effect = effect; self.items = items
    params.workspace = workspace; params.refresh(effect: effect, items: items)
    let writable = workspace?.mutationsAllowed == true
    addSpot.isEnabled = writable && items.count == 1
    // FM-08: a target made on other media says so and offers Pick Face.
    let first = targets.first
    var isForeign = false
    if let (item, entry) = first, case .heal(let p) = entry.payload, let project = host?.faceProject,
      case .asset(let clip) = item.content, let asset = project.assets.first(where: { $0.id == clip.assetID }) { isForeign = p.target.media != .of(asset) }
    foreign.isHidden = !isForeign; pickFace.isHidden = !isForeign; pickFace.isEnabled = writable
    // rows: the first piece's spot order; values Mixed where pieces differ (shared ids)
    let order = first.map { spots($0.1) } ?? []
    let previous = Dictionary(uniqueKeysWithValues: rows.map { ($0.spotID, $0) })
    for row in rows where !order.contains(where: { $0.id == row.spotID }) { row.removeFromSuperview() }
    rows = order.map { spot in
      let row = previous[spot.id] ?? makeRow(spot.id)
      let all = targets.compactMap { spots($0.1).first { $0.id == spot.id } }
      func common<T: Equatable>(_ f: (HealSpot) -> T) -> T? { let v = all.map(f); return v.allSatisfy { $0 == v.first } ? v.first : nil }
      row.name.stringValue = "Spot \((order.firstIndex { $0.id == spot.id } ?? 0) + 1)"
      let on = common(\.enabled)
      row.enabled.state = on == true ? .on : on == false ? .off : .mixed; row.enabled.allowsMixedState = on == nil
      for (field, value) in [(row.radius, common(\.radius)), (row.feather, common(\.feather))] {
        if let value { field.stringValue = ColorControlValue.text(value); field.placeholderString = nil } else { field.stringValue = ""; field.placeholderString = "Mixed" }
        field.resetEditTracking(); field.isEnabled = writable
      }
      row.shownRadius = row.radius.stringValue; row.shownFeather = row.feather.stringValue
      row.enabled.isEnabled = writable; row.delete.isEnabled = writable
      if row.superview == nil { addSubview(row) }
      return row
    }
    legend.isHidden = rows.isEmpty
    requestStrips()
    needsLayout = true
  }
  private func makeRow(_ id: UUID) -> SpotRowView {
    let row = SpotRowView(spotID: id)
    row.enabled.target = self; row.enabled.action = #selector(enableClicked(_:))
    row.radius.target = self; row.radius.action = #selector(radiusTyped(_:))
    row.feather.target = self; row.feather.action = #selector(featherTyped(_:))
    row.delete.target = self; row.delete.action = #selector(deleteClicked(_:))
    row.strip.clicked = { [weak self, weak row] frame in if let self, let row { self.stripClicked(spotID: row.spotID, frame: frame) } }
    return row
  }

  // MARK: strip requests (one traversal per changed complete key, off the main actor)
  /// The strip request for `spot` on the FIRST selected piece: its visible content range (frame-aligned start, end
  /// exclusive) at the clip's own frame duration, plus the spot recipe and the face-data generation it was read at.
  private func request(_ spot: HealSpot, generation: UInt64) -> SpotStrip.Request? {
    guard var (item, entry) = targets.first, let project = host?.faceProject, let sequence = try? Editor.current(project),
      let placement = MotionTime.placement(of: item.id, in: sequence) else { return nil }
    if L4BFault.on("strip-first-entry"), let firstHeal = item.effects.first(where: { if case .heal = $0.payload { return true }; return false }) { entry = firstHeal; item = targets[0].0 }
    let rate: FrameRate
    if case .asset(let clip) = item.content, let asset = project.assets.first(where: { $0.id == clip.assetID }) { rate = asset.frameRate ?? project.settings.frameRate } else { rate = project.settings.frameRate }
    guard let first = placement.content(at: placement.visibleStart), let start = try? rate.floor(first),
      let end = placement.content(at: placement.visibleEnd), end > start, let frameDuration = try? rate.frame else { return nil }
    struct Recipe: Encodable { var reference: SpotAnchor; var corrections: [SpotAnchor]; var radius: Double; var enabled: Bool }
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
    let recipe = (try? encoder.encode(Recipe(reference: spot.reference, corrections: spot.corrections, radius: spot.radius, enabled: spot.enabled))).map { String(decoding: $0, as: UTF8.self) } ?? ""
    let spotID = L4BFault.on("strip-first-entry") ? (spots(entry).first?.id ?? spot.id) : spot.id
    return .init(itemID: item.id, effectID: entry.id, spotID: spotID, recipe: recipe, range: start..<end, frameDuration: frameDuration,
      generation: L4BFault.on("strip-no-generation") ? 0 : generation)
  }
  /// Starts ONE traversal for every spot whose complete key changed; a cached key costs nothing. `refreshed` (a face-data
  /// change for those spots) re-reads them from a fresh store snapshot at its new generation.
  private func requestStrips(refreshed: Set<UUID> = []) {
    guard let host, let (item, entry) = targets.first else { teardownStrips(); return }
    var resources = host.faceResources
    if !refreshed.isEmpty, let store = FaceStoreRegistry.current { resources = resources.refreshing(from: store, force: true) }
    var keys: [FaceAnalysisKey: UUID] = [:]
    if case .heal(let heal) = entry.payload, let base = FacePrerequisites.frameKey(item: item, project: host.faceProject) {
      for spot in heal.spots { keys[.spot(FaceSpotKey(target: FaceTargetKey(frames: base, target: heal.target), spot: spot))] = spot.id }
    }
    spotKeys = keys
    let live = Set(spots(entry).map(\.id))
    for id in Array(requests.keys) where !live.contains(id) {
      requests[id] = nil; models[id] = nil; spotGenerations[id] = nil; tasks.removeValue(forKey: id)?.cancel()
    }
    for spot in spots(entry) {
      if refreshed.contains(spot.id) || spotGenerations[spot.id] == nil { spotGenerations[spot.id] = resources.generationID }
      guard let req = request(spot, generation: spotGenerations[spot.id]!) else { continue }
      if requests[spot.id] == req { continue }   // cache hit: same complete key
      requests[spot.id] = req
      tasks.removeValue(forKey: spot.id)?.cancel()
      if L4BFault.on("strip-sync") { publish(SpotStrip.compute(req, resources: resources)); continue }
      let snapshot = resources
      tasks[spot.id] = Task.detached(priority: .userInitiated) { [weak self] in
        let model = SpotStrip.compute(req, resources: snapshot)
        if let gate = SpotStrip.publishGateForChecks { await gate(req) }
        // fault "strip-no-range-guard" breaks the PROMISE (an obsolete range never publishes): both guards off, this
        // cancel check and publish's range compare (foreman ruling 10/16; guard 2 alone = LATER list, no user path).
        guard !Task.isCancelled || L4BFault.on("strip-no-range-guard") else { return }
        await MainActor.run { [weak self] in self?.publish(model) }
      }
    }
    if subscription == nil {
      subscription = changeSource.subscribe { [weak self] changes in self?.dataChanged(changes) }
    }
    for row in rows { applyModel(row) }
  }
  /// Publishes only when the result's COMPLETE request key is still the current one for that spot.
  private func publish(_ model: SpotStrip.Model) {
    let id = model.request.spotID
    if L4BFault.on("strip-no-range-guard") {
      guard var current = requests[id] else { return }
      current.range = model.request.range
      guard current == model.request else { return }
    } else { guard requests[id] == model.request else { return } }
    tasks[id] = nil
    models[id] = model
    if let row = rows.first(where: { $0.spotID == id }) { applyModel(row) }
  }
  private func applyModel(_ row: SpotRowView) {
    guard let model = models[row.spotID] else { row.strip.show([]); row.summary.stringValue = ""; return }
    row.strip.show(SpotStrip.columns(model.categories, count: columnBudget))
    row.summary.stringValue = SpotStrip.summary(model.report)
  }
  /// A face-data change for one of THIS entry's spots re-reads that spot (fresh store snapshot); any other key is ignored.
  private func dataChanged(_ changes: [FaceDataChange]) {
    let hit = Set(changes.compactMap { spotKeys[$0.key] })
    guard !hit.isEmpty else { return }
    requestStrips(refreshed: hit)
  }
  private func teardownStrips() {
    for task in tasks.values { task.cancel() }
    tasks.removeAll(); requests.removeAll(); models.removeAll(); spotKeys.removeAll(); spotGenerations.removeAll()
    if let subscription { changeSource.unsubscribe(subscription); self.subscription = nil }
  }
  /// Ends every task and the subscription (the editor is hidden or replaced).
  func teardown() { teardownStrips(); for row in rows { row.strip.show([]) } }
  override func viewWillMove(toSuperview newSuperview: NSView?) { super.viewWillMove(toSuperview: newSuperview); if newSuperview == nil { teardown() } }

  // MARK: actions
  private func row(_ sender: NSView) -> SpotRowView? { rows.first { sender.isDescendant(of: $0) } }
  /// One step through the step-0 builder (or its refusal in plain words); true when the step was applied.
  @discardableResult private func apply(_ build: (Set<UUID>, UUID, Project) throws -> EditOperation) -> Bool {
    guard let host, let effect else { return false }
    var ids = Set(targets.map(\.0.id))
    if L4BFault.on("heal-mixed-first"), let first = targets.first?.0.id { ids = [first] }
    do { try host.faceApply(try build(ids, effect.id, host.faceProject)); return true }
    catch { host.faceStatus(FaceColorMenu.plainText(String(describing: error))); return false }
  }
  @objc func enableClicked(_ sender: NSButton) {
    guard let row = row(sender) else { return }
    let on = sender.state != .off
    apply { try FaceEdits.setSpot(items: $0, effectID: $1, spotID: row.spotID, enabled: on, project: $2) }
  }
  /// A committed typed number = one step; unchanged text = nothing; a refusal puts the shown value back (the step's
  /// own refresh shows the stored value).
  private func typed(_ field: ColorNumberField, shown: String, current: Double?, write: (Double) -> Bool) {
    guard let value = ColorControlValue.editedNumber(field.stringValue, displayed: shown, current: current, didChange: field.consumeEdit()) else {
      field.stringValue = shown; return
    }
    if !write(value) { field.stringValue = shown }
  }
  private func current(_ spotID: UUID, _ f: (HealSpot) -> Double) -> Double? {
    let v = targets.compactMap { spots($0.1).first { $0.id == spotID }.map(f) }
    return v.allSatisfy { $0 == v.first } ? v.first : nil
  }
  @objc func radiusTyped(_ sender: NSTextField) {
    guard let row = row(sender) else { return }
    let spotID = L4BFault.on("heal-radius-index") ? (rows.first?.spotID ?? row.spotID) : row.spotID
    typed(row.radius, shown: row.shownRadius, current: current(row.spotID, \.radius)) { v in
      apply { try FaceEdits.setSpot(items: $0, effectID: $1, spotID: spotID, radius: v, project: $2) }
    }
  }
  @objc func featherTyped(_ sender: NSTextField) {
    guard let row = row(sender) else { return }
    typed(row.feather, shown: row.shownFeather, current: current(row.spotID, \.feather)) { v in
      apply { try FaceEdits.setSpot(items: $0, effectID: $1, spotID: row.spotID, feather: v, project: $2) }
    }
  }
  @objc func deleteClicked(_ sender: NSButton) {
    guard let row = row(sender) else { return }
    if L4BFault.on("heal-delete-disable") { apply { try FaceEdits.setSpot(items: $0, effectID: $1, spotID: row.spotID, enabled: false, project: $2) }; return }
    apply { try FaceEdits.removeSpot(items: $0, effectID: $1, spotID: row.spotID, project: $2) }
  }
  @objc func addSpotClicked() {
    guard let host, let effect, let item = items.first else { return }
    FaceColorMenu.armBlemish(item: item.id, effectID: effect.id, spotID: nil, host: host)
  }
  @objc func pickFaceClicked() {
    guard let host, let effect, let item = items.first else { return }
    FaceColorMenu.armPick(.face(item: item.id, effect: effect.id, mask: nil), host: host) { true }
  }
  /// A yellow / grey column: seek (TIMELINE time of that content frame), THEN arm a correction of this spot.
  func stripClicked(spotID: UUID, frame: Int) {
    // The DRAWN strip's own key: the click maps through the range the shown columns were computed for.
    guard let host, let req = models[spotID]?.request, let sequence = try? Editor.current(host.faceProject),
      let placement = MotionTime.placement(of: req.itemID, in: sequence),
      let content = try? req.range.lowerBound + req.frameDuration * Int64(frame), let time = placement.timeline(at: content) else { return }
    if L4BFault.on("strip-arm-first") { FaceColorMenu.armBlemish(item: req.itemID, effectID: req.effectID, spotID: spotID, host: host) }
    seek?(L4BFault.on("strip-seek-content") ? content : time)
    if !L4BFault.on("strip-arm-first") { FaceColorMenu.armBlemish(item: req.itemID, effectID: req.effectID, spotID: spotID, host: host) }
  }

  override func layout() {
    super.layout()
    let w = bounds.width
    params.frame = NSRect(x: 0, y: 0, width: w, height: params.contentHeight)
    var y = params.contentHeight + 2
    addSpot.frame = NSRect(x: 21, y: y, width: 90, height: 20); y += 24
    if !foreign.isHidden {
      foreign.frame = NSRect(x: 21, y: y, width: max(20, w - 27), height: 28); pickFace.frame = NSRect(x: 21, y: y + 28, width: 90, height: 20); y += 48
    }
    for (i, row) in rows.enumerated() {
      row.frame = NSRect(x: 0, y: y, width: w, height: SpotRowView.height); y += SpotRowView.height
      if i == 0 { legend.frame = NSRect(x: 21, y: y, width: max(20, w - 27), height: 14); y += 16 }
    }
  }
  func cancelInteraction() { params.cancelInteraction() }
}

/// The Skin Smoothing (`.skinSmooth`) editor: Amount, Detail, Edge, Mix and Pick Face.
@MainActor final class SkinSmoothEditorView: NSView {
  weak var workspace: Workspace?
  weak var host: (any FaceColorHost)?
  private static var defaults: SkinSmoothParams { SkinSmoothParams(target: FaceTarget(media: FaceMediaKey(fileSize: 0, modificationDate: .distantPast, duration: .zero), seeds: [])) }
  let params = FaceParamPanel(rows: [
    .init(title: "Amount", path: "amount", range: FaceValidation.percentage, defaultValue: SkinSmoothEditorView.defaults.amount),
    .init(title: "Detail", path: "detail", range: FaceValidation.healDetail, defaultValue: SkinSmoothEditorView.defaults.detail),
    .init(title: "Edge", path: "edge", range: FaceValidation.healEdge, defaultValue: SkinSmoothEditorView.defaults.edge),
    .init(title: "Mix", path: "mix", range: FaceValidation.percentage, defaultValue: SkinSmoothEditorView.defaults.mix)])
  let pickFace = NSButton(title: "Pick Face", target: nil, action: nil)
  private(set) var effect: Effect?
  private var items: [TimelineItem] = []
  var contentHeight: CGFloat { params.contentHeight + 26 }
  override var isFlipped: Bool { true }
  override init(frame: NSRect) {
    super.init(frame: frame)
    pickFace.bezelStyle = .inline; pickFace.controlSize = .small; pickFace.target = self; pickFace.action = #selector(pickFaceClicked)
    addSubview(params); addSubview(pickFace)
  }
  required init?(coder: NSCoder) { fatalError("Programmatic skin editor") }
  func refresh(effect: Effect, items: [TimelineItem]) {
    self.effect = effect; self.items = items
    params.workspace = workspace; params.refresh(effect: effect, items: items)
    pickFace.isEnabled = workspace?.mutationsAllowed == true && items.count == 1
  }
  @objc func pickFaceClicked() {
    guard let host, var effect, let item = items.first else { return }
    if L4BFault.on("skin-pick-first"), let first = item.effects.first { effect = first }
    FaceColorMenu.armPick(.face(item: item.id, effect: effect.id, mask: nil), host: host) { true }
  }
  override func layout() {
    super.layout()
    params.frame = NSRect(x: 0, y: 0, width: bounds.width, height: params.contentHeight)
    pickFace.frame = NSRect(x: 21, y: params.contentHeight + 2, width: 90, height: 20)
  }
  func cancelInteraction() { params.cancelInteraction() }
}
