@preconcurrency import AVFoundation
import Foundation

/// An immutable completed compositor result, before the playback output's
/// acquisition/timebase machinery. Scoped to ONE player item, never headless
/// generators or another session. Retains at most the latest and requested frame.
public struct ComposedFrameReceipt: @unchecked Sendable {
  public let time: Time, buffer: CVPixelBuffer
  public let requestStarted: ContinuousClock.Instant, renderStarted: ContinuousClock.Instant,
    rendered: ContinuousClock.Instant
  public let sources: [CMPersistentTrackID: CVPixelBuffer]
  /// Always delivery-free: a kept instruction cannot close a delivery/receipt cycle.
  public let instruction: FrameInstruction?
  public let previewGenerations: PreviewGenerations?
  public let faceStatus: FaceFrameStatus?
  public let fromRender: RenderKey?
  public init(
    time: Time, buffer: CVPixelBuffer, requestStarted: ContinuousClock.Instant,
    renderStarted: ContinuousClock.Instant, rendered: ContinuousClock.Instant,
    sources: [CMPersistentTrackID: CVPixelBuffer] = [:], instruction: FrameInstruction? = nil,
    previewGenerations: PreviewGenerations? = nil, faceStatus: FaceFrameStatus? = nil, fromRender: RenderKey? = nil
  ) {
    self.time = time
    self.buffer = buffer
    self.requestStarted = requestStarted
    self.renderStarted = renderStarted
    self.rendered = rendered
    self.sources = sources
    self.instruction = instruction
    self.previewGenerations = previewGenerations
    self.faceStatus = faceStatus
    self.fromRender = fromRender
  }
}
public final class CompositorFrameDelivery: @unchecked Sendable {
  private let lock = NSLock()
  private var wanted: (UInt64, Time)?, latest: ComposedFrameReceipt?, matched: ComposedFrameReceipt?
  private var recent: [ComposedFrameReceipt] = []
  private var count = 0
  private let historyLimit:Int
  private let sink:(@Sendable (ComposedFrameReceipt) -> Void)?
  private static let proofLock = NSLock()
  nonisolated(unsafe) private static weak var lastCapture: CompositorFrameDelivery?
  nonisolated(unsafe) private static weak var lastDelivery: CompositorFrameDelivery?
  public static var proofLastDelivery: CompositorFrameDelivery? { proofLock.withLock { lastDelivery } }
  public static var proofCaptureDelivery: CompositorFrameDelivery? { proofLock.withLock { lastCapture } }
  public weak var proofInstruction: FrameInstruction?
  public let capturesSources: Bool
  public init(historyLimit:Int = 12,sink:(@Sendable (ComposedFrameReceipt) -> Void)? = nil,
    capturesSources: Bool = false) {
    self.capturesSources = capturesSources
    self.historyLimit = max(0,historyLimit); self.sink = sink
    Self.proofLock.withLock { Self.lastDelivery = self; if capturesSources { Self.lastCapture = self } }
  }
  public func arm(_ generation: UInt64, at time: Time) {
    lock.withLock {
      wanted = (generation, time)
      matched = recent.last(where: { $0.time == time })
    }
  }
  public func publish(_ receipt: ComposedFrameReceipt) {
    lock.withLock {
      latest = receipt
      recent.removeAll { $0.time == receipt.time }
      recent.append(receipt)
      if recent.count > historyLimit { recent.removeFirst(recent.count - historyLimit) }
      count += 1
      if wanted?.1 == receipt.time { matched = receipt }
    }
    sink?(receipt)
  }
  public func frame(_ generation: UInt64, at time: Time) -> ComposedFrameReceipt? {
    lock.withLock {
      guard wanted?.0 == generation, wanted?.1 == time, matched?.time == time else { return nil }
      return matched
    }
  }
  public func disarm(_ generation: UInt64, discardHistory: Bool = false) {
    lock.withLock {
      if wanted?.0 == generation {
        wanted = nil
        matched = nil
        if discardHistory {
          latest = nil
          recent.removeAll()
        }
      }
    }
  }
  public func contains(_ time: Time) -> Bool {
    lock.withLock { latest?.time == time || matched?.time == time }
  }
  /// Scopes use the pre-output receipt for the DISPLAYED time, never the
  /// AVPlayerItemVideoOutput copy (which can clamp SDR super-white).
  public func receipt(at time: Time) -> ComposedFrameReceipt? {
    lock.withLock { recent.last(where: { $0.time == time }) }
  }
  public var diagnostic: String {
    lock.withLock {
      "compositor.count=\(count) latest=\(String(describing: latest?.time)) wanted=\(String(describing: wanted?.1)) matched=\(String(describing: matched?.time))"
    }
  }
}
public struct NavigationProfile: Sendable {
  public var target: Time
  public var pauseMS: Double, queueMS: Double, seekMS: Double, frameWaitMS: Double,
    imageMS: Double, deliveryMS: Double, totalMS: Double, resumeCallMS: Double,
    compositorQueueMS: Double, compositorRenderMS: Double
  public var postSeekToPictureMS: Double
  public var imageOverlapsSeek: Bool
  public var cached: Bool
  public var description: String {
    "target=\(target) pause=\(pauseMS) queue=\(queueMS) exactSeek=\(seekMS) afterSeekFrameWait=\(frameWaitMS) image=\(imageMS) delivery=\(deliveryMS) firstPicture=\(totalMS) afterSeekToPicture=\(postSeekToPictureMS) imageOverlapsSeek=\(imageOverlapsSeek) resumeCall=\(resumeCallMS) compositorQueue(overlap)=\(compositorQueueMS) compositorRender(overlap)=\(compositorRenderMS) cached=\(cached) ms"
  }
}

public enum NavigationPresentationGate {
  public static func ready(
    preparing: Bool, pending: Time?, inFlight: Time?, seekFinished: Bool, pictureReady: Bool
  ) -> Bool {
    !preparing && pending == nil && inFlight == nil && seekFinished && pictureReady
  }
}
