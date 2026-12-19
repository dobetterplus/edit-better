import AppKit
import EditBetterCore

// WO-08 LI: Add a List… — the hand twin of `motion_graphic_list` (PARITY by construction: both build a
// `ListicleSet.Request` and run `ListicleSet.start` + `placeWhenRendered`, applied as ONE step). The list starts at the
// playhead; one bullet per line; spacing defaults to 1.2 s; side follows the set. Each bullet lands as its own clip.
// Menu item: hook request (Clip › Add a List…, `s3:addList`), see docs/WO08-LI-STATUS.md.
@MainActor enum ListicleSheet {
  static var available: Bool { true }
  /// What the sheet's fields hold (the parity case drives `add` with exactly these).
  struct Fields: Equatable {
    var heading = "", items = "", spacing = "1.2", side = "left"
  }
  /// The request the fields make (start = the playhead). Spacing accepts "1.2" or "1,2".
  static func request(_ f: Fields, at: Time) throws -> ListicleSet.Request {
    let text = f.spacing.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
    guard let spacing = Double(text) else { throw ColorCommandError("bad_request", "Spacing is a number of seconds, like 1.2") }
    let lines = f.items.split(whereSeparator: { $0.isNewline }).map(String.init)
    return try ListicleSet.Request(heading: f.heading, items: lines, at: at, spacing: spacing,
      style: f.side == "left" ? [:] : ["side": .string(f.side)])
  }
  static func show(workspace w: Workspace) {
    guard MotionToolSetup.ready(workspace: w, then: { show(workspace: w) }) else { return }
    let alert = NSAlert()
    alert.messageText = "Add a List"
    alert.informativeText = "Each line becomes one bullet, its own clip: slide a bullet to change when it lands, stretch it to hold longer. The list starts at the playhead."
    let box = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 214))
    box.wantsLayer=true;box.layer?.backgroundColor=Night.panel
    alert.window.backgroundColor=NSColor(cgColor:Night.panel)!
    func label(_ s: String, y: CGFloat) { let l = NSTextField(labelWithString: s); l.textColor=NSColor(cgColor:Night.textSecondary)!; l.frame = NSRect(x: 0, y: y, width: 360, height: 16); box.addSubview(l) }
    label("Heading (leave empty for none)", y: 196)
    let heading = NSTextField(frame: NSRect(x: 0, y: 170, width: 360, height: 22)); box.addSubview(heading)
    heading.textColor=NSColor(cgColor:Night.text)!;heading.backgroundColor=NSColor(cgColor:Night.ground)!
    label("Items, one per line (up to \(ListicleSet.maxItems))", y: 148)
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 52, width: 360, height: 92))
    scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
    let items = NSTextView(frame: scroll.contentView.bounds); items.isRichText = false; items.font = .systemFont(ofSize: 13)
    items.textColor=NSColor(cgColor:Night.text)!;items.backgroundColor=NSColor(cgColor:Night.ground)!
    scroll.backgroundColor=NSColor(cgColor:Night.ground)!
    items.autoresizingMask = [.width]; items.isAutomaticQuoteSubstitutionEnabled = false
    scroll.documentView = items; box.addSubview(scroll)
    label("Seconds between bullets", y: 28)
    let spacing = NSTextField(string: "1.2"); spacing.frame = NSRect(x: 0, y: 2, width: 80, height: 22); box.addSubview(spacing)
    spacing.textColor=NSColor(cgColor:Night.text)!;spacing.backgroundColor=NSColor(cgColor:Night.ground)!
    let side = NSPopUpButton(frame: NSRect(x: 200, y: 0, width: 160, height: 26), pullsDown: false)
    side.addItems(withTitles: ["Left third", "Right third"]); box.addSubview(side)
    alert.accessoryView = box
    alert.addButton(withTitle: "Add"); alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = heading
    alert.beginSheetModal(for: w.window) { response in
      guard response == .alertFirstButtonReturn else { return }
      add(Fields(heading: heading.stringValue, items: items.string, spacing: spacing.stringValue, side: side.indexOfSelectedItem == 1 ? "right" : "left"),
        workspace: w)
    }
  }
  /// The Add button: render every bullet in the background, then place the whole set as ONE step through the hand
  /// edit door, only if the same document is still open (fix 6). `done` reports the outcome (the parity case waits on it).
  static func add(_ f: Fields, workspace w: Workspace, done: ((Error?) -> Void)? = nil) {
    do {
      let generation = MotionGraphicActions.documentGeneration(w)
      let r = try request(f, at: w.playhead)
      let started = try ListicleSet.start(r, host: w)
      w.s3Status("Rendering the list (\(r.items.count) bullet\(r.items.count == 1 ? "" : "s"))…")
      Task { @MainActor in
        do {
          let (op, _) = try await ListicleSet.placeWhenRendered(started, host: w, generation: generation, session: nil)
          try w.s3Apply(op, source: .external)
          w.s3Status("Added the list.")
          done?(nil)
        } catch { w.s3Status("The list wasn't added: " + MotionGraphicSection.plain(error)); done?(error) }
      }
    } catch { w.s3Status(MotionGraphicSection.plain(error)); done?(error) }
  }
}

/// B9 (Chris 10/18: "Add a List did nothing twice, then said HyperFrames isn't installed"): the motion-graphics tool is checked
/// BEFORE the sheet opens. Missing from this library: say so at once, with one-click Set Up that copies the pinned install from
/// another Edit Better library on this Mac (P7: never npx, never a download). Anything else missing (Node, ffmpeg): its plain words.
@MainActor enum MotionToolSetup {
  private static var copying = false
  /// true = the tool is there (or there is no library yet: the sheet's own path says so); false = a message is showing.
  static func ready(workspace w: Workspace, then retry: @escaping @MainActor () -> Void) -> Bool {
    guard let library = w.s3Library else { return true }
    let problem: Error
    do { try HyperFramesRunner.requireInstalled(library: library); return true } catch { problem = error }
    if copying { w.s3Status("Setting up the motion-graphics tool; one moment."); return false }
    let alert = NSAlert()
    var source: URL?
    if case EditError.invalid(let m) = problem, m.hasPrefix("hyperframes_not_installed") {
      alert.messageText = "The motion-graphics tool (HyperFrames \(HyperFramesRunner.pinnedVersion)) isn't installed in this library."
      source = HyperFramesRunner.installSource(excluding: library)
      if let source {
        alert.informativeText = "Set Up copies it from your library \u{201C}\(source.lastPathComponent)\u{201D} on this Mac. Nothing is downloaded."
        alert.addButton(withTitle: "Set Up"); alert.addButton(withTitle: "Cancel")
      } else {
        alert.informativeText = "No other Edit Better library on this Mac has it to copy from."
        alert.addButton(withTitle: "OK")
      }
    } else {
      alert.messageText = "The motion-graphics tool can't run."
      alert.informativeText = MotionGraphicSection.plain(problem)
      alert.addButton(withTitle: "OK")
    }
    alert.beginSheetModal(for: w.window) { response in
      guard let source, response == .alertFirstButtonReturn else { return }
      setUp(from: source, into: library, workspace: w, then: retry)
    }
    return false
  }
  /// Copies off the main thread (≈ 330 MB), then runs `retry` (the menu item again) so the sheet opens by itself.
  private static func setUp(from source: URL, into library: URL, workspace w: Workspace, then retry: @escaping @MainActor () -> Void) {
    copying = true
    w.s3Status("Setting up the motion-graphics tool: copying it from \u{201C}\(source.lastPathComponent)\u{201D}…")
    Task { @MainActor in
      let result = await Task.detached(priority: .userInitiated) { Result { try HyperFramesRunner.copyInstall(from: source, to: library) } }.value
      copying = false
      switch result {
      case .success: w.s3Status("Motion-graphics tool set up."); retry()
      case .failure(let error): w.s3Status("The motion-graphics tool wasn't set up: " + MotionGraphicSection.plain(error))
      }
    }
  }
}
