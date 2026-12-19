import AppKit
import EditBetterCore

// The inspector's caption section (WO-08 lane 2-B; controls redone 12/12/2026 at Chris's ask: "super confusing… I can't
// get them to change color"). It shows whenever the project has a caption track: Look (one click sets motion and
// colors), Colors as chips (the Mac color picker keeps the old color's brightness, which turned his gold olive),
// Size and place, and the rarely used dials folded under More. While a caption is selected in the strip its words are
// editable on top: CE-01 double-click → Return commits ONE step (CE-02 through `CaptionEdits.fix(page:)`), Esc cancels.
// CE-06 Style: one step per committed change (sliders commit on release, color wells after the color settles).
// TR-07: corrections made on a previous file are listed and can be used again explicitly.

/// The eight looks as a 4 × 2 grid of plain cells; the active one is outlined in gold.
@MainActor final class CaptionLookGrid: NSView {
  var selected: CaptionLook? { didSet { needsDisplay = true } }
  var enabled = true { didSet { needsDisplay = true } }
  var onPick: ((CaptionLook) -> Void)?
  override var isFlipped: Bool { true }
  static let rowHeight: CGFloat = 24, gap: CGFloat = 4
  static let height = rowHeight * 2 + gap
  private func cell(_ i: Int) -> CGRect {
    let w = (bounds.width - Self.gap * 3) / 4
    return CGRect(x: CGFloat(i % 4) * (w + Self.gap), y: CGFloat(i / 4) * (Self.rowHeight + Self.gap), width: w, height: Self.rowHeight)
  }
  override func draw(_ dirtyRect: NSRect) {
    for (i, look) in CaptionLook.allCases.enumerated() {
      let r = cell(i).insetBy(dx: 0.5, dy: 0.5), on = look == selected
      let path = NSBezierPath(rect: r); path.lineWidth = 1
      (on ? InspectorStyle.gold : InspectorStyle.track).setStroke(); path.stroke()
      let text = NSAttributedString(string: look.title, attributes: [
        .font: NSFont.systemFont(ofSize: 10, weight: on ? .semibold : .regular),
        .foregroundColor: (on ? InspectorStyle.gold : InspectorStyle.label).withAlphaComponent(enabled ? 1 : 0.45)])
      let size = text.size()
      text.draw(at: CGPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2))
    }
  }
  override func mouseDown(with event: NSEvent) {
    guard enabled else { return }
    let p = convert(event.locationInWindow, from: nil)
    if let i = CaptionLook.allCases.indices.first(where: { cell($0).contains(p) }) { onPick?(CaptionLook.allCases[i]) }
  }
}

/// Six color chips. A click lands that exact color; the chip matching the current color is outlined in gold.
@MainActor final class CaptionSwatchRow: NSView {
  static let colors: [(name: String, rgb: [Double])] = [
    ("White", [1, 1, 1]), ("Gold", [252.0/255, 188.0/255, 4.0/255]), ("Blue", [22.0/255, 102.0/255, 186.0/255]),
    ("Navy", [8.0/255, 72.0/255, 143.0/255]), ("Ice", [0.918, 0.965, 1]), ("Black", [0, 0, 0])]
  static let chip: CGFloat = 15, gap: CGFloat = 3
  static let width = chip * CGFloat(colors.count) + gap * CGFloat(colors.count - 1)
  var selected: Int? { didSet { needsDisplay = true } }
  var enabled = true { didSet { needsDisplay = true } }
  var onPick: ((Int) -> Void)?
  override var isFlipped: Bool { true }
  private func chipRect(_ i: Int) -> CGRect { CGRect(x: CGFloat(i) * (Self.chip + Self.gap), y: (bounds.height - Self.chip) / 2, width: Self.chip, height: Self.chip) }
  override func draw(_ dirtyRect: NSRect) {
    for (i, c) in Self.colors.enumerated() {
      let r = chipRect(i)
      NSColor(srgbRed: c.rgb[0], green: c.rgb[1], blue: c.rgb[2], alpha: enabled ? 1 : 0.35).setFill(); r.fill()
      let edge = NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5)); edge.lineWidth = 1
      NSColor.white.withAlphaComponent(0.28).setStroke(); edge.stroke()
      if i == selected, enabled {
        let ring = NSBezierPath(rect: r.insetBy(dx: -1.5, dy: -1.5)); ring.lineWidth = 1.5
        InspectorStyle.gold.setStroke(); ring.stroke()
      }
    }
  }
  override func mouseDown(with event: NSEvent) {
    guard enabled else { return }
    let p = convert(event.locationInWindow, from: nil)
    if let i = Self.colors.indices.first(where: { chipRect($0).insetBy(dx: -1.5, dy: -3).contains(p) }) { onPick?(i) }
  }
}

@MainActor final class CaptionEditorView: NSView, NSTextFieldDelegate {
  weak var workspace: Workspace?
  override var isFlipped: Bool { true }
  private(set) var contentHeight: CGFloat = 0

  let title = NSTextField(labelWithString: "Captions")
  let shown = NSButton(checkboxWithTitle: "Show captions", target: nil, action: nil)
  let words = NSTextField(string: "")
  let hint = NSTextField(labelWithString: "")
  let status = NSTextField(wrappingLabelWithString: "")
  let transfer = NSButton(title: "Use corrections from the previous file", target: nil, action: nil)
  let lookHeader = NSTextField(labelWithString: "Look"), colorHeader = NSTextField(labelWithString: "Colors"), placeHeader = NSTextField(labelWithString: "Size and place")
  let looks = CaptionLookGrid(frame: .zero)
  let font = NSPopUpButton(frame: .zero, pullsDown: false)
  let perPage = NSPopUpButton(frame: .zero, pullsDown: false)
  let more = NSButton(title: "", target: nil, action: nil)
  let uppercase = NSButton(checkboxWithTitle: "Uppercase", target: nil, action: nil)
  let hidePunctuation = NSButton(checkboxWithTitle: "Hide punctuation", target: nil, action: nil)
  let reset = NSButton(title: "Reset Style", target: nil, action: nil)
  struct SliderRow { let label: NSTextField; let slider: NSSlider; let key: WritableKeyPath<CaptionStyle, Double>?; let optional: WritableKeyPath<CaptionStyle, Double?>? }
  private(set) var sliders: [String: SliderRow] = [:]
  /// The three chip rows (words, the spoken word, the box) each end in a well that opens the full Mac color picker.
  struct ColorRow { let label: NSTextField; let chips: CaptionSwatchRow; let well: NSColorWell }
  private(set) var colorRows: [String: ColorRow] = [:]
  /// Plain wells under More (outline, the spoken word's outline).
  private(set) var wells: [String: (NSTextField, NSColorWell)] = [:]
  private var fontRow: NSTextField!, perPageRow: NSTextField!
  /// The page the field shows (index + its words' text), so a commit can't land on a page that changed under it.
  private(set) var editingPage: CaptionPage?
  private(set) var editing = false
  private var colorCommit: DispatchWorkItem?
  private static let moreKey = "EditBetterCaptionMore"
  /// Hidden test snapshots open More without touching the saved preference.
  var forceMore = false
  private var showMore: Bool { forceMore || UserDefaults.standard.bool(forKey: Self.moreKey) }

  override init(frame: NSRect) {
    super.init(frame: frame)
    for v in [title, lookHeader, colorHeader, placeHeader] { InspectorStyle.label(v, heading: true) }
    for v in [hint, status] { v.font = .systemFont(ofSize: 10); v.textColor = InspectorStyle.unit }
    for button in [transfer, reset, font, perPage] { styleInspectorAction(button) }
    words.textColor = InspectorStyle.value; words.backgroundColor = NSColor(cgColor: Night.ground)!
    words.isEditable = false; words.isSelectable = true; words.delegate = self; words.lineBreakMode = .byWordWrapping; words.usesSingleLineMode = false
    words.cell?.wraps = true; words.cell?.isScrollable = false
    words.placeholderString = "Hiding words never cuts the video or audio."
    shown.target = self; shown.action = #selector(toggleShown)
    transfer.target = self; transfer.action = #selector(useCorrections); transfer.bezelStyle = .rounded; transfer.controlSize = .small
    reset.target = self; reset.action = #selector(resetStyle); reset.bezelStyle = .rounded; reset.controlSize = .small
    more.isBordered = false; more.alignment = .left; more.target = self; more.action = #selector(toggleMore)
    looks.onPick = { [weak self] look in self?.applyStyle { $0.apply(look: look) } }
    let names = (["Sora-Bold", "Sora-SemiBold", "Sora-Regular", "Helvetica-Bold", "Arial-BoldMT"] + NSFontManager.shared.availableFonts.sorted())
    var seen = Set<String>(); font.addItems(withTitles: names.filter { seen.insert($0).inserted })
    font.target = self; font.action = #selector(styleControl(_:))
    perPage.addItems(withTitles: ["Automatic"] + (1...8).map(String.init)); perPage.target = self; perPage.action = #selector(styleControl(_:))
    for b in [uppercase, hidePunctuation] { b.target = self; b.action = #selector(styleControl(_:)) }
    for v: NSView in [title, shown, words, hint, status, transfer, lookHeader, looks, colorHeader, placeHeader, more] { addSubview(v) }
    func small(_ text: String) -> NSTextField { let l = NSTextField(labelWithString: text); l.font = .systemFont(ofSize: 10); l.textColor = InspectorStyle.label; addSubview(l); return l }
    func slider(_ name: String, _ label: String, _ lo: Double, _ hi: Double, _ key: WritableKeyPath<CaptionStyle, Double>? = nil, optional: WritableKeyPath<CaptionStyle, Double?>? = nil) {
      let s = NSSlider(value: lo, minValue: lo, maxValue: hi, target: self, action: #selector(styleControl(_:)))
      s.isContinuous = false; s.controlSize = .small; s.identifier = NSUserInterfaceItemIdentifier(name)
      sliders[name] = SliderRow(label: small(label), slider: s, key: key, optional: optional); addSubview(s)
    }
    func colorRow(_ name: String, _ label: String) {
      let chips = CaptionSwatchRow(frame: .zero), well = NSColorWell(frame: .zero)
      chips.onPick = { [weak self] i in self?.pick(name, CaptionSwatchRow.colors[i].rgb + [1], chip: i) }
      well.target = self; well.action = #selector(colorChanged(_:)); well.identifier = NSUserInterfaceItemIdentifier(name)
      well.toolTip = "Any color. Raise the brightness slider in the picker if a color comes out dark."
      colorRows[name] = ColorRow(label: small(label), chips: chips, well: well); addSubview(chips); addSubview(well)
    }
    func well(_ name: String, _ label: String) {
      let w = NSColorWell(frame: .zero); w.target = self; w.action = #selector(colorChanged(_:)); w.identifier = NSUserInterfaceItemIdentifier(name)
      wells[name] = (small(label), w); addSubview(w)
    }
    colorRow("words", "Words"); colorRow("spoken", "Spoken word"); colorRow("box", "Box")
    slider("jump", "Jump", 1.0, 1.45, optional: \.popScale)
    slider("size", "Size", 0.03, 0.15, \.sizeOfShortSide)
    slider("position", "Up / down", 0.4, 0.95, optional: \.baselineY)
    perPageRow = small("Words on screen"); addSubview(perPage)
    fontRow = small("Font"); addSubview(font)
    well("outline", "Outline"); slider("outlineWidth", "Outline width", 0, 0.2, \.outlineWidth)
    well("spokenOutline", "Spoken outline")
    slider("padX", "Box padding", 0, 0.5, \.blockPadX); slider("padY", "Box height", 0, 0.3, \.blockPadY); slider("radius", "Corner", 0, 0.5, \.blockRadius)
    slider("width", "Line width", 0.4, 1.0, optional: \.maxWidth)
    slider("pause", "Pause break (s)", 0.1, 2.0, \.pauseBreak); slider("hold", "Hold (s)", 0, 1.0, \.hold)
    for v: NSView in [uppercase, hidePunctuation, reset] { addSubview(v) }
    isHidden = true
  }
  required init?(coder: NSCoder) { fatalError() }

  var lane: CaptionLaneView? { workspace?.root.captionLane }
  var page: CaptionPage? {
    guard let lane, let i = lane.selectedPage, lane.pages.indices.contains(i) else { return nil }
    return lane.pages[i]
  }
  var style: CaptionStyle { workspace?.project.captions?.style ?? .glass }
  private static let moreNames = ["outlineWidth", "padX", "padY", "radius", "width", "pause", "hold"]

  override func layout() {
    super.layout()
    let w = bounds.width, x: CGFloat = 12, inner = max(80, w - 24)
    var y: CGFloat = 6
    title.frame = CGRect(x: x, y: y, width: inner, height: 18); y += 22
    shown.frame = CGRect(x: x, y: y, width: inner, height: 20); y += 24
    let paged = page != nil
    words.isHidden = !paged
    if paged { words.frame = CGRect(x: x, y: y, width: inner, height: 48); y += 52 }
    hint.frame = CGRect(x: x, y: y, width: inner, height: 14); y += 22
    status.frame = CGRect(x: x, y: y, width: inner, height: status.stringValue.isEmpty ? 0 : 28); y += status.stringValue.isEmpty ? 0 : 30
    transfer.frame = CGRect(x: x, y: y, width: inner, height: transfer.isHidden ? 0 : 22); y += transfer.isHidden ? 0 : 26
    lookHeader.frame = CGRect(x: x, y: y, width: inner, height: 16); y += 20
    looks.frame = CGRect(x: x, y: y, width: inner, height: CaptionLookGrid.height); y += CaptionLookGrid.height + 10
    colorHeader.frame = CGRect(x: x, y: y, width: inner, height: 16); y += 20
    let wellW: CGFloat = 22, chipsW = CaptionSwatchRow.width
    for name in ["words", "spoken", "box"] {
      let row = colorRows[name]!
      row.well.frame = CGRect(x: x + inner - wellW, y: y, width: wellW, height: 20)
      row.chips.frame = CGRect(x: x + inner - wellW - 8 - chipsW, y: y, width: chipsW, height: 20)
      row.label.frame = CGRect(x: x, y: y + 3, width: max(20, row.chips.frame.minX - x - 4), height: 16); y += 24
    }
    y += 6
    placeHeader.frame = CGRect(x: x, y: y, width: inner, height: 16); y += 20
    let labelW: CGFloat = min(92, inner * 0.42), controlX = x + labelW + 4, controlW = max(40, inner - labelW - 4)
    func row(_ label: NSView, _ control: NSView, height: CGFloat = 22) { label.isHidden = false; control.isHidden = false; label.frame = CGRect(x: x, y: y + 3, width: labelW, height: 16); control.frame = CGRect(x: controlX, y: y, width: controlW, height: height); y += height + 3 }
    for name in ["jump", "size", "position"] { row(sliders[name]!.label, sliders[name]!.slider) }
    row(perPageRow, perPage); row(fontRow, font)
    y += 6
    more.frame = CGRect(x: x - 2, y: y, width: inner, height: 18); y += 22
    let open = showMore
    let folded: [NSView] = Self.moreNames.flatMap { [sliders[$0]!.label, sliders[$0]!.slider] as [NSView] } + wells.values.flatMap { [$0.0, $0.1] as [NSView] } + [uppercase, hidePunctuation, reset]
    for v in folded { v.isHidden = !open }
    if open {
      row(wells["outline"]!.0, wells["outline"]!.1, height: 20)
      row(sliders["outlineWidth"]!.label, sliders["outlineWidth"]!.slider)
      row(wells["spokenOutline"]!.0, wells["spokenOutline"]!.1, height: 20)
      for name in ["padX", "padY", "radius", "width", "pause", "hold"] { row(sliders[name]!.label, sliders[name]!.slider) }
      uppercase.frame = CGRect(x: x, y: y, width: inner, height: 20); y += 22
      hidePunctuation.frame = CGRect(x: x, y: y, width: inner, height: 20); y += 26
      reset.frame = CGRect(x: x, y: y, width: 110, height: 22); y += 26
    }
    y += 6
    if contentHeight != y { contentHeight = y; DispatchQueue.main.async { [weak self] in self?.workspace?.root.inspector.needsLayout = true } }
  }

  /// Called on every inspector refresh (and when the strip's layout lands): also keeps the strip's layout current.
  func refresh() {
    lane?.refresh()
    guard let w = workspace, let track = w.project.captions else {
      if !isHidden { isHidden = true; endEditing(); lane?.relayoutInspector() }
      return
    }
    let wasHidden = isHidden, wasPaged = !words.isHidden
    isHidden = false
    let page = self.page
    if page == nil { endEditing() }
    title.stringValue = page.map { "Captions · \($0.index + 1) of \(lane?.pages.count ?? 0)" } ?? "Captions"; InspectorStyle.label(title, heading: true)
    shown.state = track.enabled ? .on : .off
    shown.isEnabled = w.mutationsAllowed
    if let page, !editing { words.stringValue = page.words.map(\.word.text).joined(separator: " "); editingPage = page }
    hint.stringValue = page == nil ? "Click a caption in the strip to fix its words."
      : editing ? "Return saves, Esc cancels."
      : "Double-click the words to fix them."
    var notes: [String] = []
    if let first = page?.words.first, let asset = w.project.assets.first(where: { $0.id == first.assetID }) {
      if let s = TranscriptionService.status(asset: asset, tracks: first.key.tracks, jobs: w.s3Jobs) { notes.append(s) }
      if let old = CaptionCommandRouter.inactiveCorrections(project: w.project, assetID: asset.id, tracks: first.key.tracks) {
        notes.append("\(old.fixes + old.breaks) corrections for a previous file, not applied")
        transfer.isHidden = false
      } else { transfer.isHidden = true }
    } else { transfer.isHidden = true }
    status.stringValue = notes.joined(separator: " · ")
    let s = track.style, resolved = s.resolved(width: w.project.settings.width, height: w.project.settings.height), look = s.motion
    let allowed = w.mutationsAllowed
    looks.selected = look; looks.enabled = allowed
    if let i = font.itemTitles.firstIndex(of: s.font) { font.selectItem(at: i) } else { font.addItem(withTitle: s.font); font.selectItem(withTitle: s.font) }
    for (name, row) in sliders {
      if let key = row.key { row.slider.doubleValue = s[keyPath: key] }
      if let key = row.optional { row.slider.doubleValue = resolved[keyPath: key] ?? (name == "jump" ? 1.18 : row.slider.minValue) }
      row.slider.isEnabled = allowed && (name != "jump" || look?.jumps == true)
    }
    func near(_ a: [Double], _ b: [Double]) -> Bool { zip(a.prefix(3), b.prefix(3)).allSatisfy { abs($0 - $1) < 0.012 } }
    func show(_ name: String, _ color: [Double], on: Bool, match: (Int) -> Bool) {
      guard let row = colorRows[name] else { return }
      if !row.well.isActive { row.well.color = NSColor(srgbRed: color[0], green: color[1], blue: color[2], alpha: 1) }
      row.chips.selected = CaptionSwatchRow.colors.indices.first(where: match)
      row.chips.enabled = allowed && on; row.well.isEnabled = allowed && on
      row.label.textColor = on ? InspectorStyle.label : InspectorStyle.unit.withAlphaComponent(0.5)
    }
    show("words", s.textColor, on: true) { near(CaptionSwatchRow.colors[$0].rgb, s.textColor) }
    show("spoken", s.highlightTextColor, on: true) { near(CaptionSwatchRow.colors[$0].rgb, s.highlightTextColor) }
    // The box row reads back the same way a chip writes it (glass turns a chip into a tint), so the right chip is ringed.
    let boxShown = s.usesDisplayBlend ? (s.blockRim ?? s.highlightColor) : s.highlightColor
    show("box", boxShown, on: look?.hasBox ?? true) { i in var t = s; self.setBox(&t, CaptionSwatchRow.colors[i].rgb, chip: i); return near(t.highlightColor, s.highlightColor) && (t.blockRim.map { near($0, s.blockRim ?? []) } ?? true) }
    if let outline = wells["outline"], !outline.1.isActive { outline.1.color = NSColor(srgbRed: s.outlineColor[0], green: s.outlineColor[1], blue: s.outlineColor[2], alpha: s.outlineColor[3]) }
    let litOutline = s.highlightOutlineColor ?? s.outlineColor
    if let spoken = wells["spokenOutline"], !spoken.1.isActive { spoken.1.color = NSColor(srgbRed: litOutline[0], green: litOutline[1], blue: litOutline[2], alpha: litOutline[3]) }
    perPage.selectItem(at: s.maxWords.map { min(8, max(1, $0)) } ?? 0)
    uppercase.state = s.uppercase ? .on : .off; hidePunctuation.state = s.hidePunctuation ? .on : .off
    for c: NSControl in [font, perPage, uppercase, hidePunctuation, reset, transfer] + wells.values.map(\.1) { c.isEnabled = allowed }
    more.attributedTitle = NSAttributedString(string: (showMore ? "▾" : "▸") + " More: outline, spacing, timing, capitals", attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: InspectorStyle.unit])
    needsLayout = true
    if wasHidden || wasPaged != (page != nil) { lane?.relayoutInspector() }
  }

  // MARK: CE-01 / CE-02 editing
  func beginEditing() {
    guard let w = workspace, w.mutationsAllowed, let page else { return }
    editingPage = page; editing = true
    words.stringValue = page.words.map(\.word.text).joined(separator: " ")
    words.isEditable = true
    window?.makeFirstResponder(words)
    words.currentEditor()?.selectAll(nil)
    refresh()
  }
  func endEditing() {
    guard editing else { return }
    editing = false; words.isEditable = false
    if window?.firstResponder === words.currentEditor() { window?.makeFirstResponder(workspace?.root.timeline) }
  }
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard control === words, editing else { return false }
    if selector == #selector(NSResponder.insertNewline(_:)) { commitText(textView.string); return true }
    if selector == #selector(NSResponder.cancelOperation(_:)) { cancelText(); return true }
    return false
  }
  /// Return: ONE step through the shared builder; an unchanged text makes no step.
  @discardableResult func commitText(_ text: String) -> Bool {
    guard let w = workspace, let page = editingPage else { endEditing(); return false }
    let old = page.words.map(\.word.text)
    let new = text.split(whereSeparator: \.isWhitespace).map(String.init)
    guard lane?.isCurrent == true, let current = self.page, current == page else {
      w.s3Status("The captions changed while you typed; try again."); endEditing(); refresh(); return false
    }
    endEditing()
    guard new != old else { refresh(); return false }
    let ok = CaptionLaneView.applyCaption({ try CaptionEdits.fix(page: page, text: text, project: $0) }, workspace: w)
    refresh(); return ok
  }
  func cancelText() {
    endEditing()
    if let page = editingPage { words.stringValue = page.words.map(\.word.text).joined(separator: " ") }
    refresh()
  }

  // MARK: CE-06 style and the track switch (shared builders = the commands' builders)
  @objc func toggleShown() {
    guard let w = workspace else { return }
    CaptionLaneView.applyCaption({ CaptionCommandRouter.enable(self.shown.state == .on, project: $0) }, workspace: w)
  }
  func applyStyle(_ change: (inout CaptionStyle) -> Void) {
    guard let w = workspace, w.project.captions != nil else { return }
    var s = style; change(&s)
    guard s != style else { return }
    CaptionLaneView.applyCaption({ CaptionEdits.style(s, project: $0) }, workspace: w)
    refresh()
  }
  /// The Ice chip on a glass capsule is the approved ice glass exactly; every other pick tints the box.
  private func setBox(_ s: inout CaptionStyle, _ rgba: [Double], chip: Int?) {
    if s.usesDisplayBlend, let chip, CaptionSwatchRow.colors[chip].name == "Ice" {
      let glass = CaptionStyle.glass
      s.highlightColor = glass.highlightColor; s.highlightOutlineColor = glass.highlightOutlineColor; s.blockGlow = glass.blockGlow; s.blockRim = glass.blockRim
    } else { s.setBoxColor(rgba) }
  }
  private func pick(_ name: String, _ rgba: [Double], chip: Int?) {
    switch name {
    case "words": applyStyle { $0.textColor = rgba }
    case "spoken": applyStyle { $0.setSpokenColor(rgba) }
    case "box": applyStyle { self.setBox(&$0, rgba, chip: chip) }
    case "outline": applyStyle { $0.outlineColor = rgba }
    case "spokenOutline": applyStyle { $0.highlightOutlineColor = rgba }
    default: break
    }
  }
  @objc func styleControl(_ sender: NSControl) {
    if sender === font, let name = font.titleOfSelectedItem { applyStyle { $0.font = name }; return }
    if sender === perPage { let i = perPage.indexOfSelectedItem; applyStyle { $0.maxWords = i == 0 ? nil : i }; return }
    if sender === uppercase { applyStyle { $0.uppercase = uppercase.state == .on }; return }
    if sender === hidePunctuation { applyStyle { $0.hidePunctuation = hidePunctuation.state == .on }; return }
    guard let name = sender.identifier?.rawValue, let row = sliders[name] else { return }
    let value = (row.slider.doubleValue * 1000).rounded() / 1000
    if let key = row.key { applyStyle { $0[keyPath: key] = value } }
    if let key = row.optional { applyStyle { $0[keyPath: key] = value } }
  }
  @objc func colorChanged(_ sender: NSColorWell) {
    // The color panel sends a change per drag tick: commit ONE step once the color has settled for 0.6 s.
    guard let c = sender.color.usingColorSpace(.sRGB), let name = sender.identifier?.rawValue else { return }
    // Words, the spoken word and the box are solid colors: the picker's opacity slider is ignored for them.
    let solid = colorRows[name] != nil
    let rgba = [c.redComponent, c.greenComponent, c.blueComponent, solid ? 1 : c.alphaComponent].map { (Double($0) * 1000).rounded() / 1000 }
    colorCommit?.cancel()
    let item = DispatchWorkItem { [weak self] in self?.pick(name, rgba, chip: nil) }
    colorCommit = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: item)
  }
  @objc func toggleMore() {
    UserDefaults.standard.set(!showMore, forKey: Self.moreKey)
    refresh(); needsLayout = true; lane?.relayoutInspector()
  }
  /// Back to the look's own colors and the standard size and timing (the glass look when the style has none).
  @objc func resetStyle() { applyStyle { let look = $0.motion ?? .glass; $0 = .glass; $0.apply(look: look) } }
  @objc func useCorrections() {
    guard let w = workspace, let first = page?.words.first else { return }
    CaptionLaneView.applyCaption({ try CaptionCommandRouter.transferOperation(project: $0, assetID: first.assetID, tracks: first.key.tracks) }, workspace: w)
  }
}
