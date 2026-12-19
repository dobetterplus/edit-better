@preconcurrency import AVFoundation
import CoreGraphics
import Foundation

public enum ExportColourDiagnostics {
  public static func tags(_ buffer:CVPixelBuffer) -> String {
    let keys:[(String,CFString)] = [("primaries",kCVImageBufferColorPrimariesKey),("transfer",kCVImageBufferTransferFunctionKey),
      ("matrix",kCVImageBufferYCbCrMatrixKey),("gamma",kCVImageBufferGammaLevelKey),("CGColorSpace",kCVImageBufferCGColorSpaceKey)]
    return keys.map { name,key in
      guard let value = CVBufferCopyAttachment(buffer,key,nil) else { return "\(name)=ABSENT" }
      if key == kCVImageBufferCGColorSpaceKey,CFGetTypeID(value) == CGColorSpace.typeID {
        let space = unsafeBitCast(value,to:CGColorSpace.self)
        return "\(name)=\(space.name as String? ?? "unnamed")"
      }
      return "\(name)=\(value)"
    }.joined(separator:", ")
  }
  public static func printBuffer(_ buffer:CVPixelBuffer,label:String) {
    let format = CVPixelBufferGetPixelFormatType(buffer)
    print("  COLOUR \(label) size=\(CVPixelBufferGetWidth(buffer))x\(CVPixelBufferGetHeight(buffer)) pixelFormat=\(format) planar=\(CVPixelBufferIsPlanar(buffer)) \(tags(buffer))")
    if format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange {
      CVPixelBufferLockBaseAddress(buffer,.readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer,.readOnly) }
      if let y = CVPixelBufferGetBaseAddressOfPlane(buffer,0),let uv = CVPixelBufferGetBaseAddressOfPlane(buffer,1) {
        let x = CVPixelBufferGetWidth(buffer)/2, row = CVPixelBufferGetHeight(buffer)/2
        let luma = y.advanced(by:row*CVPixelBufferGetBytesPerRowOfPlane(buffer,0)).assumingMemoryBound(to:UInt16.self)[x] >> 6
        let chroma = uv.advanced(by:(row/2)*CVPixelBufferGetBytesPerRowOfPlane(buffer,1)).assumingMemoryBound(to:UInt16.self)
        print("  P010 CENTRE Y=\(luma) Cb=\(chroma[(x/2)*2]>>6) Cr=\(chroma[(x/2)*2+1]>>6); video range Y64..940 C64..960")
      }
    } else if format == kCVPixelFormatType_32BGRA {
      CVPixelBufferLockBaseAddress(buffer,.readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer,.readOnly) }
      if let base = CVPixelBufferGetBaseAddress(buffer) {
        let x = CVPixelBufferGetWidth(buffer)/2,y = CVPixelBufferGetHeight(buffer)/2
        let pixel = base.advanced(by:y*CVPixelBufferGetBytesPerRow(buffer)+x*4).assumingMemoryBound(to:UInt8.self)
        print("  BGRA CENTRE RGB=\([pixel[2],pixel[1],pixel[0]]) full range 0..255")
      }
    } else if format == kCVPixelFormatType_64RGBAHalf {
      CVPixelBufferLockBaseAddress(buffer,.readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer,.readOnly) }
      guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
      let stride = CVPixelBufferGetBytesPerRow(buffer), w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
      for (x,y) in [(0,0),(w/2,h/2),(w-1,h-1)] {
        let row = base.advanced(by:y*stride).assumingMemoryBound(to:Float16.self)
        print("  FLOAT RGB (\(x),\(y)) \((0..<3).map{Float(row[x*4+$0])})")
      }
    }
  }
  public static func compareFloat(_ a:CVPixelBuffer,_ b:CVPixelBuffer,label:String) {
    guard CVPixelBufferGetPixelFormatType(a) == kCVPixelFormatType_64RGBAHalf,
      CVPixelBufferGetPixelFormatType(b) == kCVPixelFormatType_64RGBAHalf,
      CVPixelBufferGetWidth(a) == CVPixelBufferGetWidth(b),CVPixelBufferGetHeight(a) == CVPixelBufferGetHeight(b) else { return }
    CVPixelBufferLockBaseAddress(a,.readOnly); CVPixelBufferLockBaseAddress(b,.readOnly)
    defer { CVPixelBufferUnlockBaseAddress(a,.readOnly); CVPixelBufferUnlockBaseAddress(b,.readOnly) }
    guard let ap = CVPixelBufferGetBaseAddress(a),let bp = CVPixelBufferGetBaseAddress(b) else { return }
    let w = CVPixelBufferGetWidth(a),h = CVPixelBufferGetHeight(a), step = max(1,w/256)
    var mean = [Double](repeating:0,count:3), maxDiff = mean, count = 0.0
    for y in stride(from:0,to:h,by:step) {
      let ar = ap.advanced(by:y*CVPixelBufferGetBytesPerRow(a)).assumingMemoryBound(to:Float16.self)
      let br = bp.advanced(by:y*CVPixelBufferGetBytesPerRow(b)).assumingMemoryBound(to:Float16.self)
      for x in stride(from:0,to:w,by:step) {
        for c in 0..<3 { let d = abs(Double(ar[x*4+c])-Double(br[x*4+c])); mean[c] += d; maxDiff[c] = max(maxDiff[c],d) }
        count += 1
      }
    }
    print("  FLOAT DIFF \(label) sampled mean RGB=\(mean.map{$0/count}) max RGB=\(maxDiff)")
  }
}
