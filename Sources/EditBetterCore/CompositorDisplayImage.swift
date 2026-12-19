import CoreGraphics
import CoreImage
import CoreVideo

/// The paused viewer and headless proof consume the SAME float receipt. Do not
/// infer colour from ImageGenerator's unrelated, potentially untagged readback.
public enum CompositorDisplayImage {
  public static func make(_ buffer:CVPixelBuffer,engine:MetalFrameEngine,deferred:Bool = true) throws -> CGImage {
    let rect = CGRect(x:0,y:0,width:CVPixelBufferGetWidth(buffer),height:CVPixelBufferGetHeight(buffer))
    guard let image = engine.context.createCGImage(CIImage(cvPixelBuffer:buffer),from:rect,format:.RGBA8,colorSpace:engine.colorSpace,deferred:deferred),
      let tagged = image.colorSpace == nil ? image.copy(colorSpace:engine.colorSpace) : image else { throw RenderError.missingFrame }
    return tagged
  }
  public static func native709() throws -> CGColorSpace {
    let attributes = [kCVImageBufferColorPrimariesKey:kCVImageBufferColorPrimaries_ITU_R_709_2,
      kCVImageBufferTransferFunctionKey:kCVImageBufferTransferFunction_ITU_R_709_2,
      kCVImageBufferYCbCrMatrixKey:kCVImageBufferYCbCrMatrix_ITU_R_709_2] as CFDictionary
    guard let space = CVImageBufferCreateColorSpaceFromAttachments(attributes)?.takeRetainedValue() else { throw RenderError.missingFrame }
    return space
  }
}
