import AppKit
import EditBetterCore

// WO-08 lane 2-B (L2-B): Edit Better › Captions Vocabulary… (TR-04: the words WhisperX is told to expect, passed as
// its prompt; P6: the replace table applied to every new transcript, e.g. "Do Better → DoBetter"). App-wide
// preferences; a change applies to the NEXT transcription (existing transcripts keep what they heard).
@MainActor enum CaptionVocabularySheet {
  static var available: Bool { true }

  /// One term per line (commas also split). Blank lines dropped.
  static func parseVocabulary(_ text: String) -> [String] {
    text.split(whereSeparator: { $0 == "\n" || $0 == "," }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }
  /// One row per line: `from → to` (also `->` or `=>`). Lines without an arrow are ignored.
  static func parseReplacements(_ text: String) -> [CaptionReplacement] {
    text.split(separator: "\n").compactMap { line in
      for arrow in ["→", "->", "=>"] {
        let parts = line.components(separatedBy: arrow)
        if parts.count == 2 {
          let from = parts[0].trimmingCharacters(in: .whitespaces), to = parts[1].trimmingCharacters(in: .whitespaces)
          return from.isEmpty || to.isEmpty ? nil : CaptionReplacement(from: from, to: to)
        }
      }
      return nil
    }
  }
  static func text(_ rows: [CaptionReplacement]) -> String { rows.map { "\($0.from) → \($0.to)" }.joined(separator: "\n") }

  static func show(workspace: Workspace) {
    let parent: NSWindow = workspace.window
    guard parent.attachedSheet == nil else { return }
    let settings = TranscriptionSettings.current(library: workspace.s3Library)
    let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 490), styleMask: [.titled], backing: .buffered, defer: false)
    sheet.title = "Captions Vocabulary"
    sheet.backgroundColor=NSColor(cgColor:Night.panel)!
    let content = sheet.contentView!
    content.wantsLayer=true;content.layer?.backgroundColor=Night.panel
    func label(_ s: String, _ y: CGFloat, height: CGFloat = 32) {
      let l = NSTextField(wrappingLabelWithString: s); l.textColor=NSColor(cgColor:Night.textSecondary)!; l.font = .systemFont(ofSize: 11); l.frame = NSRect(x: 20, y: y, width: 420, height: height); content.addSubview(l)
    }
    func box(_ y: CGFloat, _ height: CGFloat, _ text: String) -> NSTextView {
      let scroll = NSScrollView(frame: NSRect(x: 20, y: y, width: 420, height: height)); scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
      let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: height)); view.isRichText = false; view.font = .systemFont(ofSize: 12)
      view.isAutomaticQuoteSubstitutionEnabled = false; view.isAutomaticDashSubstitutionEnabled = false; view.isAutomaticTextReplacementEnabled = false
      view.textColor=NSColor(cgColor:Night.text)!;view.backgroundColor=NSColor(cgColor:Night.ground)!
      scroll.backgroundColor=NSColor(cgColor:Night.ground)!
      view.string = text; scroll.documentView = view; content.addSubview(scroll); return view
    }
    label("Transcriber (applies to new transcripts)", 455, height: 18)
    let model = NSPopUpButton(frame: NSRect(x: 20, y: 425, width: 420, height: 26), pullsDown: false)
    model.setAccessibilityIdentifier("captions-transcriber")
    model.addItems(withTitles: TranscriptionSettings.models)
    model.selectItem(withTitle: settings.model)
    content.addSubview(model)
    label("Words to expect, one per line. The transcriber is told to listen for these (names, products, your own words).", 392)
    let vocabulary = box(250, 140, settings.vocabulary.joined(separator: "\n"))
    label("Always replace in new transcripts, one per line as  from → to  (exact spelling and capitals).", 210)
    let replace = box(70, 140, text(settings.replacements))
    let cancel = NSButton(title: "Cancel", target: nil, action: nil), save = NSButton(title: "Save", target: nil, action: nil), defaults = NSButton(title: "Defaults", target: nil, action: nil)
    for (b, x) in [(defaults, 20), (cancel, 260), (save, 350)] as [(NSButton, CGFloat)] { b.bezelStyle = .rounded; b.frame = NSRect(x: x, y: 20, width: 90, height: 30); content.addSubview(b) }
    save.keyEquivalent = "\r"; cancel.keyEquivalent = "\u{1b}"
    let actions = CaptionVocabularyActions(
      save: {
        let words = parseVocabulary(vocabulary.string)
        UserDefaults.standard.set(words, forKey: TranscriptionSettings.vocabularyKey)
        UserDefaults.standard.set(parseReplacements(replace.string).map { [$0.from, $0.to] }, forKey: TranscriptionSettings.replaceKey)
        UserDefaults.standard.set(model.titleOfSelectedItem ?? TranscriptionSettings.defaultModel, forKey: TranscriptionSettings.modelKey)
        parent.endSheet(sheet)
        workspace.s3Status("Captions vocabulary saved; it applies to the next transcription.")
      },
      cancel: { parent.endSheet(sheet) },
      defaults: {
        vocabulary.string = TranscriptionSettings.defaultVocabulary.joined(separator: "\n")
        replace.string = text(CaptionReplacement.seeded(from: TranscriptionSettings.defaultVocabulary))
        model.selectItem(withTitle: TranscriptionSettings.defaultModel)
      })
    save.target = actions; save.action = #selector(CaptionVocabularyActions.doSave)
    cancel.target = actions; cancel.action = #selector(CaptionVocabularyActions.doCancel)
    defaults.target = actions; defaults.action = #selector(CaptionVocabularyActions.doDefaults)
    objc_setAssociatedObject(sheet, &CaptionVocabularyActions.key, actions, .OBJC_ASSOCIATION_RETAIN)
    parent.beginSheet(sheet)
  }
}

@MainActor final class CaptionVocabularyActions: NSObject {
  nonisolated(unsafe) static var key: UInt8 = 0
  let save: () -> Void, cancel: () -> Void, defaults: () -> Void
  init(save: @escaping () -> Void, cancel: @escaping () -> Void, defaults: @escaping () -> Void) { self.save = save; self.cancel = cancel; self.defaults = defaults }
  @objc func doSave() { save() }
  @objc func doCancel() { cancel() }
  @objc func doDefaults() { defaults() }
}
