@preconcurrency import AVFoundation
import Foundation

public enum ExportContainer: String, CaseIterable, Sendable, Codable { case mov, mp4 }
public enum ExportCodec: String, CaseIterable, Sendable, Codable { case h264, hevc, proResLT }
public enum ExportQuality: String, CaseIterable, Sendable, Codable { case high, medium }
public struct ExportOptions: Sendable, Equatable, Codable {
  public var container: ExportContainer = .mov
  public var codec: ExportCodec = .hevc
  public var quality: ExportQuality = .high
  public var width: Int, height: Int
  public var voiceStem = true, sfxStem = true, replaceExisting = false
  public var burnInCaptions = true, captionsFile = true
  public init(width: Int, height: Int) { self.width = width; self.height = height }
  public func validate() throws {
    guard width > 0, height > 0, width <= 16384, height <= 16384 else {
      throw EditError.invalid("Export dimensions must be positive values through 16384")
    }
    guard container == .mov || codec != .proResLT else { throw EditError.invalid("ProRes 422 LT requires MOV") }
  }
  public var encodedWidth: Int { width + width%2 }
  public var encodedHeight: Int { height + height%2 }
  public var paddingDescription: String {
    width%2 == 0 && height%2 == 0 ? "" : "Encoded \(encodedWidth) × \(encodedHeight); clean aperture \(width) × \(height)"
  }
  public var cleanAperture: [String:Any] {
    [AVVideoCleanApertureWidthKey:width, AVVideoCleanApertureHeightKey:height,
      AVVideoCleanApertureHorizontalOffsetKey:-Double(width%2)/2,
      AVVideoCleanApertureVerticalOffsetKey:-Double(height%2)/2]
  }
  public static let timingHelp = "Movie and stems share the nearest 48 kHz sample endpoint (≤10.4 µs adjustment)."
  public var audioDescription: String { container == .mov ? "PCM · 24-bit · 48 kHz" : "AAC · 256 kbps · 48 kHz" }
  public var videoCodec: AVVideoCodecType {
    switch codec { case .h264: return .h264; case .hevc: return .hevc; case .proResLT: return .proRes422LT }
  }
  public var bitrate: Int {
    let base: Double = codec == .h264 ? (quality == .high ? 120_000_000 : 60_000_000)
      : (quality == .high ? 80_000_000 : 40_000_000)
    return max(2_000_000, Int(base * Double(width) * Double(height) / Double(5952*3136)))
  }
  public func videoSettings(rate: FrameRate) -> [String: Any] {
    var values: [String: Any] = [AVVideoCodecKey: videoCodec, AVVideoWidthKey: encodedWidth, AVVideoHeightKey: encodedHeight,
      AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]]
    // Encode the full even surface. An odd crop is represented by the
    // container clap box after muxing, not a 4:2:0 codec conformance window.
    if codec != .proResLT {
      values[AVVideoCompressionPropertiesKey] = [AVVideoAverageBitRateKey: bitrate,
        AVVideoMaxKeyFrameIntervalKey: 15, AVVideoAllowFrameReorderingKey: false,
        AVVideoExpectedSourceFrameRateKey: Double(rate.numerator)/Double(rate.denominator),
        AVVideoProfileLevelKey: codec == .hevc ? "HEVC_Main10_AutoLevel" : AVVideoProfileLevelH264HighAutoLevel]
    }
    return values
  }
  public var audioSettings: [String: Any] {
    if container == .mp4 { return [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000,
      AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 256000] }
    return [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
      AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false,
      AVLinearPCMIsBigEndianKey: false]
  }
}
public struct ExportTiming: Sendable, Equatable {
  public let frames: Int64, samples: Int64, duration: Time, movieTimescale: Int32, videoTimescale: Int32
  public init(timeline: Time, rate: FrameRate) throws {
    guard timeline > .zero, rate.isAligned(timeline) else { throw EditError.invalid("Export timeline must contain whole frames") }
    frames = TimelineAccess.frames(timeline, rate: rate)
    samples = CMTimeConvertScale(timeline.cmTime, timescale: 48000, method: .roundHalfAwayFromZero).value
    duration = try Time(samples, 48000)
    // Independent video (rate.numerator) and audio (48k) clocks; a bounded
    // sample clock for the movie avoids an overflowing audio/video LCM.
    movieTimescale = 48000
    func gcd(_ a:Int64,_ b:Int64) -> Int64 { b == 0 ? a : gcd(b,a%b) }
    let videoLCM = Int64(rate.numerator)/gcd(Int64(rate.numerator),48000)*48000
    videoTimescale = videoLCM <= Int64(Int32.max) ? Int32(videoLCM) : rate.numerator
  }
}
public extension ExportTiming {
  func frameDuration(_ frame: Int64, rate: FrameRate) throws -> CMTime {
    if frame+1 < frames { return try rate.frame.cmTime }
    let end = CMTimeConvertScale(duration.cmTime,timescale:videoTimescale,method:.roundHalfAwayFromZero)
    return CMTimeSubtract(end,try rate.time(frame).cmTime)
  }
}
public struct ExportProgress: Sendable {
  public var fraction: Double, phase: String
  public init(_ fraction: Double, _ phase: String) { self.fraction = min(1,max(0,fraction)); self.phase = phase }
}
public struct ExportResult: Sendable, Codable {
  public let captions: URL?
  public let movie: URL, voice: URL?, sfx: URL?, frames: Int64, samples: Int64, wallMS: Double, bytes: Int64
  public init(movie: URL, voice: URL?, sfx: URL?, frames: Int64, samples: Int64, wallMS: Double, bytes: Int64, captions: URL? = nil) {
    self.movie = movie; self.voice = voice; self.sfx = sfx; self.frames = frames; self.samples = samples; self.wallMS = wallMS; self.bytes = bytes; self.captions = captions
  }

}
public enum ExportAudioSelection: Sendable { case all, voice, sfx
  public func includes(_ role: AudioRole) -> Bool {
    switch self { case .all: return true; case .voice: return role == .dialogue; case .sfx: return role == .music || role == .effects }
  }
  public func project(_ original: Project) -> Project {
    var result = original
    func sequence(_ seq: Sequence) -> Sequence { var s = seq; s.items = s.items.map(item); return s }
    func item(_ originalItem: TimelineItem) -> TimelineItem {
      var i = originalItem
      switch i.content {
      case .asset(var clip):
        if !includes(clip.effectiveRole(in: original) ?? .dialogue) { clip.enabledAudioTracks = [] }
        i.content = .asset(clip)
      case .compound(let s): i.content = .compound(sequence(s))
      case .storyline(let s): i.content = .storyline(sequence(s))
      case .title: break
      case .gap: break
      }
      i.connected = i.connected.map { c in var c = c; c.item = item(c.item); return c }
      return i
    }
    result.root = sequence(original.root)
    return result
  }
}

public enum ExportSizeChoice: Int, CaseIterable, Sendable { case project, hd, uhd, custom }
public extension ExportOptions {
  static func share(project:Project, size:ExportSizeChoice = .project, customWidth:Int = 1920, customHeight:Int = 1080,
    container:ExportContainer = .mov, codec:ExportCodec = .hevc, quality:ExportQuality = .high,
    voice:Bool = true, sfx:Bool = true) throws -> ExportOptions {
    let dimensions:(Int,Int)
    switch size {
    case .project: dimensions = (project.settings.width,project.settings.height)
    case .hd: dimensions = (1920,1080)
    case .uhd: dimensions = (3840,2160)
    case .custom: dimensions = (customWidth,customHeight)
    }
    var value = ExportOptions(width:dimensions.0,height:dimensions.1)
    value.container = container; value.codec = codec; value.quality = quality
    value.voiceStem = voice; value.sfxStem = sfx
    try value.validate(); return value
  }
}
