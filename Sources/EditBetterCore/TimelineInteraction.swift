import CoreGraphics
import Foundation

public struct TimelineViewportState: Sendable {
  public private(set) var zoom: CGFloat = 1.2, fitted = false
  public init() {}
  public mutating func setZoom(_ value: CGFloat) {
    zoom = value
    fitted = false
  }
  public mutating func setFitted(_ value: Bool) { fitted = value }
  public mutating func modelOrSizeChanged() { fitted = false }
  public mutating func fit(project: Project, visible: CGRect) throws -> TimelineFitDecision {
    let decision = try TimelineNavigation.fit(project: project, visible: visible)
    zoom = decision.zoom
    fitted = true
    return decision
  }
  public func layout(_ project: Project, size: CGSize) throws -> TimelineLayout {
    try TimelineLayout.make(project, zoom: zoom, size: size, fitted: fitted)
  }
}
public enum TimelineEditTarget {
  public static func time(playhead: Time, skimmer: Time?, enabled: Bool, pointerInside: Bool)
    -> Time
  {
    enabled && pointerInside ? (skimmer ?? playhead) : playhead
  }
  public static func context(
    project: Project, selection: Set<UUID>, playhead: Time, skimmer: Time?, enabled: Bool,
    pointerInside: Bool, source: SourceRange?, edge: TimelineHit
  ) -> EditContext {
    EditContext(
      project: project, selection: selection,
      playhead: time(
        playhead: playhead, skimmer: skimmer, enabled: enabled, pointerInside: pointerInside),
      source: source, edge: edge)
  }
}
public struct NavigationSeekTicket: Sendable, Equatable {
  public var generation: UInt64, target: Time, rate: Float
}
/// Latest navigation wins; user pause supersedes resume intent. Dragging defers
/// resume until release, including when its last target frame arrived earlier.
public struct NavigationSeekState: Sendable {
  public private(set) var generation: UInt64 = 0, resumeRate: Float = 0, gesture = false,
    presented = false
  public init() {}
  public mutating func beginGesture(rate: Float) {
    gesture = true
    resumeRate = resumeRate != 0 ? resumeRate : rate
    presented = false
  }
  public mutating func request(target: Time, currentRate: Float) -> NavigationSeekTicket {
    generation &+= 1
    presented = false
    if resumeRate == 0 { resumeRate = currentRate }
    return NavigationSeekTicket(generation: generation, target: target, rate: resumeRate)
  }
  public func current(_ ticket: NavigationSeekTicket) -> Bool { ticket.generation == generation }
  public mutating func targetPresented(_ ticket: NavigationSeekTicket) -> Float? {
    guard current(ticket) else { return nil }
    presented = true
    return gesture ? nil : takeRate()
  }
  public mutating func endGesture() -> Float? {
    gesture = false
    return presented ? takeRate() : nil
  }
  public mutating func cancel() {
    generation &+= 1
    resumeRate = 0
    presented = false
    gesture = false
  }
  private mutating func takeRate() -> Float {
    let rate = resumeRate
    resumeRate = 0
    return rate
  }
}

public enum TimelineMarks {
  public static func markIn(at target: Time, outPoint: Time?, duration: Time, rate: FrameRate)
    throws -> (Time, Time?)
  {
    let start = try rate.floor(min(max(.zero, target), max(.zero, duration - rate.frame)))
    return (start, outPoint.flatMap { $0 > start ? $0 : nil })
  }
  public static func markOut(at target: Time, inPoint: Time?, duration: Time, rate: FrameRate)
    throws -> (Time?, Time)
  {
    let end = try min(duration, rate.floor(max(.zero, target)) + rate.frame)
    return (inPoint.flatMap { $0 < end ? $0 : nil }, end)
  }
}
