import Foundation
import CoreGraphics
import CoreImage
import CoreText
import CryptoKit

public enum BundledFonts {
  /// A packaged app must use its own resources: never hide a missing copy step
  /// by searching Chris's installed Sora or the source checkout.
  public static var directory: URL {
    if Bundle.main.bundleURL.pathExtension == "app" {
      return Bundle.main.resourceURL!.appendingPathComponent("Fonts", isDirectory: true)
    }
    return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("Resources/Fonts", isDirectory: true)
  }
  public static func register() -> [URL] {
    let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    return files.filter { $0.pathExtension.lowercased() == "ttf" }.sorted { $0.path < $1.path }.map {
      CTFontManagerRegisterFontsForURL($0 as CFURL, .process, nil)
      return $0
    }
  }
  private static let diagnosticLock = NSLock()
  nonisolated(unsafe) private static var reportedMissingFaces: Set<String> = []
  public static func font(_ line: TitleLine, size: CGFloat) throws -> (font: CTFont, diagnostic: String?) {
    let faces = ["Sora-Regular", "Sora-Medium", "Sora-SemiBold", "Sora-Bold", "Sora-ExtraBold"]
    if faces.contains(line.fontPostScript) { return bundled(line.fontPostScript,size:size) }
    let installed = CTFontCreateWithName(line.fontPostScript as CFString,size,nil)
    if CTFontCopyPostScriptName(installed) as String == line.fontPostScript { return (installed,nil) }
    let fallback = bundled("Sora-Regular",size:size)
    let message = "Font '\(line.fontPostScript)' is not installed on this Mac; showing Sora"
    return (fallback.font, fallback.diagnostic.map { message+"; "+$0 } ?? message)
  }
  private static func bundled(_ name: String, size: CGFloat) -> (font: CTFont, diagnostic: String?) {
    let url = directory.appendingPathComponent(name+".ttf")
    if let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
       let descriptor = descriptors.first {
      return (CTFontCreateWithFontDescriptor(descriptor,size,nil),nil)
    }
    let message = "Bundled font missing: \(url.lastPathComponent); showing system font"
    let first = diagnosticLock.withLock { reportedMissingFaces.insert(name).inserted }
    if first { FileHandle.standardError.write(Data((message+"\n").utf8)) }
    return (CTFontCreateUIFontForLanguage(.system,size,nil) ?? CTFontCreateWithName("Helvetica" as CFString,size,nil),message)
  }
  // Fonts are immutable bundle resources; avoid five stat calls per frame/title.
  public static let revision: String = {
    ["Sora-Regular", "Sora-Medium", "Sora-SemiBold", "Sora-Bold", "Sora-ExtraBold"].map { name in
      let url = directory.appendingPathComponent(name+".ttf")
      let attrs = try? FileManager.default.attributesOfItem(atPath:url.path)
      return "\(url.path):\(attrs?[.size] ?? 0):\(attrs?[.modificationDate] ?? "missing")"
    }.joined(separator:"|")
  }()

}
public struct TitleGeometry: Equatable, Sendable {
  public var lines: [CGRect]
  public var plate: CGRect?, bar: CGRect?
  public var bounds: CGRect
  public static let empty = TitleGeometry(lines: [], plate: nil, bar: nil, bounds: .zero)
}
public enum TitleRenderer {
  private struct Line {
    var line: CTLine, ascent: CGFloat, descent: CGFloat, width: CGFloat
  }
  private struct Raster {
    var geometry: TitleGeometry, text: CIImage, bar: CIImage?, bytes: Int
  }
  private final class Cache: @unchecked Sendable {
    let lock = NSLock()
    var entries: [String: (Raster, UInt64)] = [:], clock: UInt64 = 0, bytes = 0
    func get(_ key: String) -> Raster? { lock.withLock {
      guard let entry = entries[key] else { return nil }
      clock &+= 1; entries[key] = (entry.0, clock); return entry.0
    } }
    func put(_ raster: Raster, key: String) { lock.withLock {
      guard raster.bytes <= TitleRenderer.cacheLimit else { return }
      if let old = entries.removeValue(forKey: key) { bytes -= old.0.bytes }
      while bytes + raster.bytes > TitleRenderer.cacheLimit, let oldest = entries.min(by: { $0.value.1 < $1.value.1 }) {
        bytes -= oldest.value.0.bytes; entries.removeValue(forKey: oldest.key)
      }
      clock &+= 1; entries[key] = (raster, clock); bytes += raster.bytes
    } }
  }
  public static let cacheLimit = 64 * 1024 * 1024
  private static let cache = Cache()
  public static var cachedBytes: Int { cache.lock.withLock { cache.bytes } }
  public static func diagnostics(_ content: TitleContent, canvas: CGSize) -> [String] {
    content.lines.compactMap { try? BundledFonts.font($0, size: $0.size * canvas.height).diagnostic }
  }
  private static func lines(_ content: TitleContent, canvas: CGSize, colorSpace: CGColorSpace) throws -> [Line] {
    try content.lines.map { line in
      let size = line.size * canvas.height
      let font = try BundledFonts.font(line, size: size).font
      let color = CGColor(colorSpace: colorSpace, components: line.color.map { CGFloat($0) })!
      let attributes: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        NSAttributedString.Key(kCTKernAttributeName as String): line.tracking * size / 100]
      let text = CTLineCreateWithAttributedString(NSAttributedString(string: line.text, attributes: attributes))
      var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
      let width = CTLineGetTypographicBounds(text, &ascent, &descent, &leading)
      return Line(line: text, ascent: ascent, descent: descent, width: CGFloat(width))
    }
  }
  private static func geometry(_ content: TitleContent, canvas: CGSize, lines: [Line]) -> TitleGeometry {
    guard !lines.isEmpty else { return .empty }
    let gap = canvas.height * (content.template == .card ? 0.02 : 0.008)
    let height = lines.reduce(CGFloat(0)) { $0 + $1.ascent + $1.descent } + CGFloat(max(0, lines.count-1))*gap
    let width = lines.map(\.width).max() ?? 0
    let x = canvas.width * (0.5 + content.position[0]), y = canvas.height * (0.5 + content.position[1])
    let padding = content.template == .lowerThird ? 0.018 * canvas.height : 0
    let barWidth = content.template == .lowerThird ? 0.0055 * canvas.height : 0
    let left = content.template == .lowerThird ? x + barWidth + padding
      : content.alignment == "left" ? x : content.alignment == "right" ? x-width : x-width/2
    let bottom = content.template == .lowerThird ? y+padding : y-height/2
    var top = bottom+height, rects: [CGRect] = []
    for line in lines {
      let lineHeight = line.ascent + line.descent
      let lineX = content.alignment == "right" ? left+width-line.width
        : content.alignment == "center" ? left+(width-line.width)/2 : left
      rects.append(CGRect(x: lineX, y: top-lineHeight, width: max(1,line.width), height: lineHeight))
      top -= lineHeight+gap
    }
    var result = TitleGeometry(lines: rects, plate: nil, bar: nil,
      bounds: CGRect(x: left, y: bottom, width: max(1,width), height: height))
    if content.template == .lowerThird {
      result.bar = CGRect(x: x, y: y, width: barWidth, height: height+2*padding)
      if content.plate { result.plate = CGRect(x: x+barWidth, y: y, width: width+2*padding, height: height+2*padding) }
      result.bounds = result.bounds.union(result.bar!)
      if let plate = result.plate { result.bounds = result.bounds.union(plate) }
    }
    if content.template == .card && content.background != nil { result.bounds = CGRect(origin: .zero, size: canvas) }
    return result
  }
  /// K6: canvas pixels, y-up; this is the exact geometry used to draw the raster.
  public static func layout(_ content: TitleContent, canvas: CGSize) -> TitleGeometry {
    guard let color = try? CompositorDisplayImage.native709(), let text = try? lines(content, canvas: canvas, colorSpace: color) else { return .empty }
    return geometry(content, canvas: canvas, lines: text)
  }
  private static func bitmap(bounds: CGRect, colorSpace: CGColorSpace, draw: (CGContext) -> Void) throws -> CIImage {
    let rect = bounds.integral, w = max(1, Int(rect.width)), h = max(1, Int(rect.height))
    guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4,
      space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {
      throw EditError.invalid("Title bitmap allocation failed")
    }
    context.translateBy(x: -rect.minX, y: -rect.minY)
    context.textMatrix = CGTextOrientation(context.ctm).glyphMatrix
    draw(context)
    guard let image = context.makeImage() else { throw EditError.invalid("Title raster unavailable") }
    return CIImage(cgImage: image, options: [.colorSpace: colorSpace])
      .transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
  }
  private static func raster(_ content: TitleContent, canvas: CGSize, colorSpace: CGColorSpace) throws -> Raster {
    let digest = SHA256.hash(data: try JSONEncoder().encode(content)).map { String(format: "%02x", $0) }.joined()
    let key = "\(digest):\(canvas.width)x\(canvas.height):\(BundledFonts.revision)"
    if let cached = cache.get(key) { return cached }
    let text = try lines(content, canvas: canvas, colorSpace: colorSpace), geometry = geometry(content, canvas: canvas, lines: text)
    // Include glyph overhangs/antialiasing, but never allocate a full 6K canvas for
    // a short title. Card backgrounds are intentionally full canvas.
    // Card backgrounds are procedural constant fields, not 75 MB bitmap entries.
    // Cache only their glyph bounds, just like a Basic Title.
    let glyphBounds = geometry.lines.reduce(CGRect.null) { $0.union($1) }
    let textBounds = (content.template == .card ? glyphBounds : geometry.bounds).insetBy(dx: -2, dy: -2)
    let image = try bitmap(bounds: textBounds, colorSpace: colorSpace) { context in
      if let plate = geometry.plate {
        context.saveGState(); context.clip(to: plate)
        let colors = [CGColor(colorSpace: colorSpace, components: TitleTemplates.navy.map { CGFloat($0) })!,
                      CGColor(colorSpace: colorSpace, components: TitleTemplates.blue.map { CGFloat($0) })!] as CFArray
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0,1]) {
          context.drawLinearGradient(gradient, start: CGPoint(x: plate.minX, y: plate.midY),
            end: CGPoint(x: plate.maxX, y: plate.midY), options: [.drawsBeforeStartLocation,.drawsAfterEndLocation])
        }
        context.restoreGState()
      }
      for (index, line) in text.enumerated() {
        context.textPosition = CGPoint(x: geometry.lines[index].minX, y: geometry.lines[index].minY+line.descent)
        CTLineDraw(line.line, context)
      }
    }
    let bar = try geometry.bar.map { rect in try bitmap(bounds: rect, colorSpace: colorSpace) { context in
      context.setFillColor(CGColor(colorSpace: colorSpace, components: (content.barColor ?? TitleTemplates.gold).map { CGFloat($0) })!)
      context.fill(rect)
    } }
    let bytes = Int(image.extent.width * image.extent.height)*4 + (bar.map { Int($0.extent.width*$0.extent.height)*4 } ?? 0)
    let result = Raster(geometry: geometry, text: image, bar: bar, bytes: bytes)
    cache.put(result, key: key); return result
  }
  /// Geometry builds use crops of the cached raster. Build alpha is deliberately
  /// applied by the frame engine at WO-05's Opacity stage, after the PiP frame.
  public static func image(_ content: TitleContent, canvas: CGSize, elapsed: Double, remaining: Double,
                           colorSpace: CGColorSpace) throws -> CIImage {
    let raster = try raster(content, canvas: canvas, colorSpace: colorSpace)
    let factors = TitleBuildMath.factors(content, elapsed: elapsed, remaining: remaining)
    var text = raster.text
    if factors.reveal < 1, let bar = raster.geometry.bar {
      let end = raster.geometry.bounds.maxX
      text = factors.reveal <= 0 ? CIImage.empty() : text.cropped(to: CGRect(x: bar.maxX, y: raster.geometry.bounds.minY-2,
        width: max(0,end-bar.maxX)*factors.reveal, height: raster.geometry.bounds.height+4))
    }
    if var bar = raster.bar, let rect = raster.geometry.bar {
      if factors.bar < 1 {
        bar = factors.bar <= 0 ? CIImage.empty() : bar.cropped(to: CGRect(x: rect.minX, y: rect.midY-rect.height*factors.bar/2,
          width: rect.width, height: rect.height*factors.bar))
      }
      text = bar.composited(over: text)
    }
    if content.template == .card, let background = content.background {
      let color = CGColor(colorSpace: colorSpace, components: background.map { CGFloat($0) })!
      text = text.composited(over: CIImage(color: CIColor(cgColor: color)).cropped(to: CGRect(origin: .zero, size: canvas)))
    }
    return text
  }
}
