import CoreGraphics
import Foundation

/// Shared WindowServer-capture validation. Sample RGB tuples (not just the red
/// channel, which can be nearly constant in a populated dark interface).
public struct CapturePopulation: CustomStringConvertible {
  public let width:Int, height:Int, colors:Int, luminanceSpan:Int
  public init(_ image:CGImage) throws {
    width = image.width; height = image.height
    let w = min(512,width), h = min(384,height)
    guard let context = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,
      space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue), let data = context.data else {
      throw EditError.invalid("Capture population bitmap unavailable")
    }
    context.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
    let bytes = data.assumingMemoryBound(to:UInt8.self)
    var values = Set<UInt32>(), low = 255, high = 0
    for n in 0..<w*h {
      let i = n*4, r = Int(bytes[i]), g = Int(bytes[i+1]), b = Int(bytes[i+2])
      values.insert(UInt32(r<<16 | g<<8 | b))
      let y = (r+g+b)/3; low = min(low,y); high = max(high,y)
    }
    colors = values.count; luminanceSpan = high-low
  }
  public var populated:Bool { colors > 100 && luminanceSpan > 40 }
  public var description:String { "pixels=\(width)x\(height) distinctRGB=\(colors) luminanceSpan=\(luminanceSpan) populated=\(populated)" }
}
