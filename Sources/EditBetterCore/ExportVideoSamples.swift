@preconcurrency import AVFoundation
import Foundation

public enum ExportVideoSamples {
  /// AVAssetReader emits zero-sample boundary events before actual frame 0.
  /// They are neither pictures nor GOP/timestamp entries.
  public static func isPicture(_ sample:CMSampleBuffer) -> Bool {
    CMSampleBufferGetNumSamples(sample) > 0 && CMSampleBufferGetFormatDescription(sample).map {
      CMFormatDescriptionGetMediaType($0) == kCMMediaType_Video
    } == true
  }
  public static func describe(_ time:CMTime) -> String { "\(time.value)/\(time.timescale) flags=\(time.flags.rawValue)" }
}
