import AppKit
import EditBetterCore

// WO-06 lane 2 (9.1): the shared row-panel base, a value box that commits once, and the Transition panel.
// Every control builds its edit through `KitTransitionEdits` / `KitFadeEdits` / `KitTitleEdits` (Core), the same
// builders Claude's commands use (KC-C1). Each control exposes its action method (the hand path the parity
// check calls). One edit = one undo step; a refused value reverts the box and says why in the status bar.

/// A one-line value box: Return or leaving the box commits once if the text changed; Esc puts the old text back.
@MainActor final class KitCommitField: NSTextField, NSTextFieldDelegate {
  var committed: ((String) -> Void)?
  /// Called on every keystroke (title text previews through KitPreviewStore).
  var typing: ((String) -> Void)?
  var cancelled: (() -> Void)?
  /// The text the box showed when it was last set from the project.
  var shownText = ""
  /// True while a commit is running: the panel's refresh (a refusal putting the old value back, or the normalised new one)
  /// must reach the box even though its field editor is still attached (the end of editing is what triggered the commit).
  private(set) var committing = false
  override init(frame: NSRect) {
    super.init(frame: frame)
    delegate = self; target = self; action = #selector(returnPressed)
    InspectorStyle.field(self)
    isEditable = true; isSelectable = true; usesSingleLineMode = true
    (cell as? NSTextFieldCell)?.isScrollable = true
  }
  required init?(coder: NSCoder) { fatalError("Programmatic field") }
  var isBeingEdited: Bool { currentEditor() != nil }
  /// Sets the project's value; never overwrites text the person is typing.
  func show(_ text: String, force: Bool = false) {
    shownText = text
    if force || committing || !isBeingEdited { stringValue = text }
  }
  @objc func returnPressed() { commitIfChanged() }
  func commitIfChanged() {
    guard stringValue != shownText else { cancelled?(); return }
    let text = stringValue
    shownText = text
    committing = true; defer { committing = false }
    committed?(text)
  }
  func controlTextDidChange(_ notification: Notification) { typing?(stringValue) }
  func controlTextDidEndEditing(_ notification: Notification) { commitIfChanged() }
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    if selector == #selector(NSResponder.cancelOperation(_:)) {
      stringValue = shownText; cancelled?()
      window?.makeFirstResponder(nil)
      return true
    }
    return false
  }
}

/// Rows of "label · control" under one heading; the owner decides what is hidden.
@MainActor class KitPanel: NSView {
  struct Row { var label: NSTextField?; var control: NSView?; var extra: NSView?; var height: CGFloat; var heading: Bool }
  private(set) var rows: [Row] = []
  var hiddenRows = Set<Int>() { didSet { rebuildKeyViewChain() } }
  weak var workspace: Workspace?
  override var isFlipped: Bool { true }
  static let labelX: CGFloat = 27, controlX: CGFloat = 119
  func makeLabel(_ text: String, heading: Bool = false) -> NSTextField {
    let f = NSTextField(labelWithString: text); InspectorStyle.label(f, heading: heading); return f
  }
  @discardableResult func add(_ label: String?, _ control: NSView?, extra: NSView? = nil, height: CGFloat = 22, heading: Bool = false) -> Int {
    let l = label.map { makeLabel($0, heading: heading) }
    for v in [l, control, extra] as [NSView?] { if let v { addSubview(v) } }
    rows.append(Row(label: l, control: control, extra: extra, height: height, heading: heading))
    rebuildKeyViewChain()
    return rows.count - 1
  }
  /// Row visibility is authoritative here; layout may not have hidden the views yet.
  private func rebuildKeyViewChain() {
    var chain: [NSTextField] = []
    for (i, row) in rows.enumerated() {
      for case let field as NSTextField in [row.control, row.extra].compactMap({ $0 }) where field.isEditable {
        field.nextKeyView = nil
        if !hiddenRows.contains(i) { chain.append(field) }
      }
    }
    for (i, field) in chain.enumerated() { field.nextKeyView = chain[(i + 1) % chain.count] }
  }
  func popup(_ titles: [String], _ action: Selector) -> NSPopUpButton {
    let p = NSPopUpButton(frame: .zero, pullsDown: false)
    p.addItems(withTitles: titles); p.controlSize = .small; p.font = .systemFont(ofSize: 11)
    styleInspectorAction(p)
    p.target = self; p.action = action; return p
  }
  func field(_ right: Bool = true, committed: @escaping (String) -> Void) -> KitCommitField {
    let f = KitCommitField(frame: .zero); f.alignment = right ? .right : .left; f.committed = committed; return f
  }
  func checkbox(_ title: String, _ action: Selector) -> InspectorCheckbox {
    let b = InspectorCheckbox(checkboxWithTitle: title, target: self, action: action); return b
  }
  func well(_ action: Selector) -> NSColorWell {
    let w = NSColorWell(style: .minimal); w.target = self; w.action = action; return w
  }
  func button(_ title: String, _ action: Selector) -> NSButton {
    let b = NSButton(title: title, target: self, action: action); b.controlSize = .small; b.font = .systemFont(ofSize: 11); b.bezelStyle = .rounded; styleInspectorAction(b); return b
  }
  var contentHeight: CGFloat {
    rows.indices.filter { !hiddenRows.contains($0) }.reduce(CGFloat(6)) { $0 + rows[$1].height + 2 } + 4
  }
  override func layout() {
    super.layout()
    var y: CGFloat = 6
    let w = bounds.width
    for (i, row) in rows.enumerated() {
      let hide = hiddenRows.contains(i)
      for v in [row.label, row.control, row.extra] as [NSView?] { v?.isHidden = hide }
      guard !hide else { continue }
      if row.heading {
        row.label?.frame = NSRect(x: 12, y: y, width: w - 24, height: row.height)
        row.control?.frame = NSRect(x: 12, y: y, width: w - 24, height: row.height)
      } else if row.label == nil {
        row.control?.frame = NSRect(x: Self.labelX, y: y, width: max(10, w - Self.labelX - 9), height: row.height)
      } else {
        row.label?.frame = NSRect(x: Self.labelX, y: y, width: Self.controlX - Self.labelX - 4, height: row.height - 2)
        let right = w - 9
        if let extra = row.extra {
          let ew: CGFloat = max(28, min(70, extra.fittingSize.width))
          extra.frame = NSRect(x: right - ew, y: y, width: ew, height: row.height)
          row.control?.frame = NSRect(x: Self.controlX, y: y, width: max(20, right - ew - 4 - Self.controlX), height: row.height)
        } else {
          row.control?.frame = NSRect(x: Self.controlX, y: y, width: max(20, right - Self.controlX), height: row.height)
        }
      }
      y += row.height + 2
    }
  }
}

@MainActor final class TransitionInspector: KitPanel {
  private(set) var transitionID: UUID?
  private let heading = NSTextField(labelWithString: "")
  private var kind: NSPopUpButton!, direction: NSPopUpButton!, dipColor: NSColorWell!, duration: KitCommitField!
  private var readout: NSTextField!, crossfade: InspectorCheckbox!, fadeIn: NSPopUpButton!, fadeOut: NSPopUpButton!
  private var rowDirection = 0, rowColor = 0, rowBlur = 0, rowZoom = 0
  private var blur: KitCommitField!, zoom: KitCommitField!
  private var suppress = false
  private var kinds: [KitTransitionChoice] = []
  static let shapes: [FadeShape] = [.linear, .sCurve, .plus3dB, .minus3dB]

  override init(frame: NSRect) {
    super.init(frame: frame)
    InspectorStyle.label(heading, heading: true)
    kind = popup([], #selector(kindChanged(_:)))
    direction = popup(["Left", "Right", "Up", "Down"], #selector(directionChanged(_:)))
    dipColor = well(#selector(dipColorChanged(_:)))
    duration = field { [weak self] text in self?.durationCommitted(text) }
    blur = field { [weak self] text in self?.setBlur(text) }
    zoom = field { [weak self] text in self?.setZoom(text) }
    readout = makeLabel(""); readout.font = .systemFont(ofSize: 10); readout.textColor = InspectorStyle.dim
    crossfade = checkbox("Audio Crossfade", #selector(crossfadeChanged(_:)))
    fadeIn = popup(Self.shapes.map(\.label), #selector(fadeInChanged(_:)))
    fadeOut = popup(Self.shapes.map(\.label), #selector(fadeOutChanged(_:)))
    add(nil, heading, height: 20, heading: true)
    add("Transition", kind)
    rowDirection = add("Direction", direction)
    rowColor = add("Dip Color", dipColor)
    add("Duration", duration)
    rowZoom = add("Zoom", zoom)
    rowBlur = add("Blur", blur)
    add(nil, readout, height: 16)
    add("Audio", crossfade)
    add("Fade In Type", fadeIn)
    add("Fade Out Type", fadeOut)
  }
  required init?(coder: NSCoder) { fatalError("Programmatic panel") }

  func refresh(id: UUID) {
    guard let w = workspace, let t = KitSelection.transition(id, in: w.project) else { transitionID = nil; return }
    transitionID = id; suppress = true; defer { suppress = false }
    let rate = w.project.settings.frameRate
    heading.attributedStringValue=NSAttributedString(string:KitTransitionChoice.heading(t),attributes:[
      .font:Night.labelFont(size:Night.labelSize) as NSFont,.kern:Night.labelTracking,.foregroundColor:InspectorStyle.title,
    ])
    kinds = KitTransitionChoice.choices(for: t)
    kind.removeAllItems(); kind.addItems(withTitles: kinds.map(\.title))
    kind.selectItem(at: kinds.firstIndex(of: .current(t)) ?? 0)
    let dirs: [TransitionDirection] = [.left, .right, .up, .down]
    direction.selectItem(at: t.direction.flatMap { dirs.firstIndex(of: $0) } ?? 0)
    let rgb = t.color ?? [0, 0, 0]
    dipColor.color = NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
    duration.show(KitInspectorText.formatSeconds(t.duration))
    blur.show(KitTransitionEdits.formatBlur(t))
    zoom.show(KitTransitionEdits.formatAmount(t))
    readout.stringValue = w.timecode(t.duration) + " · " + KitInspectorText.formatFrames(t.duration, rate: rate)
    crossfade.state = t.audioCrossfade ? .on : .off
    fadeIn.selectItem(at: Self.shapes.firstIndex(of: t.fadeInType) ?? 1)
    fadeOut.selectItem(at: Self.shapes.firstIndex(of: t.fadeOutType) ?? 1)
    let editable = w.mutationsAllowed
    for c in [kind, direction, fadeIn, fadeOut] as [NSControl] { c.isEnabled = editable }
    dipColor.isEnabled = editable; duration.isEnabled = editable; blur.isEnabled = editable; zoom.isEnabled = editable; crossfade.isEnabled = editable
    fadeIn.isEnabled = editable && t.audioCrossfade; fadeOut.isEnabled = editable && t.audioCrossfade
    hiddenRows = []
    if t.kind != .slide && t.kind != .push { hiddenRows.insert(rowDirection) }
    if t.kind != .dipToColor { hiddenRows.insert(rowColor) }
    if t.motion != .whip && t.kind != .zoomThrough { hiddenRows.insert(rowBlur) }  // the Blur row is for a whip or a zoom-through
    if t.kind != .zoomThrough { hiddenRows.insert(rowZoom) }  // FX-ZOOM: how far the zoom-through zooms at the cut
    needsLayout = true
  }

  /// Hand-path entry: build with the shared builder, apply as ONE step; a refusal reverts the controls and says why.
  func perform(_ build: (Project, UUID) throws -> EditOperation?) {
    guard !suppress, let w = workspace, let id = transitionID else { return }
    do { if let op = try build(w.project, id) { w.apply(op) } else { refresh(id: id) } }
    catch { w.kitStatus(KitInspectorText.plain(error)); refresh(id: id) }
  }
  func durationCommitted(_ text: String) { perform { try KitTransitionEdits.setDuration(project: $0, id: $1, text: text) } }
  /// The Blur row (whip only): 0 to 100 %, one undo step; a value out of range reverts the box and says why.
  func setBlur(_ text: String) { perform { try KitTransitionEdits.setWhipBlur(project: $0, id: $1, text: text) } }
  /// FX-ZOOM: the Zoom row (zoom-through only): 1.2x to 4x, one undo step; out of range reverts the box and says why.
  func setZoom(_ text: String) {
    // FXZ-APP fail-first only (the app self-test sets both): the Zoom box stops committing.
    let env = ProcessInfo.processInfo.environment
    if env["EDITBETTER_FXZOOM_SELFTEST"] == "1" && env["EB_FAULT_FXZ_NOCOMMIT"] == "1" { return }
    perform { try KitTransitionEdits.setZoomAmount(project: $0, id: $1, text: text) }
  }
  func setKind(_ choice: KitTransitionChoice) { perform { try KitTransitionEdits.setKind(project: $0, id: $1, choice: choice) } }
  func setDirection(_ d: TransitionDirection) { perform { try KitTransitionEdits.setDirection(project: $0, id: $1, direction: d) } }
  func setAudioCrossfade(_ on: Bool) { perform { try KitTransitionEdits.setAudioCrossfade(project: $0, id: $1, on: on) } }
  func setFadeInType(_ s: FadeShape) { perform { try KitTransitionEdits.setFadeInType(project: $0, id: $1, shape: s) } }
  func setFadeOutType(_ s: FadeShape) { perform { try KitTransitionEdits.setFadeOutType(project: $0, id: $1, shape: s) } }
  func setDipColor(_ rgb: [Double]) { perform { try KitTransitionEdits.setDipColor(project: $0, id: $1, rgb: rgb) } }

  @objc func kindChanged(_ s: NSPopUpButton) { if kinds.indices.contains(s.indexOfSelectedItem) { setKind(kinds[s.indexOfSelectedItem]) } }
  @objc func directionChanged(_ s: NSPopUpButton) { setDirection([.left, .right, .up, .down][max(0, s.indexOfSelectedItem)]) }
  @objc func crossfadeChanged(_ s: NSButton) { setAudioCrossfade(s.state == .on) }
  @objc func fadeInChanged(_ s: NSPopUpButton) { setFadeInType(Self.shapes[max(0, s.indexOfSelectedItem)]) }
  @objc func fadeOutChanged(_ s: NSPopUpButton) { setFadeOutType(Self.shapes[max(0, s.indexOfSelectedItem)]) }
  @objc func dipColorChanged(_ s: NSColorWell) {
    guard let c = s.color.usingColorSpace(.sRGB) else { return }
    setDipColor([Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)].map { min(1, max(0, $0)) })
  }
  // Proof access.
  var proofHeading: String { heading.stringValue }
  var proofDurationField: KitCommitField { duration }
  var proofZoomField: KitCommitField { zoom }
  var proofBlurField: KitCommitField { blur }
  var proofRowsShown: [String] { rows.indices.filter { !hiddenRows.contains($0) }.compactMap { rows[$0].label?.stringValue } }
}
