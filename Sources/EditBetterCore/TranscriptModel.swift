@preconcurrency import AVFoundation
import CryptoKit
import Foundation

public struct MediaStamp: Codable, Hashable, Sendable {
  public var fileSize: Int64
  public var duration: Time
  public var audioTrackCount: Int
  /// v2: SHA-256 of encoded audio, format and sample duration. Bare hex keys are legacy PCM v1.
  public var contentFingerprint: String?
  public init(fileSize: Int64, duration: Time, audioTrackCount: Int, contentFingerprint: String? = nil) {
    self.fileSize = fileSize; self.duration = duration; self.audioTrackCount = audioTrackCount
    self.contentFingerprint = contentFingerprint
  }
  public init(asset: Asset, contentFingerprint: String? = nil) {
    self.init(fileSize: asset.identity.fileSize, duration: asset.duration, audioTrackCount: asset.audioTracks.count, contentFingerprint: contentFingerprint)
  }
}
public struct TranscriptKey: Codable, Hashable, Sendable {
  public var media: MediaStamp
  public var tracks: [Int]
  public init(media: MediaStamp, tracks: [Int]) { self.media = media; self.tracks = tracks }
}
public struct TranscriptWord: Codable, Equatable, Sendable {
  public var id: Int, text: String, start: Time, end: Time, confidence: Double?, timed: Bool
  public init(id: Int, text: String, start: Time, end: Time, confidence: Double? = nil, timed: Bool = true) {
    self.id = id; self.text = text; self.start = start; self.end = end; self.confidence = confidence; self.timed = timed
  }
}
public struct Transcript: Codable, Equatable, Sendable {
  public var key: TranscriptKey
  public var engine: String, engineVersion: String, model: String, language: String
  public var created: Double, vocabulary: [String], words: [TranscriptWord]
  public init(key: TranscriptKey, engine: String = "whisperx", engineVersion: String, model: String, language: String, created: Double = Date.timeIntervalSinceReferenceDate, vocabulary: [String] = [], words: [TranscriptWord]) {
    self.key = key; self.engine = engine; self.engineVersion = engineVersion; self.model = model; self.language = language
    self.created = created; self.vocabulary = vocabulary; self.words = words
  }
}
public struct FixToken: Codable, Equatable, Sendable {
  public var text: String, start: Time, end: Time
  public init(text: String, start: Time, end: Time) { self.text = text; self.start = start; self.end = end }
}
public struct WordFix: Codable, Equatable, Sendable {
  public var assetID: UUID, tracks: [Int], media: MediaStamp, start: Time, end: Time, tokens: [FixToken]
  public init(assetID: UUID, tracks: [Int], media: MediaStamp, start: Time, end: Time, tokens: [FixToken]) {
    self.assetID = assetID; self.tracks = tracks; self.media = media; self.start = start; self.end = end; self.tokens = tokens
  }
}
/// Runtime evidence is never saved or included in project equality. Opening/replacing a file
/// requires a fresh fingerprint job; equal headers or a stored fingerprint cannot activate it.
public enum TranscriptCheckState: Equatable, Sendable {
  case checking(UUID)
  case failed(String)
}
public struct MediaVerification: Equatable, Sendable {
  public var keys: Set<TranscriptKey> = []
  public var check: TranscriptCheckState?
  public var authorizedTransfers: [TranscriptKey: MediaStamp] = [:]
  public init() {}
  public static func == (_ lhs: Self, _ rhs: Self) -> Bool { true }
}
public enum TranscriptMedia {
  public static func active(_ stamp: MediaStamp, tracks: [Int], asset: Asset) -> Bool {
    let key = TranscriptKey(media: stamp, tracks: tracks)
    if let approved = asset.verifiedMedia.authorizedTransfers[key] {
      return approved.duration == asset.duration && approved.fileSize == asset.identity.fileSize && tracks.allSatisfy { id in asset.audioTracks.contains { $0.index == id } }
    }
    guard stamp.contentFingerprint != nil else { return false }
    return asset.verifiedMedia.keys.contains { $0.tracks == tracks && $0.media.duration == stamp.duration && $0.media.contentFingerprint == stamp.contentFingerprint }
  }
  public static func current(asset: Asset, tracks: [Int]) -> Transcript? {
    asset.transcripts.first { $0.key.tracks == tracks && active($0.key.media, tracks: tracks, asset: asset) }
  }
  public static func status(asset: Asset, tracks: [Int]) -> String? {
    if current(asset: asset, tracks: tracks) != nil { return nil }
    if asset.transcripts.contains(where: { $0.key.tracks == tracks }) {
      switch asset.verifiedMedia.check {
      case .checking: return "Checking the new file…"
      case .failed(let reason): return "Couldn't check this file: " + reason
      case nil:
        return asset.verifiedMedia.keys.contains(where: { $0.tracks == tracks }) ? "transcribe again: the file changed" : "Couldn't check this file: check not started"
      }
    }
    return "transcribe this track selection"
  }
}
/// Encoded audio is stable even when an AAC decoder produces different low Float32 bits.
/// Transcription still consumes the shared native-rate PCM path; verification needs no decode.
public enum MediaFingerprint {
  public static func isLegacy(_ value: String?) -> Bool {
    guard let value else { return false }
    return value.count == 64 && value.allSatisfy { $0.isHexDigit && !$0.isUppercase }
  }
  public static func valid(_ value: String) -> Bool {
    isLegacy(value) || (value.hasPrefix("v2:") && isLegacy(String(value.dropFirst(3))))
  }
  public static func compute(asset: Asset, tracks selection: [Int], consumePCM: (@Sendable (Int, [URL]) async throws -> Void)? = nil) async throws -> TranscriptKey {
    let tracks = selection.sorted(), url = URL(fileURLWithPath: asset.path)
    guard !tracks.isEmpty, Set(tracks).count == tracks.count, tracks.allSatisfy({ $0 > 0 }) else { throw EditError.invalid("bad_track") }
    let before = try SourceFileStamp.read(url)
    guard before.size == asset.identity.fileSize else { throw EditError.invalid("Source changed before fingerprint") }
    // Use the original encoded stream: timing normalization must never change content identity.
    let source = AVURLAsset(url: url)
    let audio = try await source.loadTracks(withMediaType: .audio)
    guard audio.count == asset.audioTracks.count, try Time(await source.load(.duration)) == asset.duration else { throw EditError.invalid("Source changed before fingerprint") }
    var digest = SHA256()
    func integer(_ value: UInt64) { var bytes = value.bigEndian; withUnsafeBytes(of: &bytes) { digest.update(data: Data($0)) } }
    digest.update(data: Data("EditBetter encoded audio v2".utf8))
    for id in tracks {
      try Task.checkCancellation()
      guard audio.indices.contains(id - 1) else { throw EditError.invalid("bad_track") }
      let track = audio[id - 1]
      integer(UInt64(id))
      let formats = try await track.load(.formatDescriptions)
      integer(UInt64(formats.count))
      for format in formats {
        guard let description = CMAudioFormatDescriptionGetStreamBasicDescription(format) else { throw EditError.invalid("fingerprint_format") }
        let d = description.pointee
        // Serialize fields explicitly: a raw ASBD includes padding bytes.
        integer(UInt64(d.mFormatID)); integer(d.mSampleRate.bitPattern); integer(UInt64(d.mChannelsPerFrame))
        integer(UInt64(d.mFormatFlags)); integer(UInt64(d.mBytesPerPacket)); integer(UInt64(d.mFramesPerPacket))
        integer(UInt64(d.mBytesPerFrame)); integer(UInt64(d.mBitsPerChannel))
        var size = 0
        if let cookie = CMAudioFormatDescriptionGetMagicCookie(format, sizeOut: &size) {
          integer(UInt64(size)); digest.update(data: Data(bytes: cookie, count: size))
        } else { integer(0) }
      }
      let range = try await track.load(.timeRange)
      let rate = asset.audioTracks[id - 1].sampleRate
      integer(UInt64(max(0, (range.duration.seconds * rate).rounded())))
      let reader = try AVAssetReader(asset: source)
      let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
      output.alwaysCopiesSampleData = false
      guard reader.canAdd(output) else { throw EditError.invalid("fingerprint_read") }
      reader.add(output)
      guard reader.startReading() else { throw reader.error ?? EditError.invalid("fingerprint_read") }
      defer { reader.cancelReading() }
      while let sample = output.copyNextSampleBuffer() {
        try Task.checkCancellation()
        // Passthrough can emit a zero-byte timing/trim marker before audio packets.
        // Its timing is represented by the track's sample duration, not payload bytes.
        guard CMSampleBufferGetTotalSampleSize(sample) > 0 else { continue }
        guard let block = CMSampleBufferGetDataBuffer(sample) else { throw EditError.invalid("fingerprint_missing_data") }
        let size = CMBlockBufferGetDataLength(block)
        var data = Data(count: size)
        let result = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: $0.baseAddress!) }
        guard result == noErr else { throw EditError.invalid("fingerprint_read") }
        digest.update(data: data)
      }
      guard reader.status == .completed else { throw reader.error ?? EditError.invalid("fingerprint_read") }
    }
    if let consumePCM { _ = try await decoded(asset: asset, tracks: tracks, consumePCM: consumePCM) }
    guard try SourceFileStamp.read(url) == before else { throw EditError.invalid("Source changed during fingerprint") }
    let hash = "v2:" + digest.finalize().map { String(format: "%02x", $0) }.joined()
    return TranscriptKey(media: MediaStamp(asset: asset, contentFingerprint: hash), tracks: tracks)
  }

  /// v1 compressed keys cannot re-prove audio (AAC Float32 decoding is nonrepeatable).
  /// For those keys ONLY, the complete recorded file stamp is the migration proof.
  public static func legacyMigrations(asset: Asset, key: TranscriptKey) async throws -> [TranscriptKey: Time] {
    guard ProcessInfo.processInfo.environment["EB_FAULT_TC_NO_V1"] != "1" else { return [:] }
    let legacy = asset.transcripts.filter { $0.key.tracks == key.tracks && isLegacy($0.key.media.contentFingerprint) }
    guard !legacy.isEmpty else { return [:] }
    let url = URL(fileURLWithPath: asset.path), before = try SourceFileStamp.read(url)
    let source = AVURLAsset(url: url), audio = try await source.loadTracks(withMediaType: .audio)
    var pcm = true
    for id in key.tracks {
      let formats = try await audio[id - 1].load(.formatDescriptions)
      if formats.isEmpty || formats.contains(where: { CMFormatDescriptionGetMediaSubType($0) != kAudioFormatLinearPCM }) { pcm = false }
    }
    let current = try MediaImporter.identity(at: url, duration: asset.duration), recorded = asset.identity
    let stampMatches = current.fileSize == recorded.fileSize && current.modificationDate == recorded.modificationDate
      && recorded.fileIdentifier != nil && current.fileIdentifier == recorded.fileIdentifier
      && recorded.volumeUUIDString != nil && current.volumeUUIDString == recorded.volumeUUIDString
    let oldHash = pcm ? try await decoded(asset: asset, tracks: key.tracks).media.contentFingerprint : nil
    // 2026-10-30 14:35 America/Chicago (CDT), the first rebuilt app with explicit AAC timing.
    let cutoff = Date(timeIntervalSince1970: 1793388900).timeIntervalSinceReferenceDate
    var measured: Time?, result: [TranscriptKey: Time] = [:]
    for transcript in legacy {
      if pcm {
        guard transcript.key.media.contentFingerprint == oldHash else { continue }
      } else {
        guard stampMatches, transcript.key.media.fileSize == current.fileSize,
          transcript.key.media.duration == key.media.duration else { continue }
      }
      var shift = Time.zero
      if !pcm && transcript.created < cutoff && AACSourceTiming.url(url) != url {
        if measured == nil { measured = try await timingShift(asset: asset, tracks: key.tracks) ?? .zero }
        shift = measured ?? .zero
      }
      result[transcript.key] = shift
      NSLog("Edit Better transcript v1 migration: %@ shift=%f", asset.path, shift.cmTime.seconds)
    }
    guard try SourceFileStamp.read(url) == before else { throw EditError.invalid("Source changed during migration") }
    return result
  }

  /// Compare original and normalized PCM directly. A unique, exactly equal non-silent
  /// window is required; no guessed priming constant and no tolerance on the match.
  public static func timingShift(asset: Asset, tracks: [Int]) async throws -> Time? {
    let url = URL(fileURLWithPath: asset.path), normalized = AACSourceTiming.url(url)
    guard normalized != url, let id = tracks.first else { return .zero }
    let rate = asset.audioTracks[id - 1].sampleRate
    func samples(_ path: URL) async throws -> [Float] {
      let source = AVURLAsset(url: path), audio = try await source.loadTracks(withMediaType: .audio)
      let reader = try AVAssetReader(asset: source)
      // Decode from the beginning so the original AAC priming path stays representative.
      let output = AVAssetReaderTrackOutput(track: audio[id - 1], outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: true])
      reader.add(output)
      guard reader.startReading() else { throw reader.error ?? EditError.invalid("migration_alignment") }
      defer { reader.cancelReading() }
      var values: [Float] = []
      let limit = Int(min(asset.duration.cmTime.seconds, 12) * rate)
      while values.count < limit, let sample = output.copyNextSampleBuffer() {
        try Task.checkCancellation()
        var needed = 0
        _ = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: &needed, bufferListOut: nil, bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        let storage = UnsafeMutableRawPointer.allocate(byteCount: needed, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        let list = storage.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: needed, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &block) == noErr else { throw EditError.invalid("migration_alignment") }
        let buffer = UnsafeMutableAudioBufferListPointer(list)[0]
        guard let bytes = buffer.mData else { throw EditError.invalid("migration_alignment") }
        values.append(contentsOf: UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: Float.self), count: Int(buffer.mDataByteSize) / 4))
      }
      guard reader.status != .failed else { throw reader.error ?? EditError.invalid("migration_alignment") }
      return values
    }
    let original = try await samples(url), current = try await samples(normalized)
    let radius = 4096, width = 4096
    // Search several speech windows; silence and periodic tones cannot prove a unique lag.
    for second in [3, 1, 6, 9] {
      let start = Int(Double(second) * rate)
      guard start >= radius, start + width + radius < min(original.count, current.count) else { continue }
      guard original[start..<start+width].contains(where: { abs($0) > 0.001 }) else { continue }
      var matches: [Int] = []
      for lag in -radius...radius {
        if stride(from: 0, to: width, by: 32).allSatisfy({ original[start + $0] == current[start + lag + $0] }),
          (0..<width).allSatisfy({ original[start + $0] == current[start + lag + $0] }) { matches.append(lag) }
      }
      if matches.count == 1 {
        NSLog("Edit Better transcript alignment: %@ lag=%d rate=%f squaredError=0", asset.path, matches[0], rate)
        return try Time(CMTime(value: Int64(matches[0]), timescale: Int32(rate)))
      }
    }
    NSLog("Edit Better transcript alignment: %@ no unique zero-error lag; keeping original times", asset.path)
    return nil
  }

  public static func decoded(asset: Asset, tracks selection: [Int], original: Bool = false, consumePCM: (@Sendable (Int, [URL]) async throws -> Void)? = nil) async throws -> TranscriptKey {
    let tracks = selection.sorted()
    guard !tracks.isEmpty, Set(tracks).count == tracks.count, tracks.allSatisfy({ $0 > 0 }) else { throw EditError.invalid("bad_track") }
    let url = URL(fileURLWithPath: asset.path), before = try SourceFileStamp.read(url)
    guard before.size == asset.identity.fileSize else { throw EditError.invalid("Source changed before fingerprint") }
    let source = try original ? AVURLAsset(url: url) : SourceAsset.open(path: asset.path, identity: asset.identity)
    let audio = try await source.loadTracks(withMediaType: .audio)
    guard audio.count == asset.audioTracks.count, try Time(await source.load(.duration)) == asset.duration else { throw EditError.invalid("Source changed before fingerprint") }
    var digest = SHA256()
    for id in tracks {
      try Task.checkCancellation()
      guard audio.indices.contains(id - 1) else { throw EditError.invalid("bad_track") }
      let reader = try AVAssetReader(asset: source)
      let output = AVAssetReaderTrackOutput(track: audio[id - 1], outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: true, AVLinearPCMIsBigEndianKey: false])
      output.alwaysCopiesSampleData = false
      guard reader.canAdd(output) else { throw EditError.invalid("fingerprint_decode") }
      reader.add(output)
      guard reader.startReading() else { throw reader.error ?? EditError.invalid("fingerprint_decode") }
      defer { reader.cancelReading() }
      let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("eb-fingerprint-\(UUID())")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      var channels: [FileHandle] = [], channelURLs: [URL] = []
      defer { for channel in channels { try? channel.close() }; try? FileManager.default.removeItem(at: folder) }
      while let sample = output.copyNextSampleBuffer() {
        try Task.checkCancellation()
        var needed = 0
        _ = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: &needed, bufferListOut: nil, bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        let storage = UnsafeMutableRawPointer.allocate(byteCount: needed, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        let list = storage.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: needed, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &block) == noErr else { throw EditError.invalid("fingerprint_decode") }
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        if channels.isEmpty {
          for i in buffers.indices {
            let url = folder.appendingPathComponent("channel-\(i).f32")
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw EditError.invalid("fingerprint_storage") }
            channelURLs.append(url); channels.append(try FileHandle(forWritingTo: url))
          }
        }
        guard channels.count == buffers.count else { throw EditError.invalid("fingerprint_decode") }
        for i in buffers.indices {
          guard let data = buffers[i].mData else { throw EditError.invalid("fingerprint_decode") }
          try channels[i].write(contentsOf: Data(bytes: data, count: Int(buffers[i].mDataByteSize)))
        }
      }
      guard reader.status == .completed, !channels.isEmpty else { throw reader.error ?? EditError.invalid("fingerprint_decode") }
      for channel in channels { try channel.close() }
      channels = []
      try await consumePCM?(id, channelURLs)
      for url in channelURLs {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
          try Task.checkCancellation(); digest.update(data: chunk)
        }
      }
    }
    guard try SourceFileStamp.read(url) == before else { throw EditError.invalid("Source changed during fingerprint") }
    return TranscriptKey(media: MediaStamp(asset: asset, contentFingerprint: digest.finalize().map { String(format: "%02x", $0) }.joined()), tracks: tracks)
  }
}
