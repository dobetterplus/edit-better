import AppKit
import CoreServices
import EditBetterCore

// WO-08 §6 + amendment (lane 1): the Claude pane's view, installed once into the lower-right pane's Claude slot
// (LP-H1, by S0-B's `installClaudePanel`). An NSView, never a window (PN-01, PN-C1). Header (model popup, New
// conversation, "Claude Code <version> · your Claude plan", two lines below 380 pt), the conversation (requests,
// Claude's replies and waiting follow-ups) and the input (multi-line; Return sends, Shift-Return new line; grows to 6 lines then scrolls; Send / Stop).
// It installs `workspace.panelHooks` (open / focusInput / turnChanged), consumes bare clicks so the conversation never
// pulls focus out of the input (delta C1, panel half), and focuses the input one run-loop turn after the pane is shown
// by the icon / View ▸ Claude / Control-Option-C, re-checking that Claude is still the shown pane (C2 path b).

/// The multi-line input. Workspace.key treats it as a text box (F-1, F-2: `editingTextView`); Return / Esc here.
@MainActor final class ClaudeInputView: NSTextView {
  var onSend: (() -> Void)?
  var onEscape: (() -> Void)?
  var onTextChange: (() -> Void)?
  override func keyDown(with event: NSEvent) {
    switch event.keyCode {
    case 36, 76:   // Return / Enter
      if event.modifierFlags.contains(.shift) { insertNewlineIgnoringFieldEditor(nil) } else { onSend?() }
    case 53: onEscape?()   // F-3, no turn running (Workspace.key stops a running turn before it gets here)
    default: super.keyDown(with: event)
    }
  }
  override func didChangeText() { super.didChangeText(); onTextChange?() }
}

/// A flipped stack for the conversation's document view.
@MainActor final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// One retained view per turn; event updates reuse the row views by tool id.
@MainActor private final class ClaudeWorkView: NSView {
  @MainActor private struct RowView {
    let view = FlippedView()
    let text = NSTextField(wrappingLabelWithString: "")
    let elapsed = NSTextField(labelWithString: "")
    let line = NSView()
    var rendered: PanelWork.Row?
    init() {
      for field in [text, elapsed] { field.isSelectable = false; field.font = .systemFont(ofSize: 11) }
      text.textColor = NSColor(cgColor: Night.text)!
      elapsed.textColor = NSColor(cgColor: Night.textSecondary)!
      elapsed.alignment = .right
      line.wantsLayer = true; line.layer?.backgroundColor = Night.hairline
      for v in [text, elapsed, line] { view.addSubview(v) }
    }
  }
  private let heading = NSTextField(labelWithString: "")
  private let helperCount = NSTextField(labelWithString: "")
  private let omitted = NSTextField(labelWithString: "Earlier steps omitted")
  let disclosure = NSButton(title: "", target: nil, action: nil)
  private var rowViews: [String: RowView] = [:]
  private var work: PanelWork
  private var expanded = false
  var resized: (() -> Void)?
  override var isFlipped: Bool { true }

  init(_ work: PanelWork) {
    self.work = work
    super.init(frame: .zero)
    identifier = NSUserInterfaceItemIdentifier("live-work-block")
    heading.identifier = NSUserInterfaceItemIdentifier("live-work-heading")
    heading.font = Night.labelFont(size: Night.labelSize) as NSFont
    heading.textColor = NSColor(cgColor: Night.textSecondary)!
    heading.isSelectable = false
    for field in [helperCount, omitted] {
      field.font = .systemFont(ofSize: 10.5); field.textColor = NSColor(cgColor: Night.textSecondary)!
      field.isSelectable = false
    }
    helperCount.alignment = .right
    disclosure.identifier = NSUserInterfaceItemIdentifier("live-work-disclosure")
    disclosure.setAccessibilityLabel("Show finished work")
    disclosure.bezelStyle = .recessed; disclosure.isBordered = false
    disclosure.alignment = .left; disclosure.font = .systemFont(ofSize: 11)
    disclosure.contentTintColor = NSColor(cgColor: Night.textSecondary)!
    disclosure.target = self; disclosure.action = #selector(toggle)
    for v in [heading, helperCount, omitted, disclosure] { addSubview(v) }
    update(work, force: true)
  }
  required init?(coder: NSCoder) { fatalError("Programmatic work view") }
  @objc private func toggle() {
    expanded.toggle()
    disclosure.setAccessibilityLabel(expanded ? "Hide finished work" : "Show finished work")
    update(work, force: true); resized?()
  }
  func update(_ work: PanelWork, force: Bool = false) {
    guard force || self.work != work else { return }
    self.work = work
    let keys = Set(work.rows.map(\.id))
    for key in Array(rowViews.keys) where !keys.contains(key) { rowViews.removeValue(forKey: key)?.view.removeFromSuperview() }
    for row in work.rows {
      var view: RowView
      if let old = rowViews[row.id] { view = old }
      else {
        view = RowView(); rowViews[row.id] = view
        view.text.identifier = NSUserInterfaceItemIdentifier("live-work-row-" + row.id)
        view.elapsed.identifier = NSUserInterfaceItemIdentifier("live-work-elapsed-" + row.id)
        addSubview(view.view)
      }
      if view.rendered != row {
        let mark = row.status == .running ? "●" : row.status == .completed ? "✓" : row.status == .failed ? "!" : "–"
        let text = mark + "  " + row.label + (row.helper ? (row.action.map { " · " + $0 } ?? "") : "")
          + (row.status == .ended ? " · ended with the turn" : "")
        let attributed = NSMutableAttributedString(string: text, attributes: [
          .font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor(cgColor: Night.text)!])
        let ink = row.status == .failed ? NSColor.systemRed : NSColor(cgColor:
          row.status == .running ? Night.gold : row.status == .completed ? Night.blue : Night.textSecondary)!
        attributed.addAttribute(.foregroundColor, value: ink, range: NSRange(location: 0, length: 1))
        view.text.attributedStringValue = attributed
        view.rendered = row; rowViews[row.id] = view
      }
      view.view.isHidden = work.ended != nil && !expanded
    }
    heading.isHidden = work.ended != nil; helperCount.isHidden = work.ended != nil
    disclosure.isHidden = work.ended == nil
    omitted.isHidden = work.omitted == 0 || (work.ended != nil && !expanded)
    let active = work.rows.filter { $0.helper && $0.status == .running }.count
    helperCount.stringValue = active == 0 ? "" : "\(active) \(active == 1 ? "helper" : "helpers") running"
    let count = "\(work.steps) steps · \(work.helpers) \(work.helpers == 1 ? "helper" : "helpers") · "
      + PanelWork.time((work.ended ?? ProcessInfo.processInfo.systemUptime) - work.started)
    disclosure.title = (expanded ? "▾ " : "▸ ") + (work.stopped ? "Stopped · " : "") + count
    disclosure.attributedTitle = NSAttributedString(string: disclosure.title, attributes: [
      .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(cgColor: Night.textSecondary)!])
    updateClocks()
  }
  func updateClocks() {
    let now = ProcessInfo.processInfo.systemUptime
    heading.attributedStringValue = NSAttributedString(string: work.ended == nil ? "Working · " + PanelWork.time(now - work.started) : "", attributes: [
      .font: heading.font ?? NSFont.systemFont(ofSize: Night.labelSize),
      .foregroundColor: NSColor(cgColor: Night.textSecondary)!, .kern: Night.labelTracking])
    for row in work.rows {
      rowViews[row.id]?.elapsed.stringValue = (row.helper && row.status == .running ? "running " : "")
        + PanelWork.time((row.ended ?? now) - row.started)
    }
  }
  @discardableResult func fit(width: CGFloat) -> CGFloat {
    let w = max(1, width)
    heading.frame = NSRect(x: 0, y: 1, width: w, height: 22)
    helperCount.frame = NSRect(x: max(0, w - 115), y: 4, width: min(w, 115), height: 16)
    helperCount.isHidden = work.ended != nil || w < 270
    disclosure.frame = NSRect(x: 0, y: 0, width: w, height: 24)
    var y: CGFloat = 26
    if !omitted.isHidden { omitted.frame = NSRect(x: 0, y: y, width: w, height: 18); y += 20 }
    for row in work.rows {
      guard let v = rowViews[row.id], !v.view.isHidden else { continue }
      let right: CGFloat = row.helper ? 82 : 42
      let left: CGFloat = row.parent != nil ? 14 : 0
      let textW = max(30, w - right - left - 8)
      v.text.preferredMaxLayoutWidth = textW
      let h = max(26, ceil(v.text.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height) + 10)
      v.view.frame = NSRect(x: 0, y: y, width: w, height: h)
      v.text.frame = NSRect(x: left, y: 5, width: textW, height: h - 10)
      v.elapsed.frame = NSRect(x: w - right, y: 6, width: right, height: 16)
      v.line.frame = NSRect(x: 0, y: h - 1, width: w, height: 1)
      y += h
    }
    frame.size = NSSize(width: w, height: y)
    return y
  }
}

@MainActor final class ClaudePanel: NSView, NSTextViewDelegate, NSMenuDelegate {
  weak var workspace: Workspace?
  let session: ClaudeSession
  /// App proofs use a private pasteboard, never the user's clipboard.
  static var proofCopyPasteboard: NSPasteboard?
  // header
  let modelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
  let newButton = NSButton(title: "New conversation", target: nil, action: nil)
  let versionLine = NSTextField(labelWithString: "")
  let contextLine = NSTextField(labelWithString: "")
  // conversation
  let conversation = NSScrollView()
  private let document = FlippedView()
  private var renderedEntries: [PanelEntry]?
  private var renderedWaiting: Int?, renderedWorkSerial: Int?
  private var workViews: [Int: ClaudeWorkView] = [:]
  private var workTimer: Timer?
  private var workRenderTimer: Timer?
  private let inputRule = NSView()
  // input
  let inputScroll = NSScrollView()
  let input = ClaudeInputView(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
  let sendButton = NSButton(title: "Send", target: nil, action: nil)
  /// Items referenced by "Ask Claude to change this…" (s3OpenPanel), sent with the next request.
  private(set) var referenced: Set<UUID> = []
  private let referenceLine = NSTextField(labelWithString: "")
  static let wideHeader: CGFloat = 380, rowHeight: CGFloat = 28, maxInputLines = 6
  override var isFlipped: Bool { true }

  init(workspace: Workspace) {
    self.workspace = workspace
    session = ClaudeSession(workspace: workspace)
    super.init(frame: .zero)
    wantsLayer = true; layer?.backgroundColor = Night.panel
    modelPopup.addItems(withTitles: ClaudeSession.modelChoices.map { $0.title })
    modelPopup.selectItem(at: ClaudeSession.modelChoices.firstIndex { $0.key == session.model } ?? 0)
    modelPopup.target = self; modelPopup.action = #selector(modelChanged)
    modelPopup.controlSize = .small; modelPopup.font = .systemFont(ofSize: 11)
    for item in modelPopup.itemArray {
      item.attributedTitle = NSAttributedString(string: item.title, attributes: [
        .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(cgColor: Night.textControl)!])
    }
    modelPopup.toolTip = "Which Claude model answers (Question 5)"
    modelPopup.wantsLayer = true; modelPopup.layer?.cornerRadius = 5
    modelPopup.layer?.borderWidth = 1; modelPopup.layer?.borderColor = Night.hairlineStrong
    modelPopup.layer?.backgroundColor = Night.raised
    modelPopup.contentTintColor = NSColor(cgColor: Night.textControl)!
    newButton.target = self; newButton.action = #selector(newConversation)
    newButton.bezelStyle = .rounded; newButton.controlSize = .small; newButton.font = .systemFont(ofSize: 11)
    newButton.title = ""; newButton.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "New conversation")
    newButton.setAccessibilityLabel("New conversation"); newButton.toolTip = "New conversation"
    newButton.isBordered = false; newButton.contentTintColor = NSColor(cgColor: Night.textControl)!
    newButton.wantsLayer = true; newButton.layer?.cornerRadius = 5
    newButton.layer?.borderColor = Night.hairlineStrong; newButton.layer?.borderWidth = 1
    contextLine.font = .systemFont(ofSize: 11)
    contextLine.toolTip = "How full this conversation is. Click New conversation when it's nearly full; Claude keeps what it learned in its memory."
    versionLine.font = .systemFont(ofSize: 11); versionLine.textColor = NSColor(cgColor: Night.textSecondary)!
    versionLine.lineBreakMode = .byTruncatingTail; versionLine.cell?.truncatesLastVisibleLine = true
    conversation.documentView = document
    conversation.hasVerticalScroller = true; conversation.drawsBackground = false; conversation.borderType = .noBorder
    conversation.backgroundColor = NSColor(cgColor: Night.panel)!; conversation.contentView.drawsBackground = false
    conversation.autohidesScrollers = true
    input.isRichText = false; input.allowsUndo = true; input.font = .systemFont(ofSize: 13)
    input.backgroundColor = NSColor(cgColor: Night.ground)!; input.textColor = NSColor(cgColor: Night.text)!
    input.insertionPointColor = NSColor(cgColor: Night.text)!
    input.textContainerInset = NSSize(width: 4, height: 4)
    input.isVerticallyResizable = true; input.isHorizontallyResizable = false
    input.textContainer?.widthTracksTextView = true
    input.isAutomaticQuoteSubstitutionEnabled = false; input.isAutomaticDashSubstitutionEnabled = false
    input.isAutomaticTextReplacementEnabled = false; input.isAutomaticSpellingCorrectionEnabled = false
    input.delegate = self
    input.setAccessibilityLabel("Ask Claude")
    inputScroll.documentView = input
    inputScroll.hasVerticalScroller = true; inputScroll.autohidesScrollers = true; inputScroll.borderType = .noBorder
    inputScroll.backgroundColor = NSColor(cgColor: Night.ground)!; inputScroll.wantsLayer = true
    inputScroll.layer?.cornerRadius = 6; inputScroll.layer?.borderWidth = 1; inputScroll.layer?.borderColor = Night.hairlineStrong
    inputScroll.layer?.masksToBounds = true
    inputRule.wantsLayer = true; inputRule.layer?.backgroundColor = Night.hairline
    sendButton.target = self; sendButton.action = #selector(sendOrStop)
    sendButton.bezelStyle = .rounded; sendButton.controlSize = .small; sendButton.keyEquivalent = ""
    sendButton.isBordered = false; sendButton.wantsLayer = true
    sendButton.layer?.backgroundColor = Night.blueDeep; sendButton.layer?.cornerRadius = 6
    referenceLine.font = .systemFont(ofSize: 11); referenceLine.textColor = NSColor(cgColor: Night.textSecondary)!; referenceLine.isHidden = true
    for v in [modelPopup, newButton, versionLine, contextLine, conversation, referenceLine, inputRule, inputScroll, sendButton] as [NSView] { addSubview(v) }
    input.onSend = { [weak self] in self?.send() }
    input.onEscape = { [weak self] in _ = self?.workspace?.handOffFocusToTimeline() }
    input.onTextChange = { [weak self] in self?.needsLayout = true }
    NotificationCenter.default.addObserver(self, selector: #selector(stopWorkTimers), name: NSApplication.willTerminateNotification, object: nil)
    session.changed = { [weak self] in self?.render() }
    // Delta §1.4 / review #3: the installable hooks S0-B's frozen StepThreeHost bodies call.
    workspace.panelHooks.open = { [weak self] items in self?.reference(items) }
    workspace.panelHooks.focusInput = { [weak self] in self?.focusInput() }
    workspace.panelHooks.turnChanged = { [weak self] in self?.render() }
    render()
  }
  required init?(coder: NSCoder) { fatalError("Programmatic Claude panel") }

  // MARK: focus (C1 panel half, C2, F-4)

  /// C1: a bare click in the panel (the conversation's background, the header's empty space) is consumed here, so it
  /// never reaches the slot or the pane and never pulls focus out of the input. Controls handle their own clicks.
  override func mouseDown(with event: NSEvent) {}
  override var acceptsFirstResponder: Bool { false }
  func focusInput() { window?.makeFirstResponder(input) }
  var inputFocused: Bool { window?.firstResponder === input }
  /// C2 path (b): the icon / View ▸ Claude / Control-Option-C show the pane AFTER handing focus to the timeline. One
  /// deferred focus, only if Claude is still the shown pane and this view is still visible in its window.
  override func viewDidUnhide() {
    super.viewDidUnhide()
    guard window != nil, superview != nil else { stopWorkTimers(); return }
    syncWorkTimer()
    // Unhide can also arrive while AppKit removes a hidden ancestor during teardown.
    // Reuse the deferred focus hop so layout never runs inside that hierarchy mutation.
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.superview != nil, self.window != nil, !self.isHiddenOrHasHiddenAncestor else { return }
        self.renderNow()
        guard let w = self.workspace, self.window?.isVisible == true, w.root.openLowerPane == .claude else { return }
        self.focusInput()
      }
    }
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    stopWorkTimers()
    guard window != nil else { return }
    session.refreshForProject(); renderNow()
  }

  // MARK: actions

  @objc func modelChanged() {
    let choices = ClaudeSession.modelChoices, index = modelPopup.indexOfSelectedItem
    if choices.indices.contains(index) { session.model = choices[index].key }
  }
  @objc func newConversation() { session.newConversation(); referenced = []; render() }
  @objc func sendOrStop() { if session.working { session.stop() } else { send() } }
  func send() {
    var text = input.string.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty || (!session.working && session.waitingEntry != nil) else { return }
    if !referenced.isEmpty, let w = workspace {
      let names = referenced.compactMap { id in ReadCommandRouterNames.name(id, project: w.s3Project) }
      text += "\n\n(The person is pointing at: " + names.joined(separator: ", ") + ")"
    }
    referenced = []
    input.string = ""; input.undoManager?.removeAllActions(withTarget: input.textStorage as Any); input.breakUndoCoalescing()
    session.send(text)
    needsLayout = true
  }
  /// s3OpenPanel(referencing:): a chip saying which clips the next request is about (their ids go with the text).
  func reference(_ items: Set<UUID>?) {
    referenced = items ?? []
    render()
  }

  // MARK: rendering

  func render() {
    // Only tool/lifecycle-only updates wait; user messages, replies and every terminal state render now.
    if session.currentWork != nil, renderedEntries == session.entries,
       renderedWaiting == session.waitingEntry, renderedWorkSerial == session.currentWork?.serial {
      guard window != nil, !isHiddenOrHasHiddenAncestor else {
        workRenderTimer?.invalidate(); workRenderTimer = nil; return
      }
      guard workRenderTimer == nil else { return }
      let timer = Timer(timeInterval: 0.25, repeats: false) { [weak self] _ in
        MainActor.assumeIsolated { self?.renderNow() }
      }
      workRenderTimer = timer; RunLoop.main.add(timer, forMode: .common)
      return
    }
    renderNow()
  }
  private func renderNow() {
    workRenderTimer?.invalidate(); workRenderTimer = nil
    let oldOrigin = conversation.contentView.bounds.origin
    let atBottom = document.frame.maxY - conversation.contentView.bounds.maxY <= 20
    let newMessage = renderedEntries != session.entries && session.entries.last.map {
      if case .user = $0 { return true }; if case .assistant = $0 { return true }; return false
    } == true
    let follow = atBottom || newMessage
    modelPopup.isEnabled = !session.working
    newButton.isEnabled = !session.working
    versionLine.stringValue = session.headerLine + (session.versionWarning.map { " · " + $0 } ?? "")
    versionLine.toolTip = versionLine.stringValue
    if let percent = session.contextPercent {
      contextLine.stringValue = "Context \(percent)%"
      contextLine.textColor = NSColor(cgColor: percent < 60 ? Night.textSecondary : Night.gold)!
      if percent > 85 { contextLine.textColor = .systemRed }
    } else { contextLine.stringValue = "" }
    sendButton.title = session.working ? "Stop" : "Send"
    sendButton.attributedTitle = NSAttributedString(string: sendButton.title, attributes: [
      .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold), .foregroundColor: NSColor.white])
    if let w = workspace, !referenced.isEmpty {
      referenceLine.stringValue = "About: " + referenced.compactMap { ReadCommandRouterNames.name($0, project: w.s3Project) }.joined(separator: ", ")
      referenceLine.isHidden = false
    } else { referenceLine.isHidden = true }
    let finished = session.entries.compactMap { entry -> PanelWork? in
      if case .card(let card) = entry, let work = card.work, (work.steps + work.helpers > 0 || work.stopped) { return work }
      return nil
    }
    let allWork = finished + (session.currentWork.map { [$0] } ?? [])
    let serials = Set(allWork.map(\.serial))
    for serial in Array(workViews.keys) where !serials.contains(serial) { workViews.removeValue(forKey: serial)?.removeFromSuperview() }
    for work in allWork {
      if let view = workViews[work.serial] { view.update(work) }
      else {
        let view = ClaudeWorkView(work)
        view.resized = { [weak self] in self?.needsLayout = true; self?.layoutSubtreeIfNeeded() }
        workViews[work.serial] = view
      }
    }
    // Tool-only callbacks reuse both the conversation labels and the work rows.
    if renderedEntries != session.entries || renderedWaiting != session.waitingEntry || renderedWorkSerial != session.currentWork?.serial {
      for v in document.subviews { v.removeFromSuperview() }
      var lastReply: NSView?, insertedCurrent = false
      for (index, entry) in session.entries.enumerated() {
        if let work = session.currentWork, index == work.entryIndex, let block = workViews[work.serial] {
          document.addSubview(block); insertedCurrent = true
        }
        let entryView = view(for: entry, waiting: index == session.waitingEntry)
        if let view = entryView {
          if case .card = entry, let reply = lastReply { document.addSubview(view, positioned: .above, relativeTo: reply) }
          else { document.addSubview(view) }
          if case .assistant = entry { lastReply = view }
        }
        if case .card(let card) = entry {
          if let work = card.work, let block = workViews[work.serial] {
            if let anchor = entryView ?? lastReply { document.addSubview(block, positioned: .above, relativeTo: anchor) }
            else { document.addSubview(block) }
          }
          lastReply = nil
        }
      }
      if !insertedCurrent, let work = session.currentWork, let block = workViews[work.serial] { document.addSubview(block) }
      renderedEntries = session.entries; renderedWaiting = session.waitingEntry; renderedWorkSerial = session.currentWork?.serial
    }
    syncWorkTimer()
    needsLayout = true
    layoutSubtreeIfNeeded()
    if follow, let last = document.subviews.last {
      document.scroll(NSPoint(x: 0, y: max(0, last.frame.maxY - conversation.contentSize.height)))
    } else { document.scroll(oldOrigin) }
    let p = Self.plan(size: bounds.size, inputLines: inputLines, lineHeight: lineHeight,
      inset: input.textContainerInset.height, referenceShown: !referenceLine.isHidden,
      controlsInPanel: modelPopup.superview === self || newButton.superview === self)
    toolTip = p.versionHidden ? versionLine.stringValue + (contextLine.stringValue.isEmpty ? "" : "\n" + contextLine.stringValue) : nil
  }
  private func syncWorkTimer() {
    guard session.currentWork != nil, window != nil, !isHiddenOrHasHiddenAncestor else {
      workTimer?.invalidate(); workTimer = nil; return
    }
    guard workTimer == nil else { return }
    let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
      guard let self else { timer.invalidate(); return }
      MainActor.assumeIsolated {
        guard let work = self.session.currentWork, self.window != nil, !self.isHiddenOrHasHiddenAncestor else {
          self.workTimer?.invalidate(); self.workTimer = nil; return
        }
        self.workViews[work.serial]?.updateClocks()
      }
    }
    workTimer = timer; RunLoop.main.add(timer, forMode: .common)
  }
  @objc private func stopWorkTimers() {
    workTimer?.invalidate(); workTimer = nil; workRenderTimer?.invalidate(); workRenderTimer = nil
  }
  override func viewDidHide() { super.viewDidHide(); stopWorkTimers() }
  private func label(_ text: String, size: CGFloat = 12.5, weight: NSFont.Weight = .regular, color: NSColor = NSColor(cgColor: Night.text)!) -> NSTextField {
    let field = NSTextField(wrappingLabelWithString: text)
    field.font = .systemFont(ofSize: size, weight: weight); field.textColor = color
    // Not selectable (C1, found in the real-window drive 10/7): a click on Claude's words must not take the keyboard
    // from the input (a selectable label becomes first responder and the next keys go nowhere).
    field.isSelectable = false; field.lineBreakMode = .byWordWrapping
    return field
  }
  private func view(for entry: PanelEntry, waiting: Bool) -> NSView? {
    switch entry {
    case .user(let text):
      let suffix = waiting ? (session.working ? "\n\nsends when Claude finishes" : "\n\nWaiting — press Send to continue") : ""
      let bubble = FlippedView(), field = messageLabel(label(text + suffix)), edge = NSView()
      bubble.identifier = NSUserInterfaceItemIdentifier("claude-user-bubble")
      bubble.wantsLayer = true; bubble.layer?.backgroundColor = Night.raised
      edge.wantsLayer = true; edge.layer?.backgroundColor = Night.blue
      bubble.addSubview(field); bubble.addSubview(edge); bubble.menu = field.menu
      return bubble
    case .assistant(let text): return messageLabel(label(text))
    case .notice(let text):
      if text.hasPrefix("Old thinking cleared") { return label(text, size: 11, color: NSColor(cgColor: Night.textSecondary)!) }
      return messageLabel(label(text, size: 11, color: .systemOrange))
    case .proposal(let proposal):
      let text = NSMutableAttributedString(string: "")
      for token in proposal.tokens {
        var attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor(cgColor: Night.text)!]
        if token.deleted { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue; attributes[.foregroundColor] = NSColor(cgColor: Night.textSecondary)! }
        text.append(NSAttributedString(string: token.text + " ", attributes: attributes))
      }
      text.append(NSAttributedString(string: "\n\n" + proposal.footer, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)]))
      let field = label(""); field.attributedStringValue = text
      field.setAccessibilityIdentifier("master-proposal")
      return field
    case .card(let card):
      guard let summary = card.replySummary else { return nil }
      let field = label(summary, size: 11, color: NSColor(cgColor: Night.textSecondary)!)
      field.toolTip = "Time and tokens Claude wrote for this reply."
      return field
    }
  }
  private func messageLabel(_ field: NSTextField) -> NSTextField {
    let menu = NSMenu()
    menu.delegate = self
    let copy = menu.addItem(withTitle: "Copy", action: #selector(copyMessage(_:)), keyEquivalent: "")
    copy.target = self; copy.representedObject = field.stringValue
    let conversation = menu.addItem(withTitle: "Copy Conversation", action: #selector(copyConversation(_:)), keyEquivalent: "")
    conversation.target = self
    field.menu = menu
    return field
  }
  private func copyText(_ text: String) {
    let pasteboard = Self.proofCopyPasteboard ?? .general
    pasteboard.clearContents(); pasteboard.setString(text, forType: .string)
    focusInput()
  }
  @objc private func copyMessage(_ sender: NSMenuItem) {
    guard let text = sender.representedObject as? String else { return }
    copyText(text)
  }
  @objc private func copyConversation(_ sender: NSMenuItem) {
    let messages = session.entries.compactMap { entry -> String? in
      switch entry {
      case .user(let text): return "You: " + text
      case .assistant(let text): return "Claude: " + text
      case .notice(let text): return text.hasPrefix("Old thinking cleared") ? nil : "Claude: " + text
      case .card, .proposal: return nil
      }
    }
    copyText(messages.joined(separator: "\n\n"))
  }
  func menuDidClose(_ menu: NSMenu) { focusInput() }
  // MARK: layout (PN-02 at 300 pt and up; PN-C2b at the smallest pane)

  /// The frames the check reads (PN-C2b): header, conversation, input.
  struct Frames: Equatable { var header: NSRect, conversation: NSRect, input: NSRect, lineHeight: CGFloat }
  private(set) var frames = Frames(header: .zero, conversation: .zero, input: .zero, lineHeight: 0)
  var lineHeight: CGFloat { ceil((input.font ?? .systemFont(ofSize: 13)).boundingRectForFont.height) + 1 }
  private var inputLines: Int {
    guard let manager = input.layoutManager, let container = input.textContainer else { return 1 }
    manager.ensureLayout(for: container)
    let used = manager.usedRect(for: container).height
    return max(1, min(Self.maxInputLines, Int(ceil(used / max(1, lineHeight)))))
  }
  /// Where everything goes for a pane of this size (pure, so PN-C2b can check every width at the smallest height).
  struct Plan: Equatable {
    var header = NSRect.zero, popup = NSRect.zero, newButton = NSRect.zero, version = NSRect.zero
    var conversation = NSRect.zero, reference = NSRect.zero, input = NSRect.zero, send = NSRect.zero
    var versionHidden = false, controlsHidden = false
  }
  static func plan(size: NSSize, inputLines: Int, lineHeight: CGFloat, inset: CGFloat, referenceShown: Bool, controlsInPanel: Bool = true) -> Plan {
    let w = size.width, h = size.height, pad: CGFloat = 14
    let wide = w >= wideHeader
    let one = lineHeight + inset * 2 + 4
    var inputH = min(one + CGFloat(max(1, min(maxInputLines, inputLines)) - 1) * lineHeight, max(one, h * 0.5))
    var headerH: CGFloat = controlsInPanel ? (wide ? 30 : 50) : 24
    let refH: CGFloat = referenceShown ? 16 : 0
    if h - inputH - headerH - refH - 24 < 0 { headerH = min(headerH, controlsInPanel ? 30 : 20) }
    if h - inputH - headerH - refH - 24 < 0 { inputH = max(one, h - headerH - refH - 24) }
    if h - inputH - headerH - refH - 24 < 0 { headerH = max(0, h - inputH - refH - 24) }
    var p = Plan()
    p.header = NSRect(x: 0, y: 0, width: w, height: headerH)
    p.popup = NSRect(x: pad, y: 4, width: 86, height: 22)
    p.newButton = NSRect(x: max(p.popup.maxX + 4, w - pad - 26), y: 3, width: 26, height: 24)
    if !controlsInPanel {
      p.version = NSRect(x: pad, y: 4, width: max(0, w - 2 * pad), height: 16)
      p.versionHidden = headerH < 20
    } else if wide {
      p.version = NSRect(x: p.popup.maxX + 8, y: 7, width: max(0, p.newButton.minX - p.popup.maxX - 16), height: 16)
      p.versionHidden = headerH < 23
    } else {
      p.version = NSRect(x: pad, y: 31, width: max(0, w - 2 * pad), height: 16)
      p.versionHidden = headerH < 47
    }
    p.controlsHidden = headerH < 28
    let sendW: CGFloat = 60
    p.input = NSRect(x: pad, y: h - inputH - 12, width: max(10, w - 2 * pad - 8 - sendW), height: inputH)
    p.send = NSRect(x: p.input.maxX + 8, y: p.input.maxY - 30, width: sendW, height: 30)
    p.reference = NSRect(x: pad, y: p.input.minY - refH - 4, width: max(0, w - 2 * pad), height: refH)
    p.conversation = NSRect(x: 0, y: headerH, width: w, height: max(0, p.input.minY - refH - 12 - headerH))
    return p
  }
  override func layout() {
    super.layout()
    let p = Self.plan(size: bounds.size, inputLines: inputLines, lineHeight: lineHeight,
      inset: input.textContainerInset.height, referenceShown: !referenceLine.isHidden,
      controlsInPanel: modelPopup.superview === self || newButton.superview === self)
    if modelPopup.superview === self { modelPopup.frame = p.popup; modelPopup.isHidden = p.controlsHidden }
    if newButton.superview === self { newButton.frame = p.newButton; newButton.isHidden = p.controlsHidden }
    versionLine.frame = p.version
    contextLine.isHidden = p.versionHidden || session.contextPercent == nil
    if !contextLine.isHidden {
      let width = ceil(contextLine.intrinsicContentSize.width)
      contextLine.frame = NSRect(x: max(p.version.minX, p.version.maxX - width), y: p.version.minY, width: width, height: p.version.height)
      versionLine.frame.size.width = max(0, contextLine.frame.minX - p.version.minX - 8)
    }
    versionLine.isHidden = p.versionHidden
    inputScroll.frame = p.input; sendButton.frame = p.send; referenceLine.frame = p.reference
    inputRule.frame = NSRect(x: 0, y: p.conversation.maxY, width: bounds.width, height: 1)
    conversation.frame = p.conversation; conversation.isHidden = p.conversation.height < 1
    conversation.tile()
    input.minSize = NSSize(width: 0, height: max(0, p.input.height - 4)); input.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
    input.frame.size.width = inputScroll.contentSize.width
    layoutConversation(width: p.conversation.width)
    frames = Frames(header: p.header, conversation: p.conversation, input: p.input, lineHeight: lineHeight)
  }
  private func layoutConversation(width: CGFloat) {
    let pad: CGFloat = 14, inner = max(1, min(width, conversation.contentSize.width) - 2 * pad)
    var y: CGFloat = 14
    for v in document.subviews {
      if let block = v as? ClaudeWorkView {
        let h = block.fit(width: inner)
        block.frame = NSRect(x: pad, y: y, width: inner, height: h)
      } else if let field = v as? NSTextField {
        let w = min(320, inner)
        field.preferredMaxLayoutWidth = w
        let size = field.sizeThatFits(NSSize(width: w, height: .greatestFiniteMagnitude))
        field.frame = NSRect(x: pad, y: y, width: w, height: ceil(size.height))
      } else if v.identifier?.rawValue == "claude-user-bubble", let field = v.subviews.compactMap({ $0 as? NSTextField }).first {
        let w = min(280, inner), textW = max(1, w - 22)
        field.preferredMaxLayoutWidth = textW
        let h = ceil(field.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height)
        field.frame = NSRect(x: 11, y: 8, width: textW, height: h)
        v.frame = NSRect(x: pad + inner - w, y: y, width: w, height: h + 16)
        v.subviews.first(where: { $0 !== field })?.frame = NSRect(x: 0, y: 0, width: 2, height: h + 16)
      }
      y = v.frame.maxY + 12
    }
    document.frame = NSRect(x: 0, y: 0, width: width, height: max(y, conversation.contentSize.height))
  }

}

/// Clip names for the reference chip (the catalogue's naming: the asset's file name, else the item's name).
@MainActor enum ReadCommandRouterNames {
  static func name(_ id: UUID, project: Project) -> String? {
    let sequence = (try? TimelineAccess.sequence(project, path: project.timelineHistory)) ?? project.root
    guard let p = (try? ReadCommandRouter.placed(sequence))?.first(where: { $0.item.id == id }) else { return nil }
    if case .asset(let clip) = p.item.content, let a = project.assets.first(where: { $0.id == clip.assetID }) {
      return URL(fileURLWithPath: a.path).deletingPathExtension().lastPathComponent + " (\(id.uuidString))"
    }
    return p.item.name + " (\(id.uuidString))"
  }
}
