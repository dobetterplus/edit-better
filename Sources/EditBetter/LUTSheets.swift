import AppKit
import EditBetterCore
import UniformTypeIdentifiers

/// WO-09 L4a (IN-06): Clip ▸ Save as LUT… The sheet shows what the LUT will hold (the export plan's lists and its
/// input / output domains), then makes ONE `saveLUT` service call. The library copy is written by the service; the only
/// file that can already exist is the optional "Also save a copy to…" file, which asks before replacing. Saving never
/// touches the project and adds no undo step.
@MainActor enum LUTSheets {
  @MainActor final class SaveLUTSheet: NSObject {
    typealias Planner = @Sendable (TimelineItem, Project, Int) async throws -> LUTExportPlan
    static let notBuiltText = "Save as LUT isn't built yet."
    static let replaceText = "A file with that name already exists where you're saving the copy. Replace it?"
    let item: TimelineItem
    let host: any FaceColorHost
    weak var catalogue: CustomLUTSection?
    let planner: Planner
    /// SELFTEST HOOK: WO09L4SelfTest answers the copy panel and the Replace prompt; nil = the real panels.
    var chooseCopyForChecks: (() -> URL?)?
    var confirmReplaceForChecks: ((String) -> Bool)?
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 330), styleMask: [.titled], backing: .buffered, defer: true)
    let name = NSTextField(string: "")
    let size = NSPopUpButton()
    let domains = NSTextField(labelWithString: "")
    let included = NSTextField(wrappingLabelWithString: ""), leftOut = NSTextField(wrappingLabelWithString: ""), notActive = NSTextField(wrappingLabelWithString: "")
    let lossNote = NSTextField(wrappingLabelWithString: "")
    let copyButton = NSButton(title: "Also save a copy to…", target: nil, action: nil)
    let copyPath = NSTextField(labelWithString: "")
    let message = NSTextField(wrappingLabelWithString: "")
    let progress = NSProgressIndicator()
    let save = NSButton(title: "Save", target: nil, action: nil)
    let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private(set) var plan: LUTExportPlan?
    private(set) var copyTo: URL?
    private(set) var planTask: Task<Void, Never>?
    private var planWorker: Task<LUTExportPlan, Error>?
    private var planGeneration = 0
    private(set) var saveTask: Task<Void, Never>?
    private(set) var closed = false
    /// The paths the service returned for the last completed save (the library file first, then the copy).
    private(set) var savedPaths: [String] = []
    private weak var parent: NSWindow?

    init(item: TimelineItem, host: any FaceColorHost, catalogue: CustomLUTSection?, planner: @escaping Planner = { try LUTExport.plan(item: $0, project: $1, size: $2) }) {
      self.item = item; self.host = host; self.catalogue = catalogue; self.planner = planner
      super.init()
      panel.title = "Save as LUT";panel.backgroundColor=NSColor(cgColor:Night.panel)!
      name.textColor=NSColor(cgColor:Night.text)!;name.backgroundColor=NSColor(cgColor:Night.ground)!
      name.stringValue = item.name.isEmpty ? LUTExport.defaultName("") : item.name + " Look"
      size.addItems(withTitles: ["33", "65"]); size.target = self; size.action = #selector(sizeChanged)
      copyButton.bezelStyle = .rounded; copyButton.target = self; copyButton.action = #selector(chooseCopy)
      save.bezelStyle = .rounded; save.keyEquivalent = "\r"; save.target = self; save.action = #selector(saveClicked)
      cancel.bezelStyle = .rounded; cancel.keyEquivalent = "\u{1b}"; cancel.target = self; cancel.action = #selector(cancelClicked)
      for label in [domains, included, leftOut, notActive, lossNote, copyPath, message] { label.font = .systemFont(ofSize: 11) }
      lossNote.textColor = NSColor(cgColor:Night.textSecondary)!; message.textColor = .systemRed; copyPath.lineBreakMode = .byTruncatingMiddle
      progress.style = .spinning; progress.isDisplayedWhenStopped = false
      let nameLabel = NSTextField(labelWithString: "Name"), sizeLabel = NSTextField(labelWithString: "Size")
      let content = NSView(frame: panel.contentRect(forFrameRect: panel.frame))
      content.wantsLayer=true;content.layer?.backgroundColor=Night.panel
      for label in [nameLabel,sizeLabel,domains,included,leftOut,notActive,copyPath] { label.textColor=NSColor(cgColor:Night.text)! }
      let rows: [(NSView, NSRect)] = [
        (nameLabel, NSRect(x: 20, y: 290, width: 60, height: 20)), (name, NSRect(x: 84, y: 288, width: 356, height: 22)),
        (sizeLabel, NSRect(x: 20, y: 258, width: 60, height: 20)), (size, NSRect(x: 84, y: 254, width: 80, height: 26)),
        (progress, NSRect(x: 168, y: 258, width: 16, height: 16)),
        (domains, NSRect(x: 192, y: 258, width: 248, height: 20)),
        (included, NSRect(x: 20, y: 214, width: 420, height: 36)), (leftOut, NSRect(x: 20, y: 180, width: 420, height: 32)),
        (notActive, NSRect(x: 20, y: 146, width: 420, height: 32)), (lossNote, NSRect(x: 20, y: 112, width: 420, height: 32)),
        (copyButton, NSRect(x: 16, y: 78, width: 170, height: 30)), (copyPath, NSRect(x: 190, y: 84, width: 250, height: 18)),
        (message, NSRect(x: 20, y: 46, width: 420, height: 30)),
        (cancel, NSRect(x: 260, y: 10, width: 90, height: 30)), (save, NSRect(x: 352, y: 10, width: 90, height: 30))]
      for (view, frame) in rows { view.frame = frame; content.addSubview(view) }
      panel.contentView = content
      reload()
    }
    var sizeValue: Int { size.indexOfSelectedItem == 1 ? 65 : 33 }
    /// Capture on the main actor; the existing planner does its CPU work off it.
    /// A size change or Cancel invalidates the result before any UI update.
    func reload() {
      guard !closed, saveTask == nil else { return }
      planGeneration += 1
      let generation = planGeneration, chosenSize = sizeValue
      planTask?.cancel(); planWorker?.cancel()
      plan = nil; save.isEnabled = false
      for label in [domains, included, leftOut, notActive, lossNote] { label.stringValue = "" }
      message.textColor = NSColor(cgColor:Night.textSecondary)!
      message.stringValue = "Preparing the \(chosenSize)-point LUT…"
      progress.startAnimation(nil)
      let item = item, project = host.faceProject, planner = planner
      let worker = Task.detached(priority: .userInitiated) {
        try Task.checkCancellation()
        return try await planner(item, project, chosenSize)
      }
      planWorker = worker
      planTask = Task { @MainActor [weak self] in
        let result = await worker.result
        guard let self, !Task.isCancelled, !self.closed,
          self.planGeneration == generation, self.sizeValue == chosenSize else { return }
        self.planTask = nil; self.planWorker = nil
        self.progress.stopAnimation(nil)
        self.message.textColor = .systemRed
        switch result {
        case .success(let p):
          self.plan = p
          self.domains.stringValue = "Input: \(p.inputDomain.title)   Output: \(p.outputDomain.title)"
          self.included.stringValue = "Included: " + (p.included.isEmpty ? "none" : p.included.joined(separator: ", "))
          self.leftOut.stringValue = "Left out: " + (p.leftOut.isEmpty ? "none" : p.leftOut.joined(separator: ", "))
          self.notActive.stringValue = "Not active: " + (p.notActive.isEmpty ? "none" : p.notActive.joined(separator: ", "))
          self.lossNote.stringValue = p.lossNote ?? ""
          self.message.stringValue = ""
          self.save.isEnabled = self.saveTask == nil
        case .failure(let error):
          let text = String(describing: error)
          self.message.stringValue = text == "not_built" ? Self.notBuiltText : FaceColorMenu.plainText(text)
        }
      }
    }
    static func present(item: TimelineItem, host: any FaceColorHost, window: NSWindow, catalogue: CustomLUTSection?) {
      let sheet = SaveLUTSheet(item: item, host: host, catalogue: catalogue)
      sheet.parent = window
      objc_setAssociatedObject(sheet.panel, &presentedKey, sheet, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
      window.beginSheet(sheet.panel)
    }
    @objc func sizeChanged() { reload() }
    @objc func chooseCopy() {
      let url: URL?
      if let chooseCopyForChecks { url = chooseCopyForChecks() } else {
        let save = NSSavePanel()
        save.nameFieldStringValue = name.stringValue + ".cube"
        if let cube = UTType(filenameExtension: "cube") { save.allowedContentTypes = [cube] }
        url = save.runModal() == .OK ? save.url : nil
      }
      guard let url else { return }
      copyTo = url; copyPath.stringValue = url.path
    }
    @objc func cancelClicked() { guard saveTask == nil else { return }; close() }
    @objc func saveClicked() {
      guard plan != nil, saveTask == nil else { return }
      save.isEnabled = false; size.isEnabled = false; cancel.isEnabled = false; message.stringValue = ""
      let request = (id: item.id, name: name.stringValue, size: sizeValue, copy: copyTo)
      saveTask = Task { @MainActor in
        defer { saveTask = nil; if !closed { save.isEnabled = plan != nil; size.isEnabled = true; cancel.isEnabled = true } }
        var reply = await host.faceService(.saveLUT(item: request.id, name: request.name, size: request.size, copyTo: request.copy, overwrite: false))
        if Self.errorCode(reply) == "file_exists" {
          guard confirmReplace(Self.replaceText) else { message.stringValue = FaceColorMenu.plainText(Self.errorMessage(reply) ?? "file_exists"); return }
          reply = await host.faceService(.saveLUT(item: request.id, name: request.name, size: request.size, copyTo: request.copy, overwrite: true))
        }
        guard reply.fields["state"] as? String == "done", let result = reply.fields["result"] as? [String: Any] else {
          message.stringValue = Self.errorMessage(reply).map { FaceColorMenu.plainText($0) } ?? "The LUT was not saved."
          return
        }
        let paths = (result["paths"] as? [String]) ?? []
        savedPaths = paths
        host.faceStatus((result["note"] as? String) ?? "Saved the LUT “\(request.name)”")
        if let first = paths.first { catalogue?.refreshAfterSave(URL(fileURLWithPath: first)) }
        close()
      }
    }
    private func confirmReplace(_ text: String) -> Bool {
      if let confirmReplaceForChecks { return confirmReplaceForChecks(text) }
      let alert = NSAlert(); alert.messageText = text
      alert.addButton(withTitle: "Replace"); alert.addButton(withTitle: "Cancel")
      return alert.runModal() == .alertFirstButtonReturn
    }
    static func errorCode(_ reply: ColorServiceReply) -> String? { (reply.fields["error"] as? [String: Any])?["code"] as? String }
    static func errorMessage(_ reply: ColorServiceReply) -> String? { (reply.fields["error"] as? [String: Any])?["message"] as? String }
    private func close() {
      closed = true; planGeneration += 1
      planTask?.cancel(); planTask = nil; planWorker?.cancel(); planWorker = nil
      progress.stopAnimation(nil)
      if let parent, panel.sheetParent === parent { parent.endSheet(panel) }
      objc_setAssociatedObject(panel, &presentedKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
  }
}
private nonisolated(unsafe) var presentedKey: UInt8 = 0
