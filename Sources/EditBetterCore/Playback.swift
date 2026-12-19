@preconcurrency import AVFoundation
import CoreImage
import Foundation

/// Pure seek bookkeeping shared by the player and unattended navigation checks.
public struct SeekTargets: Sendable {
  public private(set) var position: Time
  public private(set) var pending: Time?, inFlight: Time?
  public var requested: Time { pending ?? inFlight ?? position }
  public init(position: Time = .zero) { self.position = position }
  public mutating func request(_ target: Time, rate: FrameRate, duration: Time) throws {
    let last = try max(.zero, duration - rate.frame)
    pending = try rate.floor(min(max(.zero, target), last))
  }
  public mutating func step(_ frames: Int64, rate: FrameRate, duration: Time) throws {
    try request(requested + rate.time(frames), rate: rate, duration: duration)
  }
  public mutating func editPoint(_ points: [Time], forward: Bool, rate: FrameRate, duration: Time)
    throws
  {
    let base = requested
    let next = forward ? points.first { $0 > base } : points.last { $0 < base }
    if let next { try request(next, rate: rate, duration: duration) }
  }
  @discardableResult public mutating func coalescePending() -> Bool {
    guard let inFlight, pending == inFlight else { return false }
    pending = nil
    return true
  }
  public mutating func begin() -> Time? {
    guard inFlight == nil, let pending else { return nil }
    self.pending = nil
    inFlight = pending
    return pending
  }
  public mutating func finish(_ success: Bool) {
    if success, pending == nil, let inFlight { position = inFlight }
    inFlight = nil
  }
  public mutating func observed(_ time: Time) {
    if pending == nil && inFlight == nil { position = time }
  }
}
public struct TransportSnapshot: Sendable, Equatable {
  public var position: Time
  public var rangeIn: Time?, rangeOut: Time?
  public var rate: Float
  public var selectionEnd: Time?
  public init(
    position: Time, rangeIn: Time? = nil, rangeOut: Time? = nil,
    rate: Float = 0, selectionEnd: Time? = nil
  ) {
    self.position = position
    self.rangeIn = rangeIn
    self.rangeOut = rangeOut
    self.rate = rate
    self.selectionEnd = selectionEnd
  }
  public func clamped(to duration: Time, frameRate: FrameRate) throws -> TransportSnapshot {
    let last = try max(.zero, duration - frameRate.frame)
    func align(_ t: Time?, limit: Time) throws -> Time? {
      try t.map { try frameRate.floor(min(max(.zero, $0), limit)) }
    }
    var result = self
    result.position = try frameRate.floor(min(max(.zero, position), last))
    result.rangeIn = try align(rangeIn, limit: last)
    result.rangeOut = try align(rangeOut, limit: duration)
    result.selectionEnd = try align(selectionEnd, limit: duration)
    if let start = result.rangeIn, let end = result.rangeOut, end <= start {
      result.rangeIn = nil
      result.rangeOut = nil
    }
    return result
  }
}
public enum TransportKeyAction: Equatable, Sendable {
  case unhandled, ignored, togglePlay, pause
  case shuttle(Int, Bool)
}
public struct ShuttleKeys: Sendable {
  public private(set) var heldK = false
  public init() {}
  public mutating func handle(_ key: String, down: Bool, repeatKey: Bool) -> TransportKeyAction {
    guard [" ", "j", "k", "l"].contains(key) else { return .unhandled }
    if down && repeatKey { return .ignored }
    if !down {
      if key == "k" {
        heldK = false
        return .pause
      }
      if (key == "j" || key == "l") && heldK { return .pause }
      return .ignored
    }
    switch key {
    case " ": return .togglePlay
    case "k":
      heldK = true
      return .pause
    case "j": return .shuttle(-1, heldK)
    default: return .shuttle(1, heldK)
    }
  }
}

public enum PlayerLoadPhase: Sendable { case idle, awaitingItem, awaitingFrame }
public enum SeekServiceGate {
  public static func maySeek(phase: PlayerLoadPhase, ready: Bool) -> Bool {
    phase != .awaitingItem && ready
  }
}
public struct ReplacementCover: Sendable {
  public private(set) var token: UInt64?
  public init() {}
  public mutating func begin(_ token: UInt64) { self.token = token }
  @discardableResult public mutating func end(_ token: UInt64) -> Bool {
    guard self.token == token else { return false }
    self.token = nil
    return true
  }
  /// A navigation picture may replace an item-load cover, or have no load
  /// token at all. Both can clear once the native layer is ready.
  public mutating func releasePresentedFrame(_ generation: UInt64, ready: Bool) -> Bool {
    guard ready, token == nil || token == generation else { return false }
    token = nil
    return true
  }
}
@MainActor private final class NavigationTrace {
  let ticket: NavigationSeekTicket, began: ContinuousClock.Instant, paused: ContinuousClock.Instant
  var seekStarted: ContinuousClock.Instant?, seekFinished: ContinuousClock.Instant?, failed = false
  init(
    _ ticket: NavigationSeekTicket, began: ContinuousClock.Instant, paused: ContinuousClock.Instant
  ) {
    self.ticket = ticket
    self.began = began
    self.paused = paused
  }
  static func ms(_ a: ContinuousClock.Instant, _ b: ContinuousClock.Instant) -> Double {
    let d = a.duration(to: b)
    return max(0, Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
  }
}
/// AVPlayer owns synchronized audio/video; the app retains its old picture during item preparation.
@MainActor public final class PlaybackSession {
  public let player = AVPlayer()
  public private(set) var package: CompositionPackage?
  public private(set) var targets = SeekTargets()
  public var position: Time { targets.position }
  public var requestedPosition: Time { targets.requested }
  public private(set) var rangeIn: Time?, rangeOut: Time?
  public private(set) var videoOutput: AVPlayerItemVideoOutput?
  public private(set) var firstVideoOutputBuffer: CVPixelBuffer?
  public private(set) var firstFrameLatencyMS: Double?
  public var onPosition: ((Time) -> Void)?
  public var onError: ((Error) -> Void)?
  public var onWillReplace: ((UInt64) -> Void)?
  public var onReplacementAborted: ((UInt64) -> Void)?
  public var onFirstFrame: ((CGImage) -> Void)?
  public var onNavigationCancelled: (() -> Void)?
  public var onNavigationFrame: ((Time, CGImage) -> Void)?
  public var onPresentedBuffer: ((Time, CVPixelBuffer) -> Void)?
  public var onNavigationPresented: ((Time, Double) -> Void)?
  public var onNavigationProfile: ((NavigationProfile) -> Void)?
  public var onNavigationDiagnostic: ((String) -> Void)?
  private var frameDelivery: CompositorFrameDelivery?
  private var navigationTrace: NavigationTrace?
  private var seekFailure: Error?
  public private(set) var navigation = NavigationSeekState()
  private var navigationTask: Task<Void, Never>?
  private var composedPicture: (Time, CGImage, CVPixelBuffer)?
  public var awaitingNavigationFrame: Bool { navigationTask != nil }
  public func scopeReceipt(at time: Time) -> ComposedFrameReceipt? {
    frameDelivery?.receipt(at: time)
  }
  private var observer: Any?, status: NSKeyValueObservation?
  private var revision: UInt64 = 0, inFlightID: UInt64?, loadGeneration: UInt64 = 0
  private var inFlightStarted: ContinuousClock.Instant?
  public private(set) var loadPhase: PlayerLoadPhase = .idle
  public var isPreparing: Bool { loadPhase != .idle }
  public var effectiveRate: Float {
    navigation.resumeRate != 0
      ? navigation.resumeRate
      : (isPreparing || targets.pending != nil || targets.inFlight != nil
        ? desiredRate : player.rate)
  }
  private var transportEpoch: UInt64 = 0
  private var direction = 0, speed: Float = 1, selectionEnd: Time?, desiredRate: Float = 0
  /// Tests play muted (Chris 10/18: blips while checks ran): ebcheck launches every app child with EDITBETTER_MUTE=1. Read
  /// when a player or skim engine is made; Chris's own launch never carries it, so his app always has sound.
  nonisolated public static var testsMuted: Bool { ProcessInfo.processInfo.environment["EDITBETTER_MUTE"] == "1" }
  public init() {
    player.automaticallyWaitsToMinimizeStalling = false
    player.isMuted = Self.testsMuted
    observer = player.addPeriodicTimeObserver(
      forInterval: CMTime(value: 1, timescale: 60), queue: .main
    ) {
      [weak self] value in Task { @MainActor in self?.received(value) }
    }
  }
  public var duration: Time { package?.plan.duration ?? .zero }
  public var frameRate: FrameRate { package?.plan.settings.frameRate ?? .ntsc }
  public var transport: TransportSnapshot {
    TransportSnapshot(
      position: requestedPosition, rangeIn: rangeIn, rangeOut: rangeOut,
      rate: effectiveRate, selectionEnd: selectionEnd)
  }
  public func load(_ package: CompositionPackage, preservingTransport: Bool = false) async throws {
    onNavigationCancelled?()
    let snapshot = try (preservingTransport ? transport : TransportSnapshot(position: .zero))
      .clamped(to: package.plan.duration, frameRate: package.plan.settings.frameRate)
    navigation.cancel()
    navigationTask?.cancel()
    navigationTask = nil
    loadGeneration &+= 1
    let generation = loadGeneration
    let epoch = transportEpoch
    loadPhase = .awaitingItem
    var completed = false
    defer {
      if !completed { onReplacementAborted?(generation) }
      if generation == loadGeneration { loadPhase = .idle }
    }
    player.pause()
    player.currentItem?.cancelPendingSeeks()
    revision &+= 1
    inFlightID = nil
    targets = SeekTargets(position: snapshot.position)
    self.package = package
    composedPicture = nil
    firstVideoOutputBuffer = nil
    let delivery = CompositorFrameDelivery()
    frameDelivery = delivery
    rangeIn = snapshot.rangeIn
    rangeOut = snapshot.rangeOut
    selectionEnd = snapshot.selectionEnd
    desiredRate = snapshot.rate
    direction = snapshot.rate == 0 ? 0 : (snapshot.rate < 0 ? -1 : 1)
    speed = max(0.5, abs(snapshot.rate))
    onWillReplace?(generation)
    let item = package.playerItem(frameDelivery: delivery)
    let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf,
      kCVPixelBufferMetalCompatibilityKey as String: true,
    ])
    item.add(output)
    videoOutput = output
    status = item.observe(\.status, options: [.new]) { [weak self] item, _ in
      if item.status == .failed {
        let error = item.error ?? RenderError.missingFrame
        Task { @MainActor in self?.onError?(error) }
      }
    }
    let clock = ContinuousClock()
    let start = clock.now
    firstFrameLatencyMS = nil
    player.replaceCurrentItem(with: item)
    while item.status == .unknown {
      guard generation == loadGeneration else { return }
      guard start.duration(to: clock.now) < .seconds(15) else {
        throw EditError.invalid("Player preparation timed out")
      }
      try await Task.sleep(for: .milliseconds(2))
    }
    guard generation == loadGeneration else { return }
    guard item.status == .readyToPlay else { throw item.error ?? RenderError.missingFrame }
    loadPhase = .awaitingFrame
    seek(targets.requested)
    while generation == loadGeneration {
      if let seekFailure { throw seekFailure }
      if targets.pending == nil && targets.inFlight == nil,
        ExactSeekCompletion.accepts(
          finished: true, current: player.currentTime(), target: position),
        let buffer = output.copyPixelBuffer(forItemTime: position.cmTime, itemTimeForDisplay: nil)
      {
        let engine = try MetalFrameEngine.shared()
        let image = try CompositorDisplayImage.make(buffer, engine: engine)
        let elapsed = start.duration(to: clock.now)
        firstFrameLatencyMS =
          Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        firstVideoOutputBuffer = buffer
        guard let scopeBuffer = delivery.receipt(at: position)?.buffer else {
          throw EditError.invalid("First frame has no pre-output scope receipt")
        }
        composedPicture = (position, image, scopeBuffer)
        onFirstFrame?(image)
        onPresentedBuffer?(position, scopeBuffer)
        onPosition?(position)
        if epoch == transportEpoch { desiredRate = snapshot.rate }
        if navigationTask == nil { player.rate = desiredRate }
        completed = true
        return
      }
      if item.status == .failed { throw item.error ?? RenderError.missingFrame }
      guard start.duration(to: clock.now) < .seconds(15) else {
        throw EditError.invalid("First composed player frame timed out")
      }
      try await Task.sleep(for: .milliseconds(2))
    }
  }
  public func unload() {
    pause()
    loadGeneration &+= 1
    revision &+= 1
    player.currentItem?.cancelPendingSeeks()
    player.replaceCurrentItem(with: nil)
    status = nil
    inFlightID = nil
    targets = SeekTargets()
    loadPhase = .idle
    videoOutput = nil
    firstVideoOutputBuffer = nil
    package = nil
    frameDelivery = nil
    composedPicture = nil
    navigationTrace = nil
    seekFailure = nil
    rangeIn = nil
    rangeOut = nil
  }
  public func pause() {
    onNavigationCancelled?()
    navigation.cancel()
    navigationTask?.cancel()
    navigationTask = nil
    transportEpoch &+= 1
    desiredRate = 0
    player.pause()
    direction = 0
    speed = 1
    selectionEnd = nil
  }
  public func togglePlay() {
    if effectiveRate != 0 {
      pause()
    } else {
      if targets.inFlight == nil && targets.pending == nil && navigationTask == nil {
        navigation.cancel()
        navigationTask?.cancel()
        navigationTask = nil
      }
      transportEpoch &+= 1
      selectionEnd = nil
      direction = 1
      speed = 1
      desiredRate = 1
      if TransportSeekPolicy.mayStart(
        preparing: isPreparing, pending: targets.pending,
        inFlight: targets.inFlight, awaitingPicture: navigationTask != nil)
      {
        player.play()
      }
    }
  }
  public func shuttle(_ sign: Int, slow: Bool = false) {
    if targets.inFlight == nil && targets.pending == nil && navigationTask == nil {
      navigation.cancel()
      navigationTask?.cancel()
      navigationTask = nil
    }
    transportEpoch &+= 1
    if slow {
      direction = sign
      speed = 0.5
    } else if direction == sign && desiredRate != 0 {
      speed = min(8, speed * 2)
    } else {
      direction = sign
      speed = 1
    }
    selectionEnd = nil
    desiredRate = Float(sign) * speed
    if TransportSeekPolicy.mayStart(
      preparing: isPreparing, pending: targets.pending,
      inFlight: targets.inFlight, awaitingPicture: navigationTask != nil)
    {
      player.rate = desiredRate
    }
  }
  public func beginNavigationGesture() {
    navigation.beginGesture(rate: effectiveRate)
    player.pause()
    desiredRate = 0
  }
  public func endNavigationGesture() {
    if let rate = navigation.endGesture() {
      resumeNavigation(desiredRate != 0 ? desiredRate : rate)
    }
  }
  private func resumeNavigation(_ rate: Float) {
    desiredRate = rate
    direction = rate == 0 ? 0 : (rate < 0 ? -1 : 1)
    speed = max(0.5, abs(rate))
    if !isPreparing { player.rate = rate }
  }
  /// One interactive path for app and benchmark: pause decoder playback, seek
  /// with zero tolerance, deliver the exact composed target frame, then resume.
  public func navigate(_ target: Time) {
    let started = ContinuousClock.now
    do {
      let clamped = try TransportSnapshot(position: target).clamped(
        to: duration, frameRate: frameRate
      ).position
      let ticket = navigation.request(target: clamped, currentRate: effectiveRate)
      navigationTask?.cancel()
      player.pause()
      desiredRate = 0
      selectionEnd = nil
      guard let delivery = frameDelivery else {
        // No package means no navigation picture will ever arrive: release any skim hold.
        onNavigationCancelled?()
        seek(clamped)
        return
      }
      let trace = NavigationTrace(ticket, began: started, paused: .now)
      navigationTrace = trace
      delivery.arm(ticket.generation, at: clamped)
      let priority = ThumbnailBudget.shared.beginInteractive()
      seek(clamped)
      onNavigationDiagnostic?(
        "NAV begin gen=\(ticket.generation) target=\(clamped) resume=\(ticket.rate) \(navigationDiagnostic)"
      )
      navigationTask = Task { [weak self] in
        defer {
          delivery.disarm(ticket.generation)
          ThumbnailBudget.shared.endInteractive(priority)
        }
        guard let self else { return }
        defer { if navigation.current(ticket) { navigationTask = nil } }
        do {
          var readyImage:
            (CGImage, ContinuousClock.Instant, ContinuousClock.Instant, ComposedFrameReceipt?)?
          while navigation.current(ticket), !Task.isCancelled {
            if trace.failed {
              throw EditError.invalid("Exact navigation seek failed: \(navigationDiagnostic)")
            }
            // Prepare the exact compositor picture while AVPlayer completes its
            // seek acknowledgement, not afterward. Readback runs off the UI
            // actor. Presentation still waits for BOTH seek and picture.
            if readyImage == nil && !isPreparing {
              if let cached = composedPicture, cached.0 == ticket.target {
                let now = ContinuousClock.now
                readyImage = (cached.1, now, now, nil)
              } else if let receipt = delivery.frame(ticket.generation, at: ticket.target) {
                let imageStarted = ContinuousClock.now
                let worker = Task.detached(priority: .userInitiated) {
                  try Task.checkCancellation()
                  let engine = try MetalFrameEngine.shared()
                  let image = try CompositorDisplayImage.make(receipt.buffer, engine: engine)
                  try Task.checkCancellation()
                  return (image, ContinuousClock.now)
                }
                let result = try await withTaskCancellationHandler {
                  try await worker.value
                } onCancel: {
                  worker.cancel()
                }
                guard navigation.current(ticket), !Task.isCancelled else { return }
                readyImage = (result.0, imageStarted, result.1, receipt)
              }
            }
            if NavigationPresentationGate.ready(
              preparing: isPreparing, pending: targets.pending,
              inFlight: targets.inFlight, seekFinished: trace.seekFinished != nil,
              pictureReady: readyImage != nil),
              let image = readyImage
            {
              presentNavigation(
                trace, image: image.0, imageStarted: image.1,
                imageEnded: image.2, receipt: image.3)
              return
            }
            guard started.duration(to: .now) < .seconds(15) else {
              throw EditError.invalid(
                "Navigation target-frame presentation timed out: \(navigationDiagnostic)")
            }
            try await Task.sleep(for: .milliseconds(1))
          }
        } catch is CancellationError {} catch {
          if navigation.current(ticket) {
            onNavigationDiagnostic?("NAV ERROR \(error)")
            navigation.cancel()
            navigationTask = nil
            desiredRate = 0
            player.pause()
            onError?(error)
          }
        }
      }
    } catch { onError?(error) }
  }
  public var navigationDiagnostic: String {
    "preparing=\(isPreparing) rate=\(player.rate) current=\(player.currentTime()) itemTime=\(String(describing: player.currentItem?.currentTime())) pending=\(String(describing: targets.pending)) inFlight=\(String(describing: targets.inFlight)) seekDone=\(navigationTrace?.seekFinished != nil) itemStatus=\(String(describing: player.currentItem?.status)) \(frameDelivery?.diagnostic ?? "no compositor delivery")"
  }
  private func presentNavigation(
    _ trace: NavigationTrace, image: CGImage,
    imageStarted: ContinuousClock.Instant, imageEnded: ContinuousClock.Instant,
    receipt: ComposedFrameReceipt?
  ) {
    let ticket = trace.ticket
    guard navigation.current(ticket) else { return }
    let deliveryStarted = ContinuousClock.now
    guard
      let buffer = receipt?.buffer
        ?? (composedPicture?.0 == ticket.target ? composedPicture?.2 : nil)
    else {
      onError?(RenderError.missingFrame)
      return
    }
    composedPicture = (ticket.target, image, buffer)
    onNavigationFrame?(ticket.target, image)
    onPresentedBuffer?(ticket.target, buffer)
    let delivered = ContinuousClock.now
    let ms = NavigationTrace.ms(trace.began, delivered)
    onNavigationPresented?(ticket.target, ms)
    onPosition?(ticket.target)
    let resumeStarted = ContinuousClock.now
    if let rate = navigation.targetPresented(ticket) {
      resumeNavigation(desiredRate != 0 ? desiredRate : rate)
    }
    let profile = NavigationProfile(
      target: ticket.target,
      pauseMS: NavigationTrace.ms(trace.began, trace.paused),
      queueMS: NavigationTrace.ms(trace.paused, trace.seekStarted ?? trace.paused),
      seekMS: NavigationTrace.ms(
        trace.seekStarted ?? trace.paused, trace.seekFinished ?? delivered),
      frameWaitMS: NavigationTrace.ms(trace.seekFinished ?? delivered, imageStarted),
      imageMS: NavigationTrace.ms(imageStarted, imageEnded),
      deliveryMS: NavigationTrace.ms(deliveryStarted, delivered), totalMS: ms,
      resumeCallMS: NavigationTrace.ms(resumeStarted, .now),
      compositorQueueMS: receipt.map { NavigationTrace.ms($0.requestStarted, $0.renderStarted) }
        ?? 0,
      compositorRenderMS: receipt.map { NavigationTrace.ms($0.renderStarted, $0.rendered) } ?? 0,
      postSeekToPictureMS: NavigationTrace.ms(trace.seekFinished ?? delivered, delivered),
      imageOverlapsSeek: imageStarted < (trace.seekFinished ?? delivered),
      cached: receipt == nil)
    onNavigationProfile?(profile)
    onNavigationDiagnostic?(
      "NAV presented gen=\(ticket.generation) \(profile.description) resumeRate=\(player.rate)")
  }
  public func seek(_ target: Time) {
    seekFailure = nil
    do {
      try targets.request(target, rate: frameRate, duration: duration)
      queued()
    } catch { onError?(error) }
  }
  private func activeTrace(_ time: Time) -> NavigationTrace? {
    navigationTrace.flatMap { $0.ticket.target == time && navigation.current($0.ticket) ? $0 : nil }
  }
  private func queued() {
    switch SeekPolicy.queued(
      pending: targets.pending, inFlight: targets.inFlight, inFlightCurrent: inFlightID == revision)
    {
    case .coalesce:
      targets.coalescePending()
      if let target = targets.inFlight { activeTrace(target)?.seekStarted = inFlightStarted }
      onNavigationDiagnostic?(
        "NAV coalesced same target revision=\(revision) \(navigationDiagnostic)")
    case .cancel:
      revision &+= 1
      player.currentItem?.cancelPendingSeeks()
    case .pump:
      revision &+= 1
      pump()
    }
  }
  private func pump() {
    guard let item = player.currentItem,
      SeekServiceGate.maySeek(phase: loadPhase, ready: item.status == .readyToPlay),
      inFlightID == nil, let time = targets.begin()
    else { return }
    let id = revision
    inFlightID = id
    inFlightStarted = .now
    activeTrace(time)?.seekStarted = inFlightStarted
    if TransportSeekPolicy.mayShortcut(
      current: item.currentTime(), target: time, cached: composedPicture?.0,
      delivery: frameDelivery?.contains(time) == true)
    {
      onNavigationDiagnostic?("NAV already-at-target revision=\(id) target=\(time)")
      finishSeek(item: item, time: time, id: id, exact: true, finished: true)
      return
    }
    issueSeek(item: item, time: time, id: id, attempt: 0)
  }
  private func issueSeek(item: AVPlayerItem, time: Time, id: UInt64, attempt: Int) {
    let priority = ThumbnailBudget.shared.beginInteractive()
    player.seek(to: time.cmTime, toleranceBefore: .zero, toleranceAfter: .zero) {
      [weak self] finished in
      ThumbnailBudget.shared.endInteractive(priority)
      Task { @MainActor in
        guard let self, self.inFlightID == id, self.player.currentItem === item else { return }
        if id != self.revision {
          self.finishSeek(item: item, time: time, id: id, exact: false, finished: finished)
          return
        }
        if finished
          && !ExactSeekCompletion.accepts(
            finished: true,
            current: item.currentTime(), target: time)
        {
          let began = ContinuousClock.now
          let settled = try? await SeekClockSettlement.wait(
            target: time,
            current: { item.currentTime() },
            isCurrent: {
              self.inFlightID == id && self.revision == id
                && self.player.currentItem === item
            })
          self.onNavigationDiagnostic?(
            "NAV clock-settle revision=\(id) attempt=\(attempt) result=\(String(describing: settled)) elapsedMS=\(NavigationTrace.ms(began, .now)) target=\(time) item=\(item.currentTime())"
          )
          guard self.inFlightID == id, self.player.currentItem === item else { return }
          if id != self.revision {
            self.finishSeek(item: item, time: time, id: id, exact: false, finished: finished)
            return
          }
        }
        let action = SeekPolicy.completion(
          finished: finished, itemTime: item.currentTime(), target: time, attempt: attempt)
        if action == .retry {
          self.onNavigationDiagnostic?(
            "NAV retry-once revision=\(id) target=\(time) item=\(item.currentTime()) player=\(self.player.currentTime())"
          )
          self.issueSeek(item: item, time: time, id: id, attempt: 1)
          return
        }
        self.finishSeek(
          item: item, time: time, id: id, exact: action == .complete, finished: finished)
      }
    }
  }
  private func finishSeek(item: AVPlayerItem, time: Time, id: UInt64, exact: Bool, finished: Bool) {
    guard inFlightID == id, player.currentItem === item else { return }
    inFlightID = nil
    inFlightStarted = nil
    let currentRevision = id == revision
    targets.finish(exact && currentRevision)
    if currentRevision {
      if let trace = activeTrace(time) {
        trace.seekFinished = exact ? .now : nil
        trace.failed = !exact
      }
      onNavigationDiagnostic?(
        "NAV seek-complete revision=\(id) finished=\(finished) exact=\(exact) item=\(item.currentTime()) \(navigationDiagnostic)"
      )
      if !exact {
        seekFailure = EditError.invalid(
          "Exact seek failed after completion/retry: target=\(time), finished=\(finished), item=\(item.currentTime()), player=\(player.currentTime())"
        )
        // The navigation task owns its failure callback. Raw seeks/load need it
        // here; one failure must not produce two notices.
        if activeTrace(time) == nil { onError?(seekFailure!) }
      }
    }
    if targets.pending != nil {
      pump()
    } else if exact && currentRevision {
      onPosition?(time)
      if navigationTask == nil && !isPreparing && desiredRate != 0 { player.rate = desiredRate }
    }
  }
  public func step(_ frames: Int64) {
    do { navigate(try requestedPosition + frameRate.time(frames)) } catch { onError?(error) }
  }
  public func home() { navigate(.zero) }
  public func end() { navigate(duration) }
  public func editPoint(forward: Bool) {
    guard let package else { return }
    let base = requestedPosition
    if let point = forward
      ? package.plan.editPoints.first(where: { $0 > base })
      : package.plan.editPoints.last(where: { $0 < base })
    {
      navigate(point)
    }
  }
  public func markIn(at target: Time? = nil) {
    do {
      (rangeIn, rangeOut) = try TimelineMarks.markIn(
        at: target ?? requestedPosition, outPoint: rangeOut, duration: duration, rate: frameRate)
    } catch { onError?(error) }
  }
  public func markOut(at target: Time? = nil) {
    do {
      (rangeIn, rangeOut) = try TimelineMarks.markOut(
        at: target ?? requestedPosition, inPoint: rangeIn, duration: duration, rate: frameRate)
    } catch { onError?(error) }
  }
  public func setRange(inPoint: Time?, outPoint: Time?) {
    do {
      let saved = try TransportSnapshot(
        position: requestedPosition, rangeIn: inPoint, rangeOut: outPoint
      )
      .clamped(to: duration, frameRate: frameRate)
      rangeIn = saved.rangeIn
      rangeOut = saved.rangeOut
    } catch { onError?(error) }
  }
  public func clearRange() {
    rangeIn = nil
    rangeOut = nil
    selectionEnd = nil
  }
  public func playSelection() {
    guard let start = rangeIn, let end = rangeOut, end > start else { return }
    pause()
    selectionEnd = end
    seek(start)
    resumeAfterSeek(end: end)
  }
  private func resumeAfterSeek(end: Time) {
    let id = revision
    let epoch = transportEpoch
    Task { @MainActor [weak self] in
      while let self, self.revision == id, self.transportEpoch == epoch,
        self.targets.inFlight != nil || self.targets.pending != nil || self.isPreparing
      { try? await Task.sleep(for: .milliseconds(5)) }
      guard let self, self.revision == id, self.transportEpoch == epoch else { return }
      self.selectionEnd = end
      self.desiredRate = 1
      self.direction = 1
      self.speed = 1
      self.player.play()
    }
  }
  public func playAround() {
    do {
      let radius = try frameRate.time(Int64(frameRate.numerator) * 2 / Int64(frameRate.denominator))
      let start = try max(.zero, requestedPosition - radius)
      let end = try min(duration, requestedPosition + radius)
      pause()
      seek(start)
      resumeAfterSeek(end: end)
    } catch { onError?(error) }
  }
  private func received(_ value: CMTime) {
    guard value.isNumeric, !isPreparing else { return }
    do {
      let time = try frameRate.floor(Time(value))
      if let end = selectionEnd, time >= end {
        pause()
        seek(try end - frameRate.frame)
        return
      }
      if targets.inFlight == nil && targets.pending == nil && navigationTask == nil {
        targets.observed(min(max(.zero, time), duration))
        onPosition?(position)
      }
    } catch { onError?(error) }
  }
}
