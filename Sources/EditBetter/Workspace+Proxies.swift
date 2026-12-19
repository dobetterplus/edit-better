@preconcurrency import AVFoundation
import AppKit
import CoreImage
import EditBetterCore
import UniformTypeIdentifiers

// TIDY T-C: proxies, viewer media, library watch, warm caches.
// Moved unchanged from Workspace.swift; an extension of the one Workspace class (TIDY order D2).
extension Workspace {
  func startProxies() {
    guard !deletingGenerated, documentSession?.readOnly != true else { return }
    guard !snapshotMode, let package, LibraryAvailability.shared.available else { return }
    // Prune cancelled, completed or removed waiters before undo/redo restarts.
    let live = Set(project.assets.map(\.id))
    for (id, task) in proxyJobs
    where task.isCancelled || !live.contains(id) || !proxyJobState.contains(id) {
      task.cancel()
      proxyJobs[id] = nil
      proxyProgress[id] = nil
      proxyJobState.cancel(id)
    }
    let sourceProject = project
    let document = documentGeneration
    var foundNewProxy = false
    proxyReconcileSequence &+= 1
    let reconcileSequence = proxyReconcileSequence
    let reconciliation = Task {
      await ProxyService.shared.reconcile(
        project: sourceProject, package: package, revision: reconcileSequence)
    }
    for asset in project.assets where asset.kind == .videoAudio || asset.kind == .videoOnly {
      // See-through clips never use a quick-play copy (AL-04): skip discovery, install and generation alike.
      // A newly placed graphic has no movie to proxy until its accepted plan lands.
      guard asset.generated?.pendingPlan == nil,
        asset.status == .online, asset.alpha == nil, asset.proxyCancelled != true, proxyJobs[asset.id] == nil else {
        continue
      }
      let found = ProxyPolicy.find(
        asset, package: package, size: asset.proxyRequestedSize ?? project.proxySize)
      if let ref = found, ref.libraryId == LibraryLocator.shared.libraryID {
        if ref.path.contains("/cache/proxies/") {
          proxyStatus = "Proxy storage: project cache (source volume unavailable/low space)"
        }
        if asset.proxy != ref || asset.proxyRequestedSize != nil {
          proxyStatus = nil
          _ = try? editor.apply(.proxy(asset.id, ref))
          dirty = true
          foundNewProxy = true
        }
        continue
      }
      if found == nil, let failure = asset.proxyFailure {
        proxyStatus = "Proxy unavailable: \(failure)"
        updateStatus()
        continue
      }
      guard found != nil || ProxyStorage.mayGenerate(asset) else { continue }
      proxyProgress[asset.id] = 0
      let size = asset.proxyRequestedSize ?? project.proxySize
      let request = ProxyRequestKey(asset, size: size)
      let jobToken = proxyJobState.begin(asset.id)
      proxyJobs[asset.id] = Task(priority: .background) { @MainActor [weak self] in
        var retrySize = false
        var retryCancelled = false
        defer {
          if let self, self.documentGeneration == document,
            self.proxyJobState.finish(asset.id, token: jobToken)
          {
            self.proxyJobs[asset.id] = nil
            self.proxyProgress[asset.id] = nil
            if self.proxyProgress.isEmpty,
              self.proxyStatus?.hasPrefix("Making quick-play copy") == true
            {
              self.proxyStatus = nil
              self.updateStatus()
            }
            self.root.browser.needsDisplay = true
            self.root.timeline.needsDisplay = true
            if retrySize || retryCancelled || size != self.project.proxySize { self.startProxies() }
          }
        }
        do {
          await reconciliation.value
          try Task.checkCancellation()
          let result: ProxyResult
          if let found {
            let adopted = try await ProxyStorage.adoptOffMain(found, asset: asset)
            result = ProxyResult(reference: adopted, fallback: false, reused: true)
          } else {
            result = try await ProxyService.shared.proxy(asset, package: package, size: size) {
              [weak self]
              fraction in
              Task { @MainActor in
                guard let self, self.documentGeneration == document,
                  let current = self.project.assets.first(where: { $0.id == asset.id }),
                  request.accepts(
                    current, size: current.proxyRequestedSize ?? self.project.proxySize,
                    library: LibraryLocator.shared.libraryID),
                  current.proxyCancelled != true,
                  self.proxyJobState.current(asset.id, token: jobToken)
                else { return }
                if self.sweeping {
                  self.deferredProxyProgress[asset.id] = fraction
                  return
                }
                let began = self.sampledSkimTiming()
                defer { self.recordSkimTask("proxyProgress", began: began) }
                self.proxyProgress[asset.id] = fraction
                self.root.browser.needsDisplay = true
                self.root.timeline.needsDisplay = true
                self.updateStatus()
              }
            }
          }
          try Task.checkCancellation()
          while self?.sweeping == true || self?.volumePreviewActive == true {
            try await Task.sleep(for: .milliseconds(50))
          }
          guard let self, self.documentGeneration == document,
            self.proxyJobState.current(asset.id, token: jobToken),
            let current = self.project.assets.first(where: { $0.id == asset.id }),
            request.accepts(
              current, size: current.proxyRequestedSize ?? self.project.proxySize,
              library: LibraryLocator.shared.libraryID)
          else { return }
          try self.editor.apply(.proxy(asset.id, result.reference))
          retrySize =
            self.project.assets.first(where: { $0.id == asset.id })?.proxyRequestedSize != nil
          self.proxyProgress[asset.id] = nil
          self.dirty = true
          self.proxyStatus =
            result.fallback
            ? "Proxy storage: project cache (source volume unavailable/low space)" : nil
          self.root.refresh()
          self.warmCaches()
          self.reloadViewerMedia(proxyBookkeeping:true)
          self.autosave()
          if let found, found.libraryId == nil, let oldURL = found.resolvedURL, !self.dirty {
            await self.buildTask?.value
            guard self.documentGeneration == document else { return }
            do {
              try await Task.detached(priority: .utility) {
                try LibraryMigration.retireLegacy(oldURL)
              }.value
            } catch { print("Legacy quick-play copy retained: \(oldURL.path): \(error)") }
          }
        } catch {
          guard let self, self.documentGeneration == document else { return }
          self.proxyProgress[asset.id] = nil
          retryCancelled =
            error is CancellationError && !Task.isCancelled
            && self.project.assets.contains { $0.id == asset.id && $0.proxyCancelled != true }
          if ProxyStorage.transient(error), !(error is CancellationError) {
            self.proxyStatus = String(describing: error)
            self.proxyRetry.failed(at: ProcessInfo.processInfo.systemUptime)
          }
          if !ProxyStorage.transient(error), self.proxyJobState.current(asset.id, token: jobToken) {
            self.proxyStatus = "Proxy unavailable: \(error)"
            _ = try? self.editor.apply(.proxyFailure(asset.id, String(describing: error)))
            self.dirty = true
            self.autosave()
          }
          self.updateStatus()
        }
      }
    }
    if foundNewProxy {
      reloadViewerMedia(proxyBookkeeping:true)
      warmCaches()
    }
  }
  func reloadViewerMedia(proxyBookkeeping:Bool=false) {
    if proxyBookkeeping,!isRebuilding,currentSession.package != nil,motionMedia == .original,
      (activeSource == nil ? timelinePlayerMedia : sourcePlayerMedia) == .original { return }
    if let id = activeSource { openSource(id, preserve: true) } else { rebuild() }
  }
  func setViewerMedia(_ media: ViewerMedia) {
    guard mutationsAllowed else { return }
    finishSkimSegment()
    do {
      try editor.apply(.viewerMedia(media))
      dirty = true
      root.refresh()
      warmCaches()
      reloadViewerMedia()
    } catch { notice(error) }
  }
  func setProxySize(_ size: ProxySize) {
    guard mutationsAllowed, size != project.proxySize else { return }
    for job in proxyJobs.values { job.cancel() }
    proxyJobs = [:]
    proxyProgress = [:]
    proxyJobState = ProxyJobBookkeeping()
    proxyStatus = nil
    do {
      try editor.apply(.proxySize(size))
      dirty = true
      root.refresh()
      startProxies()
    } catch { notice(error) }
  }
  func watchLibrary() {
    libraryWasAvailable = LibraryAvailability.shared.available
    libraryTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self else { return }
        let available = LibraryAvailability.shared.recheck()
        if available != self.libraryWasAvailable {
          self.libraryWasAvailable = available
          self.libraryChanged()
        }
        if available, self.proxyRetry.takeDue(at: ProcessInfo.processInfo.systemUptime) {
          self.startProxies()
        }
        if let metadata = LibraryLocator.shared.metadata, metadata != self.cachedLibraryRoutes,
          let data = try? JSONEncoder().encode(metadata)
        {
          UserDefaults.standard.set(data, forKey: "EditBetterLibraryRoutes")
          self.cachedLibraryRoutes = metadata
        }
      }
    }
    for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
      NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) {
        [weak self] _ in
        Task { @MainActor in
          guard let self else { return }
          let available = LibraryAvailability.shared.recheck()
          if available != self.libraryWasAvailable { self.libraryChanged() }
        }
      }
    }
  }
  func libraryChanged() {
    libraryWasAvailable = LibraryAvailability.shared.available
    FaceAnalysisQueue.shared.adoptLibrary()  // FACESTORE-FIX: a chosen / reconnected library's store, before any face tool
    updateDocumentWatcher()
    proxyRetry.gateChanged()
    for job in proxyJobs.values { job.cancel() }
    proxyJobs = [:]
    proxyProgress = [:]
    proxyJobState = ProxyJobBookkeeping()
    cacheGeneration &+= 1
    warmTask?.cancel()
    rewarmTask?.cancel()
    Task { await cache.cancelJobs() }
    if !LibraryAvailability.shared.available {
      proxyStatus = "Your library drive isn't connected"
    } else {
      proxyStatus = nil
      startProxies()
      warmCaches()
    }
    reloadViewerMedia()
    root.refresh()
    updateStatus()
  }
  func migrateProjects(_ packages: [URL]) {
    let request = replacementRequests.begin()
    updateStatus()
    guard saveBeforeReplace(), replacementRequests.accepts(request) else {
      replacementRequests.finish(request)
      updateStatus()
      return
    }
    guard ensureSafetyBackup(tag: "before migration") else {
      replacementRequests.finish(request); updateStatus(); return
    }
    stopDocumentSession()
    Task {
      defer {
        if replacementRequests.accepts(request), let package { try? prepareDocument(project, package: package) }
        replacementRequests.finish(request)
        updateStatus()
      }
      do {
        let plans = try await Task.detached(priority: .utility) {
          try LibraryMigration.plan(packages)
        }.value
        for plan in plans {
          guard replacementRequests.accepts(request) else { return }
          do {
            let moved = try await LibraryMigration.installOffMain(plan)
            guard replacementRequests.accepts(request) else { return }
            if package.map({ LibraryLocator.sameLocation($0, plan.source) }) == true {
              let next = try ProjectStore.decode(
                Data(contentsOf: moved.appendingPathComponent("project.json")))
              try configure(next, package: moved)
              await waitForLiveViewer()
            }
            guard replacementRequests.accepts(request) else { return }
            try LibraryMigration.finish(plan)
          } catch { report(error) }
        }
      } catch { report(error) }
    }
  }
  func warmPlan() throws -> [ThumbnailWarmRequest] {
    guard let layout = root.timeline.geometry else { return [] }
    let browserIDs = Set(
      project.assets.enumerated().filter {
        CGRect(x: 0, y: CGFloat($0.offset) * 74, width: root.browser.bounds.width, height: 74)
          .intersects(root.browser.visibleRect)
      }.map { $0.element.id })
    return try ThumbnailWarmPlan.forViewport(
      project: project, layout: layout, visible: root.timeline.visibleRect, browserIDs: browserIDs)
  }
  func warmCaches() {
    if sweeping || volumePreviewActive { deferredWarm = true; return }
    let began = sampledSkimTiming()
    defer { recordSkimTask("thumbnailWarm", began: began) }
    guard !deletingGenerated else { return }
    guard !snapshotMode, let package else { return }
    cacheGeneration &+= 1
    let token = cacheGeneration
    warmTask?.cancel()
    warmTask = Task(priority: .utility) {
      do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
      if sweeping || volumePreviewActive { deferredWarm = true; return }
      let began = sampledSkimTiming()
      guard let plan = try? warmPlan() else { return }
      recordSkimTask("thumbnailWarmPlan", began: began)
      let warmingMode = motionMedia
      let warmingMedia = MediaProtection.shared.pin(
        plan.flatMap { request in
          [
            URL(fileURLWithPath: request.asset.path),
            URL(
              fileURLWithPath: ProxyPolicy.displayAsset(request.asset, mode: warmingMode)
                .path),
          ]
        })
      defer { warmingMedia.release() }
      let needed = Set(plan.map { $0.asset.id })
      previews = previews.filter { needed.contains($0.key) }
      for request in plan {
        if Task.isCancelled { return }
        let preview = await cache.preview(
          ProxyPolicy.displayAsset(request.asset, mode: warmingMode), package: package,
          projectID: project.id,
          times: request.times, tolerances: request.tolerances)
        guard token == cacheGeneration, !Task.isCancelled else { return }
        while sweeping || volumePreviewActive {
          do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
          guard token == cacheGeneration, !Task.isCancelled else { return }
        }
        let deliveryBegan = sampledSkimTiming()
        defer { recordSkimTask("thumbnailWarmDelivery", began: deliveryBegan) }
        var populated = preview
        if let old = previews[request.asset.id] {
          if populated.thumbnails.isEmpty {
            populated.thumbnails = old.thumbnails
            populated.thumbnailTimes = old.thumbnailTimes
            populated.thumbnailIDs = old.thumbnailIDs
          }
          if populated.waveform.isEmpty {
            populated.waveform = old.waveform
            populated.peakLevels = old.peakLevels
          }
        }
        previews[request.asset.id] = populated
        if !preview.preemptedTimes.isEmpty { scheduleRewarm() }
        root.browser.needsDisplay = true
        root.timeline.invalidate(.previews)
      }
    }
  }
  func scheduleRewarm() {
    rewarm.sawPreemption()
    guard rewarmTask == nil else { return }
    rewarmTask = Task { [weak self] in
      guard let self else { return }
      defer { rewarmTask = nil }
      while !Task.isCancelled {
        do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
        if rewarm.poll(
          interactive: ThumbnailBudget.shared.isInteractive,
          generation: ThumbnailBudget.shared.preemptionGeneration,
          now: ProcessInfo.processInfo.systemUptime)
        {
          warmCaches()
          return
        }
      }
    }
  }
}
