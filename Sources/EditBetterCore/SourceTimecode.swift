@preconcurrency import AVFoundation
import Foundation

public struct SourceTimecode: Codable, Equatable, Sendable {
  public var frames: Int64, dropFrame: Bool, rate: FrameRate
  public init(frames: Int64, dropFrame: Bool, rate: FrameRate) {
    self.frames = frames; self.dropFrame = dropFrame; self.rate = rate
  }
  public var time: Time { get throws { try rate.time(frames) } }
}

public enum SourceTimecodeReader {
  /// tmcd samples hold a big-endian signed frame count, already corrected for
  /// dropped labels. Multiplying that count by its exact frame duration is the
  /// source origin; the display's HH:MM:SS;FF is never parsed as decimal seconds.
  public static func read(_ url: URL) async throws -> SourceTimecode? {
    let media = AVURLAsset(url: url)
    guard let track = try await media.loadTracks(withMediaType: .timecode).first else {
      return try broadcastWave(url)
    }
    let reader = try AVAssetReader(asset: media)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    guard reader.canAdd(output) else { throw EditError.invalid("Cannot read timecode: \(url.path)") }
    reader.add(output)
    guard reader.startReading() else { throw reader.error ?? EditError.invalid("Timecode reader did not start: \(url.path)") }
    defer { reader.cancelReading() }
    var first: CMSampleBuffer?
    // Modern AVAssetReader emits zero-sample boundary events before payloads.
    for _ in 0..<64 {
      guard let sample = output.copyNextSampleBuffer() else { break }
      if CMSampleBufferGetNumSamples(sample) > 0 { first = sample; break }
    }
    guard let sample = first else {
      throw reader.error ?? EditError.invalid("Timecode track has no first sample (reader status \(reader.status.rawValue)): \(url.path)")
    }
    guard let format = CMSampleBufferGetFormatDescription(sample), let block = CMSampleBufferGetDataBuffer(sample) else {
      throw EditError.invalid("Timecode sample: samples=\(CMSampleBufferGetNumSamples(sample)), format=\(CMSampleBufferGetFormatDescription(sample) != nil), data=\(CMSampleBufferGetDataBuffer(sample) != nil): \(url.path)")
    }
    let duration = CMTimeCodeFormatDescriptionGetFrameDuration(format)
    guard duration.isNumeric, duration.value > 0, duration.value <= Int64(Int32.max) else {
      throw EditError.invalid("Invalid timecode frame duration: \(url.path)")
    }
    let subtype = CMFormatDescriptionGetMediaSubType(format)
    let length: Int
    switch subtype {
    case kCMTimeCodeFormatType_TimeCode32: length = 4
    case kCMTimeCodeFormatType_TimeCode64: length = 8
    default: throw EditError.invalid("Unsupported timecode sample format: \(url.path)")
    }
    guard CMBlockBufferGetDataLength(block) >= length else { throw EditError.invalid("Truncated timecode sample: \(url.path)") }
    var bytes = [UInt8](repeating: 0, count: length)
    let status = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
    guard status == noErr else { throw EditError.invalid("Timecode sample read failed: \(status)") }
    let count = bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    let frames = length == 4 ? Int64(Int32(bitPattern: UInt32(count))) : Int64(bitPattern: count)
    return SourceTimecode(frames: frames,
      dropFrame: CMTimeCodeFormatDescriptionGetTimeCodeFlags(format) & kCMTimeCodeFlag_DropFrame != 0,
      rate: FrameRate(duration.timescale, Int32(duration.value)))
  }
  /// BWF uses an unsigned sample count since midnight rather than video frames.
  /// Store it at sample rate so its source origin remains an exact rational.
  private static func broadcastWave(_ url: URL) throws -> SourceTimecode? {
    guard ["wav", "wave"].contains(url.pathExtension.lowercased()) else { return nil }
    let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
    let header = try handle.read(upToCount: 12) ?? Data()
    guard header.count == 12, ["RIFF", "RF64"].contains(String(decoding: header.prefix(4), as: UTF8.self)),
      String(decoding: header.suffix(4), as: UTF8.self) == "WAVE" else { return nil }
    func little(_ bytes: Data) -> UInt64 { bytes.enumerated().reduce(0) { $0 | UInt64($1.element) << ($1.offset * 8) } }
    var rate: UInt64?, reference: UInt64?
    for _ in 0..<256 {
      let chunk = try handle.read(upToCount: 8) ?? Data()
      guard chunk.count == 8 else { break }
      let type = String(decoding: chunk.prefix(4), as: UTF8.self), size = little(chunk.suffix(4))
      let start = try handle.offset()
      if type == "data" { break }
      if type == "fmt ", size >= 16 {
        let format = try handle.read(upToCount: 16) ?? Data()
        if format.count == 16 { rate = little(format.subdata(in: 4..<8)) }
      } else if type == "bext", size >= 346 {
        try handle.seek(toOffset: start + 338)
        let value = try handle.read(upToCount: 8) ?? Data()
        if value.count == 8 { reference = little(value) }
      }
      if let rate, let reference {
        guard rate > 0, rate <= UInt64(Int32.max), reference <= UInt64(Int64.max) else { throw EditError.invalid("BWF time reference overflow: \(url.path)") }
        return SourceTimecode(frames: Int64(reference), dropFrame: false, rate: FrameRate(Int32(rate)))
      }
      guard size < UInt64(UInt32.max) else { break }
      try handle.seek(toOffset: start + size + size % 2)
    }
    return nil
  }
  public static func hydrate(_ project: Project) async -> (Project, [String]) {
    var result = project, notes: [String] = []
    for index in result.assets.indices where result.assets[index].timecodeInspected != true {
      let asset = result.assets[index]
      if asset.kind == .stillImage { result.assets[index].timecodeInspected = true; continue }
      guard asset.status == .online, FileManager.default.fileExists(atPath: asset.path) else {
        if asset.startTimecode == nil { notes.append("Timecode origin unknown for offline \(asset.path); zero used. Reinspect when connected.") }
        continue
      }
      do {
        result.assets[index].startTimecode = try await read(URL(fileURLWithPath: asset.path))
        result.assets[index].timecodeInspected = true
      } catch { notes.append("Could not inspect timecode for \(asset.path): \(error). \(asset.startTimecode == nil ? "Zero origin used." : "Stored origin retained.")") }
    }
    return (result, notes)
  }
}
