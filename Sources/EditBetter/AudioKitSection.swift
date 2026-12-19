import AppKit
import EditBetterCore

// WO-06 lane 2 (AF-02 inspector half, Night A): Fade In / Fade Out under the Audio tab. A length in seconds
// ("1.5") or frames ("30f"); 0 or empty removes the fade; the shape popup and "Reset" (clears the part a blade used
// up) are one undo step each. The volume diamond and the video fade rows are Night B.

@MainActor final class AudioKitSection: KitPanel {
  private(set) var ids: [UUID] = []
  private var lengthIn: KitCommitField!, lengthOut: KitCommitField!
  private var shapeIn: NSPopUpButton!, shapeOut: NSPopUpButton!, resetIn: NSButton!, resetOut: NSButton!
  private var suppress = false
  /// FX-DUCK: "Duck under voice" on the selected music clips, and the plain warning when speech has no transcript.
  private(set) var duck: InspectorCheckbox!
  private(set) var duckNote: NSTextField!
  private var duckNoteRow = 0
  static let shapes: [FadeShape] = [.linear, .sCurve, .plus3dB, .minus3dB]

  override init(frame: NSRect) {
    super.init(frame: frame)
    add(nil, makeLabel("Fades", heading: true), height: 20, heading: true)
    lengthIn = field { [weak self] t in self?.setLength(.in, t) }
    shapeIn = popup(Self.shapes.map(\.label), #selector(shapeInChanged(_:)))
    resetIn = button("Reset Fade In", #selector(resetInClicked))
    lengthOut = field { [weak self] t in self?.setLength(.out, t) }
    shapeOut = popup(Self.shapes.map(\.label), #selector(shapeOutChanged(_:)))
    resetOut = button("Reset Fade Out", #selector(resetOutClicked))
    add("Fade In", lengthIn); add("Shape", shapeIn); add(nil, resetIn)
    add("Fade Out", lengthOut); add("Shape", shapeOut); add(nil, resetOut)
    add(nil, makeLabel("Music", heading: true), height: 20, heading: true)
    duck = checkbox("Duck under voice", #selector(duckClicked(_:)))
    if ProcessInfo.processInfo.environment["EB_FAULT_DUCK_NOWIRE"] == "1" { duck.action = nil }   // FXDUCK-INSP fail-first only
    duck.toolTip = "The music dips whenever someone talks and comes back up in the pauses (follows every cut)"
    add(nil, duck)
    duckNote = makeLabel(""); duckNote.textColor = .systemOrange; duckNote.lineBreakMode = .byWordWrapping; duckNote.maximumNumberOfLines = 3
    duckNoteRow = add(nil, duckNote, height: 44)
  }
  required init?(coder: NSCoder) { fatalError("Programmatic panel") }

  func refresh(ids: [UUID]) {
    self.ids = ids
    guard let w = workspace else { return }
    suppress = true; defer { suppress = false }
    let editable = w.mutationsAllowed && !ids.isEmpty
    for (edge, field, shape, reset) in [(FadeEdge.in, lengthIn!, shapeIn!, resetIn!), (.out, lengthOut!, shapeOut!, resetOut!)] {
      let s = KitFadeEdits.state(project: w.project, ids: ids, edge: edge)
      field.show(s.lengthMixed ? "Mixed" : (s.length.map { KitInspectorText.formatSeconds($0) } ?? "0 s"))
      shape.selectItem(at: s.shape.flatMap { Self.shapes.firstIndex(of: $0) } ?? Self.shapes.firstIndex(of: KitPreferences.defaultFadeShape()) ?? 1)
      field.isEnabled = editable
      shape.isEnabled = editable && s.length != nil
      reset.isEnabled = editable && s.hasHidden
    }
    // Duck under voice: on when every selected clip ducks; dialogue clips can't (they are what the music ducks under).
    let seq = try? Editor.current(w.project)
    let clips = ids.compactMap { id -> (TimelineItem, AssetClip)? in
      guard let it = seq.flatMap({ TimelineAccess.item(id, in: $0) }), case .asset(let c) = it.content else { return nil }
      return (it, c)
    }
    let music = !clips.isEmpty && clips.allSatisfy { $0.1.effectiveRole(in: w.project) != .dialogue && $0.0.captionSource != true }
    let on = music && clips.allSatisfy { $0.1.ducking?.on == true }
    duck.state = on ? .on : .off
    duck.isEnabled = editable && music
    let warnings = on ? MusicDuckingPlan.warnings(project: w.project, sequencePath: w.project.timelineHistory) : []
    duckNote.stringValue = warnings.first ?? ""
    if warnings.isEmpty { hiddenRows.insert(duckNoteRow) } else { hiddenRows.remove(duckNoteRow) }
    needsLayout = true
  }

  func perform(_ build: (Project) throws -> EditOperation?) {
    guard !suppress, let w = workspace else { return }
    do { if let op = try build(w.project) { w.apply(op) } else { refresh(ids: ids) } }
    catch { w.kitStatus(KitInspectorText.plain(error)); refresh(ids: ids) }
  }
  // Hand-path actions (the parity check calls these).
  func setLength(_ edge: FadeEdge, _ text: String) {
    if text == "Mixed" { refresh(ids: ids); return }
    perform { try KitFadeEdits.setLength(project: $0, ids: ids, edge: edge, text: text) }
  }
  func setShape(_ edge: FadeEdge, _ shape: FadeShape) { perform { try KitFadeEdits.setShape(project: $0, ids: ids, edge: edge, shape: shape) } }
  func reset(_ edge: FadeEdge) { perform { try KitFadeEdits.reset(project: $0, ids: ids, edge: edge) } }
  @objc func shapeInChanged(_ s: NSPopUpButton) { setShape(.in, Self.shapes[max(0, s.indexOfSelectedItem)]) }
  @objc func shapeOutChanged(_ s: NSPopUpButton) { setShape(.out, Self.shapes[max(0, s.indexOfSelectedItem)]) }
  /// Hand path (the FXDUCK user-path check clicks the box): one undo step, the same builder as `set_music_ducking`.
  func setDucking(_ on: Bool) {
    perform { try KitEdits.setDucking(Set(ids), KitEdits.duckingToggle(ids, on: on, project: $0), project: $0) }
  }
  @objc func duckClicked(_ b: NSButton) { setDucking(b.state == .on) }
  @objc func resetInClicked() { reset(.in) }
  @objc func resetOutClicked() { reset(.out) }
  // Proof access.
  var proofLengthField: (FadeEdge) -> KitCommitField { { $0 == .in ? self.lengthIn : self.lengthOut } }
}

/// WO-06 Night B (AF-04, inspector half): the Volume row's keyframe diamond and the jump arrows, WO-05's pattern.
/// The diamond adds or removes a volume key at the playhead; the arrows jump the playhead to the previous / next key.
/// Everything it edits goes through `VolumeKeyRowEdits` (the same `KitEdits` builders Claude uses), one undo step.
@MainActor final class VolumeKeyRow: NSView {
  let previous = NSButton(title: "◀", target: nil, action: nil), next = NSButton(title: "▶", target: nil, action: nil)
  let key = InspectorKeyButton(title: "◇", target: nil, action: nil)
  private let label = NSTextField(labelWithString: "Keyframe")
  override var isFlipped: Bool { true }
  override init(frame: NSRect) {
    super.init(frame: frame)
    InspectorStyle.label(label)
    for b in [previous, next, key] { b.contentTintColor=InspectorStyle.label;b.isBordered = false; b.font = .systemFont(ofSize: 11); addSubview(b) }
    previous.toolTip = "Previous volume keyframe"; next.toolTip = "Next volume keyframe"
    for v in [label] as [NSView] { addSubview(v) }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic volume key row") }
  func configure(target: AnyObject, key keyAction: Selector, previous prevAction: Selector, next nextAction: Selector) {
    key.target = target; key.action = keyAction; previous.target = target; previous.action = prevAction; next.target = target; next.action = nextAction
  }
  /// `writable` = the document accepts edits.
  func show(_ plan: VolumeKeyRowPlan?, writable: Bool) {
    guard let plan else { return }
    key.title = plan.mark == .all ? "◆" : plan.mark == .some ? "◈" : "◇"
    key.isEnabled = writable && plan.canKey
    key.toolTip = plan.canKey ? (plan.mark == .all ? "Remove the volume keyframe at the playhead" : "Add a volume keyframe at the playhead")
      : MotionEditError.playheadOutsideItem.description
    previous.isEnabled = plan.previous != nil; next.isEnabled = plan.next != nil
    previous.isHidden = plan.previous == nil; next.isHidden = plan.next == nil
    key.needsDisplay = true
  }
  override func layout() {
    super.layout()
    label.frame = NSRect(x: 0, y: 1, width: 92, height: 18)
    previous.frame = NSRect(x: 92, y: 0, width: 16, height: 20)
    key.frame = NSRect(x: 110, y: 0, width: 20, height: 20)
    next.frame = NSRect(x: 132, y: 0, width: 16, height: 20)
  }
  // Proof access.
  var proofKeyTitle: String { key.title }
}
