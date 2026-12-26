import AppKit
import EditBetterCore

extension Workspace {
  func requestQuit() {
    quitRequested = true
    print("QUIT requested: sheet=\(window.attachedSheet != nil) outsidePending=\(outsideSheetPending) replacementPending=\(replacementRequests.pending)")
    fflush(nil)
    if outsideSheetPending {
      quitAfterOutsideResolution = true
      CaptureWindowPolicy.orderFront(window.attachedSheet, key: true)
      return
    }
    if exportController?.isRunning != true, let sheet = window.attachedSheet {
      // Cancel a non-safety panel; never queue termination invisibly behind it.
      if !cancelNewProjectSheet(sheet) {
        NSApp.endSheet(sheet, returnCode: NSApplication.ModalResponse.cancel.rawValue); sheet.orderOut(nil)
      }
      DispatchQueue.main.async { NSApp.terminate(nil) }
      return
    }
    if let modal = NSApp.modalWindow {
      if let panel = modal as? NSSavePanel { panel.cancel(nil) } else { NSApp.abortModal() }
      DispatchQueue.main.async { NSApp.terminate(nil) }
      return
    }
    NSApp.terminate(nil)
  }
  func resumeQuitIfNeeded(success: Bool) {
    guard quitAfterOutsideResolution else { return }
    quitAfterOutsideResolution = false
    if success { DispatchQueue.main.async { NSApp.terminate(nil) } }
    else { quitRequested = false; print("QUIT cancelled: decision/load/copy did not complete") }
  }
  @discardableResult func ensureSafetyBackup(tag: String, required: Bool = false) -> Bool {
    if backupCurrent(tag: tag) { return true }
    if outsideSheetPending { CaptureWindowPolicy.orderFront(window.attachedSheet, key: true); return false }
    let reason = lastBackupFailure ?? "A safety backup could not be written."
    if required || backendUnattended {
      notice(EditError.invalid("Operation cancelled: \(reason)")); return false
    }
    let alert = NSAlert(); alert.messageText = "Backup failed — continue without it?"
    alert.informativeText = reason
    alert.addButton(withTitle: "Continue Without Backup"); alert.addButton(withTitle: "Cancel")
    return alert.runModal() == .alertFirstButtonReturn
  }
  func prepareDocument(_ incoming: Project, package: URL?, expectedIdentity: ProjectDiskIdentity? = nil) throws {
    guard let package else { stopDocumentSession(); upgradeBackupReady = true; faceDocumentChanged(to: incoming); return }
    let replacing = documentSession.map { !LibraryLocator.sameLocation($0.package, package) } ?? true
    let session = replacing ? ProjectDocumentSession(package: package) : documentSession!
    if replacing {
      // Do not relinquish the old document until the proposed open has passed
      // its disk check. A failed replacement leaves its ownership and edits intact.
      do { try session.acquire() } catch { notice(error) }
    }
    if let expectedIdentity, try ProjectDiskIdentity.read(package) != expectedIdentity {
      if replacing { try? session.close() }
      throw DocumentSafetyError.outsideChange
    }
    var canUpgrade = true
    if incoming.version < Project.currentVersion {
      if session.readOnly { canUpgrade = false }
      else {
        do {
          try session.protectedWrite(sourceOnly: true) {
            _ = try ProjectBackups.write(incoming, source: package, tag: "before-upgrade", exactDiskBytes: true)
          }
        } catch { canUpgrade = false; notice(error) }
      }
    }
    if replacing {
      stopDocumentSession(); documentSession = session
      backupClock = BackupClock(interval: max(1, Double(ProcessInfo.processInfo.environment["EDITBETTER_BACKUP_INTERVAL"] ?? "900") ?? 900))
      latestBackupURL = nil
    }
    upgradeBackupReady = canUpgrade
    updateDocumentWatcher()
    // F7: the accepted document owns its face demand; the old one's services/lease/subscription are released first.
    if !(ProcessInfo.processInfo.environment["EDITBETTER_QUITCRASH_SELFTEST"] == "1" && ProcessInfo.processInfo.environment["EB_TEETHLUT_FAULT"] == "late-register") {
      LUTStore.registerSourcePackage(package)
    }
    faceDocumentChanged(to: incoming)
  }
  func stopDocumentSession() {
    // F7: cancel face services and drop lease/subscription before the window's document goes away.
    faceDocumentChanged(to: nil)
    documentWatcher?.stop(); documentWatcher = nil
    if let session = documentSession { do { try session.close() } catch { print("Project lock release refused: \(error)") } }
    documentSession = nil
  }
  func updateDocumentWatcher() {
    documentWatcher?.stop(); documentWatcher = nil
    guard let session = documentSession else { return }
    if let root = LibraryLocator.shared.location, LibraryLocator.contains(session.package, in: root), !LibraryAvailability.shared.available { return }
    documentWatcher = ProjectFileWatcher(package: session.package) { [weak self, weak session] in
      Task { @MainActor in
        guard let self, let session, self.documentSession === session else { return }
        _ = session.detectOutsideChange()
        self.updateStatus()
      }
    }
  }
  func refreshDocumentLock() {
    guard let session = documentSession, !session.readOnly else { return }
    if let root = LibraryLocator.shared.location, LibraryLocator.contains(session.package, in: root), !LibraryAvailability.shared.available { return }
    do { try session.refresh() } catch DocumentSafetyError.sourceUnavailable { updateStatus() } catch { notice(error); updateStatus() }
  }
  func recordSaved() { backupClock.saved() }
  func writeCurrentDocument(to url: URL, allowOutside: Bool = false) throws {
    guard let session = documentSession, LibraryLocator.sameLocation(session.package, url) else { throw DocumentSafetyError.readOnly }
    try session.protectedWrite(allowOutside: allowOutside, expectedBytes: ProjectStore.encoded(project)) { try ProjectStore.save(project, to: url, bookmarks: pendingClipboardBookmarks) }
    pendingClipboardBookmarks = [:]
    recordSaved()
  }
  func startBackupTimer() {
    guard !backendUnattended else { return }
    let interval = max(1, Double(ProcessInfo.processInfo.environment["EDITBETTER_BACKUP_INTERVAL"] ?? "900") ?? 900)
    backupClock = BackupClock(interval: interval)
    backupTimer = Timer.scheduledTimer(withTimeInterval: min(interval, 30), repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self, !self.replacementRequests.pending, self.backupClock.due(now: Date(), dirty: self.dirty) else { return }
        self.backupCurrent(tag: "timed")
      }
    }
  }
  @discardableResult func backupCurrent(tag: String) -> Bool {
    lastBackupFailure = nil
    if sourceCannotRead() { lastBackupFailure = DocumentSafetyError.sourceUnavailable.description; updateStatus(); return false }
    guard documentSession?.readOnly != true else { lastBackupFailure = "The project is read-only"; return false }
    if !LibraryAvailability.shared.available {
      lastBackupFailure = "The library drive is unavailable"
      if backupGate.failed() { notice(EditError.invalid("Backup skipped: library drive is unavailable")) }
      return false
    }
    guard resolveBeforeWrite() else { return false }
    do {
      if let session = documentSession {
        latestBackupURL = try session.protectedWrite(sourceOnly: true) { try ProjectBackups.write(project, source: package, tag: tag, bookmarks: pendingClipboardBookmarks) }
      } else { latestBackupURL = try ProjectBackups.write(project, source: package, tag: tag, bookmarks: pendingClipboardBookmarks) }
      backupClock.backedUp(now: Date()); backupGate.succeeded()
      do {
        if let reason = try ProjectBackups.prune(project) {
          if retentionGate.failed() { notice(EditError.invalid(reason)) }
        } else { retentionGate.succeeded() }
      } catch { if retentionGate.failed() { notice(error) } }
      return true
    } catch { lastBackupFailure = String(describing: error); if backupGate.failed() { notice(error) }; return false }
  }
  /// Sheets are deferred until a writer or Reload needs a decision. Autosave
  /// never writes through a pending decision, even after another timer tick.
  func sourceCannotRead() -> Bool {
    _ = documentSession?.detectOutsideChange()
    return documentSession?.sourceUnavailable == true
  }
  func resolveBeforeWrite() -> Bool {
    guard let session = documentSession else { return true }
    let changed = session.detectOutsideChange()
    if session.sourceUnavailable { updateStatus(); return false }
    if session.readOnly { updateStatus(); return false }
    guard changed else { return true }
    updateStatus()
    guard !outsideSheetPending else { CaptureWindowPolicy.orderFront(window.attachedSheet, key: true); return false }
    if backendUnattended {
      print("Outside project change: unattended mode chooses Save mine as a copy")
      _ = saveMineAsCopy(automatic: true)
      return false
    }
    outsideSheetPending = true
    if !window.isVisible { CaptureWindowPolicy.orderFront(window, key: true) }
    let alert = outsideChangeAlert()
    alert.beginSheetModal(for: window) { [weak self, weak session] response in
      guard let self else { return }
      self.outsideSheetPending = false
      guard let session, self.documentSession === session else { return }
      switch response {
      case .alertFirstButtonReturn:
        do { _ = try session.resolve(.keepMine, mine: self.project, bookmarks: self.pendingClipboardBookmarks); self.pendingClipboardBookmarks = [:]; self.recordSaved(); self.dirty = false; self.root.refresh(); self.updateStatus(); self.resumeQuitIfNeeded(success: true) } catch { self.notice(error); self.resumeQuitIfNeeded(success: false) }
      case .alertSecondButtonReturn: self.loadTheirs()
      default: self.resumeQuitIfNeeded(success: self.saveMineAsCopy())
      }
    }
    return false
  }
  func outsideChangeAlert() -> NSAlert {
    let alert = NSAlert()
    alert.messageText = "\(project.name) was changed outside Edit Better"
    alert.informativeText = "Claude, another window, or a sync may have changed it. Autosave is suspended. Load theirs discards unsaved changes and clears Undo history."
    alert.addButton(withTitle: "Keep mine (overwrites)")
    alert.addButton(withTitle: "Load theirs (discards unsaved changes)")
    alert.addButton(withTitle: "Save mine as a copy")
    return alert
  }
  /// A host-only visual proof hook. Outside uses the identical sheet factory,
  /// without fabricating an external write or bypassing unattended copy policy.
  func presentBackendSheetForCapture() throws {
    guard let name = ProcessInfo.processInfo.environment["EDITBETTER_BACKEND_SHEET"] else { return }
    switch name {
    case "backup": openBackupSheet()
    case "generated": deleteGeneratedSheet()
    case "outside": outsideChangeAlert().beginSheetModal(for: window)
    default: throw EditError.invalid("EDITBETTER_BACKEND_SHEET must be backup, outside or generated")
    }
    guard window.attachedSheet != nil else { throw EditError.invalid("Requested backend sheet did not open; backup capture requires an existing project backup") }
    print("BACKEND SHEET UI CAPTURE \(name): appearance proof only; hand-drive proves the operation")
  }
  func reloadOutsideProject() {
    guard !replacementRequests.pending, let session = documentSession, session.detectOutsideChange() else { return }
    _ = resolveBeforeWrite()
  }
  func loadTheirs(restoreURL: URL? = nil) {
    guard let package else { return }
    let request = replacementRequests.begin()
    Task {
      var succeeded = false
      defer { replacementRequests.finish(request); updateStatus(); resumeQuitIfNeeded(success: succeeded) }
      do {
        // Both explicit Load theirs and restore state their discard; make the
        // safety point before any document replacement. Restore writes its own.
        if let restoreURL {
          guard let session = documentSession else { throw DocumentSafetyError.readOnly }
          let bytes = try Data(contentsOf: restoreURL.appendingPathComponent("project.json"))
          try session.protectedWrite(expectedBytes: bytes) {
            try ProjectBackups.restore(restoreURL, current: project, package: package, bookmarks: pendingClipboardBookmarks)
          }
        } else if dirty || editor.canUndo {
          guard let session = documentSession else { throw DocumentSafetyError.readOnly }
          try session.protectedWrite(allowOutside: true, sourceOnly: true) {
            _ = try ProjectBackups.write(project, source: package, tag: "before reload", bookmarks: pendingClipboardBookmarks)
          }
        }
        let opened = try await ProjectStore.open(package)
        guard replacementRequests.accepts(request) else { return }
        if let disk = opened.diskIdentity { try documentSession?.acceptLoadedIdentity(disk) }
        try configure(opened.project, package: package, diskIdentity: opened.diskIdentity)
        succeeded = true
      } catch { notice(error) }
    }
  }
  func takeOverDocument() {
    guard let session = documentSession else { return }
    do {
      try session.acquire(takeOver: true)
      // Taking ownership must not pretend disk bytes equal an unsaved old view.
      // Offer the same explicit overwrite/load/copy decision for a displaced view.
      if dirty { outsideSheetPending = false }
      updateStatus(); root.refresh()
    } catch { notice(error) }
  }
  @discardableResult func saveMineAsCopy(automatic: Bool = false) -> Bool {
    do {
      var copy = project; copy.id = UUID(); copy.name = LibraryProjects.derivedName(project.name, suffix: " copy")
      let target: URL
      if automatic {
        let parent = sourceCannotRead() ? FileManager.default.temporaryDirectory : (package?.deletingLastPathComponent() ?? FileManager.default.temporaryDirectory)
        target = parent.appendingPathComponent("\(copy.name)-\(UUID().uuidString.prefix(8)).editbetter")
      } else {
        let panel = NSSavePanel(); panel.directoryURL = try? LibraryLocator.shared.resolve("Projects")
        panel.nameFieldStringValue = copy.name + ".editbetter"
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        target = url.pathExtension == "editbetter" ? url : url.appendingPathExtension("editbetter")
        guard !FileManager.default.fileExists(atPath: target.path) else { throw EditError.invalid("Choose a new copy name; an existing project is never replaced by Save a copy") }
      }
      // A read-only or outside-changed source is READ only. The destination has
      // a fresh UUID/ownership; no source lock or source JSON is changed.
      if let session = documentSession {
        copy = try session.resolve(.saveCopy, mine: project, copyTo: target, bookmarks: pendingClipboardBookmarks)!
      } else { try ProjectStore.saveAs(copy, from: package, to: target, bookmarks: pendingClipboardBookmarks) }
      // Merge inspection MERGE-LUT-001: the copy carries every referenced Custom LUT, even
      // when the session wrote it with `from: nil` (unreadable source project.json).
      installReferencedLUTs(of: copy, into: target, source: package)
      for asset in copy.assets { ProxyPolicy.register(asset, package: target, reference: asset.proxy) }
      if automatic { print("Saved mine as a copy: \(target.path)") }
      try configure(copy, package: target); try? LibraryLocator.shared.addRecent(target)
      return true
    } catch { notice(error); return false }
  }
  /// WO-02a LUT-P201/P202: copyDurable already carried the source's luts/; any referenced
  /// LUT still absent from the new package (source lacked it, or a rescue copy written
  /// with `from: nil`) is resolved by digest from the library/catalogue. Unresolved
  /// references stay on the clips and show LUT missing.
  func installReferencedLUTs(of project: Project, into target: URL, source: URL?) {
    if let source { LUTStore.registerSourcePackage(source) }
    for digest in LUTUsage.digests(items: project.root.items, looks: project.looks) {
      if (try? LUTStore.resolveAndInstall(digest: digest, into: target)) != true {
        print("Custom LUT \(digest) not found for \(target.lastPathComponent); it shows LUT missing")
      }
    }
  }
  static var pasteboardForChecks: NSPasteboard?
  var clipboard: NSPasteboard { Self.pasteboardForChecks ?? .general }
  func copyClips() throws {
    let clips = try ClipClipboard.copy(project: project, selection: selection, package: package)
    let board = clipboard; board.clearContents()
    board.setData(try JSONEncoder().encode(clips), forType: NSPasteboard.PasteboardType(ClipClipboard.pasteboardType))
    board.setString(clips.summary, forType: .string)
  }
  func pasteClips(asConnected: Bool) throws {
    guard let data = clipboard.data(forType: NSPasteboard.PasteboardType(ClipClipboard.pasteboardType)) else { throw EditError.invalid("The clipboard has no Edit Better clips") }
    let clips = try JSONDecoder().decode(ClipClipboard.self, from: data)
    // MERGE-LUT-002/003/004: a LUT-bearing paste needs a durable home for the LUT bytes
    // BEFORE it commits (same rule as import and Choose Custom LUT), so undo/redo, first
    // save and the viewer's captured resources never see a reference without its bytes.
    if package == nil, !clips.lutDigests.isEmpty, !saveAs() { return }
    let before = project
    // WO-08 SM-12 (S0-C hook): the paste reports word fixes it skipped (the destination kept its own on overlap).
    let pasted = try clips.pasteReporting(into: project, at: editTime, asConnected: asConnected)
    let operation = pasted.operation
    // WO-02a LUT-P201: the pasted clips' Custom LUT bytes land in this package before
    // the single undoable paste commits (apply's capture then sees them).
    if mutationsAllowed, let package {
      let unresolved = clips.installLUTs(into: package)
      if !unresolved.isEmpty { print("Paste: \(unresolved.count) Custom LUT(s) not found; clips keep the reference (LUT missing)") }
    }
    apply(.named(asConnected ? "Paste as Connected" : "Paste", operation))
    pendingClipboardBookmarks.merge(clips.sidecars(afterPasteInto: before, resulting: project)) { _, new in new }
    let changedAssets = project.assets.filter { !before.assets.contains($0) }.map(\.id)
    if !changedAssets.isEmpty { TranscriptionService.mediaChanged(changedAssets, host: self) }
    if pasted.skippedCorrections > 0, project != before {
      motionStatus("Pasted. \(pasted.skippedCorrections) word fix\(pasted.skippedCorrections == 1 ? "" : "es") skipped: this project already has its own there.")
    }
  }
  func duplicateProject(snapshot: Bool) {
    guard resolveBeforeWrite() else { return }
    let document = documentGeneration
    if !snapshot {
      let alert = NSAlert(); alert.messageText = "Duplicate Project"; alert.informativeText = "Creates a library copy. The current project stays open."
      alert.addButton(withTitle: "Duplicate"); alert.addButton(withTitle: "Cancel")
      alert.buttons[1].keyEquivalent = "\u{1b}"
      alert.beginSheetModal(for: window) { [weak self] response in
        guard response == .alertFirstButtonReturn, let self, self.documentGeneration == document else { return }
        self.makeDuplicate(snapshot: false)
      }
    } else { makeDuplicate(snapshot: true) }
  }
  private func makeDuplicate(snapshot: Bool) {
    guard resolveBeforeWrite() else { return }
    do {
      var copy = project; copy.id = UUID()
      let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH.mm.ss"
      copy.name = LibraryProjects.derivedName(project.name, suffix: snapshot ? " — Snapshot \(f.string(from: Date()))" : " copy")
      var target = try LibraryProjects.destination(copy.name)
      if FileManager.default.fileExists(atPath: target.path) { copy.name = LibraryProjects.collisionName(copy.name); target = try LibraryProjects.destination(copy.name) }
      guard ensureSafetyBackup(tag: "before Save As") else { return }
      if let session = documentSession {
        try session.protectedWrite(sourceOnly: true) { try ProjectStore.saveAs(copy, from: package, to: target, bookmarks: pendingClipboardBookmarks) }
      } else { try ProjectStore.saveAs(copy, from: package, to: target) }
      installReferencedLUTs(of: copy, into: target, source: package)
      for asset in copy.assets { ProxyPolicy.register(asset, package: target, reference: asset.proxy) }
      try? LibraryLocator.shared.addRecent(target)
      notice(EditError.invalid("Created \(copy.name)"))
    } catch { notice(error) }
  }
  func openBackupSheet() {
    do {
      let backups = try ProjectBackups.list(project)
      guard !backups.isEmpty else { notice(EditError.invalid("No backups for this project yet")); return }
      let document = documentGeneration
      let alert = NSAlert();alert.window.backgroundColor=NSColor(cgColor:Night.panel)!; alert.messageText = "Open from Backup"
      alert.informativeText = "Restores this project's saved edit and bookmarks in its existing package. A before restore backup is written first. Undo history will be cleared. Dates below are UTC."
      let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 590, height: 30))
      for backup in backups {
        popup.addItem(withTitle: "\(backup.url.deletingPathExtension().lastPathComponent) · \(backup.bytes) bytes · \(backup.tag)")
        popup.lastItem?.isEnabled = backup.readable
      }
      popup.selectItem(at: backups.firstIndex(where: \.readable) ?? 0)
      popup.contentTintColor=NSColor(cgColor:Night.text)!
      alert.accessoryView = popup; alert.addButton(withTitle: "Restore"); alert.addButton(withTitle: "Cancel")
      alert.buttons[0].isEnabled = backups.contains(where: \.readable)
      alert.beginSheetModal(for: window) { [weak self] response in
        guard response == .alertFirstButtonReturn, let self, self.package != nil, self.documentSession != nil else { return }
        guard self.documentGeneration == document, self.resolveBeforeWrite() else { return }
        guard backups[popup.indexOfSelectedItem].readable else { return }
        self.loadTheirs(restoreURL: backups[popup.indexOfSelectedItem].url)
      }
    } catch { notice(error) }
  }
  func deleteGeneratedSheet() {
    let document = documentGeneration
    let alert = NSAlert();alert.window.backgroundColor=NSColor(cgColor:Night.panel)!; alert.messageText = "Delete Generated Files"
    alert.informativeText = "Moves selected files to the Trash. Originals and shared project proxies are protected. A backup of this project is written first."
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 200))
    view.wantsLayer=true;view.layer?.backgroundColor=Night.panel
    let proxies = NSButton(checkboxWithTitle: "Proxies", target: nil, action: nil)
    let caches = NSButton(checkboxWithTitle: "Thumbnails & waveform caches", target: nil, action: nil)
    let backups = NSButton(checkboxWithTitle: "Backups older than 3 days", target: nil, action: nil)
    for (i, button) in [proxies, caches, backups].enumerated() { button.frame = NSRect(x: 0, y: 165 - i * 30, width: 520, height: 28); button.contentTintColor=NSColor(cgColor:Night.text)!;view.addSubview(button) }
    proxies.state = .on; caches.state = .on
    let scope = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 290, height: 30)); scope.addItems(withTitles: ["This project", "Whole library"]); view.addSubview(scope)
    let chosen = NSTextField(labelWithString: "\(selectedLegacyFolders.count) legacy folders selected")
    chosen.frame = NSRect(x: 300, y: 4, width: 240, height: 22); chosen.textColor=NSColor(cgColor:Night.textSecondary)!;view.addSubview(chosen)
    alert.accessoryView = view; alert.addButton(withTitle: "Move to Trash"); alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Legacy proxy folders…")
    let renders = RenderFilesOption(alert: alert, in: view, y: 75)   // WO10-P4 (Workspace+Render): Render Files, deleted outright
    alert.beginSheetModal(for: window) { [weak self] response in
      guard let self, self.documentGeneration == document else { return }
      if response == .alertThirdButtonReturn { self.legacyProxySheet(); return }
      guard response == .alertFirstButtonReturn, let package = self.package else { return }
      guard self.resolveBeforeWrite() else { return }
      guard self.ensureSafetyBackup(tag: "before Delete Generated Files", required: true) else { return }
      var selection = GeneratedSelection(proxies: proxies.state == .on, caches: caches.state == .on,
        oldBackups: backups.state == .on, scope: scope.indexOfSelectedItem == 0 ? .project : .library, legacy: self.selectedLegacyFolders)
      selection.safetyBackup = self.latestBackupURL
      if renders.on { selection.renders = RenderDeletion(scope: scope.indexOfSelectedItem == 0 ? .project(self.project.id) : .library, unusedOnly: renders.unusedOnly) }
      let deletingRenders = selection.renders != nil
      if deletingRenders { self.renderUI.deleting = true }   // the delete barrier: ^R / ^⇧R grey out and refuse until it ends
      self.deletingGenerated = true
      let jobs = Array(self.proxyJobs.values); for job in jobs { job.cancel() }
      let warm = self.warmTask, rewarm = self.rewarmTask
      warm?.cancel(); rewarm?.cancel()
      self.proxyJobs = [:]; self.proxyProgress = [:]; self.proxyJobState = ProxyJobBookkeeping()
      let picked = selection
      Task {
        var selection = picked
        for job in jobs { await job.value }
        await warm?.value; await rewarm?.value
        await self.cache.cancelJobs()
        if deletingRenders { await self.drainRenderJobs() }   // every render job cancelled AND its writer returned first
        defer {
          self.deletingGenerated = false; self.warmCaches(); self.root.refresh()
          if deletingRenders { self.renderUI.deleting = false; self.refreshRenderDots(force: true); self.rebuild(preserve: true) }
        }
        do {
          guard self.documentGeneration == document, let session = self.documentSession, LibraryLocator.sameLocation(session.package, package) else { throw DocumentSafetyError.readOnly }
          if deletingRenders {
            do { selection.openProjectKeys = try self.liveRenderKeys() }
            catch { throw EditError.invalid("Nothing was deleted: Edit Better couldn't tell which render files this project still uses (\(Self.plainRenderMessage(error))).") }
          }
          let result = try session.protectedWrite(sourceOnly: true) {
            try GeneratedFiles.delete(selection, project: self.project, package: package,
              historyOriginals: self.editor.protectedMediaURLs)
          }
          self.selectedLegacyFolders = []; self.previews = [:]
          self.notice(EditError.invalid(result.summary))
        } catch { self.showInventoryRefusal(error) }
      }
    }
  }
  private func legacyProxySheet() {
    do {
      let folders = try GeneratedFiles.legacyFolders(extraProjects: [project])
      let alert = NSAlert();alert.window.backgroundColor=NSColor(cgColor:Night.panel)!; alert.messageText = "Legacy proxy folders"
      alert.informativeText = folders.isEmpty ? "No legacy folders found near known original media or in the registry." : "Tick folders to include in Delete Generated Files. Each folder is checked against every known project's originals before moving it."
      let content = NSView(frame: NSRect(x: 0, y: 0, width: 680, height: max(30, folders.count * 36)))
      content.wantsLayer=true;content.layer?.backgroundColor=Night.panel
      let buttons = folders.enumerated().map { i, folder in
        let b = NSButton(checkboxWithTitle: "\(folder.0.path) · \(folder.1) bytes", target: nil, action: nil)
        b.frame = NSRect(x: 0, y: i * 36, width: 680, height: 32); b.state = selectedLegacyFolders.contains(folder.0) ? .on : .off
        b.contentTintColor=NSColor(cgColor:Night.text)!;content.addSubview(b); return b
      }
      let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 700, height: min(300, content.frame.height)))
      scroll.backgroundColor=NSColor(cgColor:Night.panel)!
      scroll.documentView = content; scroll.hasVerticalScroller = true; alert.accessoryView = scroll
      alert.addButton(withTitle: "Use Selection"); alert.addButton(withTitle: "Cancel")
      alert.beginSheetModal(for: window) { [weak self] response in
        guard let self else { return }
        if response == .alertFirstButtonReturn { self.selectedLegacyFolders = folders.enumerated().filter { buttons[$0.offset].state == .on }.map { $0.element.0 } }
        if !self.quitRequested { self.deleteGeneratedSheet() }
      }
    } catch { showInventoryRefusal(error) }
  }
  func showInventoryRefusal(_ error: Error) {
    let alert = NSAlert(); alert.messageText = "Operation refused to protect original media"
    // Plain words: Edit Better's own errors carry their message; a system error shows its sentence, never "Error Domain=…".
    let system = error as NSError
    alert.informativeText = system.domain.hasPrefix("EditBetter") ? String(describing: error) : system.localizedDescription
    alert.addButton(withTitle: "OK")
    if !LibraryMigration.unavailableRecents().isEmpty { alert.addButton(withTitle: "Remove from Recents…") }
    alert.beginSheetModal(for: window) { [weak self] response in
      if response == .alertSecondButtonReturn { self?.removeUnavailableRecent() }
    }
  }
  func removeUnavailableRecent() {
    let entries = LibraryMigration.unavailableRecents()
    guard !entries.isEmpty else { notice(EditError.invalid("No unavailable recent projects")); return }
    let alert = NSAlert();alert.window.backgroundColor=NSColor(cgColor:Night.panel)!; alert.messageText = "Remove an unavailable project from Recents?"
    alert.informativeText = "This removes only its recent-project route. No project, backup or footage is deleted. Other unreadable inventory sources still need repair."
    let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 600, height: 30))
    entries.forEach { popup.addItem(withTitle: $0.1) }
    alert.accessoryView = popup; alert.addButton(withTitle: "Remove from Recents"); alert.addButton(withTitle: "Cancel")
    alert.beginSheetModal(for: window) { [weak self] response in
      guard response == .alertFirstButtonReturn else { return }
      do { try LibraryLocator.shared.removeRecent(entries[popup.indexOfSelectedItem].0) }
      catch { self?.notice(error) }
    }
  }
  func exportXML() {
    let document = documentGeneration, exporting = project
    let panel = NSSavePanel(); panel.nameFieldStringValue = project.name + ".fcpxml"
    panel.directoryURL = LibraryLocator.shared.exportDirectory()
    panel.message = "References originals by path. The same drive must be mounted when importing into Final Cut or Resolve. Effects and transforms are reported after export."
    panel.beginSheetModal(for: window) { [weak self] response in
      guard response == .OK, let self, self.documentGeneration == document, let url = panel.url else { return }
      Task {
        do {
        let output = try await FCPXML.writeInspectingSources(exporting, to: url.pathExtension == "fcpxml" ? url : url.appendingPathExtension("fcpxml"))
        // A modeless report can be read in full without trapping subsequent
        // Duplicate/Quit behind a non-dismissable completion sheet.
        self.showXMLReport(output.report)
        } catch { self.notice(error) }
        }
    }
  }
  func showXMLReport(_ text: String) {
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 280),
      styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
    panel.backgroundColor=NSColor(cgColor:Night.panel)!
    panel.title = "Export XML complete"; panel.isReleasedWhenClosed = false
    let scroll = NSScrollView(frame: NSRect(x: 20, y: 55, width: 560, height: 205))
    scroll.hasVerticalScroller = true
    let report = NSTextView(frame: NSRect(x: 0, y: 0, width: 540, height: 205))
    report.textColor=NSColor(cgColor:Night.text)!;report.backgroundColor=NSColor(cgColor:Night.ground)!
    scroll.backgroundColor=NSColor(cgColor:Night.ground)!
    report.string = text; report.isEditable = false; report.isSelectable = true
    report.isVerticallyResizable = true; report.textContainer?.widthTracksTextView = true
    scroll.documentView = report
    let close = NSButton(title: "Close", target: panel, action: #selector(NSWindow.performClose(_:)))
    close.frame = NSRect(x: 470, y: 15, width: 100, height: 28); close.keyEquivalent = "\u{1b}"
    panel.contentView?.addSubview(scroll); panel.contentView?.addSubview(close)
    xmlReportPanel?.close(); xmlReportPanel = panel; panel.center(); CaptureWindowPolicy.orderFront(panel, key: true)
  }
  func showRelinkChoice() {
    guard mutationsAllowed else { return }
    let document = documentGeneration
    let count = project.assets.filter { $0.status != .online }.count
    let alert = NSAlert(); alert.messageText = count == 1 ? "1 clip is offline" : "\(count) clips are offline"
    alert.informativeText = "Locate Folder: pick the folder your clips are in and click Open. Edit Better looks through everything inside it, including Final Cut libraries. It asks before using a file that looks different."
    alert.addButton(withTitle: "Locate Folder…"); alert.addButton(withTitle: "Locate one by one"); alert.addButton(withTitle: "Cancel")
    alert.beginSheetModal(for: window) { [weak self] response in
      guard let self, self.documentGeneration == document else { return }
      if response == .alertFirstButtonReturn { self.locateRelinkFolder() }
      if response == .alertSecondButtonReturn { self.relinkIndividually() }
    }
  }
  private func relinkIndividually() {
    let request = replacementRequests.begin(), document = documentGeneration
    Task {
      defer { replacementRequests.finish(request); updateStatus() }
      for asset in project.assets where asset.status != .online {
        guard replacementRequests.accepts(request), document == documentGeneration else { return }
        let panel = NSOpenPanel(); panel.message = "Locate " + URL(fileURLWithPath: asset.path).lastPathComponent
        guard panel.runModal() == .OK, let url = panel.url else { continue }
        do { try await performRelink(asset, to: url, request: request, document: document) } catch { notice(error) }
      }
    }
  }
  private func locateRelinkFolder() {
    let originalDocument = documentGeneration
    let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true
    panel.message = "Pick the folder your clips are in, then click Open. Clips look gray here because you're picking the folder, not the clips."
    panel.prompt = "Open"
    guard panel.runModal() == .OK, let folder = panel.url else { return }
    guard documentGeneration == originalDocument else { return }
    guard ensureSafetyBackup(tag: "before relink") else { return }
    let request = replacementRequests.begin(), document = documentGeneration, before = project
    Task {
      defer { replacementRequests.finish(request); updateStatus() }
      do {
        let offline = before.assets.filter { $0.status != .online }
        let found = try await FolderRelink.scan(folder, assets: offline)
        guard replacementRequests.accepts(request), document == documentGeneration, project.assets == before.assets else { return }
        var accepted = found.automatic
        let automaticIDs = Set(accepted.map(\.id))
        let plausible = offline.compactMap { asset -> FolderRelinkCandidate? in
          guard !automaticIDs.contains(asset.id), let choices = found.candidates[asset.id], choices.count == 1 else { return nil }
          return choices[0]
        }
        var chooseIndividually = false
        if !plausible.isEmpty {
          let alert = NSAlert();alert.window.appearance=NSAppearance(named:.darkAqua);alert.window.backgroundColor=NSColor(cgColor:Night.panel)!; alert.messageText = "These files look different — use them anyway?"
          alert.informativeText = plausible.map { $0.url.path }.joined(separator: "\n")
          alert.addButton(withTitle: "Accept all"); alert.addButton(withTitle: "Choose per asset"); alert.addButton(withTitle: "Keep Offline")
          let response = alert.runModal()
          if response == .alertFirstButtonReturn { accepted += plausible.map(\.asset) }
          chooseIndividually = response == .alertSecondButtonReturn
        }
        for asset in offline where !automaticIDs.contains(asset.id) {
          guard let candidates = found.candidates[asset.id], candidates.count > 1 || chooseIndividually else { continue }
          let alert = NSAlert();alert.window.appearance=NSAppearance(named:.darkAqua);alert.window.backgroundColor=NSColor(cgColor:Night.panel)!; alert.messageText = "Choose replacement for \(URL(fileURLWithPath: asset.path).lastPathComponent)"
          alert.informativeText = "Several plausible files are never picked automatically. Confirm the original path you want."
          let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 660, height: 30)); candidates.forEach { popup.addItem(withTitle: $0.url.path) }
          alert.accessoryView = popup; alert.addButton(withTitle: "Use File"); alert.addButton(withTitle: "Keep Offline")
          if alert.runModal() == .alertFirstButtonReturn { accepted.append(candidates[popup.indexOfSelectedItem].asset) }
        }
        guard replacementRequests.accepts(request), document == documentGeneration, project.assets == before.assets else { return }
        if !accepted.isEmpty {
          // WO-08 TU-02 (R1-002): Claude's lock re-checked right before the folder relink applies.
          guard editor.historyOwner == nil else { motionStatus(ClaudeTurnState.relinkStatus); return }
          try editor.apply(FolderRelink.operation(accepted, in: project))
          TranscriptionService.mediaChanged(accepted.map(\.id), host: self)
          dirty = true; root.refresh(); rebuild(); warmCaches(); autosave()
        }
        let remaining = offline.count - accepted.count
        let alert = NSAlert();alert.window.appearance=NSAppearance(named:.darkAqua);alert.window.backgroundColor=NSColor(cgColor:Night.panel)!; alert.messageText = "Relinked \(accepted.count) of \(offline.count); \(remaining) not found or kept offline"
        alert.informativeText = found.rejected.joined(separator: "\n")
        alert.addButton(withTitle: "Done"); if remaining > 0 { alert.addButton(withTitle: "Locate one by one") }
        if alert.runModal() == .alertSecondButtonReturn { replacementRequests.finish(request); relinkIndividually() }
      } catch { notice(error) }
    }
  }
}
