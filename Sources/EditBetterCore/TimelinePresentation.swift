import CoreGraphics
import Foundation

public enum TimelineChange: Sendable { case transport, selection, previews, layout, scroll }
public struct TimelineDrawDecision: Sendable, Equatable {
  public var raster: Bool
  public var rect: CGRect
}
public struct TimelineRenderState: Sendable {
  public private(set) var rect: CGRect = .null
  public private(set) var rasterRequests = 0
  public init() {}
  public mutating func update(_ event: TimelineChange, visible: CGRect, content: CGSize)
    -> TimelineDrawDecision
  {
    if event == .transport { return TimelineDrawDecision(raster: false, rect: rect) }
    if event == .scroll,
      rect.contains(
        visible.insetBy(dx: -80, dy: -40).intersection(CGRect(origin: .zero, size: content)))
    {
      return TimelineDrawDecision(raster: false, rect: rect)
    }
    let expanded = visible.insetBy(dx: -max(320, visible.width / 2), dy: -120)
      .intersection(CGRect(origin: .zero, size: content))
    rasterRequests += 1
    return TimelineDrawDecision(raster: true, rect: expanded)
  }
  public mutating func completed(_ rect: CGRect) { self.rect = rect }
}
public struct ThumbnailWarmRequest: Sendable {
  public var asset: Asset, times: [Time], tolerances: [Time: Time]
}
public enum ThumbnailWarmPlan {
  public static func forViewport(
    project: Project, layout: TimelineLayout, visible: CGRect, browserIDs: Set<UUID>
  ) throws -> [ThumbnailWarmRequest] {
    try make(
      project: project, layout: layout, visible: visible.insetBy(dx: -320, dy: -120),
      browserIDs: browserIDs)
  }
  public static func make(
    project: Project, layout: TimelineLayout, visible: CGRect,
    browserIDs: Set<UUID>
  ) throws -> [ThumbnailWarmRequest] {
    var times: [UUID: Set<Time>] = [:]
    var tolerance: [UUID: [Time: Time]] = [:]
    for id in browserIDs { times[id] = [.zero] }
    // B11: a compound's inner clips need their own thumbnails and waveform too.
    for clip in layout.clips.flatMap({ [$0] + $0.inner }) where clip.rect.intersects(visible) {
      guard let id = clip.assetID else { continue }
      for tile in try ThumbnailSampling.placements(
        clip, visible: visible, aspect: clip.sourceAspect, rate: layout.rate, zoom: layout.zoom)
      {
        times[id, default: []].insert(tile.time)
        tolerance[id, default: [:]][tile.time] = tile.tolerance
      }
      if !clip.audioTracks.isEmpty { times[id, default: []].insert(.zero) }
    }
    return project.assets.compactMap { asset in
      guard let requested = times[asset.id] else { return nil }
      return ThumbnailWarmRequest(
        asset: asset, times: requested.sorted(), tolerances: tolerance[asset.id] ?? [:])
    }
  }
}

public struct TimelineOverlayDamage: Sendable {
  private var previous: [CGRect] = []
  public init() {}
  public mutating func changed(
    _ layout: TimelineLayout, visible: CGRect, playhead: Time,
    skimmer: Time?, range: ClosedRange<Time>?
  ) -> CGRect {
    var current = [
      CGRect(x: layout.x(playhead) - 3, y: visible.minY, width: 6, height: visible.height)
    ]
    if let skimmer {
      current.append(
        CGRect(x: layout.x(skimmer) - 3, y: visible.minY, width: 6, height: visible.height))
    }
    if let range {
      current.append(
        CGRect(
          x: layout.x(range.lowerBound), y: visible.minY,
          width: layout.x(range.upperBound) - layout.x(range.lowerBound), height: visible.height))
    }
    if current == previous { return .null }
    let changed =
      current.filter { !previous.contains($0) } + previous.filter { !current.contains($0) }
    let damage = changed.reduce(CGRect.null) { $0.union($1) }.intersection(visible)
    previous = current
    return damage
  }
}

public struct ThumbnailRewarm: Sendable {
  public private(set) var pending = false
  private var quietSince: Double?, generation: UInt64?
  public init() {}
  public mutating func sawPreemption() {
    pending = true
    quietSince = nil
  }
  public mutating func poll(interactive: Bool, generation: UInt64, now: Double) -> Bool {
    guard pending else { return false }
    if interactive || self.generation != generation {
      quietSince = nil
      self.generation = generation
    }
    guard !interactive else { return false }
    if quietSince == nil { quietSince = now }
    guard now - quietSince! >= 0.15 else { return false }
    pending = false
    quietSince = nil
    return true
  }
}
