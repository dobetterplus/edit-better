import CoreGraphics
import CoreImage
import Foundation
import CoreVideo

/// Blends in precisely the same CI working space as WO-05's Opacity stage.
/// Encoding/decoding remains the frame engine's responsibility (WO-05L).
public enum TransitionRenderer {
  // Explicit checker-only injection. The app never reads EBCHECK_H4_OFF.
  private final class CheckState: @unchecked Sendable {
    let lock = NSLock()
    var h4Off = false
  }
  private static let checkState = CheckState()
  public static func setH4OffForCheck(_ off: Bool) {
    checkState.lock.lock(); defer { checkState.lock.unlock() }
    checkState.h4Off = off
  }
  static var h4OffForCheck: Bool {
    checkState.lock.lock(); defer { checkState.lock.unlock() }
    return checkState.h4Off
  }
  private static let blendKernel = CIColorKernel(source: """
    kernel vec4 kitBlend(__sample a, __sample b, float p) {
      return a * (1.0 - p) + b * p;
    }
    """)
  private static let abutKernel = CIColorKernel(source: """
    kernel vec4 kitAbut(__sample a, __sample b) { return a + b; }
    """)
  /// Movement fraction; the whip's speed peaks at the midpoint, including odd
  /// frame counts. Endpoints bypass blur rather than relying on filter rounding.
  public static func movement(_ p: Double, motion: TransitionMotion = .smooth) -> Double {
    let p = min(1, max(0, p))
    if p == 0 || p == 1 { return p }
    return motion == .whip ? (p < 0.5 ? 0.5 * pow(2*p, 6) : 1 - 0.5 * pow(2*(1-p), 6)) : 3*p*p - 2*p*p*p
  }
  public static func blurRadius(_ transition: RenderTransition, progress p: Double, bounds: CGRect) -> Double {
    guard transition.kind == .push, transition.motion == .whip, p > 0, p < 1 else { return 0 }
    let length = transition.direction == .up || transition.direction == .down ? bounds.height : bounds.width
    return transition.whipBlur * 0.1932 * length * pow(2*min(p,1-p),5)
  }
  /// CI coordinates are y-up: an incoming picture below the canvas is -H.
  public static func offsets(_ transition: RenderTransition, progress p: Double, bounds: CGRect) -> (outgoing: CGPoint, incoming: CGPoint) {
    let s = movement(p, motion: transition.kind == .push ? transition.motion : .smooth)
    let axis: CGPoint
    switch transition.direction ?? .left {
    case .left: axis = CGPoint(x:bounds.width,y:0)
    case .right: axis = CGPoint(x:-bounds.width,y:0)
    case .up: axis = CGPoint(x:0,y:-bounds.height)
    case .down: axis = CGPoint(x:0,y:bounds.height)
    }
    return (transition.kind == .slide ? .zero : CGPoint(x:-s*axis.x,y:-s*axis.y), CGPoint(x:(1-s)*axis.x,y:(1-s)*axis.y))
  }
  // MARK: FX-ZOOM E2 zoom-through (the frozen contract; the CPU reference and the FXZOOM checks re-derive it on their own)
  // - p in [0, 1] (the engine samples p = k/N, end-exclusive). p < 0.5 shows ONLY the outgoing picture, p >= 0.5 ONLY the
  //   incoming one: the cut sits at the midpoint. p == 0 returns the outgoing picture and p == 1 the incoming one untouched.
  // - Closeness to the cut c = 1 - |2p - 1| (0 at both ends, 1 at the cut); ease e = c^3 (ease-in into the cut, ease-out after).
  // - Scale S = 1 + (Z - 1) e about the canvas centre C (Z = amount, 1.2-4); blur span b = zoomBlurSpan * strength * e
  //   (strength = whipBlur, 0-2): 0 at both ends, its peak at the cut.
  // - out(d) = (1 / zoomTaps) * sum over k = 0 ... zoomTaps-1 of src(C + (d - C) * (1 - b * k / (zoomTaps - 1)) / S), uniform weights,
  //   d = the output pixel centre; src = the side picture (premultiplied, the engine's linear working space) sampled bilinearly
  //   with pixel centres at +0.5 and its edge pixels clamped (never transparent).
  // - Every factor (1 - b k/(taps-1)) / S lies in (0, 1] (b <= 0.6, S >= 1), so every sample sits on the segment from C to d,
  //   inside the canvas (COVERAGE). Work is one pass over the canvas per frame; no image larger than the canvas is ever made.
  public static let zoomTaps = 48
  public static let zoomBlurSpan = 0.3
  /// Which side shows, the scale S and the blur span b at progress p (the contract above).
  public static func zoom(_ transition: RenderTransition, progress raw: Double) -> (incoming: Bool, scale: Double, blur: Double) {
    let p = min(1, max(0, raw))
    let c = 1 - abs(2 * p - 1), e = c * c * c
    return (p >= 0.5, 1 + (transition.amount - 1) * e, zoomBlurSpan * transition.whipBlur * e)
  }
  /// The kernel's inputs at progress p: centre, 1/S, blur span, and whether the source edges are clamped. Checker-only
  /// faults (never read by the app): EB_FAULT_FXZ_CENTRE moves the centre 3 px right (TRUTH fail-first);
  /// EB_FAULT_FXZ_COVER zooms OUT with the clamp off (COVERAGE fail-first).
  public static func zoomKernelInputs(_ transition: RenderTransition, progress p: Double, bounds: CGRect)
    -> (centre: CGPoint, inverseScale: Double, blur: Double, clamped: Bool) {
    let z = zoom(transition, progress: p)
    var centre = CGPoint(x: bounds.midX, y: bounds.midY), inverse = 1 / z.scale, clamped = true
    if W3Fault.on("EB_FAULT_FXZ_CENTRE") { centre.x += 3 }
    if W3Fault.on("EB_FAULT_FXZ_COVER") { inverse = 1 + (transition.amount - 1) * 0.5; clamped = false }
    return (centre, inverse, z.blur, clamped)
  }
  /// FXZ-MEMORY fail-first only (EB_FAULT_FXZ_RETAIN, ebcheck process): keep every drawn side alive, so its pooled buffer
  /// never returns to the pool. Never called by the app.
  private final class Retained: @unchecked Sendable { let lock = NSLock(); var images: [CIImage] = [] }
  private static let retained = Retained()
  static func retainForCheck(_ image: CIImage) { retained.lock.withLock { retained.images.append(image) } }
  private static let zoomKernel = CIKernel(source: """
    kernel vec4 ebZoomThrough(sampler src, vec2 c, float inv, float beta) {
      vec2 d = destCoord() - c;
      vec4 acc = vec4(0.0);
      for (int k = 0; k < 48; k++) {
        float f = (1.0 - beta * float(k) / 47.0) * inv;
        // Bilinear done here in full float: the GPU's own filter weights carry ~1/256 steps, which missed the 1/1023
        // GPU math gate (FXZ-TRUTH, measured 0.0048 on 11/4). The four reads sit on pixel centres (nearest = exact).
        vec2 q = c + d * f - vec2(0.5);
        vec2 i = floor(q);
        vec2 t = q - i;
        vec2 p0 = i + vec2(0.5);
        vec4 s00 = sample(src, samplerTransform(src, p0));
        vec4 s10 = sample(src, samplerTransform(src, p0 + vec2(1.0, 0.0)));
        vec4 s01 = sample(src, samplerTransform(src, p0 + vec2(0.0, 1.0)));
        vec4 s11 = sample(src, samplerTransform(src, p0 + vec2(1.0, 1.0)));
        acc += mix(mix(s00, s10, t.x), mix(s01, s11, t.x), t.y);
      }
      return acc / 48.0;
    }
    """)
  /// One side of the zoom-through at progress p (0 < p < 1), cropped to the canvas.
  static func zoomSide(_ side: CIImage, _ transition: RenderTransition, progress p: Double, bounds: CGRect) throws -> CIImage {
    let k = zoomKernelInputs(transition, progress: p, bounds: bounds)
    // No zoom and no blur = the picture itself (no resampling; the GPU's 48-tap average is not bit-exact on identical taps).
    if k.inverseScale == 1 && k.blur == 0 && k.clamped && k.centre == CGPoint(x: bounds.midX, y: bounds.midY) { return side.cropped(to: bounds) }
    guard let kernel = zoomKernel else { throw EditError.invalid("Zoom-through kernel unavailable") }
    let c = k.centre, inv = k.inverseScale, lo = (1 - k.blur) * inv
    // ROI: an output rect pulls from the same rect scaled about C by every factor in [lo, inv]; those all sit inside the
    // box spanned by the two extremes. Bounded by the canvas: the source never grows past it.
    func scaled(_ r: CGRect, _ f: Double) -> CGRect {
      CGRect(x: c.x + (r.minX - c.x) * f, y: c.y + (r.minY - c.y) * f, width: r.width * f, height: r.height * f)
    }
    let source = (k.clamped ? side.clampedToExtent() : side).samplingNearest()
    guard let out = kernel.apply(extent: bounds, roiCallback: { _, r in scaled(r, inv).union(scaled(r, lo)).insetBy(dx: -2, dy: -2) },
      arguments: [source, CIVector(x: c.x, y: c.y), inv, k.blur]) else { throw EditError.invalid("Zoom-through kernel failed") }
    return out.cropped(to: bounds)
  }
  public static func progress(_ transition: RenderTransition, at time: Time) throws -> Double {
    min(1, max(0, try FadeMath.ratio(time - transition.start, over: transition.duration)))
  }
  public static func image(_ transition: RenderTransition, outgoing: CIImage?, incoming: CIImage?,
                           at time: Time, bounds: CGRect, colorSpace: CGColorSpace) throws -> CIImage {
    let p = try progress(transition, at: time)
    let clear = CIImage(color: .clear).cropped(to: bounds)
    let a = (outgoing ?? clear).composited(over: clear).cropped(to: bounds)
    let b = (incoming ?? clear).composited(over: clear).cropped(to: bounds)
    func mix(_ a: CIImage, _ b: CIImage, _ fraction: Double) throws -> CIImage {
      if fraction == 0 { return a }; if fraction == 1 { return b }
      guard let kernel = blendKernel, let image = kernel.apply(extent: bounds, arguments: [a, b, fraction]) else {
        throw EditError.invalid("Transition blend kernel unavailable")
      }
      return image
    }
    switch transition.kind {
    case .crossDissolve: return try mix(a, b, p)
    case .zoomThrough:
      // Endpoints are the pictures themselves (byte-identical to no transition); between them only one side shows.
      if p == 0 { return a }; if p == 1 { return b }
      return try zoomSide(zoom(transition, progress: p).incoming ? b : a, transition, progress: p, bounds: bounds)
    case .dipToColor:
      let c = transition.color ?? [0, 0, 0]
      // A generated colour enters through the output profile just like a title.
      let color = CGColor(colorSpace: colorSpace, components: [c[0], c[1], c[2], 1])!
      let plate = CIImage(color: CIColor(cgColor: color)).cropped(to: bounds)
      return p < 0.5 ? try mix(a, plate, 2*p) : try mix(plate, b, 2*p-1)
    case .slide, .push:
      let offset = offsets(transition, progress:p, bounds:bounds)
      let movedA = a.transformed(by:CGAffineTransform(translationX:offset.outgoing.x,y:offset.outgoing.y))
      let movedB = b.transformed(by:CGAffineTransform(translationX:offset.incoming.x,y:offset.incoming.y))
      // Crop each side before joining: displaced pixels cannot return through
      // a blur, and absent sides remain transparent for the lower lane.
      // Push sides abut (offsets differ by exactly L). At a fractional offset
      // both edge pixels are partly covered (A: 1-f, B: f); B-over-A leaves
      // that row at alpha f+(1-f)^2 (0.75 at f=0.5), a dark/see-through line.
      // Adding the premultiplied sides restores coverage 1 there and is exact
      // everywhere else (the sides never overlap). Slide keeps B over static A.
      let sideA = movedA.cropped(to:bounds), sideB = movedB.cropped(to:bounds)
      let joined: CIImage
      if transition.kind == .push {
        guard let summed = abutKernel?.apply(extent:bounds,arguments:[sideA,sideB]) else {
          throw EditError.invalid("Push seam kernel unavailable")
        }
        joined = summed
      } else { joined = sideB.composited(over:sideA) }
      let composite = joined.composited(over:clear).cropped(to:bounds)
      let radius = blurRadius(transition, progress:p, bounds:bounds)
      if radius == 0 { return composite }
      let angle = transition.direction == .up || transition.direction == .down ? Double.pi/2 : 0
      // The frame engine's linear CI working space is inherited unchanged.
      // Extending first prevents dark edge taps; cropping bounds the graph.
      return composite.clampedToExtent().applyingFilter("CIMotionBlur", parameters:[
        kCIInputRadiusKey:radius,kCIInputAngleKey:angle]).cropped(to:bounds)
    }
  }
  /// Independent spatial CPU oracle. Callers supply their own raster sampler
  /// (including bilinear interpolation), in premultiplied linear RGBA. Whip
  /// blur is validated by GPU properties, not a fictitious blur reference.
  public static func reference(_ transition: RenderTransition, position: CGPoint, bounds: CGRect, progress raw: Double,
                               outgoing: (CGPoint) -> SIMD4<Double>, incoming: (CGPoint) -> SIMD4<Double>) throws -> SIMD4<Double> {
    if transition.kind == .zoomThrough {
      return zoomReference(transition, position: position, bounds: bounds, progress: raw, outgoing: outgoing, incoming: incoming)
    }
    guard transition.kind == .slide || transition.kind == .push else {
      return try reference(transition,outgoing:outgoing(position),incoming:incoming(position),progress:raw)
    }
    if transition.motion == .whip && transition.whipBlur != 0 {
      throw EditError.invalid("Whip blur uses the frozen GPU property gates")
    }
    let p = min(1,max(0,raw))
    let s: Double
    if transition.kind == .push && transition.motion == .whip {
      s = p <= 0.5 ? 32*pow(p,6) : 1-32*pow(1-p,6)
    } else { s = p*p*(3-2*p) }
    let l = transition.direction == .up || transition.direction == .down ? bounds.height : bounds.width
    let direction: SIMD2<Double>
    switch transition.direction ?? .left {
    case .left: direction = SIMD2(1,0)
    case .right: direction = SIMD2(-1,0)
    case .up: direction = SIMD2(0,-1)
    case .down: direction = SIMD2(0,1)
    }
    let point = SIMD2(Double(position.x),Double(position.y))
    let bp = point - direction*((1-s)*l)
    let ap = transition.kind == .slide ? point : point + direction*(s*l)
    func sample(_ v: SIMD2<Double>, _ f: (CGPoint) -> SIMD4<Double>) -> SIMD4<Double> {
      let q = CGPoint(x:v.x,y:v.y)
      return bounds.contains(q) ? f(q) : .zero
    }
    let a = sample(ap,outgoing), b = sample(bp,incoming)
    // Push sides abut and are summed (see image); slide is B over static A.
    return transition.kind == .push ? a + b : b + a*(1-b.w)
  }
  /// FX-ZOOM independent CPU oracle, written from the contract text in plain Double arithmetic (no shared helper, no CI):
  /// the caller's sampler does the bilinear + clamped-edge read. `position` is a pixel centre in CI (y-up) coordinates.
  public static func zoomReference(_ transition: RenderTransition, position: CGPoint, bounds: CGRect, progress raw: Double,
                                   outgoing: (CGPoint) -> SIMD4<Double>, incoming: (CGPoint) -> SIMD4<Double>) -> SIMD4<Double> {
    let p = min(1, max(0, raw))
    if p == 0 { return outgoing(position) }
    if p == 1 { return incoming(position) }
    let distance = p < 0.5 ? 0.5 - p : p - 0.5         // 0 at the cut, 0.5 at either end
    let closeness = 1 - 2 * distance
    let ease = pow(closeness, 3)
    let scale = 1 + (transition.amount - 1) * ease
    let span = 0.3 * transition.whipBlur * ease
    let cx = Double(bounds.minX) + Double(bounds.width) / 2, cy = Double(bounds.minY) + Double(bounds.height) / 2
    let picture = p < 0.5 ? outgoing : incoming
    let taps = 48
    var sum = SIMD4<Double>.zero
    for k in 0..<taps {
      let factor = (1 - span * Double(k) / Double(taps - 1)) / scale
      sum += picture(CGPoint(x: cx + (Double(position.x) - cx) * factor, y: cy + (Double(position.y) - cy) * factor))
    }
    return sum / Double(taps)
  }
  /// Independent CPU oracle: arithmetic on *premultiplied linear working* RGBA.
  /// No Core Image filters, kernels or colour conversions are used here.
  public static func reference(_ transition: RenderTransition, outgoing: SIMD4<Double>, incoming: SIMD4<Double>,
                               progress p: Double, dipWorking: SIMD4<Double> = SIMD4(0,0,0,1)) throws -> SIMD4<Double> {
    let p = min(1, max(0, p))
    switch transition.kind {
    case .crossDissolve: return outgoing * (1-p) + incoming * p
    case .dipToColor:
      return p < 0.5 ? outgoing * (1-2*p) + dipWorking * (2*p)
        : dipWorking * (2-2*p) + incoming * (2*p-1)
    case .slide, .push, .zoomThrough: throw EditError.invalid("Moving transitions require the spatial CPU reference")
    }
  }
}
