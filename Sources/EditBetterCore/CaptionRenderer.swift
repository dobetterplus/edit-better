import CoreImage
import CoreText
import CoreVideo
import Foundation

public enum CaptionRenderer {
  public static let cacheLimit = 32 * 1024 * 1024
  public static let poolAllocationThreshold = 3
  private final class Pool {
    let bufferPool: CVPixelBufferPool
    let permits = DispatchSemaphore(value: poolAllocationThreshold)
    init(_ pool: CVPixelBufferPool) { bufferPool = pool }
  }
  private final class Storage: @unchecked Sendable {
    let lock = NSLock()
    var entries: [(String, CIImage, Int)] = []
    var pools: [(String, Pool)] = []
    var outstanding: [String: Int] = [:], peak: [String: Int] = [:]
    let fallbackAllocations = 0 // This renderer has no non-pool allocation path.
    var poolEvent: (@Sendable (String, Bool) -> Void)?
    var bytes = 0
  }
  private static let storage = Storage()
  public static var cachedBytes: Int { storage.lock.withLock { storage.bytes } }
  public static var poolDiagnostics: (peak: [String: Int], fallbackAllocations: Int) {
    storage.lock.withLock { (storage.peak, storage.fallbackAllocations) }
  }
  /// Check-only observer: false before acquisition, true while holding a buffer.
  /// Configure/reset only with no raster requests in flight; observers run unlocked.
  public static func resetDiagnostics(poolEvent: (@Sendable (String, Bool) -> Void)? = nil) {
    storage.lock.withLock {
      storage.entries.removeAll(); storage.bytes = 0; storage.peak.removeAll()
      storage.poolEvent = poolEvent
    }
  }

  public static func overlay(_ table: CaptionFrameTable, time: Time, canvas: CGSize) -> CIImage? {
    guard canvas.width > 0, canvas.height > 0, time >= .zero, !table.pages.isEmpty else { return nil }
    return autoreleasepool {
      // Keep the exact composition clock. On frame starts, these comparisons
      // naturally show a change on ceil(x * rate), as CP-07 requires. Between
      // frames, CP-06's word-time probes retain their exact requested time.
      let frameTime = time
      var lo = 0, hi = table.pages.count
      while lo < hi { let m = (lo + hi) / 2; if table.pages[m].start <= frameTime { lo = m + 1 } else { hi = m } }
      guard lo > 0 else { return nil }
      let page = table.pages[lo - 1]
      guard frameTime < page.end, !page.words.isEmpty else { return nil }
      let lit = page.words.lastIndex { $0.start <= frameTime } ?? 0
      let style = table.style.resolved(width: Int(canvas.width), height: Int(canvas.height))
      let text = page.words.map(\.word.text)
      let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
      guard let encoded = try? encoder.encode(style) else { return nil }
      // A moving look draws each word once per line and only places the pieces per frame (CaptionMotion).
      if let look = style.motion {
        return CaptionMotion.overlay(page: page, lit: lit, time: frameTime, style: style, look: look, styleKey: encoded.base64EncodedString(), canvas: canvas)
      }
      let key = "\(text):\(lit):\(encoded.base64EncodedString()):\(canvas.width)x\(canvas.height)"
      if let hit = storage.lock.withLock({ () -> CIImage? in
        guard let i = storage.entries.firstIndex(where: { $0.0 == key }) else { return nil }
        let entry = storage.entries.remove(at:i); storage.entries.append(entry); return entry.1
      }) { return hit }
      // Rasterization owns its pooled buffer; Core Text and freezing the strip
      // must not hold the shared cache/pool lock across an entire word change.
      guard let (image, bytes) = try? raster(text, lit:lit, style:style, canvas:canvas) else { return nil }
      return storage.lock.withLock {
        if let entry = storage.entries.first(where: { $0.0 == key }) { return entry.1 }
        if bytes <= cacheLimit {
          while storage.bytes + bytes > cacheLimit, !storage.entries.isEmpty { storage.bytes -= storage.entries.removeFirst().2 }
          storage.entries.append((key, image, bytes)); storage.bytes += bytes
        }
        return image
      }
    }
  }

  static func color(_ rgba: [Double], space: CGColorSpace) -> CGColor {
    CGColor(colorSpace: space, components: rgba.map { CGFloat($0) })!
  }
  /// The box behind the spoken word: fill, then the glass clear band, glow and rim when the style has them.
  static func drawBlock(_ context: CGContext, _ block: CGRect, size: CGFloat, style: CaptionStyle, space: CGColorSpace) {
    context.setFillColor(color(style.highlightColor, space: space))
    let blockPath = CGPath(roundedRect: block, cornerWidth: size * style.blockRadius, cornerHeight: size * style.blockRadius, transform: nil)
    context.addPath(blockPath); context.fillPath()
    if let band = style.blockClearRim, let keep = style.blockClearRimEdge {
      context.saveGState(); context.addPath(blockPath); context.clip(); context.setBlendMode(.destinationOut)
      let cut = 1 - pow(keep, 1.0 / 6)           // six nested strokes leave `keep` of the fill at the very edge
      for i in 1...6 {
        context.setStrokeColor(color([0, 0, 0, cut], space: space)); context.setLineWidth(2 * size * band * Double(i) / 6)
        context.addPath(blockPath); context.strokePath()
      }
      context.restoreGState()
    }
    if let glow = style.blockGlow, let gw = style.blockGlowWidth {
      context.saveGState(); context.addPath(blockPath); context.clip()
      for i in 1...6 {
        context.setStrokeColor(color([glow[0], glow[1], glow[2], glow[3] / 6], space: space)); context.setLineWidth(2 * size * gw * Double(i) / 6)
        context.addPath(blockPath); context.strokePath()
      }
      context.restoreGState()
    }
    if let rim = style.blockRim, let rw = style.blockRimWidth {
      context.setStrokeColor(color(rim, space: space)); context.setLineWidth(size * rw); context.addPath(blockPath); context.strokePath()
    }
  }
  private static func raster(_ words: [String], lit: Int, style: CaptionStyle, canvas: CGSize) throws -> (CIImage, Int) {
    let space = try CompositorDisplayImage.native709()
    let string = words.joined(separator: " ")
    var size = min(canvas.width, canvas.height) * style.sizeOfShortSide
    func line(_ size: CGFloat) throws -> CTLine {
      let font = try CaptionLayout.font(style, size: size)
      let text = NSMutableAttributedString(string: string, attributes: [
        .init(kCTFontAttributeName as String): font, .init(kCTForegroundColorAttributeName as String): color(style.textColor, space: space)])
      let offset = words.prefix(lit).reduce(0) { $0 + ($1 as NSString).length + 1 }
      text.addAttribute(.init(kCTForegroundColorAttributeName as String), value: color(style.highlightTextColor, space: space),
        range: NSRange(location: offset, length: (words[lit] as NSString).length))
      return CTLineCreateWithAttributedString(text)
    }
    var text = try line(size), ascent: CGFloat = 0, descent: CGFloat = 0
    var width = CGFloat(CTLineGetTypographicBounds(text, &ascent, &descent, nil))
    let allowed = canvas.width * 0.90
    // An unbreakable word is fitted to the safe width; never clip letters.
    let fullWidth = width + 2 * size * (style.blockPadX + style.outlineWidth) + 4
    let fullHeight = ascent + descent + 2 * size * (style.blockPadY + style.outlineWidth) + 4
    let fit = min(1, min((allowed - 4) / (fullWidth - 4), (canvas.height * 0.90 - 4) / (fullHeight - 4)))
    if fit < 1 {
      size *= max(0.01, fit); text = try line(size)
      width = CGFloat(CTLineGetTypographicBounds(text, &ascent, &descent, nil))
    }
    let padX = size * style.blockPadX, padY = size * style.blockPadY, stroke = size * style.outlineWidth
    let x = (canvas.width - width) / 2
    // Style coordinates are measured down from the picture's top; Core Image
    // coordinates are y-up. Keep glyphs and their block inside all four margins.
    let edge = canvas.height * 0.05
    let baseline = min(canvas.height - edge - ascent - padY - stroke - 2,
      max(edge + descent + padY + stroke + 2, canvas.height * (1 - style.baselineY!)))
    let offset = words.prefix(lit).reduce(0) { $0 + ($1 as NSString).length + 1 }
    let left = CGFloat(CTLineGetOffsetForStringIndex(text, offset, nil))
    let right = CGFloat(CTLineGetOffsetForStringIndex(text, offset + (words[lit] as NSString).length, nil))
    let block = CGRect(x: x + min(left, right) - padX, y: baseline - descent - padY,
      width: abs(right - left) + 2 * padX, height: ascent + descent + 2 * padY)
    let glyph = CTLineGetBoundsWithOptions(text, [.useGlyphPathBounds]).offsetBy(dx: x, dy: baseline)
    let margin = stroke + size * (style.blockRimWidth ?? 0) / 2 + 2
    let bounds = glyph.union(block).insetBy(dx: -margin, dy: -margin).integral
    let w = max(1, Int(bounds.width)), h = max(1, Int(bounds.height))
    // Fixed strip surfaces for this canvas/style, capped at three simultaneous
    // buffers. They are separate from the compositor's outgoing/incoming buffers.
    let poolW = max(w, Int(ceil(canvas.width * 0.90)) + 8)
    let poolH = max(h, Int(ceil(min(canvas.height * 0.90, min(canvas.width, canvas.height) * style.sizeOfShortSide * 3))) + 8)
    let poolKey = "\(canvas.width)x\(canvas.height):\(poolW)x\(poolH)"
    let pool: Pool = try storage.lock.withLock {
      if let old = storage.pools.first(where: { $0.0 == poolKey }) { return old.1 }
      var made: CVPixelBufferPool?
      let rc = CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 1] as CFDictionary,
        [kCVPixelBufferWidthKey: poolW, kCVPixelBufferHeightKey: poolH, kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
         kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary, &made)
      guard rc == kCVReturnSuccess, let made else { throw EditError.invalid("caption_pool") }
      if storage.pools.count == 2 { storage.pools.removeFirst() }
      let entry = Pool(made); storage.pools.append((poolKey, entry)); return entry
    }
    let observer = storage.lock.withLock { storage.poolEvent }
    observer?(poolKey, false)
    pool.permits.wait() // Never wait while holding storage.lock.
    var acquired = false
    defer {
      // The inner pool has drained and released its buffer/context before reuse.
      if acquired { storage.lock.withLock { storage.outstanding[poolKey, default: 0] -= 1 } }
      pool.permits.signal()
    }
    return try autoreleasepool {
    var buffer: CVPixelBuffer?
    let rc = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool.bufferPool, [kCVPixelBufferPoolAllocationThresholdKey: poolAllocationThreshold] as CFDictionary, &buffer)
    guard rc == kCVReturnSuccess, let buffer else { throw EditError.invalid("caption_pool_cap") }
    acquired = true
    storage.lock.withLock {
      storage.outstanding[poolKey, default: 0] += 1
      storage.peak[poolKey] = max(storage.peak[poolKey, default: 0], storage.outstanding[poolKey]!)
    }
    observer?(poolKey, true)
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw EditError.invalid("caption_buffer") }
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    // Only this tight strip is drawn/read. Clearing the unused 90%-canvas
    // capacity cost ~15MB per miss at 6K; no unused pool pixels escape.
    for row in 0..<h { memset(base.advanced(by:row * stride), 0, w * 4) }
    guard let context = CGContext(data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: stride, space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { throw EditError.invalid("caption_context") }
    context.translateBy(x: -bounds.minX, y: -bounds.minY)
    context.textMatrix = CGTextOrientation(context.ctm).glyphMatrix
    drawBlock(context, block, size: size, style: style, space: space)
    context.textPosition = CGPoint(x: x, y: baseline)
    context.setLineJoin(.round); context.setLineWidth(2 * stroke); context.setStrokeColor(color(style.outlineColor, space: space))
    context.setTextDrawingMode(.stroke)
    if let litOutline = style.highlightOutlineColor {
      // The lit word (its block's width: neighbors' outlines start a space away) gets its own outline color.
      let lit = CGRect(x: block.minX, y: bounds.minY, width: block.width, height: bounds.height)
      context.saveGState(); context.addRect(bounds); context.addRect(lit); context.clip(using: .evenOdd)
      CTLineDraw(text, context); context.restoreGState()
      context.saveGState(); context.clip(to: lit); context.setStrokeColor(color(litOutline, space: space))
      context.textPosition = CGPoint(x: x, y: baseline); CTLineDraw(text, context); context.restoreGState()
    } else { CTLineDraw(text, context) }
    context.textPosition = CGPoint(x: x, y: baseline)
    context.setTextDrawingMode(.fill); CTLineDraw(text, context)
    // Freeze only the bounding box. A cache image never borrows a pooled surface
    // that another frame can overwrite; no full-canvas bitmap is retained.
    var data = Data(count: w * h * 4)
    data.withUnsafeMutableBytes { target in
      for row in 0..<h { memcpy(target.baseAddress!.advanced(by: row * w * 4), base.advanced(by: row * stride), w * 4) }
    }
    guard let provider = CGDataProvider(data: data as CFData), let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
      bytesPerRow: w * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw EditError.invalid("caption_raster") }
    return (CIImage(cgImage: cg, options: [.colorSpace: space]).transformed(by: CGAffineTransform(translationX: bounds.minX, y: bounds.minY)), data.count)
    }
  }
}
