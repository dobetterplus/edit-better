import AppKit
import EditBetterCore

/// WO10-P2: Custom Speed (REF §2a), pointing at the clip with an arrow. ◉ Rate [__] % / ○ Duration [timecode]; Forward only
/// (no Reverse); Ripple shown ticked and disabled (ripple is always on, R4). Typing in a field picks its mode. Enter applies ONE
/// step and keeps the popover open (it re-reads the clip); Esc closes. Duration mode (ruling 3a): rate = the clip's EXACT
/// non-Hold source span / the typed duration, to 0.1 % (`RetimeCommands.rate`); Holds keep their length.
@MainActor final class RetimePopoverController: NSViewController, NSPopoverDelegate, NSTextFieldDelegate {
  weak var workspace: Workspace?
  let itemID: UUID
  let popover = NSPopover()
  let rateMode = NSButton(radioButtonWithTitle: "Rate", target: nil, action: nil)
  let durationMode = NSButton(radioButtonWithTitle: "Duration", target: nil, action: nil)
  let rateField = NSTextField(string: ""), durationField = NSTextField(string: "")
  let forward = NSButton(radioButtonWithTitle: "Forward", target: nil, action: nil)
  let ripple = NSButton(checkboxWithTitle: "Ripple", target: nil, action: nil)
  let status = NSTextField(labelWithString: "")
  private var closed = false

  init(workspace: Workspace, item: UUID) {
    self.workspace = workspace; self.itemID = item
    super.init(nibName: nil, bundle: nil)
  }
  @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

  override func loadView() {
    let title = NSTextField(labelWithString: "Custom Speed")
    title.font = .boldSystemFont(ofSize: 13)
    forward.state = .on
    ripple.state = .on; ripple.isEnabled = false
    rateMode.state = .on
    for radio in [rateMode, durationMode] { radio.target = self; radio.action = #selector(modeClicked(_:)) }
    rateField.target = self; rateField.action = #selector(rateEntered(_:))
    durationField.target = self; durationField.action = #selector(durationEntered(_:))
    for field in [rateField, durationField] {
      field.textColor=NSColor(cgColor:Night.text)!;field.backgroundColor=NSColor(cgColor:Night.ground)!
      field.delegate = self
      field.widthAnchor.constraint(equalToConstant: 110).isActive = true
    }
    status.textColor = NSColor(cgColor:Night.textSecondary)!
    status.font = .systemFont(ofSize: 11)
    func row(_ views: [NSView]) -> NSStackView {
      let r = NSStackView(views: views); r.orientation = .horizontal; r.spacing = 8; return r
    }
    let stack = NSStackView(views: [
      title,
      row([NSTextField(labelWithString: "Direction:"), forward]),
      row([rateMode, rateField, NSTextField(labelWithString: "%"), ripple]),
      row([durationMode, durationField]),
      status,
    ])
    stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
    stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
    title.textColor=NSColor(cgColor:Night.text)!
    for row in stack.arrangedSubviews.compactMap({ $0 as? NSStackView }) {
      for label in row.arrangedSubviews.compactMap({ $0 as? NSTextField }) where !label.isEditable { label.textColor=NSColor(cgColor:Night.textSecondary)! }
    }
    stack.wantsLayer=true;stack.layer?.backgroundColor=Night.panel
    view = stack
  }

  /// The clip as the project holds it now (nil once it is gone).
  private var item: TimelineItem? {
    guard let w = workspace, let seq = try? Editor.current(w.project) else { return nil }
    return TimelineAccess.item(itemID, in: seq)
  }
  func show() {
    guard let w = workspace, let clip = w.root.timeline.geometry?.clips.first(where: { $0.id == itemID }) else { return }
    _ = view
    if clip.retime == nil { w.root.timeline.retimeForced = itemID }
    popover.contentViewController = self
    popover.behavior = .transient
    popover.delegate = self
    refresh()
    let visible = clip.rect.intersection(w.root.timeline.visibleRect)
    popover.show(relativeTo: visible.isNull || visible.isEmpty ? clip.rect : visible, of: w.root.timeline, preferredEdge: .minY)
    view.window?.makeFirstResponder(rateField)
  }
  /// The fields show the clip's current rate and non-Hold length.
  func refresh() {
    guard let w = workspace, let item else { return }
    rateField.stringValue = RetimeCommands.percentText(RetimeCommands.currentRate(item))
    durationField.stringValue = ((try? RetimeCommands.moving(item)) ?? item.duration).timecode(w.project.settings.frameRate)
    status.stringValue = ""
  }
  @objc func modeClicked(_ sender: NSButton) {
    rateMode.state = sender === rateMode ? .on : .off
    durationMode.state = sender === durationMode ? .on : .off
  }
  func controlTextDidBeginEditing(_ obj: Notification) {
    modeClicked((obj.object as? NSTextField) === durationField ? durationMode : rateMode)
  }
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    if selector == #selector(NSResponder.cancelOperation(_:)) { close(); return true }
    return false
  }
  @objc func rateEntered(_ sender: Any?) {
    modeClicked(rateMode)
    let text = rateField.stringValue.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)
    guard let percent = Double(text), let rate = try? RetimeRate(percent: percent) else {
      status.stringValue = "Type a speed from 2 to 2000 %."; return
    }
    commit(rate)
  }
  @objc func durationEntered(_ sender: Any?) {
    modeClicked(durationMode)
    guard let w = workspace, let item else { return }
    let rate = w.project.settings.frameRate
    guard let typed = try? ColorCommandRouter.time(durationField.stringValue.trimmingCharacters(in: .whitespaces), playhead: .zero, rate: rate),
      typed > .zero else { status.stringValue = "Type a duration like 00:00:01:04."; return }
    // FAIL-FIRST (RC-C3): the clip's timeline length (Holds included) used as the source span.
    let span = RetimeCommands.fault("RC_DURATION_TIMELINE") ? item.duration : RetimeCommands.sourceSpan(item)
    guard let speed = try? RetimeCommands.rate(sourceSpan: span, duration: typed) else {
      status.stringValue = "That duration needs a speed outside 2–2000 %."; return
    }
    commit(speed)
  }
  private func commit(_ rate: RetimeRate) {
    guard let w = workspace else { return }
    w.apply(RetimeCommands.speed([itemID], rate))
    refresh()
    rateField.stringValue = RetimeCommands.percentText(rate)
  }
  override func cancelOperation(_ sender: Any?) { close() }
  func close() {
    if popover.isShown { popover.performClose(nil) }
    released()
  }
  func popoverDidClose(_ notification: Notification) { released() }
  /// Releases every piece of popover state (the forced bar, the shared slot). Idempotent.
  private func released() {
    guard !closed else { return }
    closed = true
    if let timeline = workspace?.root.timeline, timeline.retimeForced == itemID { timeline.retimeForced = nil }
    if RetimeUI.popover === self { RetimeUI.popover = nil }
  }
}

private extension Time {
  func timecode(_ rate: FrameRate) -> String { Timecode.format(self, rate: rate) }
}
