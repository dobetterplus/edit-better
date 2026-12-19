import CoreImage
import CoreText
import Foundation

/// Moving caption looks (Chris, 12/12/2026: "the word that's being highlighted or said can jump a little bit bigger").
/// Each word of a caption line is drawn ONCE (a plain copy and a spoken copy). Every frame only places, scales, slides
/// or crops those pieces from the composition clock, so a word change costs no redraw and the motion is the same in
/// the viewer and in an export. A style with `look == nil` never comes here: the still look keeps its exact picture.
enum CaptionMotion {
  /// One drawn copy of a word. `origin` is where the word's baseline start sits inside the image; `scale` is the size
  /// it was drawn at (and so the size it rests at on screen), relative to the line's type size.
  struct Variant { var image: CIImage, origin: CGPoint, scale: CGFloat }
  struct Word { var x: CGFloat, width: CGFloat, base: Variant, lit: Variant, bar: Variant? }
  final class Line: @unchecked Sendable {
    let words: [Word], size: CGFloat, baseline: CGFloat, ascent: CGFloat, descent: CGFloat, bytes: Int
    init(words: [Word], size: CGFloat, baseline: CGFloat, ascent: CGFloat, descent: CGFloat, bytes: Int) {
      self.words = words; self.size = size; self.baseline = baseline; self.ascent = ascent; self.descent = descent; self.bytes = bytes
    }
  }
  private final class Storage: @unchecked Sendable {
    let lock = NSLock()
    var lines: [(String, Line)] = [], lineBytes = 0
    var boxes: [(String, CIImage, Int)] = [], boxBytes = 0
  }
  private static let storage = Storage()
  static let lineLimit = 96 * 1024 * 1024, boxLimit = 24 * 1024 * 1024
  static var cachedBytes: Int { storage.lock.withLock { storage.lineBytes + storage.boxBytes } }

  // MARK: timing curves
  private static func seconds(_ t: Time) -> Double { Double(t.value) / Double(t.timescale) }
  private static func clamp(_ x: Double) -> Double { min(1, max(0, x)) }
  private static func easeOut(_ x: Double) -> Double { let p = 1 - clamp(x); return 1 - p * p * p }
  /// Arrives a little past the target and settles; `over` sets how far past.
  private static func back(_ x: Double, _ over: Double) -> Double {
    let p = clamp(x) - 1
    return 1 + (over + 1) * p * p * p + over * p * p
  }

  static func overlay(page: CaptionPage, lit: Int, time: Time, style: CaptionStyle, look: CaptionLook, styleKey: String, canvas: CGSize) -> CIImage? {
    let texts = page.words.map(\.word.text)
    guard !texts.isEmpty, texts.indices.contains(lit),
      let line = try? line("\(texts):\(styleKey):\(canvas.width)x\(canvas.height)", texts, style: style, look: look, canvas: canvas) else { return nil }
    let now = seconds(time), starts = page.words.map { seconds($0.start) }, ends = page.words.map { seconds($0.end) }
    let u = max(0, now - starts[lit])            // seconds since the spoken word began
    let size = line.size, mid = 0.30 * size      // words grow from the middle of their letters
    var out = CIImage.empty()
    func add(_ image: CIImage) { out = image.composited(over: out) }
    // How big each word is right now. A word that grows nudges its neighbors aside, so letters never run into each other.
    var scales = [CGFloat](repeating: 1, count: line.words.count)
    switch look {
    case .pop, .glass:
      let rest = line.words[lit].lit.scale
      scales[lit] = 1 + (rest - 1) * back(u / 0.17, look == .pop ? 2.4 : 1.7)
      if lit > 0, u < 0.12 { scales[lit - 1] = 1 + (rest - 1) * (1 - easeOut(u / 0.12)) }
    case .hop:
      let x = u / 0.30
      scales[lit] = 1 + 0.10 * (x >= 1 ? 0 : x < 0.38 ? easeOut(x / 0.38) : 1 - pow((x - 0.38) / 0.62, 2))
    default: break
    }
    let extra = zip(line.words, scales).map { $0.width * ($1 - 1) }
    var shift = [CGFloat](repeating: 0, count: extra.count)
    for j in extra.indices { for i in extra.indices where i != j { shift[j] += (i < j ? extra[i] : -extra[i]) / 2 } }
    func place(_ v: Variant, _ i: Int, scale: CGFloat? = nil, anchorY: CGFloat, dy: CGFloat = 0) -> CIImage {
      let w = line.words[i], ax = w.width / 2, scale = scale ?? scales[i]
      var t = CGAffineTransform(translationX: -v.origin.x, y: -v.origin.y)
        .concatenating(CGAffineTransform(scaleX: 1 / v.scale, y: 1 / v.scale))
        .concatenating(CGAffineTransform(translationX: -ax, y: -anchorY))
        .concatenating(CGAffineTransform(scaleX: scale, y: scale))
        .concatenating(CGAffineTransform(translationX: ax + w.x + shift[i], y: anchorY + line.baseline + dy))
      // At rest a piece sits on whole pixels at the size it was drawn, so it stays as sharp as the still look.
      if abs(t.a - 1) < 1e-6 { t.a = 1; t.d = 1; t.tx = t.tx.rounded(); t.ty = t.ty.rounded() }
      return v.image.transformed(by: t)
    }
    func block(_ i: Int) -> CGRect {
      let w = line.words[i], s = w.lit.scale, padX = size * style.blockPadX, padY = size * style.blockPadY
      let r = CGRect(x: w.x - padX, y: line.baseline - line.descent - padY, width: w.width + 2 * padX, height: line.ascent + line.descent + 2 * padY)
      let cx = w.x + w.width / 2, cy = line.baseline + mid
      return CGRect(x: cx + (r.minX - cx) * s + shift[i], y: cy + (r.minY - cy) * s, width: r.width * s, height: r.height * s)
    }
    /// The spoken colors only where a solid box or marker stroke has reached; the plain word shows everywhere else.
    func inside(_ image: CIImage, _ cover: CGRect) -> CIImage {
      let e = image.extent, x0 = max(e.minX, cover.minX), x1 = min(e.maxX, cover.maxX)
      return x1 > x0 ? image.cropped(to: CGRect(x: x0, y: e.minY, width: x1 - x0, height: e.height)) : CIImage.empty()
    }
    switch look {
    case .pop:
      for i in line.words.indices where i != lit { add(place(line.words[i].base, i, anchorY: mid)) }
      add(place(line.words[lit].lit, lit, anchorY: mid))
    case .glass, .goldBox:
      var rect = block(lit)
      let gliding = lit > 0 && u < 0.15
      if gliding {
        let from = block(lit - 1), k = back(u / 0.15, 1.3)
        rect = CGRect(x: from.minX + (rect.minX - from.minX) * k, y: from.minY + (rect.minY - from.minY) * k,
          width: max(2, from.width + (rect.width - from.width) * k), height: max(2, from.height + (rect.height - from.height) * k))
      }
      let box = try? box(rect, size: size, style: style, styleKey: styleKey)
      if look == .glass {
        if let box { add(box) }
        for i in line.words.indices where i != lit { add(place(line.words[i].base, i, anchorY: mid)) }
        add(place(line.words[lit].lit, lit, anchorY: mid))
      } else {
        for i in line.words.indices where gliding || i != lit { add(place(line.words[i].base, i, anchorY: mid)) }
        if let box { add(box) }
        if gliding {
          for i in [lit - 1, lit] { add(inside(place(line.words[i].lit, i, anchorY: mid), rect)) }
        } else { add(place(line.words[lit].lit, lit, anchorY: mid)) }
      }
    case .build:
      for i in 0...lit {
        let w = line.words[i], x = (now - starts[i]) / 0.20
        add(place(i == lit ? w.lit : w.base, i, scale: x >= 1 ? 1 : 0.35 + 0.65 * back(x, 1.8), anchorY: mid))
      }
    case .oneWord:
      let spoken = line.words[lit], v = lit == line.words.count - 1 ? spoken.lit : spoken.base, x = u / 0.15
      add(place(v, lit, scale: v.scale * (x >= 1 ? 1 : 0.35 + 0.65 * back(x, 1.8)), anchorY: 0))
    case .fill:
      for (i, w) in line.words.enumerated() {
        add(place(w.base, i, anchorY: mid))
        guard i <= lit else { continue }
        var length = min(0.6, max(0.12, ends[i] - starts[i]))
        if i + 1 < starts.count { length = min(length, max(0.06, starts[i + 1] - starts[i])) }
        let f = i < lit ? 1 : clamp(u / length)
        guard f > 0 else { continue }
        var gold = place(w.lit, i, anchorY: mid)
        if f < 1 { let e = gold.extent; gold = gold.cropped(to: CGRect(x: e.minX, y: e.minY, width: e.width * f, height: e.height)) }
        add(gold)
      }
    case .hop:
      for i in line.words.indices where i != lit { add(place(line.words[i].base, i, anchorY: mid)) }
      add(place(line.words[lit].lit, lit, anchorY: mid, dy: 3 * size * (scales[lit] - 1)))
    case .marker:
      let spoken = line.words[lit], swiping = u < 0.15
      for i in line.words.indices where swiping || i != lit { add(place(line.words[i].base, i, anchorY: mid)) }
      var cover = CGRect.null
      if let bar = spoken.bar {
        // The stroke swipes in from its left end.
        let k = swiping ? max(0.02, easeOut(u / 0.15)) : 1, left = bar.origin.x - 0.10 * size
        let t = CGAffineTransform(translationX: -left, y: -bar.origin.y)
          .concatenating(CGAffineTransform(scaleX: k, y: 1))
          .concatenating(CGAffineTransform(translationX: (spoken.x - 0.10 * size).rounded(), y: line.baseline.rounded()))
        let stroke = bar.image.transformed(by: t)
        cover = stroke.extent; add(stroke)
      }
      let word = place(spoken.lit, lit, anchorY: mid)
      add(swiping ? inside(word, cover) : word)
    }
    return out
  }

  // MARK: pieces (drawn once per line)
  private static func line(_ key: String, _ texts: [String], style: CaptionStyle, look: CaptionLook, canvas: CGSize) throws -> Line {
    if let hit = storage.lock.withLock({ () -> Line? in
      guard let i = storage.lines.firstIndex(where: { $0.0 == key }) else { return nil }
      let entry = storage.lines.remove(at: i); storage.lines.append(entry); return entry.1
    }) { return hit }
    let made = try autoreleasepool { try build(texts, style: style, look: look, canvas: canvas) }
    return storage.lock.withLock {
      if let entry = storage.lines.first(where: { $0.0 == key }) { return entry.1 }
      storage.lines.append((key, made)); storage.lineBytes += made.bytes
      while storage.lineBytes > lineLimit, storage.lines.count > 1 { storage.lineBytes -= storage.lines.removeFirst().1.bytes }
      return made
    }
  }
  private static func bitmap(_ bounds: CGRect, space: CGColorSpace, draw: (CGContext) -> Void) throws -> (CIImage, Int) {
    let w = max(1, Int(bounds.width)), h = max(1, Int(bounds.height))
    guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { throw EditError.invalid("caption_context") }
    context.translateBy(x: -bounds.minX, y: -bounds.minY)
    draw(context)
    guard let image = context.makeImage() else { throw EditError.invalid("caption_raster") }
    return (CIImage(cgImage: image, options: [.colorSpace: space]), w * h * 4)
  }
  private static func variant(_ text: String, style: CaptionStyle, size: CGFloat, scale: CGFloat, fill: [Double], outline: [Double], space: CGColorSpace) throws -> (Variant, Int) {
    let font = try CaptionLayout.font(style, size: size * scale)
    let drawn = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
      .init(kCTFontAttributeName as String): font, .init(kCTForegroundColorAttributeName as String): CaptionRenderer.color(fill, space: space)]))
    var ascent: CGFloat = 0, descent: CGFloat = 0
    let width = CGFloat(CTLineGetTypographicBounds(drawn, &ascent, &descent, nil)), stroke = size * scale * style.outlineWidth
    let bounds = CTLineGetBoundsWithOptions(drawn, [.useGlyphPathBounds]).union(CGRect(x: 0, y: -descent, width: width, height: ascent + descent))
      .insetBy(dx: -(stroke + 2), dy: -(stroke + 2)).integral
    let (image, bytes) = try bitmap(bounds, space: space) { context in
      context.textMatrix = CGTextOrientation(context.ctm).glyphMatrix
      if stroke > 0, outline.count == 4, outline[3] > 0 {
        context.setLineJoin(.round); context.setLineWidth(2 * stroke); context.setStrokeColor(CaptionRenderer.color(outline, space: space))
        context.setTextDrawingMode(.stroke); context.textPosition = .zero; CTLineDraw(drawn, context)
      }
      context.setTextDrawingMode(.fill); context.textPosition = .zero; CTLineDraw(drawn, context)
    }
    return (Variant(image: image, origin: CGPoint(x: -bounds.minX, y: -bounds.minY), scale: scale), bytes)
  }
  private static func build(_ texts: [String], style: CaptionStyle, look: CaptionLook, canvas: CGSize) throws -> Line {
    let space = try CompositorDisplayImage.native709()
    let joined = texts.joined(separator: " ")
    var size = min(canvas.width, canvas.height) * style.sizeOfShortSide
    func measure(_ size: CGFloat) throws -> (CTLine, CGFloat, CGFloat, CGFloat) {
      let full = CTLineCreateWithAttributedString(NSAttributedString(string: joined, attributes: [.init(kCTFontAttributeName as String): try CaptionLayout.font(style, size: size)]))
      var ascent: CGFloat = 0, descent: CGFloat = 0
      let width = CGFloat(CTLineGetTypographicBounds(full, &ascent, &descent, nil))
      return (full, width, ascent, descent)
    }
    var (full, width, ascent, descent) = try measure(size)
    let allowed = canvas.width * 0.90, pads = { (size: CGFloat) in 2 * size * (style.blockPadX + style.outlineWidth) + 4 }
    // Same rule as the still look: a line too wide for the picture is fitted, never clipped.
    if look != .oneWord, width + pads(size) > allowed {
      size *= max(0.01, (allowed - 4) / (width + pads(size) - 4)); (full, width, ascent, descent) = try measure(size)
    }
    let pop = CGFloat(min(2, max(1, style.popScale ?? 1.18)))
    let litScale: CGFloat = look == .pop ? pop : look == .glass ? 1 + (pop - 1) / 2 : 1
    let litOutline = style.highlightOutlineColor ?? style.outlineColor
    var words: [Word] = [], bytes = 0, offset = 0, tallest: CGFloat = 1
    for text in texts {
      let length = (text as NSString).length
      let left = CGFloat(CTLineGetOffsetForStringIndex(full, offset, nil)), right = CGFloat(CTLineGetOffsetForStringIndex(full, offset + length, nil))
      offset += length + 1
      let wordWidth = abs(right - left)
      var x = (canvas.width - width) / 2 + min(left, right), baseScale: CGFloat = 1, spokenScale = litScale
      if look == .oneWord {
        // One big word in the middle of the picture, fitted to the width on its own.
        baseScale = max(0.05, min(1.7, (allowed - 4) / max(1, wordWidth + pads(size) - 4))); spokenScale = baseScale
        x = (canvas.width - wordWidth) / 2; tallest = max(tallest, baseScale)
      }
      let (base, b1) = try variant(text, style: style, size: size, scale: baseScale, fill: style.textColor, outline: style.outlineColor, space: space)
      let (lit, b2) = try variant(text, style: style, size: size, scale: spokenScale, fill: style.highlightTextColor, outline: litOutline, space: space)
      var bar: Variant?
      if look == .marker {
        // A highlighter stroke: a slanted bar from under the tails of the letters to the top of the capitals.
        let lean = 0.06 * size, r = CGRect(x: -0.10 * size, y: -0.20 * size, width: wordWidth + 0.20 * size, height: 0.97 * size)
        let bounds = r.insetBy(dx: -(lean + 2), dy: -2).integral
        let (image, b3) = try bitmap(bounds, space: space) { context in
          context.setFillColor(CaptionRenderer.color(style.highlightColor, space: space))
          context.move(to: CGPoint(x: r.minX - lean, y: r.minY)); context.addLine(to: CGPoint(x: r.maxX - lean, y: r.minY))
          context.addLine(to: CGPoint(x: r.maxX + lean, y: r.maxY)); context.addLine(to: CGPoint(x: r.minX + lean, y: r.maxY))
          context.closePath(); context.fillPath()
        }
        bar = Variant(image: image, origin: CGPoint(x: -bounds.minX, y: -bounds.minY), scale: 1); bytes += b3
      }
      words.append(Word(x: x, width: wordWidth, base: base, lit: lit, bar: bar)); bytes += b1 + b2
    }
    // Style coordinates are measured down from the picture's top; Core Image is y-up. Keep the tallest piece inside.
    let grow = max(tallest, litScale), padY = size * style.blockPadY, stroke = size * style.outlineWidth * grow, edge = canvas.height * 0.05
    let baseline = min(canvas.height - edge - ascent * grow - padY - stroke - 2,
      max(edge + descent * grow + padY + stroke + 2, canvas.height * (1 - (style.baselineY ?? 0.8))))
    return Line(words: words, size: size, baseline: baseline, ascent: ascent, descent: descent, bytes: bytes)
  }

  // MARK: the sliding box
  private static func box(_ rect: CGRect, size: CGFloat, style: CaptionStyle, styleKey: String) throws -> CIImage {
    let w = max(2, Int(rect.width.rounded())), h = max(2, Int(rect.height.rounded()))
    let margin = ceil(size * (style.blockRimWidth ?? 0) / 2) + 2
    let key = "\(w)x\(h):\(size):\(styleKey)"
    let origin = CGAffineTransform(translationX: rect.minX.rounded() - margin, y: rect.minY.rounded() - margin)
    if let hit = storage.lock.withLock({ () -> CIImage? in
      guard let i = storage.boxes.firstIndex(where: { $0.0 == key }) else { return nil }
      let entry = storage.boxes.remove(at: i); storage.boxes.append(entry); return entry.1
    }) { return hit.transformed(by: origin) }
    let space = try CompositorDisplayImage.native709()
    let (image, bytes) = try autoreleasepool {
      try bitmap(CGRect(x: 0, y: 0, width: CGFloat(w) + 2 * margin, height: CGFloat(h) + 2 * margin), space: space) { context in
        CaptionRenderer.drawBlock(context, CGRect(x: margin, y: margin, width: CGFloat(w), height: CGFloat(h)), size: size, style: style, space: space)
      }
    }
    storage.lock.withLock {
      guard !storage.boxes.contains(where: { $0.0 == key }) else { return }
      storage.boxes.append((key, image, bytes)); storage.boxBytes += bytes
      while storage.boxBytes > boxLimit, storage.boxes.count > 1 { storage.boxBytes -= storage.boxes.removeFirst().2 }
    }
    return image.transformed(by: origin)
  }
}
