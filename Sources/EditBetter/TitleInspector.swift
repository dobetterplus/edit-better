import AppKit
import EditBetterCore

// WO-06 lane 2 (TT-06, 9.1): the Title panel. Text typing previews live through KitPreviewStore (a KitEditSession,
// no undo step) and commits ONE step on Return or when the box loses focus; Esc puts the old text back. The text
// boxes are ordinary text boxes, so WO-05's ME-04 rule (Workspace.key) already sends Space, arrows, Delete and
// Cmd-Z/A/C/V to the box and never to the timeline (KI-C2 proves it for title text).

/// A live preview that commits later (title text while typing, colour wells while the colour panel is dragged).
@MainActor final class KitPendingEdit {
  weak var workspace: Workspace?
  private(set) var session: KitEditSession?
  private var idleTask: Task<Void, Never>?
  var onFinish: ((KitEditSession.Outcome) -> Void)?
  var isActive: Bool { session?.isActive == true }
  /// Starts (or continues) the session for `id` and previews `op`. false = refused (another preview, read-only...).
  @discardableResult func preview(id: UUID, _ op: EditOperation) -> Bool {
    guard let w = workspace else { return false }
    if session == nil || session?.isActive != true || session?.isStale == true {
      session?.cancel()
      guard let s = KitEditSession.begin(host: w, items: [id]) else { return false }
      s.onFinish = { [weak self] outcome in self?.session = nil; self?.onFinish?(outcome) }
      session = s
    }
    do { try session?.preview(op); return true }
    catch { w.kitStatus(KitInspectorText.plain(error)); return false }
  }
  func commit() {
    idleTask?.cancel(); idleTask = nil
    _ = session?.commit()
  }
  func cancel() { idleTask?.cancel(); idleTask = nil; session?.cancel() }
  /// The end state is the baseline (or invalid): drop the earlier preview but keep the session for further typing.
  func clear() { session?.clearPending() }
  /// Finish from the END state: nil = cancel (no undo step, no leftover preview); else preview exactly that and commit.
  func settle(_ op: EditOperation?) { idleTask?.cancel(); idleTask = nil; session?.settle(op) }
  /// Commit after `seconds` without another change (a colour panel has no "done").
  func commitAfterIdle(_ seconds: Double = 1.2) {
    idleTask?.cancel()
    idleTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(seconds))
      guard !Task.isCancelled else { return }
      self?.commit()
    }
  }
}

@MainActor enum KitFonts {
  static let soraFaces: [(String, String)] = [("Regular", "Sora-Regular"), ("Medium", "Sora-Medium"), ("SemiBold", "Sora-SemiBold"), ("Bold", "Sora-Bold"), ("ExtraBold", "Sora-ExtraBold")]
  /// TT-05: the bundled Sora first, then every installed family.
  static func families() -> [String] {
    var list = ["Sora"]
    for f in NSFontManager.shared.availableFontFamilies where f != "Sora" { list.append(f) }
    return list
  }
  /// (face title, PostScript name) for a family.
  static func faces(of family: String) -> [(String, String)] {
    if family == "Sora" { return soraFaces }
    let members = NSFontManager.shared.availableMembers(ofFontFamily: family) ?? []
    let list = members.compactMap { m -> (String, String)? in
      guard m.count >= 2, let ps = m[0] as? String, let name = m[1] as? String else { return nil }
      return (name, ps)
    }
    return list.isEmpty ? [("Regular", family)] : list
  }
}

@MainActor final class TitleInspector: KitPanel {
  private(set) var titleID: UUID?
  private var content: TitleContent?
  private(set) var styleLine = 0
  private var suppress = false
  private let pending = KitPendingEdit()
  private var pendingColorLine: Int?
  private var lastPreview: (line: Int, text: String)?
  private var lineRows: [Int] = []
  private var textFields: [KitCommitField] = []
  private var lineButtons: NSView!, linePopup: NSPopUpButton!, family: NSPopUpButton!, face: NSPopUpButton!
  private var size: KitCommitField!, color: NSColorWell!, tracking: KitCommitField!
  private var alignment: NSPopUpButton!, posX: KitCommitField!, posY: KitCommitField!
  private var plate: InspectorCheckbox!, barColor: NSColorWell!, background: NSColorWell!
  private var buildIn: NSPopUpButton!, buildOut: NSPopUpButton!, inSeconds: KitCommitField!, outSeconds: KitCommitField!
  private var addLine: NSButton!, removeLine: NSButton!
  private var rowTexts: [Int] = [], rowStyleHead = 0, rowPlate = 0, rowBar = 0, rowBackground = 0, rowBarWipe = 0
  private var faceChoices: [(String, String)] = []
  private var buildInChoices: [TitleBuild] = [], buildOutChoices: [TitleBuild] = []

  override init(frame: NSRect) {
    super.init(frame: frame)
    pending.onFinish = { [weak self] outcome in
      self?.pendingColorLine = nil
      if outcome != .committed, let id = self?.titleID { self?.refresh(id: id, force: true) }
    }
    add(nil, makeLabel("Title", heading: true), height: 20, heading: true)
    for i in 0..<4 {
      let f = field(false) { [weak self] text in self?.setText(line: i, text) }
      f.placeholderString = "Line \(i + 1)"
      f.typing = { [weak self] text in self?.typeText(line: i, text) }
      f.cancelled = { [weak self] in self?.pending.cancel() }
      textFields.append(f)
      rowTexts.append(add("Line \(i + 1)", f))
    }
    addLine = button("Add Line", #selector(addLineClicked)); removeLine = button("Remove Line", #selector(removeLineClicked))
    let both = NSView(); both.addSubview(addLine); both.addSubview(removeLine); lineButtons = both
    add(nil, lineButtons)
    rowStyleHead = add(nil, makeLabel("Style", heading: true), height: 20, heading: true)
    linePopup = popup(["Line 1"], #selector(styleLineChanged(_:)))
    add("Style of", linePopup)
    family = popup([], #selector(familyChanged(_:)))
    add("Font", family)
    face = popup([], #selector(faceChanged(_:)))
    add("Face", face)
    size = field { [weak self] t in self?.setSize(t) }
    add("Size", size)
    color = well(#selector(colorChanged(_:)))
    add("Color", color)
    tracking = field { [weak self] t in self?.setTracking(t) }
    add("Tracking", tracking, extra: nil)
    alignment = popup(["Left", "Center", "Right"], #selector(alignmentChanged(_:)))
    add("Alignment", alignment)
    posX = field { [weak self] t in self?.setPosition(x: t) }
    add("Position X", posX)
    posY = field { [weak self] t in self?.setPosition(y: t) }
    add("Position Y", posY)
    plate = checkbox("Plate", #selector(plateChanged(_:)))
    rowPlate = add("Lower Third", plate)
    barColor = well(#selector(barColorChanged(_:)))
    rowBar = add("Bar Color", barColor)
    background = well(#selector(backgroundChanged(_:)))
    rowBackground = add("Background", background)
    buildIn = popup([], #selector(buildInChanged(_:)))
    add("Build In", buildIn)
    inSeconds = field { [weak self] t in self?.setBuildSeconds(in: true, t) }
    add("Build In Time", inSeconds)
    buildOut = popup([], #selector(buildOutChanged(_:)))
    add("Build Out", buildOut)
    outSeconds = field { [weak self] t in self?.setBuildSeconds(in: false, t) }
    add("Build Out Time", outSeconds)
    _ = rowBarWipe
  }
  required init?(coder: NSCoder) { fatalError("Programmatic panel") }

  override func layout() {
    super.layout()
    let w = lineButtons.bounds.width
    addLine.frame = NSRect(x: 0, y: 0, width: max(10, w / 2 - 3), height: 20)
    removeLine.frame = NSRect(x: w / 2 + 3, y: 0, width: max(10, w / 2 - 3), height: 20)
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil { pending.commit() }
    super.viewWillMove(toWindow: newWindow)
  }
  /// Called before the panel is rebuilt for a different selection: an uncommitted colour or text is committed first.
  func settle() { pending.commit() }

  func refresh(id: UUID, force: Bool = false) {
    guard let w = workspace, let c = try? KitTitleEdits.titleContent(project: w.project, id: id) else { titleID = nil; return }
    if titleID != id { pending.commit(); styleLine = 0 }
    titleID = id; content = c; pending.workspace = w
    suppress = true; defer { suppress = false }
    let editable = w.mutationsAllowed
    let width = w.project.settings.width, height = w.project.settings.height
    styleLine = min(styleLine, c.lines.count - 1)
    hiddenRows = []
    for i in 0..<4 {
      if i < c.lines.count { textFields[i].show(c.lines[i].text, force: force); textFields[i].isEnabled = editable }
      else { hiddenRows.insert(rowTexts[i]) }
    }
    addLine.isEnabled = editable && c.lines.count < 4; removeLine.isEnabled = editable && c.lines.count > 1
    linePopup.removeAllItems(); linePopup.addItems(withTitles: c.lines.indices.map { "Line \($0 + 1)" })
    linePopup.selectItem(at: styleLine)
    let line = c.lines[styleLine]
    let fams = KitFonts.families()
    family.removeAllItems(); family.addItems(withTitles: fams)
    if !fams.contains(line.fontFamily) { family.addItem(withTitle: line.fontFamily) }
    family.selectItem(withTitle: line.fontFamily)
    faceChoices = KitFonts.faces(of: line.fontFamily)
    face.removeAllItems(); face.addItems(withTitles: faceChoices.map(\.0))
    face.selectItem(at: faceChoices.firstIndex { $0.1 == line.fontPostScript } ?? 0)
    size.show(KitTitleEdits.sizeText(line, height: height), force: force)
    tracking.show(MotionFieldText.format(line.tracking, unit: .percent), force: force)
    color.color = Self.nsColor(line.color)
    alignment.selectItem(at: ["left", "center", "right"].firstIndex(of: c.alignment) ?? 1)
    let pos = KitTitleEdits.positionText(c, width: width, height: height)
    posX.show(pos.x, force: force); posY.show(pos.y, force: force)
    plate.state = c.plate ? .on : .off
    barColor.color = Self.nsColor(c.barColor ?? TitleTemplates.gold)
    background.color = Self.nsColor(c.background ?? TitleTemplates.navy)
    if c.template != .lowerThird { hiddenRows.insert(rowPlate); hiddenRows.insert(rowBar) }
    if c.template != .card { hiddenRows.insert(rowBackground) }
    buildInChoices = c.template == .lowerThird ? [.none, .fade, .barWipe] : [.none, .fade]
    buildOutChoices = buildInChoices
    let names: [TitleBuild: String] = [.none: "None", .fade: "Fade", .barWipe: "Bar Wipe"]
    for (pop, choices, now) in [(buildIn!, buildInChoices, c.buildIn), (buildOut!, buildOutChoices, c.buildOut)] {
      pop.removeAllItems(); pop.addItems(withTitles: choices.map { names[$0] ?? "" })
      pop.selectItem(at: choices.firstIndex(of: now) ?? 0)
    }
    inSeconds.show(KitInspectorText.formatSeconds(try! Time(Int64((c.buildInSeconds * 1000).rounded()), 1000)), force: force)
    outSeconds.show(KitInspectorText.formatSeconds(try! Time(Int64((c.buildOutSeconds * 1000).rounded()), 1000)), force: force)
    for v in [linePopup, family, face, alignment, buildIn, buildOut] as [NSControl] { v.isEnabled = editable }
    for v in [size, tracking, posX, posY, inSeconds, outSeconds] as [NSControl] { v.isEnabled = editable }
    for v in [color, barColor, background] as [NSColorWell] { v.isEnabled = editable }
    plate.isEnabled = editable
    needsLayout = true
  }
  static func nsColor(_ c: [Double]) -> NSColor {
    NSColor(srgbRed: c.count > 0 ? c[0] : 1, green: c.count > 1 ? c[1] : 1, blue: c.count > 2 ? c[2] : 1, alpha: c.count > 3 ? c[3] : 1)
  }
  static func rgba(_ color: NSColor) -> [Double]? {
    guard let c = color.usingColorSpace(.sRGB) else { return nil }
    return [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent].map { min(1, max(0, Double($0))) }
  }

  // MARK: hand-path actions (the parity check calls these)

  /// Commit: one builder call, one undo step; a refusal reverts the boxes and says why.
  func perform(_ change: KitTitleChange) {
    guard !suppress, let w = workspace, let id = titleID else { return }
    pending.cancel()
    do { if let op = try KitTitleEdits.operation(project: w.project, id: id, change: change) { w.apply(op) } else { refresh(id: id, force: true) } }
    catch { w.kitStatus(KitInspectorText.plain(error)); refresh(id: id, force: true) }
  }
  func setText(line: Int, _ text: String) {
    // The live preview holds EXACTLY this text: commit it as the one step. Anything else (a later keystroke the preview
    // refused, e.g. 501 characters after a valid 500) is validated fresh by `perform`: invalid text reverts, no step.
    if pending.isActive, lastPreview?.line == line, lastPreview?.text == text {
      pending.commit(); lastPreview = nil
      if let id = titleID { refresh(id: id, force: true) }
      return
    }
    lastPreview = nil
    perform(.text(line, text))
  }
  /// Save / Quit / save-before-open: finish what is being typed or dragged first, so cancelling previews cannot lose it.
  func settleForSave() {
    for f in textFields where f.isBeingEdited { f.commitIfChanged() }
    pending.commit()
  }
  /// While typing: preview through KitPreviewStore, no undo step.
  func typeText(line: Int, _ text: String) {
    guard !suppress, let w = workspace, let id = titleID else { return }
    do {
      guard let op = try KitTitleEdits.operation(project: w.project, id: id, change: .text(line, text)) else { return }
      pending.workspace = w
      if pending.preview(id: id, op) { lastPreview = (line, text) } else { lastPreview = nil; w.kitStatus("Another edit is in progress; finish it before typing here.") }
    } catch { lastPreview = nil; w.kitStatus(KitInspectorText.plain(error)) }
  }
  func setSize(_ t: String) { perform(.sizePx(styleLine, t)) }
  func setTracking(_ t: String) { perform(.tracking(styleLine, t)) }
  func setPosition(x: String? = nil, y: String? = nil) {
    if let x { perform(.positionX(x)) }
    if let y { perform(.positionY(y)) }
  }
  func setAlignment(_ a: String) { perform(.alignment(a)) }
  func setFont(family: String, postScript: String) { perform(.fontFamily(styleLine, family: family, postScript: postScript)) }
  func setFace(_ postScript: String) { perform(.face(styleLine, postScript: postScript)) }
  func setPlate(_ on: Bool) { perform(.plate(on)) }
  func setBuild(in isIn: Bool, _ b: TitleBuild) { perform(isIn ? .buildIn(b) : .buildOut(b)) }
  func setBuildSeconds(in isIn: Bool, _ t: String) { perform(isIn ? .buildInSeconds(t) : .buildOutSeconds(t)) }
  func setColor(_ rgba: [Double]) { liveColor(.color(styleLine, rgba)) }
  func setBarColor(_ rgba: [Double]) { liveColor(.barColor(rgba)) }
  func setBackground(_ rgba: [Double]) { liveColor(.background(rgba)) }
  private func liveColor(_ change: KitTitleChange) {
    guard !suppress, let w = workspace, let id = titleID else { return }
    do {
      guard let op = try KitTitleEdits.operation(project: w.project, id: id, change: change) else { return }
      pending.workspace = w
      if pending.preview(id: id, op) { pending.commitAfterIdle() }
    } catch { w.kitStatus(KitInspectorText.plain(error)) }
  }
  /// Commits whatever is previewed (the colour panel closed, the selection changed).
  func commitPending() { pending.commit() }

  @objc func addLineClicked() { perform(.addLine) }
  @objc func removeLineClicked() { perform(.removeLine(styleLine)) }
  @objc func styleLineChanged(_ s: NSPopUpButton) { guard !suppress, let id = titleID else { return }; styleLine = max(0, s.indexOfSelectedItem); refresh(id: id) }
  @objc func familyChanged(_ s: NSPopUpButton) {
    guard let name = s.titleOfSelectedItem else { return }
    let faces = KitFonts.faces(of: name)
    setFont(family: name, postScript: faces.first { $0.0 == "Regular" }?.1 ?? faces[0].1)
  }
  @objc func faceChanged(_ s: NSPopUpButton) { if faceChoices.indices.contains(s.indexOfSelectedItem) { setFace(faceChoices[s.indexOfSelectedItem].1) } }
  @objc func colorChanged(_ s: NSColorWell) { if let c = Self.rgba(s.color) { setColor(c) } }
  @objc func barColorChanged(_ s: NSColorWell) { if let c = Self.rgba(s.color) { setBarColor(c) } }
  @objc func backgroundChanged(_ s: NSColorWell) { if let c = Self.rgba(s.color) { setBackground(c) } }
  @objc func alignmentChanged(_ s: NSPopUpButton) { setAlignment(["left", "center", "right"][max(0, s.indexOfSelectedItem)]) }
  @objc func plateChanged(_ s: NSButton) { setPlate(s.state == .on) }
  @objc func buildInChanged(_ s: NSPopUpButton) { if buildInChoices.indices.contains(s.indexOfSelectedItem) { setBuild(in: true, buildInChoices[s.indexOfSelectedItem]) } }
  @objc func buildOutChanged(_ s: NSPopUpButton) { if buildOutChoices.indices.contains(s.indexOfSelectedItem) { setBuild(in: false, buildOutChoices[s.indexOfSelectedItem]) } }

  // Proof access.
  func proofTextField(_ i: Int) -> KitCommitField { textFields[i] }
  var proofPendingActive: Bool { pending.isActive }
}
