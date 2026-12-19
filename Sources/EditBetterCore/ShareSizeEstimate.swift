import Foundation

/// FL-SHARE (Chris 10/3): the Share sheet's estimated file size, like Final Cut's share sheet.
/// Read-only arithmetic over `ExportOptions` + the exported length; it never touches the exporter or its output.
///
/// Every number below is MEASURED from real Edit Better exports, never codec theory. Source table:
/// edit-better-runs/reports/share-estimate-measure-10-8.tsv (fl-share release build, host GPU, 10/8 12:28,
/// `EBCHECK_SHARE_MEASURE=<tsv> ebcheck --pass SHARE`: 10 s of P1000444.MOV, 6K Lumix V-Log, and 10 s of the
/// 2nd Brain screen recording, each at every preset the sheet offers); ledger line SHARE-EST in
/// edit-better-runs/check-ledger.md.
///
/// The real size depends on the picture, not only the preset, so the honest number is a CEILING ("Up to about X"):
/// H.264 / HEVC: the exporter asks the encoder for an AVERAGE bitrate (`ExportOptions.bitrate`); measured video ÷
/// target ran 0.70-1.025 on camera footage (max: 6K H.264 Medium, V-Log), about 1.02 on the busy iPhone walk
/// (SHARE-EST 12:47) and 0.11-0.74 on the screen recording. ProRes 422 LT has no target; measured video bits per
/// pixel per frame: V-Log 1.00-1.08, screen recording 0.77-1.27, iPhone walk 1.54 (1080p, SHARE-EST 12:47).
/// Audio is exact arithmetic: PCM 24-bit stereo 48 kHz (MOV) or AAC 256 kbps (MP4); stems are 24-bit WAV (voice
/// mono, SFX stereo), measured exact to the byte.
public struct ShareSizeEstimate: Sendable, Equatable {
  public let movieBytes: Int64
  public let stemBytes: Int64
  public let seconds: Double
  /// H.264/HEVC ceiling over the exporter's target: measured max 1.025, plus a 7 % margin for busier pictures.
  public static let codecCeiling = 1.10
  /// ProRes 422 LT ceiling, video bits per pixel per frame: measured max 1.54 (iPhone walk 1080p), plus ~4 %.
  public static let proResBitsPerPixel = 1.6
  /// Video payload per second for these options at this frame rate.
  public static func videoBytesPerSecond(_ options: ExportOptions, rate: FrameRate) -> Double {
    if options.codec == .proResLT {
      let pixels = Double(options.encodedWidth * options.encodedHeight)
      return pixels * Double(rate.numerator) / Double(rate.denominator) * proResBitsPerPixel / 8
    }
    return Double(options.bitrate) / 8 * codecCeiling
  }
  /// The movie's own audio track (ExportOptions.audioSettings). Measured 10/8: MOV audio = exactly 288 000 B/s;
  /// the MP4 row's video bytes match the MOV row's within 0.1 %.
  public static func movieAudioBytesPerSecond(_ options: ExportOptions) -> Double {
    options.container == .mov ? 48000 * 3 * 2 : 256_000 / 8
  }
  /// Stems: 24-bit 48 kHz WAV, voice mono + SFX stereo, each with a 44-byte header (measured exact 10/8; stems over
  /// 4 GB switch to RF64 and gain a few dozen header bytes, far below the rounding shown).
  public static func stemBytes(_ options: ExportOptions, samples: Int64) -> Int64 {
    (options.voiceStem ? 44 + samples * 3 : 0) + (options.sfxStem ? 44 + samples * 3 * 2 : 0)
  }

  public init(options: ExportOptions, samples: Int64, rate: FrameRate) {
    seconds = Double(samples) / 48000
    let perSecond = Self.videoBytesPerSecond(options, rate: rate) + Self.movieAudioBytesPerSecond(options)
    movieBytes = Int64((perSecond * seconds).rounded())
    stemBytes = Self.stemBytes(options, samples: samples)
  }
  /// The estimate for exporting this whole project (root timeline, the exporter's own length rule: ExportTiming).
  public init(project: Project, options: ExportOptions) throws {
    let timing = try ExportTiming(timeline: RenderPlan.make(project).duration, rate: project.settings.frameRate)
    self.init(options: options, samples: timing.samples, rate: project.settings.frameRate)
  }

  /// Decimal units, as Finder shows them.
  public static func size(_ bytes: Int64) -> String {
    let b = Double(bytes)
    if b >= 1e9 { return String(format: b >= 10e9 ? "%.0f GB" : "%.1f GB", b / 1e9) }
    if b >= 1e6 { return String(format: "%.0f MB", max(1, b / 1e6)) }
    return String(format: "%.0f KB", max(1, b / 1e3))
  }
  /// One line for the sheet, e.g. "Up to about 1.2 GB · stems 210 MB · 10:04 long".
  public var label: String {
    let total = Int(seconds.rounded()), length = total >= 3600
      ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60) : String(format: "%d:%02d", total / 60, total % 60)
    return "Up to about " + Self.size(movieBytes)
      + (stemBytes > 0 ? " · stems \(Self.size(stemBytes))" : "") + " · \(length) long"
  }
  /// The small print under the line (fits the sheet's 390-pt line at 10 pt; real window 10/8). Stems: tooltip.
  public static let note = "Busy footage lands near this; calm shots and screen recordings lower."
}
