@preconcurrency import AVFoundation
import Foundation

public enum RenderSpanState: String, Sendable, Equatable { case plain, unrendered, rendered }
public struct RenderSpan: Sendable, Equatable {
  public let start: Time, end: Time
  public let state: RenderSpanState
  public init(start: Time, end: Time, state: RenderSpanState) {
    self.start = start; self.end = end; self.state = state
  }
}
public struct RenderRunReport: Sendable, Equatable {
  public var rendered = 0, alreadyRendered = 0, blocked: [String] = [], failed: [String] = []
}
public struct RenderDeletion: Sendable, Equatable {
  public enum Scope: Sendable, Equatable { case project(UUID), library }
  public var scope: Scope, unusedOnly: Bool
  public init(scope: Scope, unusedOnly: Bool) { self.scope = scope; self.unusedOnly = unusedOnly }
}
public struct RenderInventory: Sendable, Equatable {
  public var current: [UUID: Set<RenderKey>]
  public var unreadable: Set<UUID>
  public var complete: Bool
  public init(current: [UUID: Set<RenderKey>], unreadable: Set<UUID>, complete: Bool) {
    self.current = current; self.unreadable = unreadable; self.complete = complete
  }
}
public struct RenderDeletionReport: Sendable, Equatable { public var files = 0; public var bytes: Int64 = 0 }
public enum RenderInputs {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var revision: UInt64 = 0
  public static var generation: UInt64 { lock.withLock { revision } }
  public static func changed() { lock.withLock { revision &+= 1 } }
}
public struct RenderStore: Sendable {
  public static let folderName = "Render Files"
  public let root: URL
  public init(root: URL) { self.root = root }
  public static func library() throws -> RenderStore {
    RenderStore(root: try LibraryLocator.shared.resolve(folderName))
  }
  private static let lock = NSLock()
  nonisolated(unsafe) private static var revision: UInt64 = 0
  public static var generation: UInt64 { lock.withLock { revision } }
  public func url(_ key: RenderKey, project: UUID) -> URL {
    root.appendingPathComponent(project.uuidString, isDirectory: true).appendingPathComponent(key.hex + ".mov")
  }
  public func renderState(for range: Range<Time>, in map: RenderMap) -> [RenderSpan] {
    guard !range.isEmpty else { return [] }
    var spans: [RenderSpan] = []
    for chunk in map.chunks {
      let a = max(range.lowerBound, chunk.start), b = min(range.upperBound, (try? chunk.start + chunk.duration) ?? chunk.start)
      guard b > a else { continue }
      let state: RenderSpanState = chunk.key.map { chunk.blocked == nil && exists($0, project: map.projectID) ? .rendered : .unrendered } ?? .plain
      if let last = spans.last, last.end == a, last.state == state {
        spans[spans.count - 1] = RenderSpan(start: last.start, end: b, state: state)
      } else { spans.append(RenderSpan(start: a, end: b, state: state)) }
    }
    return spans
  }
  func exists(_ key: RenderKey, project: UUID) -> Bool {
    let file = url(key, project: project)
    return (try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).map { $0.isRegularFile == true && $0.isSymbolicLink != true } ?? false
  }
  private func folder(_ project: UUID) -> URL { root.appendingPathComponent(project.uuidString, isDirectory: true) }
  private static func bump() { lock.withLock { revision &+= 1 } }
  private func cleanPartials(_ directory: URL) throws {
    guard FileManager.default.fileExists(atPath: directory.path) else { return }
    for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) where file.lastPathComponent.hasPrefix(".partial-") {
      let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      if info.isRegularFile == true && info.isSymbolicLink != true { try FileManager.default.removeItem(at: file) }
    }
  }
  public func render(_ range: Range<Time>, current: @escaping @Sendable () async -> (Project, RenderResources)?,
    committed: @escaping @Sendable (RenderChunk) async -> Void) async throws -> RenderRunReport {
    var report = RenderRunReport(), tried = Set<RenderKey>(), known = Set<RenderKey>(), cleaned = Set<UUID>()
    var retained: [RenderChunkWriter.Retained] = []
    defer { withExtendedLifetime(retained) {} }
    while !range.isEmpty {
      try Task.checkCancellation()
      guard var (project, resources) = await current() else { break }
      project.timelineHistory = []
      let map = try RenderMap.make(project, resources: resources)
      if cleaned.insert(project.id).inserted {
        try FileManager.default.createDirectory(at: folder(project.id), withIntermediateDirectories: true)
        try cleanPartials(folder(project.id))
      }
      var next: RenderChunk?
      for chunk in map.chunks {
        guard try chunk.start < range.upperBound && (chunk.start + chunk.duration) > range.lowerBound else { continue }
        guard let key = chunk.key else { continue }
        if let blocked = chunk.blocked {
          if tried.insert(key).inserted { report.blocked.append("\(chunk.start): \(blocked)"); print("RENDER BLOCKED start=\(chunk.start) key=\(key) \(blocked)") }
          continue
        }
        if exists(key, project: project.id) {
          if known.insert(key).inserted { report.alreadyRendered += 1 }
          continue
        }
        if !tried.contains(key) { next = chunk; break }
      }
      guard let chunk = next, let key = chunk.key else { break }
      tried.insert(key)
      let partial = folder(project.id).appendingPathComponent(".partial-\(UUID()).mov")
      do {
        let plan = try RenderPlan.make(project), boundaries = try plan.unitBoundaries()
        guard let unit = boundaries.last(where: { $0 <= chunk.start }) else { throw RenderChunkFailure.invalid("Chunk has no render unit") }
        let nodes = try RenderIdentity.active(plan.roots, at: unit)
        let captions = project.captions?.enabled == true ? CaptionLayout.layout(project: project).table : nil
        let inputs = try RenderIdentity.capture(project: project, plan: plan, nodes: nodes, resources: resources,
          captions: captions, unitStart: unit, start: chunk.start, duration: chunk.duration)
        guard inputs.key == key, inputs.blocked == nil else { throw RenderChunkFailure.changed("Inputs changed before encoding") }
        print("RENDER CHUNK start=\(chunk.start) duration=\(chunk.duration) key=\(key)")
        if let ownership = try await RenderChunkWriter.write(project, resources: resources, chunk: chunk, to: partial) { retained.append(ownership) }
        try Task.checkCancellation()
        guard try RenderFault.on("EB_FAULT_RENDER_NO_REVISION") || inputs.verify(resources: resources) else {
          throw RenderChunkFailure.changed("Source or LUT changed while rendering; render discarded")
        }
        let destination = url(key, project: project.id)
        if exists(key, project: project.id) { try FileManager.default.removeItem(at: partial) }
        else { try FileManager.default.moveItem(at: partial, to: destination); Self.bump() }
        report.rendered += 1; known.insert(key)
        print("RENDER COMMIT key=\(key)")
        await committed(chunk)
      } catch {
        if !RenderFault.on("EB_FAULT_RENDER_KEEP_PARTIAL") { try? FileManager.default.removeItem(at: partial) }
        if error is CancellationError || Task.isCancelled { throw CancellationError() }
        let reason = "\(chunk.start): \(error)"
        report.failed.append(reason); print("RENDER FAILED key=\(key) \(reason)")
      }
    }
    return report
  }
  public func deleteFiles(_ request: RenderDeletion, inventory: RenderInventory) throws -> RenderDeletionReport {
    var report = RenderDeletionReport()
    defer { Self.bump() }
    guard FileManager.default.fileExists(atPath: root.path) else { return report }
    let folders: [URL]
    switch request.scope {
    case .project(let id): folders = [folder(id)]
    case .library: folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    }
    for directory in folders {
      guard let id = UUID(uuidString: directory.lastPathComponent), !inventory.unreadable.contains(id),
        FileManager.default.fileExists(atPath: directory.path) else { continue }
      let info = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard info.isDirectory == true, info.isSymbolicLink != true else { continue }
      let current = inventory.current[id]
      if current == nil {
        guard case .library = request.scope, inventory.complete else { continue }
      }
      for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) {
        let name = file.lastPathComponent, partial = name.hasPrefix(".partial-")
        let hex = String(name.dropLast(4))
        let render = name.hasSuffix(".mov") && hex.count == 64 && hex.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        guard partial || render else { continue }
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
        if request.unusedOnly && !partial, current?.contains(where: { $0.hex == hex }) == true { continue }
        try FileManager.default.removeItem(at: file)
        report.files += 1; report.bytes += Int64(values.fileSize ?? 0)
        print("RENDER DELETE project=\(id) file=\(name) bytes=\(values.fileSize ?? 0)")
      }
      if (try FileManager.default.contentsOfDirectory(atPath: directory.path)).isEmpty { try FileManager.default.removeItem(at: directory) }
    }
    // Negative control for project ownership: it must really remove the same key in a peer folder.
    if RenderFault.on("EB_FAULT_RENDER_DELETE_IGNORES_OWNER"), case .project(let id) = request.scope {
      for directory in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where directory.lastPathComponent != id.uuidString {
        guard UUID(uuidString: directory.lastPathComponent) != nil else { continue }
        for key in inventory.current[UUID(uuidString: directory.lastPathComponent)!] ?? [] {
          let file = directory.appendingPathComponent(key.hex + ".mov")
          if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
      }
    }
    return report
  }
}

public enum RenderChunkFailure: Error, CustomStringConvertible, Sendable {
  case invalid(String), changed(String), unavailable(String)
  public var description: String {
    switch self { case .invalid(let reason), .changed(let reason), .unavailable(let reason): return reason }
  }
}

/// Owned by one chunk invocation. No reader, writer, package or sample is kept by
/// the store; the next chunk starts only after this scope releases its objects.
private enum RenderChunkWriter {
  struct Retained: @unchecked Sendable {
    let package: CompositionPackage, reader: ExportWindowReader, writer: AVAssetWriter
    let receipt: ComposedFrameReceipt, image: CVPixelBuffer
  }
  static func write(_ project: Project, resources: RenderResources, chunk: RenderChunk, to partial: URL) async throws -> Retained? {
    let size = RenderFormat.size(project: CGSize(width: project.settings.width, height: project.settings.height))
    var options = ExportOptions(width: Int(size.width), height: Int(size.height))
    options.codec = .proResLT; options.voiceStem = false; options.sfxStem = false; options.captionsFile = false
    let mark = ColorKernelDiagnostics.shared.mark(), receipts = ColorReceiptGroup()
    var pictureProject = project
    if RenderFault.on("EB_FAULT_RENDER_GRADE"), !pictureProject.root.items.isEmpty {
      for i in pictureProject.root.items[0].effects.indices {
        if case .colorWheels(var grade) = pictureProject.root.items[0].effects[i].payload {
          grade.exposure += 0.05; pictureProject.root.items[0].effects[i].payload = .colorWheels(grade); break
        }
      }
    }
    let package = try await CompositionBuilder().build(pictureProject, media: .original, resources: resources.tracking(receipts), previewPolicy: .committedOnly)
    guard !package.usesProxies else { throw RenderChunkFailure.invalid("Render requires original media") }
    let chunkEnd = try chunk.start + chunk.duration
    let activeIDs = Set(RenderIdentity.flattened(package.plan.roots).filter { $0.start < chunkEnd && ((try? $0.end) ?? .zero) > chunk.start }.map(\.itemID))
    let relevant = package.diagnostics.filter { activeIDs.contains($0.itemID) }
    guard relevant.isEmpty else { throw RenderChunkFailure.unavailable(relevant.map(\.description).joined(separator: "; ")) }
    let guardColor = try ExportColorGuard(package: package, project: project, mark: mark, receipts: receipts)
    let rate = project.settings.frameRate, first = TimelineAccess.frames(chunk.start, rate: rate)
    let count = TimelineAccess.frames(chunk.duration, rate: rate)
    let shift: Int64 = RenderFault.on("EB_FAULT_RENDER_FRAME_SHIFT") ? 1 : 0
    let video = ExportVideoComposition.make(package, options: options)
    let writer = try AVAssetWriter(outputURL: partial, fileType: .mov)
    writer.movieTimeScale = RenderFault.on("EB_FAULT_RENDER_MOVIE_CLOCK") ? 600 : rate.numerator
    var writerSettings = options.videoSettings(rate: rate)
    writerSettings[AVVideoCodecKey] = RenderFormat.codec
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: writerSettings)
    input.expectsMediaDataInRealTime = false; input.mediaTimeScale = rate.numerator
    guard writer.canAdd(input) else { throw RenderChunkFailure.unavailable("Render video writer unavailable") }
    writer.add(input)
    let watchdog = ExportWatchdog(ExportLimits(stallSeconds: 60))
    watchdog.start { message in print("RENDER \(message)") }
    defer { watchdog.stop() }
    let stopWriter: @Sendable () -> Void = {
      try? AVWriterGuard.configuration { if writer.status == .writing { writer.cancelWriting() } }
    }
    let reader = try ExportWindowReader(package: package, video: video, frames: first + count + shift,
      watchdog: watchdog, stopWriter: stopWriter, first: first + shift)
    defer { reader.close() }
    let surface = try ExportSurface(options)
    var last: (ComposedFrameReceipt, CVPixelBuffer)?
    do {
      guard try AVWriterGuard.configuration({ writer.startWriting() }) else { throw writer.error ?? RenderError.missingFrame }
      writer.startSession(atSourceTime: .zero)
      for local in 0..<count {
        try watchdog.check()
        while !input.isReadyForMoreMediaData {
          try watchdog.check()
          if writer.status == .failed { throw writer.error ?? RenderError.missingFrame }
          try await Task.sleep(for: .milliseconds(2))
        }
        let (receipt, image) = try await reader.next(frame: first + local + shift)
        if RenderFault.on("EB_FAULT_RENDER_LEAK") { last = (receipt, image) }
        try guardColor.check()
        let pixel = try await surface.convert(receipt.buffer)
        try autoreleasepool {
          var format: CMVideoFormatDescription?
          guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel, formatDescriptionOut: &format) == noErr, let format else { throw RenderError.missingFrame }
          var timing = CMSampleTimingInfo(duration: try rate.frame.cmTime, presentationTimeStamp: try rate.time(local).cmTime, decodeTimeStamp: .invalid)
          var sample: CMSampleBuffer?
          guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { throw RenderError.missingFrame }
          guard try AVWriterGuard.configuration({ input.append(sample) }) else { throw writer.error ?? RenderError.missingFrame }
        }
        watchdog.touch("render frame", "local=\(local)/\(count) global=\(first + local)")
      }
      reader.close()
      watchdog.setInterrupt(stopWriter)
      try AVWriterGuard.configuration { input.markAsFinished(); writer.endSession(atSourceTime: chunk.duration.cmTime) }
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
          do { try AVWriterGuard.configuration { writer.finishWriting { c.resume() } } } catch { c.resume(throwing: error) }
        }
      } onCancel: { stopWriter() }
      try Task.checkCancellation()
      guard writer.status == .completed else { throw writer.error ?? RenderError.missingFrame }
      try await guardColor.verifyBeforeInstall()
      let encodedDuration = try await AVURLAsset(url: partial).load(.duration)
      guard CMTimeCompare(encodedDuration, chunk.duration.cmTime) == 0 else {
        throw RenderChunkFailure.invalid("Render movie clock differs from project frames: \(encodedDuration) vs \(chunk.duration)")
      }
      if let last { return Retained(package: package, reader: reader, writer: writer, receipt: last.0, image: last.1) }
      return nil
    } catch {
      reader.close()
      try? AVWriterGuard.configuration { if writer.status == .writing { writer.cancelWriting() } }
      throw error
    }
  }
}
