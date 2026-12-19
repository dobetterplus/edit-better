import AppKit
import EditBetterCore
import ObjectiveC

// WO-05 lane 2 (VI-01 to VI-04, MV-08): Final Cut's built-in video block in the inspector,
// Compositing · Transform · Crop, hosted by EffectStackView where WO-04 put the built-in rows.
// What it shows comes from `VideoInspectorPlan` (Core, checked by ebcheck); every edit goes through
// one Workspace motion action, which calls exactly one frozen `MotionEdits` builder and applies it
// as ONE undo step. Scrubs are `MotionScrubSession`s (live preview, one step on release, Esc cancels).

/// A value box that also scrubs: drag sideways to change the value (Option ×0.1, Shift ×10), click
/// to type. Typing commits on Return, Tab or leaving the box; Esc puts the old value back.
@MainActor final class MotionNumberField: NSTextField {
  var name = "", unit = MotionUnit.px
  /// The text the box showed when the value was last set from the project (a commit of the same text is a no-op).
  var shownText = ""
  var scrubbable = true
  var scrubBegan: ((MotionNumberField) -> Bool)?
  var scrubMoved: ((MotionNumberField, Double, NSEvent.ModifierFlags) -> Void)?
  var scrubEnded: ((MotionNumberField, Bool) -> Void)?
  // Explicit stubs still replace these defaults at the OS boundary.
  @MainActor struct CursorOperations {
    private(set) static var systemCallCount = 0
    static func usesSystemOperations(environment: [String: String] = ProcessInfo.processInfo.environment,
      arguments: [String] = CommandLine.arguments) -> Bool {
      !Feedback.isUnattended(environment: environment, arguments: arguments)
    }
    private static func system(_ operation: () -> Void) {
      guard usesSystemOperations() else { return }
      systemCallCount += 1
      operation()
    }
    var associate: (Bool) -> Void = { value in system { _ = CGAssociateMouseAndMouseCursorPosition(value ? 1 : 0) } }
    var hide: () -> Void = { system { NSCursor.hide() } }
    var unhide: () -> Void = { system { NSCursor.unhide() } }
    var warp: (CGPoint) -> Void = { point in system { _ = CGWarpMouseCursorPosition(point) } }
  }
  var cursorOperations = CursorOperations()
  private var cursorOwned = false, cursorStart: CGPoint?
  private var exitObservers: [NSObjectProtocol] = []
  private var escapeMonitor: Any?
  private var dragDelta = 0.0, lastDragPoint = CGPoint.zero
  private var downPoint: CGPoint?, scrubbing = false
  private func acquireCursor() {
    guard !cursorOwned else { return }
    cursorOwned = true
    cursorOperations.associate(false); cursorOperations.hide()
    if let cursorStart { cursorOperations.warp(cursorStart) }
    for (name, object) in [(NSWindow.didResignKeyNotification, window as AnyObject?),
      (NSApplication.didResignActiveNotification, NSApp as AnyObject?)] {
      exitObservers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.finishScrub(commit: false) }
      })
    }
    escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard event.keyCode == 53, let self, self.isScrubbing else { return event }
      self.finishScrub(commit: false); return nil
    }
  }
  private func releaseCursor() {
    guard cursorOwned else { return }
    cursorOwned = false
    for observer in exitObservers { NotificationCenter.default.removeObserver(observer) }
    exitObservers.removeAll()
    if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor); self.escapeMonitor = nil }
    if let cursorStart { cursorOperations.warp(cursorStart) }
    cursorOperations.associate(true); cursorOperations.unhide()
    cursorStart = nil
  }
  private func finishScrub(commit: Bool) {
    let wasScrubbing = scrubbing
    downPoint = nil; scrubbing = false; isScrubbing = false
    releaseCursor()
    if wasScrubbing { scrubEnded?(self, commit) }
  }
  override func cancelOperation(_ sender: Any?) { finishScrub(commit: false) }
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if window !== newWindow { finishScrub(commit: false) }
    super.viewWillMove(toWindow: newWindow)
  }
  private(set) var isScrubbing = false
  override init(frame: NSRect) {
    super.init(frame: frame)
    font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    alignment = .right; isBordered = true; isBezeled = true; bezelStyle = .squareBezel
    isEditable = true; isSelectable = true; usesSingleLineMode = true
    cell?.lineBreakMode = .byTruncatingTail; cell?.isScrollable = true
  }
  required init?(coder: NSCoder) { fatalError("Programmatic field") }
  /// What the box showed when typing began (VI-03, fix round 1 WO05-L2-IR02): its text, the clips, the
  /// document, sequence, edit revision and playhead. Leaving with the text unchanged writes nothing; a
  /// typed value is applied at THAT playhead, or cancelled with a note if the project changed.
  struct EditContext: Equatable {
    var items: [UUID], document: UInt64, revision: UInt64, history: [UUID], playhead: Time
  }
  private(set) var editStartText: String?
  var editContext: EditContext?
  var onBeginEditing: ((MotionNumberField) -> Void)?
  /// AppKit makes a clicked view first responder BEFORE delivering mouseDown; for a text box that would
  /// start typing and turn every drag into a text selection. The press on this box therefore does not
  /// take focus: mouseUp does (a click), or Tab does.
  override var acceptsFirstResponder: Bool {
    guard isEditable || isSelectable else { return false }
    if currentEditor() == nil, let e = NSApp.currentEvent, e.type == .leftMouseDown, e.window === window,
      bounds.contains(convert(e.locationInWindow, from: nil)) { return false }
    return super.acceptsFirstResponder
  }
  override func becomeFirstResponder() -> Bool {
    guard isEditable || isSelectable else { return false }
    let became = super.becomeFirstResponder()
    if became {
      editStartText = shownText
      onBeginEditing?(self)
      // ME-04: the box keeps its own undo (Cmd-Z inside it never reaches project undo).
      if let editor = currentEditor() as? NSTextView { editor.allowsUndo = true }
    }
    return became
  }
  func endEditingRecord() { editStartText = nil; editContext = nil }
  /// An arrow nudge was applied mid-typing: the box now shows the new committed value, so leaving it writes nothing more.
  func rebaseEditing() { editStartText = shownText; onBeginEditing?(self) }
  override func resetCursorRects() {
    if currentEditor() == nil && scrubbable && isEnabled { addCursorRect(bounds, cursor: .resizeLeftRight) } else { super.resetCursorRects() }
  }
  override func mouseDown(with event: NSEvent) {
    // A scrub whose mouseUp never arrived (an alert, an app switch) ends here with no step.
    if scrubbing { finishScrub(commit: false) }
    guard currentEditor() == nil, isEnabled else { super.mouseDown(with: event); return }
    downPoint = convert(event.locationInWindow, from: nil); scrubbing = false
    dragDelta = 0; lastDragPoint = downPoint!
    if let screenPoint = window?.convertPoint(toScreen: event.locationInWindow) {
      cursorStart = CGPoint(x: screenPoint.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - screenPoint.y)
    }
  }
  override func mouseDragged(with event: NSEvent) {
    guard downPoint != nil, currentEditor() == nil else { super.mouseDragged(with: event); return }
    let point = convert(event.locationInWindow, from: nil)
    // Accumulate deltas from the press, including BEFORE the threshold: a press at a
    // screen edge can still start a drag outward. Synthetic AppKit events have zero
    // deltas and changing locations; the fallback preserves their existing checks.
    dragDelta += event.deltaX != 0 ? Double(event.deltaX) : Double(point.x - lastDragPoint.x)
    lastDragPoint = point
    let dx = dragDelta
    if !scrubbing {
      guard scrubbable, abs(dx) >= 3 else { return }
      // Leave any other box first (its typed value commits), so Esc reaches this drag.
      if let window, window.firstResponder is NSTextView { window.makeFirstResponder(nil) }
      guard scrubBegan?(self) == true else { self.downPoint = nil; return }
      scrubbing = true; isScrubbing = true
      acquireCursor()
    }
    scrubMoved?(self, Double(dx), event.modifierFlags)
  }
  override func mouseUp(with event: NSEvent) {
    guard downPoint != nil else { super.mouseUp(with: event); return }
    if scrubbing { finishScrub(commit: true); return }
    downPoint = nil; cursorStart = nil
    // A click without a drag: start typing with the whole value selected.
    guard isEnabled, let window else { return }
    window.makeFirstResponder(self)
    currentEditor()?.selectAll(nil)
  }
  /// The edit session has already cancelled; release OS ownership without ending it twice.
  func scrubCancelled() {
    downPoint = nil; scrubbing = false; isScrubbing = false; releaseCursor()
  }
  func show(_ text: String, enabled: Bool, tooltip: String?) {
    shownText = text
    if currentEditor() == nil && !isScrubbing { stringValue = text }
    // A box being typed in keeps working until it is left (its value is bound to the moment typing began).
    if currentEditor() == nil { isEnabled = enabled }
    toolTip = tooltip
    window?.invalidateCursorRects(for: self)
  }
}

@MainActor final class VideoInspectorSection: NSView, NSTextFieldDelegate {
  weak var workspace: Workspace?
  private(set) var plan = VideoInspectorPlan.hidden
  private struct RowViews { let title: NSTextField; let fields: [MotionNumberField]; let previous, key, next, reset: NSButton }
  private struct HeaderViews { let title: NSTextField; let reset: NSButton; let controls: NSButton? }
  private struct RefreshKey: Equatable {
    var document: UInt64, revision: UInt64, history: [UUID], selection: Set<UUID>, playhead: Time, writable: Bool
  }
  private var headers: [MotionSection: HeaderViews] = [:]
  private var rows: [String: RowViews] = [:]
  private var valueControls:[String:InspectorMotionControl]=[:], disclosures:[MotionSection:InspectorDisclosure]=[:]
  private var rowTiles:[NSRect]=[], headerRules:[NSRect]=[]
  private var headerAreas:[NSTrackingArea]=[]
  private var scaleTile:NSRect?
  private var axisLabels:[(String,NSRect)]=[]
  private func collapsed(_ section:MotionSection) -> Bool { workspace?.root.inspector.collapsedSections.contains(section) == true }
  @objc private func toggleSection(_ sender:NSButton) {
    guard let inspector=workspace?.root.inspector,MotionSection.allCases.indices.contains(sender.tag) else { return }
    let section=MotionSection.allCases[sender.tag]
    if !inspector.collapsedSections.insert(section).inserted { inspector.collapsedSections.remove(section) }
    refresh();inspector.needsLayout=true
  }
  var rowFramesForProof:[NSRect] { rowTiles }
  var sharedControlsForProof:[InspectorMotionControl] { Array(valueControls.values) }
  /// Moves popup frame when shown, and the end of the drawn "Transform" title text (narrow-width proof).
  var movesFrameForProof:NSRect? { nil }
  var transformTitleEndForProof:CGFloat {
    guard let title=headers[.transform]?.title else { return 0 }
    return title.frame.minX+ceil(title.attributedStringValue.size().width)
  }
  // WO-06 Night B (AF-05 / 9.1): Fade In / Fade Out rows under Opacity in Compositing. Same builders as Claude's set_fade
  // (media: video), one undo step each; a length that would swallow the part a blade already used up is refused.
  @MainActor final class FadeRowViews {
    let edge: FadeEdge
    let label = NSTextField(labelWithString: ""), length = KitCommitField(frame: .zero)
    let shape = NSPopUpButton(frame: .zero, pullsDown: false), reset = NSButton(title: "↺", target: nil, action: nil)
    init(_ edge: FadeEdge) { self.edge = edge }
  }
  let fadeRows = [FadeRowViews(.in), FadeRowViews(.out)]
  private var fadeSuppress = false
  private let note = NSTextField(wrappingLabelWithString: VideoInspectorPlan.storylineNote)
  private let focusTitle = NSTextField(labelWithString: "Focus")
  private(set) var focusFields: [MotionNumberField] = []
  private let cropType = NSTextField(labelWithString: "Type"), cropTypeValue = NSTextField(labelWithString: "Trim")
  private var lastKey: RefreshKey?
  private var throttled: Task<Void, Never>?
  private var reverting = Set<ObjectIdentifier>()
  private(set) var scrub: MotionScrubSession?
  /// Every drag tick's main-thread time (VI-C6 evidence, read by the self-test).
  private(set) var tickSeconds: [Double] = []
  override var isFlipped: Bool { true }

  static let headerHeight: CGFloat = 22, rowHeight: CGFloat = 22, gap: CGFloat = 6
  var contentHeight: CGFloat {
    switch plan.visibility {
    case .hidden: return 0
    case .storylineNote: return 36
    case .fields:
      let rowCount = plan.sections.reduce(0) { $0 + (collapsed($1.section) ? 0 : $1.rows.count) }
      return CGFloat(plan.sections.count) * (Self.headerHeight + Self.gap) + CGFloat(rowCount + (collapsed(.transform) ? 0 : 1) + (collapsed(.crop) ? 0 : 1) + (collapsed(.compositing) || !plan.sections.contains { $0.section == .compositing } ? 0 : 2)) * Self.rowHeight
    }
  }

  override init(frame: NSRect) {
    super.init(frame: frame)
    note.font = .systemFont(ofSize: 11); note.textColor = InspectorStyle.unit
    addSubview(note)
    for (section, layout) in VideoInspectorPlan.rowLayout {
      let title = NSTextField(labelWithString: section.title); InspectorStyle.label(title,heading:true)
      if section == .transform {
        let text=NSMutableAttributedString(attributedString:title.attributedStringValue)
        text.addAttribute(.kern,value:0.3,range:NSRange(location:0,length:text.length))
        title.attributedStringValue=text
      }
      let reset = Self.button("↺", "Reset \(section.title)", self, #selector(resetSection(_:)))
      reset.tag = MotionSection.allCases.firstIndex(of: section) ?? 0
      let controls: NSButton? = section == .compositing ? nil : Self.button("□", "Show \(section.title) controls in the viewer", self, #selector(toggleControls(_:)))
      controls?.setButtonType(.toggle)
      controls?.tag = reset.tag
      headers[section] = HeaderViews(title: title, reset: reset, controls: controls)
      addSubview(title); addSubview(reset)
      let disclosure=InspectorDisclosure(frame:.zero);disclosure.tag=reset.tag
      disclosure.target=self;disclosure.action=#selector(toggleSection(_:));disclosures[section]=disclosure;addSubview(disclosure)
      if let controls { addSubview(controls) }
      for row in layout {
        let label = NSTextField(labelWithString: row.title); InspectorStyle.label(label)
        let fields = row.fields.map { f -> MotionNumberField in
          let field = makeField(name: f.name, unit: (try? MotionPath.paths(forDisplay: f.name))?.first?.unit ?? .px)
          field.placeholderString = f.label
          return field
        }
        let previous = Self.button("◀", "Previous keyframe", self, #selector(previousKey(_:)))
        let key = Self.button("◇", "Add or remove a keyframe at the playhead", self, #selector(toggleKey(_:)))
        let next = Self.button("▶", "Next keyframe", self, #selector(nextKey(_:)))
        let rowReset = Self.button("↺", "Reset \(row.title)", self, #selector(resetRow(_:)))
        rowReset.contentTintColor = InspectorStyle.unit
        for b in [previous, key, next, rowReset] { b.identifier = NSUserInterfaceItemIdentifier(row.name) }
        rows[row.name] = RowViews(title: label, fields: fields, previous: previous, key: key, next: next, reset: rowReset)
        for v in [label, previous, key, next, rowReset] as [NSView] + fields { addSubview(v) }
        if let field=fields.first, fields.count == 1 {
          let path=(try? MotionPath.paths(forDisplay:field.name))?.first
          let range=path?.bounds(picture:CGSize(width:1920,height:1080)) ?? 0...100
          let display=Self.displayRange(field.name,model:(path?.toDisplay(range.lowerBound) ?? 0)...(path?.toDisplay(range.upperBound) ?? 100))
          let defaultValue=path.map { $0.toDisplay($0.get(Transform())) } ?? 0
          let control=InspectorMotionControl(field:field,range:display,defaultValue:defaultValue,dial:row.name == "rotation")
          valueControls[row.name]=control;addSubview(control)
          control.slider.began={ [weak self,weak field] in
            guard let self,let field else { return };_ = self.beginScrub(field)
          }
          control.slider.changed={ [weak self,weak field] value in
            guard let self,let field,let scrub=self.scrub else { return }
            self.moveScrub(field,dx:(value-scrub.start)/MotionScrub.step(field.unit),flags:[])
          }
          control.slider.ended={ [weak self,weak field] commit in
            guard let self,let field else { return };self.endScrub(field,commit:commit)
          }
          control.slider.reset={ [weak self,weak field] in
            guard let self,let field else { return };_ = self.workspace?.motionSetValue(field.name,display:defaultValue)
          }
        }
      }
    }
    for row in fadeRows {
      row.label.stringValue = row.edge == .in ? "Fade In" : "Fade Out"; InspectorStyle.label(row.label)
      let edge = row.edge
      row.length.committed = { [weak self] text in self?.setFadeLength(edge, text) }
      row.length.alignment = .right
      row.length.placeholderString = "0 s"
      styleInspectorAction(row.shape)
      row.shape.addItems(withTitles: AudioKitSection.shapes.map(\.label)); row.shape.controlSize = .small; row.shape.font = .systemFont(ofSize: 11)
      row.shape.target = self; row.shape.action = row.edge == .in ? #selector(fadeInShapeChanged(_:)) : #selector(fadeOutShapeChanged(_:))
      row.reset.target = self; row.reset.action = row.edge == .in ? #selector(fadeInResetClicked) : #selector(fadeOutResetClicked)
      row.reset.isBordered = false; row.reset.font = .systemFont(ofSize: 11)
      row.reset.toolTip = "Reset Fade \(row.edge == .in ? "In" : "Out"): clears the part a split already used up"
      for v in [row.label, row.length, row.shape, row.reset] as [NSView] { addSubview(v) }
    }
    focusTitle.font = .systemFont(ofSize: 11); focusTitle.textColor = InspectorStyle.unit
    focusFields = ["focus.x", "focus.y"].map { name in
      let field = makeField(name: name, unit: .percent)
      field.scrubbable = false
      field.placeholderString = "50 %"
      return field
    }
    for v in [focusTitle, cropType, cropTypeValue] { v.font = .systemFont(ofSize: 11); addSubview(v) }
    cropType.textColor = InspectorStyle.unit
    for f in focusFields { addSubview(f) }
    // Tab moves through the boxes in the order they are shown (the focus row sits under Transform).
    let shown = (VideoInspectorPlan.rowLayout.first { $0.0 == .compositing }?.1 ?? []) + (VideoInspectorPlan.rowLayout.first { $0.0 == .transform }?.1 ?? [])
    let chain = shown.flatMap { rows[$0.name]?.fields ?? [] } + focusFields
      + (VideoInspectorPlan.rowLayout.first { $0.0 == .crop }?.1 ?? []).flatMap { rows[$0.name]?.fields ?? [] }
    for (i, f) in chain.enumerated() { f.nextKeyView = chain[(i + 1) % chain.count] }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic video inspector") }

  /// Display travel only. Typed values and number-box scrubs retain the model bounds.
  /// Scale matches Final Cut's linear 0-400 % travel (Chris 10/5; measured in his 10/4 recording:
  /// 100 % sits at 24.8 % of the track, 239 % at 60 %); the model's 1 % floor clamps the low end.
  static func displayRange(_ name:String,model:ClosedRange<Double>) -> ClosedRange<Double> {
    let proposed:ClosedRange<Double>
    if name.hasPrefix("scale") { proposed=0...400 }
    else if name.hasPrefix("position") { proposed = -400...400 }
    else if name == "opacity" { proposed=20...100 }
    else if name.hasPrefix("crop") { proposed=0...800 }
    else { return model } // rotation's angle dial retains the full model range
    return max(model.lowerBound,proposed.lowerBound)...min(model.upperBound,proposed.upperBound)
  }

  private static func button(_ title: String, _ tip: String, _ target: AnyObject, _ action: Selector) -> NSButton {
    let b: NSButton = title == "◇" ? InspectorKeyButton(title:title,target:target,action:action) : NSButton(title: title, target: target, action: action)
    b.isBordered = false; b.font = .systemFont(ofSize: 11); b.toolTip = tip
    return b
  }
  private func makeField(name: String, unit: MotionUnit) -> MotionNumberField {
    let field = MotionNumberField(frame: .zero)
    field.name = name; field.unit = unit; field.delegate = self
    field.onBeginEditing = { [weak self] f in
      guard let self, let w = self.workspace else { return }
      f.editContext = MotionNumberField.EditContext(items: self.plan.items, document: w.documentGeneration, revision: w.editor.revision,
        history: w.editor.project.timelineHistory, playhead: w.playhead)
    }
    field.scrubBegan = { [weak self] f in self?.beginScrub(f) ?? false }
    field.scrubMoved = { [weak self] f, dx, flags in self?.moveScrub(f, dx: dx, flags: flags) }
    field.scrubEnded = { [weak self] f, commit in self?.endScrub(f, commit: commit) }
    InspectorStyle.field(field)
    return field
  }
  var allFields: [MotionNumberField] { VideoInspectorPlan.rowLayout.flatMap { $0.1 }.flatMap { rows[$0.name]?.fields ?? [] } + focusFields }
  func field(_ name: String) -> MotionNumberField? { allFields.first { $0.name == name } }
  func keyButton(_ row: String) -> NSButton? { rows[row]?.key }
  func resetButton(_ row: String) -> NSButton? { rows[row]?.reset }
  func controlsButton(_ section: MotionSection) -> NSButton? { headers[section]?.controls }
  private func refreshControls(writable: Bool) {
    let mode = workspace?.root.viewer.transformOverlay.controls ?? .off
    for (section, header) in headers {
      let selected = section == .transform ? mode == .transform : section == .crop && mode == .crop
      header.controls?.state = selected ? .on : .off
      header.controls?.title = selected ? "▣" : "□"
      header.controls?.contentTintColor = selected ? InspectorStyle.accent : InspectorStyle.unit
      header.controls?.isEnabled = writable && plan.visibility == .fields
    }
  }

  // MARK: refresh

  private func refreshKey(_ w: Workspace) -> RefreshKey {
    RefreshKey(document: w.documentGeneration, revision: w.editor.revision, history: w.editor.project.timelineHistory,
      selection: w.selection, playhead: w.playhead, writable: w.mutationsAllowed)
  }
  /// Rebuilds the plan from the committed project at the playhead and updates every control (a box
  /// being typed in or scrubbed keeps its text).
  func refresh() {
    guard let w = workspace else { return }
    throttled?.cancel(); throttled = nil
    lastKey = refreshKey(w)
    let before = plan.visibility
    plan = VideoInspectorPlan.make(project: w.editor.project, selection: w.selection, playhead: w.playhead)
    apply(writable: w.mutationsAllowed)
    refreshLiveScaleAxes()
    // Lane 3's overlay follows the same moments (selection, edits, the playhead; 10/s while playing),
    // and shows its focus target only while this Transform section is open.
    w.root.viewer.transformOverlay.refresh()
    refreshControls(writable: w.mutationsAllowed)
    w.syncFocusTarget()
    if before != plan.visibility {
      var ancestor = superview
      while let view = ancestor { view.needsLayout = true; ancestor = view is InspectorView ? nil : view.superview }
    }
    needsLayout = true
  }
  /// The playhead moved (Workspace.updateStatus): values follow it; while the picture moves, at most
  /// ten times a second.
  func playheadMayHaveMoved(moving: Bool) {
    guard let w = workspace, plan.visibility == .fields || lastKey == nil, refreshKey(w) != lastKey else { return }
    if !moving { refresh(); return }
    guard throttled == nil else { return }
    throttled = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(100))
      guard !Task.isCancelled, let self else { return }
      self.throttled = nil
      self.refresh()
    }
  }
  private func apply(writable: Bool) {
    let showFields = plan.visibility == .fields
    note.isHidden = plan.visibility != .storylineNote
    for v in subviews where v !== note { v.isHidden = !showFields }
    guard showFields else { return }
    for sectionPlan in plan.sections {
      headers[sectionPlan.section]?.reset.isEnabled = writable && sectionPlan.canReset
      for row in sectionPlan.rows {
        guard let views = rows[row.name] else { continue }
        for (field, value) in zip(views.fields, row.fields) {
          field.show(value.text, enabled: writable && value.editable, tooltip: value.tooltip)
          field.textColor = value.keyed ? .systemOrange : InspectorStyle.value
          if let control=valueControls[row.name] {
            if let number=value.value ?? scrubStart(field), scrub == nil { control.slider.actualValue=number;control.slider.doubleValue=number }
            control.slider.isEnabled=writable && value.editable
            if let path=(try? MotionPath.paths(forDisplay:field.name))?.first,
              let workspace,let seq=try? Editor.current(workspace.project),let id=plan.items.first,let item=TimelineAccess.item(id,in:seq) {
              let canvas=CGSize(width:workspace.project.settings.width,height:workspace.project.settings.height)
              let bounds=path.bounds(picture:MotionModel.fittedPicture(item,canvas:canvas,assets:MotionModel.lookup(workspace.project.assets)))
              let display=Self.displayRange(field.name,model:path.toDisplay(bounds.lowerBound)...path.toDisplay(bounds.upperBound))
              control.slider.minValue=display.lowerBound;control.slider.maxValue=display.upperBound
              control.slider.doubleValue=control.slider.actualValue
            }
          }
        }
        views.key.title = row.key == .all ? "◆" : row.key == .some ? "◈" : "◇"
        views.key.isEnabled = writable && row.keyEnabled
        views.key.toolTip = row.keyEnabled ? (row.key == .all ? "Remove the keyframe at the playhead" : "Add a keyframe at the playhead")
          : MotionEditError.playheadOutsideItem.description
        views.previous.isEnabled = row.previous != nil
        views.next.isEnabled = row.next != nil
        views.reset.isEnabled = writable && row.fields.contains { f in
          guard let path = (try? MotionPath.paths(forDisplay: f.name))?.first else { return false }
          guard let value = f.value else { return true }
          return f.keyed || abs(value - path.toDisplay(path.get(Transform()))) > 0.0001
        }
      }
    }
    for (field, value) in zip(focusFields, plan.focus) { field.show(value.text, enabled: writable, tooltip: value.tooltip) }
    refreshFadeRows(writable: writable)
  }
  private func refreshFadeRows(writable: Bool) {
    guard let w = workspace else { return }
    fadeSuppress = true; defer { fadeSuppress = false }
    for row in fadeRows {
      let state = KitFadeEdits.state(project: w.project, ids: plan.items, edge: row.edge, media: .video)
      row.length.show(state.lengthMixed ? "Mixed" : (state.length.map { KitInspectorText.formatSeconds($0) } ?? "0 s"))
      row.shape.selectItem(at: state.shape.flatMap { AudioKitSection.shapes.firstIndex(of: $0) } ?? AudioKitSection.shapes.firstIndex(of: KitPreferences.defaultFadeShape()) ?? 1)
      row.length.isEnabled = writable && !plan.items.isEmpty
      row.shape.isEnabled = writable && state.length != nil
      row.reset.isEnabled = writable && state.hasHidden
    }
  }
  // Hand-path actions for the Fade rows (the parity check calls these through the same builders as Claude's set_fade).
  private func performFade(_ build: (Project) throws -> EditOperation?) {
    guard !fadeSuppress, let w = workspace else { return }
    do { if let op = try build(w.project) { w.apply(op) } else { refreshFadeRows(writable: w.mutationsAllowed) } }
    catch { w.kitStatus(KitInspectorText.plain(error)); refreshFadeRows(writable: w.mutationsAllowed) }
  }
  func setFadeLength(_ edge: FadeEdge, _ text: String) {
    if text == "Mixed" { refreshFadeRows(writable: workspace?.mutationsAllowed == true); return }
    performFade { try KitFadeEdits.setLength(project: $0, ids: plan.items, edge: edge, text: text, media: .video) }
  }
  func setFadeShape(_ edge: FadeEdge, _ shape: FadeShape) { performFade { try KitFadeEdits.setShape(project: $0, ids: plan.items, edge: edge, shape: shape, media: .video) } }
  func resetFade(_ edge: FadeEdge) { performFade { try KitFadeEdits.reset(project: $0, ids: plan.items, edge: edge, media: .video) } }
  @objc private func fadeInShapeChanged(_ s: NSPopUpButton) { setFadeShape(.in, AudioKitSection.shapes[max(0, s.indexOfSelectedItem)]) }
  @objc private func fadeOutShapeChanged(_ s: NSPopUpButton) { setFadeShape(.out, AudioKitSection.shapes[max(0, s.indexOfSelectedItem)]) }
  @objc private func fadeInResetClicked() { resetFade(.in) }
  @objc private func fadeOutResetClicked() { resetFade(.out) }

  override func layout() {
    super.layout()
    let w=bounds.width
    note.frame=NSRect(x:0,y:4,width:w,height:30)
    var y:CGFloat=0
    rowTiles=[];headerRules=[];axisLabels=[];scaleTile=nil
    let fieldX=max(94,(w+15)*0.344-6)-9, buttons:CGFloat=56
    let fieldW=max(40,w-fieldX-buttons-8)
    func place(_ views:RowViews,_ rowName:String,_ hidden:Bool) {
      views.title.frame=NSRect(x:21,y:y+3,width:fieldX-23,height:18)
      let count=CGFloat(views.fields.count),each=(fieldW-(count-1)*4)/count
      if let control=valueControls[rowName] {
        control.frame=NSRect(x:fieldX,y:y,width:fieldW,height:22);control.isHidden=hidden
      } else {
        for (i,f) in views.fields.enumerated() {
          let x=fieldX+CGFloat(i)*(each+4)
          f.frame=NSRect(x:x+14,y:y+1,width:each-14,height:20)
          if !hidden { axisLabels.append((i == 0 ? "X" : "Y",NSRect(x:x,y:y+3,width:12,height:18))) }
        }
      }
      for v in [views.title,views.previous,views.key,views.next,views.reset] as [NSView]+views.fields { v.isHidden=hidden }
      views.previous.frame=NSRect(x:w-64,y:y+1,width:14,height:20)
      views.key.frame=NSRect(x:w-50,y:y+1,width:20,height:20)
      views.next.frame=NSRect(x:w-30,y:y+1,width:14,height:20)
      views.reset.frame=NSRect(x:w-17,y:y+1,width:17,height:20)   // Chris 12/12: Reset Parameter at the very end of the row
      views.previous.isHidden=hidden || !views.previous.isEnabled
      views.next.isHidden=hidden || !views.next.isEnabled
      if !hidden {
        let tile=NSRect(x:0,y:y,width:w,height:22);rowTiles.append(tile)
        if rowName == "scale.all" { scaleTile=tile }
        else if rowName == "scale.x" || rowName == "scale.y" { scaleTile=scaleTile?.union(tile) }
        y+=Self.rowHeight
      }
    }
    for (section,layout) in VideoInspectorPlan.rowLayout {
      guard let header=headers[section] else { continue }
      let hidden=collapsed(section) || plan.visibility != .fields
      headerRules.append(NSRect(x:0,y:y,width:w,height:1))
      header.title.frame=NSRect(x:21,y:y+3,width:section == .transform ? 78 : 110,height:18)
      header.reset.frame=NSRect(x:w-85,y:y+1,width:22,height:20)
      header.controls?.frame=NSRect(x:w-111,y:y+1,width:22,height:20)
      disclosures[section]?.frame=NSRect(x:w-65,y:y,width:65,height:22)
      disclosures[section]?.expanded = !collapsed(section)
      y+=Self.headerHeight
      if section == .crop {
        cropType.isHidden=hidden;cropTypeValue.isHidden=hidden
        cropType.frame=NSRect(x:21,y:y+3,width:fieldX-23,height:18)
        cropTypeValue.frame=NSRect(x:fieldX+9,y:y+3,width:fieldW,height:18)
        if !hidden { rowTiles.append(NSRect(x:0,y:y,width:w,height:22));y+=Self.rowHeight }
      }
      for row in layout { if let views=rows[row.name] { place(views,row.name,hidden) } }
      if section == .compositing {
        // Fade In / Fade Out sit directly under Opacity.
        let fadeHidden = hidden || plan.items.isEmpty
        for row in fadeRows {
          for v in [row.label,row.length,row.shape,row.reset] as [NSView] { v.isHidden=fadeHidden }
          row.label.frame=NSRect(x:21,y:y+3,width:fieldX-23,height:18)
          let lengthW=max(44,fieldW*0.46)
          row.length.frame=NSRect(x:fieldX,y:y+1,width:lengthW,height:20)
          row.shape.frame=NSRect(x:fieldX+lengthW+4,y:y,width:max(40,fieldW-lengthW-4),height:22)
          row.reset.frame=NSRect(x:w-34,y:y+1,width:20,height:20)
          row.reset.isHidden=fadeHidden || !row.reset.isEnabled
          if !fadeHidden { rowTiles.append(NSRect(x:0,y:y,width:w,height:22));y+=Self.rowHeight }
        }
      }
      if section == .transform {
        focusTitle.isHidden=hidden;focusTitle.frame=NSRect(x:21,y:y+3,width:fieldX-23,height:18)
        let each=(fieldW-4)/2
        for (i,f) in focusFields.enumerated() { f.frame=NSRect(x:fieldX+CGFloat(i)*(each+4),y:y+1,width:each,height:20);f.isHidden=hidden }
        if !hidden { rowTiles.append(NSRect(x:0,y:y,width:w,height:22));y+=Self.rowHeight }
      }
      y+=Self.gap
    }
    needsDisplay=true
  }
  override func updateTrackingAreas() {
    super.updateTrackingAreas();for area in headerAreas { removeTrackingArea(area) };headerAreas=[]
    for (section,header) in headers {
      if let disclosure=disclosures[section] {
        let area=NSTrackingArea(rect:NSRect(x:0,y:header.title.frame.minY-3,width:bounds.width,height:22),options:[.mouseEnteredAndExited,.activeAlways],owner:disclosure)
        addTrackingArea(area);headerAreas.append(area)
      }
    }
    for views in rows.values where !views.key.isHidden {
      let area=NSTrackingArea(rect:NSRect(x:0,y:views.key.frame.minY-1,width:bounds.width,height:22),options:[.mouseEnteredAndExited,.activeAlways],owner:views.key,userInfo:["row":true])
      addTrackingArea(area);headerAreas.append(area)
    }
  }
  override func draw(_ dirtyRect:NSRect) {
    super.draw(dirtyRect)
    NSColor(cgColor:Night.hairline)!.setFill()
    if let scaleTile { NSRect(x:scaleTile.minX,y:scaleTile.maxY-1,width:scaleTile.width,height:1).fill() }
    for rect in rowTiles where scaleTile?.contains(rect) != true {
      NSRect(x:rect.minX,y:rect.maxY-1,width:rect.width,height:1).fill()
    }
    for rect in headerRules { rect.fill() }
    for (axis,rect) in axisLabels { (axis as NSString).draw(in:rect,withAttributes:[.font:NSFont.systemFont(ofSize:12),.foregroundColor:InspectorStyle.unit]) }
  }

  // MARK: actions (each one Workspace motion action = one builder = one undo step)

  @objc func toggleControls(_ sender: NSButton) {
    guard let w = workspace, w.mutationsAllowed,
      MotionSection.allCases.indices.contains(sender.tag), plan.visibility == .fields else { return }
    let section = MotionSection.allCases[sender.tag]
    let mode: TransformControls = section == .transform ? .transform : .crop
    let overlay = w.root.viewer.transformOverlay
    overlay.setControls(overlay.controls == mode ? .off : mode)
    refreshControls(writable: w.mutationsAllowed)
  }

  private func rowName(_ sender: NSButton) -> String? { sender.identifier?.rawValue }
  @objc func toggleKey(_ sender: NSButton) { if let name = rowName(sender) { workspace?.motionToggleKeyframe(name) } }
  @objc func previousKey(_ sender: NSButton) { if let name = rowName(sender) { workspace?.motionStepKey(name, forward: false) } }
  @objc func nextKey(_ sender: NSButton) { if let name = rowName(sender) { workspace?.motionStepKey(name, forward: true) } }
  @objc func resetRow(_ sender: NSButton) {
    guard let name = rowName(sender), let w = workspace else { return }
    if let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor { window?.makeFirstResponder(nil) }  // a half-typed value commits first
    w.motionResetRow(name)
  }
  @objc func resetSection(_ sender: NSButton) {
    guard MotionSection.allCases.indices.contains(sender.tag) else { return }
    workspace?.motionReset(MotionSection.allCases[sender.tag])
  }

  /// VI-03 typed value: Return, Tab or leaving the box. Unchanged text adds nothing; text that is not
  /// a number, or a value the builder refuses, puts the old value back with the reason in the status bar.
  @discardableResult func commit(_ field: MotionNumberField, text: String) -> Bool {
    guard let w = workspace else { return false }
    let started = field.editStartText, context = field.editContext
    field.endEditingRecord()
    if text == (started ?? field.shownText) { field.stringValue = field.shownText; return true }
    if let context {
      // Never retarget a typed value: it applies to the clips, project and playhead it was typed for.
      var changed: String?
      if context.items != plan.items { changed = "The selection changed while you were typing" }
      else if context.document != w.documentGeneration || context.history != w.editor.project.timelineHistory { changed = "The project changed while you were typing" }
      else if context.revision != w.editor.revision { changed = "The clip was edited while you were typing" }
      if let changed {
        field.stringValue = field.shownText
        w.motionStatus(changed + ", so nothing was changed")
        return false
      }
    }
    guard let value = MotionFieldText.parse(text) else {
      field.stringValue = field.shownText
      w.motionRefused(MotionEditError.outOfBounds("Type a number for \(title(of: field))"))
      return false
    }
    let ok: Bool
    switch field.name {
    case "focus.x": ok = w.setMotionFocusAxis(.u, percent: value)
    case "focus.y": ok = w.setMotionFocusAxis(.v, percent: value)
    default: ok = w.motionSetValue(field.name, display: value, at: context?.playhead)
    }
    if !ok { field.stringValue = field.shownText }
    refresh()
    return ok
  }
  func title(of field: MotionNumberField) -> String {
    switch field.name {
    case "focus.x": return "Focus X"
    case "focus.y": return "Focus Y"
    case "scale.all": return "Scale (All)"
    default: return (try? MotionPath.paths(forDisplay: field.name))?.first?.title ?? field.name
    }
  }
  func controlTextDidEndEditing(_ obj: Notification) {
    guard let field = obj.object as? MotionNumberField else { return }
    if reverting.remove(ObjectIdentifier(field)) != nil { field.endEditingRecord(); field.stringValue = field.shownText; return }
    commit(field, text: field.stringValue)
  }
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard let field = control as? MotionNumberField else { return false }
    if selector == #selector(NSResponder.insertNewline(_:)) || selector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) {
      commit(field, text: textView.string)
      // Return ends typing. Suppress the focus-loss notification's second commit so the next Cmd-Z
      // reaches the project immediately, even when this field editor has no typing undo available.
      reverting.insert(ObjectIdentifier(field))
      window?.makeFirstResponder(workspace?.root.timeline)
      reverting.remove(ObjectIdentifier(field))
      refresh()
      return true
    }
    // Chris 12/12 (Final Cut): Up / Down in the box nudge the value by 1 (Option 0.1, Shift 10) and apply it at once.
    if let direction = Self.arrowNudge(selector) {
      nudge(field, textView: textView, by: direction * Self.nudgeStep(NSApp.currentEvent))
      return true
    }
    if selector == #selector(NSResponder.cancelOperation(_:)) || selector == #selector(NSTextView.complete(_:)) {
      // Esc: the old value comes back and nothing is applied.
      reverting.insert(ObjectIdentifier(field))
      field.endEditingRecord()
      field.stringValue = field.shownText
      field.abortEditing()
      reverting.remove(ObjectIdentifier(field))
      window?.makeFirstResponder(nil)
      return true
    }
    return false
  }

  /// +1 for an Up-arrow command, -1 for Down, nil for anything else (every modifier variant AppKit sends for them).
  static func arrowNudge(_ selector: Selector) -> Double? {
    let ups: [Selector] = [#selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveUpAndModifySelection(_:)),
      #selector(NSResponder.moveToBeginningOfParagraph(_:)), #selector(NSResponder.moveParagraphBackwardAndModifySelection(_:))]
    let downs: [Selector] = [#selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveDownAndModifySelection(_:)),
      #selector(NSResponder.moveToEndOfParagraph(_:)), #selector(NSResponder.moveParagraphForwardAndModifySelection(_:))]
    if let e = NSApp.currentEvent, e.type == .keyDown { return e.keyCode == 126 ? 1 : e.keyCode == 125 ? -1 : nil }
    return ups.contains(selector) ? 1 : downs.contains(selector) ? -1 : nil
  }
  static func nudgeStep(_ event: NSEvent?) -> Double {
    guard let event, event.type == .keyDown else { return 1 }
    return event.modifierFlags.contains(.option) ? 0.1 : event.modifierFlags.contains(.shift) ? 10 : 1
  }
  /// Applies box value + delta as one undo step and leaves the box open on the new value, ready for the next press.
  func nudge(_ field: MotionNumberField, textView: NSTextView, by delta: Double) {
    guard let w = workspace, w.mutationsAllowed, let base = MotionFieldText.parse(textView.string) ?? scrubStart(field), base.isFinite else {
      Feedback.beep(reason: "number box nudge had no value", snapshot: workspace?.snapshotMode == true); return
    }
    let value = ((base + delta) * 100).rounded() / 100, at = field.editContext?.playhead
    let ok: Bool
    switch field.name {
    case "focus.x": ok = w.setMotionFocusAxis(.u, percent: value)
    case "focus.y": ok = w.setMotionFocusAxis(.v, percent: value)
    default: ok = w.motionSetValue(field.name, display: value, at: at)
    }
    refresh()
    guard ok else { return }
    textView.string = field.shownText
    field.rebaseEditing()
    textView.selectAll(nil)
  }

  // MARK: scrub (VI-03)

  /// The value a drag starts from: the box's value, or the first target's own value when "Mixed".
  func scrubStart(_ field: MotionNumberField) -> Double? {
    if let value = plan.sections.flatMap(\.rows).flatMap(\.fields).first(where: { $0.name == field.name })?.value { return value }
    guard let w = workspace, let id = plan.items.first, let shown = MotionEdits.evaluated(id, project: w.editor.project, playhead: w.playhead),
      let path = (try? MotionPath.paths(forDisplay: field.name))?.first else { return nil }
    return path.toDisplay(path.get(shown.transform))
  }
  private func beginScrub(_ field: MotionNumberField) -> Bool {
    guard let w = workspace, scrub == nil, let start = scrubStart(field),
      let session = MotionScrubSession.begin(host: w, name: field.name, unit: field.unit, items: Set(plan.items), start: start)
    else { Feedback.beep(reason:"motion scrub could not begin",snapshot:workspace?.snapshotMode == true); return false }
    session.session.onFinish = { [weak self, weak field] _ in
      guard let self else { return }
      self.scrub = nil; field?.scrubCancelled()
      for control in self.valueControls.values { control.endDialTracking() }
      self.refresh()
    }
    scrub = session; tickSeconds = []
    return true
  }
  private func moveScrub(_ field: MotionNumberField, dx: Double, flags: NSEvent.ModifierFlags) {
    guard let scrub, scrub.session.isActive else { return }
    let started = DispatchTime.now().uptimeNanoseconds
    if scrub.drag(deltaPoints: dx, fine: flags.contains(.option), coarse: flags.contains(.shift)) {
      field.stringValue = MotionFieldText.format(scrub.value, unit: field.unit)
      refreshLiveScaleAxes()
    }
    tickSeconds.append(Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9)
  }
  /// Use the actual preview, including mixed selections and paths skipped outside a keyed clip,
  /// so an unrelated refresh cannot replace the live Scale X/Y text with committed values.
  private func refreshLiveScaleAxes() {
    guard let scrub, scrub.name == "scale.all", scrub.session.isActive,
      let seq = try? Editor.current(scrub.session.baseline) else { return }
    let index = MotionIndex(seq), states = MotionPreviewStore.shared.snapshot().states
    for path in [MotionPath.scaleX, .scaleY] {
      let values = plan.items.compactMap { id -> Double? in
        guard let item = index.items[id], let p = index.placements[id] else { return nil }
        let tau = p.contains(scrub.playhead) ? p.content(at: scrub.playhead) ?? p.visibleContentStart : p.visibleContentStart
        let effective = MotionEval.state(states[id] ?? MotionModel.state(of: item), at: tau)
        return path.toDisplay(path.get(effective))
      }
      let texts=values.map { MotionFieldText.format($0,unit:.percent) }
      if let first = texts.first { field(path.rawValue)?.stringValue = texts.allSatisfy { $0 == first } ? first : "Mixed" }
      if let value=values.first,let control=valueControls[path.rawValue] {
        control.slider.actualValue=value;control.slider.doubleValue=value;control.slider.needsDisplay=true
      }
    }
  }
  private func endScrub(_ field: MotionNumberField, commit: Bool) {
    guard let scrub else { return }
    let refusal = scrub.refusal
    let outcome = scrub.finish(commit: commit)
    if outcome == .committed, let w = workspace, let note = MotionInspectorEdits.skippedNote(field.name, items: Set(plan.items), project: w.editor.project, playhead: w.playhead) {
      w.motionStatus(note)
    } else if outcome == .unchanged {
      // finish has cleared the session: invalidate any render still carrying an intermediate value.
      workspace?.motionPreviewEnded()
      if let refusal { workspace?.motionStatus(refusal) }
    }
    self.scrub = nil
    refresh()
  }
  /// Esc during a scrub (Workspace.key): no undo step, the boxes show the committed values again.
  func cancelScrub() {
    guard let scrub else { return }
    scrub.finish(commit: false)
    for f in allFields { f.scrubCancelled() }
    self.scrub = nil
    refresh()
  }
}

// MARK: - The Moves menu (VI-04 inspector popup and VI-05 Clip ▸ Moves): one controller, rebuilt on open

@MainActor final class MovesMenuController: NSObject, NSMenuDelegate, NSMenuItemValidation {
  weak var workspace: Workspace?
  init(_ workspace: Workspace) { self.workspace = workspace }
  /// What the last build of the menu showed for the saved moves (self-test evidence).
  private(set) var listedMoves: [UUID] = [], listedRefusal: String?
  private enum Tag: Int { case punch = 1, push, snap, pan, saved, save, manage, focus, clearFocus, clearMoves, settings }

  func menuNeedsUpdate(_ menu: NSMenu) { populate(menu, titleItem: menu.items.first?.title == "Moves" && menu.supermenu == nil) }
  /// No item here has a key equivalent: AppKit must not rebuild the menu (a store read) on every keystroke.
  func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent, target: AutoreleasingUnsafeMutablePointer<AnyObject?>, action: UnsafeMutablePointer<Selector?>) -> Bool { false }
  /// The saved moves are read from the store every time the menu opens (never from an earlier list);
  /// an unreadable or newer library shows its plain refusal instead of an empty list.
  func populate(_ menu: NSMenu, titleItem: Bool) {
    menu.removeAllItems()
    menu.autoenablesItems = true
    if titleItem { menu.addItem(withTitle: "Moves", action: nil, keyEquivalent: "") }
    func add(_ title: String, _ tag: Tag, to target: NSMenu = menu) -> NSMenuItem {
      let item = target.addItem(withTitle: title, action: #selector(choose(_:)), keyEquivalent: "")
      item.target = self; item.tag = tag.rawValue
      return item
    }
    _ = add("Punch-In", .punch); _ = add("Push-In", .push); _ = add("Snap Zoom", .snap)
    let pan = menu.addItem(withTitle: "Pan", action: nil, keyEquivalent: "")
    let directions = NSMenu(title: "Pan")
    for direction in PanDirection.allCases {
      let item = add(direction.rawValue.capitalized, .pan, to: directions)
      item.representedObject = direction.rawValue
    }
    pan.submenu = directions
    menu.addItem(.separator())
    listedMoves = []; listedRefusal = nil
    do {
      guard let store = workspace?.movesStore else { throw MotionEditError.invalid("Saved moves aren't available here") }
      let saved = try store.load()
      if saved.isEmpty {
        let none = menu.addItem(withTitle: "No saved moves yet", action: nil, keyEquivalent: ""); none.isEnabled = false
      }
      for move in saved {
        let item = add(move.name, .saved); item.representedObject = move.id
        listedMoves.append(move.id)
      }
    } catch {
      listedRefusal = String(describing: error)
      let refused = menu.addItem(withTitle: "Saved moves unavailable", action: nil, keyEquivalent: "")
      refused.isEnabled = false; refused.toolTip = listedRefusal
      workspace?.motionStatus(listedRefusal ?? "")
    }
    workspace?.takeMovesNotice()
    _ = add("Save as My Move…", .save); _ = add("Manage My Moves…", .manage)
    menu.addItem(.separator())
    _ = add("Set Focus Point", .focus); _ = add("Clear Focus Point", .clearFocus)
    _ = add("Clear Moves", .clearMoves); _ = add("Move Settings…", .settings)
  }
  @objc func choose(_ item: NSMenuItem) {
    guard let w = workspace, let tag = Tag(rawValue: item.tag) else { return }
    let defaults = w.moveDefaults
    switch tag {
    case .punch: w.applyMove(defaults.request(.punchIn))
    case .push: w.applyMove(defaults.request(.pushIn))
    case .snap: w.applyMove(defaults.request(.snapZoom))
    case .pan:
      guard let raw = item.representedObject as? String, let direction = PanDirection(rawValue: raw) else { return }
      w.applyMove(defaults.request(.pan, direction: direction))
    case .saved: if let id = item.representedObject as? UUID { w.applySavedMove(id: id) }
    case .save: w.showSaveMyMove()
    case .manage: w.showManageMyMoves()
    case .focus: w.beginFocusPick()
    case .clearFocus: w.setMotionFocus(nil)
    case .clearMoves: w.motionClearMoves()
    case .settings: w.showMoveSettings()
    }
  }
  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    guard let w = workspace, let tag = Tag(rawValue: item.tag) else { return true }
    switch tag {
    case .manage, .settings: return NSApp.modalWindow == nil
    case .save: return w.mutationsAllowed && w.motionTargets.count == 1
    default: return w.mutationsAllowed && !w.motionTargets.isEmpty
    }
  }
}

// MARK: - Move Settings (MV-08)

/// The Move Settings form. Each Amount and Duration box is checked when it is left; a value the
/// moves would refuse (a duration under 2 frames at this project's rate, NaN, an amount out of range)
/// puts the box back to its last good value and says why (MV-C8: the field reverts).
@MainActor final class MoveSettingsForm: NSObject, NSTextFieldDelegate {
  private(set) var values: MoveDefaults
  let rate: FrameRate
  let view = NSView(frame: NSRect(x: 0, y: 0, width: 470, height: 212))
  let reason = NSTextField(wrappingLabelWithString: "")
  private(set) var amountFields: [MoveKind: NSTextField] = [:]
  private(set) var durationFields: [MoveKind: NSTextField] = [:]
  private(set) var durationModes: [MoveKind: NSPopUpButton] = [:], startModes: [MoveKind: NSPopUpButton] = [:], easeModes: [MoveKind: NSPopUpButton] = [:]
  private let savedStart = NSPopUpButton()
  /// The last reason a box was put back (self-test evidence).
  private(set) var lastRefusal: String?
  init(_ values: MoveDefaults, rate: FrameRate) {
    self.values = values; self.rate = rate
    super.init()
    let rowsTop: CGFloat = 186
    func label(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, bold: Bool = false) {
      let l = NSTextField(labelWithString: text); l.font = bold ? .boldSystemFont(ofSize: 11) : .systemFont(ofSize: 11)
      l.frame = NSRect(x: x, y: y, width: width, height: 17); view.addSubview(l)
    }
    func popup(_ titles: [String], _ x: CGFloat, _ y: CGFloat, _ width: CGFloat) -> NSPopUpButton {
      let p = NSPopUpButton(frame: NSRect(x: x, y: y - 3, width: width, height: 24)); p.addItems(withTitles: titles)
      p.font = .systemFont(ofSize: 11); view.addSubview(p); return p
    }
    label("Move", 0, rowsTop, 80, bold: true); label("Amount %", 82, rowsTop, 64, bold: true); label("Duration", 150, rowsTop, 150, bold: true)
    label("Start", 304, rowsTop, 80, bold: true); label("Ease", 388, rowsTop, 80, bold: true)
    for (i, kind) in MoveKind.allCases.filter({ $0 != .blurPunchIn }).enumerated() {
      let y = rowsTop - 28 - CGFloat(i) * 28, request = values.request(kind)
      label(MoveRequest(kind).title.trimmingCharacters(in: .whitespaces), 0, y, 80)
      let amount = NSTextField(string: MotionFieldText.format(request.amount ?? 0, unit: .percent).replacingOccurrences(of: " %", with: ""))
      amount.frame = NSRect(x: 82, y: y - 2, width: 60, height: 21); amount.delegate = self; view.addSubview(amount)
      amountFields[kind] = amount
      if kind == .pushIn || kind == .pan {
        let mode = popup(["Whole clip", "Seconds"], 150, y, 96)
        let seconds = NSTextField(string: "")
        if case .seconds(let s)? = request.duration { mode.selectItem(at: 1); seconds.stringValue = String(format: "%g", s) }
        seconds.frame = NSRect(x: 250, y: y - 2, width: 48, height: 21); seconds.delegate = self; seconds.placeholderString = "s"
        view.addSubview(seconds)
        mode.target = self; mode.action = #selector(modeChanged(_:))
        durationModes[kind] = mode; durationFields[kind] = seconds
        let ease = popup(["Smooth", "Linear", "Ease out"], 388, y, 82)
        ease.selectItem(at: [MoveEase.smooth, .linear, .easeOut].firstIndex(of: request.ease ?? .smooth) ?? 0)
        easeModes[kind] = ease
      } else if kind == .snapZoom {
        label("6 frames", 150, y, 96)
      }
      if kind != .punchIn {
        let start = popup(["Clip start", "Playhead"], 304, y, 80)
        start.selectItem(at: request.start == .playhead ? 1 : 0)
        startModes[kind] = start
      }
    }
    label("Saved moves start at", 0, 46, 150)
    savedStart.frame = NSRect(x: 150, y: 43, width: 110, height: 24); savedStart.addItems(withTitles: ["Clip start", "Playhead"])
    savedStart.selectItem(at: values.savedMoveStart == .playhead ? 1 : 0); savedStart.font = .systemFont(ofSize: 11)
    view.addSubview(savedStart)
    reason.frame = NSRect(x: 0, y: 0, width: 470, height: 36); reason.textColor = .systemRed; reason.font = .systemFont(ofSize: 11)
    view.addSubview(reason)
    syncModes()
  }
  @objc private func modeChanged(_ sender: NSPopUpButton) { syncModes() }
  private func syncModes() {
    for (kind, mode) in durationModes { durationFields[kind]?.isEnabled = mode.indexOfSelectedItem == 1 }
  }
  func controlTextDidEndEditing(_ obj: Notification) {
    guard let field = obj.object as? NSTextField else { return }
    check(field)
  }
  /// Checks one box against the move rules; a refused value reverts the box. true = accepted.
  @discardableResult func check(_ field: NSTextField) -> Bool {
    do {
      if let kind = amountFields.first(where: { $0.value === field })?.key {
        guard let value = MotionFieldText.parse(field.stringValue) else { throw MotionEditError.outOfBounds("Type a number for the \(MoveRequest(kind).title.trimmingCharacters(in: .whitespaces)) amount") }
        let accepted = try MoveDefaults.amount(value, kind: kind)
        set(kind) { $0.amount = accepted }
      } else if let kind = durationFields.first(where: { $0.value === field })?.key {
        guard durationModes[kind]?.indexOfSelectedItem == 1 else { return true }
        let duration = try MoveDefaults.duration(field.stringValue, rate: rate)
        set(kind) { $0.duration = duration }
      }
      lastRefusal = nil; reason.stringValue = ""
      return true
    } catch {
      lastRefusal = String(describing: error)
      reason.stringValue = lastRefusal ?? ""
      revert(field)
      return false
    }
  }
  private func revert(_ field: NSTextField) {
    if let kind = amountFields.first(where: { $0.value === field })?.key {
      field.stringValue = String(format: "%g", values.request(kind).amount ?? 0)
    } else if let kind = durationFields.first(where: { $0.value === field })?.key {
      if case .seconds(let s)? = values.request(kind).duration { field.stringValue = String(format: "%g", s) } else { field.stringValue = "" }
    }
  }
  private func set(_ kind: MoveKind, _ change: (inout MoveRequest) -> Void) {
    switch kind {
    case .punchIn: change(&values.punchIn)
    case .pushIn: change(&values.pushIn)
    case .snapZoom: change(&values.snapZoom)
    case .pan: change(&values.pan)
    case .blurPunchIn: break  // measured move: fixed, no settings row
    }
  }
  /// Save: every box is checked once more (a box still being typed in counts), then the popups are read.
  func finish() -> MoveDefaults {
    lastRefusal = nil
    var refusals: [String] = []
    for field in Array(amountFields.values) + Array(durationFields.values) where !check(field) { refusals.append(lastRefusal ?? "") }
    lastRefusal = refusals.first
    for (kind, mode) in durationModes {
      if mode.indexOfSelectedItem == 0 { set(kind) { $0.duration = .wholeClip } }
      else if case .wholeClip? = values.request(kind).duration {
        // "Seconds" chosen with no accepted number yet: keep the whole clip and say so.
        set(kind) { $0.duration = .wholeClip }
        lastRefusal = MotionEditError.badDuration.description
      }
    }
    for (kind, start) in startModes { set(kind) { $0.start = start.indexOfSelectedItem == 1 ? .playhead : .clip } }
    for (kind, ease) in easeModes { set(kind) { $0.ease = [MoveEase.smooth, .linear, .easeOut][max(0, ease.indexOfSelectedItem)] } }
    values.savedMoveStart = savedStart.indexOfSelectedItem == 1 ? .playhead : .clip
    return values
  }
}
