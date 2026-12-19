@preconcurrency import AVFoundation
import Foundation
public enum ExportVideoComposition {
  public static func make(_ package: CompositionPackage, options: ExportOptions,finalExport: Bool = false) -> AVMutableVideoComposition {
    let video = package.videoComposition.mutableCopy() as! AVMutableVideoComposition
    video.renderSize = CGSize(width: options.encodedWidth,height: options.encodedHeight)
    video.instructions = video.instructions.map { ($0 as! FrameInstruction).fittedOutput(canvas:CGSize(width:options.width,height:options.height),finalExport:finalExport) }
    return video
  }
  public static func pictureRange(_ package:CompositionPackage) -> CMTimeRange {
    CMTimeRange(start:.zero,duration:package.plan.duration.cmTime)
  }
  public static func checked(_ package:CompositionPackage,options:ExportOptions) async throws -> AVMutableVideoComposition {
    let video = make(package,options:options,finalExport:true), range = pictureRange(package)
    let valid = try await video.isValid(for:package.composition,timeRange:range,validationDelegate:nil)
    guard valid else { throw EditError.invalid("Invalid export composition: range \(range), frame duration \(video.frameDuration), instructions \(video.instructions.map{String(describing:$0.timeRange)}), \(MovieAperture.describe(options))") }
    return video
  }
}

/// N2-I1-02: a color kernel failure substitutes the red "unavailable" picture for that
/// layer. An export must never deliver those frames as success: it stops with the clip name.
public struct ExportColorFailure: Error, CustomStringConvertible {
  public let itemName: String, message: String
  public var description: String {
    "Color correction failed on \u{201C}\(itemName)\u{201D} while exporting (\(message)). The export was stopped and no file was delivered; the frames would have shown the red unavailable picture."
  }
}
/// Watches the color keys this export renders. Checked per frame and once more after
/// the writer finishes, once this export's OWN GPU receipts have all come back
/// (N2-F1-R05). It reads the shared ledger, so a failure on the same clip and grade in
/// the viewer during the export also stops it (that failure blocks the key for every
/// renderer until the next rebuild); viewer receipts never hold up or time out the export.
struct ExportColorGuard: Sendable {
  /// How long the final gate waits for the export's own receipts before stopping it.
  static let receiptTimeout: TimeInterval = 5
  let keys: Set<ColorKernelDiagnostics.ItemKey>, mark: UInt64, names: [UUID:String], receipts: ColorReceiptGroup
  init(package: CompositionPackage, project: Project, mark: UInt64, receipts: ColorReceiptGroup) throws {
    var keys=Set<ColorKernelDiagnostics.ItemKey>()
    for case let instruction as FrameInstruction in package.videoComposition.instructions { keys.formUnion(try MetalFrameEngine.colorKeys(instruction)) }
    var names=[UUID:String]()
    func visit(_ item: TimelineItem) {
      names[item.id]=item.name
      switch item.content { case .compound(let s), .storyline(let s): s.items.forEach(visit); default: break }
      item.connected.map(\.item).forEach(visit)
    }
    project.root.items.forEach(visit)
    self.keys=keys; self.mark=mark; self.names=names; self.receipts=receipts
  }
  func check() throws {
    func name(_ key: ColorKernelDiagnostics.ItemKey?) -> String {
      key.map { names[$0.itemID] ?? $0.itemID.uuidString } ?? "every graded clip (color kernel did not compile)"
    }
    if !keys.isEmpty,let record=ColorKernelDiagnostics.shared.failures(since:mark,keys:keys).first {
      throw ExportColorFailure(itemName:name(record.key),message:record.message)
    }
    // A failed receipt of this export's own frames, even if the shared ledger no longer holds it.
    if let own=receipts.firstFailure { throw ExportColorFailure(itemName:name(own.key),message:own.message) }
  }
  /// Final gate before any file is installed: every GPU receipt of this export's own color
  /// passes must have come back healthy. A timeout or a cancel throws; nothing is delivered.
  func verifyBeforeInstall() async throws {
    try await receipts.drain(timeout:Self.receiptTimeout)
    try check()
  }
}

public enum Exporter {
  /// Check-only lossless encoder-input observation; nil in the app.
  nonisolated(unsafe) public static var encoderInputTap: (@Sendable (Int64, CVPixelBuffer) -> Void)?
  public static func stemURL(movie: URL, voice: Bool) -> URL {
    movie.deletingLastPathComponent().appendingPathComponent(movie.deletingPathExtension().lastPathComponent
      + (voice ? " - Voice.wav" : " - SFX.wav"))
  }
  public static func captionsURL(movie: URL) -> URL { movie.deletingPathExtension().appendingPathExtension("srt") }
  public static func destinationURLs(movie: URL, options: ExportOptions, project: Project? = nil) -> [URL] {
    [movie] + (options.voiceStem ? [stemURL(movie: movie,voice: true)] : [])
      + (options.sfxStem ? [stemURL(movie: movie,voice: false)] : [])
      + (options.captionsFile && CaptionExport.isAvailable && project?.captions?.enabled == true ? [captionsURL(movie: movie)] : [])
  }
  public static func export(project: Project, to movie: URL, options: ExportOptions,
    limits: ExportLimits = ExportLimits(), resources: RenderResources = .empty, exportAnywayFlat: Bool = false,
    progress: @escaping @Sendable (ExportProgress) -> Void = { _ in }) async throws -> ExportResult {
    try await export(project:project,to:movie,options:options,limits:limits,resources:resources,exportAnywayFlat:exportAnywayFlat,body:nil,progress:progress)
  }
  @_disfavoredOverload
  public static func export(project: Project, to movie: URL, options: ExportOptions, limits:ExportLimits = ExportLimits(), resources:RenderResources = .empty, exportAnywayFlat:Bool = false, body: ExportBody? = nil,
    progress: @escaping @Sendable (ExportProgress) -> Void = { _ in }) async throws -> ExportResult {
    var root=project;root.timelineHistory=[]
    let gaps=resources.faces.incomplete(project:root).filter {$0.key?.requiresExportRead ?? true}
    guard gaps.isEmpty else { throw EditError.invalid("analysis_incomplete: \(Set(gaps.map(\.itemID)).count) clips need face reading") }
    let watchdog = ExportWatchdog(limits), completion = ExportCompletion()
    let job = Task.detached(priority:.background) {
      if let body { return try await body(project,movie,options,resources) }
      return try await run(project:project,to:movie,options:options,watchdog:watchdog,resources:resources,exportAnywayFlat:exportAnywayFlat,progress:progress)
    }
    watchdog.start { message in
      // Report the stall only once the worker has unwound its staging cleanup (Quit waits on
      // this). A user cancel that then stalls still reads as "Export cancelled". A worker stuck
      // inside a native call is abandoned explicitly, never reported as cleaned up.
      completion.timedOut(job.isCancelled ? CancellationError() : EditError.invalid(message))
      job.cancel()
      Task {
        try? await Task.sleep(for: .seconds(10))
        completion.abandon(EditError.invalid("\(message); the export did not stop within 10 s and was abandoned. A hidden .editbetter-export folder may remain beside the destination."))
      }
    }
    Task {
      do { completion.finish(.success(try await job.value)) }
      catch { completion.finish(.failure(error)) }
      watchdog.stop()
    }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { completion.install($0) }
    } onCancel: {
      // Cooperative: the encode loop sees this at its next frame and tears down its own
      // reader/writer on its own thread. Never touch AV objects from the cancelling (main)
      // thread: that raced AVAssetReader.startReading (crash 10/3) and blocked the UI.
      // Return only after run unwinds its staging cleanup.
      job.cancel()
    }
  }

  private static func run(project: Project, to movie: URL, options: ExportOptions, watchdog:ExportWatchdog, resources:RenderResources, exportAnywayFlat:Bool,
    progress: @escaping @Sendable (ExportProgress) -> Void) async throws -> ExportResult {
    let required = RenderResources.references(in:project)
    let absent = required.filter { $0.1.enabled && resources.cubes[$0.1.digest] == nil }
    if !absent.isEmpty && resources.issues.isEmpty && !exportAnywayFlat { throw EditError.invalid("Custom LUT resource context missing for: " + absent.map(\.0).joined(separator:", ")) }
    if !resources.issues.isEmpty && !exportAnywayFlat {
      throw EditError.invalid("Custom LUT unavailable: " + resources.issues.map { "\($0.name): \($0.reason)" }.joined(separator:"; ") + ". Choose Export anyway (flat) to continue.")
    }
    let began = ContinuousClock.now
    watchdog.touch("preflight",movie.lastPathComponent)
    try options.validate(); try watchdog.check()
    let plan = try RenderPlan.make(project) // Root sequence, never an opened compound/source range.
    let timing = try ExportTiming(timeline: plan.duration,rate: project.settings.frameRate)
    let protection = MediaProtection.shared.pin(project.assets.map { URL(fileURLWithPath:$0.path) })
    defer { protection.release() }
    let targets = destinationURLs(movie:movie,options:options,project:project)
    try MediaProtection.shared.validate(targets)
    watchdog.touch("source revision capture")
    let revisions = try await ExportSourceRevisions.capture(project)
    guard MetalFrameEngine.isAvailable else { throw RenderError.noMetal }
    try AVWriterGuard.requireSettings(options:options,rate:project.settings.frameRate)
    for segment in plan.segments {
      guard segment.asset.status == .online, FileManager.default.fileExists(atPath: segment.asset.path) else {
        throw EditError.invalid("Media offline: \(segment.asset.path)")
      }
    }
    if !options.replaceExisting, targets.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
      throw EditError.invalid("An export file already exists; choose another name or confirm replacement")
    }
    let stage = movie.deletingLastPathComponent().appendingPathComponent(".editbetter-export-\(UUID())")
    try FileManager.default.createDirectory(at: stage,withIntermediateDirectories: false)
    var preserve = false
    defer { if !preserve {
      MediaProtection.shared.withExclusion { FileReplacementTransaction.cleanup(stage) }
      let remaining = (try? FileManager.default.contentsOfDirectory(at:stage,includingPropertiesForKeys:nil)) ?? []
      try? FileHandle.standardError.write(contentsOf:Data("EXPORT CLEANUP stage=\(stage.path) exists=\(FileManager.default.fileExists(atPath:stage.path)) remaining=\(remaining.map(\.path))\n".utf8))
    } }
    let picture = stage.appendingPathComponent(movie.lastPathComponent)
    let mixed = stage.appendingPathComponent("mixed.wav")
    watchdog.touch("movie audio mix")
    progress(ExportProgress(0,"Mixing audio"))
    try await StemRenderer.write(project: project,selection: .all,channels: 2,timing: timing,to: mixed,revisions:revisions) {
      watchdog.touch("movie audio mix","fraction=\($0)"); progress(ExportProgress($0*0.1,"Mixing audio"))
    }
    var completed: [(URL,URL)] = [(picture,movie)]
    if options.voiceStem {
      let final = stemURL(movie: movie,voice: true), temp = stage.appendingPathComponent("voice.wav")
      watchdog.touch("Voice stem")
      try await StemRenderer.write(project: project,selection: .voice,channels: 1,timing: timing,to: temp,revisions:revisions) {
        watchdog.touch("Voice stem","fraction=\($0)"); progress(ExportProgress(0.1+$0*0.05,"Voice stem"))
      }
      completed.append((temp,final))
    }
    if options.sfxStem {
      let final = stemURL(movie: movie,voice: false), temp = stage.appendingPathComponent("sfx.wav")
      watchdog.touch("SFX stem")
      try await StemRenderer.write(project: project,selection: .sfx,channels: 2,timing: timing,to: temp,revisions:revisions) {
        watchdog.touch("SFX stem","fraction=\($0)"); progress(ExportProgress(0.15+$0*0.05,"SFX + music stem"))
      }
      completed.append((temp,final))
    }
    try await revisions.verify()
    watchdog.touch("composition build","one-sample clock; timeline=\(plan.duration)",
      extraSeconds:min(15,Double(timing.frames)*Double(project.settings.frameRate.denominator)/Double(project.settings.frameRate.numerator)/3600))
    let colorMark = ColorKernelDiagnostics.shared.mark()
    let colorReceipts = ColorReceiptGroup() // this export's own GPU receipts (N2-F1-R05)
    var pictureProject = project
    if !options.burnInCaptions { pictureProject.captions = nil }
    let captionTable = options.burnInCaptions && project.captions?.enabled == true ? CaptionLayout.layout(project: project).table : nil
    let package = try await CompositionBuilder().build(pictureProject,media: .original,resources:resources.tracking(colorReceipts), captions: captionTable)
    let colorGuard = try ExportColorGuard(package:package,project:project,mark:colorMark,receipts:colorReceipts)
    guard !package.usesProxies, package.diagnostics.filter({ diagnostic in !exportAnywayFlat || !(resources.issues.contains(where: { $0.itemID == diagnostic.itemID && $0.reason == diagnostic.message }) || diagnostic.message == "LUT input profile changed — choose again") }).isEmpty else {
      throw EditError.invalid("Export source unavailable: \(package.diagnostics.map(\.description).joined(separator: "; "))")
    }
    if ConstantGapMux.eligible(plan:plan,options:options,timing:timing) {
      var seedProject = project
      seedProject.assets = []; seedProject.root = Sequence(items:[.gap(try project.settings.frameRate.time(30))])
      let seedTiming = try ExportTiming(timeline:seedProject.root.duration,rate:project.settings.frameRate)
      let seedMix = stage.appendingPathComponent("gap-seed.wav"), seedMovie = stage.appendingPathComponent("gap-seed.\(options.container.rawValue)")
      try PCM24WaveWriter(url:seedMix,channels:2,frames:seedTiming.samples).finish()
      let seedPackage = try await CompositionBuilder().build(seedProject,media:.original)
      try await encode(package:seedPackage,audio:seedMix,to:seedMovie,options:options,timing:seedTiming,revisions:revisions,watchdog:watchdog,colorGuard:nil) { _ in }
      try await ConstantGapMux.write(seed:seedMovie,to:picture,rate:project.settings.frameRate,timing:timing,
        watchdog:watchdog,revisions:revisions,container:options.container) { progress(ExportProgress(0.2+$0*0.79,"Encoding picture")) }
    } else {
    try await encode(package: package,audio: mixed,to: picture,options: options,timing: timing,revisions:revisions,watchdog:watchdog,colorGuard:colorGuard) {
      progress(ExportProgress(0.2+$0*0.79,"Encoding picture"))
    }
    }
    watchdog.touch("color kernel verification"); try await colorGuard.verifyBeforeInstall()
    watchdog.touch("aperture update"); try watchdog.check()
    try MovieAperture.apply(to:picture,options:options)
    watchdog.touch("aperture native verification")
    try await MovieAperture.verify(picture,options:options)
    let bytes = Int64(try picture.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0)
    var captionFile: URL?
    if options.captionsFile && CaptionExport.isAvailable && project.captions?.enabled == true {
      let final = captionsURL(movie: movie), temp = stage.appendingPathComponent("captions.srt")
      try CaptionExport.writeSRT(project: project, to: temp)
      completed.append((temp, final)); captionFile = final
    }
    watchdog.touch("installation"); try watchdog.check(); progress(ExportProgress(0.99,"Finishing"))
    try await revisions.verify()
    do { try FileReplacementTransaction.install(completed,stage:stage,replace:options.replaceExisting,
      verify: { try watchdog.check(); try revisions.verifyMetadata() }) }
    catch let recovery as ReplacementRecoveryError { preserve = true; throw recovery }
    let elapsed = began.duration(to: .now)
    progress(ExportProgress(1,"Export complete"))
    return ExportResult(movie: movie,voice: options.voiceStem ? stemURL(movie: movie,voice: true) : nil,
      sfx: options.sfxStem ? stemURL(movie: movie,voice: false) : nil,frames: timing.frames,samples: timing.samples,
      wallMS: Double(elapsed.components.seconds)*1000+Double(elapsed.components.attoseconds)/1e15,bytes: bytes,captions: captionFile)
  }
  /// Completed outputs replace as a set; any rename failure rolls back old files.
  public static func commit(_ files: [(URL,URL)], stage: URL, replace: Bool) throws {
    try FileReplacementTransaction.install(files,stage:stage,replace:replace)
  }

  private static func encode(package: CompositionPackage, audio: URL, to output: URL,
    options: ExportOptions, timing: ExportTiming, revisions:ExportSourceRevisions, watchdog:ExportWatchdog, colorGuard:ExportColorGuard?, progress: @Sendable (Double) -> Void) async throws {
    watchdog.touch("video composition validation")
    let baseVideo = try await ExportVideoComposition.checked(package,options:options)
    try await revisions.verify()
    let sounds = try PCM24SampleSource(url:audio,channels:2,frames:timing.samples,blockFrames:65536)
    let (writer,imageInput,soundInput) = try AVWriterGuard.make(to:output,options:options,timing:timing,
      rate:package.plan.settings.frameRate,audioFormat:sounds.format)
    let diagnostic = "codec=\(options.codec) container=\(options.container) quality=\(options.quality) \(MovieAperture.describe(options)) rate=\(package.plan.settings.frameRate) videoClock=\(imageInput.mediaTimeScale) movieClock=\(writer.movieTimeScale) pictureRange=\(ExportVideoComposition.pictureRange(package)) sampleEnd=\(timing.duration.cmTime)"
    try? FileHandle.standardError.write(contentsOf:Data("EXPORT CONFIG \(diagnostic)\n".utf8))
    let writerInterrupt:@Sendable () -> Void = { try? AVWriterGuard.configuration { if writer.status == .writing { writer.cancelWriting() } } }
    let windows = try ExportWindowReader(package:package,video:baseVideo,frames:timing.frames,watchdog:watchdog,stopWriter:writerInterrupt)
    defer { windows.close() }
    let converter = try ExportSurface(options)
    try AVWriterGuard.configuration {
      guard writer.startWriting() else { throw writer.error ?? RenderError.missingFrame }
      writer.startSession(atSourceTime:.zero)
    }
    var frame: Int64 = 0, videoDone = false, audioDone = false
    var pendingAudio: CMSampleBuffer?
    var repeatedGapPixel:CVPixelBuffer? // Empty scene is constant, but every encoded PTS stays on the project grid.
    do {
      while !videoDone || !audioDone {
        try watchdog.check()
        if !videoDone && frame == timing.frames { try AVWriterGuard.configuration { imageInput.markAsFinished() }; videoDone = true }
        if !audioDone && sounds.isExhausted && pendingAudio == nil { try AVWriterGuard.configuration { soundInput.markAsFinished() }; audioDone = true }
        watchdog.context("frame=\(frame)/\(timing.frames) writer=\(writer.status.rawValue) reader=\(windows.diagnostic) videoReady=\(imageInput.isReadyForMoreMediaData) audioReady=\(soundInput.isReadyForMoreMediaData) \(windows.diagnostic)")
        try revisions.verifyMetadata()
        if ThumbnailBudget.shared.isInteractive { try await Task.sleep(for: .milliseconds(5)); continue }
        if !videoDone, imageInput.isReadyForMoreMediaData {
          if frame >= timing.frames { try AVWriterGuard.configuration { imageInput.markAsFinished() }; videoDone = true }
          else {
            let at = try package.plan.settings.frameRate.time(frame)
            let pixel:CVPixelBuffer
            if let cached = repeatedGapPixel { pixel = cached }
            else {
              let (receipt,image) = try await windows.next(frame:frame)
              try colorGuard?.check() // before this frame can reach the writer
              watchdog.touch("convert writer surface","frame=\(frame) \(windows.diagnostic)")
              let conversionStart=CFAbsoluteTimeGetCurrent()
              pixel = try await converter.convert(receipt.buffer)
              TeethTracker.timingForChecks?("export surface",CFAbsoluteTimeGetCurrent()-conversionStart)
              if frame < 3 {
                ExportColourDiagnostics.printBuffer(receipt.buffer,label:"COMPOSITOR BEFORE OUTPUT frame=\(frame)")
                ExportColourDiagnostics.printBuffer(image,label:"AVREADER POST OUTPUT frame=\(frame)")
                ExportColourDiagnostics.printBuffer(pixel,label:"WRITER INPUT frame=\(frame)")
                ExportColourDiagnostics.compareFloat(receipt.buffer,image,label:"compositor vs reader frame=\(frame)")
              }
              if package.plan.segments.isEmpty && package.plan.roots.isEmpty {
                repeatedGapPixel = pixel; windows.close()
                watchdog.setInterrupt(writerInterrupt)
                print("EXPORT CONSTANT GAP surface reused, exact PTS count=\(timing.frames)")
              }
            }
            Exporter.encoderInputTap?(frame, pixel)
            var format: CMVideoFormatDescription?
            try check(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,imageBuffer: pixel,formatDescriptionOut: &format))
            let length = try timing.frameDuration(frame,rate:package.plan.settings.frameRate)
            if frame < 3 {
              try? FileHandle.standardError.write(contentsOf:Data("EXPORT INPUT frame=\(frame) PTS=\(ExportVideoSamples.describe(at.cmTime)) duration=\(ExportVideoSamples.describe(length)) videoClock=\(imageInput.mediaTimeScale)\n".utf8))
            }
            var sampleTiming = CMSampleTimingInfo(duration: length,presentationTimeStamp: at.cmTime,decodeTimeStamp: .invalid)
            var encoded: CMSampleBuffer?
            try check(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,imageBuffer: pixel,
              formatDescription: format!,sampleTiming: &sampleTiming,sampleBufferOut: &encoded))
            if options.codec != .proResLT && frame%15 == 0 {
              CMSetAttachment(encoded!,key:kCMSampleBufferAttachmentKey_ForceKeyFrame,value:kCFBooleanTrue,attachmentMode:kCMAttachmentMode_ShouldPropagate)
            }
            let encodeStart=CFAbsoluteTimeGetCurrent()
            guard try AVWriterGuard.configuration({ imageInput.append(encoded!) }) else { throw writer.error ?? RenderError.missingFrame }
            TeethTracker.timingForChecks?("encoder append",CFAbsoluteTimeGetCurrent()-encodeStart)
            frame += 1; watchdog.touch("encode progress","lastPTS=\(at) frame=\(frame) \(windows.diagnostic)"); progress(Double(frame)/Double(timing.frames))
          }
        }
        if !audioDone, soundInput.isReadyForMoreMediaData {
          if pendingAudio == nil { pendingAudio = try sounds.next() }
          if let sample = pendingAudio {
            if CMSampleBufferGetNumSamples(sample) > 0 {
              guard try AVWriterGuard.configuration({ soundInput.append(sample) }) else { throw writer.error ?? RenderError.missingFrame }
            }
            pendingAudio = nil; watchdog.touch("audio append","videoFrame=\(frame) lastAudioPTS=\(ExportVideoSamples.describe(CMSampleBufferGetPresentationTimeStamp(sample)))")
          } else { try AVWriterGuard.configuration { soundInput.markAsFinished() }; audioDone = true }
        }
        if writer.status == .failed {
          throw writer.error ?? RenderError.missingFrame
        }
        await Task.yield()
        if !imageInput.isReadyForMoreMediaData && !soundInput.isReadyForMoreMediaData {
          try await Task.sleep(for: .milliseconds(1))
        }
      }
      watchdog.touch("final source verification"); try await revisions.verify()
      watchdog.touch("writer finish")
      try AVWriterGuard.configuration { writer.endSession(atSourceTime:timing.duration.cmTime) }
      try await withCheckedThrowingContinuation { (continuation:CheckedContinuation<Void,Error>) in
        do { try AVWriterGuard.configuration { writer.finishWriting { continuation.resume() } } }
        catch { continuation.resume(throwing:error) }
      }
      try Task.checkCancellation()
      guard writer.status == .completed else { throw writer.error ?? RenderError.missingFrame }
    } catch {
      windows.close()
      if writer.status == .writing { writer.cancelWriting() }
      if error is CancellationError || error is ExportColorFailure { throw error }
      throw EditError.invalid("Export encoding failure: \(diagnostic); writerStatus=\(writer.status.rawValue) readerStatus=\(windows.diagnostic); error=\(error); writerError=\(String(describing:writer.error))")
    }
    windows.close()
  }
  private static func check(_ status: OSStatus) throws { if status != noErr { throw EditError.invalid("Export sample creation: \(status)") } }
}

public typealias ExportBody = @Sendable (Project, URL, ExportOptions, RenderResources) async throws -> ExportResult

/// One snapshot and one lease through reading and encoding. Subscribe before testing
/// coverage so an update between capture and suspension cannot be missed.
@MainActor public final class FaceExportWait {
  private let snapshot: Project
  private let package: URL?
  private let leasing: any FaceDemandLeasing
  private let changes: any FaceDataChangeSource
  public init(snapshot: Project, package: URL?, leasing: any FaceDemandLeasing = FaceAnalysisQueue.shared,
    changes: any FaceDataChangeSource = FaceAnalysisQueue.shared) {
    self.snapshot=snapshot;self.package=package;self.leasing=leasing;self.changes=changes
  }
  /// W6 (Chris-visible grammar): "1 clip", otherwise "N clips". The export notice's only count.
  /// SELFTEST HOOK: EB_W6_FAULT=export-plural restores the pre-W6 "1 clips".
  public nonisolated static func clipCount(_ n: Int) -> String {
    n == 1 && !(ProcessInfo.processInfo.environment["EB_W6_FAULT"] ?? "").contains("export-plural") ? "1 clip" : "\(n) clips"
  }
  public func run(progress: @escaping @Sendable (String) -> Void,
    body: @Sendable (Project, RenderResources) async throws -> ExportResult) async throws -> ExportResult {
    let demands=FacePrerequisites.demands(snapshot).filter {$0.key.requiresExportRead}
    let lease=demands.isEmpty ? nil : leasing.lease(consumer:.export,demands:demands)
    var subscription: UUID?
    var continuation: AsyncStream<Void>.Continuation?
    var failure: FaceDataChange?
    defer {
      if let subscription { changes.unsubscribe(subscription) }
      continuation?.finish()
      lease?.release()
    }
    let stream=AsyncStream<Void>(bufferingPolicy:.bufferingNewest(1)) { continuation=$0 }
    if !demands.isEmpty { subscription=changes.subscribe { updates in
      if failure == nil { failure=updates.first { update in update.failure != nil && demands.contains(where: { $0.key == update.key }) } }
      continuation?.yield(())
    } }
    var iterator=stream.makeAsyncIterator()
    while true {
      try Task.checkCancellation()
        // SELFTEST HOOK: WO09L1 IN-C4F; only ebcheck can ignore the failure wake.
        if !FaceEngineFault.enabled("export-failure"),let failure,let reason=failure.failure {
        let names=FacePrerequisites.items(snapshot).filter { item in
          FacePrerequisites.ranges(for:item,project:snapshot).contains { $0.key == failure.key }
        }.map { item in item.name.isEmpty ? "Untitled clip" : item.name }
        let first=names.prefix(3).map { "\"\($0)\"" }.joined(separator:", ")
        let more=names.count > 3 ? " and \(names.count-3) more" : ""
        throw EditError.invalid("Face reading failed for \(first.isEmpty ? "\"Untitled clip\"" : first)\(more): \(reason). Fix the clip or remove its face fixes, then export again.")
      }
      var root=snapshot;root.timelineHistory=[]
      let resources=RenderResources.capture(snapshot,package:package)
      let gaps=resources.faces.incomplete(project:root).filter {$0.key?.requiresExportRead ?? true}
      if gaps.isEmpty { return try await body(snapshot,resources) }
      let total=demands.flatMap(\.ranges).reduce(0.0) { $0+MotionTime.seconds($1.end,minus:$1.start) }
      let missing=gaps.reduce(0.0) { $0+MotionTime.seconds($1.range.end,minus:$1.range.start) }
      let percent=total > 0 ? Int(max(0,min(100,(1-missing/total)*100))) : 0
      progress("Finishing face reading (\(Self.clipCount(Set(gaps.map(\.itemID)).count)), \(percent) %)…")
      guard await iterator.next() != nil else { throw CancellationError() }
    }
  }
}
