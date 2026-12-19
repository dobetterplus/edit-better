@preconcurrency import AVFoundation
import AppKit
import CoreImage
import EditBetterCore
import UniformTypeIdentifiers

// TIDY T-C: import, save, open dialog, new, relink, export, new-project sheet, review state and snapshot.
// Moved unchanged from Workspace.swift; an extension of the one Workspace class (TIDY order D2).
extension Workspace: MediaFileImportHost {
  /// Shared face ownership lifecycle. configure/stopDocumentSession hooks are requested in STATUS.
  func faceDocumentChanged(to incoming: Project?) {
    faceReleaseDocument()
    if let incoming { faceDemandChanged(from:Project(),to:incoming) }
  }
  func importDialog() {
    guard !snapshotMode else { return }
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.allowedContentTypes = [.movie, .audio, .image]
    guard panel.runModal() == .OK else { return }
    importFiles(panel.urls)
  }
  func importFiles(_ urls: [URL], drop: (Time, Int)? = nil) {
    guard mutationsAllowed, !urls.isEmpty, !snapshotMode else { return }
    if urls.contains(MotionGraphics.setA5Movie), !FileManager.default.fileExists(atPath: MotionGraphics.setA5Movie.path) {
      kitStatus("Set A5 movie not found at " + MotionGraphics.setA5Movie.path)
      return
    }
    let pendingMedia = MediaProtection.shared.pin(urls)
    if package == nil && !saveAs() { return }
    let document = documentGeneration
    Task {
      defer { pendingMedia.release() }
      var imported: [Asset] = []
      for url in urls {
        guard document == documentGeneration else { return }
        do { imported.append(try await importMediaFile(url, source: .external)) }
        catch { if document == documentGeneration { notice(error) } }
      }
      guard document == documentGeneration else { return }
      if let drop {
        var time = drop.0
        for asset in imported {
          if let next = dropAsset(asset.id, at: time, lane: drop.1) { time = next }
        }
      }
      autosave()
    }
  }
  /// The menu and Claude both reuse existing browser items and keep the same media ownership and cache lifecycle.
  func importMediaFile(_ url: URL, source: CommandSource) async throws -> Asset {
    guard mutationsAllowed, !snapshotMode, let destination = package else { throw EditError.invalid("The project cannot import media right now") }
    try PathPolicy.current(project: project, package: package).check(url, for: .importMedia)
    let pendingMedia = MediaProtection.shared.pin([url])
    defer { pendingMedia.release() }
    let document = documentGeneration, projectID = project.id
    let asset: Asset
    if let existing = project.assets.first(where: { $0.path == url.path }) { asset = existing }
    else {
      let loaded = try await MediaImporter.importAsset(at: url)
      guard document == documentGeneration, project.id == projectID else {
        throw ColorCommandError("stale_job", "The project changed during import, so the file wasn't added")
      }
      if let existing = project.assets.first(where: { $0.path == url.path }) { asset = existing }
      else {
        guard mutationsAllowed else { throw EditError.invalid("The project cannot import media right now") }
        try ProjectStore.writeBookmark(asset: loaded, package: destination)
        try s3Apply(.addAssets([loaded]), source: source)
        asset = loaded
      }
    }
    browserSelection = asset.id
    root.refresh()
    warmCaches()
    autosave()
    return asset
  }
  @discardableResult func dropAsset(_ id: UUID, at time: Time, lane: Int) -> Time? {
    guard let asset = project.assets.first(where: { $0.id == id }) else { return nil }
    browserSelection = id
    do {
      let range = sourceRanges[id] ?? SourceRange(assetID: id)
      guard
        case .append(let clip) = try EditContext(
          project: project, selection: [], playhead: time, source: range
        ).operation(.append)
      else { return nil }
      let drop = try MediaDrop.plan(
        project: project, clip: clip, kind: asset.kind, at: time, lane: lane, tool: tool)
      apply(drop.operation)
      return try drop.next(after: clip)
    } catch {
      notice(error)
      return nil
    }
  }
  func autosave() {
    if sweeping || volumePreviewActive { deferredAutosave = true; return }
    let began = sampledSkimTiming()
    defer { recordSkimTask("autosave", began: began) }
    guard let package, DocumentDecisions.autosaveAllowed(replacementPending: replacementRequests.pending, hasSession: documentSession != nil, readOnly: documentSession?.readOnly == true) else { return }
    guard resolveBeforeWrite() else { return }
    do {
      try writeCurrentDocument(to: package)
      dirty = false
      gate.succeeded()
      root.refreshDocumentTitle()
    } catch { if gate.failed() { report(error) } }
  }
  func saveManual() {
    kitCommitInspectorEdits()
    finishVolume(commit: false)
    cancelMotionPreview()
    cancelKitPreview()
    keyerCancelMaskPreview(); keyerCancelKeySample()
    if sourceCannotRead() { _ = saveAs(); return }
    if documentSession?.readOnly == true { _ = saveMineAsCopy(); return }
    guard resolveBeforeWrite() else { return }
    guard package != nil else {
      _ = saveAs()
      return
    }
    do {
      try writeCurrentDocument(to: package!)
      dirty = false
      gate.succeeded()
      root.refresh()
    } catch { report(error) }
  }
  func saveAs() -> Bool {
    // WO-08 TU-02 (S0-C inspection): a hand rename / Save As during Claude's turn is BLOCKED with a visible message.
    guard editor.historyOwner == nil else { motionStatus("Save As waits: Claude is working on your request. Esc stops it."); return false }
    kitCommitInspectorEdits()
    finishVolume(commit: false)
    cancelMotionPreview()
    cancelKitPreview()
    keyerCancelMaskPreview(); keyerCancelKeySample()
    let panel = NSSavePanel()
    panel.directoryURL = try? LibraryLocator.shared.resolve("Projects")
    panel.nameFieldStringValue = project.name + ".editbetter"
    guard panel.runModal() == .OK, let url = panel.url else { return false }
    return saveAs(to:url)
  }
  func saveAs(to url: URL, replacingApproved: Bool = false) -> Bool {
    guard editor.historyOwner == nil else { motionStatus("Save As waits: Claude is working on your request. Esc stops it."); return false }
    do {
      let target =
        url.pathExtension == "editbetter" ? url : url.appendingPathExtension("editbetter")
      if FileManager.default.fileExists(atPath: target.path), !replacingApproved {
        let alert = NSAlert()
        alert.messageText = "Replace existing project?"
        alert.informativeText = target.path
        alert.addButton(withTitle: "Replace")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
      }
      var renamed=editor
      renamed.renameDocument(target.deletingPathExtension().lastPathComponent)
      if sourceCannotRead() {
        if let source = package, LibraryLocator.sameLocation(source, target) {
          throw EditError.invalid("Choose a different, available location for the rescue copy")
        }
        try ProjectStore.saveAs(renamed.project, from: nil, to: target, bookmarks: pendingClipboardBookmarks)
        installReferencedLUTs(of: project, into: target, source: nil)
      } else {
      guard resolveBeforeWrite() else { return false }
      guard ensureSafetyBackup(tag: "before Save As") else { return false }
      renamed=editor;renamed.renameDocument(target.deletingPathExtension().lastPathComponent)
      if let source = package, let session = documentSession {
        if LibraryLocator.sameLocation(source, target) {
          try session.protectedWrite(expectedBytes:ProjectStore.encoded(renamed.project)) { try ProjectStore.save(renamed.project,to:source,bookmarks:pendingClipboardBookmarks) }
        } else { try session.protectedWrite(sourceOnly: true) { try ProjectStore.saveAs(renamed.project, from: source, to: target, bookmarks: pendingClipboardBookmarks) } }
      } else { try ProjectStore.saveAs(renamed.project, from: package, to: target,bookmarks:pendingClipboardBookmarks) }
      // MERGE-LUT-002: a first save of an unsaved workspace (from: nil) or a source that
      // lacked a pasted clip's LUT still lands every referenced LUT in the new package.
      installReferencedLUTs(of: project, into: target, source: package)
      }
      try? LibraryLocator.shared.addRecent(target)
      try prepareDocument(renamed.project, package: target)
      package = target
      editor=renamed
      viewerContextGeneration &+= 1
      pendingClipboardBookmarks=[:]
      recordSaved()
      dirty = false
      gate.succeeded()
      root.refresh()
      warmCaches()
      return true
    } catch {
      report(error)
      return false
    }
  }
  func saveBeforeReplace() -> Bool {
    kitCommitInspectorEdits()
    finishVolume(commit: false)
    cancelMotionPreview()
    cancelKitPreview()
    keyerCancelMaskPreview(); keyerCancelKeySample()
    guard let package else { return !dirty || saveAs() }
    if documentSession?.readOnly == true { return !dirty || saveMineAsCopy() }
    if !sourceCannotRead() { guard resolveBeforeWrite() else { return false } }
    do {
      try writeCurrentDocument(to: package)
      gate.succeeded()
      dirty = false
      return true
    } catch {
      let alert = NSAlert()
      alert.messageText = "Could not save the current project"
      alert.informativeText = String(describing: error)
      alert.addButton(withTitle: "Cancel Open")
      alert.addButton(withTitle: "Open Without Saving")
      alert.addButton(withTitle: "Save As…")
      switch alert.runModal() {
      case .alertSecondButtonReturn: return true
      case .alertThirdButtonReturn: return saveAs()
      default: return false
      }
    }
  }
  func openDialog() {
    let panel = NSOpenPanel()
    panel.directoryURL = try? LibraryLocator.shared.resolve("Projects")
    if !LibraryAvailability.shared.available {
      panel.message =
        "Your library drive isn’t connected. Library projects need that drive; projects elsewhere can still open."
    }
    panel.canChooseDirectories = true
    panel.treatsFilePackagesAsDirectories = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    Task { await openProject(url) }
  }
  func newProject() {
    guard !replacementRequests.pending else { return }
    guard LibraryAvailability.shared.available else {
      chooseLibrary()
      return
    }
    let request = replacementRequests.begin()
    updateStatus()
    guard saveBeforeReplace() else {
      replacementRequests.finish(request)
      updateStatus()
      return
    }
    newPanel = NewProjectPanel(parent: window)
    newPanel?.cancel = { [weak self] in
      self?.replacementRequests.finish(request)
      self?.updateStatus()
    }
    newPanel?.create = { [weak self] name, settings in
      guard let self, self.replacementRequests.accepts(request) else { return }
      defer {
        self.replacementRequests.finish(request)
        self.updateStatus()
      }
      do {
        let next = settings.map { Project(name: name, settings: $0) } ?? Project(name: name)
        let destination = try LibraryProjects.create(next)
        try self.configure(next, package: destination)
        try? LibraryLocator.shared.addRecent(destination)
      } catch { self.report(error) }
    }
  }
  func relink() { showRelinkChoice() }
  func relinkAsset(_ asset: Asset, to url: URL) async throws {
    let request = replacementRequests.begin()
    let document = documentGeneration
    updateStatus()
    defer {
      replacementRequests.finish(request)
      updateStatus()
    }
    try await performRelink(asset, to: url, request: request, document: document)
  }
  func performRelink(_ asset: Asset, to url: URL, request: UInt64, document: UInt64)
    async throws
  {
    await beforeRelinking?(asset, url)
    guard replacementRequests.accepts(request), document == documentGeneration,
      project.assets.first(where: { $0.id == asset.id }) == asset
    else { return }
    var candidate = project
    let ask = try await ProjectStore.relink(asset.id, to: url, project: &candidate)
    guard replacementRequests.accepts(request), document == documentGeneration,
      project.assets.first(where: { $0.id == asset.id }) == asset
    else { return }
    if ask {
      let alert = NSAlert()
      alert.messageText = "This file looks different — use it anyway?"
      alert.addButton(withTitle: "Use File")
      alert.addButton(withTitle: "Cancel")
      guard alert.runModal() == .alertFirstButtonReturn else { return }
      guard replacementRequests.accepts(request), document == documentGeneration else { return }
      _ = try await ProjectStore.relink(
        asset.id, to: url, project: &candidate, allowDifferent: true)
    }
    guard replacementRequests.accepts(request), document == documentGeneration,
      project.assets.first(where: { $0.id == asset.id }) == asset,
      let validated = candidate.assets.first(where: { $0.id == asset.id })
    else { return }
    // WO-08 TU-02 (R1-002): re-check Claude's lock after the awaits and the alert, right before the relink applies.
    guard editor.historyOwner == nil else { motionStatus(ClaudeTurnState.relinkStatus); return }
    try editor.apply(.relinkAsset(validated))
    TranscriptionService.mediaChanged([validated.id], host: self)
    dirty = true
    root.refresh()
    rebuild()
    warmCaches()
    autosave()
  }
  func requestExport() {
    guard !preparingExport else { return }
    preparingExport=true
    let document=documentGeneration
    Task { @MainActor in
      defer { preparingExport=false }
      guard await finishGraphicsBeforeExport(), document == documentGeneration else { return }
      let assets=project.assets
      var resolved:[Asset]=[]
      for var asset in assets where asset.inputProfile == nil && asset.status == .online && (asset.kind == .videoOnly || asset.kind == .videoAudio) {
        asset.inputProfile=(try? await MediaImporter.inputProfile(at:URL(fileURLWithPath:asset.path))) ?? .unknown
        resolved.append(asset)
      }
      guard await finishGraphicsBeforeExport(), document == documentGeneration,mutationsAllowed else { return }
      do {
        resolved=resolved.filter { value in project.assets.contains { $0.id == value.id && $0.identity == value.identity } }
        if !resolved.isEmpty { try editor.apply(.inputProfiles(resolved));lutRevision &+= 1;dirty=true;autosave();rebuild();root.refresh() }
        let controller=ExportSheet(self);exportController=controller;controller.show()
      } catch { notice(error) }
    }
  }
  func cancelNewProjectSheet(_ sheet: NSWindow) -> Bool {
    guard let panel = newPanel, panel.window === sheet else { return false }
    panel.cancelled()
    newPanel = nil
    return true
  }
  func applyReviewState() {
    if let package,
      let data = try? Data(
        contentsOf: package.appendingPathComponent("cache/snapshot-review.json")),
      let review = try? JSONDecoder().decode(SnapshotReviewState.self, from: data)
    {
      if let fraction = review.topFraction { root.reviewTopFraction(fraction) }
      selection = review.selection
      edge = .editPoint(review.editLeft, review.editRight)
      playhead = review.playhead
      skimmer = review.skimmer
      snapshotRange = review.rangeStart...review.rangeEnd
      if let zoom = review.zoom {
        self.zoom = CGFloat(zoom)
        fitMode = false
      }
      root.timeline.refresh()
      if let x = review.scrollX {
        scrollTimeline(CGPoint(x: x, y: review.scrollY ?? 0))
      } else if let frame = review.scrollFrame {
        root.timelineScroll.contentView.scroll(
          to: CGPoint(x: TimelineLayout.inset + CGFloat(frame) * self.zoom, y: review.scrollY ?? 0))
        root.timelineScroll.reflectScrolledClipView(root.timelineScroll.contentView)
      }
    }
  }
  func waitForLiveViewer() async {
    await resizeTask?.value
    await buildTask?.value
  }
  func snapshot(to output: URL) async throws {
    root.viewer.snapshotMode = true
    root.needsLayout = true
    root.layoutSubtreeIfNeeded()
    root.refresh()
    try snapshotPaneGuard()
    applyReviewState()
    if let package {
      for request in try warmPlan() {
        previews[request.asset.id] = await cache.preview(
          ProxyPolicy.displayAsset(request.asset, mode: motionMedia), package: package,
          projectID: project.id,
          times: request.times, tolerances: request.tolerances)
      }
    }
    if MetalFrameEngine.isAvailable, let seq = try? Editor.current(project), !(seq.items.isEmpty) {
      let built = try await builder.build(
        project, viewerSize: viewerSize(), sequencePath: project.timelineHistory,
        media: viewerMedia, resources:RenderResources.capture(project,package:package))
      let picture = try await HeadlessFrameRenderer(built).presentationFrame(at: playhead)
      root.viewer.snapshotImage = picture.image
      lastScopeImage = picture.image
      if !root.scopes.isHidden {
        let engine = try scopeEngine ?? MetalScopes()
        let scale = root.scopes.window?.backingScaleFactor ?? 2
        let frame: ScopeFrame = try await withCheckedThrowingContinuation { continuation in
          engine.submit(
            picture.buffer,
            columns: max(16, Int((root.scopes.bounds.width - 60) * scale)),
            height: max(64, Int(root.scopes.bounds.height * scale / 2))
          ) { result in
            continuation.resume(with: result)
          }
        }
        root.scopes.scopeFrame = frame
      }
    }
    root.refresh()
    root.layoutSubtreeIfNeeded()
    try snapshotPaneGuard()
    updateStatus()
    await root.timeline.renderSnapshot()
    root.displayIfNeeded()
    guard !window.isVisible else { throw EditError.invalid("Snapshot window became visible") }
    guard let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) else {
      throw EditError.invalid("Offscreen bitmap allocation")
    }
    root.cacheDisplay(in: root.bounds, to: bitmap)
    try snapshotPaneGuard()
    guard let data = bitmap.representation(using: .png, properties: [:]) else {
      throw EditError.invalid("Snapshot PNG encoding")
    }
    try data.write(to: output, options: .atomic)
    print(
      "SNAPSHOT \(output.path) \(bitmap.pixelsWide)x\(bitmap.pixelsHigh); window visible=false; activation prohibited"
    )
  }
}
