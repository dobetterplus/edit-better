import AppKit
import EditBetterCore

// WO-07 lane L2-A (IN-02): the keyer's inspector editor, in Final Cut's order (A3 §1): the key colour (swatch, auto /
// picked, Sample, eyedropper), View (Composite / Matte / Original), the main sliders, Invert, Mix. Every control calls a
// `Workspace+KeyerMenu` action or the shared colour session (one undo step per gesture, Esc = none). Views only.
@MainActor final class KeyerEditorView: NSView {
  weak var workspace: Workspace?
  private(set) var effect: Effect?, items: [TimelineItem] = []
  let keyTitle = NSTextField(labelWithString: "Key Color")
  /// The key shown as the screen colour at Y = 0.5 (`swatchComponents`), a plain layer colour.
  let swatch = NSView()
  let keyState = NSTextField(labelWithString: "")
  let hint = NSTextField(wrappingLabelWithString: "Click the green in the viewer, or Sample.")
  let sample = NSButton(title: "Sample", target: nil, action: nil)
  let eyedropper = NSButton(title: "", target: nil, action: nil)
  let viewLabel = NSTextField(labelWithString: "View")
  /// First item "Composite" (ParitySelfTest's scope search takes the first popup whose FIRST item is "View").
  let viewPopup = NSPopUpButton()
  let invert = InspectorCheckbox(checkboxWithTitle: "Invert", target: nil, action: nil)
  /// path → (title, slider range, default)
  static let sliders: [(path: String, title: String, range: ClosedRange<Double>, defaultValue: Double)] = [
    ("tolerance", "Tolerance", 0...100, KeyerParams().tolerance),
    ("softness", "Softness", 0.01...200, KeyerParams().softness),
    ("chroma_smoothing", "Smoothing", 0...8, KeyerParams().chromaSmoothing),
    ("spill_level", "Spill Level", 0...100, KeyerParams().spillLevel),
    ("mix", "Mix", 0...100, KeyerParams().mix)]
  private(set) var controls: [String: InspectorColorControl] = [:]
  /// WO-07 L2-B (IN-02, KY-05, D-SE): the "Matte Tools" disclosure's four rows, a SEPARATE list from `sliders` (L2-A's
  /// parity loop and every check that iterates `sliders` keep their counts, PL-6). Slider ranges are Edit Better's own
  /// (PL-9; Final Cut's are not published); `cap` = the typed maximum measured by the foreman (R-E2, reports/
  /// mattecaps-10-10.md: added cost ≤ 250 ms over a tools-off 6K frame): a typed value past it CLAMPS to it with a status
  /// line; below 0 for the three ≥ 0 tools stays refused by the builder (KeyerValidation).
  static let matteToolSliders: [(path: String, title: String, range: ClosedRange<Double>, cap: ClosedRange<Double>, defaultValue: Double, tip: String)] = [
    ("fill_holes", "Fill Holes", 0...50, 0...95, KeyerParams().fillHoles, "Fill Holes (px)"),
    ("edge_distance", "Edge Distance", 0...50, 0...195, KeyerParams().edgeDistance, "Edge Distance (px)"),
    ("shrink_expand", "Shrink/Expand", -50...50, -220...220, KeyerParams().shrinkExpand, "Moves the edge in or out by pixels."),
    ("soften", "Soften", 0...50, 0...65, KeyerParams().soften, "Soften (px)")]
  private(set) var matteControls: [String: InspectorColorControl] = [:]
  let matteToolsTitle = NSTextField(labelWithString: "Matte Tools")
  let matteToolsDisclosure = InspectorDisclosure(frame: .zero)
  /// Open / closed is remembered by this view only (no step, never saved). Closed by default.
  private(set) var matteToolsOpen = false
  /// Paths whose cap line already showed in the current gesture (reset when a gesture begins); `capNotices` counts the
  /// lines shown by pointer gestures (checks L2B-CAPDRAG / L2B-CAPSCRUB: once per gesture).
  private var capNoted: Set<String> = []
  private(set) var capNotices = 0
  private var shown: [String: String] = [:]
  private static let views: [KeyerView] = [.composite, .matte, .original]
  /// The hint row (no key yet) takes 30 pt only while it shows; the Matte Tools header 26 pt, its open rows 4 × 26.
  var contentHeight: CGFloat { (hint.isHidden ? 226 : 256) + 26 + (matteToolsOpen ? 4 * 26 : 0) }
  override var isFlipped: Bool { true }
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    InspectorStyle.card(self)
    for label in [keyTitle, keyState, viewLabel] { InspectorStyle.label(label) }
    InspectorStyle.label(hint); hint.font = .systemFont(ofSize: 10); hint.textColor = InspectorStyle.unit
    keyState.font = .systemFont(ofSize: 10); keyState.textColor = InspectorStyle.unit
    swatch.wantsLayer = true; swatch.layer?.borderWidth = 1; swatch.layer?.borderColor = Night.hairlineStrong
    swatch.layer?.cornerRadius = 2; swatch.toolTip = "The key colour"
    sample.bezelStyle = .inline; sample.controlSize = .small; sample.target = self; sample.action = #selector(sampleKey)
    sample.toolTip = "Sample the green at the playhead again"
    eyedropper.bezelStyle = .inline; eyedropper.controlSize = .small
    eyedropper.image = NSImage(systemSymbolName: "eyedropper", accessibilityDescription: "Pick the green in the viewer")
    eyedropper.target = self; eyedropper.action = #selector(armEyedropper)
    eyedropper.toolTip = "Click the green in the viewer, or drag a box over darker green (a shadow) to add it. Stays on until Esc."
    // 12/11: the button shows whether the eyedropper is really on (gold) and turns it off when clicked again.
    NotificationCenter.default.addObserver(forName: .editBetterKeyPickChanged, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.showPickState() }
    }
    viewPopup.addItems(withTitles: ["Composite", "Matte", "Original"]); viewPopup.controlSize = .small; viewPopup.font = .systemFont(ofSize: 11)
    viewPopup.target = self; viewPopup.action = #selector(viewChanged)
    for button in [sample,eyedropper,viewPopup] { styleInspectorAction(button) }
    invert.target = self; invert.action = #selector(invertChanged)
    for v in [keyTitle, swatch, keyState, hint, sample, eyedropper, viewLabel, viewPopup, invert] as [NSView] { addSubview(v) }
    for spec in Self.sliders {
      let slider = ColorPreviewSlider(value: spec.defaultValue, minValue: spec.range.lowerBound, maxValue: spec.range.upperBound, target: nil, action: nil)
      let field = ColorNumberField(), path = spec.path
      field.identifier = NSUserInterfaceItemIdentifier(path); field.target = self; field.action = #selector(numberChanged(_:))
      slider.began = { [weak self] in self?.begin() }
      slider.changed = { [weak self] value in
        guard let self else { return }
        self.controls[path]?.field.stringValue = ColorControlValue.text(value)
        self.workspace?.colorSession?.preview([path: .number(value)])
      }
      slider.ended = { [weak self] commit in self?.finish(commit) }
      slider.reset = { [weak self] in self?.setValue(path: path, value: .number(spec.defaultValue)) }
      let control = InspectorColorControl(title: spec.title, slider: slider, field: field, defaultValue: spec.defaultValue)
      control.toolTip = ["tolerance": "Tolerance (%)", "softness": "Softness (%)", "chroma_smoothing": "Chroma Smoothing (px)", "spill_level": "Spill Level (%)", "mix": "Mix (%)"][path]
      controls[path] = control; addSubview(control)
    }
    InspectorStyle.label(matteToolsTitle,heading:true)
    matteToolsDisclosure.expanded = false; matteToolsDisclosure.target = self; matteToolsDisclosure.action = #selector(toggleMatteTools)
    addSubview(matteToolsTitle); addSubview(matteToolsDisclosure)
    for spec in Self.matteToolSliders {
      let slider = ColorPreviewSlider(value: spec.defaultValue, minValue: spec.range.lowerBound, maxValue: spec.range.upperBound, target: nil, action: nil)
      let field = ColorNumberField(), path = spec.path
      field.identifier = NSUserInterfaceItemIdentifier(path); field.target = self; field.action = #selector(matteToolTyped(_:))
      slider.began = { [weak self] in self?.capNoted.remove(path); self?.begin() }
      // Fix round 1 (Sol MED): BOTH pointer paths (the slider drag, ColorPreviewSlider.update, and the number scrub,
      // InspectorColorControl.scrubMoved) enter here, and both start from the shown value unpinned, so a gesture that
      // starts at / past the slider's end (e.g. after typing Fill Holes 95) can run past the cap. The preview (and so the
      // commit, which is the last preview) is clamped to the cap; the cap's status line shows once per gesture.
      slider.changed = { [weak self] value in
        guard let self else { return }
        let (v, capped) = Self.matteClamp(spec.cap, value)
        if v != value, let control = self.matteControls[path] { control.slider.actualValue = v; control.slider.doubleValue = v }
        self.matteControls[path]?.field.stringValue = ColorControlValue.text(v)
        self.workspace?.colorSession?.preview([path: .number(v)])
        if capped, !self.capNoted.contains(path) { self.capNoted.insert(path); self.capNotices += 1; self.workspace?.keyerStatus(Self.capText(spec.title, spec.cap)) }
      }
      slider.ended = { [weak self] commit in self?.finish(commit) }
      slider.reset = { [weak self] in self?.setValue(path: path, value: .number(spec.defaultValue)) }
      let control = InspectorColorControl(title: spec.title, slider: slider, field: field, defaultValue: spec.defaultValue)
      control.toolTip = spec.tip; control.isHidden = true
      matteControls[path] = control; addSubview(control)
    }
  }
  @objc func toggleMatteTools() { setMatteToolsOpen(!matteToolsOpen) }
  func setMatteToolsOpen(_ open: Bool) {
    matteToolsOpen = open; matteToolsDisclosure.expanded = open
    for control in matteControls.values { control.isHidden = !open }
    needsLayout = true
    workspace?.root.inspector.editors.updateKeyerHeight()
  }
  required init?(coder: NSCoder) { fatalError("Programmatic view") }

  /// The swatch colour (§4): the key (u, v) as the screen colour at Y = 0.5. Linear r = 0.5(1 + v), b = 0.5(1 + u),
  /// g = (0.5 − 0.2126 r − 0.0722 b) / 0.7152, then `ColorMath.displayEncode` on each.
  static func swatchComponents(u: Double, v: Double) -> (r: Double, g: Double, b: Double) {
    let r = 0.5 * (1 + v)
    let b = 0.5 * (1 + u)
    let g = (0.5 - 0.2126 * r - 0.0722 * b) / 0.7152
    return (ColorMath.displayEncode(r), ColorMath.displayEncode(g), ColorMath.displayEncode(b))
  }

  func refresh(effect: Effect, items: [TimelineItem]) {
    // A live drag keeps its own controls (the curves panel rule).
    if let session = workspace?.colorSession, session.effect.id == effect.id, Set(session.items.map(\.id)) == Set(items.map(\.id)) { return }
    self.effect = effect; self.items = items
    let writable = workspace?.mutationsAllowed == true
    guard case .keyer = effect.payload else { return }
    // Key: shown only when every target has the same key (else Mixed); "key" reads [[u, v]] or [] (no key).
    let key = ColorInspectorActions.value(effect: effect, items: items, path: "key")
    let picked = ColorInspectorActions.value(effect: effect, items: items, path: "key_picked")
    swatch.layer?.backgroundColor = nil
    if case .points(let pts)? = key, let k = pts.first, k.count == 2 {
      let c = Self.swatchComponents(u: k[0], v: k[1])
      swatch.layer?.backgroundColor = CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1)
      keyState.stringValue = picked == .bool(true) ? "picked" : picked == .bool(false) ? "auto" : "Mixed"
      if case .keyer(let p) = effect.payload, let n = p.extraKeys?.count, n > 0 { keyState.stringValue += " + \(n) green\(n == 1 ? "" : "s")" }
      hint.isHidden = true
    } else if key == nil, items.count > 1 {
      keyState.stringValue = "Mixed"; hint.isHidden = true
    } else {
      keyState.stringValue = ""; hint.isHidden = false
    }
    sample.isEnabled = writable; eyedropper.isEnabled = writable
    showPickState()
    // View (KY-11): the store's current view for the first target (every target is set together).
    let first = ColorInspectorActions.targets(effect: effect, items: items).first
    let view = first.map { KeyerViewStore.shared.view(itemID: $0.0, effectID: $0.1) } ?? .composite
    viewPopup.selectItem(at: Self.views.firstIndex(of: view) ?? 0)
    for spec in Self.sliders {
      guard let control = controls[spec.path] else { continue }
      if case .number(let value)? = ColorInspectorActions.value(effect: effect, items: items, path: spec.path) {
        control.field.stringValue = ColorControlValue.text(value); control.field.placeholderString = nil
        control.slider.actualValue = value; control.slider.doubleValue = value
      } else {
        control.field.stringValue = ""; control.field.placeholderString = "Mixed"
        if case .number(let value)? = try? EffectPath.get(effect, path: spec.path) { control.slider.actualValue = value; control.slider.doubleValue = value }
      }
      shown[spec.path] = control.field.stringValue; control.field.resetEditTracking()
      control.field.isEnabled = writable; control.slider.isEnabled = writable
    }
    switch ColorInspectorActions.value(effect: effect, items: items, path: "invert") {
    case .bool(true)?: invert.allowsMixedState = false; invert.state = .on
    case .bool(false)?: invert.allowsMixedState = false; invert.state = .off
    default: invert.allowsMixedState = true; invert.state = .mixed
    }
    invert.isEnabled = writable
    for spec in Self.matteToolSliders {
      guard let control = matteControls[spec.path] else { continue }
      if case .number(let value)? = ColorInspectorActions.value(effect: effect, items: items, path: spec.path) {
        control.field.stringValue = ColorControlValue.text(value); control.field.placeholderString = nil
        control.slider.actualValue = value; control.slider.doubleValue = value
      } else {
        control.field.stringValue = ""; control.field.placeholderString = "Mixed"
        if case .number(let value)? = try? EffectPath.get(effect, path: spec.path) { control.slider.actualValue = value; control.slider.doubleValue = value }
      }
      shown[spec.path] = control.field.stringValue; control.field.resetEditTracking()
      control.field.isEnabled = writable; control.slider.isEnabled = writable
    }
    needsLayout = true
  }
  override var needsDisplay: Bool { get { super.needsDisplay } set { LayoutSideEffects.noteDisplay(); super.needsDisplay = newValue } }
  override func layout() { LayoutSideEffects.during { layoutKeyer() } }
  private func layoutKeyer() {
    super.layout()
    let w = bounds.width
    keyTitle.frame = NSRect(x: 21, y: 6, width: 70, height: 18)
    swatch.frame = NSRect(x: 94, y: 6, width: 36, height: 18)
    keyState.frame = NSRect(x: 136, y: 7, width: max(20, w - 136 - 96), height: 16)
    eyedropper.frame = NSRect(x: w - 30, y: 4, width: 24, height: 22)
    sample.frame = NSRect(x: w - 92, y: 4, width: 58, height: 22)
    hint.frame = NSRect(x: 21, y: 30, width: max(20, w - 27), height: 28)
    let shift: CGFloat = hint.isHidden ? 30 : 0
    viewLabel.frame = NSRect(x: 21, y: 66 - shift, width: 70, height: 18)
    viewPopup.frame = NSRect(x: 94, y: 63 - shift, width: 120, height: 22)
    var y: CGFloat = 94 - shift
    for spec in Self.sliders where spec.path != "mix" {
      controls[spec.path]?.frame = NSRect(x: 0, y: y, width: w, height: 22); y += 26
    }
    invert.frame = NSRect(x: 21, y: y + 2, width: 80, height: 20); y += 28
    controls["mix"]?.frame = NSRect(x: 0, y: y, width: w, height: 22); y += 26
    matteToolsTitle.frame = NSRect(x: 21, y: y + 4, width: 100, height: 18)
    matteToolsDisclosure.frame = NSRect(x: max(125, w - 71), y: y + 2, width: 65, height: 22); y += 26
    for spec in Self.matteToolSliders { matteControls[spec.path]?.frame = NSRect(x: 0, y: y, width: w, height: 22); y += 26 }
  }
  /// Every named control, for the layout proofs (IN-C1).
  var controlsForProof: [(String, NSView)] {
    [("key title", keyTitle), ("key swatch", swatch), ("key state", keyState), ("sample", sample), ("eyedropper", eyedropper),
     ("hint", hint), ("view label", viewLabel), ("view popup", viewPopup)]
      + Self.sliders.filter { $0.path != "mix" }.map { ($0.title, controls[$0.path]! as NSView) } + [("invert", invert), ("Mix", controls["mix"]!)]
      + [("matte tools title", matteToolsTitle as NSView), ("matte tools disclosure", matteToolsDisclosure)]
      + Self.matteToolSliders.map { ($0.title, matteControls[$0.path]! as NSView) }
  }
  func cancelInteraction() {
    for control in Array(controls.values) + Array(matteControls.values) { control.cancelFieldScrub(); control.slider.cancelTracking() }
  }
  // MARK: actions
  private var itemIDs: Set<UUID> { Set(items.map(\.id)) }
  private func begin() { if let effect { workspace?.beginColor(effect: effect, items: items) } }
  private func finish(_ commit: Bool) {
    if let session = workspace?.colorSession { session.finish(commit: commit) }
    else { workspace?.root.inspector.refreshLUTSection() }
  }
  func setValue(path: String, value: ParamValue) {
    guard let effect else { return }
    workspace?.keyerSetValues(effect: effect.id, items: itemIDs, values: [path: value])
  }
  @objc func numberChanged(_ sender: NSTextField) {
    guard let effect, let path = sender.identifier?.rawValue else { return }
    var current: Double?
    if case .number(let value)? = ColorInspectorActions.value(effect: effect, items: items, path: path) { current = value }
    if let value = ColorControlValue.editedNumber(sender.stringValue, displayed: shown[path] ?? "", current: current,
      didChange: (sender as? ColorNumberField)?.consumeEdit() == true) { setValue(path: path, value: .number(value)) }
  }
  /// A typed Matte Tools value: above the cap → ONE step AT the cap + "<Tool> is capped at <C> px for now."; below 0 for a
  /// ≥ 0 tool → the builder's refusal (no step).
  @objc func matteToolTyped(_ sender: NSTextField) {
    guard let effect, let path = sender.identifier?.rawValue, let spec = Self.matteToolSliders.first(where: { $0.path == path }) else { return }
    var current: Double?
    if case .number(let value)? = ColorInspectorActions.value(effect: effect, items: items, path: path) { current = value }
    guard let typed = ColorControlValue.editedNumber(sender.stringValue, displayed: shown[path] ?? "", current: current,
      didChange: (sender as? ColorNumberField)?.consumeEdit() == true) else { return }
    let capped = typed > spec.cap.upperBound ? spec.cap.upperBound : (spec.cap.lowerBound < 0 && typed < spec.cap.lowerBound ? spec.cap.lowerBound : typed)
    setValue(path: path, value: .number(capped))
    if capped != typed { workspace?.keyerStatus(Self.capText(spec.title, spec.cap)) }
  }
  /// A pointer-gesture value inside the tool's cap; `capped` = it hit a REAL cap end (above the cap, or below Shrink/
  /// Expand's −220), not the 0 floor of the three ≥ 0 tools (the slider's own floor, no line).
  static func matteClamp(_ cap: ClosedRange<Double>, _ value: Double) -> (value: Double, capped: Bool) {
    if value > cap.upperBound { return (cap.upperBound, true) }
    if value < cap.lowerBound { return (cap.lowerBound, cap.lowerBound < 0) }
    return (value, false)
  }
  static func capText(_ title: String, _ cap: ClosedRange<Double>) -> String { "\(title) is capped at \(ColorControlValue.text(cap.upperBound)) px for now." }
  @objc func sampleKey() {
    guard let w = workspace, let effect else { return }
    let ids = itemIDs
    Task { await w.keyerResample(effect: effect.id, items: ids) }
  }
  @objc func armEyedropper() {
    guard let effect, let workspace else { return }
    if workspace.root.viewer.maskOverlay.isPicking { workspace.root.viewer.maskOverlay.disarmPick() }
    else { workspace.keyerArmEyedropper(effect: effect.id, items: itemIDs) }
    showPickState()
  }
  private func showPickState() {
    let on = workspace?.root.viewer.maskOverlay.isPicking ?? false
    eyedropper.contentTintColor = on ? NSColor(cgColor: Night.gold) : nil
    eyedropper.layer?.backgroundColor = on ? Night.gold.copy(alpha: 0.22) : nil
    eyedropper.wantsLayer = true; eyedropper.layer?.cornerRadius = 4
  }
  @objc func viewChanged() {
    guard let effect, Self.views.indices.contains(viewPopup.indexOfSelectedItem) else { return }
    workspace?.keyerSetView(Self.views[viewPopup.indexOfSelectedItem], effect: effect.id, items: itemIDs)
  }
  @objc func invertChanged() { setValue(path: "invert", value: .bool(invert.state == .on)) }
}
