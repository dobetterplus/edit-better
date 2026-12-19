import CoreGraphics
import CoreImage
import Foundation

// FX-PUNCH E1 (foreman 11/3): Chris's own "18%" blur punch-in, measured frame by frame from his FCP export
// "NFIB 2 Final.mp4" (2160x3840, 29.97 fps). Source of truth: "Camera Moves/Chris's Camera Moves.md" section 3 and
// "Measurements/3 18% blur punch-in - keyframes.csv". The move is ONE move row (`MoveKind.blurPunchIn`): its zoom is
// ordinary scale/position keys (MotionEdits.moveState), and its look (blur, red/blue split, desaturation) is drawn
// by `apply` on the moved layer, in canvas space, from the same row and the same content time. Outside the look's
// window `look` returns nil and the renderer draws exactly what it drew before.
//
// Tables are indexed by HIS frame f = 2...34 (his frame 2 is the last still frame; local frame k = f - 2 at
// 1001/30000 s per frame). Pixel sizes are his, on a 2160-px short side; `apply` scales them to the canvas short side.
public enum BlurPunchIn {
  public static let defaultAmount = 202.0
  /// His aim (the face): the measured landing offset (+0.13 % x, +15.2 % y at 2.02x) puts the fixed point at
  /// x 49.9 %, y 35.1 % from the top. A clip's own focus point wins.
  public static let aim = FocusPoint(u: 0.5, v: 0.35)
  static let frameSeconds = 1001.0 / 30000.0
  static let referenceShortSide = 2160.0
  /// Scale %, his frames 2...30 (the zoom lands at frame 30 and holds).
  static let scale: [Double] = [100.1748, 100.8105, 102.3674, 105.1939, 109.6922, 116.4094, 124.9992, 136.8739, 150.2625,
    160.4772, 167.0457, 172.0343, 176.1131, 178.9237, 181.4464, 183.8143, 185.9044, 187.7983, 189.5733, 191.2773, 192.9702,
    194.4636, 195.9613, 197.5538, 199.0415, 200.1945, 201.4535, 201.7852, 202.0937]
  /// Gaussian sigma px (2160 short side), horizontal / vertical, his frames 2...29 (0 from frame 29 on).
  static let sigmaX: [Double] = [0, 0, 4.5, 9, 15, 21, 24, 24, 24, 27, 24, 22.5, 21, 19.5, 18, 16.5, 15, 13.5, 12, 9, 7.5,
    6, 4.5, 4.5, 3, 3, 3, 0]
  static let sigmaY: [Double] = [0, 0, 3, 6, 7.5, 9, 9, 10.5, 15, 13.5, 10.5, 9, 9, 9, 7.5, 7.5, 6, 6, 6, 4.5, 4.5,
    4.5, 4.5, 3, 3, 3, 1.5, 0]
  /// Red-to-blue separation px (2160 short side), his frames 2...34 (frame 2 is his lens baseline, 0).
  static let split: [Double] = [0, 7.4, 39.4, 43.0, 62.9, 81.9, 94.1, 99.0, 101.2, 94.5, 79.1, 68.9, 59.4, 54.2, 48.9,
    43.4, 39.7, 35.8, 33.9, 32.7, 30.8, 33.3, 32.5, 32.7, 31.9, 33.1, 26.3, 16.3, 12.0, 9.3, 6.9, 4.1, 0]
  /// Desaturation (1 = untouched, 0 = gray), his frames 2...34, SOLVED on his own footage (build-FX-PUNCH/tune.py):
  /// per frame, the value that makes this look's framing-removed mean saturation equal his (his frame over his sharp frame
  /// 2 warped to his zoom). His peak (frames 8-9) is gray apart from the red/blue edges.
  static let saturation: [Double] = [1, 0.961, 0.773, 0.588, 0.336, 0.113, 0, 0, 0.092, 0.218, 0.363, 0.476, 0.56,
    0.599, 0.64, 0.68, 0.706, 0.719, 0.722, 0.726, 0.731, 0.718, 0.723, 0.738, 0.764, 0.789, 0.845, 0.907, 0.943, 0.962,
    0.967, 0.967, 1]
  /// His blur and split sizes were measured on the whole picture, each with the other smeared in (Camera Moves doc:
  /// "+-30 %"). Matched on his frames 3-8 by edge energy (tune.py): Gaussian x 0.45 and y 0.85 of his sigma, the red/blue
  /// split 0.75 of his separation (more color in the edges than his frames show at his full size).
  static let blurXFactor = 0.45, blurYFactor = 0.85, splitFactor = 0.75
  /// Seconds from the move's start to the zoom's landing (his frame 30).
  public static var zoomSeconds: Double { Double(scale.count - 1) * frameSeconds }
  /// Seconds from the move's start to the end of the look (his frame 34): after this the picture is sharp.
  public static var lookSeconds: Double { Double(split.count - 1) * frameSeconds }
  /// Key times, relative to the move start: one per measured frame, exact rationals.
  public static func keyTimes() throws -> [Time] { try scale.indices.map { try Time(Int64($0) * 1001, 30000) } }
  /// Zoom progress q (0 -> 1) at each key.
  public static var progress: [Double] { scale.map { ($0 - scale[0]) / (scale[scale.count - 1] - scale[0]) } }

  /// The look at `seconds` after the move start, in canvas fractions of the short side. nil = no look (identity).
  public struct Look: Equatable, Sendable {
    public var sigmaX: Double, sigmaY: Double, split: Double, saturation: Double
  }
  static func sampled(_ table: [Double], _ k: Double) -> Double {
    guard k > 0 else { return table[0] }
    let i = Int(k.rounded(.down))
    guard i + 1 < table.count else { return table[table.count - 1] }
    let f = k - Double(i)
    return table[i] * (1 - f) + table[i + 1] * f
  }
  public static func look(atSeconds seconds: Double) -> Look? {
    guard seconds.isFinite, seconds > 0 else { return nil }
    var k = seconds / frameSeconds
    if W3Fault.on("EB_FAULT_FXP_TAIL") { k = min(k, 8) }     // fail-first: the look never lets go
    guard k < Double(split.count - 1) else { return nil }
    let look = Look(sigmaX: blurXFactor * sampled(sigmaX, k) / referenceShortSide, sigmaY: blurYFactor * sampled(sigmaY, k) / referenceShortSide,
      split: splitFactor * sampled(split, k) / referenceShortSide, saturation: sampled(saturation, k))
    return look.sigmaX == 0 && look.sigmaY == 0 && look.split == 0 && look.saturation == 1 ? nil : look
  }
  /// The look the renderer draws for one node at content time `tau`: the first enabled blur punch-in row whose
  /// window contains `tau`. Rows come from a live preview when there is one (same rows the transform used).
  public static func look(rows: [MoveRow], context: MoveRows.Context, at tau: Time) -> Look? {
    guard !lookOffForCheck, !W3Fault.on("EB_FAULT_FXP_NOLOOK") else { return nil }
    for row in rows where row.enabled {
      guard case .move(let request) = row.spec, request.kind == .blurPunchIn,
        let start = try? context.first + row.offset, let span = try? tau - start else { continue }
      if let look = look(atSeconds: MotionTime.seconds(span)) { return look }
    }
    return nil
  }

  // MARK: drawing

  /// Check-only switch (never read by the app): render the same zoom with the look off.
  private final class CheckState: @unchecked Sendable { let lock = NSLock(); var off = false }
  private static let checkState = CheckState()
  public static func setLookOffForCheck(_ off: Bool) { checkState.lock.withLock { checkState.off = off } }
  static var lookOffForCheck: Bool { checkState.lock.withLock { checkState.off } }

  /// Desaturate (in a gamma-2.2 encoding, so the display-space colour shrinks by `sat`), then pull red to the right
  /// and blue to the left: each is the average of 8 copies spread over 0...h, so their centres sit h apart; green and
  /// alpha stay in place. Premultiplied, linear working space in and out.
  static let splitKernel = CIKernel(source: """
    vec3 fxpDesat(vec3 c, float sat) {
      vec3 e = sign(c) * pow(abs(c), vec3(1.0 / 2.2));
      float y = dot(e, vec3(0.2126, 0.7152, 0.0722));
      vec3 d = vec3(y) + sat * (e - vec3(y));
      return sign(d) * pow(abs(d), vec3(2.2));
    }
    kernel vec4 fxpSplit(sampler src, float h, float sat, float taps) {
      vec2 p = destCoord();
      vec4 c = sample(src, samplerTransform(src, p));
      float g = fxpDesat(c.rgb, sat).g;
      float r = 0.0;
      float b = 0.0;
      for (int i = 0; i < 8; i++) {
        float t = (2.0 * float(i) + 1.0) / 16.0;
        vec4 cr = sample(src, samplerTransform(src, p - vec2(t * h, 0.0)));
        vec4 cb = sample(src, samplerTransform(src, p + vec2(t * h, 0.0)));
        float w = float(i) < taps ? 1.0 : 0.0;
        r += w * fxpDesat(cr.rgb, sat).r;
        b += w * fxpDesat(cb.rgb, sat).b;
      }
      return vec4(r / taps, g, b / taps, c.a);
    }
    """)
  /// Tap count the kernel averages (8). The fault drops one, so the GPU math gate must fail.
  static var taps: Double { W3Fault.on("EB_FAULT_FXP_KERNEL") ? 7 : 8 }

  /// The split + desaturation stage alone (the GPU math gate renders exactly this), `h` in pixels.
  public static func splitImage(_ input: CIImage, h: Double, saturation: Double) throws -> CIImage {
    guard h != 0 || saturation != 1 else { return input }
    guard let kernel = splitKernel else { throw EditError.invalid("Blur punch-in split kernel unavailable") }
    let extent = input.extent, reach = abs(h) + 1
    guard let out = kernel.apply(extent: extent, roiCallback: { _, rect in rect.insetBy(dx: -reach, dy: -1) },
      arguments: [input.clampedToExtent(), h, saturation, taps]) else { throw EditError.invalid("Blur punch-in split kernel failed") }
    return out
  }
  /// The whole look on one moved layer: split + desaturation, then the horizontal-heavy Gaussian. The layer's own
  /// edges are extended (clamped), never darkened, and the result keeps the layer's extent within the canvas.
  public static func apply(_ look: Look, to image: CIImage, bounds: CGRect) throws -> CIImage {
    let shortSide = Double(min(bounds.width, bounds.height))
    let region = image.extent.intersection(bounds)
    guard !region.isNull, !region.isEmpty else { return image }
    var out = try splitImage(image.cropped(to: region), h: look.split * shortSide, saturation: look.saturation)
    let sx = look.sigmaX * shortSide, sy = look.sigmaY * shortSide
    if sx > 0 || sy > 0 {
      // Anisotropic Gaussian with CI's own blur: squeeze x by sy/sx, blur by sy, stretch back (sigma x = sx).
      let major = max(sx, sy), minor = max(min(sx, sy), major / 4)
      let k = minor / major
      let squeeze = sx >= sy ? CGAffineTransform(scaleX: k, y: 1) : CGAffineTransform(scaleX: 1, y: k)
      out = out.clampedToExtent().transformed(by: squeeze)
        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: minor])
        .transformed(by: squeeze.inverted())
    }
    return out.cropped(to: region)
  }

  // MARK: CPU reference (GPU math gate)

  /// The split + desaturation of `splitImage`, on the CPU: premultiplied linear RGBA rows (width x height),
  /// CI pixel-centre bilinear sampling with clamped edges. Returns the pixel at (x, y), y counted from the BOTTOM.
  public static func reference(_ pixels: [SIMD4<Double>], width: Int, height: Int, x: Int, y: Int, h: Double, saturation: Double) -> SIMD4<Double> {
    func at(_ i: Int, _ j: Int) -> SIMD4<Double> { pixels[min(max(j, 0), height - 1) * width + min(max(i, 0), width - 1)] }
    func sample(_ px: Double, _ py: Double) -> SIMD4<Double> {
      let u = px - 0.5, v = py - 0.5, i = Int(u.rounded(.down)), j = Int(v.rounded(.down))
      let fx = u - Double(i), fy = v - Double(j)
      let top = at(i, j) * (1 - fx) + at(i + 1, j) * fx, bottom = at(i, j + 1) * (1 - fx) + at(i + 1, j + 1) * fx
      return top * (1 - fy) + bottom * fy
    }
    func desat(_ c: SIMD4<Double>) -> SIMD3<Double> {
      func enc(_ v: Double) -> Double { v < 0 ? -pow(-v, 1 / 2.2) : pow(v, 1 / 2.2) }
      func dec(_ v: Double) -> Double { v < 0 ? -pow(-v, 2.2) : pow(v, 2.2) }
      let e = SIMD3(enc(c.x), enc(c.y), enc(c.z)), luma = 0.2126 * e.x + 0.7152 * e.y + 0.0722 * e.z
      let d = SIMD3(repeating: luma) + saturation * (e - SIMD3(repeating: luma))
      return SIMD3(dec(d.x), dec(d.y), dec(d.z))
    }
    let px = Double(x) + 0.5, py = Double(y) + 0.5
    let c = sample(px, py)
    var r = 0.0, b = 0.0
    for i in 0..<8 {
      let t = (2 * Double(i) + 1) / 16
      r += desat(sample(px - t * h, py)).x
      b += desat(sample(px + t * h, py)).z
    }
    return SIMD4(r / 8, desat(c).y, b / 8, c.w)
  }
}
