import AppKit
import EditBetterCore

// WO-08 lane 4 (L4): the notes list (NT-03). Header: "Note at Playhead" and "Attach open notes to my next request";
// one row per note: time, text (editable, Return saves ONE step "Edit Note"), what was heard, Go To, Done / Reopen,
// Delete. Every change is the same `NoteEdits` builder the Claude commands use (PARITY, PX-C2), through the hand door.
// Hosted today by the viewer's "Notes" popover (NoteOverlay); the Claude panel's Notes tab hosts this same view once
// lane 1 adds the tab (hook request in docs/WO08-L4-STATUS.md).
@MainActor final class NotesListView: NSView, NSTextFieldDelegate {
  weak var workspace: Workspace?
  weak var overlay: NoteOverlay?
  override var isFlipped: Bool { true }
  private let header = NSStackView()
  private let scroll = NSScrollView()
  private let rows = FlippedStack()
  private let atPlayhead = NSButton(title: "Note at Playhead", target: nil, action: nil)
  private let attach = NSButton(title: "Attach open notes to my next request", target: nil, action: nil)
  private let empty = NSTextField(labelWithString: "No notes yet. Click Note, then click the picture.")
  private var ids: [NSTextField: UUID] = [:]

  override init(frame: NSRect) {
    super.init(frame: frame.isEmpty ? NSRect(x: 0, y: 0, width: 460, height: 320) : frame)
    for (b, action) in [(atPlayhead, #selector(noteAtPlayhead)), (attach, #selector(attachOpenNotes))] {
      b.bezelStyle = .rounded; b.controlSize = .small; b.font = .systemFont(ofSize: 11); b.target = self; b.action = action
    }
    wantsLayer=true;layer?.backgroundColor=Night.panel
    header.orientation = .horizontal; header.spacing = 8
    header.addArrangedSubview(atPlayhead); header.addArrangedSubview(attach)
    rows.orientation = .vertical; rows.alignment = .leading; rows.spacing = 6
    rows.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
    scroll.documentView = rows; scroll.hasVerticalScroller = true; scroll.drawsBackground = false
    empty.font = .systemFont(ofSize: 11); empty.textColor = NSColor(cgColor:Night.textSecondary)!
    for v in [header, scroll, empty] as [NSView] { addSubview(v) }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic list") }
  convenience init() { self.init(frame: .zero) }

  override func layout() {
    super.layout()
    header.frame = NSRect(x: 10, y: 8, width: bounds.width - 20, height: 24)
    scroll.frame = NSRect(x: 10, y: 40, width: bounds.width - 20, height: max(0, bounds.height - 48))
    rows.frame.size.width = scroll.contentSize.width
    rows.layoutSubtreeIfNeeded()
    rows.frame.size.height = max(scroll.contentSize.height, rows.fittingSize.height)
    empty.frame = NSRect(x: 12, y: 46, width: bounds.width - 24, height: 18)
  }

  /// Rebuild the rows from the committed project (cheap: a handful of notes).
  func reload() {
    rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
    ids.removeAll()
    guard let w = workspace else { return }
    let p = w.s3Project, rate = p.settings.frameRate
    let notes = NotePins.ordered(p)
    empty.isHidden = !notes.isEmpty
    attach.isEnabled = notes.contains { !$0.done }
    for note in notes {
      let at = NotePins.timelineTime(note, project: p)
      var where_ = Timecode.format(at ?? note.time, rate: rate)
      switch note.anchorState {
      case .trimmed_away: where_ += " · trimmed away"
      case .clip_removed: where_ += " · clip removed"
      case .ok: if at == nil { where_ += " · in another timeline" }
      }
      let time = NSTextField(labelWithString: where_)
      time.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); time.textColor = note.done ? NSColor(cgColor:Night.textSecondary)! : NSColor(cgColor:Night.text)!
      let text = NSTextField(string: note.text)
      text.textColor=NSColor(cgColor:Night.text)!;text.backgroundColor=NSColor(cgColor:Night.ground)!
      text.font = .systemFont(ofSize: 12); text.delegate = self; text.lineBreakMode = .byTruncatingTail
      text.widthAnchor.constraint(equalToConstant: 300).isActive = true
      ids[text] = note.id
      let heard = NSTextField(labelWithString: "Heard: " + (note.heard.isEmpty ? "(nothing)" : note.heard))
      heard.font = .systemFont(ofSize: 10); heard.textColor = NSColor(cgColor:Night.textSecondary)!; heard.lineBreakMode = .byTruncatingTail
      heard.widthAnchor.constraint(lessThanOrEqualToConstant: 420).isActive = true
      let go = button("Go To") { [weak self] in self?.goTo(note.id) }
      go.isEnabled = at != nil
      let done = button(note.done ? "Reopen" : "Done") { [weak self] in self?.setDone(note.id, !note.done) }
      let delete = button("Delete") { [weak self] in self?.remove(note.id) }
      let top = NSStackView(views: [time, go, done, delete]); top.spacing = 6
      let row = NSStackView(views: [top, text, heard]); row.orientation = .vertical; row.alignment = .leading; row.spacing = 2
      InspectorStyle.card(row)
      rows.addArrangedSubview(row)
    }
    needsLayout = true
  }
  private func button(_ title: String, _ action: @escaping () -> Void) -> NSButton {
    let b = ClosureButton(label: title)
    b.bezelStyle = .rounded; b.controlSize = .mini; b.font = .systemFont(ofSize: 10); b.handler = action
    return b
  }

  // MARK: hand actions (each ONE step through the hand door; the parity self-test drives these)

  func goTo(_ id: UUID) {
    guard let w = workspace, let note = w.s3Project.notes.first(where: { $0.id == id }),
      let at = NotePins.timelineTime(note, project: w.s3Project) else { return }
    w.setPlayhead(at)
  }
  func edit(_ id: UUID, text: String) {
    guard let w = workspace, var note = w.s3Project.notes.first(where: { $0.id == id }) else { return }
    let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !body.isEmpty, body != note.text else { reload(); return }
    note.text = body
    commit(NoteEdits.edit(note))
  }
  func setDone(_ id: UUID, _ done: Bool) {
    guard let w = workspace, let note = w.s3Project.notes.first(where: { $0.id == id }), note.done != done else { return }
    commit(NoteEdits.done(note, done))
  }
  func remove(_ id: UUID) {
    guard let w = workspace, w.s3Project.notes.contains(where: { $0.id == id }) else { return }
    commit(NoteEdits.remove(id))
  }
  private func commit(_ op: EditOperation) {
    guard let w = workspace else { return }
    do { try w.s3Apply(op, source: .external); w.s3NotesChanged() } catch { w.notice(error) }
    reload()
  }
  @objc func noteAtPlayhead() {
    guard let o = overlay ?? workspace?.root.viewer.noteOverlay else { return }
    window?.performClose(nil)
    o.noteAtPlayhead()
  }
  /// Opens the Claude panel about the open notes' clips (the frozen `s3OpenPanel` door) and types the open notes into
  /// its input, so they go with Chris's next request.
  @objc func attachOpenNotes() {
    guard let w = workspace else { return }
    let p = w.s3Project, rate = p.settings.frameRate
    let open = NotePins.ordered(p).filter { !$0.done }
    guard !open.isEmpty else { return }
    let lines = open.map { n -> String in
      let at = NotePins.timelineTime(n, project: p) ?? n.time
      return "- Note at \(Timecode.format(at, rate: rate)) (point \(String(format: "%.2f, %.2f", n.point[0], n.point[1]))): \(n.text)"
    }
    let block = "My open notes:\n" + lines.joined(separator: "\n") + "\n"
    window?.performClose(nil)
    w.s3OpenPanel(referencing: Set(open.compactMap(\.anchorItem)))
    if let input = w.window.firstResponder as? NSTextView { input.insertText(block, replacementRange: input.selectedRange()) }
  }
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard selector == #selector(NSResponder.insertNewline(_:)), let f = control as? NSTextField, let id = ids[f] else { return false }
    edit(id, text: textView.string)
    return true
  }
}

@MainActor private final class FlippedStack: NSStackView { override var isFlipped: Bool { true } }
@MainActor private final class ClosureButton: NSButton {
  var handler: (() -> Void)?
  override init(frame: NSRect) { super.init(frame: frame); target = self; action = #selector(fire) }
  required init?(coder: NSCoder) { fatalError("Programmatic button") }
  convenience init(label: String) { self.init(frame: .zero); title = label }
  @objc private func fire() { handler?() }
}
