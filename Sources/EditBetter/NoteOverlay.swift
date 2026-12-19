import AppKit
import EditBetterCore

// WO-08 lane 4 (L4): note pins on the picture (NT-01, NT-03), above the transform overlay (step 0's H10 slot).
// While idle it never hit-tests, except its own two small buttons (bottom-right corner), so every other click reaches
// the viewer exactly as before. `arm()` = the one-click "place a note" mode: the next click on the picture opens a small
// text field there; Return saves ONE step "Add Note", Esc cancels. Pins show while the playhead is within ±0.5 s of
// a note: open notes gold, done notes grey. Nothing here renders into a frame, PNG or export (NT-05).
@MainActor final class NoteOverlay: NSView, NSTextFieldDelegate, ViewerPictureFollower {
  override var isFlipped: Bool { true }
  private(set) var armed = false
  /// The workspace (explicit for self-tests; otherwise the viewer's transform overlay host, set at project open).
  weak var explicitWorkspace: Workspace?
  var workspace: Workspace? { explicitWorkspace ?? ((superview as? ViewerView)?.transformOverlay.host as? Workspace) }

  static let gold = NSColor(srgbRed: 0xfc / 255, green: 0xbc / 255, blue: 0x04 / 255, alpha: 1)
  static let doneGrey = NSColor(calibratedWhite: 0.62, alpha: 1)
  static let pinRadius: CGFloat = 7

  let noteButton = NSButton(title: "Note", target: nil, action: nil)
  let listButton = NSButton(title: "Notes", target: nil, action: nil)
  private(set) var field: NSTextField?
  /// The click being written: timeline time (the playhead at the click) and the point on the picture.
  private(set) var pending: (time: Time, point: [Double])?
  private var poll: Timer?
  private var drawnKey: String = ""
  private var notesKey: String = ""
  private var popover: NSPopover?
  let list = NotesListView()

  override init(frame: NSRect) {
    super.init(frame: frame)
    for (b, action, tip) in [(noteButton, #selector(noteButtonPressed), "Pin a note: click the picture where it goes"),
                             (listButton, #selector(showList), "Show the notes list")] {
      b.bezelStyle = .rounded; b.controlSize = .small; b.font = .systemFont(ofSize: 10)
      b.target = self; b.action = action; b.toolTip = tip; addSubview(b)
    }
    noteButton.setButtonType(.pushOnPushOff)
  }
  required init?(coder: NSCoder) { fatalError("Programmatic overlay") }

  override func layout() {
    super.layout()
    let y = bounds.maxY - 28
    listButton.frame = NSRect(x: bounds.maxX - 66, y: y, width: 58, height: 22)
    noteButton.frame = NSRect(x: bounds.maxX - 124, y: y, width: 54, height: 22)
    field.map { position($0) }
  }

  // MARK: hit testing (idle: only the buttons)

  override func hitTest(_ point: NSPoint) -> NSView? {
    if ScopeRegionStore.shared.enabled { let l = convert(point, from: superview); return [noteButton, listButton].first { !$0.isHidden && $0.frame.contains(l) }.map { $0.hitTest(l) ?? $0 } }
    if armed { return super.hitTest(point) }
    let local = convert(point, from: superview)
    for b in [noteButton, listButton] where !b.isHidden && b.frame.contains(local) { return b.hitTest(local) ?? b }
    return nil
  }
  override var acceptsFirstResponder: Bool { armed }

  // MARK: arming and placing

  @objc private func noteButtonPressed() { armed ? disarm() : arm() }
  /// NT-01 (step 0's `s3ArmNote` calls this): the next click on the picture places a note.
  func arm() {
    guard let w = workspace else { return }
    if armed && field != nil { return }
    if !armed { rememberFocus() }
    armed = true; noteButton.state = .on
    window?.makeFirstResponder(self)
    window?.invalidateCursorRects(for: self)
    w.s3Status("Click the picture where the note goes (Esc cancels).")
  }
  func disarm() {
    // Focus fix: hand the keyboard back BEFORE the field goes (resigning ends its editing cleanly), so timeline
    // shortcuts (Cmd-B, ...) work right after Return / Esc / empty text / the Note button / Note at Playhead.
    restoreFocus()
    field?.removeFromSuperview(); field = nil; pending = nil
    armed = false; noteButton.state = .off
    window?.invalidateCursorRects(for: self)
    needsDisplay = true
  }
  /// Focus fix: who held the keyboard before the overlay took it (recorded once per arm, never the overlay, its field or
  /// a field editor; a field editor records the field it was editing). Weak: a view that goes away is simply skipped.
  private(set) weak var focusBeforeArm: NSResponder?
  private func ownsFocus(_ r: NSResponder?) -> Bool {
    guard let r else { return true }
    if r === self || r === window { return true }
    if let v = r as? NSView, v.isDescendant(of: self) { return true }
    if let t = r as? NSTextView, t.isFieldEditor, let f = field, (t.delegate as AnyObject?) === f { return true }
    return false
  }
  private func rememberFocus() {
    focusBeforeArm = nil
    guard let window, var r = window.firstResponder, !ownsFocus(r) else { return }
    if let t = r as? NSTextView, t.isFieldEditor {
      guard let editing = t.delegate as? NSView else { return }
      r = editing
    }
    focusBeforeArm = r
  }
  /// Gives focus back to `focusBeforeArm` when the window's first responder is still the overlay, its field, the field
  /// editor, the window itself or nothing (never steals it from a view Chris has since clicked).
  private func restoreFocus() {
    let back = focusBeforeArm; focusBeforeArm = nil
    guard let window, ownsFocus(window.firstResponder) else { return }
    if let v = back as? NSView, v.window === window, !v.isHiddenOrHasHiddenAncestor, window.makeFirstResponder(v) { return }
    if window.firstResponder !== window { window.makeFirstResponder(nil) }
  }
  override func resetCursorRects() { if armed && field == nil { addCursorRect(bounds, cursor: .crosshair) } }
  override func keyDown(with event: NSEvent) {
    if armed && event.keyCode == 53 { disarm(); return }
    super.keyDown(with: event)
  }
  override func cancelOperation(_ sender: Any?) { if armed { disarm() } }
  override func mouseDown(with event: NSEvent) {
    guard armed, field == nil else { return }
    _ = place(at: convert(event.locationInWindow, from: nil))
  }
  /// The picture's rect in this view (top-left origin), the same rect the viewer's Region box uses.
  var pictureRect: CGRect { pictureRectForProof ?? (superview as? ViewerView)?.regionOverlay.pictureRect() ?? .zero }
  /// Self-tests only (a private workspace has no displayed picture): the picture rect to use instead.
  var pictureRectForProof: CGRect?
  /// A click at `p` (this view's points): opens the text field there when it is on the picture. Returns false (and
  /// stays armed) for a click outside the picture.
  @discardableResult func place(at p: CGPoint) -> Bool {
    guard armed, let w = workspace, let point = NotePins.normalized(p, picture: pictureRect) else { NSSound.beep(); return false }
    open(time: w.playhead, point: point)
    return true
  }
  /// "Note at Playhead" (the notes list): the same field at the picture's centre.
  func noteAtPlayhead() {
    guard let w = workspace else { return }
    if !armed { rememberFocus(); armed = true; noteButton.state = .on }
    field?.removeFromSuperview(); field = nil
    open(time: w.playhead, point: [0.5, 0.5])
  }
  private func open(time: Time, point: [Double]) {
    pending = (time, point)
    let f = NSTextField(string: "")
    f.placeholderString = "Note"; f.font = .systemFont(ofSize: 12); f.delegate = self
    f.bezelStyle = .roundedBezel; f.focusRingType = .default
    addSubview(f); field = f; position(f)
    window?.invalidateCursorRects(for: self)
    window?.makeFirstResponder(f)
  }
  /// VZOOM fix round 2: a zoom or pan (ViewerView.refreshPictureConsumers) moves an open note box onto its point's new
  /// place in the same turn; the pins repaint on the next display pass.
  func pictureRectChanged() {
    field.map { position($0) }
    needsDisplay = true
  }
  private func position(_ f: NSTextField) {
    guard let pending else { return }
    let at = NotePins.viewPoint(pending.point, picture: pictureRect)
    let size = NSSize(width: 220, height: 22)
    let x = min(max(bounds.minX + 4, at.x + Self.pinRadius + 4), bounds.maxX - size.width - 4)
    let y = min(max(bounds.minY + 4, at.y - size.height / 2), bounds.maxY - size.height - 32)
    f.frame = NSRect(origin: NSPoint(x: x, y: y), size: size)
  }
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    if selector == #selector(NSResponder.insertNewline(_:)) { commit(textView.string); return true }
    if selector == #selector(NSResponder.cancelOperation(_:)) { disarm(); return true }
    return false
  }
  /// Return in the field: ONE step "Add Note" through the hand door (`s3Apply .external` = the hand-edit path;
  /// refused with the status line while Claude's turn holds the lock). Empty text = cancel.
  func commit(_ text: String) {
    guard let w = workspace, let pending else { disarm(); return }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { disarm(); return }
    do {
      let note = try NoteCommandRouter.makeNote(project: w.s3Project, time: pending.time, point: pending.point, text: text)
      try w.s3Apply(NoteEdits.add(note), source: .external)
      disarm()
      w.s3NotesChanged(); list.reload()
      w.s3Status("Note added (Cmd-Z takes it back).")
    } catch { w.notice(error) }
  }

  // MARK: the notes list (interim host until the Claude panel's Notes tab hosts NotesListView: hook request in STATUS)

  @objc func showList() {
    guard let w = workspace else { return }
    list.workspace = w; list.overlay = self; list.reload()
    let p = popover ?? NSPopover()
    if p.contentViewController == nil {
      let vc = NSViewController(); vc.view = list; p.contentViewController = vc; p.behavior = .transient
      p.contentSize = NSSize(width: 460, height: 320)
    }
    popover = p
    p.show(relativeTo: listButton.bounds, of: listButton, preferredEdge: .maxY)
  }

  // MARK: drawing (pins) and the light refresh loop

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    poll?.invalidate(); poll = nil
    guard window != nil else { return }
    // Pins follow the playhead without any Workspace hook: a 10 Hz check that redraws only when what shows changes.
    let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
    RunLoop.main.add(t, forMode: .common); poll = t
  }
  private func tick() {
    guard let w = workspace else { return }
    let p = w.s3Project
    let visible = NotePins.visible(p, playhead: w.playhead)
    let key = visible.map { "\($0.id)\($0.done)\($0.point)\($0.text)" }.joined() + "\(pictureRect)"
    if key != drawnKey { needsDisplay = true }
    let nkey = p.notes.map { "\($0.id)\($0.done)\($0.time.value)/\($0.time.timescale)\($0.anchorState)\($0.text)" }.joined() + "\(p.timelineHistory)"
    if nkey != notesKey { notesKey = nkey; w.root.ruler.needsDisplay = true; if list.window != nil { list.reload() } }
  }
  /// The pins showing now and where (this view's points); the checks and the drive read it.
  func pinPlacements() -> [(note: ViewerNote, center: CGPoint)] {
    guard let w = workspace else { return [] }
    let picture = pictureRect
    guard picture.width > 0 else { return [] }
    return NotePins.visible(w.s3Project, playhead: w.playhead).map { ($0, NotePins.viewPoint($0.point, picture: picture)) }
  }
  override func draw(_ dirtyRect: NSRect) {
    let pins = pinPlacements()
    drawnKey = pins.map { "\($0.note.id)\($0.note.done)\($0.note.point)\($0.note.text)" }.joined() + "\(pictureRect)"
    if let pending, armed {
      drawPin(at: NotePins.viewPoint(pending.point, picture: pictureRect), color: Self.gold, label: nil)
    }
    for pin in pins {
      drawPin(at: pin.center, color: pin.note.done ? Self.doneGrey : Self.gold, label: pin.note.text)
    }
    if ProcessInfo.processInfo.environment["EDITBETTER_NOTE_REPORT"] == "1", let window {
      let picture = pictureRect
      let inWindow = convert(picture, to: nil), content = window.contentView?.bounds.height ?? 0
      let pinsOut = pins.map { p -> [String: Any] in
        let c = convert(p.center, to: nil)
        return ["id": p.note.id.uuidString, "u": p.note.point[0], "v": p.note.point[1], "done": p.note.done, "x": c.x, "y": content - c.y]
      }
      let obj: [String: Any] = ["picture": [inWindow.minX, content - inWindow.maxY, inWindow.width, inWindow.height],
        "noteButton": center(noteButton), "listButton": center(listButton), "pins": pinsOut]
      if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) { print("NOTE DRIVE GEOMETRY " + String(decoding: data, as: UTF8.self)); fflush(nil) }
    }
  }
  /// A button's centre in window-content points, top-left origin (the drive's coordinates).
  private func center(_ b: NSView) -> [CGFloat] {
    guard let window else { return [] }
    let c = b.convert(NSPoint(x: b.bounds.midX, y: b.bounds.midY), to: nil)
    return [c.x, (window.contentView?.bounds.height ?? 0) - c.y]
  }
  private func drawPin(at c: CGPoint, color: NSColor, label: String?) {
    let r = Self.pinRadius
    let ring = NSBezierPath(ovalIn: NSRect(x: c.x - r - 1.5, y: c.y - r - 1.5, width: 2 * r + 3, height: 2 * r + 3))
    NSColor(calibratedWhite: 0.05, alpha: 0.85).setFill(); ring.fill()
    let dot = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
    color.setFill(); dot.fill()
    guard let label, !label.isEmpty else { return }
    let text = label.count > 40 ? String(label.prefix(39)) + "…" : label
    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.white]
    let size = (text as NSString).size(withAttributes: attrs)
    var box = NSRect(x: c.x + r + 5, y: c.y - size.height / 2 - 2, width: size.width + 10, height: size.height + 4)
    if box.maxX > bounds.maxX - 4 { box.origin.x = c.x - r - 5 - box.width }
    NSColor(calibratedWhite: 0.08, alpha: 0.78).setFill(); NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
    (text as NSString).draw(at: NSPoint(x: box.minX + 5, y: box.minY + 2), withAttributes: attrs)
  }
}
