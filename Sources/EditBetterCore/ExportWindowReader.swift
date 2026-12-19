@preconcurrency import AVFoundation
import Foundation

/// Native reader windows are rebased to a local zero clock. The compositor
/// receipt retains the global project time; media edits are cropped/rebased too.
public struct PreparedExportWindow: @unchecked Sendable {
  public let frames:Range<Int64>, offset:Time, duration:Time, composition:AVMutableComposition, video:AVMutableVideoComposition
  public let store:ExportFrameStore
}
public final class ExportWindowReader: @unchecked Sendable {
  private let package:CompositionPackage, template:AVMutableVideoComposition
  private let total:Int64, windowSize:Int64, watchdog:ExportWatchdog
  private let pixelFormat:OSType, metalCompatible:Bool
  private let stopWriter:(@Sendable () -> Void)?
  private var reader:AVAssetReader?, output:AVAssetReaderVideoCompositionOutput?, store:ExportFrameStore?
  private var end:Int64 = 0, expected:Int64 = 0
  private let gate = ReaderInterruptGate()
  public init(package:CompositionPackage, video:AVMutableVideoComposition, frames:Int64,
    windowSize:Int64 = ExportVideoWindow.count, watchdog:ExportWatchdog,
    stopWriter:(@Sendable () -> Void)? = nil, pixelFormat:OSType = kCVPixelFormatType_64RGBAHalf, metalCompatible:Bool = true, first:Int64 = 0) throws {
    guard windowSize > 0 && windowSize <= 64 else { throw EditError.invalid("Reader window must contain 1...64 frames") }
    guard first >= 0 && first <= frames else { throw EditError.invalid("Reader first frame is outside its range") }
    expected = first; end = first
    self.package = package; template = video; total = frames; self.windowSize = windowSize
    self.watchdog = watchdog; self.stopWriter = stopWriter; self.pixelFormat = pixelFormat; self.metalCompatible = metalCompatible
  }
  public var diagnostic:String { "globalNext=\(expected) windowEnd=\(end) reader=\(reader?.status.rawValue ?? -1) \(store?.diagnostic ?? "no open window")" }
  private func open(_ start:Int64) async throws {
    if let output, let reader {
      // Consume EOS, rather than cancelling an undrained reader immediately
      // before opening a successor which may reuse native compositor resources.
      watchdog.touch("drain video window",diagnostic)
      while let sample = output.copyNextSampleBuffer() {
        guard !ExportVideoSamples.isPicture(sample) else { throw EditError.invalid("Reader produced extra window picture: \(diagnostic)") }
      }
      guard reader.status == .completed else { throw reader.error ?? EditError.invalid("Reader window did not complete: \(diagnostic)") }
    }
    store?.close()
    let prepared = try await prepare(start: start)
    let range = prepared.frames, offset = prepared.offset, duration = prepared.duration
    let local = prepared.composition, video = prepared.video, nextStore = prepared.store
    let next = try AVAssetReader(asset:local)
    let tracks = package.videoTracks.compactMap { local.track(withTrackID:$0.trackID) }
    let pictures = try AVWriterGuard.configuration {
      guard !tracks.isEmpty else { throw EditError.invalid("Reader window has no timing track") }
      return AVAssetReaderVideoCompositionOutput(videoTracks:tracks,videoSettings:
        [kCVPixelBufferPixelFormatTypeKey as String:pixelFormat,kCVPixelBufferMetalCompatibilityKey as String:metalCompatible])
    }
    pictures.videoComposition = video; pictures.alwaysCopiesSampleData = false
    guard next.canAdd(pictures) else { throw EditError.invalid("Export window output unavailable") }
    next.add(pictures); next.timeRange = CMTimeRange(start:.zero,duration:duration.cmTime)
    let stopWriter = stopWriter
    watchdog.touch("open local video window","global=\(range) offset=\(offset) local=\(next.timeRange) \(nextStore.diagnostic)")
    print("EXPORT WINDOW global=\(range) local=\(next.timeRange) offset=\(offset) clockSource=0 instructions=\(video.instructions.map(\.timeRange))")
    let gate = gate
    watchdog.setInterrupt { gate.halt(next) { nextStore.close() }; stopWriter?() }
    guard let started = gate.start(next) else { throw EditError.invalid("Export interrupted: \(diagnostic)") }
    guard started else { throw next.error ?? RenderError.missingFrame }
    reader = next; output = pictures; store = nextStore; end = range.upperBound
  }
  /// App and CPU validation share the exact local composition/clock factory.
  public func prepare(start:Int64) async throws -> PreparedExportWindow {
    guard start >= 0 && start < total else { throw EditError.invalid("Window starts outside project") }
    let range = start..<min(total,start+windowSize), rate = package.plan.settings.frameRate
    let offset = try rate.time(start), duration = try rate.time(Int64(range.count))
    let globalRange = CMTimeRange(start:offset.cmTime,duration:duration.cmTime)
    let local = package.composition.mutableCopy() as! AVMutableComposition
    let clockID = package.videoTracks.last!.trackID
    if let old = local.track(withTrackID:clockID) { local.removeTrack(old) }
    let originalDuration = local.duration
    let globalEnd = CMTimeRangeGetEnd(globalRange)
    if CMTimeCompare(originalDuration,globalEnd) > 0 {
      local.removeTimeRange(CMTimeRange(start:globalEnd,duration:CMTimeSubtract(originalDuration,globalEnd)))
    }
    if start > 0 { local.removeTimeRange(CMTimeRange(start:.zero,duration:offset.cmTime)) }
    guard let clock = local.addMutableTrack(withMediaType:.video,preferredTrackID:clockID) else { throw RenderError.missingFrame }
    let source = try await CompositionClock.shared.video(rate:rate,duration:duration)
    try clock.insertTimeRange(CMTimeRange(start:.zero,duration:try rate.frame.cmTime),of:source,at:.zero)
    clock.scaleTimeRange(CMTimeRange(start:.zero,duration:try rate.frame.cmTime),toDuration:duration.cmTime)
    let nextStore = ExportFrameStore(capacity:Int(windowSize)+2)
    let delivery = CompositorFrameDelivery(historyLimit:0,sink:{nextStore.publish($0)})
    let video = template.mutableCopy() as! AVMutableVideoComposition
    video.instructions = template.instructions.compactMap { instruction in
      let original = instruction as! FrameInstruction
      let intersection = CMTimeRangeGetIntersection(original.timeRange,otherRange:globalRange)
      guard intersection.isValid && CMTimeCompare(intersection.duration,.zero) > 0 else { return nil }
      return original.window(range:CMTimeRange(start:CMTimeSubtract(intersection.start,offset.cmTime),duration:intersection.duration),
        offset:offset,delivery:delivery)
    }
    return PreparedExportWindow(frames:range,offset:offset,duration:duration,composition:local,video:video,store:nextStore)
  }
  public func next(frame:Int64) async throws -> (ComposedFrameReceipt,CVPixelBuffer) {
    guard frame == expected && frame < total else { throw EditError.invalid("Export window read out of order: \(frame), \(diagnostic)") }
    try watchdog.check()
    if frame >= end { try await open(frame) }
    watchdog.touch("read exact video frame","frame=\(frame) \(diagnostic)")
    var decoded = output!.copyNextSampleBuffer()
    while let sample = decoded, !ExportVideoSamples.isPicture(sample) { decoded = output!.copyNextSampleBuffer() }
    guard let sample = decoded, let pixel = CMSampleBufferGetImageBuffer(sample) else {
      throw reader?.error ?? EditError.invalid("Window ended early: \(diagnostic)")
    }
    let receipt = try store!.take(at:package.plan.settings.frameRate.time(frame))
    expected += 1
    return (receipt,pixel)
  }
  public func close() { watchdog.setInterrupt(nil); gate.halt(reader) { store?.close() } }
  deinit { close() }
}
/// The watchdog's timeout interrupt runs on its own queue. AVAssetReader must not be cancelled
/// while another thread is inside startReading (crash 10/3), and the interrupt must never wait on
/// that call, which may itself be the hang. An interrupt during a start is deferred to the opener,
/// which cancels on its own thread once startReading returns; once halted, no window may start.
final class ReaderInterruptGate: @unchecked Sendable {
  private let lock = NSLock()
  private var halted = false, starting = false
  private weak var cancelled: AVAssetReader?
  /// nil when an interrupt halted the gate before or during the start.
  func start(_ reader: AVAssetReader) -> Bool? {
    guard lock.withLock({ () -> Bool in
      if halted { return false }
      starting = true; return true
    }) else { return nil }
    let started = reader.startReading()
    let interrupted = lock.withLock { () -> Bool in starting = false; return halted }
    if interrupted { cancel(reader); return nil }
    return started
  }
  /// Halts the gate, runs `body`, and cancels `reader` unless a start is in flight.
  func halt(_ reader: AVAssetReader?, _ body: () -> Void) {
    let inFlight = lock.withLock { () -> Bool in halted = true; return starting }
    body()
    if !inFlight, let reader { cancel(reader) }
  }
  private func cancel(_ reader: AVAssetReader) {
    let first = lock.withLock { () -> Bool in
      guard cancelled !== reader else { return false }
      cancelled = reader; return true
    }
    if first { reader.cancelReading() }
  }
}
