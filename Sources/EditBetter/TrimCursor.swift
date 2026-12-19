import AppKit
import EditBetterCore

@MainActor enum TrimCursor {
  static let left = make(direction: -1), right = make(direction: 1), roll = make(direction: 0)
  static let blade: NSCursor = {
    let image = NSImage(size: NSSize(width: 32, height: 28), flipped: true) { _ in
      let p = NSBezierPath()
      p.appendOval(in: NSRect(x: 4, y: 4, width: 8, height: 8))
      p.appendOval(in: NSRect(x: 4, y: 16, width: 8, height: 8))
      p.move(to: NSPoint(x: 11, y: 10)); p.line(to: NSPoint(x: 27, y: 24))
      p.move(to: NSPoint(x: 11, y: 18)); p.line(to: NSPoint(x: 27, y: 4))
      p.lineCapStyle = .round
      NSColor.black.setStroke(); p.lineWidth = 4; p.stroke()
      NSColor.white.setStroke(); p.lineWidth = 2; p.stroke()
      return true
    }
    image.accessibilityDescription = "Blade"
    return NSCursor(image: image, hotSpot: NSPoint(x: 16, y: 14))
  }()
  static func forHit(_ hit: TimelineHit) -> NSCursor {
    switch hit {
    case .leftEdge: return left
    case .rightEdge: return right
    case .editPoint: return roll
    case .volumeLine: return .resizeUpDown
    default: return .arrow
    }
  }
  private static func make(direction: Int) -> NSCursor {
    let image = NSImage(size: NSSize(width: 32, height: 28))
    for scale in [1, 2] {
      guard
        let rep = NSBitmapImageRep(
          bitmapDataPlanes: nil, pixelsWide: 32 * scale, pixelsHigh: 28 * scale, bitsPerSample: 8,
          samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
          bytesPerRow: 0, bitsPerPixel: 0), let graphics = NSGraphicsContext(bitmapImageRep: rep)
      else { return .resizeLeftRight }
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = graphics
      let c = graphics.cgContext
      c.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
      if direction == 1 {
        c.translateBy(x: 32, y: 0)
        c.scaleBy(x: -1, y: 1)
      }
      let p = NSBezierPath()
      p.move(to: NSPoint(x: 12, y: 5))
      p.line(to: NSPoint(x: 16, y: 5))
      p.line(to: NSPoint(x: 16, y: 23))
      p.line(to: NSPoint(x: 12, y: 23))
      if direction == 0 {
        p.move(to: NSPoint(x: 20, y: 5))
        p.line(to: NSPoint(x: 18, y: 5))
        p.line(to: NSPoint(x: 18, y: 23))
        p.line(to: NSPoint(x: 20, y: 23))
      }
      let sign: CGFloat = -1
      let x: CGFloat = 16
      p.move(to: NSPoint(x: x, y: 14))
      p.line(to: NSPoint(x: x + sign * 11, y: 14))
      p.move(to: NSPoint(x: x + sign * 7, y: 10))
      p.line(to: NSPoint(x: x + sign * 11, y: 14))
      p.line(to: NSPoint(x: x + sign * 7, y: 18))
      NSColor.black.setStroke()
      p.lineWidth = 4
      p.stroke()
      NSColor.white.setStroke()
      p.lineWidth = 2
      p.stroke()
      NSGraphicsContext.restoreGraphicsState()
      rep.size = image.size
      image.addRepresentation(rep)
    }
    return NSCursor(image: image, hotSpot: NSPoint(x: 16, y: 14))
  }
}
