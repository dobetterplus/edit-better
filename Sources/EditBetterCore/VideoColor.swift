@preconcurrency import AVFoundation
import CoreImage
import Foundation

/// Container/bitstream color declarations, captured before decoder defaults can
/// turn an untagged source into an apparently tagged pixel buffer.
public struct VideoColorMetadata: Sendable, Equatable, CustomStringConvertible {
  public var width: Int, height: Int
  public var primaries: String?, transfer: String?, matrix: String?
  public var gamma: Double?
  public var iccProfile: Data?
  public init(
    width: Int, height: Int, primaries: String? = nil, transfer: String? = nil,
    matrix: String? = nil, gamma: Double? = nil, iccProfile: Data? = nil
  ) {
    self.width = width
    self.height = height
    self.primaries = primaries
    self.transfer = transfer
    self.matrix = matrix
    self.gamma = gamma
    self.iccProfile = iccProfile
  }
  public init(_ format: CMFormatDescription) {
    let size = CMVideoFormatDescriptionGetDimensions(format)
    self.init(
      width: Int(size.width), height: Int(size.height),
      primaries: CMFormatDescriptionGetExtension(
        format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String,
      transfer: CMFormatDescriptionGetExtension(
        format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
      matrix: CMFormatDescriptionGetExtension(
        format, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String,
      gamma: (CMFormatDescriptionGetExtension(
        format, extensionKey: kCMFormatDescriptionExtension_GammaLevel) as? NSNumber)?.doubleValue,
      iccProfile: CMFormatDescriptionGetExtension(
        format, extensionKey: kCMFormatDescriptionExtension_ICCProfile) as? Data)
  }
  public var untagged: Bool {
    primaries == nil && transfer == nil && matrix == nil && gamma == nil && iccProfile == nil
  }
  public var description: String {
    "\(width)x\(height): primaries=\(primaries ?? "ABSENT"), transfer=\(transfer ?? "ABSENT"), matrix=\(matrix ?? "ABSENT"), gamma=\(gamma.map(String.init(describing:)) ?? "ABSENT"), ICC bytes=\(iccProfile?.count ?? 0)"
  }
  /// SD includes NTSC/PAL rasters through 576 lines; 1280-wide or taller
  /// than 576 lines is HD-or-up. Classify the encoded raster before rotation.
  public var isHD: Bool { width >= 1280 || height > 576 }
  public var resolved: VideoColorMetadata {
    VideoColorMetadata(
      width: width, height: height,
      primaries: primaries
        ?? (isHD
          ? kCVImageBufferColorPrimaries_ITU_R_709_2 as String
          : (height > 480
            ? kCVImageBufferColorPrimaries_EBU_3213 as String
            : kCVImageBufferColorPrimaries_SMPTE_C as String)),
      transfer: transfer
        ?? (gamma == nil
          ? kCVImageBufferTransferFunction_ITU_R_709_2 as String
          : kCVImageBufferTransferFunction_UseGamma as String),
      matrix: matrix
        ?? (isHD
          ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
          : kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String),
      gamma: gamma, iccProfile: iccProfile)
  }
}
public enum VideoColorPolicy {
  /// Normalize metadata only, never sample bytes. Encoded declarations win over
  /// decoder guesses. RGB buffers may already be converted: retain their actual
  /// supplied RGB color space rather than applying a second YCbCr interpretation.
  public static func prepare(_ pixels: CVPixelBuffer, declared: VideoColorMetadata) {
    let rgb = !CVPixelBufferIsPlanar(pixels)
    if rgb && CVBufferCopyAttachment(pixels, kCVImageBufferCGColorSpaceKey, nil) != nil { return }
    let color = declared.resolved
    if CVBufferCopyAttachment(pixels, kCVImageBufferColorPrimariesKey, nil) as? String
      == color.primaries,
      CVBufferCopyAttachment(pixels, kCVImageBufferTransferFunctionKey, nil) as? String
        == color.transfer,
      CVBufferCopyAttachment(pixels, kCVImageBufferYCbCrMatrixKey, nil) as? String == color.matrix,
      (CVBufferCopyAttachment(pixels, kCVImageBufferGammaLevelKey, nil) as? NSNumber)?.doubleValue
        == color.gamma,
      CVBufferCopyAttachment(pixels, kCVImageBufferICCProfileKey, nil) as? Data == color.iccProfile
    {
      return
    }
    CVBufferSetAttachment(
      pixels, kCVImageBufferColorPrimariesKey, color.primaries! as CFString, .shouldPropagate)
    CVBufferSetAttachment(
      pixels, kCVImageBufferTransferFunctionKey, color.transfer! as CFString, .shouldPropagate)
    CVBufferSetAttachment(
      pixels, kCVImageBufferYCbCrMatrixKey, color.matrix! as CFString, .shouldPropagate)
    // Do not let a cached decoder color space/ICC profile override the resolved
    // YCbCr declaration. All explicit nclc fields are retained above, including HDR.
    CVBufferRemoveAttachment(pixels, kCVImageBufferCGColorSpaceKey)
    CVBufferRemoveAttachment(pixels, kCVImageBufferICCProfileKey)
    CVBufferRemoveAttachment(pixels, kCVImageBufferGammaLevelKey)
    if let gamma = color.gamma {
      CVBufferSetAttachment(
        pixels, kCVImageBufferGammaLevelKey, NSNumber(value: gamma), .shouldPropagate)
    }
    if let profile = color.iccProfile {
      CVBufferSetAttachment(
        pixels, kCVImageBufferICCProfileKey, profile as CFData, .shouldPropagate)
    }
    if let attachments = CVBufferCopyAttachments(pixels, .shouldPropagate),
      let space = CVImageBufferCreateColorSpaceFromAttachments(attachments)?.takeRetainedValue()
    {
      CVBufferSetAttachment(pixels, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
    }
  }
  /// 10-bit biplanar buffers use explicit high-ten-bit word/range/matrix decoding.
  /// 4:2:2 halves chroma horizontally only; 4:2:0 also halves its rows.
  /// Video range: Y=(code-64)/876, C=(code-512)/896; full range: Y=code/1023,
  /// C=(code-512)/1023. No transfer or primary conversion is performed.
  /// Eight-bit YUV uses the same explicit plane ownership; RGB remains unmanaged CI.
  public static func codeImage(_ pixels:CVPixelBuffer, declared:VideoColorMetadata, reconstructChroma: Bool = true, receipts: DecoderReceiptGroup? = nil) throws -> CIImage {
    if ProcessInfo.processInfo.environment["EDITBETTER_LOG_DECODE"] == "managed" { return image(pixels,declared:declared) }
    let format=CVPixelBufferGetPixelFormatType(pixels)
    if [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange].contains(format) {
      return try LogCodeDecoder.image(pixels,declared:declared,reconstructChroma:reconstructChroma,receipts:receipts)
    }
    prepare(pixels,declared:declared)
    return CIImage(cvPixelBuffer:pixels,options:[.colorSpace:NSNull()])
  }
  public static func image(_ pixels: CVPixelBuffer, declared: VideoColorMetadata) -> CIImage {
    prepare(pixels, declared: declared)
    return CIImage(cvPixelBuffer: pixels)
  }
}
