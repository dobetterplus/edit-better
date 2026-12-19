@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

/// An empty composition track contributes an edit range, but no playable media
/// samples. A tiny frame-timed JPEG clock gives still/gap projects a real video
/// timebase. One JPEG sample is reused via a stretched composition edit. The
/// video composition frameDuration supplies the exact cadence at every rate.
/// The clock is never drawn by MetalFrameEngine.
actor CompositionClock {
  static let shared = CompositionClock()
  private struct Entry { let source: AVURLAsset, track: AVAssetTrack, frames: Int64 }
  private var entries: [FrameRate: Entry] = [:], keepalive: [AVURLAsset] = []
  private var pending: [FrameRate: Task<Entry, Error>] = [:]
  func video(rate: FrameRate, duration: Time) async throws -> AVAssetTrack {
    let wanted: Int64 = 1 // One sample, stretched by the composition edit; independent of duration.
    if let entry = entries[rate], entry.frames >= wanted { return entry.track }
    if let job = pending[rate] {
      _ = try await job.value
      return try await video(rate: rate, duration: duration)
    }
    let count: Int64 = 1
    let job = Task {
      let entry = try await createVideo(rate: rate, count: count)
      entries[rate] = entry
      keepalive.append(entry.source)
      pending[rate] = nil
      return entry
    }
    pending[rate] = job
    do { return try await job.value.track } catch {
      pending[rate] = nil
      throw error
    }
  }
  private func createVideo(rate: FrameRate, count: Int64) async throws -> Entry {
    let c = CGContext(
      data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.setFillColor(CGColor(gray: 0, alpha: 1))
    c.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
    let jpeg = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil)
    else { throw EditError.invalid("Timing JPEG") }
    CGImageDestinationAddImage(dest, c.makeImage()!, nil)
    guard CGImageDestinationFinalize(dest) else { throw EditError.invalid("Timing JPEG encode") }
    var format: CMVideoFormatDescription?
    guard
      CMVideoFormatDescriptionCreate(
        allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_JPEG,
        width: 16, height: 16, extensions: nil, formatDescriptionOut: &format) == noErr, let format
    else { throw EditError.invalid("Timing JPEG format") }
    var block: CMBlockBuffer?
    guard
      CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault, memoryBlock: nil,
        blockLength: jpeg.length, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
        offsetToData: 0, dataLength: jpeg.length, flags: 0, blockBufferOut: &block) == noErr,
      let block
    else { throw EditError.invalid("Timing JPEG block") }
    guard
      CMBlockBufferReplaceDataBytes(
        with: jpeg.bytes, blockBuffer: block, offsetIntoDestination: 0,
        dataLength: jpeg.length) == noErr
    else { throw EditError.invalid("Timing JPEG bytes") }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "EditBetter-clock-\(UUID()).mov")
    let (writer,input) = try AVWriterGuard.configuration {
      let writer = try AVAssetWriter(outputURL:url,fileType:.mov)
      writer.movieTimeScale = rate.numerator // The held sample must not be truncated by a 600-tick movie edit.
      let input = AVAssetWriterInput(mediaType:.video,outputSettings:nil,sourceFormatHint:format)
      input.mediaTimeScale = rate.numerator
      guard writer.canAdd(input) else { throw EditError.invalid("Timing JPEG input") }
      writer.add(input)
      guard writer.startWriting() else { throw writer.error ?? EditError.invalid("Timing JPEG writer") }
      writer.startSession(atSourceTime:.zero)
      return (writer,input)
    }
    let unit = try rate.frame
    for n in 0..<count {
      while !input.isReadyForMoreMediaData {
        guard writer.status == .writing else {
          throw writer.error ?? EditError.invalid("Timing writer stalled")
        }
        try await Task.sleep(for: .milliseconds(1))
      }
      var timing = CMSampleTimingInfo(
        duration: unit.cmTime, presentationTimeStamp: try rate.time(n).cmTime,
        decodeTimeStamp: .invalid)
      var size = jpeg.length
      var sample: CMSampleBuffer?
      guard
        CMSampleBufferCreateReady(
          allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
          sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
          sampleSizeEntryCount: 1,
          sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample
      else { throw EditError.invalid("Timing JPEG sample") }
      guard input.append(sample) else {
        writer.cancelWriting()
        throw writer.error ?? EditError.invalid("Timing JPEG append")
      }
    }
    input.markAsFinished()
    await writer.finishWriting()
    guard writer.status == .completed else {
      throw writer.error ?? EditError.invalid("Timing JPEG finish")
    }
    let asset = AVURLAsset(url: url)
    guard let t = try await asset.loadTracks(withMediaType: .video).first else {
      throw EditError.invalid("Timing JPEG track")
    }
    return Entry(source: asset, track: t, frames: count)
  }
}
public enum ExactSeekCompletion {
  public static func accepts(finished: Bool, current: CMTime, target: Time) -> Bool {
    finished && current.isNumeric && (try? Time(current)) == target
  }
}
