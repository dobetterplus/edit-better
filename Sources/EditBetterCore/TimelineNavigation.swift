import CoreGraphics
import Foundation

public enum TimelineFollowKind: Sendable { case continuous, discrete, rulerDrag }
public struct TimelineFitDecision: Sendable { public var zoom: CGFloat, origin: CGPoint }
public struct TimelineNavigationDecision: Sendable {
  public var time: Time, origin: CGPoint
}
public struct TimelineReserveExpansion: Sendable {
  public var origin: CGPoint, shift: CGFloat
  public func rebased(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x, y: point.y + shift) }
}
public enum TimelineNavigation {
  /// Only expand if the document can compensate the entire actual band shift.
  /// A short pane keeps compact geometry and its above-storyline lane target.
  public static func reserveExpansion(compact: TimelineLayout, expanded: TimelineLayout,
    visible: CGRect) -> TimelineReserveExpansion? {
    let shift = expanded.band.minY - compact.band.minY
    let target = visible.minY + shift
    guard shift > 0, target >= 0,
      target <= max(0, expanded.contentSize.height - visible.height) else { return nil }
    return TimelineReserveExpansion(origin: CGPoint(x: visible.minX, y: target), shift: shift)
  }
  public static func anchor(playhead: Time, skimmer: Time?, skimming: Bool) -> Time {
    skimming ? (skimmer ?? playhead) : playhead
  }
  public static func zoom(old: TimelineLayout, new: TimelineLayout, anchor: Time, visible: CGRect)
    -> CGPoint
  {
    let offset = old.x(anchor) - visible.minX
    let targetOffset = (offset >= 0 && offset <= visible.width) ? offset : visible.width / 2
    return CGPoint(
      x: clamp(
        new.x(anchor) - targetOffset, content: new.contentSize.width, viewport: visible.width),
      y: visible.minY)
  }
  public static func follow(
    _ layout: TimelineLayout, time: Time, visible: CGRect, kind: TimelineFollowKind = .continuous
  )
    -> TimelineNavigationDecision
  {
    let x = layout.x(time)
    var origin = visible.origin
    switch kind {
    case .continuous:
      if x < visible.minX + 4 {
        origin.x = x - visible.width + 8
      } else if x > visible.maxX - 4 {
        origin.x = x - 8
      }
    case .discrete:
      if x < visible.minX || x >= visible.maxX { origin.x = x - visible.width / 2 }
    case .rulerDrag: break
    }
    origin.x = clamp(origin.x, content: layout.contentSize.width, viewport: visible.width)
    return TimelineNavigationDecision(time: time, origin: origin)
  }
  public static func storylineOrigin(_ layout: TimelineLayout, visible: CGRect) -> CGPoint {
    var origin = visible.origin
    if layout.band.minY < visible.minY { origin.y = max(0, layout.band.minY - 12) }
    else if layout.band.maxY > visible.maxY { origin.y = max(0, layout.band.maxY + 12 - visible.height) }
    origin.y = clamp(origin.y, content: layout.contentSize.height, viewport: visible.height)
    return origin
  }
  public static func fit(project: Project, visible: CGRect) throws -> TimelineFitDecision {
    let extent = try TimelineAccess.extent(Editor.current(project))
    let frames = TimelineAccess.frames(extent, rate: project.settings.frameRate)
    return TimelineFitDecision(
      zoom: frames == 0
        ? 1.2 : max(0.01, min(40, (visible.width - TimelineLayout.inset * 2) / CGFloat(frames))),
      origin: CGPoint(x: 0, y: visible.minY))
  }
  public static func rulerDrag(_ layout: TimelineLayout, x: CGFloat, visible: CGRect) throws
    -> TimelineNavigationDecision
  {
    var origin = visible.origin
    if x < 24 {
      origin.x -= min(16, max(1, (24 - x) / 2))
    } else if x > visible.width - 24 {
      origin.x += min(16, max(1, (x - visible.width + 24) / 2))
    }
    origin.x = clamp(origin.x, content: layout.contentSize.width, viewport: visible.width)
    let px = min(max(0, x), max(0, visible.width - 1))
    let time = try rulerTime(
      x: px, horizontalScroll: origin.x, rate: layout.rate, zoom: layout.zoom)
    return TimelineNavigationDecision(time: time, origin: origin)
  }
  public static func step(
    keyCode: UInt16, shift: Bool, requested: Time, duration: Time,
    layout: TimelineLayout, visible: CGRect
  ) throws -> TimelineNavigationDecision? {
    guard keyCode == 123 || keyCode == 124 else { return nil }
    let frames: Int64 = (keyCode == 123 ? -1 : 1) * (shift ? 10 : 1)
    let last = try max(.zero, duration - layout.rate.frame)
    let target = try layout.rate.floor(min(last, max(.zero, requested + layout.rate.time(frames))))
    return follow(layout, time: target, visible: visible)
  }
  public static func rulerTime(
    x: CGFloat, horizontalScroll: CGFloat, rate: FrameRate, zoom: CGFloat
  ) throws -> Time {
    try rate.time(Int64(max(0, ((x + horizontalScroll - TimelineLayout.inset) / zoom).rounded())))
  }
  private static func clamp(_ x: CGFloat, content: CGFloat, viewport: CGFloat) -> CGFloat {
    max(0, min(x, max(0, content - viewport)))
  }
}
public enum ClipLabel {
  public static func visible(_ label: CGRect, viewport: CGRect) -> CGRect {
    let x = max(label.minX, viewport.minX)
    return CGRect(x: x, y: label.minY, width: max(0, label.maxX - x), height: label.height)
  }
}
public enum ImportAudioRole {
  public static func infer(kind: MediaKind, path: String, codec: String, tracks: [AudioTrackInfo])
    -> AudioRole
  {
    guard kind == .audioOnly else { return .dialogue }
    let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
    let pcm = codec.uppercased() == "PCM" || codec.lowercased() == "lpcm"
    return ["wav", "aif", "aiff", "aifc"].contains(ext) && pcm && tracks.count == 1
      && tracks[0].channelCount == 1 ? .dialogue : .music
  }
}
