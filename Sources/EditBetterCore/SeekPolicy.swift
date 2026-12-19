@preconcurrency import AVFoundation
import Foundation

public enum SeekQueueAction: Sendable, Equatable { case coalesce, cancel, pump }
public enum SeekCompletionAction: Sendable, Equatable { case complete, retry, fail }
public enum SeekClockResult: Sendable, Equatable { case exact, stale, timeout }
public enum SeekClockSettlement {
  /// A completed seek may precede publication of the item clock. Never accept
  /// a neighbouring frame or let a cancelled revision finish a newer request.
  @MainActor public static func wait(
    target: Time, budget: Duration = .milliseconds(250),
    current: () -> CMTime, isCurrent: () -> Bool
  ) async throws -> SeekClockResult {
    let began = ContinuousClock.now
    while true {
      guard isCurrent() else { return .stale }
      if ExactSeekCompletion.accepts(finished: true, current: current(), target: target) {
        return .exact
      }
      guard began.duration(to: .now) < budget else { return .timeout }
      try await Task.sleep(for: .milliseconds(1))
    }
  }
}
public enum SeekPolicy {
  public static func queued(pending: Time?, inFlight: Time?, inFlightCurrent: Bool = true)
    -> SeekQueueAction
  {
    guard let inFlight else { return .pump }
    return pending == inFlight && inFlightCurrent ? .coalesce : .cancel
  }
  public static func completion(finished: Bool, itemTime: CMTime, target: Time, attempt: Int)
    -> SeekCompletionAction
  {
    if ExactSeekCompletion.accepts(finished: finished, current: itemTime, target: target) {
      return .complete
    }
    return finished && attempt == 0 ? .retry : .fail
  }
  public static func rebuildSeek(position: Time, playhead: Time) -> Bool { position != playhead }
  public static func clickSeek(count: Int, time: Time, playhead: Time) -> Bool {
    count != 2 || time != playhead
  }
}
public enum CaptureIntegrity {
  public static func validate(activeNotice: Bool, log: String = "") throws {
    let lower = log.lowercased()
    guard !activeNotice, !lower.contains("nav error"), !lower.contains("seek failed") else {
      throw EditError.invalid("Live capture contains an active error notice or navigation failure")
    }
  }
  public static func traceLine(_ message: String, error: Bool = false) -> String {
    error ? "NAV ERROR \(message)" : (message.hasPrefix("NAV ") ? message : "NAV \(message)")
  }
}

public struct WorkspaceFrameGrid: Sendable {
  public var playhead: Time, range: ClosedRange<Time>?, anchor: Time?
  public init(playhead: Time, range: ClosedRange<Time>?, anchor: Time?) {
    self.playhead = playhead
    self.range = range
    self.anchor = anchor
  }
  public func aligned(to rate: FrameRate) throws -> WorkspaceFrameGrid {
    WorkspaceFrameGrid(
      playhead: try rate.floor(playhead),
      range: try range.map { try rate.floor($0.lowerBound)...rate.floor($0.upperBound) },
      anchor: try anchor.map(rate.floor))
  }
}

public enum TransportSeekPolicy {
  public static func mayStart(
    preparing: Bool, pending: Time?, inFlight: Time?, awaitingPicture: Bool
  ) -> Bool { !preparing && pending == nil && inFlight == nil && !awaitingPicture }
  public static func mayShortcut(current: CMTime, target: Time, cached: Time?, delivery: Bool)
    -> Bool
  {
    ExactSeekCompletion.accepts(finished: true, current: current, target: target)
      && (cached == target || delivery)
  }
}
public struct SkimCoverState: Sendable, Equatable {
  public private(set) var skimming = false, holding = false
  public init() {}
  public mutating func shown() { skimming = true; holding = false }
  /// Returns whether the cover may hide. A held navigation cover only ends at
  /// presentation or failure, even if another mouse-exit clears the overlay.
  public mutating func ended(navigating: Bool) -> Bool {
    if navigating && skimming { holding = true }
    skimming = false
    return !holding
  }
  public mutating func resolved() { skimming = false; holding = false }
}
