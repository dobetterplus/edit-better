@preconcurrency import AVFoundation
import Foundation

/// A bounded local reader handles distant/all-intra proxy jumps. An open,
/// locally rebased sample cursor handles nearby forward motion. Both retain the
/// same pre-output float compositor receipt; a four-frame ring handles wobble.
public struct TimedSkimFrame: @unchecked Sendable {
  public let frame: ComposedViewerFrame, started: Double, finished: Double
  public let imageConversionSeconds: Double
}
/// The skim's reader owner. A request still unanswered after `stallSeconds` abandons its cursor rather than
/// cancelling it: AVAssetReader.h says cancelReading "should not be called concurrently with any calls to
/// copyNextSampleBuffer" (SIGSEGV 10/11), and a hung read never returns to let anyone cancel it. The stalled
/// cursor finishes on its own actor if its read ever returns, and that answer is dropped; the request is retried
/// once on a fresh cursor. Every read holds a process-wide slot (`SkimReadSlots`, shared by all renderers, so a
/// rebuild never resets it) from before it starts until it really returns: at most two readers are ever blocked.
public final class SkimFrameRenderer: @unchecked Sendable {
  /// The old skim watchdog's 2 s; release 6K skim frames measured at most ~0.6 s under load (diag-skimcrash-1012).
  public static let stallSeconds = 2.0
  private let package: CompositionPackage, collectStatistics: Bool
  private let stallSeamForChecks: (@Sendable () -> Void)?
  private let lock = NSLock()
  private var cursor: SkimCursor, stalled = false
  /// `stallSeamForChecks` runs on the deadline thread after it wins and before the cursor is marked (ordering proof only).
  public init(_ package: CompositionPackage, collectStatistics: Bool = false, stallSeamForChecks: (@Sendable () -> Void)? = nil) {
    self.package = package
    self.collectStatistics = collectStatistics
    self.stallSeamForChecks = stallSeamForChecks
    cursor = SkimCursor(package, collectStatistics: collectStatistics)
  }
  public func timedFrame(at time: Time) async throws -> TimedSkimFrame {
    let priority = ThumbnailBudget.shared.beginInteractive()
    defer { ThumbnailBudget.shared.endInteractive(priority) }
    do { return try await request { try await $0.timedFrame(at: time) } } catch is SkimReaderStalled {
      try Task.checkCancellation()
      return try await request { try await $0.timedFrame(at: time) }
    }
  }
  public func frame(at time: Time) async throws -> ComposedViewerFrame { try await timedFrame(at: time).frame }
  /// A fresh cursor holds nothing to invalidate, so when the clear can't run (stalled, refused, cancelled)
  /// the next skim starts a fresh cursor instead of keeping saved frames from before the change.
  public func invalidate(ranges: [Range<Time>], belowFaceGeneration generation: UInt64) async {
    if (try? await request { await $0.invalidate(ranges: ranges, belowFaceGeneration: generation) }) == nil {
      lock.withLock { stalled = true }
    }
  }
  private func request<T: Sendable>(_ body: @escaping @Sendable (SkimCursor) async throws -> T) async throws -> T {
    let current = try lock.withLock { () throws -> SkimCursor in
      if stalled {
        cursor = SkimCursor(package, collectStatistics: collectStatistics)   // opens no reader until it is asked
        stalled = false
      }
      return cursor
    }
    let answer = SkimAnswer<T>()
    let work = Task {
      do {
        try await SkimReadSlots.shared.acquire(current)   // before any read starts
        let outcome: Result<T, Error>
        do { outcome = .success(try await body(current)) } catch { outcome = .failure(error) }
        SkimReadSlots.shared.release(current)   // the read really returned (on time, or late after a stall)
        answer.settle(outcome)
      } catch { answer.settle(.failure(error)) }
    }
    let deadline = DispatchWorkItem { [weak self, weak current] in
      // Claim, mark, THEN resume: the waiter's retry must never find this cursor unmarked.
      answer.settle(.failure(SkimReaderStalled())) {
        work.cancel()   // a request still waiting for a slot gives up; a blocked read is never cancelled under AVFoundation
        self?.stallSeamForChecks?()
        if let current { self?.markStalled(current) }
      }
    }
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Self.stallSeconds, execute: deadline)
    defer { deadline.cancel() }
    return try await withTaskCancellationHandler { try await answer.value } onCancel: { work.cancel() }
  }
  private func markStalled(_ stalledCursor: SkimCursor) {
    let hung = SkimReadSlots.shared.markHung(stalledCursor)
    lock.withLock { if cursor === stalledCursor { stalled = true } }
    try? FileHandle.standardError.write(contentsOf: Data("SKIM READER STALLED after \(Self.stallSeconds) s; set aside uncancelled; \(hung) of 2 read slots held by hung reads\n".utf8))
  }
}
/// Process-wide read slots, shared by every renderer: a cursor holds one from before its read starts until that read
/// returns (requests queued on the same cursor share its slot: one blocked thread per cursor). Two slots, so at most
/// two readers are ever blocked. A third cursor waits for a slot within its request's deadline (normally one frame);
/// when both holders are already known hung it is refused at once.
final class SkimReadSlots: @unchecked Sendable {
  static let shared = SkimReadSlots()
  static let limit = 2
  private final class Holder { weak var cursor: SkimCursor?; var requests = 1, hung = false; init(_ c: SkimCursor) { cursor = c } }
  private enum Admission { case admitted, full, refused }
  private let lock = NSLock()
  private var holders: [Holder] = []
  func acquire(_ cursor: SkimCursor) async throws {
    while true {
      let admission = lock.withLock { () -> Admission in
        if let holder = holders.first(where: { $0.cursor === cursor }) { holder.requests += 1; return .admitted }
        if holders.count < Self.limit { holders.append(Holder(cursor)); return .admitted }
        return holders.allSatisfy(\.hung) ? .refused : .full
      }
      switch admission {
      case .admitted: return
      case .refused: throw SkimReaderStalled()
      case .full: try await Task.sleep(nanoseconds: 5_000_000)   // ends on cancel (deadline) or when a read returns
      }
    }
  }
  func release(_ cursor: SkimCursor) {
    lock.withLock {
      guard let index = holders.firstIndex(where: { $0.cursor === cursor }) else { return }
      holders[index].requests -= 1
      if holders[index].requests == 0 { holders.remove(at: index) }
    }
  }
  func markHung(_ cursor: SkimCursor) -> Int {
    lock.withLock {
      holders.first(where: { $0.cursor === cursor })?.hung = true
      return holders.filter(\.hung).count
    }
  }
}
public struct SkimReaderStalled: Error, CustomStringConvertible {
  public var description: String { "Skimming paused: the video reader stopped responding. The viewer shows the playhead frame until it recovers." }
}
/// One answer per request: the cursor's result or the stall deadline, whichever claims it first. The winner's
/// `won` step runs before the answer is visible to the waiter, and the answer is handed over, never kept.
private final class SkimAnswer<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var claimed = false, early: Result<T, Error>?, waiter: CheckedContinuation<T, Error>?
  func settle(_ outcome: Result<T, Error>, won: () -> Void = {}) {
    guard lock.withLock({ () -> Bool in defer { claimed = true }; return !claimed }) else { return }
    won()
    let waiting = lock.withLock { () -> CheckedContinuation<T, Error>? in
      defer { waiter = nil }
      if waiter == nil { early = outcome }
      return waiter
    }
    waiting?.resume(with: outcome)
  }
  var value: T {
    get async throws {
      try await withCheckedThrowingContinuation { continuation in
        let ready = lock.withLock { () -> Result<T, Error>? in
          defer { early = nil }
          if early == nil { waiter = continuation }
          return early
        }
        if let ready { continuation.resume(with: ready) }
      }
    }
  }
}
actor SkimCursor {
  private let package: CompositionPackage
  private var reader: AVAssetReader?, output: AVAssetReaderVideoCompositionOutput?,
    store: ExportFrameStore?
  private var cursorPosition: Time?
  private var previous: Time?, offset = Time.zero, end = Time.zero,
    frames: [ComposedViewerFrame] = []
  private let collectStatistics: Bool
  private var decodedFrames = 0, sampleConversion = false
  private var conversionSeconds = -1.0
  public init(_ package: CompositionPackage, collectStatistics: Bool = false) {
    self.package = package
    self.collectStatistics = collectStatistics
  }
  public func timedFrame(at time: Time) async throws -> TimedSkimFrame {
    let started = collectStatistics ? ProcessInfo.processInfo.systemUptime : 0
    conversionSeconds = -1
    let result = try await frame(at: time)
    return TimedSkimFrame(frame: result, started: started,
      finished: collectStatistics ? ProcessInfo.processInfo.systemUptime : 0,
      imageConversionSeconds: conversionSeconds)
  }
  public func frame(at requested: Time) async throws -> ComposedViewerFrame {
    let rate = package.plan.settings.frameRate
    let time = try rate.floor(requested)
    defer { previous = time }
    if let cached = frames.first(where: { $0.time == time }) { return cached }
    let nearby = previous.map { time > $0 && time <= ((try? $0 + rate.time(8)) ?? .zero) } ?? false
    // Far targets use a one-frame local reader: no unused generator CGImage
    // followed by a second receipt readback. Nearby forward targets keep an
    // eight-frame cursor, with the identical float compositor/colour path.
    if !nearby || reader?.status != .reading || time >= end || cursorPosition.map({ time <= $0 }) == true {
      reader?.cancelReading()
      store?.close()
      let total = TimelineAccess.frames(package.plan.duration, rate: rate)
      let start = TimelineAccess.frames(time, rate: rate)
      let factory = try ExportWindowReader(
        package: package, video: package.videoComposition, frames: total,
        windowSize: nearby ? 8 : 1,
        watchdog: ExportWatchdog())
      let prepared = try await factory.prepare(start: start)
      let r = try AVAssetReader(asset: prepared.composition)
      let tracks = package.videoTracks.compactMap {
        prepared.composition.track(withTrackID: $0.trackID)
      }
      let o = AVAssetReaderVideoCompositionOutput(
        videoTracks: tracks,
        videoSettings: [
          kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf,
          kCVPixelBufferMetalCompatibilityKey as String: true,
          kCVPixelBufferWidthKey as String: Int(package.videoComposition.renderSize.width),
          kCVPixelBufferHeightKey as String: Int(package.videoComposition.renderSize.height),
        ])
      o.videoComposition = prepared.video
      o.alwaysCopiesSampleData = false
      guard r.canAdd(o) else { throw RenderError.missingFrame }
      r.add(o)
      r.timeRange = CMTimeRange(start: .zero, duration: prepared.duration.cmTime)
      guard r.startReading() else { throw r.error ?? RenderError.missingFrame }
      reader = r
      output = o
      store = prepared.store
      cursorPosition = nil
      offset = prepared.offset
      end = try offset + prepared.duration
    }
    let r = reader!
    let o = output!
    let receipts = store!
    let base = offset
    // A cancel is seen once the in-flight sample returns (never cancelReading under it, see
    // SkimFrameRenderer); the cursor stays valid and every cancelReading stays on this actor.
    while let sample = o.copyNextSampleBuffer() {
      try Task.checkCancellation()
      guard ExportVideoSamples.isPicture(sample) else { continue }
      let pts = try Time(CMSampleBufferGetPresentationTimeStamp(sample)) + base
      cursorPosition = pts
      let receipt = try receipts.take(at: pts)
      if pts < time { continue }
      guard pts == time else {
        throw EditError.invalid("Skim cursor missed exact target: \(pts) vs \(time)")
      }
      decodedFrames += 1
      sampleConversion = collectStatistics && decodedFrames % 16 == 1
      let conversionBegan = sampleConversion ? ProcessInfo.processInfo.systemUptime : 0
      let image = try CompositorDisplayImage.make(
        receipt.buffer, engine: MetalFrameEngine.shared())
      if sampleConversion { conversionSeconds = ProcessInfo.processInfo.systemUptime - conversionBegan }
      var result = ComposedViewerFrame(time: time, image: image, buffer: receipt.buffer)
      // The compositor's own capture for these pixels (nil under .committedOnly); metadata only, never drives a picture.
      result.previewGenerations = receipt.previewGenerations
      result.faceStatus = receipt.faceStatus
      retain(result)
      return result
    }
    reader = nil
    output = nil
    store = nil
    throw r.error ?? RenderError.missingFrame
  }
  public func invalidate(ranges: [Range<Time>], belowFaceGeneration generation: UInt64) {
    frames.removeAll { frame in ranges.contains { $0.contains(frame.time) } && (frame.faceStatus == nil || frame.faceStatus!.faceDataGeneration < generation) }
    // Queued receipts in the changed window must not escape through the cursor.
    if ranges.contains(where: { $0.lowerBound < end && $0.upperBound > offset }) {
      reader?.cancelReading();store?.close();reader=nil;output=nil;store=nil;cursorPosition=nil;previous=nil
    }
  }
  private func retain(_ frame: ComposedViewerFrame) {
    frames.append(frame)
    if frames.count > 4 { frames.removeFirst() }
  }
}

/// The blocking speculative worker was removed under accepted R4-004.
/// Keep the coordinator's switch visible, without pretending mode 1 is active.
public enum SkimPrefetchConfiguration {
  public static func receipt(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
    let requested = environment["EDITBETTER_SKIM_PREFETCH"] == "1"
    return "prefetchRequested=\(requested ? 1 : 0) prefetchEffective=0 prefetchImplementation=removed"
  }
}
