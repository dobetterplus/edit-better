@preconcurrency import AVFoundation
import CoreImage
import Foundation

/// P4: alpha is a format characteristic, not an inference from the codec name.
public enum AlphaDecode {
  public static func probe(_ url: URL) -> AlphaMode? {
    let source = AVURLAsset(url: url)
    guard let track = source.tracks(withMediaType: .video).first else { return nil }
    for format in track.formatDescriptions as! [CMFormatDescription] {
      let codec = CMFormatDescriptionGetMediaSubType(format)
      guard codec == kCMVideoCodecType_AppleProRes4444 || codec == kCMVideoCodecType_AppleProRes4444XQ
        || codec == kCMVideoCodecType_HEVC else { continue }
      let contains = CMFormatDescriptionGetExtension(format,
        extensionKey: kCMFormatDescriptionExtension_ContainsAlphaChannel) as? NSNumber
      guard contains?.boolValue == true || track.hasMediaCharacteristic(.containsAlphaChannel) else { continue }
      let mode = CMFormatDescriptionGetExtension(format,
        extensionKey: kCMFormatDescriptionExtension_AlphaChannelMode) as? String
      // P4 measured StraightAlpha for ProRes and HEVC. An explicitly different
      // or unknown mode is never guessed to be straight.
      if mode == "PremultipliedAlpha" { return .premultiplied }
      if mode == "StraightAlpha" { return .straight }
    }
    return nil
  }

  /// Set BEFORE constructing CIImage. CI consumes StraightAlpha and performs
  /// the one premultiply, including when color management is disabled (P4).
  /// This is only called on the side reader's own copied surface.
  public static func prepare(_ pixels: CVPixelBuffer, asset: Asset) {
    guard let mode = asset.alpha else { return }
    CVBufferSetAttachment(pixels, kCMFormatDescriptionExtension_AlphaChannelMode,
      (mode == .straight ? "StraightAlpha" : "PremultipliedAlpha") as CFString, .shouldPropagate)
  }

  public static func prepare(_ image: CIImage, asset: Asset) -> CIImage {
    // CIImage(cvPixelBuffer:) has already consumed the tag. Premultiplying
    // here would multiply twice. CI's still-image loader also owns its alpha.
    image
  }
}
