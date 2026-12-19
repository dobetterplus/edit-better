import AppKit
import EditBetterCore

extension Workspace {
  func restoreLibrary(showChooser: Bool = true) {
    if let path = ProcessInfo.processInfo.environment["EDITBETTER_LIBRARY"]
      ?? UserDefaults.standard.string(forKey: "EditBetterLibrary")
    {
      do { try LibraryLocator.shared.choose(URL(fileURLWithPath: path)) } catch {
        if let bytes = UserDefaults.standard.data(forKey: "EditBetterLibraryRoutes"),
          let manifest = try? JSONDecoder().decode(LibraryManifest.self, from: bytes)
        {
          LibraryLocator.shared.rememberUnavailable(URL(fileURLWithPath: path), manifest: manifest)
        }
        notice(LibraryError.unavailable)
      }
    }
    FaceAnalysisQueue.shared.adoptLibrary()  // FACESTORE-FIX: the first face tool after launch reads this library's faces
    if showChooser, LibraryLocator.shared.location == nil { chooseLibrary() }
    watchLibrary()
  }
  func chooseLibrary() {
    guard window.attachedSheet == nil else {
      CaptureWindowPolicy.orderFront(window.attachedSheet)
      return
    }
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.message = "Choose a home for your projects, quick-play copies, caches and exports."
    let volumes =
      FileManager.default.mountedVolumeURLs(
        includingResourceValuesForKeys: [.volumeIsInternalKey, .volumeAvailableCapacityKey],
        options: []) ?? []
    let external = volumes.filter {
      (try? $0.resourceValues(forKeys: [.volumeIsInternalKey]).volumeIsInternal) == false
    }.max {
      ((try? $0.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity) ?? 0)
        < ((try? $1.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity)
          ?? 0)
    }
    panel.directoryURL =
      LibraryLocator.shared.location ?? external ?? FileManager.default.homeDirectoryForCurrentUser
    panel.appearance = NSAppearance(named: .darkAqua)
    panel.beginSheetModal(for: window) { [weak self] response in
      guard response == .OK, let chosen = panel.url else { return }
      self?.installLibrary(chosen)
    }
  }
  private func installLibrary(_ chosen: URL) {
    let root =
      FileManager.default.fileExists(atPath: chosen.appendingPathComponent("library.json").path)
        || chosen.lastPathComponent == "Edit Better Library"
      ? chosen : chosen.appendingPathComponent("Edit Better Library")
    if (try? chosen.resourceValues(forKeys: [.volumeIsInternalKey]).volumeIsInternal) == true {
      let alert = NSAlert();alert.window.appearance=NSAppearance(named:.darkAqua);alert.window.backgroundColor=NSColor(cgColor:Night.panel)!
      alert.messageText = "The internal drive has limited space"
      alert.informativeText =
        "Quick-play copies can be large. An external drive keeps space free on your Mac."
      alert.addButton(withTitle: "Use This Location")
      alert.addButton(withTitle: "Cancel")
      guard alert.runModal() == .alertFirstButtonReturn else { return }
    }
    let oldRoot = LibraryLocator.shared.location
    let oldID = LibraryLocator.shared.libraryID
    let priorPackage = package
    let relativePackage: LibraryLocation? = priorPackage.flatMap { url in
      oldRoot.flatMap {
        LibraryLocator.contains(url, in: $0) ? try? LibraryLocator.shared.tagged(url) : nil
      }
    }
    do {
      _ = try LibraryLocator.create(at: root)
      try LibraryLocator.shared.choose(root)
      if oldID == LibraryLocator.shared.libraryID, let relativePackage,
        let moved = try? LibraryLocator.shared.resolve(relativePackage)
      {
        package = moved
        // Save pending edits to the relocated package before its bookmarks are
        // resolved by the shared replacement entry point.
        stopDocumentSession()
        try prepareDocument(project, package: moved)
        try writeCurrentDocument(to: moved)
        Task { await openProject(moved) }
      }
      UserDefaults.standard.set(root.path, forKey: "EditBetterLibrary")
      libraryChanged()
      offerMigration()
    } catch { report(error) }
  }
  func projectSettings() {
    let alert = NSAlert();alert.window.backgroundColor=NSColor(cgColor:Night.panel)!
    alert.messageText = "Project Settings"
    alert.informativeText =
      "Smaller copies scrub faster; the viewer shows them when 'Viewer: Proxy' is selected. Exports always use the originals."
    let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 330, height: 28))
    popup.addItems(withTitles: [
      "Quick-play copies: 1920 wide (default)", "Quick-play copies: Half size",
    ])
    popup.selectItem(at: project.proxySize == .half ? 1 : 0)
    let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 410, height: 68))
    popup.frame.origin.y = 36
    accessory.wantsLayer=true;accessory.layer?.backgroundColor=Night.panel
    popup.contentTintColor=NSColor(cgColor:Night.text)!
    accessory.addSubview(popup)
    let reopen = NSButton(checkboxWithTitle: "Reopen the last project on launch", target: nil, action: nil)
    reopen.frame = NSRect(x: 0, y: 0, width: 400, height: 28)
    reopen.state = UserDefaults.standard.object(forKey: "ReopenLastProject") as? Bool ?? true ? .on : .off
    reopen.contentTintColor=NSColor(cgColor:Night.text)!
    accessory.addSubview(reopen)
    alert.accessoryView = accessory
    alert.addButton(withTitle: "Apply")
    alert.addButton(withTitle: "Cancel")
    alert.window.appearance = NSAppearance(named: .darkAqua)
    alert.beginSheetModal(for: window) { [weak self] response in
      if response == .alertFirstButtonReturn {
        UserDefaults.standard.set(reopen.state == .on, forKey: "ReopenLastProject")
        self?.setProxySize(popup.indexOfSelectedItem == 0 ? .longEdge1920 : .half)
      }
    }
  }
  func offerMigration() {
    let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    let packages =
      ((try? FileManager.default.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil))
      ?? []).filter { $0.pathExtension == "editbetter" }
    guard !packages.isEmpty else { return }
    let alert = NSAlert();alert.window.appearance=NSAppearance(named:.darkAqua);alert.window.backgroundColor=NSColor(cgColor:Night.panel)!
    alert.messageText = "Move \(packages.count) projects into the library?"
    alert.informativeText =
      "Projects holding original footage stay in place. Existing projects with the same name are never overwritten."
    alert.addButton(withTitle: "Move Projects")
    alert.addButton(withTitle: "Later")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    migrateProjects(packages)
  }
}
