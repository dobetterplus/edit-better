import AppKit
import EditBetterCore

// M6: lane 2 docks this view; only host and refresh() form the public integration surface.
@MainActor final class AnimationEditorView: NSView {
  weak var host: MotionHost? { didSet { refresh(); watchSelection() } }
  private struct RefreshIdentity: Equatable {
    let selection: Set<UUID>, document: UInt64, revision: UInt64, sequence: [UUID], underPlayhead: Bool
  }
  private var refreshedIdentity: RefreshIdentity?
  private var selectionWatch: Task<Void, Never>?
  private func identity() -> RefreshIdentity? {
    guard let host else { return nil }
    let seq = try? Editor.current(host.motionProject)
    let under = host.motionSelection.contains { id in
      seq.flatMap { MotionTime.placement(of: id, in: $0) }?.contains(host.motionPlayhead) ?? false
    }
    return RefreshIdentity(selection: host.motionSelection, document: host.documentGeneration,
      revision: host.editRevision, sequence: host.motionSequencePath, underPlayhead: under)
  }
  private func synchronizeSelection() {
    if identity() != refreshedIdentity { selected = nil; contextKey = nil; refresh() }
  }
  // Timeline selection invalidation does not post a viewport notification. Watch only while
  // the strip is visible; draw/input also synchronize, so an old glyph cannot edit another clip.
  private func watchSelection() {
    selectionWatch?.cancel(); selectionWatch = nil
    guard !isHidden, window != nil, host != nil else { return }
    selectionWatch = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(16))
        guard !Task.isCancelled, let self else { return }
        self.synchronizeSelection()
      }
    }
  }
  override var isHidden: Bool { didSet { watchSelection() } }

  private weak var timeline: NSView?
  private var observer: NSObjectProtocol?
  private let add = NSPopUpButton(frame: .zero, pullsDown: true)
  private var rowScroll: CGFloat = 0
  private let header: CGFloat = 26
  private var rowHeight: CGFloat { max(54, min(82, bounds.height - header)) }
  private struct Row {
    let name: String, tracks: [KeyTrack]
  }
  private struct Drawing {
    let path: MotionPath, track: KeyTrack, geometry: MotionCurveGeometry
    let samples: [(Time, Double)]
  }
  private struct KeyHit {
    let drawing: Drawing, index: Int, point: CGPoint, hidden: Bool
  }
  private struct HandleHit {
    let key: KeyHit, incoming: Bool, point: CGPoint
  }
  private struct Drag {
    let session: MotionEditSession, key: KeyHit, incoming: Bool?
    let placement: MotionTime.Placement, pointerOffset: CGPoint
  }
  private var rows: [Row] = [], drawings: [Drawing] = []
  private var keys: [KeyHit] = [], handles: [HandleHit] = []
  private var drag: Drag?
  /// AF-05: a video fade handle drag on the Opacity row. The strip previews the fade live through `KitPreviewStore`
  /// (the session) and the ONE undo step lands on release; Esc cancels.
  private struct FadeDrag {
    let session: KitEditSession, head: Bool, start: Fade?, duration: Time, startX: CGFloat
    var preview: Fade?
  }
  private var fadeDrag: FadeDrag?
  private struct FadeHandleHit { let head: Bool, point: CGPoint, hit: CGRect, row: CGRect, extent: CGFloat, fade: Fade? }
  private var fadeHandles: [FadeHandleHit] = []
  private var selected: (MotionPath, Time)?
  private var contextKey: KeyHit?
  private var baselineItem: TimelineItem?
  private var placement: MotionTime.Placement?
  private var geometryDirty = true
  private var rangeCache = MotionCurveRangeCache()
  // SELFTEST HOOK: MotionSelfTest
  private var reviewFrameSamples = false
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { true }

  override init(frame: NSRect) {
    super.init(frame: frame)
    add.target = self; add.action = #selector(addPath(_:)); add.font = .systemFont(ofSize: 11)
    addSubview(add)
    observer = NotificationCenter.default.addObserver(forName: .editBetterTimelineViewportChanged,
      object: nil, queue: .main) { [weak self] notification in
      let view = notification.object as? NSView
      MainActor.assumeIsolated {
        if let view { self?.timeline = view }
        self?.refresh()
      }
    }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic animation editor") }
  override func layout() {
    super.layout()
    add.frame = CGRect(x: max(0, bounds.width - 130), y: 2, width: 124, height: 22)
    geometryDirty = true; needsDisplay = true
  }
  func refresh() {
    defer { refreshedIdentity = identity() }
    guard let host, let seq = try? Editor.current(host.motionProject) else { clear(); return }
    let ids = host.motionSelection.filter {
      MotionModel.find($0, in: seq).map { MotionModel.isPicture($0, in: host.motionProject) } ?? false
    }
    guard ids.count == 1, let id = ids.first, let item = MotionModel.find(id, in: seq),
      let p = MotionTime.placement(of: id, in: seq),
      p.contains(host.motionPlayhead) else {
      drag?.session.cancel(reason: "Animation drag cancelled: select one picture clip under the playhead.")
      clear(); return
    }
    if let drag, id != baselineItem?.id || host.motionPlayhead != dragTime || drag.session.isStale {
      drag.session.cancel(reason: "Animation drag cancelled: the selection, playhead or project changed.")
    }
    if let fade = fadeDrag, fade.session.isStale || baselineItem?.id != id {
      fade.session.cancel(reason: "Fade drag cancelled: the selection or project changed.")
    }
    if baselineItem?.id != item.id { selected = nil; contextKey = nil }
    baselineItem = item; placement = p
    let preview = MotionPreviewStore.shared.state(itemID: id)
    var display = item
    if let preview { MotionModel.apply(preview, to: &display) }
    let groups: [(String, [MotionPath])] = [
      ("Position · X / Y px", [.positionX, .positionY]), ("Scale · X / Y %", [.scaleX, .scaleY]),
      ("Rotation · °", [.rotation]), ("Crop Left · px", [.cropLeft]), ("Crop Right · px", [.cropRight]),
      ("Crop Top · px", [.cropTop]), ("Crop Bottom · px", [.cropBottom]), ("Opacity · %", [.opacity])]
    rows = groups.compactMap { name, paths in
      let tracks = paths.compactMap { MotionModel.track($0, in: display) }
      return tracks.isEmpty ? nil : Row(name: name, tracks: tracks)
    }
    rowScroll = min(rowScroll, max(0, CGFloat(rows.count) * rowHeight - max(0, bounds.height - header)))
    add.removeAllItems(); add.addItem(withTitle: "Add Animation…")
    for path in MotionPath.allCases where MotionModel.track(path, in: item) == nil {
      add.addItem(withTitle: path.title + " · " + path.unit.rawValue)
      add.lastItem?.representedObject = path.rawValue
    }
    add.isEnabled = add.numberOfItems > 1
    // The notification is the normal source; this read-only fallback covers opening the strip
    // before the next viewport notification.
    if timeline == nil { timeline = (host as? Workspace)?.root.timeline }
    // Preview ticks keep the committed range under the hand; viewport/layout refreshes reuse it.
    rangeCache.update(item: item, placement: p,
      picture: MotionModel.fittedPicture(item, in: host.motionProject), rate: host.motionProject.settings.frameRate)
    geometryDirty = true; needsDisplay = true
  }
  private var dragTime: Time?
  private func clear() {
    fadeDrag?.session.cancel(reason: "Fade drag cancelled: select one picture clip under the playhead.")
    baselineItem = nil; placement = nil; rows = []; drawings = []; keys = []; handles = []; fadeHandles = []
    add.isEnabled = false; geometryDirty = true; needsDisplay = true
  }
  private func axis(row: CGRect, minimum: Double, maximum: Double) -> MotionCurveGeometry? {
    guard let host, let layout = host.timelineLayout, let timeline, layout.zoom > 0 else { return nil }
    // layout uses scroll .zero: its coordinates belong to the TimelineView document.
    let origin = convert(CGPoint(x: layout.x(.zero), y: 0), from: timeline).x
    let perSecond = Double(layout.zoom) * Double(layout.rate.numerator) / Double(layout.rate.denominator)
    return MotionCurveGeometry(pixelsPerSecond: perSecond, originX: origin, row: row, minimum: minimum, maximum: maximum)
  }
  private func prepare() {
    synchronizeSelection()
    guard geometryDirty else { return }; geometryDirty = false
    drawings = []; keys = []; handles = []; fadeHandles = []
    guard let host, var item = baselineItem, let placement else { return }
    if let state = MotionPreviewStore.shared.state(itemID: item.id) { MotionModel.apply(state, to: &item) }
    let picture = MotionModel.fittedPicture(item, in: host.motionProject), rate = host.motionProject.settings.frameRate
    for (rowIndex, row) in rows.enumerated() {
      let box = CGRect(x: 0, y: header + CGFloat(rowIndex) * rowHeight - rowScroll + 22,
        width: bounds.width, height: rowHeight - 32)
      guard box.maxY >= header, box.minY <= bounds.maxY else { continue }
      // All preview owners use committed ranges; preview samples still draw the pending curve.
      for track in row.tracks {
        let rangeItem = baselineItem!
        let range = try? rangeCache.range(path: track.path, item: rangeItem, placement: placement,
          picture: picture, rate: rate)
        let lo = range?.minimum ?? track.keys.map(\.value).min() ?? 0
        let hi = range?.maximum ?? track.keys.map(\.value).max() ?? 1
        guard let g = axis(row: box, minimum: lo, maximum: hi),
          let left = try? g.time(Double(bounds.minX), rate: rate),
          let right = try? g.time(Double(bounds.maxX), rate: rate) else { continue }
        let frame = (try? rate.time(1)) ?? .zero
        let from = (try? left - frame) ?? left, to = (try? right + frame) ?? right
        let samples = reviewFrameSamples
          ? ((try? MotionCurveGeometry.samples(item: item, path: track.path, placement: placement,
              picture: picture, rate: rate, from: from, to: to)) ?? [])
          : pixelSamples(item: item, track: track, placement: placement,
              picture: picture, rate: rate, from: from, to: to, geometry: g)
        let d = Drawing(path: track.path, track: track, geometry: g, samples: samples)
        drawings.append(d)
        if track.path == .opacity { appendFadeHandles(for: d, item: item, placement: placement) }
        for (i, key) in track.keys.enumerated() {
          guard let time = placement.timeline(at: key.time) else { continue }
          let point = g.point(time: time, value: key.value)
          guard point.x >= bounds.minX - 32, point.x <= bounds.maxX + 32 else { continue }
          let hit = KeyHit(drawing: d, index: i, point: point,
            hidden: time < placement.visibleStart || time > placement.visibleEnd)
          keys.append(hit)
          if selected?.0 == track.path && selected?.1 == key.time {
            let slopes = MotionEval.slopes(track.keys, at: i)
            for incoming in [true, false] {
              // An incoming handle belongs to the preceding segment; a Linear/Hold segment
              // has no Hermite slope to drag. Smooth in the context menu enables its handles.
              if incoming && (i == 0 || track.keys[i - 1].interp != .smooth) { continue }
              if !incoming && (i + 1 == track.keys.count || key.interp != .smooth) { continue }
              let slope = incoming ? slopes.inSlope : slopes.outSlope
              handles.append(HandleHit(key: hit, incoming: incoming,
                point: g.handle(key: hit.point, slope: slope, incoming: incoming)))
            }
          }
        }
      }
    }
  }
  /// AF-05: a square handle at each end of the Opacity row; dragging inward sets that edge's video fade.
  private func appendFadeHandles(for d: Drawing, item: TimelineItem, placement: MotionTime.Placement) {
    let g = d.geometry
    for head in [true, false] {
      let fade = head ? item.videoFades?.fadeIn : item.videoFades?.fadeOut
      var extent: CGFloat = 0
      if let fade, let visible = try? fade.length - fade.hidden, visible > .zero {
        if head, let edge = try? placement.visibleStart + visible { extent = g.x(edge) - g.x(placement.visibleStart) }
        if !head, let edge = try? placement.visibleEnd - visible { extent = g.x(placement.visibleEnd) - g.x(edge) }
      }
      let span = max(0, g.x(placement.visibleEnd) - g.x(placement.visibleStart))
      extent = min(extent, span)
      let x = head ? g.x(placement.visibleStart) + extent : g.x(placement.visibleEnd) - extent
      let y = g.row.minY + 7
      let half = TimelineFadeHandle.hitSize / 2
      fadeHandles.append(FadeHandleHit(head: head, point: CGPoint(x: x, y: y),
        hit: CGRect(x: x - half, y: y - half, width: TimelineFadeHandle.hitSize, height: TimelineFadeHandle.hitSize),
        row: g.row, extent: extent, fade: fade))
    }
  }
  /// At most one evaluated frame per horizontal screen pixel, plus exact visible keys and
  /// their preceding frame (Hold discontinuities). Evaluation uses the renderer's clamps;
  /// there is no duration-sized array when the whole 20.5-minute clip is fitted on screen.
  private func pixelSamples(item: TimelineItem, track: KeyTrack, placement: MotionTime.Placement,
    picture: CGSize, rate: FrameRate, from: Time, to: Time, geometry: MotionCurveGeometry) -> [(Time, Double)] {
    let fps = Double(rate.numerator) / Double(rate.denominator)
    let start = Int64(ceil(MotionTime.seconds(max(from, placement.visibleStart)) * fps))
    let end = Int64(floor(MotionTime.seconds(min(to, placement.visibleEnd)) * fps))
    guard end >= start else { return [] }
    let budget = max(1, Int64(ceil(bounds.width * (window?.backingScaleFactor ?? 1))))
    if end - start + 1 <= budget {
      // Short clips already fit frame-for-frame. Keep the old, allocation-efficient path
      // exactly, including all keys/holds and the renderer's per-frame crop clamps.
      return (try? MotionCurveGeometry.samples(item: item, path: track.path, placement: placement,
        picture: picture, rate: rate, from: from, to: to)) ?? []
    }
    let step = max(1, Int64(ceil(Double(end - start + 1) / Double(budget))))
    var frames = Set(stride(from: start, through: end, by: Int(step))); frames.insert(end)
    // Keep key work bounded too: retain the last key per screen pixel. Glyphs remain at
    // their exact times; curve samples include one-frame-before for abrupt Hold changes.
    var keyFrames: [Int64: Int64] = [:]
    for key in track.keys {
      guard let time = placement.timeline(at: key.time) else { continue }
      let x = geometry.x(time)
      guard x >= -1, x <= bounds.maxX + 1 else { continue }
      let n = Int64((MotionTime.seconds(time) * fps).rounded())
      keyFrames[Int64(floor(x * (window?.backingScaleFactor ?? 1)))] = n
    }
    for n in keyFrames.values where n >= start && n <= end {
      frames.insert(n); if n > start { frames.insert(n - 1) }
    }
    return frames.sorted().compactMap { n in
      guard let time = try? rate.time(n), let tau = placement.content(at: time) else { return nil }
      return (time, track.path.get(MotionEval.state(item, at: tau, picture: picture)))
    }
  }
  override func draw(_ dirtyRect: NSRect) {
    prepare()
    NSColor(cgColor:Night.panel)!.setFill(); bounds.fill()
    let title = baselineItem == nil ? "Select one picture clip under the playhead" :
      (rows.isEmpty ? "Video Animation · Add a path to begin" : "Video Animation · X blue / Y orange")
    drawText(title, at: CGPoint(x: 8, y: 5), color: NSColor(cgColor:Night.textSecondary)!)
    guard let host, let placement else { trace(); return }
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(rect: CGRect(x: 0, y: header, width: bounds.width, height: max(0, bounds.height - header))).addClip()
    for (i, row) in rows.enumerated() {
      let y = header + CGFloat(i) * rowHeight - rowScroll
      NSColor(cgColor:Night.hairline)!.setStroke()
      let line = NSBezierPath(); line.move(to: CGPoint(x: 0, y: y)); line.line(to: CGPoint(x: bounds.width, y: y)); line.stroke()
      drawText(row.name, at: CGPoint(x: 8, y: y + 3), color: NSColor(cgColor:Night.textSecondary)!)
    }
    for d in drawings {
      let g = d.geometry
      let clipA = g.x(placement.visibleStart), clipB = g.x(placement.visibleEnd)
      NSColor(cgColor:Night.raised)!.setFill()
      CGRect(x: clipA, y: g.row.minY, width: max(0, clipB - clipA), height: g.row.height).fill()
      let path = NSBezierPath(); path.lineWidth = 1.5
      var first = true
      for (t, v) in d.samples {
        let p = g.point(time: t, value: v)
        if first { path.move(to: p); first = false } else { path.line(to: p) }
      }
      color(d.path).setStroke(); path.stroke()
      NSColor(cgColor:Night.gold)!.setStroke()
      let play = NSBezierPath()
      play.move(to: CGPoint(x: g.x(host.motionPlayhead), y: g.row.minY))
      play.line(to: CGPoint(x: g.x(host.motionPlayhead), y: g.row.maxY)); play.stroke()
    }
    for handle in handles {
      NSGraphicsContext.saveGraphicsState()
      NSBezierPath(rect: handleRow(handle.key.drawing.geometry)).addClip()
      color(handle.key.drawing.path).withAlphaComponent(0.65).setStroke()
      let line = NSBezierPath(); line.move(to: handle.key.point); line.line(to: handle.point); line.stroke()
      NSColor.white.setFill()
      NSBezierPath(ovalIn: CGRect(x: handle.point.x - 3, y: handle.point.y - 3, width: 6, height: 6)).fill()
      NSGraphicsContext.restoreGraphicsState()
    }
    for handle in fadeHandles { drawFadeHandle(handle) }
    for key in keys {
      NSGraphicsContext.saveGraphicsState()
      NSBezierPath(rect: key.drawing.geometry.row).addClip()
      let path = NSBezierPath()
      path.move(to: CGPoint(x: key.point.x, y: key.point.y - 5))
      path.line(to: CGPoint(x: key.point.x + 5, y: key.point.y))
      path.line(to: CGPoint(x: key.point.x, y: key.point.y + 5))
      path.line(to: CGPoint(x: key.point.x - 5, y: key.point.y)); path.close()
      color(key.drawing.path).withAlphaComponent(key.hidden ? 0.28 : 1).setFill(); path.fill()
      if selected?.0 == key.drawing.path && selected?.1 == key.drawing.track.keys[key.index].time {
        NSColor.white.setStroke(); path.lineWidth = 1.5; path.stroke()
      }
      NSGraphicsContext.restoreGraphicsState()
    }
    NSGraphicsContext.restoreGraphicsState()
    trace()
  }
  private func drawFadeHandle(_ handle: FadeHandleHit) {
    var fade = handle.fade
    var point = handle.point
    if let drag = fadeDrag, drag.head == handle.head, let layout = host?.timelineLayout, layout.zoom > 0 {
      fade = drag.preview
      let visible = (fade.flatMap { try? $0.length - $0.hidden }).map { TimelineAccess.frames($0, rate: layout.rate) } ?? 0
      let width = min(handle.row.width, CGFloat(visible) * layout.zoom)
      if let placement, let g = drawings.first(where: { $0.path == .opacity })?.geometry {
        point.x = handle.head ? g.x(placement.visibleStart) + width : g.x(placement.visibleEnd) - width
      }
    }
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(rect: handle.row).addClip()
    if let fade, let placement, let g = drawings.first(where: { $0.path == .opacity })?.geometry {
      let startU = FadeMath.ratio(fade.hidden, over: fade.length)
      let extent = handle.head ? point.x - g.x(placement.visibleStart) : g.x(placement.visibleEnd) - point.x
      if extent > 1 {
        let steps = max(8, min(48, Int(extent / 3)))
        let path = NSBezierPath()
        for k in 0...steps {
          let f = Double(k) / Double(steps)
          let value = handle.head ? FadeMath.shape(fade.shape, startU + (1 - startU) * f) : FadeMath.shape(fade.shape, 1 - f * (1 - startU))
          let x = handle.head ? g.x(placement.visibleStart) + extent * CGFloat(f) : g.x(placement.visibleEnd) - extent + extent * CGFloat(f)
          let y = handle.row.maxY - handle.row.height * CGFloat(value)
          if k == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.line(to: CGPoint(x: x, y: y)) }
        }
        NSColor.white.withAlphaComponent(0.85).setStroke(); path.lineWidth = 1.5; path.stroke()
      }
    }
    let box = CGRect(x: point.x - TimelineFadeHandle.size / 2, y: point.y - TimelineFadeHandle.size / 2,
      width: TimelineFadeHandle.size, height: TimelineFadeHandle.size)
    (fade != nil ? NSColor(calibratedRed: 1, green: 0.8, blue: 0.25, alpha: 0.95) : NSColor(calibratedWhite: 0.92, alpha: 0.85)).setFill()
    box.fill()
    NSColor(calibratedWhite: 0.05, alpha: 0.85).setStroke(); NSBezierPath(rect: box).stroke()
    NSGraphicsContext.restoreGraphicsState()
  }
  private func handleRow(_ geometry: MotionCurveGeometry) -> CGRect {
    CGRect(x: geometry.row.minX, y: geometry.row.minY - 22,
      width: geometry.row.width, height: geometry.row.height + 32)
  }
  private func color(_ path: MotionPath) -> NSColor {
    path == .positionY || path == .scaleY ? .systemOrange : .systemCyan
  }
  private func drawText(_ text: String, at p: CGPoint, color: NSColor) {
    (text as NSString).draw(at: p, withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: color])
  }
  override func scrollWheel(with event: NSEvent) {
    rowScroll = max(0, min(max(0, CGFloat(rows.count) * rowHeight - (bounds.height - header)),
      rowScroll - event.scrollingDeltaY))
    geometryDirty = true; needsDisplay = true
  }
  private func key(at p: CGPoint) -> KeyHit? {
    guard p.y >= header else { return nil }
    return keys.filter { $0.drawing.geometry.row.contains(p) && MotionCurveGeometry.hit(p, target: $0.point) }.min {
      hypot(p.x - $0.point.x, p.y - $0.point.y) < hypot(p.x - $1.point.x, p.y - $1.point.y)
    }
  }
  private func curve(at p: CGPoint) -> Drawing? {
    drawings.filter { $0.geometry.row.insetBy(dx: 0, dy: -8).contains(p) }.min { a, b in
      guard let rate = host?.motionProject.settings.frameRate, let placement,
        let ta = try? a.geometry.time(p.x, rate: rate), let tau = placement.content(at: ta),
        let item = baselineItem, let host else { return false }
      let state = MotionEval.state(item, at: tau, picture: MotionModel.fittedPicture(item, in: host.motionProject))
      return abs(a.geometry.y(a.path.get(state)) - p.y) < abs(b.geometry.y(b.path.get(state)) - p.y)
    }
  }
  override func mouseDown(with event: NSEvent) {
    prepare()
    guard let host, let item = baselineItem, let placement else { return }
    window?.makeFirstResponder(self)
    let p = convert(event.locationInWindow, from: nil)
    if p.y >= header, let fadeHandle = fadeHandles.first(where: { $0.hit.contains(p) }), let kit = host as? KitHost {
      guard let layout = host.timelineLayout, layout.zoom > 0 else { return }
      guard let session = KitEditSession.begin(host: kit, items: [item.id]) else {
        host.motionStatus("Finish the current drag or dialog first."); return
      }
      session.onFinish = { [weak self] _ in self?.fadeDrag = nil; self?.geometryDirty = true; self?.needsDisplay = true; self?.refresh() }
      fadeDrag = FadeDrag(session: session, head: fadeHandle.head, start: fadeHandle.fade, duration: item.duration, startX: p.x, preview: fadeHandle.fade)
      geometryDirty = true; needsDisplay = true
      return
    }
    let handle = handles.first { handleRow($0.key.drawing.geometry).contains(p) && MotionCurveGeometry.hit(p, target: $0.point) && p.y >= header }
    if let hit = handle?.key ?? key(at: p) {
      selected = (hit.drawing.path, hit.drawing.track.keys[hit.index].time)
      guard let session = begin() else { return }
      // Preserve key AND handle grab offsets: clicking a glyph edge cannot jump its value or slope.
      let grab = handle?.point ?? hit.point
      let offset = CGPoint(x: grab.x - p.x, y: grab.y - p.y)
      drag = Drag(session: session, key: hit, incoming: handle?.incoming, placement: placement, pointerOffset: offset)
      dragTime = host.motionPlayhead
      geometryDirty = true; needsDisplay = true
      return
    }
    let drawing = curve(at: p)
    let mapping = drawing?.geometry ?? axis(row: CGRect(x: 0, y: header, width: bounds.width, height: 50), minimum: 0, maximum: 1)
    guard p.y >= header, let mapping, let at = try? mapping.time(p.x, rate: host.motionProject.settings.frameRate) else { return }
    if let drawing, event.clickCount == 2, placement.contains(at), let tau = placement.content(at: at) {
      let value = drawing.path.get(MotionEval.state(item, at: tau, picture: MotionModel.fittedPicture(item, in: host.motionProject)))
      perform(.named("Add Keyframe", .setKeyframe([item.id], path: drawing.path, at: at, value: value,
        interp: nil, inSlope: nil, outSlope: nil)))
    } else { host.motionSeek(max(.zero, at)) }
  }
  private func begin() -> MotionEditSession? {
    guard let host, let item = baselineItem else { return nil }
    guard let session = MotionEditSession.begin(host: host, items: [item.id]) else {
      host.motionStatus("Finish the current drag or dialog first."); return nil
    }
    session.onFinish = { [weak self, weak host] outcome in
      if outcome == .unchanged { host?.motionPreviewChanged() }
      self?.drag = nil; self?.dragTime = nil; self?.refresh()
    }
    return session
  }
  override func mouseDragged(with event: NSEvent) {
    synchronizeSelection()
    if var fade = fadeDrag, let host, let layout = host.timelineLayout {
      let p = convert(event.locationInWindow, from: nil)
      let rate = host.motionProject.settings.frameRate
      do {
        let visible = try KitTimelineDrag.draggedVisibleLength(start: fade.start, duration: fade.duration, head: fade.head,
          deltaX: p.x - fade.startX, zoom: layout.zoom, rate: rate)
        let hidden = fade.start?.hidden ?? .zero
        fade.preview = try visible.map { Fade(length: try $0 + hidden, hidden: hidden, shape: fade.start?.shape ?? KitTimelineDrag.defaultFadeShape()) }
        fadeDrag = fade
        // Back at the baseline (nil) must FORGET the earlier preview, or release would commit it.
        if let op = try KitTimelineDrag.fadeOperation(project: fade.session.baseline, items: [fade.session.items.first!], media: .video,
          edge: fade.head ? .in : .out, change: .visibleLength(visible, shape: nil)) { _ = try fade.session.preview(op) } else { fade.session.clearPending() }
        needsDisplay = true
      } catch { fade.session.cancel(); host.motionStatus(TransformOverlay.plain(error)) }
      return
    }
    guard let drag, let host, let item = baselineItem else { return }
    let p = convert(event.locationInWindow, from: nil)
    let pointer = CGPoint(x: p.x + drag.pointerOffset.x, y: p.y + drag.pointerOffset.y)
    do {
      let d = drag.key.drawing
      let op: EditOperation
      if let incoming = drag.incoming {
        op = try d.geometry.slopeEdit(item: item.id, track: d.track, index: drag.key.index,
          placement: drag.placement, pointer: pointer, incoming: incoming, separate: event.modifierFlags.contains(.option))
      } else {
        op = try d.geometry.move(item: item.id, track: d.track, index: drag.key.index,
          placement: drag.placement, pointer: pointer, rate: host.motionProject.settings.frameRate,
          timeOnly: event.modifierFlags.contains(.shift))
      }
      _ = try drag.session.preview(op)
      refresh()
    } catch { host.motionStatus(TransformOverlay.plain(error)) }
  }
  override func mouseUp(with event: NSEvent) {
    synchronizeSelection()
    if let fade = fadeDrag {
      // The release point decides, never the last preview: away-and-back is an exact no-op (no step, picture untouched).
      let p = convert(event.locationInWindow, from: nil)
      var final: EditOperation?
      if let host, let layout = host.timelineLayout, layout.zoom > 0 {
        final = try? KitTimelineDrag.stripFadeOperation(project: fade.session.baseline, id: fade.session.items.first!, head: fade.head, start: fade.start,
          duration: fade.duration, deltaX: p.x - fade.startX, zoom: layout.zoom, rate: host.motionProject.settings.frameRate)
      }
      fade.session.settle(final)   // ONE undo step, or nothing when the drag changed nothing
      return
    }
    _ = drag?.session.commit()
  }
  override func cancelOperation(_ sender: Any?) { fadeDrag?.session.cancel(); drag?.session.cancel() }
  override func keyDown(with event: NSEvent) {
    if event.keyCode == 53 { cancelOperation(nil); return }
    super.keyDown(with: event)
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { drag?.session.cancel(); fadeDrag?.session.cancel() }
    watchSelection()
  }
  private struct FadeShapePick { let head: Bool, shape: FadeShape }
  override func rightMouseDown(with event: NSEvent) {
    prepare()
    let at = convert(event.locationInWindow, from: nil)
    if at.y >= header, let handle = fadeHandles.first(where: { $0.hit.contains(at) }), host is KitHost {
      let menu = NSMenu()
      let title = NSMenuItem(title: handle.fade == nil ? "No fade yet: drag the handle inward" : (handle.head ? "Fade In" : "Fade Out"), action: nil, keyEquivalent: "")
      title.isEnabled = false; menu.addItem(title)
      for (name, shape) in [("Linear", FadeShape.linear), ("S-Curve", .sCurve), ("+3 dB", .plus3dB), ("−3 dB", .minus3dB)] {
        let item = NSMenuItem(title: name, action: #selector(fadeShapeMenu(_:)), keyEquivalent: "")
        item.target = self; item.representedObject = FadeShapePick(head: handle.head, shape: shape)
        item.isEnabled = handle.fade != nil; item.state = handle.fade?.shape == shape ? .on : .off
        menu.addItem(item)
      }
      NSMenu.popUpContextMenu(menu, with: event, for: self)
      return
    }
    guard let hit = key(at: convert(event.locationInWindow, from: nil)) else { return }
    contextKey = hit; selected = (hit.drawing.path, hit.drawing.track.keys[hit.index].time)
    geometryDirty = true; needsDisplay = true
    let menu = NSMenu()
    for name in ["Smooth", "Ease", "Linear", "Hold", "Delete"] {
      let item = NSMenuItem(title: name, action: #selector(keyMenu(_:)), keyEquivalent: "")
      item.target = self; menu.addItem(item)
    }
    NSMenu.popUpContextMenu(menu, with: event, for: self)
  }
  @objc private func fadeShapeMenu(_ sender: NSMenuItem) {
    guard let pick = sender.representedObject as? FadeShapePick, let kit = host as? KitHost, let item = baselineItem else { return }
    do {
      if let op = try KitTimelineDrag.fadeOperation(project: kit.kitProject, items: [item.id], media: .video, edge: pick.head ? .in : .out, change: .shape(pick.shape)) {
        try kit.kitApply(op)
      }
    } catch { host?.motionStatus(TransformOverlay.plain(error)) }
  }
  @objc private func keyMenu(_ sender: NSMenuItem) {
    synchronizeSelection()
    guard let hit = contextKey, let item = baselineItem, let placement,
      let at = placement.timeline(at: hit.drawing.track.keys[hit.index].time) else { return }
    let path = hit.drawing.path
    if sender.title == "Delete" {
      perform(.named("Remove Keyframe", .removeKeyframe([item.id], path: path, at: at))); return
    }
    let interp: KeyInterp = sender.title == "Linear" ? .linear : sender.title == "Hold" ? .hold : .smooth
    perform(MotionCurveGeometry.interpolationEdit(item: item.id, path: path, at: at,
      interp: interp, ease: sender.title == "Ease"))
  }
  @objc private func addPath(_ sender: NSPopUpButton) {
    guard let host, let item = baselineItem, let name = sender.selectedItem?.representedObject as? String,
      let path = MotionPath(rawValue: name) else { return }
    perform(.named("Add Keyframe", .setKeyframe([item.id], path: path, at: host.motionPlayhead,
      value: nil, interp: nil, inSlope: nil, outSlope: nil)))
  }
  private func perform(_ op: EditOperation) {
    guard let session = begin() else { return }
    do { _ = try session.preview(op); _ = session.commit() }
    catch { session.cancel(); host?.motionStatus(TransformOverlay.plain(error)) }
  }
  // Hidden motion self-test observes the real prepare path, including external preview ticks.
  // SELFTEST HOOK: MotionSelfTest
  func reviewSamplingMode(frameSamples: Bool) {
    guard ProcessInfo.processInfo.environment["EDITBETTER_MOTION_SELFTEST"] == "1" else { return }
    reviewFrameSamples = frameSamples; geometryDirty = true
  }
  // SELFTEST HOOK: MotionSelfTest
  func reviewRangeScanCount() -> Int { prepare(); return rangeCache.scanCount }
  // SELFTEST HOOK: MotionSelfTest
  func reviewDrawing() -> (item: UUID?, paths: [MotionPath], samples: Int, keys: [(MotionPath, CGPoint)]) {
    prepare()
    return (baselineItem?.id, drawings.map(\.path), drawings.reduce(0) { $0 + $1.samples.count },
      keys.map { ($0.drawing.path, $0.point) })
  }
  private func trace() {
    guard ProcessInfo.processInfo.environment["EDITBETTER_NAV_TRACE"] == "1",
      let root = (host as? Workspace)?.root else { return }
    func point(_ p: CGPoint) -> [CGFloat] { let q = convert(p, to: root); return [q.x, q.y] }
    let values: [String: Any] = ["view": "animation", "item": baselineItem?.id.uuidString ?? "",
      "keys": keys.map { ["path": $0.drawing.path.rawValue, "content_time": MotionTime.seconds($0.drawing.track.keys[$0.index].time),
        "point": point($0.point), "hidden": $0.hidden, "visible": bounds.contains($0.point) && $0.drawing.geometry.row.contains($0.point) && $0.point.y >= header] as [String: Any] },
      "slope_handles": handles.map { ["path": $0.key.drawing.path.rawValue, "incoming": $0.incoming,
        "point": point($0.point)] as [String: Any] }]
    if let data = try? JSONSerialization.data(withJSONObject: values, options: .sortedKeys) {
      print("MOTION GEOMETRY " + String(decoding: data, as: UTF8.self)); fflush(nil)
    }
  }
}
