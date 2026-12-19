@preconcurrency import AVFoundation
import AudioToolbox
import Foundation

public enum AudioMixPolicy {
  /// Host AVPlayer/audioMix comparison: centred mono is unity in each stereo
  /// channel. Movie PCMStream, stems and skim all call this same mixer.
  public static let monoCenterGain: Float = 1
  public static func gain(_ db: Double) -> Float { Float(pow(10, db / 20)) }
  public static func sample(
    _ values: [Float], frame: Int, inputChannels: Int, outputChannel: Int, outputChannels: Int,
    gain: Float
  ) -> Float {
    let input = frame * inputChannels
    if outputChannels == 1 {
      return values[input..<input + inputChannels].reduce(0, +) / Float(inputChannels) * gain
    }
    if inputChannels == 1 { return values[input] * gain * monoCenterGain }
    var value: Float = 0
    var n = 0
    for channel in stride(from: outputChannel, to: inputChannels, by: 2) {
      value += values[input + channel]
      n += 1
    }
    return value / Float(max(1, n)) * gain
  }
}
public struct AudioGrain: Sendable {
  public var samples: [Float]
  public var channels: Int = 2
  public var rate: Int = 48000
}
public enum GrainBuilder {
  public static func length(speed: Double) -> Int {
    Int((max(0.03, min(0.08, 0.08 - abs(speed) * 0.002)) * 48000).rounded())
  }
  public static func finish(_ samples: [Float], channels: Int = 2, reverse: Bool) -> AudioGrain {
    var result = samples
    let count = result.count / channels
    let fade = min(96, count / 2)
    if reverse {
      for n in 0..<count / 2 {
        for c in 0..<channels { result.swapAt(n * channels + c, (count - 1 - n) * channels + c) }
      }
    }
    if fade > 0 {
      for n in 0..<fade {
        let gain = Float(n) / Float(fade)
        for c in 0..<channels {
          result[n * channels + c] *= gain
          result[(count - 1 - n) * channels + c] *= gain
        }
      }
    }
    return AudioGrain(samples: result, channels: channels)
  }
}
public protocol GrainReading: Sendable {
  func read(at: Time, frames: Int, reverse: Bool) async throws -> AudioGrain
}
/// Every grain is a fresh bounded range; it never inherits the export stream's
/// forward-only EOF. Track objects stay open/cached for both sweep directions.
public actor GrainReader: GrainReading {
  private let plan: RenderPlan
  private struct Loaded {
    var asset: AVURLAsset
    var audio: [AVAssetTrack]
    var ranges: [CMTimeRange]
    var stamp: SourceFileStamp?
  }
  private var tracks: [String: Loaded] = [:]
  public init(project: Project, path: [UUID], media: ViewerMedia) throws {
    var resolved = project
    resolved.assets = project.assets.map { ProxyPolicy.displayAsset($0, mode: media) }
    plan = try RenderPlan.make(resolved, sequencePath: path)
  }
  public func read(at: Time, frames: Int, reverse: Bool) async throws -> AudioGrain {
    guard frames > 0 && frames <= 3840 else {
      throw EditError.invalid("Grains are bounded to 80 ms")
    }
    let begin = CMTimeConvertScale(at.cmTime, timescale: 48000, method: .roundHalfAwayFromZero)
      .value
    var mixed = [Float](repeating: 0, count: frames * 2)
    for segment in plan.segments
    where !segment.isHold && !segment.audioTracks.isEmpty && segment.components != .videoOnly {
      let start = CMTimeConvertScale(
        segment.start.cmTime, timescale: 48000, method: .roundHalfAwayFromZero
      ).value
      let end = CMTimeConvertScale(
        try segment.end.cmTime, timescale: 48000, method: .roundHalfAwayFromZero
      ).value
      let a = max(begin, start)
      let b = min(begin + Int64(frames), end)
      guard a < b else { continue }
      let key = segment.asset.path
      let stamp = try? SourceFileStamp.read(URL(fileURLWithPath: key))
      if let old = tracks[key], stamp == nil || old.stamp != stamp { tracks.removeValue(forKey: key) }
      if tracks[key] == nil {
        let asset = try SourceAsset.open(path: key, identity: segment.asset.identity)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        var ranges: [CMTimeRange] = []
        for track in audio { ranges.append(try await track.load(.timeRange)) }
        tracks[key] = Loaded(asset: asset, audio: audio, ranges: ranges, stamp: stamp)
      }
      let source = tracks[key]!
      let sourceStart = try segment.mediaTime(at: Time(a, 48000))
      for index in segment.audioTracks {
        try Task.checkCancellation()
        guard source.audio.indices.contains(index - 1) else {
          throw EditError.invalid("Grain audio track missing")
        }
        if let map = segment.retime {
          // Reuse the export reader on this grain's small window, never decode
          // all earlier speech to reach a late skimmer position.
          let localStart = try max(.zero, map.frameRate.floor(Time(a, 48000) - segment.start))
          let wantedEnd = try Time(b, 48000) - segment.start
          let floorEnd = try map.frameRate.floor(wantedEnd)
          let localEnd = try min(segment.duration, floorEnd < wantedEnd ? floorEnd + map.frameRate.frame : floorEnd)
          let window = try map.window(from: localStart, duration: localEnd - localStart)
          var grain = segment
          grain.start = try segment.start + localStart; grain.duration = try localEnd - localStart
          grain.sourceIn = try segment.sourceIn + window.sourceAdvance; grain.retime = window.map
          let stream = try ExportAudioStream(asset: source.asset, track: source.audio[index - 1], segment: grain)
          try await stream.mix(into: &mixed, at: begin, count: frames, channels: 2)
          continue
        }
        let reader = try AVAssetReader(asset: source.asset)
        let track = source.audio[index - 1]
        let f = try await track.load(.formatDescriptions).first
        let asbd = f.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
        let native = asbd?.mFormatID == kAudioFormatLinearPCM && asbd?.mSampleRate == 48000
        let output = AVAssetReaderTrackOutput(
          track: track,
          outputSettings: native
            ? nil
            : [
              AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000,
              AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            ])
        guard reader.canAdd(output) else { throw EditError.invalid("Grain decoder unavailable") }
        reader.add(output)
        let decodeStart = asbd?.mFormatID == kAudioFormatMPEGLayer3
          ? max(source.ranges[index - 1].start, CMTimeSubtract(sourceStart.cmTime, SourceAsset.mp3PreRoll))
          : sourceStart.cmTime
        reader.timeRange = CMTimeRange(start: decodeStart,
          end: CMTimeAdd(sourceStart.cmTime, CMTime(value: b - a, timescale: 48000)))
        guard reader.startReading() else { throw reader.error ?? RenderError.missingFrame }
        defer { reader.cancelReading() }
        while let sample = output.copyNextSampleBuffer() {
          try Task.checkCancellation()
          guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
          guard let desc = CMSampleBufferGetFormatDescription(sample),
            let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee
          else { continue }
          let channels = Int(pcm.mChannelsPerFrame)
          let count = CMSampleBufferGetNumSamples(sample)
          var values = [Float](repeating: 0, count: count * channels)
          try PCMFrames.read(sample) { v, n, c in values[n * channels + c] = v }
          let relative = CMTimeSubtract(
            CMSampleBufferGetPresentationTimeStamp(sample), segment.sourceIn.cmTime)
          let first =
            start
            + CMTimeConvertScale(relative, timescale: 48000, method: .roundHalfAwayFromZero).value
          for n in 0..<count where first + Int64(n) >= a && first + Int64(n) < b {
            let dest = Int(first + Int64(n) - begin)
            let sampleGain = Float(segment.envelope.gain(sample: first + Int64(n), rate: 48000))
            for c in 0..<2 {
              mixed[dest * 2 + c] += AudioMixPolicy.sample(
                values, frame: n, inputChannels: channels, outputChannel: c, outputChannels: 2,
                gain: sampleGain)
            }
          }
        }
        guard reader.status == .completed else { throw reader.error ?? RenderError.missingFrame }
      }
    }
    return GrainBuilder.finish(mixed, reverse: reverse)
  }
}

public enum AudioSkimCoverage {
  /// Fifty ms covers a late decode plus two 60 Hz intervals without growing
  /// grains past the ordered 80 ms ceiling or scheduling a stale future queue.
  public static func frames(speed: Double) -> Int { max(2400, GrainBuilder.length(speed: speed)) }
}
