@preconcurrency import AVFoundation
import AudioToolbox
import Foundation

/// Apple: "If you intend to insert the asset into AVMutableComposition … you should set this option to true".
/// MP3 mid-file seeks are approximate without it (10/5 report). All other formats keep plain, unshared assets.
internal enum SourceAsset {
  static let mp3PreRoll = CMTime(value: 1, timescale: 2)
  private struct Entry { let asset: AVURLAsset; let stamp: SourceFileStamp? }
  private final class State: @unchecked Sendable {
    let lock = NSLock()
    var entries: [String: Entry] = [:], order: [String] = []
    var hits = 0, misses = 0, staleEvictions = 0
    func evict(_ key: String) { entries.removeValue(forKey: key); order.removeAll { $0 == key } }
  }
  private static let state = State()
  // Probe the file's encoded audio format, not its name. A zero type hint lets
  // AudioFile identify MPEG-1/2 Layer III even under a different extension.
  private static func mp3FileType(_ url: URL) -> AudioFileTypeID? {
    var file: AudioFileID?
    guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr,
      let file else { return nil }
    defer { AudioFileClose(file) }
    var format = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    guard AudioFileGetProperty(file, kAudioFilePropertyDataFormat, &size, &format) == noErr,
      format.mFormatID == kAudioFormatMPEGLayer3 else { return nil }
    var type: AudioFileTypeID = 0
    size = UInt32(MemoryLayout<AudioFileTypeID>.size)
    guard AudioFileGetProperty(file, kAudioFilePropertyFileFormat, &size, &type) == noErr else { return nil }
    return type
  }
  static func open(path: String, identity: MediaIdentity) throws -> AVURLAsset {
    let url = URL(fileURLWithPath: path)
    // Identical to CompositionBuilder's project-identity key. A live full stamp
    // independently invalidates replacement/in-place edits while a project stays open.
    let key = "\(path)|\(identity.fileSize)|\(identity.modificationDate.timeIntervalSinceReferenceDate)|\(identity.volumeUUIDString ?? "")|\(identity.fileIdentifier ?? 0)"
    return try state.lock.withLock {
      let stamp = try? SourceFileStamp.read(url)
      if let old = state.entries[key] {
        if let stamp, old.stamp == stamp { state.hits += 1; return old.asset }
        state.evict(key); state.staleEvictions += 1
      }
      guard let type = mp3FileType(url) else { return AVURLAsset(url: AACSourceTiming.url(url)) }
      state.misses += 1
      var options: [String: Any] = [AVURLAssetPreferPreciseDurationAndTimingKey: true]
      // Raw MP3 named .m4a otherwise selects the MPEG-4 parser. Use the actual
      // detected container; MP3 tracks inside other containers keep their parser.
      if type == kAudioFileMP3Type { options[AVURLAssetOverrideMIMETypeKey] = "audio/mpeg" }
      let asset = AVURLAsset(url: url, options: options)
      if state.order.count == 16, let oldest = state.order.first { state.evict(oldest) }
      state.entries[key] = Entry(asset: asset, stamp: stamp); state.order.append(key)
      return asset
    }
  }
  static func debugStats() -> (hits: Int, misses: Int, staleEvictions: Int) {
    state.lock.withLock { (state.hits, state.misses, state.staleEvictions) }
  }
  static func debugReset() {
    state.lock.withLock {
      state.entries.removeAll(); state.order.removeAll()
      state.hits = 0; state.misses = 0; state.staleEvictions = 0
    }
  }
}
/// The sole public test view; source opening and asset ownership remain internal.
public enum SourceAssetCache {
  public static func debugStats() -> (hits: Int, misses: Int, staleEvictions: Int) { SourceAsset.debugStats() }
  public static func debugReset() { SourceAsset.debugReset() }
}

/// Bounded streaming RIFF/RF64 PCM, shared by export audio and both stem files.
/// Sample counts are explicit: missing leading/trailing audio becomes silence.
public final class PCM24WaveWriter {
  private let file: FileHandle
  public let channels: Int, targetFrames: Int64
  public private(set) var frames: Int64 = 0
  private var finished = false
  public init(url: URL, channels: Int, frames: Int64) throws {
    guard [1,2].contains(channels), frames >= 0,
      Int128(frames)*Int128(channels)*3 <= Int128(Int64.max)-104 else {
      throw EditError.invalid("WAV length overflows file offsets")
    }
    self.channels = channels; self.targetFrames = frames
    guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw EditError.invalid("Cannot create WAV") }
    file = try FileHandle(forWritingTo: url)
    try file.write(contentsOf: Self.header(channels: channels, frames: frames))
  }
  deinit { try? file.close() }
  public static func header(channels: Int, frames: Int64) -> Data {
    let bytes = UInt64(frames)*UInt64(channels)*3
    let large = bytes+36+bytes%2 > UInt64(UInt32.max)
    var d = Data((large ? "RF64" : "RIFF").utf8)
    func integer(_ n:UInt64, bytes:Int) { for shift in stride(from:0,to:bytes*8,by:8) { d.append(UInt8((n>>shift)&255)) } }
    func u16(_ n:UInt64) { integer(n,bytes:2) }; func u32(_ n:UInt64) { integer(n,bytes:4) }
    u32(large ? UInt64(UInt32.max) : bytes+36+bytes%2); d.append(Data("WAVE".utf8))
    if large {
      d.append(Data("ds64".utf8)); u32(28)
      integer(bytes+96+bytes%2,bytes:8); integer(bytes,bytes:8); integer(UInt64(frames),bytes:8); u32(0)
    }
    d.append(Data("fmt ".utf8)); u32(large ? 40 : 16); u16(large ? 0xfffe : 1); u16(UInt64(channels))
    u32(48000); u32(UInt64(48000*channels*3)); u16(UInt64(channels*3)); u16(24)
    if large {
      u16(22); u16(24); u32(channels == 1 ? 4 : 3)
      d.append(contentsOf:[1,0,0,0,0,0,16,0,128,0,0,170,0,56,155,113]) // KSDATAFORMAT_SUBTYPE_PCM
    }
    d.append(Data("data".utf8)); u32(large ? UInt64(UInt32.max) : bytes); return d
  }
  public func silence(until end:Int64) throws {
    try Task.checkCancellation()
    let end = min(end,targetFrames)
    guard end > frames else { return }
    // Sparse zero spans are real PCM silence, not a truncated placeholder. This
    // makes long gap-only stems bounded in memory and physical disk allocation.
    try file.seek(toOffset:UInt64(Self.header(channels:channels,frames:targetFrames).count)+UInt64(end)*UInt64(channels)*3)
    frames = end
  }
  public func append(_ values: [Float], startingAt start: Int64) throws {
    try silence(until: max(0,start))
    let count = values.count/channels
    let skip = max(0, Int(frames-start))
    let length = min(count, skip+Int(targetFrames-frames))
    guard skip < length else { return }
    var bytes = Data(); bytes.reserveCapacity((length-skip)*channels*3)
    for frame in skip..<length {
      for c in 0..<channels {
        let v = Double(values[frame*channels+c])
        let integer = Int32(max(-8388608,min(8388607,(v.isFinite ? v*8388608 : 0).rounded())))
        let n = UInt32(bitPattern: integer)
        bytes.append(UInt8(n&255)); bytes.append(UInt8((n>>8)&255)); bytes.append(UInt8((n>>16)&255))
      }
    }
    try file.write(contentsOf: bytes); frames += Int64(length-skip)
  }
  public func finish() throws {
    try silence(until: targetFrames)
    if targetFrames*Int64(channels)*3%2 != 0 { try file.write(contentsOf: Data([0])) }
    try file.truncate(atOffset:UInt64(Self.header(channels:channels,frames:targetFrames).count)+UInt64(targetFrames)*UInt64(channels)*3+UInt64(targetFrames*Int64(channels)*3%2))
    try file.synchronize(); try file.close(); finished = true
  }
}
/// Role-aware offline mixer. Each original track remains separate until this
/// bounded 48k-float summing step; clip gain and timeline placement are explicit.
final class ExportAudioStream {
  let asset: AVURLAsset, track: AVAssetTrack, segment: RenderSegment
  let start: Int64, end: Int64, gain: Float
  private var reader: AVAssetReader?, output: AVAssetReaderOutput?
  private var retimedAsset: AVMutableComposition?
  private var sourcePCM: (directory: URL, asset: AVURLAsset)?
  private var values: [Float] = [], cursor = 0, sampleStart: Int64 = 0, inputChannels = 1
  private var ended = false
  private var expectedEnd: Int64 = 0, deliveredEnd: Int64 = 0
  private var readingToTrackEnd = false, recoverAfter: Int64?
  private var stretch: OfflineAudioStretch?, stretchBase: Int64 = 0
  init(asset: AVURLAsset, track: AVAssetTrack, segment: RenderSegment) throws {
    self.asset = asset; self.track = track; self.segment = segment
    start = CMTimeConvertScale(segment.start.cmTime,timescale: 48000,method: .roundHalfAwayFromZero).value
    end = CMTimeConvertScale(try segment.end.cmTime,timescale: 48000,method: .roundHalfAwayFromZero).value
    gain = AudioMixPolicy.gain(segment.volumeDB)
    (base, edge) = DeclickEdges.split(segment.envelope, start: segment.start, end: try segment.end)
    baseConstant = base.isConstant
  }
  /// The envelope without its 5 ms edge ease, and the ease, evaluated only within 300 samples of the piece's edges, so the
  /// ease costs export nothing elsewhere.
  private let base: AudioEnvelope, edge: AncestorTerm?, baseConstant: Bool
  private func sampleGain(_ n: Int64) -> Float {
    let g = baseConstant ? gain : Float(base.gain(sample: n, rate: 48000))
    guard let edge, n < start + 300 || n >= end - 300, let t = try? Time(n, 48000) else { return g }
    return g * Float(edge.gain(at: t))
  }
  deinit {
    stretch = nil
    reader?.cancelReading()
    if let sourcePCM { try? FileManager.default.removeItem(at: sourcePCM.directory) }
  }
  private func prepare(readToTrackEnd: Bool = false) async throws {
    if segment.isHold { ended = true; return }
    if let map = segment.retime, map.pieces.first?.rate != .normal { try await prepareRetimed(); return }
    let wanted = CMTimeRange(start: segment.sourceStart.cmTime,duration: segment.sourceDuration.cmTime)
    let available = try await track.load(.timeRange)
    let overlap = CMTimeRangeGetIntersection(wanted,otherRange: available)
    if !overlap.isValid || overlap.duration <= .zero { ended = true; return }
    let r = try AVAssetReader(asset: asset)
    let description = try await track.load(.formatDescriptions).first
    let original = description.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
    let native = original?.mFormatID == kAudioFormatLinearPCM && original?.mSampleRate == 48000
    let settings: [String:Any]? = native ? nil : [AVFormatIDKey:kAudioFormatLinearPCM,
      AVSampleRateKey:48000,AVLinearPCMBitDepthKey:32,AVLinearPCMIsFloatKey:true]
    let o = AVAssetReaderTrackOutput(track: track,outputSettings: settings)
    o.alwaysCopiesSampleData = false
    guard r.canAdd(o) else { throw EditError.invalid("Export track decoder unavailable") }
    // Decode past the cut so compressed decoders and SRC deliver the final partial
    // buffer. The margin is decoder input only: mix() clips output to expectedEnd,
    // computed from the EXACT source intersection, never to this read-ahead endpoint.
    expectedEnd = min(end, CMTimeConvertScale(CMTimeAdd(segment.start.cmTime,
      CMTimeSubtract(CMTimeRangeGetEnd(overlap), segment.sourceStart.cmTime)),
      timescale: 48000, method: .roundHalfAwayFromZero).value)
    deliveredEnd = start + CMTimeConvertScale(CMTimeSubtract(overlap.start, segment.sourceStart.cmTime),
      timescale: 48000, method: .roundHalfAwayFromZero).value
    let trackEnd = CMTimeRangeGetEnd(available)
    let decodeEnd = readToTrackEnd ? trackEnd : min(trackEnd, CMTimeAdd(CMTimeRangeGetEnd(overlap), CMTime(value: 1, timescale: 10)))
    readingToTrackEnd = decodeEnd == trackEnd
    let decodeStart = original?.mFormatID == kAudioFormatMPEGLayer3
      ? max(available.start, CMTimeSubtract(overlap.start, SourceAsset.mp3PreRoll)) : overlap.start
    r.add(o); r.timeRange = CMTimeRange(start: decodeStart, end: decodeEnd)
    guard r.startReading() else { throw EditError.invalid("Export audio read \(asset.url.path), native=\(native): \(String(describing:r.error))") }
    reader = r; output = o
  }
  private func prepareRetimed() async throws {
    let wanted = CMTimeRange(start: segment.sourceStart.cmTime, duration: segment.sourceDuration.cmTime)
    let available = try await track.load(.timeRange)
    let overlap = CMTimeRangeGetIntersection(wanted, otherRange: available)
    guard overlap.isValid, overlap.duration > .zero else { ended = true; return }
    guard let first = try segment.timelineTime(ofContent: Time(overlap.start)),
      let last = try segment.timelineTime(ofContent: Time(CMTimeRangeGetEnd(overlap)))
    else { throw EditError.invalid("retime_audio_overlap_outside_piece") }
    let offset = try first - segment.start, length = try last - first
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("EditBetter-retime-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    var keepPCM = false
    defer { if !keepPCM { try? FileManager.default.removeItem(at: directory) } }
    let file = directory.appendingPathComponent("source.wav")
    let description = try await track.load(.formatDescriptions).first
    let channels = max(1, Int(description.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame } ?? 1))
    let sourceFrames = CMTimeConvertScale(overlap.duration, timescale: 48000, method: .roundHalfAwayFromZero).value
    do {
      var unscaled = segment
      unscaled.start = .zero; unscaled.duration = try Time(overlap.duration)
      unscaled.sourceIn = try Time(overlap.start); unscaled.retime = nil
      unscaled.volumeDB = 0; unscaled.envelope = .unity
      let decoded = try ExportAudioStream(asset: asset, track: track, segment: unscaled)
      // Preserve floating-point headroom until the clip's gain has been applied.
      var writer: AVAudioFile? = try AVAudioFile(forWriting: file, settings: [AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 48000, AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true],
        commonFormat: .pcmFormatFloat32, interleaved: false)
      guard let audio = AVAudioPCMBuffer(pcmFormat: writer!.processingFormat, frameCapacity: 4096),
        let planes = audio.floatChannelData else { throw EditError.invalid("retime_pcm_buffer_unavailable") }
      var cursor: Int64 = 0
      while cursor < sourceFrames {
        try Task.checkCancellation()
        let count = Int(min(4096, sourceFrames - cursor))
        var buffer = [Float](repeating: 0, count: count * channels)
        try await decoded.mix(into: &buffer, at: cursor, count: count, channels: channels)
        audio.frameLength = AVAudioFrameCount(count)
        for channel in 0..<channels { for frame in 0..<count { planes[channel][frame] = buffer[frame * channels + channel] } }
        try writer!.write(from: audio); cursor += Int64(count)
      }
      writer = nil
      // Finish the source decoder before creating the independent pitch reader.
      decoded.finishReading()
    }
    if segment.retime!.preservePitch {
      let outputFrames = CMTimeConvertScale(length.cmTime, timescale: 48000, method: .roundHalfAwayFromZero).value
      do {
        stretch = try OfflineAudioStretch(file: file, outputFrames: outputFrames, rate: Double(sourceFrames) / Double(outputFrames))
      } catch { throw EditError.invalid("Export offline stretch setup failed for \(asset.url.lastPathComponent): \(error)") }
      expectedEnd = min(end, start + CMTimeConvertScale(try (offset + length).cmTime, timescale: 48000, method: .roundHalfAwayFromZero).value)
      deliveredEnd = start + CMTimeConvertScale(offset.cmTime, timescale: 48000, method: .roundHalfAwayFromZero).value
      stretchBase = deliveredEnd
      sourcePCM = (directory, AVURLAsset(url: file)); keepPCM = true
      return
    }
    let pcmAsset = AVURLAsset(url: file)
    guard let pcmTrack = try await pcmAsset.loadTracks(withMediaType: .audio).first else { throw EditError.invalid("retime_pcm_unreadable") }
    let composition = AVMutableComposition()
    guard let target = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw EditError.invalid("retime_audio_track_unavailable") }
    let input = CMTimeRange(start: .zero, duration: CMTime(value: sourceFrames, timescale: 48000))
    try target.insertTimeRange(input, of: pcmTrack, at: offset.cmTime)
    composition.scaleTimeRange(CMTimeRange(start: offset.cmTime, duration: input.duration),
      toDuration: CMTimeConvertScale(length.cmTime, timescale: 48000, method: .roundHalfAwayFromZero))
    let r = try AVAssetReader(asset: composition)
    let o = AVAssetReaderAudioMixOutput(audioTracks: [target], audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM,
      AVSampleRateKey: 48000, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true])
    o.audioTimePitchAlgorithm = .varispeed
    guard r.canAdd(o) else { throw EditError.invalid("retime_audio_decoder_unavailable") }
    r.add(o)
    expectedEnd = min(end, start + CMTimeConvertScale(try (offset + length).cmTime, timescale: 48000, method: .roundHalfAwayFromZero).value)
    deliveredEnd = start + CMTimeConvertScale(offset.cmTime, timescale: 48000, method: .roundHalfAwayFromZero).value
    readingToTrackEnd = true
    guard r.startReading() else { throw r.error ?? EditError.invalid("retime_audio_read_failed") }
    sourcePCM = (directory, pcmAsset); keepPCM = true
    retimedAsset = composition; reader = r; output = o
  }
  private func finishReading() {
    reader?.cancelReading(); reader = nil; output = nil; retimedAsset = nil; values = []; ended = true; stretch = nil
    if let sourcePCM { self.sourcePCM = nil; try? FileManager.default.removeItem(at: sourcePCM.directory) }
  }
  func mix(into buffer: inout [Float], at blockStart: Int64, count: Int, channels: Int) async throws {
    guard !ended, end > blockStart, start < blockStart+Int64(count) else { return }
    if reader == nil && stretch == nil { try await prepare() }
    guard !ended, (reader != nil && output != nil) || stretch != nil else { return }
    while true {
      try Task.checkCancellation()
      if cursor >= values.count/inputChannels, let stretch {
        guard let block = try stretch.next() else { finishReading(); return }
        inputChannels = stretch.channels
        let frames = Int(block.frameLength)
        values = [Float](repeating: 0, count: frames * inputChannels)
        for f in 0..<frames { for c in 0..<inputChannels { values[f * inputChannels + c] = block.floatChannelData![c][f] } }
        sampleStart = stretchBase + stretch.rendered - Int64(frames)
        deliveredEnd = max(deliveredEnd, min(expectedEnd, sampleStart + Int64(frames)))
        cursor = 0
      }
      if cursor >= values.count/inputChannels, let reader, let output {
        guard let sample = output.copyNextSampleBuffer() else {
          guard reader.status == .completed else { throw reader.error ?? RenderError.missingFrame }
          if deliveredEnd < expectedEnd {
            if !readingToTrackEnd {
              // Source remains available. Retry with read-ahead to its real end,
              // Same decode start, including MP3 pre-roll, skipping everything already mixed.
              let recovered = deliveredEnd
              reader.cancelReading(); values = []; cursor = 0
              try await prepare(readToTrackEnd: true)
              deliveredEnd = recovered; recoverAfter = recovered
              try await mix(into: &buffer, at: blockStart, count: count, channels: channels)
              return
            }
            // No more source samples exist. This stream contributes silence to
            // the zero-initialized block; preserve the other streams' contributions.
            print("EXPORT AUDIO TAIL track-end silence=\(expectedEnd-deliveredEnd) samples source=\(asset.url.path)")
          }
          finishReading(); return
        }
        if CMSampleBufferGetNumSamples(sample) == 0 { continue }
        guard let f = CMSampleBufferGetFormatDescription(sample),
          let format = CMAudioFormatDescriptionGetStreamBasicDescription(f)?.pointee,
          format.mSampleRate == 48000 else {
          let details = CMSampleBufferGetFormatDescription(sample).flatMap {
            CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee
          }
          throw EditError.invalid("Export SRC did not produce 48 kHz: \(String(describing:details)), source=\(asset.url.path)")
        }
        inputChannels = max(1,Int(format.mChannelsPerFrame))
        let frames = CMSampleBufferGetNumSamples(sample)
        values = [Float](repeating:0,count: frames*inputChannels)
        try PCMFrames.read(sample) { value,frame,channel in values[frame*inputChannels+channel] = value }
        let relative = retimedAsset == nil
          ? CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sample),segment.sourceStart.cmTime)
          : CMSampleBufferGetPresentationTimeStamp(sample)
        sampleStart = start + CMTimeConvertScale(relative,timescale:48000,method:.roundHalfAwayFromZero).value
        deliveredEnd = max(deliveredEnd, min(expectedEnd, sampleStart + Int64(frames)))
        cursor = 0
        if frames == 0 { continue }
      }
      let position = sampleStart+Int64(cursor)
      if position >= expectedEnd { finishReading(); return }
      if position >= blockStart+Int64(count) { return }
      let first = max(max(start,blockStart), recoverAfter ?? start)
      if position < first { cursor += Int(min(Int64(values.count/inputChannels-cursor), first-position)); continue }
      // END rule: post-out source may support the resampler's filter, but no
      // OUTPUT at/after expectedEnd is mixed. STARTS keep the exact overlap.start,
      // EXCEPT MP3 sources, which decode from up to 0.5 s earlier (bit-reservoir
      // context, WO-05K); pre-roll output is discarded.
      let n = min(values.count/inputChannels-cursor, Int(min(expectedEnd,blockStart+Int64(count))-position))
      for frame in 0..<n {
        let dest = Int(position-blockStart+Int64(frame))*channels
        let sampleGain = sampleGain(position + Int64(frame))
        for c in 0..<channels {
          buffer[dest+c] += AudioMixPolicy.sample(values,frame:cursor+frame,inputChannels:inputChannels,
            outputChannel:c,outputChannels:channels,gain:sampleGain)
        }
      }
      cursor += n
    }
  }
}
public enum StemRenderer {
  public static func write(project: Project, selection: ExportAudioSelection, channels: Int,
    timing: ExportTiming, to url: URL, revisions:ExportSourceRevisions? = nil, progress: @Sendable (Double) -> Void = { _ in }) async throws {
    var success = false
    defer { if !success { try? FileManager.default.removeItem(at:url) } }
    try Task.checkCancellation()
    try await revisions?.verify()
    // FX-DUCK: the voice that music ducks under is heard on the ORIGINAL project, before roles are filtered (the sfx stem
    // has no dialogue left to hear), and the same speech drives the mix and both stems.
    let plan = try RenderPlan.make(selection.project(project), duckSpeech: MusicDuckingPlan.speech(project: project))
    var sources: [String: AVURLAsset] = [:], streams: [ExportAudioStream] = []
    for originalSegment in plan.segments where !originalSegment.isHold && !originalSegment.audioTracks.isEmpty && originalSegment.components != .videoOnly {
      var segment = originalSegment
      if RetimeFault.on("EB_FAULT_HOLD_AUDIO_SHORT"), let hold = plan.segments.first(where: { $0.isHold }), segment.start >= (try hold.end) {
        segment.start = try segment.start - plan.settings.frameRate.frame
      }
      guard segment.asset.status == .online, FileManager.default.fileExists(atPath:segment.asset.path) else {
        throw EditError.invalid("Stem media offline: \(segment.asset.path)")
      }
      let asset = try sources[segment.asset.path] ?? SourceAsset.open(path: segment.asset.path, identity: segment.asset.identity)
      sources[segment.asset.path] = asset
      let tracks = try await asset.loadTracks(withMediaType:.audio)
      for index in segment.audioTracks {
        guard tracks.indices.contains(index-1) else { throw EditError.invalid("Enabled stem audio track missing") }
        streams.append(try ExportAudioStream(asset:asset,track:tracks[index-1],segment:segment))
      }
    }
    let writer = try PCM24WaveWriter(url:url,channels:channels,frames:timing.samples)
    var at: Int64 = 0
    while at < timing.samples {
      try Task.checkCancellation()
      try revisions?.verifyMetadata()
      if ThumbnailBudget.shared.isInteractive { try await Task.sleep(for:.milliseconds(5)); continue }
      let active = streams.contains { $0.start <= at && $0.end > at }
      if !active {
        let next = min(timing.samples,streams.filter { $0.start > at }.map(\.start).min() ?? timing.samples)
        try writer.silence(until:next); at = next; progress(Double(at)/Double(timing.samples)); continue
      }
      let count = Int(min(4096,timing.samples-at))
      var buffer = [Float](repeating:0,count:count*channels)
      for stream in streams { try await stream.mix(into:&buffer,at:at,count:count,channels:channels) }
      try writer.append(buffer,startingAt:at); at += Int64(count)
      progress(Double(at)/Double(timing.samples)); await Task.yield()
    }
    try await revisions?.verify()
    try writer.finish(); success = true; progress(1)
  }
}

/// Apple's timeDomain stretcher, fed synchronously from the owned, bounded PCM file.
/// Offline pulls cannot starve when other work occupies the Mac's cores.
private final class OfflineAudioStretch {
  private final class Feeder {
    let file: AVAudioFile, buffer: AVAudioPCMBuffer
    var failure: Error?
    var supplied: Int64 = 0
    let starve = RetimeFault.on("EB_FAULT_STRETCH_STARVE")
    init(_ file: AVAudioFile) throws {
      self.file = file
      guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else {
        throw EditError.invalid("retime_offline_input_buffer_unavailable")
      }
      self.buffer = buffer
    }
  }
  private let engine = AVAudioEngine(), feeder: Feeder, out: AVAudioPCMBuffer
  let channels: Int, total: Int64
  private(set) var rendered: Int64 = 0
  init(file url: URL, outputFrames: Int64, rate: Double) throws {
    guard outputFrames > 0 else { throw EditError.invalid("retime_offline_empty_piece") }
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
    let format = file.processingFormat
    channels = Int(format.channelCount); total = outputFrames; feeder = try Feeder(file)
    let feed = feeder
    let source = AVAudioSourceNode(format: format) { _, _, frames, abl -> OSStatus in
      let list = UnsafeMutableAudioBufferListPointer(abl)
      var done = 0
      while done < Int(frames) {
        var want = min(Int(frames) - done, Int(feed.buffer.frameCapacity))
        // AU pulls may be only 512 frames. Count fixed PCM blocks, not callbacks,
        // and inject exactly 4096 frames without consuming any file input.
        let starveStart: Int64 = 200 * 4096, starveEnd = starveStart + 4096
        let starved = feed.starve && feed.supplied >= starveStart && feed.supplied < starveEnd
        if feed.starve {
          if feed.supplied < starveEnd {
            let boundary = feed.supplied < starveStart ? starveStart : starveEnd
            want = min(want, Int(boundary - feed.supplied))
          }
          if feed.supplied == starveStart { print("EB_FAULT_STRETCH_STARVE block=200 frames=4096 filePosition=\(feed.file.framePosition)") }
          feed.supplied += Int64(want)
        }
        var got = 0
        if !starved && feed.file.framePosition < feed.file.length {
          feed.buffer.frameLength = 0
          do { try feed.file.read(into: feed.buffer, frameCount: AVAudioFrameCount(want)) }
          catch { feed.failure = error; return kAudio_ParamError }
          got = Int(feed.buffer.frameLength)
          if got < want && feed.file.framePosition < feed.file.length {
            feed.failure = EditError.invalid("retime_offline_short_source_read")
            return kAudio_ParamError
          }
        }
        for c in 0..<list.count {
          let destination = list[c].mData!.assumingMemoryBound(to: Float.self).advanced(by: done)
          if got > 0 { destination.update(from: feed.buffer.floatChannelData![c], count: got) }
          // Only the true file tail is padded; the check-only fault simulates reader starvation.
          if got < want { (destination + got).update(repeating: 0, count: want - got) }
        }
        done += want
      }
      return noErr
    }
    var description = AudioComponentDescription(componentType: kAudioUnitType_FormatConverter,
      componentSubType: RetimeFault.on("EB_FAULT_PITCH_SPECTRAL") ? 0x6E75_7470 : 0x6970_746F,
      componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
    guard AudioComponentFindNext(nil, &description) != nil else { throw EditError.invalid("retime_offline_time_unit_unavailable") }
    let unit = AVAudioUnitTimeEffect(audioComponentDescription: description)
    engine.attach(source); engine.attach(unit)
    engine.connect(source, to: unit, format: format); engine.connect(unit, to: engine.mainMixerNode, format: format)
    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
    let status = AudioUnitSetParameter(unit.audioUnit, 0, kAudioUnitScope_Global, 0, AudioUnitParameterValue(rate), 0)
    guard status == noErr else { throw EditError.invalid("retime_offline_rate_failed \(status)") }
    guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096) else {
      throw EditError.invalid("retime_offline_output_buffer_unavailable")
    }
    out = buffer
    try engine.start()
  }
  deinit { engine.stop() }
  func next() throws -> AVAudioPCMBuffer? {
    guard rendered < total else { return nil }
    let requested = AVAudioFrameCount(min(4096, total - rendered))
    let status: AVAudioEngineManualRenderingStatus
    do { status = try engine.renderOffline(requested, to: out) }
    catch { throw EditError.invalid("Export offline stretch render failed: \(feeder.failure ?? error)") }
    if let failure = feeder.failure { throw EditError.invalid("Export offline stretch source read failed: \(failure)") }
    guard status == .success, out.frameLength == requested else {
      throw EditError.invalid("Export offline stretch render failed: status=\(status.rawValue) frames=\(out.frameLength) expected=\(requested)")
    }
    rendered += Int64(out.frameLength)
    return out
  }
}
