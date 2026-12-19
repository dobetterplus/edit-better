import CoreGraphics

/// Native layer contexts and bitmap contexts can reflect either basis. CoreText
/// alone needs upright glyph axes; never flip the clip geometry with the text.
public struct CGTextOrientation: Sendable {
  public let reverseX: Bool, reverseY: Bool
  public init(_ transform: CGAffineTransform, logicalFlipped: Bool? = nil) {
    reverseX = transform.a < 0
    reverseY = logicalFlipped ?? (transform.d < 0)
  }
  public var glyphMatrix: CGAffineTransform {
    CGAffineTransform(scaleX: reverseX ? -1 : 1, y: reverseY ? -1 : 1)
  }
}
