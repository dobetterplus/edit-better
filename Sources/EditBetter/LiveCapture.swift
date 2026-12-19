import AVConfigurationGuard
import AppKit
import EditBetterCore
import ImageIO
@preconcurrency import ScreenCaptureKit

// WindowServer order is front to back; AppKit active/key/occlusion flags alone cannot prove it.
@MainActor enum CaptureWindowPolicy {
  static var background: Bool {
    let env = ProcessInfo.processInfo.environment
    // Fail-first restores the old placement only in the BGWIN receipt child.
    return env["EDITBETTER_BACKGROUND"] == "1"
      && !(env["EDITBETTER_BGWIN_SELFTEST"] == "1" && env["EB_BGWIN_IGNORE_BACKGROUND"] == "1")
  }
  private static var frontmostPID: pid_t = 0
  static func rememberFrontmost() {
    frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
  }
  static func orderBehind(_ window: NSWindow, visible: Bool = true) {
    window.level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
    if visible { window.orderBack(nil) }
  }
  /// Preserve each foreground action; background launches use one placement path instead.
  static func orderFront(_ window: NSWindow?, key: Bool = false) {
    guard let window else { return }
    if background {
      orderBehind(window)
      if key { window.makeKey() }
    } else if key { window.makeKeyAndOrderFront(nil) }
    else { window.orderFront(nil) }
  }
  static func normalWindowIndices(_ windows: [[String: Any]], pid: pid_t) -> [Int] {
    windows.indices.filter { index in
      let info = windows[index]
      return info[kCGWindowOwnerPID as String] as? Int == Int(pid)
        && info[kCGWindowLayer as String] as? Int == 0
        && (info[kCGWindowAlpha as String] as? Double ?? 0) > 0
        && info[kCGWindowIsOnscreen as String] as? Bool == true
    }
  }
  static func receipt(_ phase: String, workspace: Workspace) {
    let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    let referencePID = currentPID == getpid() ? frontmostPID : currentPID
    // 10/12 foreman: FL03 and BGWIN both compare against the reference app's NORMAL windows only (Finder's desktop
    // surfaces are not windows we could be drawn above: FL03 failed whenever Finder was frontmost). Extra fields stay BGWIN-only.
    let bgwin = ProcessInfo.processInfo.environment["EDITBETTER_BGWIN_SELFTEST"] == "1"
    let reference = normalWindowIndices(windows, pid: referencePID)
    let own = windows.indices.filter { (windows[$0][kCGWindowOwnerPID as String] as? Int) == Int(getpid()) }
    let behind = reference.isEmpty || own.allSatisfy { index in reference.allSatisfy { index > $0 } }
    let detail = own.map { index in
      ["id": windows[index][kCGWindowNumber as String] as? Int ?? -1,
       "index": index, "level": windows[index][kCGWindowLayer as String] as? Int ?? -1]
    }
    func surfaces(_ pid: pid_t) -> [[String: Any]] {
      windows.indices.filter { windows[$0][kCGWindowOwnerPID as String] as? Int == Int(pid) }.map { index in
        ["index": index, "id": windows[index][kCGWindowNumber as String] ?? -1,
         "owner": windows[index][kCGWindowOwnerName as String] ?? "unknown", "pid": Int(pid),
         "layer": windows[index][kCGWindowLayer as String] ?? -1,
         "bounds": windows[index][kCGWindowBounds as String] ?? [:],
         "alpha": windows[index][kCGWindowAlpha as String] ?? -1,
         "onScreen": windows[index][kCGWindowIsOnscreen as String] ?? false]
      }
    }
    // AppKit can composite an alert through its glass child while the alert panel's
    // own WindowServer surface is off screen. Follow the attached sheet relationship,
    // never an arbitrary non-main window or a private AppKit class name.
    let sheetWindows = workspace.window.attachedSheet.map { [$0] + ($0.childWindows ?? []) } ?? []
    var record: [String: Any] = ["phase": phase, "activated": NSApp.isActive,
      "key": workspace.window.isKeyWindow, "occlusion": workspace.window.occlusionState.rawValue,
      "frontmostPID": frontmostPID, "currentFrontmostPID": currentPID, "referencePID": referencePID, "ownPID": getpid(),
      "referenceIndices": reference, "bareDesktop": reference.isEmpty, "behind": behind, "owned": detail,
      "mainID": workspace.window.windowNumber, "sheetID": workspace.window.attachedSheet?.windowNumber ?? -1,
      "popoverID": workspace.root.appearanceWindow?.windowNumber ?? -1,
      "sheetWindowIDs": sheetWindows.filter(\.isVisible).map(\.windowNumber)]
    if ProcessInfo.processInfo.environment["EDITBETTER_BACKEND_SHEET"] != nil {
      let all = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
      record["sheetDiagnostics"] = NSApp.windows.map { window -> [String: Any] in
        ["id": window.windowNumber, "class": String(describing: type(of: window)),
         "title": window.title, "frame": NSStringFromRect(window.frame),
         "visible": window.isVisible, "level": window.level.rawValue,
         "sheetParentID": window.sheetParent?.windowNumber ?? -1,
         "parentID": window.parent?.windowNumber ?? -1,
         "children": (window.childWindows ?? []).map(\.windowNumber),
         "contentClass": window.contentView.map { String(describing: type(of: $0)) } ?? "nil"]
      }
      record["serverDiagnostics"] = all.filter {
        $0[kCGWindowOwnerPID as String] as? Int == Int(getpid())
      }.map { info -> [String: Any] in
        ["id": info[kCGWindowNumber as String] ?? -1,
         "name": info[kCGWindowName as String] ?? "unknown",
         "layer": info[kCGWindowLayer as String] ?? -1,
         "bounds": info[kCGWindowBounds as String] ?? [:],
         "alpha": info[kCGWindowAlpha as String] ?? -1,
         "onScreen": info[kCGWindowIsOnscreen as String] ?? false]
      }
    }
    if bgwin {
      record["referenceWindows"] = surfaces(referencePID)
      record["frontmostWindows"] = surfaces(currentPID)
      record["ownedWindows"] = surfaces(getpid())
    }
    if let data = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys) {
      print("FL03 WINDOW " + String(decoding: data, as: UTF8.self)); fflush(nil)
    }
  }
}

extension Workspace {
  /// Unlike cacheDisplay, this goes through the real WindowServer surface.
  func liveCapture(to output: URL) async throws {
    window.setContentSize(requestedContentSize)
    applyReviewState()
    root.refresh()
    root.layoutSubtreeIfNeeded()
    try snapshotPaneGuard()
    await waitForLiveViewer()
    guard let package else { throw EditError.invalid("LIVE CAPTURE requires project package") }
    playback.navigate(playhead)
    let seekStart = ContinuousClock.now
    while playback.awaitingNavigationFrame {
      guard seekStart.duration(to: .now) < .seconds(16) else {
        throw EditError.invalid("LIVE CAPTURE seek: \(playback.navigationDiagnostic)")
      }
      try await Task.sleep(for: .milliseconds(4))
    }
    guard
      ExactSeekCompletion.accepts(
        finished: true, current: playback.player.currentItem?.currentTime() ?? .invalid,
        target: playhead)
    else {
      throw EditError.invalid(
        "LIVE CAPTURE seek did not reach review frame: \(playback.navigationDiagnostic)")
    }
    try requireCleanCapture()
    guard root.viewer.lastFrame != nil else {
      throw EditError.invalid("LIVE CAPTURE viewer picture missing")
    }
    let warmingMedia=motionMedia
    for request in try warmPlan() {
      previews[request.asset.id] = await cache.preview(
        ProxyPolicy.displayAsset(request.asset, mode: warmingMedia), package: package,
        projectID: project.id,
        times: request.times, tolerances: request.tolerances)
    }
    root.browser.needsDisplay = true
    await root.timeline.renderSnapshot()
    guard root.timeline.hasRaster else {
      throw EditError.invalid("LIVE CAPTURE timeline raster unavailable")
    }
    root.displayIfNeeded()
    window.displayIfNeeded()
    CATransaction.flush()
    let deadline = ContinuousClock.now
    while !root.viewer.videoLayer.isReadyForDisplay {
      guard deadline.duration(to: .now) < .seconds(5) else {
        throw EditError.invalid(
          "LIVE CAPTURE viewer never presented within 5s: lastFrame=\(root.viewer.lastFrame != nil) raster=\(root.timeline.hasRaster) window=\(window.frame) requestedContent=\(requestedContentSize)"
        )
      }
      try await Task.sleep(for: .milliseconds(8))
    }
    // A ready AVPlayerLayer may still be the moving proxy. A parked capture
    // waits for the receipt of the frame actually displayed by automatic media.
    let settleDeadline = ContinuousClock.now
    while true {
      if !viewerIsMoving, let frame = displayedFrame,
        frame.contextGeneration == viewerContextGeneration, frame.media == viewerMedia { break }
      guard settleDeadline.duration(to: .now) < .seconds(5) else {
        throw EditError.invalid("LIVE CAPTURE automatic viewer settle timed out; original receipt/host H9 required")
      }
      try requireCleanCapture()
      try await Task.sleep(for: .milliseconds(8))
    }
    try requireCleanCapture()
    CaptureWindowPolicy.orderBehind(window)
    try presentBackendSheetForCapture()
    // Let WindowServer composite the already-ready viewer, raster and any requested sheet.
    try await Task.sleep(for: .milliseconds(150))
    guard window.isVisible else { throw EditError.invalid("LIVE CAPTURE requires visible window") }
    try requireCleanCapture()
    var captured: CGImage?
    var captureReasons: [String] = []
    let captureStart = ContinuousClock.now
    var attempt = 0
    while captureStart.duration(to: .now) < .seconds(5) {
      attempt += 1
      do {
        let content = try await SCShareableContent.currentProcess
        guard
          let own = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) })
        else {
          throw EditError.invalid(
            "Own window missing: id=\(window.windowNumber) visible=\(window.isVisible) windows=\(content.windows.map(\.windowID))"
          )
        }
        let actualContent = window.contentView?.bounds.size ?? .zero
        let ready =
          actualContent == requestedContentSize && root.viewer.lastFrame != nil
          && root.viewer.videoLayer.isReadyForDisplay && root.timeline.hasRaster
        FileHandle.standardError.write(
          Data(
            "LIVE CAPTURE READY attempt=\(attempt) requestedContent=\(requestedContentSize) actualContent=\(actualContent) window=\(window.frame) server=\(own.frame) viewer=\(root.viewer.lastFrame != nil) presented=\(root.viewer.videoLayer.isReadyForDisplay) raster=\(root.timeline.hasRaster)\n"
              .utf8))
        guard
          ready && abs(own.frame.width - window.frame.width) < 1
            && abs(own.frame.height - window.frame.height) < 1
        else {
          window.setContentSize(requestedContentSize)
          root.layoutSubtreeIfNeeded()
          await root.timeline.renderSnapshot()
          root.displayIfNeeded()
          window.displayIfNeeded()
          CATransaction.flush()
          throw EditError.invalid("Requested window size/presented viewer/raster not settled")
        }
        let filter = SCContentFilter(desktopIndependentWindow: own)
        let config = SCStreamConfiguration()
        config.width = max(1, Int(own.frame.width * window.backingScaleFactor))
        config.height = max(1, Int(own.frame.height * window.backingScaleFactor))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.capturesAudio = false
        config.captureMicrophone = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.captureDynamicRange = .SDR
        FileHandle.standardError.write(
          Data(
            "LIVE CAPTURE ATTEMPT \(attempt) ownPID=\(getpid()) windowID=\(own.windowID) frame=\(own.frame) pixels=\(config.width)x\(config.height) audio=false microphone=false BGRA SDR visible=\(window.isVisible)\n"
              .utf8))
        CaptureWindowPolicy.orderBehind(window)
        CaptureWindowPolicy.receipt("prepared", workspace: self)
        let candidate = try await SCScreenshotManager.captureImage(
          contentFilter: filter, configuration: config)
        let metrics = try CapturePopulation(candidate)
        FileHandle.standardError.write(
          Data(
            "LIVE CAPTURE POPULATION \(metrics) expected=\(config.width)x\(config.height)\n".utf8))
        guard
          candidate.width == config.width && candidate.height == config.height && metrics.populated
        else { throw EditError.invalid("Capture dimensions/population not ready: \(metrics)") }
        captured = candidate
        break
      } catch {
        let reason = "attempt=\(attempt) windowID=\(window.windowNumber) error=\(error)"
        captureReasons.append(reason)
        FileHandle.standardError.write(Data("LIVE CAPTURE BACKEND ERROR \(reason)\n".utf8))
        CATransaction.flush()
        try await Task.sleep(for: .milliseconds(100))
      }
    }
    if captured == nil, let fallback = EBCaptureOwnWindow(CGWindowID(window.windowNumber)) {
      captured = fallback
      FileHandle.standardError.write(
        Data(
          "LIVE CAPTURE BACKEND FALLBACK own-process CGWindowList image windowID=\(window.windowNumber); WindowServer surface, NOT cacheDisplay\n"
            .utf8))
    }
    guard let image = captured else {
      throw EditError.invalid(
        "LIVE CAPTURE backend refusal: \(captureReasons.joined(separator:" | ")); own-window fallback unavailable/nil; visible=\(window.isVisible) windowID=\(window.windowNumber)"
      )
    }
    if ProcessInfo.processInfo.environment["EDITBETTER_APPEARANCE_CAPTURE"] == "1" {
      root.appearanceChanged()
      try await Task.sleep(for: .milliseconds(250))
      CATransaction.flush()
      CaptureWindowPolicy.receipt("appearance", workspace: self)
      guard let popover = root.appearanceWindow,
        let photo = EBCaptureOwnWindow(CGWindowID(popover.windowNumber)),
        let destination = CGImageDestinationCreateWithURL(
          output.deletingPathExtension().appendingPathExtension("appearance.png") as CFURL,
          "public.png" as CFString, 1, nil)
      else { throw EditError.invalid("Appearance live surface missing") }
      CGImageDestinationAddImage(destination, photo, nil)
      guard CGImageDestinationFinalize(destination) else {
        throw EditError.invalid("Appearance PNG write failed")
      }
      print(
        "APPEARANCE LIVE CAPTURE windowID=\(popover.windowNumber) size=\(popover.contentView?.bounds.size ?? .zero) own WindowServer surface; LOOK for full labels"
      )
    }
    let finalMetrics = try CapturePopulation(image)
    let expectedWidth = Int(window.frame.width * window.backingScaleFactor)
    let expectedHeight = Int(window.frame.height * window.backingScaleFactor)
    print("LIVE CAPTURE FINAL \(finalMetrics) expected=\(expectedWidth)x\(expectedHeight)")
    guard
      window.contentView?.bounds.size == requestedContentSize && root.viewer.lastFrame != nil
        && root.viewer.videoLayer.isReadyForDisplay && root.timeline.hasRaster
        && image.width == expectedWidth && image.height == expectedHeight && finalMetrics.populated
    else {
      throw EditError.invalid(
        "LIVE CAPTURE final size/population refusal: \(finalMetrics); requested content \(requestedContentSize)"
      )
    }
    try requireCleanCapture()
    guard
      let dest = CGImageDestinationCreateWithURL(output as CFURL, "public.png" as CFString, 1, nil)
    else { throw EditError.invalid("LIVE CAPTURE PNG destination") }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
      throw EditError.invalid("LIVE CAPTURE PNG encode")
    }
    print(
      "LIVE CAPTURE \(output.path) \(image.width)x\(image.height) own PID=\(getpid()) windowID=\(window.windowNumber) visible=\(window.isVisible); WindowServer surface, NOT cacheDisplay"
    )
    CaptureWindowPolicy.receipt("complete", workspace: self)
  }
}
