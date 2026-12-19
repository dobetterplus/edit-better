import Foundation

public struct SkimEpoch: Equatable, Sendable {
  public let document: UInt64, composition: UInt64, media: ViewerMedia
  public init(document: UInt64, composition: UInt64, media: ViewerMedia) {
    self.document = document
    self.composition = composition
    self.media = media
  }
}
public struct SkimRequest: Sendable {
  public let time: Time, received: Double, enqueued: Double, eventAge: Double, epoch: SkimEpoch
}
public struct SkimPipeline: Sendable {
  public private(set) var epoch: SkimEpoch
  private var latest: SkimRequest?
  public init(epoch: SkimEpoch) { self.epoch = epoch }
  public mutating func enqueue(
    _ time: Time, received: Double, enqueued: Double = ProcessInfo.processInfo.systemUptime, handlerBegan: Double? = nil
  ) {
    latest = SkimRequest(time: time, received: received, enqueued: enqueued, eventAge: max(0, (handlerBegan ?? enqueued) - received), epoch: epoch)
  }
  public mutating func pull() -> SkimRequest? {
    defer { latest = nil }
    return latest
  }
  public func accepts(_ request: SkimRequest) -> Bool { request.epoch == epoch }
  public mutating func replace(_ epoch: SkimEpoch) {
    self.epoch = epoch
    latest = nil
  }
}
public struct SkimStatistics: Sendable {
  public private(set) var moves = 0, frames = 0, grains = 0, underruns = 0
  private var stages: [[Double]] = Array(repeating: [], count: 5)
  private var handlers: [Double] = [], mainDelays: [Double] = []
  private var tasks: [String: [Double]] = ["thumbnailWarm": [], "thumbnailWarmPlan": [], "thumbnailWarmDelivery": [], "proxyProgress": [], "scopeRefresh": [], "autosave": [], "imageConversion": []]
  public mutating func handler(seconds: Double) { Self.append(max(0, seconds) * 1000, to: &handlers) }
  public mutating func mainQueueDelay(seconds: Double) { Self.append(max(0, seconds) * 1000, to: &mainDelays) }
  public mutating func task(_ name: String, seconds: Double) { Self.append(max(0, seconds) * 1000, to: &tasks[name, default: []]) }

  private var first: Double?, last: Double?, motion: Double = 0, latencies: [Double] = []
  public static let sampleLimit = 4096
  private static func append(_ value: Double, to samples: inout [Double]) {
    if samples.count >= sampleLimit { samples.removeFirst(sampleLimit / 4) }
    samples.append(value)
  }
  public init() {}
  public mutating func received(_ at: Double) {
    moves += 1
    if first == nil { first = at }
    if let last, at - last < 0.2 { motion += max(0, at - last) }
    last = at
  }
  public mutating func presented(received: Double, at: Double) {
    frames += 1
    Self.append(max(0, at - received) * 1000, to: &latencies)
  }
  public mutating func presented(
    _ request: SkimRequest, started: Double, finished: Double, delivered: Double, at: Double
  ) {
    presented(received: request.received, at: at)
    let values = [
      request.eventAge, started - request.enqueued, finished - started,
      delivered - finished, at - delivered,
    ]
    for n in values.indices { Self.append(max(0, values[n]) * 1000, to: &stages[n]) }
  }
  public mutating func grain(underrun: Bool = false) {
    grains += 1
    if underrun { underruns += 1 }
  }
  public var report: String {
    let sorted = latencies.sorted()
    func p(_ q: Double) -> Double {
      sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * q))]
    }
    let names = ["eventAge", "enqueueToRender", "render", "renderToMain", "deliveryToRefresh"]
    let breakdown = stages.enumerated().map { n, values in
      let sorted = values.sorted()
      func percentile(_ q: Double) -> Double {
        sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * q))]
      }
      return "\(names[n])P50ms=\(percentile(0.5)) \(names[n])P95ms=\(percentile(0.95))"
    }.joined(separator: " ")
    func measured(_ name: String, _ samples: [Double]) -> String {
      let sorted = samples.sorted()
      func p(_ q: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * q))] }
      return "\(name)P50ms=\(p(0.5)) \(name)P95ms=\(p(0.95)) \(name)Maxms=\(sorted.last ?? 0) \(name)Samples=\(sorted.count)"
    }
    let measuredStages = ([measured("handler", handlers), measured("mainQueueDelay", mainDelays)]
      + tasks.keys.sorted().map { measured($0, tasks[$0]!) }).joined(separator: " ")
    return
      "SKIM STATS moves=\(moves) presented=\(frames) motionSeconds=\(motion) presentedFPS=\(Double(frames)/max(0.001,motion)) p50ms=\(p(0.5)) p95ms=\(p(0.95)) grains=\(grains) underruns=\(underruns) \(breakdown) \(measuredStages) statisticSampleLimit=4096 timingSampleStride=16 mainQueueProbeResolutionMs=4 mainQueueDelayIsSchedulingDelay=true"
  }
}

/// Four-ms probes measure deadline-to-execution scheduling delay, not task length.
/// A serial producer can enqueue many probes during a main-thread stall; every
/// deadline remains independent of when earlier main blocks eventually execute.
public final class MainQueueProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var samples: [Double] = []
  private let timer: DispatchSourceTimer
  public init() {
    timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "EditBetter.mainQueueProbe", qos: .userInteractive))
    let first = ProcessInfo.processInfo.systemUptime + 0.004
    var deadline = first
    timer.schedule(deadline: .now() + 0.004, repeating: .milliseconds(4), leeway: .nanoseconds(0))
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      let count = max(1, Int(self.timer.data))
      let scheduled = deadline
      deadline += Double(count) * 0.004
      for tick in 0..<count {
        let tickDeadline = scheduled + Double(tick) * 0.004
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          let delay = max(0, ProcessInfo.processInfo.systemUptime - tickDeadline)
          self.lock.withLock {
            self.samples.append(delay)
            if self.samples.count > 15000 { self.samples.removeFirst(self.samples.count - 15000) }
          }
        }
      }
    }
    timer.resume()
  }
  public func drain() -> [Double] { lock.withLock { defer { samples.removeAll(keepingCapacity: true) }; return samples } }
  deinit { timer.cancel() }
}
