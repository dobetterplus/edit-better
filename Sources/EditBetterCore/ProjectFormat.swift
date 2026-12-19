import Foundation

public enum ProjectFormatSource: String, Codable, Sendable {
  case automatic, explicit, adopted, timelineLocked
}
public enum ProjectFormat {
  public static func rateLabel(_ rate: FrameRate) -> String {
    switch rate {
    case FrameRate(30000, 1001): return "29.97"
    case FrameRate(60000, 1001): return "59.94"
    case FrameRate(24000, 1001): return "23.976"
    default:
      return rate.denominator == 1
        ? String(rate.numerator) : "\(rate.numerator)/\(rate.denominator)"
    }
  }
  public static func sourceLabel(_ source: ProjectFormatSource) -> String {
    switch source {
    case .automatic: return "Automatic"
    case .adopted: return "Matched first video"
    case .explicit: return "Format set"
    case .timelineLocked: return "Timeline format"
    }
  }

  public static func videoAsset(in item: TimelineItem, project: Project) -> Asset? {
    if case .asset(let c) = item.content, c.components != .audioOnly,
      let asset = project.assets.first(where: { $0.id == c.assetID }),
      asset.kind == .videoAudio || asset.kind == .videoOnly
    {
      return asset
    }
    switch item.content {
    case .compound(let seq), .storyline(let seq):
      for child in seq.items {
        if let video = videoAsset(in: child, project: project) { return video }
      }
    default: break
    }
    for child in item.connected {
      if let video = videoAsset(in: child.item, project: project) { return video }
    }
    return nil
  }
  public static func containsVideo(_ seq: Sequence, project: Project) -> Bool {
    seq.items.contains { videoAsset(in: $0, project: project) != nil }
  }
  @discardableResult public static func adopt(
    _ asset: Asset, in project: inout Project, locking: Bool = true
  ) throws -> Bool {
    guard project.formatSource == .automatic, !containsVideo(project.root, project: project),
      asset.kind == .videoAudio || asset.kind == .videoOnly,
      asset.width > 0, asset.height > 0, let rate = asset.frameRate
    else { return false }
    let adopted = Settings(width: asset.width, height: asset.height, frameRate: rate)
    var root = try align(project.root, to: rate)
    // WO-05 MM-07b (R1-02): existing items (stills, video-less compounds) keep their framing
    // relative to their own picture when the canvas changes. Times are never touched.
    for i in root.items.indices {
      MotionModel.remapSpatial(&root.items[i], from: project.settings, to: adopted, assets: project.assets)
    }
    project.root = root
    project.settings = adopted
    if locking { project.formatSource = .adopted }
    return true
  }
  /// WO-05 R2-01: the settings `adopt` would leave, computed by running `adopt` itself on a scratch
  /// copy (the same rule, not a copy of it). Unchanged settings when adoption does not apply.
  public static func settings(afterAdopting asset: Asset, in project: Project) throws -> Settings {
    var scratch = project
    try adopt(asset, in: &scratch, locking: true)
    return scratch.settings
  }
  /// Nearest frame, exact ties to the shorter time. Shared by adoption and carried paste transitions.
  public static func nearestKitTime(_ time: Time, to rate: FrameRate, minimumFrames: Int64) throws -> Time {
    let n = Int128(time.value)*Int128(rate.numerator)
    let d = Int128(time.timescale)*Int128(rate.denominator)
    let whole = n/d, remainder = n%d
    guard let frames = Int64(exactly: whole+(remainder*2 > d ? 1 : 0)) else { throw EditError.invalid("Kit frame count overflow") }
    return try rate.time(max(minimumFrames,frames))
  }
  public static func alignTransitions(_ transitions: [Transition], to rate: FrameRate) throws -> [Transition] {
    try transitions.map { t in var t = t; t.duration = try nearestKitTime(t.duration,to:rate,minimumFrames:2); return t }
  }
  public static func alignFades(_ pair: FadePair?, to rate: FrameRate) throws -> FadePair? {
    guard let pair else { return nil }
    func fade(_ old: Fade?) throws -> Fade? {
      guard var f = old else { return nil }
      guard f.length > .zero, f.length <= (try Time(600)), f.hidden >= .zero, f.hidden < f.length else { throw EditError.invalid("Invalid fade before alignment") }
      f.length = try nearestKitTime(f.length,to:rate,minimumFrames:1)
      f.hidden = try min(nearestKitTime(f.hidden,to:rate,minimumFrames:0),f.length-rate.frame)
      return f
    }
    return try FadePair(fadeIn:fade(pair.fadeIn),fadeOut:fade(pair.fadeOut))
  }
  public static func align(_ seq: Sequence, to rate: FrameRate) throws -> Sequence {
    var result = seq
    result.items = try seq.items.map { try align($0, to: rate) }
    result.transitions = try alignTransitions(seq.transitions, to: rate)
    return result
  }
  public static func align(_ item: TimelineItem, to rate: FrameRate) throws -> TimelineItem {
    var result = item
    result.duration =
      try item.duration == .zero ? .zero : max(rate.frame, rate.floor(item.duration))
    switch item.content {
    case .asset(var a):
      a.sourceIn = try rate.floor(a.sourceIn)
      result.content = .asset(a)
    case .compound(let seq), .storyline(let seq):
      let aligned = try align(seq, to: rate)
      let duration = try aligned.duration
      result.sequenceIn = try min(rate.floor(item.sequenceIn), max(.zero, duration - rate.frame))
      result.duration = try min(result.duration, duration - result.sequenceIn)
      if case .compound = item.content {
        result.content = .compound(aligned)
      } else {
        result.content = .storyline(aligned)
      }
    case .title: result.sequenceIn = try rate.floor(item.sequenceIn)
    case .gap: break
    }
    result.audioFades = try alignFades(item.audioFades, to: rate)
    result.videoFades = try alignFades(item.videoFades, to: rate)
    result.connected = try item.connected.map { old in
      var child = old
      child.item = try align(old.item, to: rate)
      child.anchor = try min(rate.floor(old.anchor), max(.zero, result.duration - rate.frame))
      return child
    }
    return result
  }
}
