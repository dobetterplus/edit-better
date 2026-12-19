import CoreGraphics
import Foundation

// WO-07 lane L3-A §5b: the ONE hit-test seam of the viewer's mask overlay (pure, no AppKit, deterministic). The overlay's
// `hitTest`, its mouse-down handle choice, its cursor rects and its drawing all call these with the SAME mapping, so
// ebcheck can prove every hit without a window (WO-09's MSW-C1 builds on the frozen signatures below).
//
// Spaces: plane px (top-left, y down; the mask's stored space) → view px (the viewer, y up) through `planeToView`
// (the overlay builds it from `PlaneMapping.toCanvas` at τ and `keyerViewerPictureRect`; exact because fit and the WO-05
// transform are affine). Handle geometry is frozen: local (plane px, y down) → plane by the inverse of `MaskMath.local`.

public struct MaskViewMapping: Equatable, @unchecked Sendable {
  public var planeToView: CGAffineTransform
  public var pictureRect: CGRect
  public init(planeToView: CGAffineTransform, pictureRect: CGRect) { self.planeToView = planeToView; self.pictureRect = pictureRect }
  /// A plane point in view px.
  public func view(_ p: CGPoint) -> CGPoint { p.applying(planeToView) }
  /// A view point in plane px (nil when the mapping is singular).
  public func plane(_ v: CGPoint) -> CGPoint? {
    let det = planeToView.a * planeToView.d - planeToView.b * planeToView.c
    guard det != 0, det.isFinite else { return nil }
    return v.applying(planeToView.inverted())
  }
}
public enum MaskHandle: Equatable, Sendable { case body, edge(Int), corner(Int), rotate, feather, point(Int), inHandle(Int), outHandle(Int) }
public struct MaskHit: Equatable, Sendable {
  public var maskID: UUID
  public var handle: MaskHandle
  public init(maskID: UUID, handle: MaskHandle) { self.maskID = maskID; self.handle = handle }
}
public struct MaskSegmentHit: Equatable, Sendable {
  public var maskID: UUID
  public var segment: Int
  public var t: Double
  public init(maskID: UUID, segment: Int, t: Double) { self.maskID = maskID; self.segment = segment; self.t = t }
}

public enum MaskOverlayHit {
  public static let handleRadius: CGFloat = 5            // view px; a hit is distance <= 5
  public static let rotateHandleOffset: CGFloat = 20     // view px beyond the top-edge midpoint

  /// A rectangle/ellipse local point (plane px, y down, relative to the centre, unrotated) in plane px: the inverse
  /// of `MaskMath.local` (local = R(θ)·(p − c) ⇒ p = c + R(θ)ᵀ·local).
  public static func plane(local l: CGPoint, rect r: MaskRect) -> CGPoint {
    let theta = r.rotation * .pi / 180, c = cos(theta), s = sin(theta)
    let x = Double(l.x), y = Double(l.y)
    return CGPoint(x: r.cx + x * c + y * s, y: r.cy - x * s + y * c)
  }

  /// Every handle of `mask` (already evaluated at τ) in view px, in the frozen order: rectangle/ellipse corner(0…3),
  /// edge(0…3), rotate, feather; path point(i) then inHandle(i) / outHandle(i) (only when that offset is non-zero).
  public static func handlePoints(_ mask: EffectMask, mapping: MaskViewMapping) -> [(MaskHandle, CGPoint)] {
    switch mask.shape {
    case .rectangle(let r), .ellipse(let r):
      let hw = r.halfWidth, hh = r.halfHeight
      let corners = [(-hw, -hh), (hw, -hh), (hw, hh), (-hw, hh)]
      let edges = [(0.0, -hh), (hw, 0.0), (0.0, hh), (-hw, 0.0)]
      var out: [(MaskHandle, CGPoint)] = []
      for (i, l) in corners.enumerated() { out.append((.corner(i), mapping.view(plane(local: CGPoint(x: l.0, y: l.1), rect: r)))) }
      for (i, l) in edges.enumerated() { out.append((.edge(i), mapping.view(plane(local: CGPoint(x: l.0, y: l.1), rect: r)))) }
      let centre = mapping.view(CGPoint(x: r.cx, y: r.cy)), top = out[4].1
      let dx = top.x - centre.x, dy = top.y - centre.y, length = hypot(dx, dy)
      let unit = length > 0 ? CGPoint(x: dx / length, y: dy / length) : CGPoint(x: 0, y: 1)
      out.append((.rotate, CGPoint(x: top.x + rotateHandleOffset * unit.x, y: top.y + rotateHandleOffset * unit.y)))
      out.append((.feather, mapping.view(plane(local: CGPoint(x: hw + mask.feather / 2, y: 0), rect: r))))
      return out
    case .path(let points):
      var out: [(MaskHandle, CGPoint)] = []
      for (i, p) in points.enumerated() {
        out.append((.point(i), mapping.view(CGPoint(x: p.x, y: p.y))))
        if p.inX != 0 || p.inY != 0 { out.append((.inHandle(i), mapping.view(CGPoint(x: p.x + p.inX, y: p.y + p.inY)))) }
        if p.outX != 0 || p.outY != 0 { out.append((.outHandle(i), mapping.view(CGPoint(x: p.x + p.outX, y: p.y + p.outY)))) }
      }
      return out
    case .face: return []
    case .color: return []
    }
  }

  /// The priority class of a handle (lower wins): point/in/out > rotate > feather > corner > edge.
  static func rank(_ h: MaskHandle) -> Int {
    switch h {
    case .point, .inHandle, .outHandle: return 0
    case .rotate: return 1
    case .feather: return 2
    case .corner: return 3
    case .edge: return 4
    case .body: return 5
    }
  }

  /// Inside the outline by the renderer's own signed distance (`MaskMath`, negative inside).
  static func inside(_ mask: EffectMask, planePoint p: CGPoint) -> Bool {
    switch mask.shape {
    case .rectangle(let r): return MaskMath.rectangleDistance(p, rect: r) <= 0
    case .ellipse(let r): return MaskMath.ellipseDistance(p, rect: r) <= 0
    case .path(let points): return MaskMath.pathDistance(p, vertices: MaskMath.flatten(points)) <= 0
    case .face: return false
    case .color: return false
    }
  }

  /// nil outside `pictureRect`. Masks are searched LAST first (top-most wins); inside one mask the class order is
  /// point/in/out > rotate > feather > corner > edge > body; within a class the nearest handle (ties → the frozen order).
  public static func hit(_ masks: [EffectMask], mapping: MaskViewMapping, point: CGPoint) -> MaskHit? {
    guard mapping.pictureRect.contains(point) else { return nil }
    for mask in masks.reversed() {
      var best: (rank: Int, distance: CGFloat, handle: MaskHandle)?
      for (handle, at) in handlePoints(mask, mapping: mapping) {
        let d = hypot(at.x - point.x, at.y - point.y)
        guard d <= handleRadius else { continue }
        let r = rank(handle)
        if let b = best, (b.rank, b.distance) <= (r, d) { continue }
        best = (r, d, handle)
      }
      if let best { return MaskHit(maskID: mask.id, handle: best.handle) }
      if let p = mapping.plane(point), inside(mask, planePoint: p) { return MaskHit(maskID: mask.id, handle: .body) }
    }
    return nil
  }

  /// The cubic of segment `i` (point i → point (i+1) mod n) in plane px: P0, P0 + out, P1 + in, P1.
  static func controls(_ points: [BezierPoint], segment i: Int) -> [CGPoint] {
    let a = points[i], b = points[(i + 1) % points.count]
    return [CGPoint(x: a.x, y: a.y), CGPoint(x: a.x + a.outX, y: a.y + a.outY), CGPoint(x: b.x + b.inX, y: b.y + b.inY), CGPoint(x: b.x, y: b.y)]
  }
  static func bezier(_ c: [CGPoint], _ t: Double) -> CGPoint {
    let u = 1 - t
    let w = [u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t]
    return CGPoint(x: w[0] * c[0].x + w[1] * c[1].x + w[2] * c[2].x + w[3] * c[3].x, y: w[0] * c[0].y + w[1] * c[1].y + w[2] * c[2].y + w[3] * c[3].y)
  }
  static func derivative(_ c: [CGPoint], _ t: Double) -> CGPoint {
    let u = 1 - t
    let a = 3 * u * u, b = 6 * u * t, d = 3 * t * t
    return CGPoint(x: a * (c[1].x - c[0].x) + b * (c[2].x - c[1].x) + d * (c[3].x - c[2].x),
      y: a * (c[1].y - c[0].y) + b * (c[2].y - c[1].y) + d * (c[3].y - c[2].y))
  }
  static func second(_ c: [CGPoint], _ t: Double) -> CGPoint {
    let u = 1 - t
    return CGPoint(x: 6 * u * (c[2].x - 2 * c[1].x + c[0].x) + 6 * t * (c[3].x - 2 * c[2].x + c[1].x),
      y: 6 * u * (c[2].y - 2 * c[1].y + c[0].y) + 6 * t * (c[3].y - 2 * c[2].y + c[1].y))
  }
  /// Nearest parameter on one view-space cubic: dense sample at k/1024, then Newton on (B − p)·B′ = 0 inside the
  /// sample's bracket, golden-section fallback; |Δt| ≤ 1e-12.
  static func nearest(_ c: [CGPoint], to p: CGPoint) -> (t: Double, distance: Double) {
    func d2(_ t: Double) -> Double { let b = bezier(c, t); return (b.x - p.x) * (b.x - p.x) + (b.y - p.y) * (b.y - p.y) }
    var bestK = 0, bestD = Double.infinity
    for k in 0...1024 { let v = d2(Double(k) / 1024); if v < bestD { bestD = v; bestK = k } }
    let lo = max(0, Double(bestK - 1) / 1024), hi = min(1, Double(bestK + 1) / 1024)
    var t = Double(bestK) / 1024, ok = true
    for _ in 0..<100 {
      let b = bezier(c, t), d1 = derivative(c, t), dd = second(c, t)
      let g = (b.x - p.x) * d1.x + (b.y - p.y) * d1.y
      let gp = d1.x * d1.x + d1.y * d1.y + (b.x - p.x) * dd.x + (b.y - p.y) * dd.y
      guard gp > 0, gp.isFinite else { ok = false; break }
      let next = min(hi, max(lo, t - g / gp))
      let step = abs(next - t); t = next
      if step <= 1e-12 { break }
    }
    if !ok || d2(t) > bestD {
      var a = lo, b = hi
      let phi = (sqrt(5.0) - 1) / 2
      var x1 = b - phi * (b - a), x2 = a + phi * (b - a)
      var f1 = d2(x1), f2 = d2(x2)
      while b - a > 1e-12 {
        if f1 <= f2 { b = x2; x2 = x1; f2 = f1; x1 = b - phi * (b - a); f1 = d2(x1) }
        else { a = x1; x1 = x2; f1 = f2; x2 = a + phi * (b - a); f2 = d2(x2) }
      }
      t = (a + b) / 2
      if d2(t) > bestD { t = Double(bestK) / 1024 }
    }
    return (t, sqrt(d2(t)))
  }

  /// Path masks only: the segment nearest `point` (view px) and its nearest t; nil when farther than `handleRadius`
  /// or when `hit` answers a point/in/out handle there (handles win).
  public static func segment(_ mask: EffectMask, mapping: MaskViewMapping, point: CGPoint) -> MaskSegmentHit? {
    guard case .path(let points) = mask.shape, points.count >= 2 else { return nil }
    if let h = hit([mask], mapping: mapping, point: point) {
      switch h.handle { case .point, .inHandle, .outHandle: return nil; default: break }
    }
    var best: (Int, Double, Double)?
    for i in points.indices {
      let c = controls(points, segment: i).map { mapping.view($0) }
      let n = nearest(c, to: point)
      if best == nil || n.distance < best!.2 { best = (i, n.t, n.distance) }
    }
    guard let best, best.2 <= Double(handleRadius) else { return nil }
    return MaskSegmentHit(maskID: mask.id, segment: best.0, t: best.1)
  }

  /// The de Casteljau split of segment `segment` at `t` (plane px): the new point = B(t) with its in/out = the split's
  /// inner control points minus B(t); point i's out and point i+1's in = the split's outer control points (relative);
  /// every other point untouched. The new point goes right after point i.
  public static func inserting(_ points: [BezierPoint], segment: Int, t: Double) -> [BezierPoint] {
    guard points.count >= 2, points.indices.contains(segment) else { return points }
    let c = controls(points, segment: segment)
    func lerp(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t) }
    let q0 = lerp(c[0], c[1]), q1 = lerp(c[1], c[2]), q2 = lerp(c[2], c[3])
    let r0 = lerp(q0, q1), r1 = lerp(q1, q2), s = lerp(r0, r1)
    var out = points
    let next = (segment + 1) % points.count
    out[segment].outX = Double(q0.x - c[0].x); out[segment].outY = Double(q0.y - c[0].y)
    out[next].inX = Double(q2.x - c[3].x); out[next].inY = Double(q2.y - c[3].y)
    let inserted = BezierPoint(x: Double(s.x), y: Double(s.y), inX: Double(r0.x - s.x), inY: Double(r0.y - s.y), outX: Double(r1.x - s.x), outY: Double(r1.y - s.y))
    out.insert(inserted, at: segment + 1)
    return out
  }
}
