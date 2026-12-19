@preconcurrency import AVFoundation
import Foundation

/// Source timing is measured without decoding pictures or changing saved asset records.
public enum SourceFrameRate {
  public static let standard = [
    FrameRate(24000, 1001), FrameRate(24), FrameRate(25), FrameRate(30000, 1001),
    FrameRate(30), FrameRate(50), FrameRate(60000, 1001), FrameRate(60),
  ]
  public static let sampleLimit = 216_000
  // Unsupported containers retain the cursor path, bounded by the FIX G-02 allowance.
  public static let cursorSampleLimit = 36_000
  @TaskLocal public static var sampleTableEnabled = true
  /// Task-scoped check seam: disabling cursors exercises the actual import fallback.
  /// Production imports always use the default; concurrent tasks cannot change one another.
  @TaskLocal public static var sampleCursorsEnabled = true

  private static func snap(_ value: Double) -> FrameRate? {
    standard.first { rate in
      let fps = Double(rate.numerator) / Double(rate.denominator)
      return abs(value - fps) / fps <= 3e-4
    }
  }
  private static func nominalFallback(_ nominal: Double) -> FrameRate? {
    let value = (nominal * 1000).rounded()
    guard nominal.isFinite, nominal > 0, value >= 1, value <= Double(Int32.max) else { return nil }
    return FrameRate(Int32(value), 1000)
  }
  public static func choose(nominal: Double, durations: [Int64: Int], timescale: Int32) -> FrameRate? {
    let valid = durations.filter { timescale > 0 && $0.key > 0 && $0.key <= Int64(Int32.max) && $0.value > 0 }
    // R1-01: a constant rate keeps its exact rational, even near a standard rate.
    if valid.count == 1, let duration = valid.first?.key {
      return FrameRate(timescale, Int32(duration))
    }
    let mode = valid.max { a, b in a.value == b.value ? a.key > b.key : a.value < b.value }?.key
    let modalRate = mode.map { Double(timescale) / Double($0) }
    if nominal.isFinite, nominal > 0, let rate = snap(nominal) {
      let fps = Double(rate.numerator) / Double(rate.denominator)
      if modalRate == nil || abs(modalRate! - fps) / fps <= 0.05 { return rate }
    }
    if let mode, let modalRate {
      return snap(modalRate) ?? FrameRate(timescale, Int32(mode))
    }
    return nominalFallback(nominal)
  }

  public struct Measurement: Sendable {
    public let nominal: Double
    public let timescale: Int32
    public let durations: [Int64: Int]
    public let samples: Int
    public let capped: Bool
    public let timingEntries: Int?
  }
  public static func measure(_ track: AVAssetTrack) async throws -> Measurement {
    let nominal = Double(try await track.load(.nominalFrameRate))
    let timescale = try await track.load(.naturalTimeScale)
    let available = try await track.load(.canProvideSampleCursors)
    var durations: [Int64: Int] = [:], samples = 0, capped = false
    if sampleCursorsEnabled, available, timescale > 0,
      let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder()
    {
      // A URL asset's unscaled timing runs can be counted directly. Seek over mdat;
      // never load encoded pictures. Unsupported/edited/fragmented tracks use the capped cursor.
      if sampleTableEnabled, let asset = track.asset as? AVURLAsset, asset.url.isFileURL {
        do {
          let segments = try await track.load(.segments)
          if segments.count == 1, !segments[0].isEmpty,
            CMTimeCompare(segments[0].timeMapping.source.duration, segments[0].timeMapping.target.duration) == 0,
            let terminal = track.makeSampleCursorAtLastSampleInDecodeOrder()
          {
            // AVFoundation may adjust the final PRESENTATION sample's duration (including
            // reordered B frames). Read that one boundary, not every sample's table lookup.
            terminal.stepInPresentationOrder(byCount: Int64(sampleLimit))
            let raw = terminal.currentSampleDuration
            let duration = raw.isNumeric ? CMTimeConvertScale(raw, timescale: timescale, method: .roundHalfAwayFromZero) : raw
            if let table = try TimingTable(url: asset.url).scan(trackID: track.trackID, timescale: timescale,
              terminal: duration)
            {
              return Measurement(nominal: nominal, timescale: timescale, durations: table.durations,
                samples: table.samples, capped: table.capped, timingEntries: table.entries)
            }
          }
        } catch is CancellationError { throw CancellationError() }
        catch { /* Unavailable mapping/table: preserve cursor inspection. */ }
        withExtendedLifetime(asset) {}
      }
      while true {
        if samples % 1024 == 0 { try Task.checkCancellation() }
        let raw = cursor.currentSampleDuration
        if raw.isNumeric, raw > .zero {
          let duration = CMTimeConvertScale(raw, timescale: timescale, method: .roundHalfAwayFromZero)
          if duration.isNumeric, duration.value > 0, duration.value <= Int64(Int32.max) {
            durations[duration.value, default: 0] += 1
          }
        }
        samples += 1
        let advanced = cursor.stepInDecodeOrder(byCount: 1) == 1
        if samples == cursorSampleLimit { capped = advanced; break }
        if !advanced { break }
      }
    }
    return Measurement(nominal: nominal, timescale: timescale, durations: durations, samples: samples, capped: capped, timingEntries: nil)
  }
  public static func rate(of track: AVAssetTrack) async throws -> FrameRate? {
    let measurement = try await measure(track)
    if !measurement.durations.isEmpty {
      return choose(nominal: measurement.nominal, durations: measurement.durations, timescale: measurement.timescale)
    }
    // R2-01: no usable cursor histogram means exactly the old inspection rule, without snapping.
    let duration = try await track.load(.minFrameDuration)
    if duration.isNumeric, duration.timescale > 0, duration.value > 0, duration.value <= Int64(Int32.max) {
      return FrameRate(duration.timescale, Int32(duration.value))
    }
    // Keep Float arithmetic, as the old nominalFrameRate fallback did.
    let scaled = Double((Float(measurement.nominal) * 1000).rounded())
    guard scaled.isFinite, scaled >= 1, scaled <= Double(Int32.max) else { return nil }
    return FrameRate(Int32(scaled), 1000)
  }
}


/// Bounded MOV/MP4 metadata reader. Each atom header/run is visited once: O(atoms + runs).
/// Private to import measurement; malformed or unsupported layouts fall back to AVFoundation.
private final class TimingTable {
  private struct Atom { let kind: String, payload: UInt64, end: UInt64 }
  private let file: FileHandle
  private let length: UInt64
  init(url: URL) throws {
    file = try FileHandle(forReadingFrom: url)
    do { length = try file.seekToEnd() }
    catch { try? file.close(); throw error }
  }
  deinit { try? file.close() }
  private func read(_ start: UInt64, _ count: Int, end: UInt64) throws -> Data {
    guard count >= 0, start <= end, UInt64(count) <= end - start else { throw EditError.invalid("Timing table bounds") }
    try file.seek(toOffset: start)
    guard let data = try file.read(upToCount: count), data.count == count else { throw EditError.invalid("Truncated timing table") }
    return data
  }
  private func u32(_ data: Data, _ offset: Int) -> UInt32 {
    data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian }
  }
  private func atoms(_ start: UInt64, end: UInt64) throws -> [Atom] {
    var offset = start, result: [Atom] = []
    while offset < end {
      if result.count % 256 == 0 { try Task.checkCancellation() }
      guard result.count < 10_000 else { throw EditError.invalid("Excessive timing metadata atoms") }
      let header = try read(offset, 8, end: end)
      let short = u32(header, 0), kind = String(decoding: header[4..<8], as: UTF8.self)
      var size = UInt64(short), headerSize: UInt64 = 8
      if short == 1 {
        let extended = try read(offset + 8, 8, end: end)
        size = extended.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }; headerSize = 16
      } else if short == 0 { size = end - offset }
      guard size >= headerSize, size <= end - offset else { throw EditError.invalid("Invalid timing metadata atom") }
      result.append(Atom(kind: kind, payload: offset + headerSize, end: offset + size))
      offset += size
    }
    return result
  }
  private func children(_ atom: Atom) throws -> [Atom] { try atoms(atom.payload, end: atom.end) }
  private func one(_ kind: String, in atoms: [Atom]) -> Atom? {
    let matches = atoms.filter { $0.kind == kind }
    return matches.count == 1 ? matches[0] : nil
  }
  // Both tkhd's track ID and mdhd's time scale follow version/flags + two timestamps.
  private func identity(_ atom: Atom) throws -> UInt32? {
    let bytes = try read(atom.payload, 24, end: atom.end)
    guard bytes[0] <= 1 else { return nil }
    return u32(bytes, bytes[0] == 1 ? 20 : 12)
  }
  func scan(trackID: CMPersistentTrackID, timescale: Int32, terminal: CMTime)
    throws -> (durations: [Int64: Int], samples: Int, capped: Bool, entries: Int)?
  {
    let top = try atoms(0, end: length)
    guard !top.contains(where: { $0.kind == "moof" }), let movie = one("moov", in: top) else { return nil }
    let movieAtoms = try children(movie)
    guard !movieAtoms.contains(where: { $0.kind == "mvex" || $0.kind == "cmov" }) else { return nil }
    var selected: Atom?
    for track in movieAtoms where track.kind == "trak" {
      let trackAtoms = try children(track)
      guard let header = one("tkhd", in: trackAtoms), let id = try identity(header),
        Int32(exactly: id) == trackID else { continue }
      guard selected == nil, let media = one("mdia", in: trackAtoms) else { return nil }
      selected = media
    }
    guard let selected else { return nil }
    let mediaAtoms = try children(selected)
    guard let header = one("mdhd", in: mediaAtoms), try identity(header) == UInt32(timescale),
      let info = one("minf", in: mediaAtoms), let samples = one("stbl", in: try children(info)) else { return nil }
    let sampleAtoms = try children(samples)
    guard let timing = one("stts", in: sampleAtoms),
      let sizes = one("stsz", in: sampleAtoms) ?? one("stz2", in: sampleAtoms) else { return nil }
    let sizeHeader = try read(sizes.payload, 12, end: sizes.end)
    guard u32(sizeHeader, 0) == 0 else { return nil }
    let expectedSamples = Int(u32(sizeHeader, 8))
    guard expectedSamples > 0 else { return nil }
    let headerBytes = try read(timing.payload, 8, end: timing.end)
    guard u32(headerBytes, 0) == 0 else { return nil } // supported version/flags
    let entries = Int(u32(headerBytes, 4))
    guard entries > 0, UInt64(entries) * 8 == timing.end - timing.payload - 8 else { return nil }
    // Positive run counts mean at most sampleLimit runs are needed to count sampleLimit samples.
    let bytes = try read(timing.payload + 8, min(entries, SourceFrameRate.sampleLimit) * 8, end: timing.end)
    var offsets: [Int64]?
    if let composition = one("ctts", in: sampleAtoms) {
      // For partial reordered tables, intervals may need samples outside the counted prefix.
      // Preserve AVFoundation's semantics via the authorized 36,000-sample cursor fallback.
      guard expectedSamples <= SourceFrameRate.sampleLimit else { return nil }
      let header = try read(composition.payload, 8, end: composition.end)
      let compositionEntries = Int(u32(header, 4))
      guard header[0] <= 1, header[1] == 0, header[2] == 0, header[3] == 0,
        compositionEntries > 0, compositionEntries <= expectedSamples,
        UInt64(compositionEntries) * 8 == composition.end - composition.payload - 8 else { return nil }
      let data = try read(composition.payload + 8, compositionEntries * 8, end: composition.end)
      var values: [Int64] = []; values.reserveCapacity(expectedSamples)
      for i in 0..<compositionEntries {
        if i % 1024 == 0 { try Task.checkCancellation() }
        let n = Int(u32(data, i * 8))
        guard n > 0, n <= expectedSamples - values.count else { return nil }
        // QuickTime files also carry signed offsets in v0 (as AVFoundation and FFmpeg read them).
        let offset = Int64(Int32(bitPattern: u32(data, i * 8 + 4)))
        values.append(contentsOf: repeatElement(offset, count: n))
      }
      guard values.count == expectedSamples else { return nil }
      offsets = values
    }
    var histogram: [Int64: Int] = [:], count = 0, decodeTime: Int64 = 0, lastDuration: Int64 = 0
    var points: [UInt64] = []; if offsets != nil { points.reserveCapacity(expectedSamples) }
    func add(_ duration: Int64, count: Int = 1) {
      if duration > 0, duration <= Int64(Int32.max) { histogram[duration, default: 0] += count }
    }
    func finish(_ capped: Bool) throws -> (durations: [Int64: Int], samples: Int, capped: Bool, entries: Int)? {
      guard count == min(expectedSamples, SourceFrameRate.sampleLimit), capped == (expectedSamples > count) else { return nil }
      if offsets != nil {
        // Cursor durations follow presentation intervals. Fixed eight-pass radix ordering
        // preserves those intervals in O(samples), including negative composition offsets.
        let ordered = try radixSorted(points)
        for i in 1..<ordered.count {
          let previous = Int64(bitPattern: ordered[i - 1] ^ (1 << 63))
          let next = Int64(bitPattern: ordered[i] ^ (1 << 63))
          guard next > previous else { return nil } // ambiguous/duplicate PTS: native fallback
          add(next - previous)
        }
        if terminal.isNumeric { add(terminal.value) }
      } else if !capped {
        if lastDuration > 0, lastDuration <= Int64(Int32.max) {
          let remaining = histogram[lastDuration, default: 0] - 1
          if remaining == 0 { histogram.removeValue(forKey: lastDuration) }
          else { histogram[lastDuration] = remaining }
        }
        if terminal.isNumeric { add(terminal.value) }
      }
      return (histogram, count, capped, entries)
    }
    for i in 0..<min(entries, SourceFrameRate.sampleLimit) {
      if i % 1024 == 0 { try Task.checkCancellation() }
      let runCount = Int(u32(bytes, i * 8)), duration = Int64(u32(bytes, i * 8 + 4))
      guard runCount > 0 else { return nil }
      let take = min(runCount, SourceFrameRate.sampleLimit - count)
      guard count <= expectedSamples, take <= expectedSamples - count else { return nil }
      if let offsets {
        for j in 0..<take {
          points.append(UInt64(bitPattern: decodeTime + offsets[count + j]) ^ (1 << 63))
          decodeTime += duration
        }
      } else { add(duration, count: take) }
      lastDuration = duration; count += take
      if count == SourceFrameRate.sampleLimit { return try finish(runCount > take || i + 1 < entries) }
    }
    return try finish(false)
  }
  private func radixSorted(_ input: [UInt64]) throws -> [UInt64] {
    guard input.count > 1 else { return input }
    var values = input, buffer = [UInt64](repeating: 0, count: input.count)
    for shift in stride(from: 0, to: 64, by: 8) {
      try Task.checkCancellation()
      var counts = [Int](repeating: 0, count: 256)
      for value in values { counts[Int((value >> shift) & 255)] += 1 }
      var position = 0
      for i in counts.indices { let n = counts[i]; counts[i] = position; position += n }
      for value in values {
        let bucket = Int((value >> shift) & 255)
        buffer[counts[bucket]] = value; counts[bucket] += 1
      }
      swap(&values, &buffer)
    }
    return values
  }

}
