import CoreImage
import CoreVideo
import Darwin
import Foundation
import Metal

/// GLASS (Chris 11/5, his pick: Look E "ice": thick, completely clear, ZERO blur, baby-blue, deepest at the rims, strong
/// bend at the edges, rounded capsules). The look is defined by code: glass3d.py look `ice2` (Desktop "Glass Titles/round 2
/// files"). Edit Better draws that math LIVE over whatever is beneath the title, in the one place the title and the picture
/// beneath it exist together: MetalFrameEngine.composed() (playback, the paused viewer and export all go through it).
///
/// Convention (Resources/PanelKit/VENDOR.md "Glass titles"): a HyperFrames title that declares the reserved boolean variable
/// `ebGlassMask` is rendered twice: its normal movie (words, plus, text shadow; glass bodies unfilled) and the companion
/// `<movie name>.glass.mov` (same timeline, ebGlassMask on: ONLY the `data-eb-glass` bodies, filled, on a stage shrunk to
/// half about the frame centre, so a body up to half a frame past any edge stays whole). Per frame the companion's alpha
/// (data, never colour) gives each body's centre and size; the title layer's own fit/transform carries them to the canvas;
/// the glass is drawn beneath, then the title movie is composited on top. Capsules only tonight (radius = half height).
public enum GlassTitles {
  public static let maskKnob = "ebGlassMask"
  public static let companionSuffix = ".glass.mov"
  /// Bumped whenever the drawn glass changes (cached timeline renders also carry the renderer build, RenderKey).
  public static let revision = "glass-ice2-1"

  /// glass3d.py `LOOKS["ice2"]` (round 2, picked 11/5). Pixel constants are at 1080 lines and scale by k.
  public struct Look: Sendable {
    public let bevel: Float, height: Float, refr: Float, mag: Float, tintAmt: Float, lift: Float
    public let filt: SIMD3<Float>
  }
  public static let looks: [String: Look] = [
    "ice2": Look(bevel: 0.62, height: 1.3, refr: 54, mag: 0.80, tintAmt: 0.40, lift: 0.16, filt: SIMD3(0.50, 0.82, 1.0)),
  ]
  public static let look = looks["ice2"]!
  /// glass3d: shadow 10 px down, Gaussian sigma 14, darkens by 42 %; per-channel refraction strengths.
  static let shadowOffset = 10.0, shadowSigma = 14.0, shadowStrength: Float = 0.42

  /// A body: centre and half sizes in pixels, y down, pixel edges on whole numbers (CSS's convention).
  public struct Body: Equatable, Sendable {
    public var cx: Double, cy: Double, a: Double, b: Double
    public init(cx: Double, cy: Double, a: Double, b: Double) { self.cx = cx; self.cy = cy; self.a = a; self.b = b }
  }

  /// Check-only fault switches: read in ebcheck, and in the app only under a check's hidden self-test (never otherwise).
  static let faults: Set<String> = {
    let env = ProcessInfo.processInfo.environment
    guard ProcessInfo.processInfo.processName == "ebcheck" || env["EDITBETTER_PARITY_SELFTEST"] == "1" else { return [] }
    return Set(env.filter { $0.key.hasPrefix("EB_FAULT_GLASS_") && $0.value == "1" }.keys)
  }()
  static func fault(_ key: String) -> Bool { faults.contains(key) }
  /// True for a title that declares the glass pass.
  public static func declares(_ variables: [MotionVariable]) -> Bool { variables.contains { $0.id == maskKnob && $0.type == .boolean } }
  public static func declares(_ generated: GeneratedSource?) -> Bool { generated.map { declares($0.variables) } ?? false }
  public static func companionPath(_ moviePath: String) -> String { (moviePath as NSString).deletingPathExtension + companionSuffix }
  public static func companionURL(_ movie: URL) -> URL { URL(fileURLWithPath: companionPath(movie.path)) }
  /// The companion movie's path when this asset is a glass title whose companion is on disk.
  public static func companionPath(of asset: Asset) -> String? {
    guard declares(asset.generated), asset.alpha != nil, !fault("EB_FAULT_GLASS_LOOKUP") else { return nil }
    let path = companionPath(asset.path)
    return FileManager.default.fileExists(atPath: path) ? path : nil
  }
  /// The companion as an asset the alpha side reader decodes (same timeline marks as the title, its own file identity).
  public static func companion(of asset: Asset) -> Asset? {
    guard let path = companionPath(of: asset) else { return nil }
    var st = stat()
    guard stat(path, &st) == 0 else { return nil }
    var c = asset
    c.path = path
    c.identity.fileSize = Int64(st.st_size)
    c.identity.modificationDate = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
    c.identity.fileIdentifier = UInt64(st.st_ino)
    c.identity.resourceIdentifier = nil; c.identity.fileReferenceURL = nil
    return c
  }

  // MARK: bodies from the shape pass (CPU; the mask is data)

  /// Every body on one companion frame (64RGBAHalf), in that frame's pixels. Alpha only, normalised by its own full level
  /// (ProRes 4444 stores opaque as 4095/4096). Centre = the coverage centroid, height = the flat middle columns' coverage,
  /// width = from the coverage area of a capsule that tall.
  public static func scan(_ buffer: CVPixelBuffer) -> [Body] {
    // The shape pass is decoded in ProRes 4444's own format ('y416': A Y Cb Cr, 16-bit, alpha first: no colour conversion);
    // a half-float RGBA frame (alpha last) is read the same way.
    let format = CVPixelBufferGetPixelFormatType(buffer)
    guard format == kCVPixelFormatType_4444AYpCbCr16 || format == kCVPixelFormatType_64RGBAHalf,
      CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return [] }
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return [] }
    let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
    let half = format == kCVPixelFormatType_64RGBAHalf, at = half ? 6 : 0
    @inline(__always) func covered(_ bits: UInt16) -> Bool { half ? bits != 0 && bits & 0x8000 == 0 : bits != 0 }
    @inline(__always) func value(_ bits: UInt16) -> Float { half ? Float(Float16(bitPattern: bits)) : Float(bits) }
    @inline(__always) func alpha(_ x: Int, _ y: Int) -> Float { value(base.load(fromByteOffset: y * stride + x * 8 + at, as: UInt16.self)) }
    // Rows worth reading: every 4th pixel of each row is probed, and a hit opens its row and 3 rows each side (a body's
    // thinnest anti-aliased cap row sits next to rows whose runs are many pixels long).
    var open = [Bool](repeating: false, count: h)
    for y in 0..<h {
      let row = base.advanced(by: y * stride)
      var x = 0
      while x < w { if covered(row.load(fromByteOffset: x * 8 + at, as: UInt16.self)) { for r in max(0, y - 3)...min(h - 1, y + 3) { open[r] = true }; break }; x += 4 }
    }
    // Runs of covered pixels, 8-connected into components (union-find over runs).
    struct Run { var y: Int, x0: Int, x1: Int }
    var runs: [Run] = [], parent: [Int] = [], full: Float = 0
    func find(_ i: Int) -> Int { var i = i; while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }; return i }
    var previous = 0..<0
    for y in 0..<h {
      guard open[y] else { previous = runs.count..<runs.count; continue }
      let row = base.advanced(by: y * stride)
      let start = runs.count
      var x = 0
      while x < w {
        let bits = row.load(fromByteOffset: x * 8 + at, as: UInt16.self)
        if !covered(bits) { x += 1; continue }
        let x0 = x
        while x < w { let b = row.load(fromByteOffset: x * 8 + at, as: UInt16.self); if !covered(b) { break }; full = max(full, value(b)); x += 1 }
        let id = runs.count
        runs.append(Run(y: y, x0: x0, x1: x - 1)); parent.append(id)
        for p in previous where runs[p].x1 >= x0 - 1 && runs[p].x0 <= x {
          let a = find(p), b = find(id)
          if a != b { parent[b] = a }
        }
      }
      previous = start..<runs.count
    }
    guard full > 0 else { return [] }
    var groups: [Int: [Int]] = [:]
    for i in runs.indices { groups[find(i), default: []].append(i) }
    var out: [Body] = []
    for (_, members) in groups {
      let rows = members.map { runs[$0] }
      let minX = rows.map(\.x0).min()!, maxX = rows.map(\.x1).max()!
      guard rows.count >= 3, maxX - minX >= 3 else { continue }
      // Coverage over this component's own runs: total (area), first moments (centre) and per column (height).
      var sum = [Double](repeating: 0, count: maxX - minX + 1)
      var area = 0.0, mx = 0.0, my = 0.0, widest = rows[0], widestSum = -1.0
      for r in rows {
        var rowSum = 0.0
        for x in r.x0...r.x1 {
          let a = Double(min(1, alpha(x, r.y) / full))
          sum[x - minX] += a; area += a; rowSum += a; mx += a * (Double(x) + 0.5); my += a * (Double(r.y) + 0.5)
        }
        if rowSum > widestSum { widestSum = rowSum; widest = r }
      }
      let lo = Int(Double(sum.count) * 0.25), hi = max(lo + 1, Int(Double(sum.count) * 0.75))
      let middle = sum[lo..<hi].filter { $0 > 0 }
      guard area > 0, !middle.isEmpty else { continue }
      // Height from the flat middle columns. Width: at rest a capsule's widest row ends in ONE anti-aliased pixel each side
      // and its two edges give the width exactly; while it moves Chrome resamples the layer, the ends blur over two pixels
      // and lose up to half a pixel of coverage, so the width comes from the area of a capsule that tall (measured 11/5:
      // at rest edges exact, area +0.08 px; moving, edges -0.55 px, area -0.06 px).
      let b = middle.reduce(0, +) / Double(middle.count) / 2
      var width = (area + (4 - Double.pi) * b * b) / (2 * b)
      if widest.x1 - widest.x0 >= 4 {
        let l = Double(min(1, alpha(widest.x0, widest.y) / full)), l2 = Double(min(1, alpha(widest.x0 + 1, widest.y) / full))
        let r = Double(min(1, alpha(widest.x1, widest.y) / full)), r2 = Double(min(1, alpha(widest.x1 - 1, widest.y) / full))
        if l2 >= 0.999, r2 >= 0.999 { width = Double(widest.x1 - widest.x0 - 1) + l + r }
      }
      out.append(Body(cx: mx / area, cy: my / area, a: max(width / 2, b), b: b))
    }
    return out.sorted { ($0.cy, $0.cx) < ($1.cy, $1.cx) }
  }
  /// Shape-pass pixels -> title pixels: the pass draws on a stage shrunk to half about the frame centre.
  public static func titleBodies(_ mask: [Body], width: Int, height: Int) -> [Body] {
    let mx = Double(width) / 2, my = Double(height) / 2
    return mask.map { Body(cx: mx + ($0.cx - mx) * 2, cy: my + ($0.cy - my) * 2, a: $0.a * 2, b: $0.b * 2) }
  }

  /// Check-only counters: glass passes drawn, shape frames read, shape-pass renders made (C2's fail-first counts them).
  nonisolated(unsafe) private static var counters = (passes: 0, reads: 0, renders: 0, readSeconds: 0.0)
  private static let lock = NSLock()
  public static var countsForChecks: (passes: Int, reads: Int, renders: Int, readSeconds: Double) { lock.withLock { counters } }
  public static func resetCountsForChecks() { lock.withLock { counters = (0, 0, 0, 0) } }
  static func countRender() { lock.withLock { counters.renders += 1 } }
  /// C4's memory fail-first only (EB_FAULT_GLASS_RETAIN): keeps 1/32 of every shape frame's size, never released.
  nonisolated(unsafe) static var retainedForCheck: [Data] = []

  /// One frame's bodies from the shape pass, read once per (file, frame): the paused viewer recomposes the same frame
  /// many times. Holds numbers only, never a surface.
  private struct ReadKey: Hashable { let path: String, size: Int64, modified: Date, time: Time }
  nonisolated(unsafe) private static var recent: [(ReadKey, [Body], Int, Int)] = []
  static func bodies(_ companion: Asset, at time: Time, read: (( CVPixelBuffer) -> [Body]) throws -> ([Body], Int, Int)) throws -> (bodies: [Body], width: Int, height: Int) {
    let key = ReadKey(path: companion.path, size: companion.identity.fileSize, modified: companion.identity.modificationDate, time: time)
    if let hit = lock.withLock({ recent.first { $0.0 == key } }) { return (hit.1, hit.2, hit.3) }
    if fault("EB_FAULT_GLASS_DELAY") { usleep(60_000) }   // C4 timing fail-first only
    let began = ProcessInfo.processInfo.systemUptime
    let (found, w, h) = try read { buffer in
      if fault("EB_FAULT_GLASS_RETAIN") {
        // 1/32 of the frame's size per frame, random bytes: a copy of the (mostly empty) shape frame itself compresses to
        // almost nothing in memory and hid the leak (measured 11/6: +20 MiB over 1,566 frames).
        var kept = Data(count: CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer) / 32)
        kept.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        lock.withLock { retainedForCheck.append(kept) }
      }
      return scan(buffer)
    }
    lock.withLock {
      counters.reads += 1; counters.readSeconds += ProcessInfo.processInfo.systemUptime - began
      recent.insert((key, found, w, h), at: 0)
      if recent.count > 8 { recent.removeLast() }
    }
    return (found, w, h)
  }

  // MARK: the frame's glass, in canvas space

  /// One title layer's glass on one frame: bodies on the canvas (y down), the pixel scale k (canvas height / 1080 x the
  /// layer's scale), the layer's rotation, and what applies to the FINISHED glass (opacity incl. fades; the layer's crop).
  public struct Frame: Sendable {
    public var bodies: [Body]
    public var k: Double, cos: Double, sin: Double
    public var opacity: Double
    public var crop: CGRect?
    public init(bodies: [Body], k: Double, cos: Double = 1, sin: Double = 0, opacity: Double = 1, crop: CGRect? = nil) {
      self.bodies = bodies; self.k = k; self.cos = cos; self.sin = sin; self.opacity = opacity; self.crop = crop
    }
  }
  /// `extent` = the decoded title picture's extent, `toCanvas` = its fit and the layer's transform (Core Image, y up),
  /// `crop` = the layer's crop rectangle already on the canvas (y up), nil when uncropped.
  static func frame(_ mask: [Body], maskSize: (Int, Int), extent: CGRect, toCanvas m: CGAffineTransform, opacity: Double,
    crop: CGRect?, bounds: CGRect) -> Frame? {
    let (mw, mh) = maskSize
    guard mw > 0, mh > 0, extent.width > 0, extent.height > 0 else { return nil }
    let sx = Double(extent.width) / Double(mw), sy = Double(extent.height) / Double(mh)
    let ex = (Double(m.a) * Double(m.a) + Double(m.b) * Double(m.b)).squareRoot(), ey = (Double(m.c) * Double(m.c) + Double(m.d) * Double(m.d)).squareRoot()
    let angle = atan2(Double(m.b), Double(m.a))
    let k = Double(mh) / 1080 * (sx * ex * sy * ey).squareRoot()
    let bodies = titleBodies(mask, width: mw, height: mh).map { t -> Body in
      let p = CGPoint(x: Double(extent.minX) + t.cx * sx, y: Double(extent.maxY) - t.cy * sy).applying(m)
      return Body(cx: Double(p.x), cy: Double(bounds.height) - Double(p.y), a: t.a * sx * ex, b: t.b * sy * ey)
    }
    let down = crop.map { CGRect(x: $0.minX, y: bounds.height - $0.maxY, width: $0.width, height: $0.height) }
    return Frame(bodies: bodies, k: k, cos: cos(angle), sin: sin(angle), opacity: opacity, crop: down)
  }

  // MARK: the pass (GPU)

  /// glass3d.py ice2 over `backdrop` (the canvas beneath the title, extended linear sRGB): every body's drop shadow first,
  /// then each body's glass refracting the UNshadowed picture, all in display-encoded sRGB (glass3d works on display
  /// values), then back. Opacity and crop scale the finished contribution. Pixels it doesn't reach are copied exactly.
  public static func apply(_ frame: Frame, to backdrop: CIImage, bounds: CGRect) throws -> CIImage {
    let always = fault("EB_FAULT_GLASS_ALWAYS")
    guard (!frame.bodies.isEmpty && frame.opacity > 0) || always else { return backdrop }
    // Both kernels are compiled (once, cached) before Core Image is handed the pass, so a problem is caught here.
    guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.noMetal }
    _ = try pipeline(device, "glass_shadow_h"); _ = try pipeline(device, "glass_pass")
    let k = frame.k, sigma = shadowSigma * k
    let ksize = Int((sigma * 8 + 1).rounded(.toNearestOrEven)) | 1, radius = (ksize - 1) / 2
    var weights = (0..<ksize).map { i -> Double in let x = Double(i - radius); return exp(-x * x / (2 * sigma * sigma)) }
    let total = weights.reduce(0, +); weights = weights.map { $0 / total }
    let off = shadowOffset * k, c = abs(frame.cos), s = abs(frame.sin)
    var active = CGRect.null, sample = CGRect.null, shadow = CGRect.null
    for b in frame.bodies {
      let hx = c * b.a + s * b.b, hy = s * b.a + c * b.b
      let glass = CGRect(x: b.cx - hx - 2, y: b.cy - hy - 2, width: 2 * hx + 4, height: 2 * hy + 4)
      let shade = glass.offsetBy(dx: 0, dy: off).insetBy(dx: -CGFloat(radius + 2), dy: -CGFloat(radius + 2))
      let reach = (1 - Double(look.mag)) * max(hx, hy) + Double(look.refr) * k * 1.15 * 2.2 + 4
      active = active.union(glass).union(shade); shadow = shadow.union(shade)
      sample = sample.union(glass.insetBy(dx: -reach, dy: -reach))
    }
    func ciRect(_ down: CGRect) -> CGRect { CGRect(x: down.minX, y: bounds.height - down.maxY, width: down.width, height: down.height).integral }
    let canvas = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
    active = active.intersection(canvas)
    guard always || (!active.isNull && !active.isEmpty) else { return backdrop }
    lock.withLock { counters.passes += 1 }
    if active.isNull || active.isEmpty { return backdrop }
    let hCI = ciRect(shadow).intersection(ciRect(active).insetBy(dx: 0, dy: -CGFloat(radius + 1)))
    let sampleCI = ciRect(sample.union(active)).intersection(bounds)
    var bodyData = Data()
    for b in frame.bodies {
      for v in [Float(b.cx), Float(b.cy), Float(b.a), Float(b.b), Float(frame.cos), Float(frame.sin), 0, 0] { withUnsafeBytes(of: v) { bodyData.append(contentsOf: $0) } }
    }
    let shadowH = try GlassShadowKernel.apply(withExtent: hCI, inputs: nil, arguments: [
      "bodies": bodyData, "count": frame.bodies.count, "radius": radius, "offset": off,
      "weights": Data(weights.flatMap { withUnsafeBytes(of: Float($0)) { Array($0) } }), "height": Double(bounds.height)])
    var faults = 0
    if fault("EB_FAULT_GLASS_NOSPLIT") { faults |= 1 }
    if fault("EB_FAULT_GLASS_NOMAG") { faults |= 2 }
    let crop = frame.crop ?? .null
    // One pass over the whole canvas (pixels it doesn't reach are copied exactly). Measured 11/5: limiting the pass to the
    // glass region and taking the rest straight from the backdrop let Core Image sample the backdrop through the
    // pass's own input texture outside its region (smeared strips), so the backdrop has exactly one reader: this pass.
    return try GlassPassKernel.apply(withExtent: bounds, inputs: [backdrop, shadowH], arguments: [
      "bodies": bodyData, "count": frame.bodies.count, "radius": radius, "k": k, "opacity": frame.opacity,
      "weights": Data(weights.flatMap { withUnsafeBytes(of: Float($0)) { Array($0) } }),
      "crop": CIVector(cgRect: crop.isNull ? .zero : crop), "cropped": !crop.isNull,
      "active": CIVector(cgRect: active), "sample": CIVector(cgRect: sampleCI), "hRect": CIVector(cgRect: hCI),
      "bounds": CIVector(cgRect: bounds), "faults": faults])
  }

  // MARK: Metal (runtime-compiled once, cached; ColorKernelCompiler)

  static func pipeline(_ device: MTLDevice, _ name: String) throws -> MTLComputePipelineState {
    try ColorKernelCompiler.prepare(device, name: name, source: metal, scope: .local)
  }
  /// Light directions, normalised in double as glass3d does (numpy float64).
  static let lights: [Float] = {
    func norm(_ v: [Double]) -> [Double] { let l = (v[0] * v[0] + v[1] * v[1] + v[2] * v[2]).squareRoot(); return v.map { $0 / l } }
    let key = norm([-0.55, -0.65, 0.52]), rim = norm([0.6, 0.7, 0.4])
    let hk = norm([key[0], key[1], key[2] + 1]), hr = norm([rim[0], rim[1], rim[2] + 1])
    return (key + hk + hr).map(Float.init)
  }()
  static let metal = """
  #include <metal_stdlib>
  using namespace metal;
  // glass3d.py sdf_rrect with r = b (capsule), in the body's own frame
  static float2 localOf(float2 p, float4 b0, float4 b1) { float2 d = p - b0.xy; return float2(b1.x * d.x - b1.y * d.y, b1.y * d.x + b1.x * d.y); }
  static float sdfCap(float2 q, float a, float b) { float r = b; float2 d = abs(q) - float2(a - r, b - r); return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r; }

  // Pass 1: the drop-shadow coverage of every body (shifted down), blurred along x with cv2's discrete Gaussian.
  kernel void glass_shadow_h(texture2d<float, access::write> out [[texture(0)]], constant float *P [[buffer(0)]],
      constant float4 *B [[buffer(1)]], constant float *W [[buffer(2)]], uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    int count = int(P[2]), radius = int(P[3]); float off = P[4];
    float2 p = float2(P[0] + float(gid.x) + 0.5, P[1] + float(gid.y) + 0.5);
    float sum = 0.0;
    for (int i = 0; i < count; i++) {
      float4 b0 = B[2 * i], b1 = B[2 * i + 1];
      float hy = abs(b1.y) * b0.z + abs(b1.x) * b0.w + 2.0;
      if (abs(p.y - (b0.y + off)) > hy) continue;
      for (int j = -radius; j <= radius; j++) {
        float2 q = localOf(p + float2(float(j), -off), b0, b1);
        float c = clamp(0.5 - sdfCap(q, b0.z, b0.w), 0.0, 1.0);
        sum += W[j + radius] * c;
      }
    }
    out.write(float4(sum, 0, 0, 1), gid);
  }

  static float enc(float v) { float a = abs(v); float e = a <= 0.0031308 ? 12.92 * a : 1.055 * pow(a, 1.0 / 2.4) - 0.055; return v < 0.0 ? -e : e; }
  static float dec(float v) { float a = abs(v); float l = a <= 0.04045 ? a / 12.92 : pow((a + 0.055) / 1.055, 2.4); return v < 0.0 ? -l : l; }
  static int reflectIndex(int i, int n) { if (i < 0) i = -i - 1; if (i >= n) i = 2 * n - 1 - i; return clamp(i, 0, n - 1); }
  // display-encoded backdrop value at canvas pixel (x, y), cv2 BORDER_REFLECT at the frame edges
  static float tap(texture2d<float, access::read> t, int2 org, int2 canvas, int x, int y, int ch) {
    x = reflectIndex(x, canvas.x); y = reflectIndex(y, canvas.y);
    uint2 at = uint2(clamp(x - org.x, 0, int(t.get_width()) - 1), clamp(y - org.y, 0, int(t.get_height()) - 1));
    return enc(t.read(at)[ch]);
  }
  // cv2.remap INTER_LINEAR with float maps (OpenCV 5: exact bilinear, measured 11/5); m in pixel-centre coordinates
  static float remap(texture2d<float, access::read> t, int2 org, int2 canvas, float2 m, int ch) {
    float2 f0 = floor(m); int x0 = int(f0.x), y0 = int(f0.y); float fx = m.x - f0.x, fy = m.y - f0.y;
    float a = tap(t, org, canvas, x0, y0, ch), b = tap(t, org, canvas, x0 + 1, y0, ch);
    float c = tap(t, org, canvas, x0, y0 + 1, ch), d = tap(t, org, canvas, x0 + 1, y0 + 1, ch);
    return (a * (1.0 - fx) + b * fx) * (1.0 - fy) + (c * (1.0 - fx) + d * fx) * fy;
  }
  static float heightAt(float2 p, float4 b0, float4 b1, float bevelK, float heightK) {
    float d = sdfCap(localOf(p, b0, b1), b0.z, b0.w);
    float t = clamp(max(-d, 0.0) / (bevelK * b0.w), 0.0, 1.0);
    return sqrt(1.0 - (1.0 - t) * (1.0 - t)) * bevelK * b0.w * heightK;
  }

  // Pass 2: shadow (vertical half of the blur) then every body's glass, glass3d.py ice2 line for line.
  kernel void glass_pass(texture2d<float, access::read> back [[texture(0)]], texture2d<float, access::read> shadeH [[texture(1)]],
      texture2d<float, access::write> out [[texture(2)]], constant float *P [[buffer(0)]], constant float4 *B [[buffer(1)]],
      constant float *W [[buffer(2)]], uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    int2 outOrg = int2(P[0], P[1]), inOrg = int2(P[2], P[3]), auxOrg = int2(P[4], P[5]), canvas = int2(P[6], P[7]);
    int count = int(P[8]), radius = int(P[9]); float k = P[10], opacity = P[11];
    float4 crop = float4(P[12], P[13], P[14], P[15]); float4 act = float4(P[16], P[17], P[18], P[19]);
    float bevelK = P[20], heightK = P[21], refr = P[22] * k, mag = P[23], tintAmt = P[24], lift = P[25], strength = P[26];
    float3 filt = float3(P[27], P[28], P[29]); int faults = int(P[30]);
    float3 Lkey = float3(P[31], P[32], P[33]), hk = float3(P[34], P[35], P[36]), hr = float3(P[37], P[38], P[39]);
    int x = outOrg.x + int(gid.x), y = outOrg.y + int(gid.y);
    uint2 inAt = uint2(clamp(x - inOrg.x, 0, int(back.get_width()) - 1), clamp(y - inOrg.y, 0, int(back.get_height()) - 1));
    float4 src = back.read(inAt);
    float2 p = float2(float(x) + 0.5, float(y) + 0.5);
    if (p.x < act.x || p.x > act.z || p.y < act.y || p.y > act.w) { out.write(src, gid); return; }
    float sh = 0.0;
    for (int j = -radius; j <= radius; j++) {
      int2 at = int2(x - auxOrg.x, y + j - auxOrg.y);
      if (at.x >= 0 && at.y >= 0 && at.x < int(shadeH.get_width()) && at.y < int(shadeH.get_height())) sh += W[j + radius] * shadeH.read(uint2(at)).r;
    }
    float3 base = float3(enc(src.r), enc(src.g), enc(src.b));
    float3 o = base * (1.0 - strength * sh);
    float covered = 0.0;
    for (int i = 0; i < count; i++) {
      float4 b0 = B[2 * i], b1 = B[2 * i + 1];
      float2 q = localOf(p, b0, b1);
      float d = sdfCap(q, b0.z, b0.w);
      float alpha = clamp(0.5 - d, 0.0, 1.0);
      if (alpha <= 0.0) continue;
      covered = max(covered, alpha);
      float bevel = bevelK * b0.w;
      float t = clamp(max(-d, 0.0) / bevel, 0.0, 1.0);
      float gx = (heightAt(p + float2(1, 0), b0, b1, bevelK, heightK) - heightAt(p - float2(1, 0), b0, b1, bevelK, heightK)) * 0.5;
      float gy = (heightAt(p + float2(0, 1), b0, b1, bevelK, heightK) - heightAt(p - float2(0, 1), b0, b1, bevelK, heightK)) * 0.5;
      float3 n = float3(-gx, -gy, 1.0); n = n / length(n);
      float3 g;
      float m = (faults & 2) != 0 ? 1.0 : mag;
      for (int ch = 0; ch < 3; ch++) {
        float s = (faults & 1) != 0 ? 1.0 : (ch == 0 ? 1.0 : (ch == 1 ? 1.07 : 1.15));
        float2 cc = b0.xy - 0.5, pc = p - 0.5;   // glass3d's pixel-centre coordinates, its order of operations
        float2 mp = cc + (pc - cc) * m - n.xy * refr * s * 2.2;
        g[ch] = remap(back, inOrg, canvas, mp, ch);
      }
      float edge = 1.0 - n.z;
      float amt = clamp(tintAmt + 0.35 * edge, 0.0, 0.95);
      float3 col = g * (1.0 - amt + amt * filt) + lift * filt * (0.6 + edge);
      float diff = dot(n, Lkey) - Lkey.z;
      col *= 1.0 + 0.55 * diff;
      float u = clamp(1.0 - t, 0.0, 1.0);
      col *= 1.0 - 0.10 * u * u;
      float fres = pow(clamp(edge, 0.0, 1.0), 1.6);
      float spec = pow(clamp(dot(n, hk), 0.0, 1.0), 70.0) * 1.25 + pow(clamp(dot(n, hr), 0.0, 1.0), 90.0) * 0.55;
      col += 0.30 * fres + spec;
      float e = d / k + 1.2;
      col += exp(-(e * e) / 1.2) * 0.35;
      float v = clamp(1.0 - (q.y + b0.w) / (2.0 * b0.w * 0.55), 0.0, 1.0);
      col += (t > 0.6) ? v * v * 0.10 : 0.0;
      o = o * (1.0 - alpha) + clamp(col, 0.0, 1.0) * alpha;
    }
    if (sh <= 0.0 && covered <= 0.0) { out.write(src, gid); return; }
    float amount = opacity;
    if (crop.z >= crop.x && (p.x < crop.x || p.x > crop.z || p.y < crop.y || p.y > crop.w)) amount = 0.0;
    if (amount <= 0.0) { out.write(src, gid); return; }
    float3 r = base + (o - base) * amount;
    out.write(float4(dec(r.x), dec(r.y), dec(r.z), src.a + (1.0 - src.a) * covered * amount), gid);
  }
  """
}

/// The shadow's first (horizontal) blur pass: a generator over the shadow rectangle (canvas pixels, Core Image y up).
final class GlassShadowKernel: CIImageProcessorKernel {
  override class var outputFormat: CIFormat { .Rf }
  override class var synchronizeInputs: Bool { false }
  override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
    guard let destination = output.metalTexture, let command = output.metalCommandBuffer, let args = arguments,
      let bodies = args["bodies"] as? Data, let weights = args["weights"] as? Data, let count = args["count"] as? Int,
      let radius = args["radius"] as? Int, let off = args["offset"] as? Double, let height = args["height"] as? Double else {
      throw EditError.invalid("Glass shadow needs Core Image's Metal context")
    }
    let pipeline = try GlassTitles.pipeline(command.device, "glass_shadow_h")
    var p: [Float] = [Float(output.region.minX), Float(height - Double(output.region.maxY)), Float(count), Float(radius), Float(off)]
    guard let encoder = command.makeComputeCommandEncoder() else { throw EditError.invalid("Glass shadow encoder unavailable") }
    encoder.setComputePipelineState(pipeline); encoder.setTexture(destination, index: 0)
    encoder.setBytes(&p, length: p.count * 4, index: 0)
    bodies.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: max(16, $0.count), index: 1) }
    weights.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 2) }
    let w = pipeline.threadExecutionWidth, h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
    encoder.dispatchThreads(MTLSize(width: destination.width, height: destination.height, depth: 1), threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
    encoder.endEncoding()
  }
}

/// The glass itself: input 0 = the canvas beneath (working space, linear), input 1 = the horizontal shadow pass.
final class GlassPassKernel: CIImageProcessorKernel {
  override class var outputFormat: CIFormat { .RGBAf }
  override class func formatForInput(at input: Int32) -> CIFormat { input == 0 ? .RGBAf : .Rf }
  override class var synchronizeInputs: Bool { false }
  override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
    if input == 1 { return (arguments?["hRect"] as? CIVector)?.cgRectValue ?? outputRect }
    let bounds = (arguments?["bounds"] as? CIVector)?.cgRectValue ?? outputRect
    let sample = (arguments?["sample"] as? CIVector)?.cgRectValue ?? .null
    return outputRect.union(sample).intersection(bounds)
  }
  override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
    guard let inputs, inputs.count == 2, let back = inputs[0].metalTexture, let shade = inputs[1].metalTexture,
      let destination = output.metalTexture, let command = output.metalCommandBuffer, let args = arguments,
      let bodies = args["bodies"] as? Data, let weights = args["weights"] as? Data, let count = args["count"] as? Int,
      let radius = args["radius"] as? Int, let k = args["k"] as? Double, let opacity = args["opacity"] as? Double,
      let crop = (args["crop"] as? CIVector)?.cgRectValue, let active = (args["active"] as? CIVector)?.cgRectValue,
      let bounds = (args["bounds"] as? CIVector)?.cgRectValue, let faults = args["faults"] as? Int else {
      throw EditError.invalid("Glass needs Core Image's Metal context")
    }
    let pipeline = try GlassTitles.pipeline(command.device, "glass_pass")
    let H = Double(bounds.height)
    func down(_ r: CGRect) -> (Float, Float) { (Float(r.minX), Float(H - Double(r.maxY))) }
    let o = down(output.region), i = down(inputs[0].region), a = down(inputs[1].region)
    let look = GlassTitles.look
    let cropped = args["cropped"] as? Bool ?? false
    var p: [Float] = [o.0, o.1, i.0, i.1, a.0, a.1, Float(bounds.width), Float(bounds.height), Float(count), Float(radius),
      Float(k), Float(opacity),
      cropped ? Float(crop.minX) : 0, cropped ? Float(crop.minY) : 0, cropped ? Float(crop.maxX) : -1, cropped ? Float(crop.maxY) : 0,
      Float(active.minX), Float(active.minY), Float(active.maxX), Float(active.maxY),
      look.bevel, look.height, look.refr, look.mag, look.tintAmt, look.lift, GlassTitles.shadowStrength,
      look.filt.x, look.filt.y, look.filt.z, Float(faults)] + GlassTitles.lights
    guard let encoder = command.makeComputeCommandEncoder() else { throw EditError.invalid("Glass encoder unavailable") }
    encoder.setComputePipelineState(pipeline)
    encoder.setTexture(back, index: 0); encoder.setTexture(shade, index: 1); encoder.setTexture(destination, index: 2)
    encoder.setBytes(&p, length: p.count * 4, index: 0)
    bodies.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: max(16, $0.count), index: 1) }
    weights.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 2) }
    let w = pipeline.threadExecutionWidth, h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
    encoder.dispatchThreads(MTLSize(width: destination.width, height: destination.height, depth: 1), threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
    encoder.endEncoding()
  }
}
