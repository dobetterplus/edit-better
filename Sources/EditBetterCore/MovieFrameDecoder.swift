@preconcurrency import AVFoundation
import CoreGraphics
import Foundation

/// ImageGenerator can return RGB storage with no CGColorSpace even when the
/// movie has explicit colr/VUI declarations. Resolve that storage from the FILE's
/// verified format description, not an assumed display space. No samples change.
public final class MovieFrameDecoder {
  private let generator:AVAssetImageGenerator
  private let colorSpace:CGColorSpace
  public init(_ movie:URL, cleanAperture:Bool = false) async throws {
    let asset = AVURLAsset(url:movie)
    guard let track = try await asset.loadTracks(withMediaType:.video).first,
      let format = try await track.load(.formatDescriptions).first else { throw RenderError.missingFrame }
    let tags = VideoColorMetadata(format)
    guard tags.primaries == kCVImageBufferColorPrimaries_ITU_R_709_2 as String,
      tags.transfer == kCVImageBufferTransferFunction_ITU_R_709_2 as String,
      tags.matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String else {
      throw EditError.invalid("Movie decoder requires declared Rec709: \(tags)")
    }
    let attachments = [kCVImageBufferColorPrimariesKey:tags.primaries! as CFString,
      kCVImageBufferTransferFunctionKey:tags.transfer! as CFString,
      kCVImageBufferYCbCrMatrixKey:tags.matrix! as CFString] as CFDictionary
    guard let space = CVImageBufferCreateColorSpaceFromAttachments(attachments)?.takeRetainedValue() else {
      throw EditError.invalid("Movie declared colour space unavailable")
    }
    colorSpace = space
    generator = AVAssetImageGenerator(asset:asset)
    if cleanAperture { generator.apertureMode = .cleanAperture }
    generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
    print("  MOVIE DECODE file tags=\(tags) resolvedCGspace=\(space.name as String? ?? "none")")
  }
  public func frame(at time:CMTime) async throws -> CGImage {
    let image = try await generator.image(at:time).image
    print("  MOVIE DECODE rawCGspace=\(image.colorSpace?.name as String? ?? "none") fileCGspace=\(colorSpace.name as String? ?? "none") PTS=\(time.value)/\(time.timescale)")
    if image.colorSpace != nil { return image }
    guard let tagged = image.copy(colorSpace:colorSpace) else { throw RenderError.missingFrame }
    return tagged
  }
}
