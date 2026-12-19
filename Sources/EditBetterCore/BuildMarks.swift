@preconcurrency import AVFoundation
import CoreVideo
import CryptoKit
import Foundation

public enum BuildMarksError: Error, CustomStringConvertible {
  case invalid(String)
  case enabledAudio(itemID: UUID)
  case replacementTooShort(String)
  public var description: String {
    switch self {
    case .invalid(let reason): return "Invalid Build In / Build Out: \(reason)"
    case .enabledAudio(let id): return "Three-piece overlay \(id) must have its audio tracks disabled."
    case .replacementTooShort(let name):
      return "Cannot relink \(name): the replacement has no Build In / Build Out marks and is shorter than a placed clip. Give it valid marks or shorten the clip first."
    }
  }
}

/// Media-clock marks. The inclusive, perfectly still run is buildIn...buildOut.
public struct BuildMarks: Codable, Equatable, Hashable, Sendable {
  public var buildIn: Time
  public var buildOut: Time
  public init(buildIn: Time, buildOut: Time) { self.buildIn = buildIn; self.buildOut = buildOut }
  public func validate(asset: Asset) throws {
    guard asset.kind == .videoOnly || asset.kind == .videoAudio, let rate = asset.frameRate,
      buildIn > .zero, buildIn <= buildOut, buildOut < asset.duration,
      rate.isAligned(buildIn), rate.isAligned(buildOut) else {
      throw BuildMarksError.invalid("marks must be inside a video, ordered, and aligned to its own frame rate")
    }
  }
  /// ONE picture mapping. Outro priority also covers clips shorter than the entire outro.
  /// With a media rate, frame = floor(tau.value * rate.numerator /
  /// (tau.timescale * rate.denominator)); project rate never rounds media time.
  public func mediaTime(local u: Time, clipDuration d: Time, mediaDuration m: Time,
    rate: FrameRate? = nil) throws -> Time {
    let outro = try m - buildOut
    let outroStart = try d - outro
    let tau: Time
    if d < outro { tau = try m - d + max(.zero, u) }
    else if u >= outroStart { tau = try buildOut + u - outroStart }
    else if u < buildIn { tau = max(.zero, u) }
    else { tau = buildIn }
    return try rate?.floor(tau) ?? tau
  }
  public struct Range: Sendable {
    public let offset: Time, duration: Time, sourceStart: Time, sourceDuration: Time
  }
  /// AV ranges derived from the same mapping; the hold scales ONE frame.
  /// Continuous source starts stay rational (not rounded) for mixed-rate sampling.
  public func ranges(localStart: Time, duration: Time, clipDuration: Time, mediaDuration: Time,
    rate: FrameRate) throws -> [Range] {
    let end = try localStart + duration, outro = try mediaDuration - buildOut
    let boundary = try clipDuration - outro
    var cuts = [localStart, end]
    for cut in [buildIn, boundary] where cut > localStart && cut < end { cuts.append(cut) }
    cuts = Array(Set(cuts)).sorted()
    return try zip(cuts, cuts.dropFirst()).map { a, b in
      let held = clipDuration >= (try buildIn + outro) && a >= buildIn && a < boundary
      let source = try mediaTime(local: a, clipDuration: clipDuration, mediaDuration: mediaDuration)
      return Range(offset: try a - localStart, duration: try b - a, sourceStart: source,
        sourceDuration: held ? try rate.frame : try b - a)
    }
  }
}

/// Streaming, bounded measurement of the ACTUAL movie at its native canvas size.
/// No defaults, template names, guessed spring timing, or per-frame image retention.
public enum BuildMarksProbe {
  public struct Measurement: Sendable {
    public let marks: BuildMarks?
    public let first: Int64, last: Int64, frames: Int64
    public let differentFrame: Int64?
    public let width: Int, height: Int
    public let settledHash: String?
  }
  private static let lock = NSLock()
  nonisolated(unsafe) private static var cache: [String: Measurement] = [:]
  public static func sameMedia(_ a: MediaIdentity, _ b: MediaIdentity) -> Bool {
    a.fileSize == b.fileSize && a.modificationDate == b.modificationDate && a.duration == b.duration
      && (a.volumeUUIDString == nil || b.volumeUUIDString == nil || a.volumeUUIDString == b.volumeUUIDString)
      && (a.fileIdentifier == nil || b.fileIdentifier == nil || a.fileIdentifier == b.fileIdentifier)
  }
  public static func replacement(old: Asset, new: Asset) throws -> BuildMarks? {
    if sameMedia(old.identity, new.identity) { return old.buildMarks }
    if old.generated != nil, !FileManager.default.fileExists(atPath: new.path + ".edit-better.json") {
      return try generated(asset: new, source: URL(fileURLWithPath: new.path).deletingLastPathComponent().appendingPathComponent("src"))
    }
    return try imported(asset: new)
  }
  public static func imported(asset: Asset) throws -> BuildMarks? {
    let sidecar = URL(fileURLWithPath: asset.path + ".edit-better.json")
    guard FileManager.default.fileExists(atPath: sidecar.path) else { return nil }
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: sidecar))
    guard let fields = object as? [String: Any] else { throw BuildMarksError.invalid("movie sidecar must be an object") }
    if fields["threePiece"] as? String == "auto" { return try measure(asset: asset).marks }
    guard let i = fields["buildIn"] as? NSNumber, let o = fields["buildOut"] as? NSNumber,
      CFGetTypeID(i) != CFBooleanGetTypeID(), CFGetTypeID(o) != CFBooleanGetTypeID(),
      i.doubleValue.isFinite, o.doubleValue.isFinite, let rate = asset.frameRate else {
      throw BuildMarksError.invalid("movie sidecar needs buildIn/buildOut seconds or threePiece: auto")
    }
    // JSON seconds are allowed only within floating-point noise of a media frame.
    func aligned(_ value: Double) throws -> Time {
      let frames = value * Double(rate.numerator) / Double(rate.denominator)
      guard frames >= 0, frames < Double(Int64.max), abs(frames - frames.rounded()) < 1e-6 else {
        throw BuildMarksError.invalid("sidecar seconds are not media-frame aligned")
      }
      return try rate.time(Int64(frames.rounded()))
    }
    let marks = try BuildMarks(buildIn: aligned(i.doubleValue), buildOut: aligned(o.doubleValue))
    try marks.validate(asset: asset)
    return marks
  }
  public static func generated(asset: Asset, source: URL) throws -> BuildMarks? {
    guard let bytes = try? Data(contentsOf: source.appendingPathComponent("edit-better.json")),
      let fields = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
      fields["threePiece"] as? Bool == true else { return nil }
    return try measure(asset: asset).marks
  }
  /// Longest identical run with nonzero alpha wins; ties choose the earlier run. Half a second
  /// means ceil(fps/2) complete decoded frames (15 at 30 fps).
  public static func measure(asset: Asset) throws -> Measurement {
    guard let rate = asset.frameRate, asset.kind == .videoOnly || asset.kind == .videoAudio else {
      throw BuildMarksError.invalid("automatic measurement needs a video with a known frame rate")
    }
    let url = URL(fileURLWithPath: asset.path), stamp = try SourceFileStamp.read(url)
    let key = "\(url.path)|\(stamp)|\(rate)|\(asset.duration)"
    if let saved = lock.withLock({ cache[key] }) { return saved }
    let media = AVURLAsset(url: url)
    guard let track = media.tracks(withMediaType: .video).first else { throw RenderError.missingFrame }
    let reader = try AVAssetReader(asset: media)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBAHalf,
      kCVPixelBufferIOSurfacePropertiesKey as String: [:]])
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { throw BuildMarksError.invalid("cannot decode movie for measurement") }
    reader.add(output)
    guard reader.startReading() else { throw reader.error ?? RenderError.missingFrame }
    defer { reader.cancelReading() }
    var count: Int64 = 0, start: Int64 = 0, bestStart: Int64 = 0, bestCount: Int64 = 0
    var previousVisible = false
    var previous: SHA256.Digest?, bestHash: SHA256.Digest?, firstPositiveHash: SHA256.Digest?, width = 0, height = 0
    while true {
      try Task.checkCancellation()
      let found: Bool = try autoreleasepool {
        guard let sample = output.copyNextSampleBuffer() else { return false }
        guard let pixel = CMSampleBufferGetImageBuffer(sample) else { return true }
        let pts = try Time(CMSampleBufferGetPresentationTimeStamp(sample))
        guard pts == (try rate.time(count)) else {
          throw BuildMarksError.invalid("automatic measurement requires constant frame timing starting at zero")
        }
        guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { throw RenderError.missingFrame }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixel) else { throw RenderError.missingFrame }
        width = CVPixelBufferGetWidth(pixel); height = CVPixelBufferGetHeight(pixel)
        var hash = SHA256()
        for row in 0..<height {
          hash.update(data: Data(bytes: base.advanced(by: row * CVPixelBufferGetBytesPerRow(pixel)), count: width * 8))
        }
        let digest = hash.finalize()
        var visible = previousVisible
        if previous != digest {
          visible = false
          // Identical decoded pixels have identical alpha. Scan a static run
          // only once, retaining one boolean rather than any pixel surfaces.
          alphaScan: for row in 0..<height {
            let values = base.advanced(by: row * CVPixelBufferGetBytesPerRow(pixel)).assumingMemoryBound(to: UInt16.self)
            for x in 0..<width where values[x * 4 + 3] & 0x7fff != 0 { visible = true; break alphaScan }
          }
          previousVisible = visible; start = count
        }
        if count == 1 { firstPositiveHash = digest }
        let run = count - start + 1
        if visible && run > bestCount { bestStart = start; bestCount = run; bestHash = digest }
        previous = digest; count += 1
        return true
      }
      if !found { break }
    }
    guard reader.status == .completed else { throw reader.error ?? RenderError.missingFrame }
    guard try SourceFileStamp.read(url) == stamp else { throw BuildMarksError.invalid("movie changed during measurement") }
    let minimum = (Int64(rate.numerator) + 2 * Int64(rate.denominator) - 1) / (2 * Int64(rate.denominator))
    let last = bestStart + bestCount - 1
    let proposed = bestCount >= minimum && bestStart > 0 && last < count
      ? try BuildMarks(buildIn: rate.time(bestStart), buildOut: rate.time(last)) : nil
    if let proposed { try proposed.validate(asset: asset) }
    let result = Measurement(marks: proposed, first: bestStart, last: last, frames: count,
      differentFrame: firstPositiveHash != nil && firstPositiveHash != bestHash ? 1 : (bestStart > 0 ? bestStart - 1 : nil),
      width: width, height: height,
      settledHash: bestHash.map { $0.map { String(format: "%02x", $0) }.joined() })
    print("THREE-PIECE \(url.lastPathComponent) \(width)x\(height) rate=\(rate.numerator)/\(rate.denominator) frames=\(count) longest=\(bestStart)...\(last) count=\(bestCount) minimum=\(minimum) marks=\(proposed == nil ? "none; linear playback" : "measured") hash=\(result.settledHash ?? "none")")
    lock.withLock { if cache.count >= 64 { cache.removeAll() }; cache[key] = result }
    return result
  }
  public static func validateReplacement(old: Asset, new: Asset, project: Project) throws {
    guard old.buildMarks != nil, new.buildMarks == nil else { return }
    func visit(_ sequence: Sequence) throws {
      func check(_ item: TimelineItem) throws {
        if case .asset(let clip) = item.content, clip.assetID == old.id, item.duration > new.duration {
          throw BuildMarksError.replacementTooShort(item.name)
        }
        switch item.content { case .compound(let s), .storyline(let s): try visit(s); default: break }
        for child in item.connected { try check(child.item) }
      }
      for item in sequence.items { try check(item) }
    }
    try visit(project.root)
  }
}
