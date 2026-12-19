import AppKit
import EditBetterCore
import UniformTypeIdentifiers

@MainActor final class ExportSheet: NSObject, NSTextFieldDelegate {
  weak var workspace: Workspace?
  private let resources:RenderResources
  private let flatExport=NSButton(checkboxWithTitle:"Export anyway (flat)",target:nil,action:nil)
  private let snapshot: Project
  private let sheet: SharePanel
  private let progressAccessory = NSTitlebarAccessoryViewController(), progressRing = ExportProgressRing()
  private let progressPopover = NSPopover()
  private let format = NSPopUpButton(), codec = NSPopUpButton(), size = NSPopUpButton(), quality = NSPopUpButton()
  private let width = NSTextField(string: ""), height = NSTextField(string: "")
  private let voice = NSButton(checkboxWithTitle: "Voice stem · mono WAV", target: nil, action: nil)
  private let sfx = NSButton(checkboxWithTitle: "SFX + music stem · stereo WAV", target: nil, action: nil)
  // WO-08 H10 (S0-B): shown only when the project has a caption track. "Captions file" stays unavailable until
  // lane 2 fills `CaptionExport` (S0-C hook: never an accidental .srt write).
  private let burnInCaptions = NSButton(checkboxWithTitle: "Burn in captions", target: nil, action: nil)
  private let captionsFile = NSButton(checkboxWithTitle: "Captions file (.srt)", target: nil, action: nil)
  private let paddingLabel = NSTextField(labelWithString: "")
  private let audioLabel = NSTextField(labelWithString: "")
  // FL-SHARE: estimated file size (EditBetterCore/ShareSizeEstimate.swift, measured rates; ledger SHARE-EST).
  private let estimateLabel = NSTextField(labelWithString: ""), estimateNote = NSTextField(labelWithString: "")
  private lazy var exportSamples: Int64? = try? ExportTiming(timeline: RenderPlan.make(snapshot).duration, rate: snapshot.settings.frameRate).samples
  private let status = NSTextField(wrappingLabelWithString: ""), percent = NSTextField(labelWithString: "0%")
  private var cancelButton: NSButton!
  private var job: Task<Void, Never>?, quitCompletion: (() -> Void)?
  var isRunning: Bool { job != nil }
  init(_ workspace: Workspace) {
    self.workspace = workspace; snapshot = workspace.project
    resources = RenderResources.capture(workspace.project,package:workspace.package)
    sheet = SharePanel(contentRect: CGRect(x: 0,y: 0,width: 560,height: resources.issues.isEmpty ? 440 : 560),
      styleMask: [.titled],backing: .buffered,defer: false)
    super.init();sheet.dismiss = { [weak self] in self?.closeSheet() };build()
  }
  private func label(_ text: String, y: CGFloat) {
    let value = NSTextField(labelWithString: text); value.textColor=NSColor(cgColor:Night.text)!; value.frame = CGRect(x: 24,y: y,width: 120,height: 22)
    sheet.contentView!.addSubview(value)
  }
  private func build() {
    sheet.title = "Share — \(snapshot.name)"; sheet.appearance = NSAppearance(named: .darkAqua)
    sheet.backgroundColor=NSColor(cgColor:Night.panel)!
    sheet.contentView?.wantsLayer=true;sheet.contentView?.layer?.backgroundColor=Night.panel
    sheet.isReleasedWhenClosed = false
    let fields: [(String,NSPopUpButton,CGFloat)] = [("Format",format,365),("Codec",codec,323),("Size",size,281),("Quality",quality,193)]
    format.addItems(withTitles: ["MOV","MP4"]); format.selectItem(at: 1); codec.addItems(withTitles: ["H.264","HEVC · 10-bit","ProRes 422 LT"]); codec.selectItem(at: 1)
    size.addItems(withTitles: ["Project · \(snapshot.settings.width) × \(snapshot.settings.height)","1080p · 1920 × 1080","4K · 3840 × 2160","Custom"])
    quality.addItems(withTitles: ["High","Medium"])
    for (title,control,y) in fields {
      label(title,y: y); control.frame = CGRect(x: 150,y: y-3,width: 380,height: 28)
      control.target = self; control.action = #selector(changed); sheet.contentView!.addSubview(control)
    }
    width.frame = CGRect(x: 150,y: 243,width: 110,height: 26); height.frame = CGRect(x: 290,y: 243,width: 110,height: 26)
    width.stringValue = String(snapshot.settings.width); height.stringValue = String(snapshot.settings.height)
    label("Dimensions",y: 245); sheet.contentView!.addSubview(width); sheet.contentView!.addSubview(height)
    for field in [width,height] { field.textColor=NSColor(cgColor:Night.text)!;field.backgroundColor=NSColor(cgColor:Night.ground)! }
    width.delegate = self; height.delegate = self
    paddingLabel.frame = CGRect(x:150,y:222,width:380,height:18); paddingLabel.font = .systemFont(ofSize:10)
    sheet.contentView!.addSubview(paddingLabel)
    label("Frame rate",y: 160)
    let rate = NSTextField(labelWithString: ProjectFormat.rateLabel(snapshot.settings.frameRate)+" fps · project")
    rate.textColor=NSColor(cgColor:Night.text)!
    rate.frame = CGRect(x: 150,y: 160,width: 380,height: 22); sheet.contentView!.addSubview(rate)
    audioLabel.frame = CGRect(x: 150,y: 343,width: 380,height: 18); audioLabel.font = .systemFont(ofSize: 11)
    sheet.contentView!.addSubview(audioLabel)
    voice.frame = CGRect(x: 24,y: 126,width: 510,height: 24); sfx.frame = CGRect(x: 24,y: 96,width: 510,height: 24)
    voice.state = .off; sfx.state = .off; sheet.contentView!.addSubview(voice); sheet.contentView!.addSubview(sfx)
    for box in [voice, sfx] { box.target = self; box.action = #selector(changed) }
    // Rows 396-432 sit above Format (top 390) and below the custom-LUT warning (from 434) in both sheet heights.
    label("File size",y: 410)
    estimateLabel.frame = CGRect(x: 150,y: 412,width: 390,height: 20); estimateLabel.font = .systemFont(ofSize: 13, weight: .medium)
    estimateNote.frame = CGRect(x: 150,y: 396,width: 390,height: 15); estimateNote.font = .systemFont(ofSize: 10)
    estimateNote.textColor = NSColor(cgColor:Night.textSecondary)!
    let why = "A ceiling from measured Edit Better exports: the real size depends on the picture. Busy camera footage lands near it; calm shots come in lower, screen recordings far lower (measured as little as a tenth at 4K in H.264/HEVC). Stem sizes are exact."
    estimateLabel.toolTip = why; estimateNote.toolTip = why
    sheet.contentView!.addSubview(estimateLabel); sheet.contentView!.addSubview(estimateNote)
    let note = NSTextField(wrappingLabelWithString: "Original media · 48 kHz / 24-bit stems. " + ExportOptions.timingHelp)
    note.font = .systemFont(ofSize: 11); note.textColor = NSColor(cgColor:Night.textSecondary)!
    note.frame = CGRect(x: 24,y: 51,width: 510,height: 40); sheet.contentView!.addSubview(note)
    let close = NSButton(title: "Cancel",target: self,action: #selector(closeSheet))
    close.keyEquivalent = "\u{1b}"
    close.frame = CGRect(x: 338,y: 20,width: 90,height: 30)
    let share = NSButton(title: "Export…",target: self,action: #selector(chooseDestination))
    share.frame = CGRect(x: 440,y: 20,width: 90,height: 30); share.keyEquivalent = "\r"
    sheet.contentView!.addSubview(close); sheet.contentView!.addSubview(share)
    burnInCaptions.frame = CGRect(x: 24,y: 24,width: 150,height: 24); captionsFile.frame = CGRect(x: 178,y: 24,width: 150,height: 24)
    burnInCaptions.state = .on; captionsFile.state = CaptionExport.isAvailable ? .on : .off; captionsFile.isEnabled = CaptionExport.isAvailable
    if !CaptionExport.isAvailable { captionsFile.toolTip = "Captions files arrive with the captions update." }
    for box in [burnInCaptions, captionsFile] { box.isHidden = snapshot.captions == nil; sheet.contentView!.addSubview(box) }
    progressAccessory.layoutAttribute = .right
    progressAccessory.view = NSView(frame: CGRect(x: 0, y: 0, width: 36, height: 28))
    progressRing.frame = CGRect(x: 4, y: 2, width: 24, height: 24)
    progressRing.identifier = NSUserInterfaceItemIdentifier("exportProgressRing")
    progressRing.isBordered = false; progressRing.title = ""
    progressRing.setAccessibilityLabel("Export progress")
    progressRing.target = self; progressRing.action = #selector(showProgress)
    progressAccessory.view.addSubview(progressRing)
    let detail = NSViewController()
    detail.view = NSView(frame: CGRect(x: 0, y: 0, width: 320, height: 130))
    detail.view.wantsLayer=true;detail.view.layer?.backgroundColor=Night.panel
    for field in [paddingLabel,audioLabel,estimateLabel,status,percent] { field.textColor=NSColor(cgColor:Night.text)! }
    status.frame = CGRect(x: 18, y: 65, width: 240, height: 45)
    percent.frame = CGRect(x: 260, y: 86, width: 46, height: 20)
    percent.alignment = .right
    cancelButton = NSButton(title: "Cancel Export",target: self,action: #selector(cancelExport))
    cancelButton.frame = CGRect(x: 170,y: 18,width: 132,height: 30)
    for v in [status,percent,cancelButton!] as [NSView] { detail.view.addSubview(v) }
    progressPopover.contentViewController = detail; progressPopover.behavior = .transient
    if !resources.issues.isEmpty {
      let missing=NSTextField(wrappingLabelWithString:"Custom LUT unavailable: " + resources.issues.map { "\($0.name): \($0.reason)" }.joined(separator:"; "))
      missing.font = .systemFont(ofSize:10);missing.textColor = .systemRed
      let scroll=NSScrollView(frame:CGRect(x:24,y:465,width:510,height:90))
      scroll.hasVerticalScroller=true
      missing.frame=CGRect(x:0,y:0,width:490,height:max(90,missing.cell?.cellSize(forBounds:NSRect(x:0,y:0,width:490,height:CGFloat.greatestFiniteMagnitude)).height ?? 90))
      scroll.documentView=missing
      flatExport.frame=CGRect(x:24,y:434,width:510,height:25)
      sheet.contentView!.addSubview(scroll);sheet.contentView!.addSubview(flatExport)
    }
    changed()
  }
  @objc private func changed() {
    if format.indexOfSelectedItem == 1 && codec.indexOfSelectedItem == 2 { codec.selectItem(at: 1) }
    codec.item(at: 2)?.isEnabled = format.indexOfSelectedItem == 0
    codec.autoenablesItems = false
    audioLabel.stringValue = format.indexOfSelectedItem == 0 ? "PCM · 24-bit · 48 kHz" : "AAC · 256 kbps · 48 kHz (MP4)"
    width.isEnabled = size.indexOfSelectedItem == 3; height.isEnabled = width.isEnabled
    if size.indexOfSelectedItem == 0 { width.integerValue = snapshot.settings.width; height.integerValue = snapshot.settings.height }
    if size.indexOfSelectedItem == 1 { width.integerValue = 1920; height.integerValue = 1080 }
    if size.indexOfSelectedItem == 2 { width.integerValue = 3840; height.integerValue = 2160 }
    updatePadding()
  }
  func controlTextDidChange(_ notification:Notification) { updatePadding() }
  private func updatePadding() {
    if width.integerValue>0,height.integerValue>0 {
      var h264=ExportOptions(width:width.integerValue,height:height.integerValue)
      h264.codec = .h264; h264.container = format.indexOfSelectedItem==0 ? .mov:.mp4
      let native=ExportCodecCapability.h264(width:h264.width,height:h264.height)
      let supported=native.supported && ((try? AVWriterGuard.availability(options:h264,rate:snapshot.settings.frameRate).video) ?? false)
      codec.item(at:0)?.isEnabled=supported;codec.item(at:0)?.toolTip=supported ? nil:native.reason
      if !supported && codec.indexOfSelectedItem==0 {codec.selectItem(at:1)}
    }
    let refusal=codec.item(at:0)?.isEnabled==false ? "H.264 unavailable at this size; choose HEVC. ":""
    paddingLabel.stringValue = refusal + (width.integerValue > 0 && height.integerValue > 0
      ? ExportOptions(width:width.integerValue,height:height.integerValue).paddingDescription : "")
    updateEstimate()
  }
  /// FL-SHARE: re-reads every control that changes size (format, codec, size/dimensions, quality, stems).
  private func updateEstimate() {
    guard let samples = exportSamples, samples > 0,
      let value = try? ExportOptions.share(project:snapshot,size:ExportSizeChoice(rawValue:size.indexOfSelectedItem) ?? .project,
        customWidth:width.integerValue,customHeight:height.integerValue,container:format.indexOfSelectedItem == 0 ? .mov : .mp4,
        codec:[ExportCodec.h264,.hevc,.proResLT][max(0,codec.indexOfSelectedItem)],
        quality:quality.indexOfSelectedItem == 0 ? .high : .medium,voice:voice.state == .on,sfx:sfx.state == .on)
    else { estimateLabel.stringValue = "—"; estimateNote.stringValue = ""; return }
    let estimate = ShareSizeEstimate(options:value,samples:samples,rate:snapshot.settings.frameRate)
    estimateLabel.stringValue = estimate.label; estimateNote.stringValue = ShareSizeEstimate.note
  }
  private func options() throws -> ExportOptions {
    let value = try ExportOptions.share(project:snapshot,size:ExportSizeChoice(rawValue:size.indexOfSelectedItem)!,
      customWidth:width.integerValue,customHeight:height.integerValue,
      container:format.indexOfSelectedItem == 0 ? .mov : .mp4,
      codec:[ExportCodec.h264,.hevc,.proResLT][codec.indexOfSelectedItem],
      quality:quality.indexOfSelectedItem == 0 ? .high : .medium,voice:voice.state == .on,sfx:sfx.state == .on)
    try AVWriterGuard.requireSettings(options:value,rate:snapshot.settings.frameRate)
    var chosen = value
    if snapshot.captions != nil {
      chosen.burnInCaptions = burnInCaptions.state == .on
      chosen.captionsFile = captionsFile.state == .on && CaptionExport.isAvailable
    }
    return chosen
  }
  func show() { guard let workspace else { return }; workspace.window.beginSheet(sheet) }
  /// Repeated Cmd+E opens the current job's details, or focuses its options.
  func bringToFrontIfActive() -> Bool {
    if isRunning { showProgress(); return true }
    if sheet.sheetParent != nil { CaptureWindowPolicy.orderFront(sheet); return true }
    return false
  }
  func dismissForQuit() { if sheet.sheetParent != nil { closeSheet() } }
  @objc private func closeSheet() {
    workspace?.window.endSheet(sheet); sheet.orderOut(nil); workspace?.exportController = nil
  }
  @objc private func chooseDestination() {
    do {
      guard resources.issues.isEmpty || flatExport.state == .on else { throw EditError.invalid("Choose another LUT or tick Export anyway (flat).") }
      let settings = try options()
      let save = NSSavePanel(); save.allowedContentTypes = [settings.container == .mov ? .quickTimeMovie : .mpeg4Movie]
      save.directoryURL=LibraryLocator.shared.exportDirectory()
      save.canCreateDirectories = true; save.nameFieldStringValue = snapshot.name+"."+settings.container.rawValue
      save.beginSheetModal(for: sheet) { [weak self] response in
        guard let self, response == .OK, let url = save.url else { return }
        var settings = settings
        let existing = Exporter.destinationURLs(movie: url,options: settings,project: self.snapshot).filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty {
          let alert = NSAlert(); alert.messageText = "Replace existing export files?"
          alert.informativeText = existing.map(\.lastPathComponent).joined(separator: "\n")
          alert.addButton(withTitle: "Replace"); alert.addButton(withTitle: "Cancel")
          guard alert.runModal() == .alertFirstButtonReturn else { return }
          settings.replaceExisting = true
        }
        // CX-01 (S0-C hook): an older same-named captions file this export won't replace is offered to the Trash.
        let staleSRT = Exporter.captionsURL(movie: url)
        if FileManager.default.fileExists(atPath: staleSRT.path), !Exporter.destinationURLs(movie: url, options: settings, project: self.snapshot).contains(staleSRT) {
          let alert = NSAlert(); alert.messageText = "An older captions file has this export's name"
          alert.informativeText = staleSRT.lastPathComponent + " would no longer match the new export."
          alert.addButton(withTitle: "Move to Trash"); alert.addButton(withTitle: "Keep It")
          if alert.runModal() == .alertFirstButtonReturn { try? FileManager.default.trashItem(at: staleSRT, resultingItemURL: nil) }
        }
        try? LibraryLocator.shared.rememberExport(url.deletingLastPathComponent())
        self.start(url,options: settings)
      }
    } catch { showError(error) }
  }
  private func start(_ url: URL, options: ExportOptions) {
    let snapshot=workspace?.project ?? self.snapshot
    let resources=RenderResources.capture(snapshot,package:workspace?.package)
    guard resources.issues.isEmpty || flatExport.state == .on else { showError(EditError.invalid("Choose another LUT or tick Export anyway (flat)."));return }
    let exportAnywayFlat=flatExport.state == .on
    let destinations=Exporter.destinationURLs(movie:url,options:options,project:snapshot)
    if !options.replaceExisting,destinations.contains(where:{ FileManager.default.fileExists(atPath:$0.path) }) {
      showError(EditError.invalid("Export destinations changed; choose Replace before exporting."));return
    }
    workspace?.window.endSheet(sheet); sheet.orderOut(nil)
    workspace?.window.addTitlebarAccessoryViewController(progressAccessory)
    workspace?.root.titlebarAccessoriesChanged()
    updateProgress(0, phase: "Preparing \(url.lastPathComponent)…")
    job = Task { [weak self] in
      guard let self else { return }
      do {
        let result = try await FaceExportWait(snapshot:snapshot,package:workspace?.package).run(progress:{ [weak self] message in
          Task { @MainActor [weak self] in self?.status.stringValue=message }
        }) { [weak self] snap,res in
          try await Exporter.export(project:snap,to:url,options:options,resources:res,exportAnywayFlat:exportAnywayFlat) { [weak self] value in
          Task { @MainActor [weak self] in
            self?.updateProgress(value.fraction, phase: value.phase)
            self?.cancelButton.isEnabled = value.fraction < 0.99
          }
        }
        }
        updateProgress(1, phase: "Export complete\n\(result.movie.lastPathComponent)")
      } catch is CancellationError { status.stringValue = "Export cancelled" }
        catch {
          status.stringValue = "Export failed"
          try? FileHandle.standardError.write(contentsOf:Data("EXPORT ERROR \(error)\n".utf8))
          let alert = NSAlert(); alert.messageText = "Export failed"; alert.informativeText = String(describing:error)
          if let recovery = error as? ReplacementRecoveryError {
            alert.addButton(withTitle:"Show Recovery Folder"); alert.addButton(withTitle:"Close")
            if let window = workspace?.window { alert.beginSheetModal(for:window) { response in
              if response == .alertFirstButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([recovery.stage]) }
            } }
          } else if let window = workspace?.window { alert.beginSheetModal(for:window) { _ in } }
        }
      job = nil
      progressPopover.close()
      if let window = workspace?.window,
        let index = window.titlebarAccessoryViewControllers.firstIndex(where: { $0 === progressAccessory }) {
        window.removeTitlebarAccessoryViewController(at: index)
      }
      workspace?.root.titlebarAccessoriesChanged()
      workspace?.exportController = nil
      if let quitCompletion { self.quitCompletion = nil; quitCompletion() }
    }
  }
  private func updateProgress(_ fraction: Double, phase: String) {
    progressRing.fraction = min(1, max(0, fraction))
    status.stringValue = phase; percent.stringValue = progressRing.percent
    progressRing.toolTip = "Export: \(phase) · \(progressRing.percent)"
  }
  @objc private func showProgress() {
    guard isRunning else { return }
    if progressPopover.isShown { progressPopover.close() }
    else { progressPopover.show(relativeTo: progressRing.bounds, of: progressRing, preferredEdge: .minY) }
  }
  private func showError(_ error: Error) { let alert = NSAlert(); alert.messageText = "Export unavailable"; alert.informativeText = String(describing: error); alert.runModal() }
  @objc private func cancelExport() {
    if let job { status.stringValue = "Cancelling…"; cancelButton.isEnabled = false; job.cancel() }
  }
  func cancelThen(_ completion: @escaping () -> Void) { quitCompletion = completion; job?.cancel() }
}

@MainActor private final class SharePanel:NSPanel {
  var dismiss:(()->Void)?
  override func cancelOperation(_ sender:Any?) { dismiss?() }
  override func performKeyEquivalent(with event:NSEvent)->Bool {
    if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "." { dismiss?();return true }
    if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "q" { (NSApp.delegate as? AppDelegate)?.requestQuit(nil);return true }
    return super.performKeyEquivalent(with:event)
  }
}

/// A determinate button so the titlebar remains clickable and accessible while the app is inactive.
@MainActor private final class ExportProgressRing: NSButton {
  var fraction: Double = 0 {
    didSet { needsDisplay = true; setAccessibilityValue(percent) }
  }
  var percent: String { "\(Int((fraction * 100).rounded()))%" }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func draw(_ dirtyRect: NSRect) {
    let center = NSPoint(x: bounds.midX, y: bounds.midY), radius: CGFloat = 8
    let track = NSBezierPath(ovalIn: CGRect(x: center.x-radius, y: center.y-radius, width: radius*2, height: radius*2))
    track.lineWidth = 2.5
    NSColor.secondaryLabelColor.withAlphaComponent(0.35).setStroke(); track.stroke()
    if fraction > 0 {
      let arc = NSBezierPath(); arc.lineWidth = 2.5; arc.lineCapStyle = .round
      arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 360*fraction, clockwise: true)
      NSColor.controlAccentColor.setStroke(); arc.stroke()
    }
  }
}
