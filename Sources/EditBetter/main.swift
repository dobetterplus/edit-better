import AppKit
import EditBetterCore
import AVFoundation
import CoreMedia

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
  private var pendingFinderURLs: [URL] = []
  private var quitMonitor:Any?
  var recentMenu: NSMenu?
  let options: LaunchOptions
  var workspace: Workspace!
  init(_ options: LaunchOptions) { self.options = options }
  func applicationDidFinishLaunching(_ notification: Notification) {
    // TEST launches stop at an AppKit exception instead of unwinding through a Swift Task.
    if ProcessInfo.processInfo.environment.contains(where: { $0.key.hasPrefix("EDITBETTER_") && $0.key.contains("SELFTEST") && $0.value == "1" }) {
      UserDefaults.standard.register(defaults: ["NSApplicationCrashOnExceptions": true])
    }
    let background = CaptureWindowPolicy.background
    if background || options.liveCapture != nil || ProcessInfo.processInfo.environment["EDITBETTER_BGWIN_SELFTEST"] == "1" {
      CaptureWindowPolicy.rememberFrontmost()
    }
    _ = BundledFonts.register()
    workspace = Workspace(
      size: options.size, snapshot: options.snapshot != nil && !normalWindowSelfTest, liveCapture: options.liveCapture != nil,
      registerServices: !normalWindowSelfTest && !(options.snapshot != nil && ProcessInfo.processInfo.environment["EDITBETTER_PARITY_SELFTEST"] == "1")
    )
    if background { CaptureWindowPolicy.orderBehind(workspace.window, visible: false) }
    // Lean test hook (11/30, hidden test runs only): EDITBETTER_TEST_PLAY="<seconds>[,<seconds>...]" waits 25 s for the project,
    // then for each start time: seek, play 8 s, log the playhead every 0.5 s ("TESTPLAY"), stop. Never set by Chris's launches.
    if let spec = ProcessInfo.processInfo.environment["EDITBETTER_TEST_PLAY"] {
      let starts = spec.split(separator: ",").compactMap { Double($0) }
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: 25_000_000_000)
        for start in starts {
          guard let at = try? Time(Int64(start * 1000), 1000) else { continue }
          workspace.setPlayhead(at)
          try? await Task.sleep(nanoseconds: 1_500_000_000)
          if ProcessInfo.processInfo.environment["EDITBETTER_TEST_NOMIX"] == "1" { workspace.currentSession.player.currentItem?.audioMix = nil }
          workspace.togglePlayback()
          for i in 0...16 {
            let s = workspace.currentSession
            let pl = s.player, item = pl.currentItem
            print(String(format: "TESTPLAY start=%.2f t+%.1fs position=%.3f rate=%.2f", start, Double(i) * 0.5,
              Double(s.position.value) / Double(s.position.timescale), s.effectiveRate)
              + " avrate=\(pl.rate) status=\(pl.timeControlStatus.rawValue) why=\(pl.reasonForWaitingToPlay?.rawValue ?? "-") item=\(item?.status.rawValue ?? -1) t=\(item.map { String(format: "%.3f", $0.currentTime().seconds) } ?? "-") keepUp=\(item?.isPlaybackLikelyToKeepUp ?? false) empty=\(item?.isPlaybackBufferEmpty ?? false) err=\(item?.error.map { "\($0)" } ?? "-")")
            fflush(stdout)
            try? await Task.sleep(nanoseconds: 500_000_000)
          }
          if workspace.currentSession.effectiveRate != 0 { workspace.togglePlayback() }
          try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        print("TESTPLAY done"); fflush(stdout)
      }
    }
    // Lean test hook (12/12, hidden test runs only): EDITBETTER_TEST_REMOVE_MEDIA="<file name>" waits 25 s for the project,
    // removes that media from the project (as the Media list's right-click item does, answering yes), logs the list and
    // clip counts ("TESTREMOVE"), then undoes it and logs again. Never set by Chris's launches.
    if let name = ProcessInfo.processInfo.environment["EDITBETTER_TEST_REMOVE_MEDIA"] {
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: 25_000_000_000)
        @MainActor func state() -> String {
          let clips = (try? TimelineLayout.make(workspace.project, zoom: 1, size: .zero).clips.count) ?? -1
          return "media=\(workspace.project.assets.count) clips=\(clips) picked=\(workspace.browserSelection.flatMap { id in workspace.project.assets.first { $0.id == id } }.map { URL(fileURLWithPath: $0.path).lastPathComponent } ?? "-")"
        }
        if let asset = workspace.project.assets.first(where: { URL(fileURLWithPath: $0.path).lastPathComponent == name }) {
          let plan = try? MediaRemoval.plan(asset.id, in: workspace.project)
          print("TESTREMOVE before \(state()) uses=\(plan?.clips.count ?? -1) elsewhere=\(plan?.elsewhere ?? -1) fileExists=\(FileManager.default.fileExists(atPath: asset.path))")
          workspace.removeMedia(asset.id, confirmed: true)
          print("TESTREMOVE after \(state()) stillListed=\(workspace.project.assets.contains { $0.id == asset.id }) fileExists=\(FileManager.default.fileExists(atPath: asset.path))")
          workspace.command(.undo)
          print("TESTREMOVE undone \(state()) listedAgain=\(workspace.project.assets.contains { $0.id == asset.id })")
        } else { print("TESTREMOVE no media named \(name); have \(workspace.project.assets.map { URL(fileURLWithPath: $0.path).lastPathComponent })") }
        print("TESTREMOVE done"); fflush(stdout)
      }
    }
    // Lean test hook (12/11, hidden test runs only): EDITBETTER_TEST_SKIM="<out.f32>" with EDITBETTER_TEST_SKIM_MOVES=
    // "<from>-<to>@<seconds>[,...]" waits 25 s for the project, then moves the skimmer like a pointer at 120 Hz along each
    // sweep (sound skimming on), pauses 0.6 s between sweeps, and records the skim engine's own output (speakers muted).
    // Times of each sweep are logged ("TESTSKIM"). Never set by Chris's launches.
    if let out = ProcessInfo.processInfo.environment["EDITBETTER_TEST_SKIM"] {
      let moves = (ProcessInfo.processInfo.environment["EDITBETTER_TEST_SKIM_MOVES"] ?? "10-13@3").split(separator: ",").compactMap {
        part -> (Double, Double, Double)? in
        let a = part.split(separator: "@"), b = a.first?.split(separator: "-") ?? []
        guard a.count == 2, b.count == 2, let f = Double(b[0]), let t = Double(b[1]), let d = Double(a[1]) else { return nil }
        return (f, t, d)
      }
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: 25_000_000_000)
        workspace.audioSkimming = true
        workspace.skimming = true
        await workspace.audioSkimmer.captureForTest(to: out)
        try? await Task.sleep(nanoseconds: 500_000_000)
        let t0 = ProcessInfo.processInfo.systemUptime
        for (from, to, seconds) in moves {
          let begin = ProcessInfo.processInfo.systemUptime
          print(String(format: "TESTSKIM sweep from=%.3f to=%.3f seconds=%.2f at=%.3f", from, to, seconds, begin - t0)); fflush(stdout)
          while true {
            let k = min(1, (ProcessInfo.processInfo.systemUptime - begin) / seconds)
            if let at = try? Time(Int64((from + (to - from) * k) * 48000), 48000) { workspace.skim(at) }
            if k >= 1 { break }
            try? await Task.sleep(nanoseconds: 8_333_333)
          }
          workspace.endSkim()
          try? await Task.sleep(nanoseconds: 600_000_000)
        }
        print(String(format: "TESTSKIM done at=%.3f ", ProcessInfo.processInfo.systemUptime - t0) + workspace.audioSkimmer.report); fflush(stdout)
        try? await Task.sleep(nanoseconds: 500_000_000)
        exit(0)
      }
    }
    // Lean test hook (12/26, hidden test runs only): EDITBETTER_TEST_1226="<folder>" with _AT="<seconds>" and _ITEM="<clip id>"
    // saves the playhead's frame, picks each person mask from the real + Add Correction menu (saving a frame, then undoing),
    // and, with EDITBETTER_PANEL_FAKE set, sends one panel message per _TURNS and prints what the panel shows ("TEST1226").
    // A modal window met on the way is made invisible, printed and answered with button _ANSWER. Never set by Chris's launches.
    if let folder = ProcessInfo.processInfo.environment["EDITBETTER_TEST_1226"] {
      let env = ProcessInfo.processInfo.environment
      func say(_ s: String) { print("TEST1226 " + s); fflush(stdout) }
      let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
        MainActor.assumeIsolated {
          guard let modal = NSApp.modalWindow, modal.alphaValue > 0 else { return }
          modal.alphaValue = 0
          func walk(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(walk) }
          let views = modal.contentView.map(walk) ?? []
          let buttons = views.compactMap { $0 as? NSButton }.filter { !$0.title.isEmpty }
          say("MODAL text=\(views.compactMap { ($0 as? NSTextField)?.stringValue }.filter { !$0.isEmpty }) buttons=\(buttons.map(\.title))")
          let wanted = env["EDITBETTER_TEST_1226_ANSWER"] ?? ""
          (buttons.first { $0.title == wanted } ?? buttons.first)?.performClick(nil)
        }
      }
      RunLoop.main.add(timer, forMode: .common)
      Task { @MainActor in
        for _ in 0..<240 where workspace.project.assets.isEmpty || workspace.package == nil { try? await Task.sleep(for: .milliseconds(250)) }
        try? await Task.sleep(for: .seconds(3))
        for a in workspace.project.assets { say("ASSET \(a.status) \(URL(fileURLWithPath: a.path).lastPathComponent) volume=\(a.identity.volumeUUIDString ?? "nil") proxyValid=\(a.proxy.map { ProxyPolicy.valid($0, asset: a) } ?? false)") }
        if let at = env["EDITBETTER_TEST_1226_AT"].flatMap(Double.init), let t = try? Time(Int64(at * 1000), 1000) {
          workspace.setPlayhead(t)
          say("MENU saveFrame enabled=\(workspace.menuEnabled(.saveFrame))")
          say("FRAME saved=\(await workspace.writeFrame(at: workspace.stillFrameTime ?? t, to: URL(fileURLWithPath: folder + "/frame.png"))) status=\(workspace.noticeState.text ?? "")")
        }
        if let id = env["EDITBETTER_TEST_1226_ITEM"].flatMap(UUID.init(uuidString:)) {
          workspace.selection = [id]; workspace.root.refresh()
          let stack = workspace.root.inspector.effectStack
          say("MENU \(stack.addMenuForTest)")
          for region in FaceRegionKind.allCases where region.modelOnly {
            let depth = workspace.editor.undoDepth
            stack.chooseRegionForTest(region)
            let effect = (try? Editor.current(workspace.project)).flatMap { TimelineAccess.item(id, in: $0) }?.effects.last
            let ok = await workspace.writeFrame(at: workspace.playhead, to: URL(fileURLWithPath: folder + "/mask-\(region.rawValue).png"))
            say("MASK \(region.rawValue) entry=\(effect?.name ?? "none") masks=\(effect?.masks?.masks.map(\.name) ?? []) steps=\(workspace.editor.undoDepth - depth) saved=\(ok) status=\(workspace.noticeState.text ?? "")")
            workspace.command(.undo)
          }
        }
        for turn in 0..<(env["EDITBETTER_TEST_1226_TURNS"].flatMap(Int.init) ?? 0) {
          guard let session = workspace.claudePanel?.session else { say("PANEL none"); break }
          let from = session.entries.count
          session.send("test \(turn)")
          for _ in 0..<160 where session.phase != .idle { try? await Task.sleep(for: .milliseconds(250)) }
          say("PANEL turn=\(turn) notices=\(session.entries.dropFirst(from).compactMap { if case .notice(let t) = $0 { return t }; return nil }) changes=\(session.entries.dropFirst(from).compactMap { if case .card(let c) = $0 { return c.changes }; return nil })")
        }
        say("done"); exit(0)
      }
    }
    // Lean test hook (12/11, hidden test runs only): EDITBETTER_TEST_SNAP="<out.png>" waits 25 s for the project, shows the
    // scopes (not remembered), sets the playhead (EDITBETTER_TEST_SNAP_AT seconds) and zoom (EDITBETTER_TEST_SNAP_ZOOM
    // points per frame, optional), waits for drawing, saves the whole window as a PNG, logs the scope and timeline frames
    // ("TESTSNAP"), and quits. Never set by Chris's launches.
    if let out = ProcessInfo.processInfo.environment["EDITBETTER_TEST_SNAP"] {
      let env = ProcessInfo.processInfo.environment
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: 25_000_000_000)
        workspace.root.scopes.isHidden = false
        workspace.root.needsLayout = true
        // EDITBETTER_TEST_SNAP_CAPTION="<page index>" or "none": the caption controls, with a caption picked or not.
        if let c = env["EDITBETTER_TEST_SNAP_CAPTION"] {
          workspace.selection = []
          workspace.root.inspector.captionEditor.forceMore = env["EDITBETTER_TEST_SNAP_MORE"] != nil
          workspace.root.captionLane.refresh(); workspace.root.captionLane.selectedPage = Int(c)
        }
        if let z = env["EDITBETTER_TEST_SNAP_ZOOM"].flatMap(Double.init) { workspace.fitMode = false; workspace.zoom = CGFloat(z) }
        if let at = env["EDITBETTER_TEST_SNAP_AT"].flatMap(Double.init), let t = try? Time(Int64(at * 1000), 1000) { workspace.setPlayhead(t) }
        workspace.root.refresh()
        try? await Task.sleep(nanoseconds: 6_000_000_000)
        workspace.refreshScope()
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        let view = workspace.root
        view.layoutSubtreeIfNeeded()
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
          view.cacheDisplay(in: view.bounds, to: rep)
          try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
        }
        func r(_ v: NSView) -> String { let f = v.convert(v.bounds, to: view); return "\(Int(f.minX)),\(Int(view.bounds.height - f.maxY)),\(Int(f.width)),\(Int(f.height))" }
        print("TESTSNAP done scopes=\(r(workspace.root.scopes)) timeline=\(r(workspace.root.timelineScroll)) size=\(Int(view.bounds.width))x\(Int(view.bounds.height)) flipped=\(view.isFlipped)"); fflush(stdout)
        exit(0)
      }
    }
    // Lean test hook (12/11, hidden test runs only): EDITBETTER_TEST_KEYBOX="<item>,<effect>,<x0>,<y0>,<x1>,<y1>" (picture
    // fractions, y down) waits 25 s, selects the item, arms the keyer eyedropper, and drags a box with real mouse events on
    // the viewer overlay; logs whether the box drew, the added-green count, whether the tool stayed on, and that Esc ends
    // it ("TESTKEYBOX"). Never set by Chris's launches.
    if let spec = ProcessInfo.processInfo.environment["EDITBETTER_TEST_KEYBOX"] {
      let f = spec.split(separator: ","), out = ProcessInfo.processInfo.environment["EDITBETTER_TEST_KEYBOX_PNG"]
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: 25_000_000_000)
        guard f.count == 6, let item = UUID(uuidString: String(f[0])), let effect = UUID(uuidString: String(f[1])),
          let x0 = Double(f[2]), let y0 = Double(f[3]), let x1 = Double(f[4]), let y1 = Double(f[5]) else { print("TESTKEYBOX bad spec"); exit(2) }
        @MainActor func extras() -> Int {
          guard let it = try? TimelineAccess.item(item, in: Editor.current(workspace.project)),
            let e = it.effects.first(where: { $0.id == effect }), case .keyer(let p) = e.payload else { return -1 }
          return p.extraKeys?.count ?? 0
        }
        workspace.selection = [item]
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let overlay = workspace.root.viewer.maskOverlay
        workspace.keyerArmPick(items: [item], effectID: effect)
        try? await Task.sleep(nanoseconds: 500_000_000)
        let pic = workspace.keyerViewerPictureRect
        @MainActor func viewer(_ fx: Double, _ fy: Double) -> CGPoint { CGPoint(x: pic.minX + pic.width * fx, y: pic.maxY - pic.height * fy) }
        @MainActor func event(_ type: NSEvent.EventType, _ p: CGPoint) -> NSEvent {
          NSEvent.mouseEvent(with: type, location: overlay.windowPointForTest(viewer: p), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: workspace.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        let before = extras(), armed = overlay.isPicking
        overlay.mouseDown(with: event(.leftMouseDown, viewer(x0, y0)))
        for k in 1...10 { overlay.mouseDragged(with: event(.leftMouseDragged, viewer(x0 + (x1 - x0) * Double(k) / 10, y0 + (y1 - y0) * Double(k) / 10))) }
        let drew = overlay.pickBoxShownForTest
        if let out, let rep = workspace.root.bitmapImageRepForCachingDisplay(in: workspace.root.bounds) {
          overlay.display(); workspace.root.cacheDisplay(in: workspace.root.bounds, to: rep)
          try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
        }
        overlay.mouseUp(with: event(.leftMouseUp, viewer(x1, y1)))
        try? await Task.sleep(nanoseconds: 12_000_000_000)
        let after = extras(), stillOn = overlay.isPicking
        overlay.cancelOperation(nil)
        print("TESTKEYBOX armed=\(armed) boxDrew=\(drew) extrasBefore=\(before) extrasAfter=\(after) stillOnAfterSample=\(stillOn) offAfterEsc=\(!overlay.isPicking)"); fflush(stdout)
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        exit(0)
      }
    }
    // Lean test hook (11/30, hidden test runs only): EDITBETTER_TEST_AUDIO="<out.f32>" waits 25 s for the project, logs every
    // sound piece's edges ("TESTAUDIO seg"), then reads the timeline's sound exactly as playback mixes it (clip-volume taps
    // included) into raw 48 kHz stereo float32. Measures the click at clip edges without ears. Never set by Chris's launches.
    if let out = ProcessInfo.processInfo.environment["EDITBETTER_TEST_AUDIO"] {
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: 25_000_000_000)
        func secs(_ t: Time) -> Double { Double(t.value) / Double(t.timescale) }
        if let plan = try? RenderPlan.make(workspace.project) {
          for s in plan.segments where !s.isHold && !s.audioTracks.isEmpty && s.components != .videoOnly {
            print(String(format: "TESTAUDIO seg start=%.6f end=%.6f src=%.6f lane=%d vol=%.1f ", secs(s.start), secs(s.start) + secs(s.duration), secs(s.sourceIn), s.lane, s.volumeDB) + "edges=\(s.envelope.ancestors.last.map { "\($0.audioFades?.fadeIn != nil)/\($0.audioFades?.fadeOut != nil)" } ?? "none") "
              + URL(fileURLWithPath: s.asset.path).lastPathComponent)
          }
        }
        if let stem = ProcessInfo.processInfo.environment["EDITBETTER_TEST_STEM"] {
          // Export's own sound path (the mixed WAV every export starts from), timed.
          do {
            let project = workspace.project, plan = try RenderPlan.make(project), t0 = Date()
            let timing = try ExportTiming(timeline: plan.duration, rate: project.settings.frameRate)
            try await StemRenderer.write(project: project, selection: .all, channels: 2, timing: timing, to: URL(fileURLWithPath: stem))
            print(String(format: "TESTAUDIO stem seconds=%.2f", Date().timeIntervalSince(t0)))
          } catch { print("TESTAUDIO stem failed \(error)") }
        }
        guard let item = workspace.currentSession.player.currentItem else { print("TESTAUDIO no item"); exit(3) }
        let mix = item.audioMix; item.audioMix = nil  // a tap serves one consumer at a time
        do {
          let tracks = try await item.asset.loadTracks(withMediaType: .audio)
          let reader = try AVAssetReader(asset: item.asset)
          let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
          output.audioMix = ProcessInfo.processInfo.environment["EDITBETTER_TEST_NOMIX"] == "1" ? nil : mix
          for t in tracks { for g in t.segments where !g.isEmpty { print(String(format: "TESTAUDIO track=%d at=%.6f dur=%.6f src=%.6f", t.trackID,
            g.timeMapping.target.start.seconds, g.timeMapping.target.duration.seconds, g.timeMapping.source.start.seconds)) } }
          reader.add(output)
          guard reader.startReading() else { throw reader.error ?? EditError.invalid("read") }
          FileManager.default.createFile(atPath: out, contents: nil)
          let file = try FileHandle(forWritingTo: URL(fileURLWithPath: out))
          while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var length = 0, pointer: UnsafeMutablePointer<CChar>?
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer)
            if let pointer { file.write(Data(bytes: pointer, count: length)) }
          }
          try file.close()
          print("TESTAUDIO done status=\(reader.status.rawValue) err=\(reader.error.map { "\($0)" } ?? "-")")
        } catch { print("TESTAUDIO failed \(error)") }
        fflush(stdout); exit(0)
      }
    }
    // Lean test hook (12/19, hidden test runs only): EDITBETTER_TEST_FIRSTRUN="<movie file>" walks a first run the way a new
    // person would meet it. With EDITBETTER_TEST_FIRSTRUN_LIBRARY="<folder>" it makes a library there (what the Choose
    // Library box does), makes a project, imports the file, puts it on the timeline, exports an MP4 to
    // EDITBETTER_TEST_FIRSTRUN_OUT, saves a picture of the window to EDITBETTER_TEST_FIRSTRUN_PNG, and logs where the app
    // looks for its optional helpers ("TESTFIRSTRUN" lines). EDITBETTER_TEST_FIRSTRUN=info only prints those lines.
    // Never set by normal launches.
    let firstRun = ProcessInfo.processInfo.environment["EDITBETTER_TEST_FIRSTRUN"]
    workspace.restoreLibrary(showChooser: options.snapshot == nil && options.liveCapture == nil && firstRun == nil)
    if let media = firstRun {
      Task { @MainActor in
        let env = ProcessInfo.processInfo.environment
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        do {
          print("TESTFIRSTRUN home=\(NSHomeDirectory()) libraryAtLaunch=\(LibraryLocator.shared.location?.path ?? "none")")
          if let path = env["EDITBETTER_TEST_FIRSTRUN_LIBRARY"] {
            // A first run means settings with no library in them. If these settings already name one, they are someone's
            // real settings (the fresh home did not take), so stop before anything is written.
            guard UserDefaults.standard.string(forKey: "EditBetterLibrary") == nil, LibraryLocator.shared.location == nil else {
              print("TESTFIRSTRUN REFUSED these settings already have a library; launch with a fresh home (CFFIXED_USER_HOME)"); fflush(stdout); exit(2)
            }
            let root = URL(fileURLWithPath: path)
            _ = try LibraryLocator.create(at: root)
            try LibraryLocator.shared.choose(root)
          }
          print("TESTFIRSTRUN library=\(LibraryLocator.shared.location?.path ?? "none")")
          print("TESTFIRSTRUN soundFolders=\(SoundCatalogue.folders) lutFolders=\(LUTCatalogue.folders)")
          print("TESTFIRSTRUN claude=\(ClaudeSession.claudePath ?? "not found") panelHome=\((try? ClaudeSession.homeFolder.path) ?? "unavailable")")
          let settings = TranscriptionSettings.current(library: LibraryLocator.shared.location)
          print("TESTFIRSTRUN captions whisperx=\(settings.executable) there=\(FileManager.default.isExecutableFile(atPath: settings.executable)) mlx=\(settings.mlxExecutable) there=\(FileManager.default.isExecutableFile(atPath: settings.mlxExecutable)) turboModel=\(settings.turboModelPath ?? "none") vocabulary=\(settings.vocabulary)")
          var ownModels = "ok"
          do { try TeethModels.verify(directory: TeethModels.directory) } catch { ownModels = "FAILED \(error)" }
          print("TESTFIRSTRUN faceModels own=\(ownModels) finalCut=\(FinalCutTeeth.available)")
          // "info" stops here: it only reports where this copy looks, under whatever settings it was launched with.
          // The rest makes a project, so it runs only in the library this test made itself.
          guard media != "info", env["EDITBETTER_TEST_FIRSTRUN_LIBRARY"] != nil else {
            print("TESTFIRSTRUN done (info only)"); fflush(stdout); TeethPredictionLifetime.prepareForExit(); exit(0)
          }
          let project = Project(name: "First Run")
          let destination = try LibraryProjects.create(project)
          try workspace.configure(project, package: destination)
          print("TESTFIRSTRUN project=\(destination.path)")
          let asset = try await workspace.importMediaFile(URL(fileURLWithPath: media), source: .external)
          let end = workspace.dropAsset(asset.id, at: .zero, lane: 0)
          workspace.autosave()
          let clips = (try? TimelineLayout.make(workspace.project, zoom: 1, size: .zero).clips.count) ?? -1
          print("TESTFIRSTRUN imported=\(URL(fileURLWithPath: asset.path).lastPathComponent) media=\(workspace.project.assets.count) clips=\(clips) timelineEnd=\(end.map { String(format: "%.2f", $0.cmTime.seconds) } ?? "-")")
          try? await Task.sleep(nanoseconds: 4_000_000_000)
          if let out = env["EDITBETTER_TEST_FIRSTRUN_PNG"], let rep = workspace.root.bitmapImageRepForCachingDisplay(in: workspace.root.bounds) {
            workspace.root.cacheDisplay(in: workspace.root.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
          }
          if let out = env["EDITBETTER_TEST_FIRSTRUN_OUT"] {
            let snapshot = workspace.project
            var options = try ExportOptions.share(project: snapshot, container: .mp4, codec: .h264, quality: .medium, voice: false, sfx: false)
            options.replaceExisting = true
            let resources = RenderResources.capture(snapshot, package: workspace.package)
            let result = try await Exporter.export(project: snapshot, to: URL(fileURLWithPath: out), options: options, resources: resources)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: result.movie.path)[.size] as? Int) ?? 0
            print("TESTFIRSTRUN exported=\(result.movie.path) bytes=\(bytes ?? 0)")
          }
        } catch { print("TESTFIRSTRUN FAILED \(error)") }
        print("TESTFIRSTRUN done"); fflush(stdout)
        TeethPredictionLifetime.prepareForExit(); exit(0)
      }
    }
    if options.snapshot == nil && options.liveCapture == nil { SoundCatalogue.warm() }  // L3c hook 2: scan Sound Folders once at launch (real windows only; checks never scan Chris's drive)
    if let output = options.snapshot, let path = options.project {
      Task {
        do {
          await workspace.openProject(path, unattended: true)
          guard workspace.package == path else {
            throw EditError.invalid("Unattended project open failed")
          }
          try await workspace.snapshot(to: output)
          NSApp.terminate(nil)
        } catch {
          FileHandle.standardError.write(Data("SNAPSHOT FAILED: \(error)\n".utf8))
          TeethPredictionLifetime.prepareForExit();exit(1)
        }
      }
      return
    }
    workspace.skimStatsEnabled = options.skimStats
    setupMenu()
    quitMonitor=NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [weak self] event in
      if event.modifierFlags.contains(.command),event.charactersIgnoringModifiers?.lowercased() == "q" {
        self?.requestQuit(nil);return nil
      }
      return event
    }
    if !restoreWindowFrame() { workspace.window.center() }
    watchWindowFrame()
    // Lean test hook (12/12, hidden test runs only): EDITBETTER_TEST_MATCH=1 waits 25 s for the project, selects clip A,
    // runs Match Color… the way the Clip menu does, moves the playhead onto clip B with an empty-timeline click, clicks
    // the viewer picture, and prints what the app shows at each step ("TESTMATCH"). Never set by Chris's launches.
    if let matchSpec = ProcessInfo.processInfo.environment["EDITBETTER_TEST_MATCH"] {
      Task { @MainActor in
        let settle = UInt64(ProcessInfo.processInfo.environment["EDITBETTER_TEST_MATCH_WAIT"] ?? "") ?? 25   // seconds before the first step (face reads)
        try? await Task.sleep(nanoseconds: settle * 1_000_000_000)
        let w = self.workspace!, tl = w.root.timeline, overlay = w.root.viewer.faceOverlay
        guard let g = tl.geometry, g.clips.count >= 2 else { print("TESTMATCH no clips"); TeethPredictionLifetime.prepareForExit(); exit(2) }
        // "bookends…" = change the LAST clip of the main row to match the FIRST (Chris's 12/12 case); "…clip" = pick by
        // clicking the reference clip in the timeline instead of the picture.
        let rows = Dictionary(grouping: g.clips, by: { Int($0.rect.minY) })
        let mainRow = (rows.values.max { $0.count < $1.count } ?? g.clips).sorted { $0.rect.minX < $1.rect.minX }
        let bookends = matchSpec.contains("bookends"), byClip = matchSpec.contains("clip")
        let a = bookends ? mainRow[mainRow.count - 1] : g.clips[0], b = bookends ? mainRow[0] : g.clips[1]
        @MainActor func mouse(_ type: NSEvent.EventType, _ windowPoint: NSPoint) -> NSEvent {
          NSEvent.mouseEvent(with: type, location: windowPoint, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: w.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        @MainActor func timelineClick(_ p: CGPoint) { let q = tl.convert(p, to: nil); tl.mouseDown(with: mouse(.leftMouseDown, q)); tl.mouseUp(with: mouse(.leftMouseUp, q)) }
        @MainActor func matches() -> Int {
          guard let seq = try? Editor.current(w.project), let item = TimelineAccess.item(a.id, in: seq) else { return -1 }
          return item.effects.filter { if case .matchColor = $0.payload { return true }; return false }.count
        }
        @MainActor func stats() -> String {
          guard let seq = try? Editor.current(w.project), let item = TimelineAccess.item(a.id, in: seq) else { return "-" }
          for e in item.effects { if case .matchColor(let m) = e.payload { return "ref=\(m.reference.label) source=\(m.source.mean.map { ($0 * 1000).rounded() / 1000 }) target=\(m.target.mean.map { ($0 * 1000).rounded() / 1000 }) light=\(m.light) color=\(m.color) mix=\(m.mix) stack=\(item.effects.map { $0.payload.kind })" } }
          return "no match entry; stack=\(item.effects.map { $0.payload.kind })"
        }
        @MainActor func show(_ tag: String) {
          print("TESTMATCH \(tag) selected=\(w.selection.count) selA=\(w.selection.contains(a.id)) armedHost=\(w.faceArmedPick != nil) armedOverlay=\(overlay.armedMode != nil) status=\(w.noticeState.text ?? "-") matchOnA=\(matches()) playhead=\(MotionTime.seconds(w.playhead)) readOnly=\(!w.mutationsAllowed) busy=\(w.commandBusyReason ?? "-") scopeRegion=\(ScopeRegionStore.shared.enabled)"); fflush(stdout)
        }
        show("start")
        timelineClick(CGPoint(x: a.rect.midX, y: a.rect.minY + 8)); show("select-A")
        w.command(.matchColor, origin: .menu); show("menu-match-color")
        print("TESTMATCH badge-on-picture=\(overlay.badgeRect() != nil)")
        if let out = ProcessInfo.processInfo.environment["EDITBETTER_TEST_MATCH_PNG"], let rep = w.root.bitmapImageRepForCachingDisplay(in: w.root.bounds) {
          w.root.cacheDisplay(in: w.root.bounds, to: rep)
          try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
        }
        var empty = CGPoint(x: b.rect.midX, y: 4)
        for y in stride(from: CGFloat(4), to: tl.bounds.height, by: 6) {
          if case .empty = g.hit(CGPoint(x: b.rect.midX, y: y), tool: w.tool) { empty = CGPoint(x: b.rect.midX, y: y); break }
        }
        timelineClick(empty); show("moved-playhead-to-B")
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        show("after-4s")
        let pic = w.keyerViewerPictureRect
        let viewerPoint = CGPoint(x: pic.midX, y: pic.midY)
        let windowPoint = w.root.viewer.convert(viewerPoint, to: nil)
        let hit = w.root.viewer.hitTest(w.root.viewer.superview?.convert(windowPoint, from: nil) ?? windowPoint)
        print("TESTMATCH viewer-hit=\(hit.map { String(describing: type(of: $0)) } ?? "nil") picture=\(pic)")
        if byClip {
          timelineClick(CGPoint(x: b.rect.minX + 20, y: b.rect.minY + 8)); show("clicked-reference-CLIP")
        } else {
          overlay.mouseDown(with: mouse(.leftMouseDown, windowPoint)); overlay.mouseUp(with: mouse(.leftMouseUp, windowPoint)); show("clicked-viewer")
        }
        print("TESTMATCH badge-after-click=\(overlay.badgeRect() != nil)")
        for i in 1...150 {
          try? await Task.sleep(nanoseconds: 2_000_000_000)
          if i <= 3 || i % 10 == 0 { show("wait-\(i * 2)s") }
          if matches() > 0 || (i > 3 && w.commandBusyReason == nil) { show("settled-\(i * 2)s"); break }
        }
        print("TESTMATCH result \(stats())")
        TeethPredictionLifetime.prepareForExit(); exit(0)
      }
    }
    // Lean test hook (12/19, hidden test runs only): EDITBETTER_TEST_LUTMENU=1 selects the first clip, waits for the LUT
    // sweep to finish, prints the Custom LUT menu as "TESTLUT" lines and quits.
    if ProcessInfo.processInfo.environment["EDITBETTER_TEST_LUTMENU"] == "1" {
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: 20_000_000_000)
        let w = self.workspace!, tl = w.root.timeline
        if let g = tl.geometry, let a = g.clips.first {
          let p = CGPoint(x: a.rect.midX, y: a.rect.minY + 8)
          func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: tl.convert(p, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
              windowNumber: w.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
          }
          tl.mouseDown(with: event(.leftMouseDown)); tl.mouseUp(with: event(.leftMouseUp))
          w.root.layoutSubtreeIfNeeded()
        } else { print("TESTLUT no clips on the timeline") }
        // The same LUT list the real "Custom LUT…" menu uses. The Mac-wide sweep lands after the folder scan, so wait
        // until the list has stopped growing for 8 s (120 s at most).
        let section = w.root.inspector.editors.lut
        _ = section.menuTextForTests(selection: w.selection)
        var last = -1, steady = 0
        for _ in 0..<120 where steady < 8 {
          try? await Task.sleep(nanoseconds: 1_000_000_000)
          let count = section.catalogueForChecks.entries.count
          steady = count == last ? steady + 1 : 0; last = count
        }
        let groups = Dictionary(grouping: section.catalogueForChecks.entries, by: { $0.group ?? "folder" }).mapValues(\.count)
        print("TESTLUT selected=\(w.selection.count) scanFinished=\(section.scanFinishedForTests) entries=\(last) byGroup=\(groups) folders=\(LUTCatalogue.folders)")
        for line in section.menuTextForTests(selection: w.selection) { print("TESTLUT | " + line) }
        fflush(stdout); TeethPredictionLifetime.prepareForExit(); exit(0)
      }
    }
    // Lean test hook (12/12, hidden test runs only): EDITBETTER_TEST_MOTIONROW=1 selects the first clip, presses Up / Down
    // in the Rotation box, changes Scale and a Crop edge, clicks each row's reset arrow, prints "TESTROW" lines and quits.
    if ProcessInfo.processInfo.environment["EDITBETTER_TEST_MOTIONROW"] == "1" {
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: 25_000_000_000)
        let w = self.workspace!, tl = w.root.timeline
        guard let g = tl.geometry, let a = g.clips.first else { print("TESTROW no clips"); TeethPredictionLifetime.prepareForExit(); exit(2) }
        @MainActor func event(_ type: NSEvent.EventType, _ p: CGPoint) -> NSEvent {
          NSEvent.mouseEvent(with: type, location: tl.convert(p, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: w.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        let onA = CGPoint(x: a.rect.midX, y: a.rect.minY + 8)
        tl.mouseDown(with: event(.leftMouseDown, onA)); tl.mouseUp(with: event(.leftMouseUp, onA))
        w.root.layoutSubtreeIfNeeded()
        var found: VideoInspectorSection?
        func search(_ v: NSView) { if let s = v as? VideoInspectorSection { found = s; return }; for c in v.subviews where found == nil { search(c) } }
        search(w.root)
        guard let section = found else { print("TESTROW no inspector section"); TeethPredictionLifetime.prepareForExit(); exit(2) }
        @MainActor func stored() -> String {
          guard let seq = try? Editor.current(w.project), let item = TimelineAccess.item(a.id, in: seq) else { return "-" }
          let t = MotionModel.state(of: item).transform
          return "rotation=\(t.rotation) scale=\(t.scaleX),\(t.scaleY) position=\(t.x),\(t.y) crop=\(t.cropLeft),\(t.cropRight),\(t.cropTop),\(t.cropBottom)"
        }
        @MainActor func show(_ tag: String) {
          section.layoutSubtreeIfNeeded()
          let boxes = ["rotation", "scale.all", "crop.left"].map { "\($0)=[\(section.field($0)?.stringValue ?? "?")]" }.joined(separator: " ")
          let resets = ["position", "rotation", "scale.all", "scale.x", "crop.left", "opacity"].map { "\($0):\(section.resetButton($0)?.isEnabled == true ? "on" : "off")" }.joined(separator: " ")
          print("TESTROW \(tag) selected=\(w.selection.count) rev=\(w.editor.revision) \(stored()) boxes \(boxes) resets \(resets) status=\(w.noticeState.text ?? "-")"); fflush(stdout)
        }
        show("start")
        guard let rotation = section.field("rotation") else { print("TESTROW no rotation box"); TeethPredictionLifetime.prepareForExit(); exit(2) }
        w.window.makeFirstResponder(rotation)
        guard let editor = rotation.currentEditor() as? NSTextView else { print("TESTROW rotation box would not open"); TeethPredictionLifetime.prepareForExit(); exit(2) }
        for i in 1...3 { _ = section.control(rotation, textView: editor, doCommandBy: #selector(NSResponder.moveUp(_:))); show("up-\(i)") }
        _ = section.control(rotation, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))); show("down-1")
        section.nudge(rotation, textView: editor, by: 0.1); show("option-up(+0.1)")
        section.nudge(rotation, textView: editor, by: -10); show("shift-down(-10)")
        print("TESTROW still-typing=\(rotation.currentEditor() != nil)")
        _ = section.control(rotation, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))); show("return")
        _ = w.motionSetValue("scale.all", display: 123); _ = w.motionSetValue("crop.left", display: 40); _ = w.motionSetValue("position.x", display: 55)
        section.refresh(); show("set-scale-crop-position")
        let frames = ["rotation", "scale.all", "position"].map { name -> String in
          let r = section.resetButton(name)?.frame ?? .zero, k = section.keyButton(name)?.frame ?? .zero, f = section.field(name == "position" ? "position.y" : name)
          let box = f.map { $0.convert($0.bounds, to: section) } ?? .zero
          return "\(name): box=\(Int(box.minX))..\(Int(box.maxX)) key=\(Int(k.minX))..\(Int(k.maxX)) reset=\(Int(r.minX))..\(Int(r.maxX)) hidden=\(section.resetButton(name)?.isHidden == true)"
        }
        print("TESTROW frames width=\(Int(section.bounds.width)) \(frames.joined(separator: " | "))")
        if let out = ProcessInfo.processInfo.environment["EDITBETTER_TEST_MOTIONROW_PNG"], let rep = w.root.bitmapImageRepForCachingDisplay(in: w.root.bounds) {
          w.root.cacheDisplay(in: w.root.bounds, to: rep)
          try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
        }
        for name in ["rotation", "scale.all", "crop.left", "position"] { section.resetButton(name)?.performClick(nil); show("reset-\(name)") }
        TeethPredictionLifetime.prepareForExit(); exit(0)
      }
    }
    // Lean test hook (12/12, hidden test runs only): EDITBETTER_TEST_SELECT=1 waits 25 s for the project, then clicks
    // clip A, empty timeline, clip B, empty again, draws a box over nothing, clicks A, presses Shift-Command-A; prints
    // the selection after each ("TESTSELECT") and quits. Never set by Chris's launches.
    if ProcessInfo.processInfo.environment["EDITBETTER_TEST_SELECT"] == "1" {
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: 25_000_000_000)
        let w = self.workspace!, tl = w.root.timeline
        guard let g = tl.geometry, g.clips.count >= 2 else { print("TESTSELECT no clips"); TeethPredictionLifetime.prepareForExit(); exit(2) }
        let a = g.clips[0], b = g.clips[1]
        @MainActor func event(_ type: NSEvent.EventType, _ p: CGPoint) -> NSEvent {
          NSEvent.mouseEvent(with: type, location: tl.convert(p, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: w.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        @MainActor func click(_ p: CGPoint) { tl.mouseDown(with: event(.leftMouseDown, p)); tl.mouseUp(with: event(.leftMouseUp, p)) }
        @MainActor func show(_ tag: String) {
          print("TESTSELECT \(tag) count=\(w.selection.count) A=\(w.selection.contains(a.id)) B=\(w.selection.contains(b.id)) playhead=\(MotionTime.seconds(w.playhead))"); fflush(stdout)
        }
        let onA = CGPoint(x: a.rect.midX, y: a.rect.minY + 8), onB = CGPoint(x: b.rect.midX, y: b.rect.minY + 8)
        var empty = CGPoint(x: b.rect.midX, y: 4)
        for y in stride(from: CGFloat(4), to: tl.bounds.height, by: 6) {
          if case .empty = g.hit(CGPoint(x: b.rect.midX, y: y), tool: w.tool) { empty = CGPoint(x: b.rect.midX, y: y); break }
        }
        print("TESTSELECT setup clips=\(g.clips.count) emptyHit=\(g.hit(empty, tool: w.tool)) readOnly=\(!w.mutationsAllowed)")
        show("start")
        click(onA); show("click-clip-A")
        click(empty); show("click-empty")
        click(onB); show("click-clip-B")
        click(empty); show("click-empty-again")
        tl.mouseDown(with: event(.leftMouseDown, empty))
        tl.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: empty.x + 3, y: empty.y)))
        tl.mouseUp(with: event(.leftMouseUp, CGPoint(x: empty.x + 3, y: empty.y))); show("shaky-click-3pt")
        click(onA); show("click-clip-A")
        let keyEvent = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: w.window.windowNumber, context: nil, characters: "A", charactersIgnoringModifiers: "A", isARepeat: false, keyCode: 0)!
        _ = w.key(keyEvent, down: true); show("shift-command-A")
        TeethPredictionLifetime.prepareForExit(); exit(0)
      }
    }
    // Lean test hook (12/12, hidden test runs only): EDITBETTER_TEST_LAYOUT="WxH" prints the window and pane widths,
    // resizes the window to WxH, prints again, remembers the frame and quits. Never set by Chris's launches.
    if let spec = ProcessInfo.processInfo.environment["EDITBETTER_TEST_LAYOUT"] {
      Task { @MainActor in
        @MainActor func report(_ tag: String) {
          let root = self.workspace.root
          root.layoutSubtreeIfNeeded()
          let f = self.workspace.window.frame
          print("TESTLAYOUT \(tag) window=\(Int(f.width))x\(Int(f.height)) browser=\(root.browserScroll.frame.width) scope=\(root.scopes.frame.width) viewer=\(root.viewer.frame.width) inspector=\(root.inspector.frame.width)")
          fflush(stdout)
        }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        report("launch")
        let parts = spec.lowercased().split(separator: "x").compactMap { Double($0) }
        if parts.count == 2 {
          var f = self.workspace.window.frame
          f.size = CGSize(width: parts[0], height: parts[1])
          self.workspace.window.setFrame(f, display: true)
          try? await Task.sleep(nanoseconds: 1_000_000_000)
          report("resized")
        }
        self.rememberWindowFrame()
        TeethPredictionLifetime.prepareForExit(); exit(0)
      }
    }
    if options.liveCapture != nil || background {
      CaptureWindowPolicy.orderBehind(workspace.window)
      workspace.window.makeKey()
    } else {
      CaptureWindowPolicy.orderFront(workspace.window, key: true)
      NSApp.activate(ignoringOtherApps: true)
    }
    workspace.restoreInitialFocus()
    if let output = options.liveCapture, let path = options.project {
      let captureStart = ContinuousClock.now
      Task {
        do {
          try await Task.sleep(for: .milliseconds(50))
          CaptureWindowPolicy.receipt("startup", workspace: workspace)
          await workspace.openProject(path, unattended: true)
          guard workspace.package == path else {
            throw EditError.invalid("Unattended project open failed")
          }
          try await workspace.liveCapture(to: output)
          // Capture proof and receipts are complete; dismiss capture-only surfaces before quitting.
          if let sheet = workspace.window.attachedSheet {
            workspace.window.endSheet(sheet)
            sheet.orderOut(nil)
          }
          workspace.root.appearanceWindow?.orderOut(nil)
          atexit_b {
            print("LIVE CAPTURE EXIT after=\(captureStart.duration(to: .now)) from live-capture start")
            fflush(nil)
          }
          NSApp.terminate(nil)
        } catch {
          FileHandle.standardError.write(Data("LIVE CAPTURE FAILED: \(error)\n".utf8))
          TeethPredictionLifetime.prepareForExit();exit(1)
        }
      }
      return
    }
    if let requested = pendingFinderURLs.last {
      pendingFinderURLs = []
      Task { await workspace.openProject(requested) }
    } else if let path = options.project {
      Task { await workspace.openProject(path) }
    } else if UserDefaults.standard.object(forKey: "ReopenLastProject") as? Bool ?? true,
      LibraryAvailability.shared.available,
      let recent = LibraryLocator.shared.recents.first,
      let url = try? LibraryLocator.shared.resolve(recent),
      FileManager.default.fileExists(atPath: url.appendingPathComponent("project.json").path) {
      Task { await workspace.openProject(url) }
    }
  }
  func setupMenu() {
    let menu = NSMenu()
    NSApp.mainMenu = menu
    func section(_ title: String) -> NSMenu {
      let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
      let child = NSMenu()
      item.submenu = child
      menu.addItem(item)
      return child
    }
    let app = section("Edit Better")
    app.addItem(
      withTitle: "Quit Edit Better", action: #selector(requestQuit(_:)),
      keyEquivalent: "q")
    app.items.last?.target = self
    let file = section("File")
    for (title, key, command) in [
      ("New Project…", "n", EditorCommand.newProject), ("Open…", "o", .openProject),
      ("Import Media…", "i", .importMedia), ("Save", "s", .save),
      ("Export…", "e", .export), ("Save Frame as PNG…", "", .saveFrame), ("Export XML…", "", .exportXML),
      ("Open from Backup…", "", .openBackup), ("Delete Generated Files…", "", .deleteGenerated),
      ("Duplicate Project…", "", .duplicateProject), ("Snapshot Project", "", .snapshotProject),
      ("Reload Project", "", .reloadProject), ("Save a copy…", "", .saveCopy), ("Take over project", "", .takeOver), ("Remove from Recents…", "", .removeRecent),
    ] {
      let item = file.addItem(
        withTitle: title, action: #selector(menuCommand(_:)), keyEquivalent: key)
      item.target = self
      item.representedObject = command.rawValue
    }
    let save = file.addItem(withTitle: "Save As…", action: #selector(saveAs), keyEquivalent: "")
    save.target = self
    let relink = file.addItem(
      withTitle: "Relink Media…", action: #selector(relinkMedia), keyEquivalent: "")
    relink.target = self
    let settings = file.addItem(
      withTitle: "Project Settings…", action: #selector(projectSettings), keyEquivalent: ",")
    settings.target = self
    settings.keyEquivalentModifierMask = [.command, .shift]
    let library = file.addItem(
      withTitle: "Library Location…", action: #selector(libraryLocation), keyEquivalent: "")
    library.target = self
    let recent = file.addItem(withTitle: "Recent Projects", action: nil, keyEquivalent: "")
    recent.submenu = NSMenu()
    recentMenu = recent.submenu
    recentMenu?.delegate = self
    // WO-02a menu block: intentionally separate from backend/copy-paste menus.
    let clip = section("Clip")
    for (title, action) in [("Add Color Wheels", #selector(addColorWheels)), ("Add Hue/Saturation Curves", #selector(addHueSatCurves)), ("Add Color Curves", #selector(addColorCurves)), ("Add Custom LUT…", #selector(addCustomLUT)), ("Remove Custom LUT", #selector(removeCustomLUT)), ("Break Apart and Discard Treatment…", #selector(discardCompoundLUT))] {
      let item = clip.addItem(withTitle:title, action:action, keyEquivalent:""); item.target = self
    }
    // WO10-P2: Clip ▸ Retime (REF §2a's items; the Slow/Fast values are Edit Better's choice). Each item is an EditorCommand
    // (menuCommand → Workspace.retimeCommand); validateMenuItem asks Workspace.retimeMenuState.
    clip.addItem(.separator())
    let retimeItem = clip.addItem(withTitle: "Retime", action: nil, keyEquivalent: "")
    let retime = NSMenu(title: "Retime")
    retimeItem.submenu = retime
    func retimeEntry(_ menu: NSMenu, _ command: EditorCommand, _ key: String = "", _ mask: NSEvent.ModifierFlags = []) {
      let item = menu.addItem(withTitle: RetimeCommands.title(command), action: #selector(menuCommand(_:)), keyEquivalent: key)
      item.target = self; item.representedObject = command.rawValue; item.keyEquivalentModifierMask = mask
    }
    for (title, commands) in [("Slow", RetimeCommands.slow), ("Fast", RetimeCommands.fast)] {
      let sub = NSMenu(title: title)
      retime.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = sub
      for command in commands { retimeEntry(sub, command) }
    }
    retimeEntry(retime, .retimeNormal, "n", [.shift])
    retimeEntry(retime, .retimeHold, "h", [.shift])
    retimeEntry(retime, .retimeCustom, "r", [.control, .option])
    retime.addItem(.separator())
    retimeEntry(retime, .resetSpeed, "r", [.option, .command])
    retime.addItem(.separator())
    retimeEntry(retime, .togglePreservePitch)
    // WO10-P4: Clip ▸ Render Selection ^R / Render All ^⇧R (menuCommand → Workspace.renderCommand; validateMenuItem asks
    // Workspace.renderMenuEnabled: greyed with nothing selected, inside an opened compound, without a library, during a delete).
    for (title, command, mask) in [("Render Selection", EditorCommand.renderSelection, NSEvent.ModifierFlags.control), ("Render All", .renderAll, [.control, .shift])] {
      let item = clip.addItem(withTitle: title, action: #selector(menuCommand(_:)), keyEquivalent: "r")
      item.target = self; item.representedObject = command.rawValue; item.keyEquivalentModifierMask = mask
    }
    // WO-07 L2-A (IN-01): the keyer and masks for the selected clips ("keyer:<action>").
    clip.addItem(.separator())
    for action in KeyerMenuAction.allCases {
      let item = clip.addItem(withTitle: action.title, action: #selector(keyerMenu(_:)), keyEquivalent: "")
      item.target = self; item.representedObject = "keyer:" + action.rawValue
    }
    // WO-05 lane 2 (VI-05): Clip ▸ Moves (the same items as the inspector's Moves popup, rebuilt on
    // open so saved moves are current), Save as My Move…, and the keyframe commands.
    clip.addItem(.separator())
    let movesItem = clip.addItem(withTitle: "Moves", action: nil, keyEquivalent: "")
    let movesMenu = NSMenu(title: "Moves")
    movesMenu.delegate = workspace.movesMenu
    movesItem.submenu = movesMenu
    let saveMove = clip.addItem(withTitle: "Save as My Move…", action: #selector(saveMyMove), keyEquivalent: "")
    saveMove.target = self
    for (title, key, command) in [("Add/Remove Keyframe", "k", EditorCommand.toggleKeyframe), ("Previous Keyframe", ";", .previousKeyframe), ("Next Keyframe", "'", .nextKeyframe)] {
      let item = clip.addItem(withTitle: title, action: #selector(menuCommand(_:)), keyEquivalent: key)
      item.target = self; item.representedObject = command.rawValue; item.keyEquivalentModifierMask = [.option]
    }
    // WO-09 L4a: the face items (the rule table in Workspace+FaceColorMenu decides when each is available). L4b: Remove
    // Blemish, Smooth Skin, Match Color…, Balance after Brighten Eyes, before Save as LUT….
    for command in FaceColorMenu.clipCommands {
      let item = clip.addItem(withTitle: FaceColorMenu.title(command), action: #selector(menuCommand(_:)), keyEquivalent: "")
      item.target = self; item.representedObject = command.rawValue
    }
    let pip = clip.addItem(withTitle: "Picture in Picture", action: #selector(pictureInPicture), keyEquivalent: "")
    pip.target = self
    let split = clip.addItem(withTitle: "Split Layout", action: #selector(splitLayout), keyEquivalent: "")
    split.target = self
    // WO-08 H10 (S0-B): the step-3 menu items. Each lane's own file says when its item is available and does it.
    clip.addItem(.separator())
    for (title, action) in [("Transcribe", "transcribe"), ("Add Captions", "addCaptions")] {
      let item = clip.addItem(withTitle: title, action: #selector(stepThreeMenu(_:)), keyEquivalent: ""); item.target = self; item.representedObject = "s3:" + action
    }
    let captionsItem = clip.addItem(withTitle: "Captions", action: nil, keyEquivalent: "")
    let captionsMenu = NSMenu(title: "Captions"); captionsItem.submenu = captionsMenu
    for (title, action) in [("On", "captionsOn"), ("Off", "captionsOff"), ("Automatic", "captionsAutomatic")] {
      let item = captionsMenu.addItem(withTitle: title, action: #selector(stepThreeMenu(_:)), keyEquivalent: ""); item.target = self; item.representedObject = "s3:" + action
    }
    let myTitles = clip.addItem(withTitle: "Save to My Titles…", action: #selector(stepThreeMenu(_:)), keyEquivalent: "")
    myTitles.target = self; myTitles.representedObject = "s3:saveToMyTitles"
    let addList = clip.addItem(withTitle: "Add a List…", action: #selector(stepThreeMenu(_:)), keyEquivalent: ""); addList.target = self; addList.representedObject = "s3:addList"
    let preferences = app.addItem(withTitle:"LUT Folders…",action:#selector(lutFolders),keyEquivalent:"")
    preferences.target = self
    for (title, action) in [("Sound Folders…", "soundFolders"), ("Captions Vocabulary…", "captionsVocabulary")] {
      let item = app.addItem(withTitle: title, action: #selector(stepThreeMenu(_:)), keyEquivalent: ""); item.target = self; item.representedObject = "s3:" + action
    }
    let drive = app.addItem(withTitle: "Let Claude Drive Edit Better", action: #selector(toggleClaudeCommands(_:)), keyEquivalent: "")
    drive.target = self
    drive.state = UserDefaults.standard.bool(forKey: "EditBetterClaudeCommands") ? .on : .off
    let edit = section("Edit")
    for (title, key, command, flags) in [
      ("Copy", "c", EditorCommand.copy, NSEvent.ModifierFlags.command),
      ("Cut", "x", .cut, .command), ("Paste", "v", .paste, .command),
      ("Paste as Connected", "v", .pasteConnected, [.command, .shift]),
      ("Undo", "z", .undo, .command),
      ("Redo", "z", .redo, [.command, .shift]), ("New Compound Clip", "g", .compound, .option),
      ("Break Apart Clip Items", "g", .breakApart, [.command, .shift]),
    ] {
      let item = edit.addItem(
        withTitle: title, action: #selector(menuCommand(_:)), keyEquivalent: key)
      item.target = self
      item.representedObject = command.rawValue
      item.keyEquivalentModifierMask = flags
    }
    // INSGAP: Edit > Insert Generator > Gap (Option-W, bound in Commands.swift), like Final Cut.
    let insertGeneratorItem = edit.addItem(withTitle: "Insert Generator", action: nil, keyEquivalent: "")
    let insertGeneratorMenu = NSMenu(title: "Insert Generator"); insertGeneratorMenu.autoenablesItems = true
    let gap = insertGeneratorMenu.addItem(withTitle: "Gap", action: #selector(menuCommand(_:)), keyEquivalent: "w")
    gap.target = self; gap.representedObject = EditorCommand.insertGap.rawValue
    gap.keyEquivalentModifierMask = [.option]
    insertGeneratorItem.submenu = insertGeneratorMenu
    // WO-06 lane 2 (CT-04): transitions and titles. Cmd-T / Ctrl-T / Shift-Ctrl-T are bound in Commands.swift.
    edit.addItem(.separator())
    let addCrossDissolve = edit.addItem(withTitle: "Add Cross Dissolve", action: #selector(menuCommand(_:)), keyEquivalent: "t")
    addCrossDissolve.target = self; addCrossDissolve.representedObject = EditorCommand.addTransition.rawValue
    addCrossDissolve.keyEquivalentModifierMask = [.command]
    let addTransitionItem = edit.addItem(withTitle: "Add Transition", action: nil, keyEquivalent: "")
    let addTransitionMenu = NSMenu(title: "Add Transition"); addTransitionMenu.autoenablesItems = true
    let plainDissolve = addTransitionMenu.addItem(withTitle: "Cross Dissolve", action: #selector(menuCommand(_:)), keyEquivalent: "")
    plainDissolve.target = self; plainDissolve.representedObject = EditorCommand.addTransition.rawValue
    for (title, action) in [("Dip to Black", KitMenuAction.addDipToBlack), ("Dip to White", .addDipToWhite)] {
      let item = addTransitionMenu.addItem(withTitle: title, action: #selector(kitMenu(_:)), keyEquivalent: "")
      item.target = self; item.representedObject = "kit:" + action.rawValue
    }
    addTransitionItem.submenu = addTransitionMenu
    let connectTitleItem = edit.addItem(withTitle: "Connect Title", action: nil, keyEquivalent: "")
    let connectTitleMenu = NSMenu(title: "Connect Title"); connectTitleMenu.autoenablesItems = true
    for (title, key, command, flags) in [("Basic Title", "t", EditorCommand.connectBasicTitle, NSEvent.ModifierFlags.control),
                                          ("Lower Third", "t", .connectLowerThird, [.control, .shift])] {
      let item = connectTitleMenu.addItem(withTitle: title, action: #selector(menuCommand(_:)), keyEquivalent: key)
      item.target = self; item.representedObject = command.rawValue; item.keyEquivalentModifierMask = flags
    }
    let titleCard = connectTitleMenu.addItem(withTitle: "Title Card", action: #selector(kitMenu(_:)), keyEquivalent: "")
    titleCard.target = self; titleCard.representedObject = "kit:" + KitMenuAction.connectTitleCard.rawValue
    connectTitleItem.submenu = connectTitleMenu
    // Clip > Fade Audio In / Out and Crossfade Audio (Option-T; Option-Command-X stays unbound, launch correction C1).
    clip.addItem(.separator())
    for (title, action) in [("Fade Audio In", KitMenuAction.fadeAudioIn), ("Fade Audio Out", .fadeAudioOut)] {
      let item = clip.addItem(withTitle: title, action: #selector(kitMenu(_:)), keyEquivalent: "")
      item.target = self; item.representedObject = "kit:" + action.rawValue
    }
    let crossfade = clip.addItem(withTitle: "Crossfade Audio", action: #selector(menuCommand(_:)), keyEquivalent: "t")
    crossfade.target = self; crossfade.representedObject = EditorCommand.crossfadeAudio.rawValue
    crossfade.keyEquivalentModifierMask = [.option]
    let view = section("View")
    let scopes = view.addItem(
      withTitle: "Video Scopes", action: #selector(menuCommand(_:)), keyEquivalent: "7")
    scopes.target = self
    scopes.representedObject = EditorCommand.scopes.rawValue
    let animation = view.addItem(withTitle: "Show Video Animation", action: #selector(menuCommand(_:)), keyEquivalent: "v")
    animation.target = self
    animation.representedObject = EditorCommand.showVideoAnimation.rawValue
    animation.keyEquivalentModifierMask = [.control]
    // B14: View > Playback > Play runs the Space key's own command. No key equivalent: Space is caught in Workspace.key
    // (a menu Space would fire twice, and would steal Space from text fields).
    let playback = view.addItem(withTitle: "Playback", action: nil, keyEquivalent: "")
    playback.submenu = NSMenu(title: "Playback")
    playback.submenu?.addItem(withTitle: "Play", action: #selector(playMenu(_:)), keyEquivalent: "").target = self
    let audio = view.addItem(
      withTitle: "Audio Skimming", action: #selector(audioSkim), keyEquivalent: "s")
    audio.keyEquivalentModifierMask = [.shift]
    audio.target = self
    // WO-06 Night B (amendment section 6): the lower-right pane. Menu-only equivalents; the keys themselves are caught in
    // Workspace.key first (LP-09), so a press toggles once whether or not text is being edited.
    view.addItem(.separator())
    for (pane, key, flags) in [(LowerPane.effects, "5", NSEvent.ModifierFlags.command), (.transitions, "5", [.control, .command]), (.claude, "c", [.control, .option])] {
      let item = view.addItem(withTitle: pane.title, action: #selector(toggleLowerPane(_:)), keyEquivalent: key)
      item.target = self; item.representedObject = pane.rawValue; item.keyEquivalentModifierMask = flags
    }
  }
  @objc func playMenu(_ item: NSMenuItem) { workspace.togglePlayback() }
  @objc func toggleLowerPane(_ item: NSMenuItem) {
    guard let raw = item.representedObject as? String, let pane = LowerPane(rawValue: raw) else { return }
    // A held key arrives here as repeated key-downs: one press = one toggle (the Workspace.key path has the same rule).
    if let e = NSApp.currentEvent, e.type == .keyDown, e.isARepeat { return }
    workspace.toggleLowerPane(pane)
  }
  private func nativeClipboardSelector(_ command: EditorCommand) -> Selector? {
    switch command { case .copy, .cut, .paste: return NSSelectorFromString(command.rawValue + ":"); default: return nil }
  }
  @objc func menuCommand(_ item: NSMenuItem) {
    guard let value = item.representedObject as? String, let command = EditorCommand(rawValue: value) else { return }
    if command == .showVideoAnimation, let e = NSApp.currentEvent, e.type == .keyDown, e.isARepeat { return }
    // WO-05 lane 2 (ME-04): Edit ▸ Undo / Redo (and Cmd-Z) while a text box is being edited undo the
    // box's typing, never the project.
    if command == .undo || command == .redo, NSApp.keyWindow === workspace.window, let text = workspace.editingTextView {
      workspace.textFieldCommand(text, command == .undo ? .undo : .redo)
      return
    }
    if let selector = nativeClipboardSelector(command), DocumentDecisions.clipboardUsesNativeResponder(
      workspaceIsKey: NSApp.keyWindow === workspace.window, textResponder: NSApp.keyWindow?.firstResponder is NSText) {
      NSApp.sendAction(selector, to: nil, from: item)
    } else { workspace.command(command, origin: .menu) }
  }
  /// WO-08 (S0-B): the step-3 items ("s3:<action>"), forwarded to the lane that owns each.
  @objc func stepThreeMenu(_ item: NSMenuItem) {
    guard let raw = (item.representedObject as? String)?.dropFirst("s3:".count) else { return }
    switch String(raw) {
    case "saveToMyTitles": MotionGraphicSection.saveToMyTitles(workspace: workspace)
    case "addList": ListicleSheet.show(workspace: workspace)
    case "soundFolders": SoundFoldersSheet.show(workspace: workspace)
    case "captionsVocabulary": CaptionVocabularySheet.show(workspace: workspace)
    case let other: if let action = CaptionLaneView.MenuAction(rawValue: other) { CaptionLaneView.perform(action, workspace: workspace) }
    }
  }
  private func stepThreeMenuEnabled(_ raw: String) -> Bool {
    switch raw {
    case "saveToMyTitles": return NSApp.keyWindow === workspace.window && MotionGraphicSection.saveToMyTitlesEnabled(workspace: workspace)
    case "soundFolders": return SoundFoldersSheet.available
    case "addList": return NSApp.keyWindow === workspace.window && ListicleSheet.available
    case "captionsVocabulary": return CaptionVocabularySheet.available
    default:
      guard let action = CaptionLaneView.MenuAction(rawValue: raw) else { return false }
      return NSApp.keyWindow === workspace.window && CaptionLaneView.menuEnabled(action, workspace: workspace)
    }
  }
  /// WO-06 lane 2: the kit menu items that carry a parameter ("kit:<action>").
  @objc func kitMenu(_ item: NSMenuItem) {
    guard let raw = (item.representedObject as? String)?.dropFirst("kit:".count), let action = KitMenuAction(rawValue: String(raw)) else { return }
    workspace.kitMenu(action)
  }
  /// WO-07 L2-A: Clip ▸ Add Keyer / Add Shape Mask / Add Draw Mask ("keyer:<action>").
  @objc func keyerMenu(_ item: NSMenuItem) {
    guard let raw = (item.representedObject as? String)?.dropFirst("keyer:".count), let action = KeyerMenuAction(rawValue: String(raw)) else { return }
    workspace.keyerMenu(action)
  }
  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    // WO-05 lane 2 (ME-04): inside a text box, Option/Shift shortcuts type instead of acting.
    if NSApp.keyWindow === workspace.window, workspace.textEditingBlocks(item) { return false }
    if item.action == #selector(toggleLowerPane(_:)) {
      guard let raw = item.representedObject as? String, let pane = LowerPane(rawValue: raw) else { return false }
      item.state = workspace.root.openLowerPane == pane ? .on : .off
      return NSApp.keyWindow === workspace.window  // layout only: allowed read-only, during playback and while text is edited
    }
    if item.action == #selector(toggleClaudeCommands(_:)) {
      item.state = UserDefaults.standard.bool(forKey: "EditBetterClaudeCommands") ? .on : .off
      return true
    }
    if item.action == #selector(kitMenu(_:)), let raw = (item.representedObject as? String)?.dropFirst("kit:".count),
       let action = KitMenuAction(rawValue: String(raw)) {
      let command: EditorCommand = [.addDipToBlack, .addDipToWhite].contains(action) ? .addTransition
        : action == .connectTitleCard ? .connectBasicTitle : .toggleEnabled
      return NSApp.keyWindow === workspace.window && workspace.menuEnabled(command)
        && KitMenuAction.enabled(action, selection: workspace.selection)
    }
    if item.action == #selector(keyerMenu(_:)) {
      guard let raw = (item.representedObject as? String)?.dropFirst("keyer:".count), let action = KeyerMenuAction(rawValue: String(raw)) else { return false }
      return NSApp.keyWindow === workspace.window && workspace.keyerMenuEnabled(action)
    }
    if item.action == #selector(stepThreeMenu(_:)), let raw = (item.representedObject as? String)?.dropFirst("s3:".count) {
      return stepThreeMenuEnabled(String(raw))
    }
    if item.action == #selector(pictureInPicture) {
      return NSApp.keyWindow === workspace.window && workspace.layoutMenuEnabled(pictureInPicture: true)
    }
    if item.action == #selector(splitLayout) {
      return NSApp.keyWindow === workspace.window && workspace.layoutMenuEnabled(pictureInPicture: false)
    }
    guard let name = item.representedObject as? String, let command = EditorCommand(rawValue: name) else { return true }
    if command == .showVideoAnimation { item.state = workspace.root.videoAnimationShown ? .on : .off }
    if let selector = nativeClipboardSelector(command), DocumentDecisions.clipboardUsesNativeResponder(
      workspaceIsKey: NSApp.keyWindow === workspace.window, textResponder: NSApp.keyWindow?.firstResponder is NSText) {
      guard let target = NSApp.target(forAction: selector, to: nil, from: item) else { return false }
      let standard = NSMenuItem(title: item.title, action: selector, keyEquivalent: item.keyEquivalent)
      if let validator = target as? NSUserInterfaceValidations { return validator.validateUserInterfaceItem(standard) }
      if let validator = target as? NSMenuItemValidation { return validator.validateMenuItem(standard) }
      return true
    }
    if command == .undo || command == .redo, NSApp.keyWindow === workspace.window, let text = workspace.editingTextView {
      let undo = text.undoManager
      item.title = command == .undo ? (undo?.undoMenuItemTitle ?? "Undo") : (undo?.redoMenuItemTitle ?? "Redo")
      return command == .undo ? undo?.canUndo == true : undo?.canRedo == true
    }
    if command == .undo { item.title = workspace.editor.undoTitle.map { "Undo " + $0 } ?? "Undo" }
    if command == .redo { item.title = workspace.editor.redoTitle.map { "Redo " + $0 } ?? "Redo" }
    guard NSApp.keyWindow === workspace.window else { return false }
    if RetimeCommands.commands.contains(command) { return workspace.menuEnabled(command) && workspace.retimeMenuState(item, command) }
    if EditorCommand.renderCommands.contains(command) { return workspace.menuEnabled(command) && workspace.renderMenuEnabled(command) }   // WO10-P4
    return workspace.menuEnabled(command)
  }
  /// Merged quit entry (menu, and the WO-02a Cmd-Q key monitor): the LUT lane closes an
  /// open Share sheet first; the backend lane's Workspace.requestQuit owns every other sheet,
  /// modal and outside-change decision.
  @objc func requestQuit(_ sender: Any?) {
    workspace.exportController?.dismissForQuit()
    workspace.requestQuit()
  }
  @objc func addHueSatCurves() { workspace.addColorCorrection(kind:"hue_sat_curves") }
  @objc func addColorCurves() { workspace.addColorCorrection(kind:"color_curves") }
  @objc func addColorWheels() { workspace.addColorWheels() }
  @objc func toggleClaudeCommands(_ item: NSMenuItem) {
    let on = !UserDefaults.standard.bool(forKey: "EditBetterClaudeCommands")
    UserDefaults.standard.set(on, forKey: "EditBetterClaudeCommands")
    item.state = on ? .on : .off
    if on { CommandEndpoint.startIfEnabled(host: workspace) } else { CommandEndpoint.stop() }
  }
  @objc func addCustomLUT() { workspace.addCustomLUT() }
  @objc func removeCustomLUT() { workspace.apply(.setCustomLUT(Set(workspace.eligibleLUTItems(workspace.selection).map(\.id)),nil)) }
  @objc func discardCompoundLUT() { workspace.discardCompoundLUT() }
  @objc func pictureInPicture() { workspace.pictureInPicture() }
  @objc func splitLayout() { workspace.splitLayout() }
  @objc func saveMyMove() { workspace.showSaveMyMove() }
  @objc func lutFolders() {
    let alert=NSAlert();alert.messageText="LUT Folders"
    alert.informativeText=LUTCatalogue.folders.joined(separator:"\n")
    alert.addButton(withTitle:"Add LUT folder…");alert.addButton(withTitle:"Close")
    if alert.runModal() == .alertFirstButtonReturn {
      let panel=NSOpenPanel();panel.canChooseDirectories=true;panel.canChooseFiles=false
      if panel.runModal() == .OK,let url=panel.url { var folders=LUTCatalogue.folders;if !folders.contains(url.path) { folders.append(url.path);LUTCatalogue.folders=folders };workspace.root.inspector.refresh();workspace.root.inspector.refreshLUTSection() }
    }
  }
  @objc func projectSettings() { workspace.projectSettings() }
  @objc func libraryLocation() { workspace.chooseLibrary() }
  @objc func audioSkim() { workspace.toggleAudioSkimming() }
  func menuNeedsUpdate(_ menu: NSMenu) {
    guard menu === recentMenu else { return }
    menu.removeAllItems()
    for entry in LibraryLocator.shared.recents {
      let url = try? LibraryLocator.shared.resolve(entry)
      let name: String
      switch entry {
      case .libraryRelative(let path):
        name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
      case .external: name = url?.deletingPathExtension().lastPathComponent ?? "External project"
      }
      let item = menu.addItem(
        withTitle: name + (url == nil ? " · needs the library drive" : ""),
        action: #selector(openRecent(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = url
      item.isEnabled = url != nil
    }
    menu.autoenablesItems = false
  }
  @objc func openRecent(_ item: NSMenuItem) {
    if let url = item.representedObject as? URL { Task { await workspace.openProject(url) } }
  }
  func application(_ sender: NSApplication, open urls: [URL]) {
    let packages = urls.filter { $0.pathExtension == "editbetter" }
    guard workspace != nil else {
      pendingFinderURLs.append(contentsOf: packages)
      return
    }
    for url in packages { Task { await workspace.openProject(url) } }
  }
  @objc func saveAs() { _ = workspace.saveAs() }
  @objc func relinkMedia() { workspace.relink() }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    workspace.printSkimStatistics()
    if options.snapshot != nil || options.liveCapture != nil { workspace.stopDocumentSession() }
    let reply: NSApplication.TerminateReply = (options.snapshot != nil || options.liveCapture != nil)
      ? .terminateNow : workspace.quit()
    workspace.quitDecided(reply == .terminateNow)   // WO-08 (S0-C hook): no job commits after a confirmed quit
    print("QUIT delegate reply=\(reply.rawValue) sheet=\(workspace.window.attachedSheet != nil) modal=\(NSApp.modalWindow != nil)")
    fflush(nil)
    return reply
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
  // Chris 12/12: the window reopens at the size and place he left it, so the remembered pane widths fit it
  // (it used to reopen at 1500x950 with pane widths he had set on a bigger window). Same store as the pane
  // layout, so tests, self-tests and offscreen launches never read or write his window.
  private static let windowFrameKey = "EditBetterWindowFrame"
  private lazy var windowFrameStore: UserDefaults? =
    options.snapshot != nil || options.liveCapture != nil
    ? nil
    : EditorLayoutMemory.store(
      environment: ProcessInfo.processInfo.environment, arguments: ProcessInfo.processInfo.arguments)
  private func restoreWindowFrame() -> Bool {
    guard options.size == CGSize(width: 1500, height: 950),  // no --size given
      let saved = windowFrameStore?.string(forKey: Self.windowFrameKey)
    else { return false }
    let window = workspace.window, before = window.frame
    window.setFrame(from: saved as NSWindow.PersistableFrameDescriptor)
    let f = window.frame
    let onScreen = NSScreen.screens.contains {
      let seen = $0.visibleFrame.intersection(f)
      return seen.width >= 300 && seen.height >= 200
    }
    if f.width >= 1000, f.height >= 650, onScreen { return true }
    window.setFrame(before, display: false)
    return false
  }
  private func watchWindowFrame() {
    guard windowFrameStore != nil else { return }
    for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
      NotificationCenter.default.addObserver(
        self, selector: #selector(windowFrameChanged(_:)), name: name, object: workspace.window)
    }
  }
  @objc private func windowFrameChanged(_ notification: Notification) {
    NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(rememberWindowFrame), object: nil)
    perform(#selector(rememberWindowFrame), with: nil, afterDelay: 0.4)
  }
  @objc private func rememberWindowFrame() {
    guard let store = windowFrameStore, let window = workspace?.window,
      !window.styleMask.contains(.fullScreen), !window.isMiniaturized
    else { return }
    store.set(window.frameDescriptor as String, forKey: Self.windowFrameKey)
  }
  // TIDY T-B (R1-4): the Claude command socket closes here, and ONLY here (never during quit negotiation in
  // applicationShouldTerminate, so a cancelled or delayed quit keeps it answering). Replaces the old willTerminate observer.
  func applicationWillTerminate(_ notification: Notification) {
    rememberWindowFrame()
    CommandEndpoint.stop()
    TeethPredictionLifetime.prepareForExit()
  }
}
let options: LaunchOptions
do { options = try LaunchOptions(Array(CommandLine.arguments.dropFirst())) } catch {
  FileHandle.standardError.write(Data("\(error)\n".utf8))
  exit(2)
}
if options.snapshot != nil || options.liveCapture != nil {
  // Whole-process watchdog for offscreen/live-capture launches. 10/8 (wo05i-timeout): settable per launch with
  // EDITBETTER_SNAPSHOT_TIMEOUT_S (positive whole seconds); absent or invalid = 120 s, the original limit. Only the WO05I
  // check raises it (its hidden self-test needs ~114 s + text-upright); every other launcher keeps 120 s.
  let watchdogSeconds = ProcessInfo.processInfo.environment["EDITBETTER_SNAPSHOT_TIMEOUT_S"]
    .flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }.flatMap { $0 > 0 ? $0 : nil } ?? 120
  DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(watchdogSeconds)) {
    FileHandle.standardError.write(
      Data("SNAPSHOT FAILED: offscreen launch/render timed out (\(watchdogSeconds) s)\n".utf8))
    exit(1)
  }
}
// Finder/Dock launches (parent = launchd) have no terminal, so the app's own log went nowhere and
// a problem Chris hit left no evidence (10/3 frozen-viewer report). Keep it on disk instead.
if getppid() == 1 { AppLogFile.redirect() }
let exportRingSelfTest = ProcessInfo.processInfo.environment["EDITBETTER_EXPORT_RING_SELFTEST"] == "1"
let normalWindowSelfTest = exportRingSelfTest || ProcessInfo.processInfo.environment["EDITBETTER_JTE_SELFTEST"] == "1"
if exportRingSelfTest { setenv("EDITBETTER_BACKGROUND", "1", 1) }
let app = NSApplication.shared
app.setActivationPolicy(options.snapshot == nil || normalWindowSelfTest ? .regular : .prohibited)
let delegate = AppDelegate(options)
app.delegate = delegate
app.run()
TeethPredictionLifetime.prepareForExit()

/// ~/Library/Logs/Edit Better/EditBetter <launch time>.log, newest 20 kept.
enum AppLogFile {
  static func redirect() {
    let fm = FileManager.default
    let folder = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Edit Better")
    guard (try? fm.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return }
    let stamp = DateFormatter(); stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
    let file = folder.appendingPathComponent("EditBetter \(stamp.string(from: Date())).log")
    guard freopen(file.path, "a", stdout) != nil, freopen(file.path, "a", stderr) != nil else { return }
    setvbuf(stdout, nil, _IOLBF, 0); setvbuf(stderr, nil, _IONBF, 0)
    print("EDIT BETTER LOG pid=\(getpid()) build=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "?") launched=\(Date())")
    let logs = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
      .filter { $0.pathExtension == "log" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    for old in logs.dropFirst(20) { try? fm.removeItem(at: old) }
  }
}
