import CoreGraphics
import Foundation

public struct PeakPyramid: Codable, Sendable, Equatable {
  public var rate: Int32
  public var levels: [[Float]]
  public var minima: [Float]?, maxima: [Float]?, rms: [Float]?
  public init(
    samples: [Float], rate: Int32 = 200, minima: [Float]? = nil, maxima: [Float]? = nil,
    rms: [Float]? = nil
  ) {
    self.rate = rate
    self.minima = minima
    self.maxima = maxima
    self.rms = rms
    levels = [samples]
    var row = samples
    while row.count > 1 {
      var next: [Float] = []
      next.reserveCapacity((row.count + 1) / 2)
      for n in stride(from: 0, to: row.count, by: 2) {
        next.append(max(row[n], n + 1 < row.count ? row[n + 1] : 0))
      }
      levels.append(next)
      row = next
    }
  }
  public func peak(from: Time, to: Time) -> Float {
    guard !levels.isEmpty else { return 0 }
    let a = max(0, Double(from.value) * Double(rate) / Double(from.timescale))
    let b = max(a + 1, Double(to.value) * Double(rate) / Double(to.timescale))
    let level = min(levels.count - 1, max(0, Int(log2(max(1, b - a)).rounded(.down))))
    let stride = pow(2, Double(level))
    let row = levels[level]
    let start = max(0, Int(a / stride))
    let end = min(row.count, Int(ceil(b / stride)))
    guard start < end else { return 0 }
    return row[start..<end].max() ?? 0
  }
  public func statistics(from: Time, to: Time) -> (Float, Float) {
    let span =
      Double((try? to - from)?.value ?? 0) / Double((try? to - from)?.timescale ?? 1) * Double(rate)
    if span < 1, let row = levels.first, !row.isEmpty {
      let t = max(
        0,
        (Double(from.value) / Double(from.timescale) + Double(to.value) / Double(to.timescale))
          * 0.5 * Double(rate) - 0.5)
      let a = min(row.count - 1, Int(t))
      let b = min(row.count - 1, a + 1)
      let f = Float(t - Double(a))
      let peak = row[a] * (1 - f) + row[b] * f
      let r = rms.map { $0[a] * (1 - f) + $0[b] * f } ?? peak * 0.707
      return (peak, r)
    }
    let peak = peak(from: from, to: to)
    guard let rms, !rms.isEmpty else { return (peak, peak * 0.707) }
    let a = max(0, Int(Double(from.value) * Double(rate) / Double(from.timescale)))
    let b = min(
      rms.count, max(a + 1, Int(ceil(Double(to.value) * Double(rate) / Double(to.timescale)))))
    guard a < b else { return (0, 0) }
    let power = rms[a..<b].reduce(Float(0)) { $0 + $1 * $1 } / Float(b - a)
    return (peak, sqrt(power))
  }
  public static func displayHeight(_ amplitude: Float, volumeDB: Double = 0, maximum: CGFloat = 12)
    -> CGFloat
  {
    guard amplitude > 0 else { return 0 }
    let db = 20 * log10(Double(amplitude)) + volumeDB
    // 12/11 (Chris, Astra's note): the old scale hit full height at -6 dB and put -38 dB halfway, so loud phrases were
    // flat shelves and quiet sound ate half the clip. Now 0 dB is full height and the curve gives the loud end the room:
    // -3 dB 93%, -6 dB 85%, -12 dB 72%, -20 dB 54%, -38 dB 22%, -60 dB 0. Syllables, breaths and separate -6/-3/0
    // peaks read at a glance. Drawing only: sound is unchanged.
    let fraction = max(0, min(1, (db + 60) / 60))
    return maximum * CGFloat(pow(fraction, 1.5))
  }
}
/// Line knots (dB, fraction above baseline): -96/0, -48/.10,
/// -24/.25, -12/.45, 0/.80, +12/1. Travel ignores waveformScale.
/// Drags use the starting segment's slope, so the pointer can leave the band.
public struct VolumeGeometry: Sendable {
  public let band: CGRect, waveformScale: CGFloat
  public init(band: CGRect, waveformScale: CGFloat) {
    self.band = band
    self.waveformScale = waveformScale
  }
  public static let knots: [(db: Double, fraction: CGFloat)] = [
    (-96, 0), (-48, 0.10), (-24, 0.25), (-12, 0.45), (0, 0.80), (12, 1),
  ]
  public var usableHeight: CGFloat { max(0, band.height) * 0.94 }
  public var baseline: CGFloat { band.maxY }
  public var hitTolerance: CGFloat { min(4, max(0, band.height) / 4) }
  private static func segment(_ db: Double, increasing: Bool = false) -> Int {
    let db = AudioVolume.clamp(db)
    for i in 0..<knots.count - 1 {
      if increasing ? db < knots[i + 1].db : db <= knots[i + 1].db { return i }
    }
    return knots.count - 2
  }
  public static func lineFraction(_ db: Double) -> CGFloat {
    let value = AudioVolume.clamp(db), i = segment(value)
    let a = knots[i], b = knots[i + 1]
    return a.fraction + CGFloat((value - a.db) / (b.db - a.db)) * (b.fraction - a.fraction)
  }
  public func lineY(_ db: Double) -> CGFloat { baseline - Self.lineFraction(db) * usableHeight }
  public func inverse(_ y: CGFloat) -> Double {
    guard usableHeight > 0 else { return -96 }
    let fraction = max(0, min(1, (baseline - y) / usableHeight))
    for i in 0..<Self.knots.count - 1 {
      let a = Self.knots[i], b = Self.knots[i + 1]
      if fraction <= b.fraction {
        return AudioVolume.clamp(a.db + Double((fraction - a.fraction) / (b.fraction - a.fraction)) * (b.db - a.db))
      }
    }
    return 12
  }
  public func waveformHeight(_ amplitude: Float, volumeDB: Double) -> CGFloat {
    let maximum = max(0, band.height) * 0.94
    return min(maximum, PeakPyramid.displayHeight(amplitude, volumeDB: volumeDB, maximum: maximum) * waveformScale)
  }
  public static func format(_ db: Double) -> String {
    if abs(db) < 0.05 { return "0 dB" }
    return String(format: "%@%.1f dB", db < 0 ? "−" : "+", abs(db))
  }
  public func dragDelta(to db: Double, from start: Double) -> CGFloat {
    let i = Self.segment(start, increasing: db > start)
    let a = Self.knots[i], b = Self.knots[i + 1]
    let pointsPerDB = usableHeight * (b.fraction - a.fraction) / CGFloat(b.db - a.db)
    return -CGFloat(db - start) * pointsPerDB
  }
  public func dragged(from db: Double, deltaY: CGFloat, whole: Bool = false, fine: Bool = false) -> Double {
    guard usableHeight > 0 else { return AudioVolume.clamp(db) }
    let i = Self.segment(db, increasing: deltaY < 0)
    let a = Self.knots[i], b = Self.knots[i + 1]
    let slope = usableHeight * (b.fraction - a.fraction) / CGFloat(b.db - a.db)
    let raw = AudioVolume.clamp(db - Double(deltaY / slope))
    if whole { return raw.rounded() }
    // Plain and Option drags commit values matching the tenth-dB readout.
    return (raw * 10).rounded() / 10
  }
}

public extension VolumeGeometry {
  /// Content time under a clip-local x offset (points from the clip's left edge). nil on overflow.
  static func contentTime(sourceIn: Time, retime: RetimeMap?, localX: CGFloat, zoom: CGFloat, rate: FrameRate) -> Time? {
    guard zoom > 0, localX.isFinite else { return nil }
    let fps = Double(rate.numerator) / Double(rate.denominator)
    let seconds = Double(localX / zoom) / fps
    guard seconds.isFinite, abs(seconds) < 86_400 else { return nil }
    guard let offset = try? Time(Int64((seconds * 1_000_000).rounded()), 1_000_000) else { return nil }
    return try? sourceIn + RetimeMap.content(retime, atLocal: offset)
  }
  /// The keyed volume line as a polyline over [from, to] (viewport x), sampled from `MotionEval`, so the drawing IS the gain.
  /// Adds a point just before every key so a Hold step draws as a step.
  func keyedPolyline(keys: [Keyframe], clipRect: CGRect, sourceIn: Time, retime: RetimeMap?, zoom: CGFloat, rate: FrameRate, from: CGFloat, to: CGFloat) -> [CGPoint] {
    guard !keys.isEmpty, zoom > 0 else { return [] }
    let lo = max(clipRect.minX, from), hi = min(clipRect.maxX, to)
    guard lo <= hi else { return [] }
    var xs: [CGFloat] = []
    var x = lo
    while x < hi { xs.append(x); x += 2 }
    xs.append(hi)
    let fps = Double(rate.numerator) / Double(rate.denominator)
    for key in keys {
      guard let content = try? key.time - sourceIn, let offset = RetimeMap.local(retime, ofContent: content) else { continue }
      let kx = clipRect.minX + CGFloat(Double(offset.value) / Double(offset.timescale) * fps) * zoom
      if kx > lo, kx < hi { xs.append(kx - 0.01); xs.append(kx) }
    }
    xs.sort()
    return xs.compactMap { x in
      guard let tau = Self.contentTime(sourceIn: sourceIn, retime: retime, localX: x - clipRect.minX, zoom: zoom, rate: rate) else { return nil }
      return CGPoint(x: x, y: min(lineY(MotionEval.value(keys, at: tau)), band.maxY))
    }
  }
}

public struct ThumbnailPlacement: Sendable {
  public var time: Time
  public var rect: CGRect
  public var tolerance: Time
}
public enum ThumbnailSampling {
  public static func placements(
    _ clip: TimelineClipRect, visible: CGRect, aspect: CGFloat, rate: FrameRate, zoom: CGFloat
  ) throws -> [ThumbnailPlacement] {
    let region = clip.appearance.regions(clip.rect).filmstrip
    let height: CGFloat = region.height
    guard height > 0 else { return [] }
    let width = max(1, height * aspect)
    let first = max(0, Int(floor((visible.minX - clip.rect.minX) / width)))
    let last = max(
      first,
      min(Int(ceil(clip.rect.width / width)), Int(ceil((visible.maxX - clip.rect.minX) / width))))
    guard clip.rect.width >= 35, last - first < 10000 else { return [] }
    return try (first..<last).map { n in
      let frame = Int64((CGFloat(n) * width / zoom).rounded(.down))
      let source = try clip.sourceIn + RetimeMap.content(clip.retime, atLocal: rate.time(frame))
      let span = try RetimeMap.content(clip.retime, atLocal: rate.time(frame) + rate.time(max(1, Int64((width / zoom).rounded(.up))))) - RetimeMap.content(clip.retime, atLocal: rate.time(frame))
      let sourceFrames = max(1, TimelineAccess.frames(span, rate: clip.sourceRate))
      // Buckets share their origin at source frame zero across cuts and zooms.
      // Nested power-of-two grids reuse coarser-grid images at finer zooms.
      var stride: Int64 = 1
      while stride <= sourceFrames / 2 { stride *= 2 }
      let absoluteFrame = TimelineAccess.frames(source, rate: clip.sourceRate)
      let bucket = (absoluteFrame + stride / 2) / stride * stride
      return ThumbnailPlacement(
        time: try clip.sourceRate.time(bucket),
        rect: CGRect(
          x: clip.rect.minX + CGFloat(n) * width, y: region.minY, width: width,
          height: height),
        tolerance: try Time(
          stride * Int64(clip.sourceRate.denominator), clip.sourceRate.numerator * 2))
    }
  }
}

public struct WaveformColumn: Sendable {
  public var x: CGFloat, height: CGFloat
  public var rmsHeight: CGFloat = 0, peakDB: Double = -100
  public var from: Time, to: Time
}
public enum WaveformDrawing {
  public static func columns(
    _ clip: TimelineClipRect, visible: CGRect, scale: CGFloat,
    rate: FrameRate, zoom: CGFloat, peaks: [Int: PeakPyramid]
  ) throws -> [WaveformColumn] {
    let crop = clip.rect.intersection(visible)
    guard !crop.isNull, crop.width > 0 else { return [] }
    let count = Int(ceil(crop.width * scale))
    guard count < 100000 else { throw EditError.invalid("Waveform crop too wide") }
    let sampleRate: Int32 = 48000
    func source(_ x: CGFloat) throws -> Time {
      let frames = Double(max(0, x - clip.rect.minX) / zoom)
      let samples = Int64(
        (frames * Double(rate.denominator) * Double(sampleRate) / Double(rate.numerator)).rounded(
          .down))
      return try clip.sourceIn + RetimeMap.content(clip.retime, atLocal: min(clip.duration, Time(samples, sampleRate)))
    }
    return try (0..<count).map { n in
      let x = crop.minX + CGFloat(n) / scale
      let a = try source(x)
      let b = try source(min(crop.maxX, x + 1 / scale))
      let stats = a < b ? clip.audioTracks.compactMap { peaks[$0]?.statistics(from: a, to: b) } : []
      let peak = stats.map { $0.0 }.max() ?? 0
      let rms = stats.map { $0.1 }.max() ?? 0
      let geometry = VolumeGeometry(band: clip.appearance.regions(clip.rect).waveform, waveformScale: clip.appearance.waveformScale)
      return WaveformColumn(
        x: x,
        height: geometry.waveformHeight(peak, volumeDB: clip.volumeDB),
        rmsHeight: geometry.waveformHeight(rms, volumeDB: clip.volumeDB),
        peakDB: 20 * log10(max(0.00001, Double(peak))) + clip.volumeDB, from: a, to: b)
    }
  }
}
