@preconcurrency import AVFoundation
import AVConfigurationGuard
import Foundation

public enum AVWriterGuard {
  /// Catch Objective-C configuration exceptions as ordinary reported failures.
  public static func configuration<T>(_ body: () throws -> T) throws -> T {
    var value: T?, failure: Error?
    let exception = EBAVConfigurationError { do { value = try body() } catch { failure = error } }
    if let exception { throw EditError.invalid("AV writer configuration: \(exception.localizedDescription)") }
    if let failure { throw failure }
    return value!
  }
  public struct Availability: Sendable { public let video:Bool, audio:Bool }
  public static func availability(options:ExportOptions,rate:FrameRate) throws -> Availability {
    try configuration {
      try options.validate()
      let url = FileManager.default.temporaryDirectory.appendingPathComponent("EditBetter-config-\(UUID()).\(options.container.rawValue)")
      defer { try? FileManager.default.removeItem(at:url) }
      let writer = try AVAssetWriter(outputURL:url,fileType:options.container == .mov ? .mov : .mp4)
      return Availability(video:writer.canApply(outputSettings:options.videoSettings(rate:rate),forMediaType:.video),
        audio:writer.canApply(outputSettings:options.audioSettings,forMediaType:.audio))
    }
  }
  public static func requireSettings(options:ExportOptions,rate:FrameRate) throws {
    let supported = try availability(options:options,rate:rate)
    guard supported.video && supported.audio else {
      throw EditError.invalid("Export settings unavailable before rendering: codec=\(options.codec), container=\(options.container), quality=\(options.quality), size=\(options.encodedWidth)x\(options.encodedHeight), rate=\(rate.numerator)/\(rate.denominator), video.canApply=\(supported.video), audio.canApply=\(supported.audio) (\(options.audioDescription))")
    }
  }
  public static func make(to url: URL, options: ExportOptions, timing: ExportTiming,
    rate: FrameRate, audioFormat: CMAudioFormatDescription) throws -> (AVAssetWriter,AVAssetWriterInput,AVAssetWriterInput) {
    try configuration {
      try options.validate()
      let writer = try AVAssetWriter(outputURL:url,fileType:options.container == .mov ? .mov : .mp4)
      writer.movieTimeScale = timing.movieTimescale
      let settings = options.videoSettings(rate:rate)
      let videoAvailable = writer.canApply(outputSettings:settings,forMediaType:.video)
      let audioAvailable = writer.canApply(outputSettings:options.audioSettings,forMediaType:.audio)
      guard videoAvailable && audioAvailable else {
        throw EditError.invalid("Export settings unavailable: codec=\(options.codec) container=\(options.container) quality=\(options.quality) size=\(options.encodedWidth)x\(options.encodedHeight) rate=\(rate.numerator)/\(rate.denominator); video.canApply=\(videoAvailable) audio.canApply=\(audioAvailable); audio=\(options.audioDescription)")
      }
      let picture = AVAssetWriterInput(mediaType:.video,outputSettings:settings)
      picture.mediaTimeScale = timing.videoTimescale
      let sound = AVAssetWriterInput(mediaType:.audio,outputSettings:options.audioSettings,sourceFormatHint:audioFormat)
      // Audio's timebase is its sample rate. The SDK forbids mediaTimeScale here.
      guard writer.canAdd(picture),writer.canAdd(sound) else { throw EditError.invalid("Export writer inputs unavailable") }
      writer.add(picture); writer.add(sound)
      return (writer,picture,sound)
    }
  }
}
