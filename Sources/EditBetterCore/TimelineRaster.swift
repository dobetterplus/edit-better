import CoreGraphics
import Foundation

/// AppKit only blits this bitmap. Layout, previews and text render on a utility
/// task; the same routine is used by the headless frame-budget and pixel checks.
public enum TimelineRaster {
  public static func image(
    _ layout: TimelineLayout, visible: CGRect, scale: CGFloat = 1,
    previews: [UUID: MediaPreview] = [:], selection: Set<UUID> = [], edit: TimelineHit = .empty,
    playhead: Time = .zero, skimmer: Time? = nil, range: ClosedRange<Time>? = nil,
    painter: TimelinePainter = TimelinePainter(), staticContent: Bool = false
  ) -> CGImage? {
    return autoreleasepool {
      if Task.isCancelled { return nil }
      let width = max(1, Int(ceil(visible.width * scale)))
      let height = max(1, Int(ceil(visible.height * scale)))
      guard width <= 32768, height <= 32768,
        let context = CGContext(
          data: nil, width: width, height: height, bitsPerComponent: 8,
          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return nil }
      context.translateBy(x: 0, y: CGFloat(height))
      context.scaleBy(x: scale, y: -scale)
      context.translateBy(x: -visible.minX, y: -visible.minY)
      painter.draw(
        layout, in: context, visible: visible, previews: previews,
        selection: selection, edit: edit, playhead: playhead, skimmer: skimmer, range: range,
        overlays: !staticContent)
      return context.makeImage()
    }
  }
}

extension TimelineRaster {
  /// Full timeline viewport proof: fixed ruler followed by independently scrolled
  /// clip document. Native TimelineRulerView and TimelineView use these painters.
  public static func reviewImage(
    _ layout: TimelineLayout, visible: CGRect, scale: CGFloat = 1,
    previews: [UUID: MediaPreview] = [:], selection: Set<UUID> = [], edit: TimelineHit = .empty,
    playhead: Time = .zero, skimmer: Time? = nil, range: ClosedRange<Time>? = nil
  ) -> CGImage? {
    let width = Int(ceil(visible.width * scale))
    let height = Int(ceil((visible.height + TimelineLayout.ruler) * scale))
    guard width > 0, height > 0,
      let c = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    c.translateBy(x: 0, y: CGFloat(height))
    c.scaleBy(x: scale, y: -scale)
    let painter = TimelinePainter()
    c.saveGState()
    c.translateBy(x: 0, y: TimelineLayout.ruler)
    c.translateBy(x: -visible.minX, y: -visible.minY)
    var state = TimelineRenderState()
    let decision = state.update(.layout, visible: visible, content: layout.contentSize)
    let raster = image(
      layout, visible: decision.rect, scale: scale, previews: previews, selection: selection,
      edit: edit, painter: painter, staticContent: true)
    painter.drawViewport(
      layout, in: c, visible: visible, raster: raster, rasterRect: decision.rect,
      playhead: playhead, skimmer: skimmer, range: range)
    c.restoreGState()
    painter.drawRuler(
      layout, in: c, rect: CGRect(x: 0, y: 0, width: visible.width, height: TimelineLayout.ruler),
      horizontalScroll: visible.minX)
    painter.drawRulerOverlays(
      layout, in: c, rect: CGRect(x: 0, y: 0, width: visible.width, height: TimelineLayout.ruler),
      horizontalScroll: visible.minX, playhead: playhead, skimmer: skimmer, range: range)
    return c.makeImage()
  }
}

extension TimelineRaster {
  public static func viewportImage(
    _ layout: TimelineLayout, visible: CGRect, raster: CGImage?, rasterRect: CGRect,
    playhead: Time = .zero, skimmer: Time? = nil, range: ClosedRange<Time>? = nil,
    painter: TimelinePainter = TimelinePainter()
  ) -> CGImage? {
    let w = Int(ceil(visible.width))
    let h = Int(ceil(visible.height))
    guard w > 0, h > 0,
      let c = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    c.translateBy(x: 0, y: CGFloat(h))
    c.scaleBy(x: 1, y: -1)
    c.translateBy(x: -visible.minX, y: -visible.minY)
    painter.drawViewport(
      layout, in: c, visible: visible, raster: raster, rasterRect: rasterRect, playhead: playhead,
      skimmer: skimmer, range: range)
    return c.makeImage()
  }
}
