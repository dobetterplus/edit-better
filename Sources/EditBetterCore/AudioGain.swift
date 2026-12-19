import AudioToolbox
import CoreMedia
import Foundation

public struct GainBoundary: Sendable {
  public var sample: Int64
  public var gain: Float
}
public struct GainRegion: Sendable {
  public var range: CMTimeRange
  public var gain: Float
  public init(range: CMTimeRange, gain: Float) {
    self.range = range
    self.gain = gain
  }
}
public struct GainEnvelopeRegion: Sendable {
  public var range: CMTimeRange
  public var envelope: AudioEnvelope
  public init(range: CMTimeRange, envelope: AudioEnvelope) { self.range = range; self.envelope = envelope }
}
public enum AudioGain {
  public static func prepare(_ regions: [GainEnvelopeRegion], sampleRate: Int32) -> AudioEnvelope.Table {
    AudioEnvelope.Table(regions: regions.map { region in
      AudioEnvelope.Table.Region(
        start: CMTimeConvertScale(region.range.start, timescale: sampleRate, method: .roundTowardPositiveInfinity).value,
        end: CMTimeConvertScale(CMTimeRangeGetEnd(region.range), timescale: sampleRate, method: .roundTowardPositiveInfinity).value,
        envelope: region.envelope)
    }, rate: sampleRate)
  }
  /// Prepared slices carry only a range, the exact table's region index, and
  /// whether gain varies. All range/key/fade work occurs before the callback.
  public struct SlicedTable: Sendable {
    fileprivate struct Slice: Sendable { var range: Range<Int64>, region: Int, constant: Bool }
    fileprivate struct SimpleFade: Sendable {
      var volume: Double, start: Time, end: Time, pair: FadePair, suspended: FadeEdgeSet
      func gain(sample: Int64, rate: Int32) -> Double {
        guard let time = try? Time(sample,rate) else { return 0 }
        return volume * FadeMath.gain(pair,start:start,end:end,at:time,suspended:suspended)
      }
    }
    fileprivate let exact: AudioEnvelope.Table
    fileprivate let slices: [Slice]
    fileprivate let simpleFades: [SimpleFade?]
  }
  public static func prepareSlices(_ regions: [GainEnvelopeRegion], sampleRate: Int32) -> SlicedTable {
    let exact = prepare(regions,sampleRate:sampleRate)
    func sample(_ t: Time) -> Int64 {
      CMTimeConvertScale(t.cmTime,timescale:sampleRate,method:.roundTowardPositiveInfinity).value
    }
    var slices: [SlicedTable.Slice] = []
    var simpleFades: [SlicedTable.SimpleFade?] = []
    for (index,region) in regions.enumerated() {
      let range = exact.sampleRange(region:index), e = region.envelope
      // The exact evaluator repeats this same pow for every sample. Prepare it
      // once when only the item's fades vary; keep Time/FadeMath and the final
      // Float cast identical. Keys, transitions and ancestors use the table.
      if let pair = e.audioFades, (e.volumeKeys?.isEmpty ?? true), e.ramps.isEmpty, e.ancestors.isEmpty, e.duck == nil {
        simpleFades.append(.init(volume:pow(10,AudioVolume.clamp(e.volumeDB)/20),start:e.itemStart,
          end:e.itemEnd,pair:pair,suspended:e.suspendedEdges))
      } else { simpleFades.append(nil) }
      var cuts = [range.lowerBound,range.upperBound], varying: [Range<Int64>] = []
      func boundary(_ t: Time) { cuts.append(min(range.upperBound,max(range.lowerBound,sample(t)))) }
      func window(_ a: Time?, _ b: Time?) {
        guard let a, let b else { return }
        boundary(a); boundary(b)
        let lower = max(range.lowerBound,sample(a)), upper = min(range.upperBound,sample(b))
        if upper > lower { varying.append(lower..<upper) }
      }
      func fades(_ pair: FadePair?, _ start: Time, _ end: Time, _ suspended: FadeEdgeSet) {
        if let f = pair?.fadeIn, !suspended.contains(.head) {
          window(try? start-f.hidden,try? start+f.length-f.hidden)
        }
        if let f = pair?.fadeOut, !suspended.contains(.tail) {
          window(try? end+f.hidden-f.length,try? end+f.hidden)
        }
      }
      func ramps(_ ramps: [TransitionRamp]) {
        for r in ramps {
          if r.audioCrossfade { window(r.start,try? r.start+r.duration) }
          else { boundary(r.edit) }
        }
      }
      fades(e.audioFades,e.itemStart,e.itemEnd,e.suspendedEdges); ramps(e.ramps)
      // FX-DUCK: the dip varies only on its ramps; the ducked and unducked stretches stay constant slices.
      if let duck = e.duck {
        for (a,b) in duck.rampWindows {
          let lower = min(range.upperBound,max(range.lowerBound,Int64((a*Double(sampleRate)).rounded(.down))))
          let upper = min(range.upperBound,max(range.lowerBound,Int64((b*Double(sampleRate)).rounded(.up))+1))
          cuts += [lower,upper]
          if upper > lower { varying.append(lower..<upper) }
        }
      }
      for a in e.ancestors { fades(a.audioFades,a.start,a.end,a.suspendedEdges); ramps(a.ramps) }
      let keys = e.volumeKeys ?? []
      func timeline(_ content: Time) -> Time? {
        guard let offset = try? content - e.contentStart else { return nil }
        if RetimeFault.on("EB_FAULT_VOLUME_LINEAR") { return try? e.itemStart + offset }
        guard let local = RetimeMap.local(e.retime, ofContent: offset) else { return nil }
        return try? e.itemStart + local
      }
      if let map = e.retime {
        var local = Time.zero
        for piece in map.pieces { if let t = try? e.itemStart + local { boundary(t) }; local = try! local + piece.duration }
      }
      for key in keys { if let time = timeline(key.time) { boundary(time) } }
      for (a,b) in zip(keys,keys.dropFirst()) where a.interp != .hold {
        // Even equal smooth endpoints can have nonzero neighbouring tangents.
        if e.retime != nil {
          // A curve spanning a trimmed endpoint still varies over the visible interval.
          window(e.itemStart, e.itemEnd)
        } else { window(timeline(a.time), timeline(b.time)) }
      }
      cuts = Array(Set(cuts)).sorted()
      for (a,b) in zip(cuts,cuts.dropFirst()) where b > a {
        slices.append(.init(range:a..<b,region:index,constant:!varying.contains { $0.lowerBound < b && $0.upperBound > a }))
      }
    }
    return SlicedTable(exact:exact,slices:slices,simpleFades:simpleFades)
  }
  /// Chris 11/30 ("like a plug being taken out of an amplifier"): while PLAYING, AVPlayer hands a track's tap up to ~80 ms of
  /// source sound past the clip's out point (measured 0.56 peak on his music, 15 dB over its clip volume). No clip governs
  /// those samples, so they played unprocessed: a burst of loud, unfaded music at every clip end. A composition track has no
  /// sound outside its clips, so anything there is zeroed. `covered` = the track's clip ranges in samples, sorted and merged.
  public static func coveredRanges(_ ranges: [CMTimeRange], sampleRate: Int32) -> [Range<Int64>] {
    let samples = ranges.map { r in
      CMTimeConvertScale(r.start, timescale: sampleRate, method: .roundTowardPositiveInfinity).value
        ..< CMTimeConvertScale(CMTimeRangeGetEnd(r), timescale: sampleRate, method: .roundTowardPositiveInfinity).value
    }.filter { !$0.isEmpty }.sorted { $0.lowerBound < $1.lowerBound }
    var merged: [Range<Int64>] = []
    for r in samples {
      if let last = merged.last, r.lowerBound <= last.upperBound { merged[merged.count - 1] = last.lowerBound ..< max(last.upperBound, r.upperBound) }
      else { merged.append(r) }
    }
    return merged
  }
  public static func silenceOutside(_ covered: UnsafeBufferPointer<Range<Int64>>, buffers: UnsafeMutablePointer<AudioBufferList>,
                                    frames: Int, startSample: Int64, bits: UInt32) {
    let list = UnsafeMutableAudioBufferListPointer(buffers), end = startSample + Int64(frames)
    var cursor = startSample, i = 0
    // Find the first range that ends after the buffer starts (ranges are few; a linear walk is allocation-free).
    while i < covered.count && covered[i].upperBound <= startSample { i += 1 }
    func zero(_ a: Int64, _ b: Int64) {
      guard b > a else { return }
      for buffer in list {
        guard let data = buffer.mData else { continue }
        let channels = max(1, Int(buffer.mNumberChannels)), first = Int(a - startSample) * channels, last = Int(b - startSample) * channels
        if bits == 32 {
          let values = data.assumingMemoryBound(to: Float.self), limit = min(last, Int(buffer.mDataByteSize) / 4)
          if limit > first { for n in first..<limit { values[n] = 0 } }
        } else if bits == 64 {
          let values = data.assumingMemoryBound(to: Double.self), limit = min(last, Int(buffer.mDataByteSize) / 8)
          if limit > first { for n in first..<limit { values[n] = 0 } }
        }
      }
    }
    while cursor < end {
      guard i < covered.count else { zero(cursor, end); return }
      let r = covered[i]
      if r.lowerBound > cursor { zero(cursor, min(end, r.lowerBound)) }
      cursor = max(cursor, r.upperBound); i += 1
    }
  }
  /// Lean test hook (11/30): frames of [start, start+frames) outside every clip on the track.
  public static func uncovered(_ covered: [Range<Int64>], startSample: Int64, frames: Int) -> [Int] {
    (0..<frames).filter { n in !covered.contains { $0.contains(startSample + Int64(n)) } }
  }
  public static func process(table: SlicedTable, buffers: UnsafeMutablePointer<AudioBufferList>,
                             frames: Int, startSample: Int64, bits: UInt32) {
    let list = UnsafeMutableAudioBufferListPointer(buffers)
    for slice in table.slices {
      let a = max(startSample,slice.range.lowerBound), b = min(startSample+Int64(frames),slice.range.upperBound)
      guard b > a else { continue }
      // Evaluate constants ONCE per intersecting slice using the same arithmetic
      // and Float cast. Ramps still evaluate exactly at every sample.
      let constant = slice.constant ? Float(table.exact.gain(sample:a,region:slice.region)) : nil
      if let gain = constant {
        guard gain != 1 else { continue }
        for buffer in list {
          guard let data = buffer.mData else { continue }
          let channels = max(1,Int(buffer.mNumberChannels)), first = Int(a-startSample)*channels, end = Int(b-startSample)*channels
          if bits == 32 {
            let values = data.assumingMemoryBound(to:Float.self), limit = min(end,Int(buffer.mDataByteSize)/4)
            if limit > first { for n in first..<limit { values[n] *= gain } }
          } else if bits == 64 {
            let values = data.assumingMemoryBound(to:Double.self), limit = min(end,Int(buffer.mDataByteSize)/8)
            if limit > first { for n in first..<limit { values[n] *= Double(gain) } }
          }
        }
      } else {
        let simple = table.simpleFades[slice.region]
        // Mono Float32 is the common playback/skim format. Hoist the buffer
        // layout outside the exact-evaluator loop; arithmetic/cast stay identical.
        if bits == 32 && list.count == 1 {
          let buffer = list[0]
          if buffer.mNumberChannels == 1, let data = buffer.mData {
            let values = data.assumingMemoryBound(to:Float.self)
            let end = min(b,startSample+Int64(buffer.mDataByteSize/4))
            if end > a {
              for n in a..<end {
                let gain = Float(simple?.gain(sample:n,rate:table.exact.rate) ?? table.exact.gain(sample:n,region:slice.region))
                if gain != 1 { values[Int(n-startSample)] *= gain }
              }
            }
            continue
          }
        }
        // Evaluate a ramp once per frame, shared by every channel/buffer.
        for n in a..<b {
          let gain = Float(simple?.gain(sample:n,rate:table.exact.rate) ?? table.exact.gain(sample:n,region:slice.region))
          guard gain != 1 else { continue }
          for buffer in list {
            guard let data = buffer.mData else { continue }
            let channels = max(1,Int(buffer.mNumberChannels)), offset = Int(n-startSample)*channels
            if bits == 32 {
              let values = data.assumingMemoryBound(to:Float.self), limit = min(offset+channels,Int(buffer.mDataByteSize)/4)
              if limit > offset { for c in offset..<limit { values[c] *= gain } }
            } else if bits == 64 {
              let values = data.assumingMemoryBound(to:Double.self), limit = min(offset+channels,Int(buffer.mDataByteSize)/8)
              if limit > offset { for c in offset..<limit { values[c] *= Double(gain) } }
            }
          }
        }
      }
    }
  }

  /// Immutable, prepared table; no allocation or locks in this per-sample path.
  /// Composition slots do not overlap, so one region governs each sample.
  public static func process(table: AudioEnvelope.Table, buffers: UnsafeMutablePointer<AudioBufferList>,
                             frames: Int, startSample: Int64, bits: UInt32) {
    let list = UnsafeMutableAudioBufferListPointer(buffers)
    for region in 0..<table.count {
      let range = table.sampleRange(region: region)
      let a = max(startSample, range.lowerBound), b = min(startSample + Int64(frames), range.upperBound)
      guard b > a else { continue }
      for sample in a..<b {
        let gain = Float(table.gain(sample: sample, region: region))
        guard gain != 1 else { continue }
        let frame = Int(sample - startSample)
        for buffer in list {
          guard let data = buffer.mData else { continue }
          let channels = max(1, Int(buffer.mNumberChannels)), offset = frame * channels
          if bits == 32 {
            let values = data.assumingMemoryBound(to: Float.self)
            let limit = min(offset + channels, Int(buffer.mDataByteSize)/4)
            if limit > offset { for c in offset..<limit { values[c] *= gain } }
          } else if bits == 64 {
            let values = data.assumingMemoryBound(to: Double.self)
            let limit = min(offset + channels, Int(buffer.mDataByteSize)/8)
            if limit > offset { for c in offset..<limit { values[c] *= Double(gain) } }
          }
        }
      }
    }
  }

  /// Called at preparation, never on the realtime process path.
  public static func boundaries(_ regions: [GainRegion], sampleRate: Int32) -> [GainBoundary] {
    func ceilSample(_ time: CMTime) -> Int64 {
      CMTimeConvertScale(time, timescale: sampleRate, method: .roundTowardPositiveInfinity).value
    }
    var events: [(Int64, Int, Float)] = []
    for region in regions {
      events.append((ceilSample(region.range.start), 1, region.gain))
      events.append((ceilSample(CMTimeRangeGetEnd(region.range)), 0, 1))
    }
    events.sort { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
    var result: [GainBoundary] = []
    for event in events {
      if result.last?.sample == event.0 {
        result[result.count - 1].gain = event.2
      } else {
        result.append(GainBoundary(sample: event.0, gain: event.2))
      }
    }
    return result
  }
  /// Binary-search once, then process constant-gain runs. No arrays, ARC objects,
  /// locks, per-sample time arithmetic, or allocation on this callback path.
  public static func process(
    boundaries: UnsafeBufferPointer<GainBoundary>,
    buffers: UnsafeMutablePointer<AudioBufferList>, frames: Int, startSample: Int64, bits: UInt32
  ) {
    var lo = 0
    var hi = boundaries.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if boundaries[mid].sample <= startSample { lo = mid + 1 } else { hi = mid }
    }
    var index = lo - 1
    var offset = 0
    let list = UnsafeMutableAudioBufferListPointer(buffers)
    while offset < frames {
      let gain = index >= 0 ? boundaries[index].gain : 1
      let next = index + 1 < boundaries.count ? boundaries[index + 1].sample : Int64.max
      let remaining = next > startSample ? next - startSample : 0
      let end = min(frames, remaining >= Int64(frames) ? frames : Int(remaining))
      if end > offset && gain != 1 {
        for buffer in list {
          guard let data = buffer.mData else { continue }
          let channels = max(1, Int(buffer.mNumberChannels))
          if bits == 32 {
            let values = data.assumingMemoryBound(to: Float.self)
            let limit = min(end * channels, Int(buffer.mDataByteSize) / 4)
            for n in offset * channels..<limit { values[n] *= gain }
          } else if bits == 64 {
            let values = data.assumingMemoryBound(to: Double.self)
            let limit = min(end * channels, Int(buffer.mDataByteSize) / 8)
            for n in offset * channels..<limit { values[n] *= Double(gain) }
          }
        }
      }
      offset = max(offset, end)
      index += 1
    }
  }
}
public struct TrackOverlap: Sendable {
  public var sourceRange: CMTimeRange
  public var offset: Time
  public var tail: Time
  public static func make(request: CMTimeRange, available: CMTimeRange) throws -> TrackOverlap {
    let intersection = CMTimeRangeGetIntersection(request, otherRange: available)
    guard intersection.isValid, intersection.duration > .zero else {
      throw EditError.invalid("Source track has no overlapping media")
    }
    return TrackOverlap(
      sourceRange: intersection,
      offset: try Time(CMTimeSubtract(intersection.start, request.start)),
      tail: try Time(CMTimeSubtract(CMTimeRangeGetEnd(request), CMTimeRangeGetEnd(intersection))))
  }
}
