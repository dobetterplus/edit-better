import CoreGraphics
import Foundation

/// MK-02..05. All geometry and coverage calculations stay in Double.
public enum MaskMath {
  public static func local(_ p: CGPoint, rect: MaskRect) -> CGPoint {
    let theta = rect.rotation * .pi / 180
    let dx = Double(p.x) - rect.cx, dy = Double(p.y) - rect.cy
    return CGPoint(x: dx * cos(theta) - dy * sin(theta), y: dx * sin(theta) + dy * cos(theta))
  }
  public static func rectangleDistance(_ p: CGPoint, rect: MaskRect) -> Double {
    let l = local(p, rect: rect)
    let x = abs(Double(l.x)) - rect.halfWidth, y = abs(Double(l.y)) - rect.halfHeight
    return hypot(max(x, 0), max(y, 0)) + min(max(x, y), 0)
  }
  public static func ellipseDistance(_ p: CGPoint, rect: MaskRect) -> Double {
    let l = local(p, rect: rect), x = Double(l.x), y = Double(l.y)
    let r = hypot(x, y)
    guard r > 0 else { return -min(rect.halfWidth, rect.halfHeight) }
    let rho = sqrt((x / rect.halfWidth) * (x / rect.halfWidth) + (y / rect.halfHeight) * (y / rect.halfHeight))
    return r * (1 - 1 / rho)
  }
  public static func flatten(_ points: [BezierPoint]) -> [CGPoint] {
    guard !points.isEmpty else { return [] }
    var vertices: [CGPoint] = []
    vertices.reserveCapacity(points.count * 32)
    for i in points.indices {
      let a = points[i], b = points[(i + 1) % points.count]
      for j in 0..<32 {
        let t = Double(j) / 32, u = 1 - t
        let x = u*u*u*a.x + 3*u*u*t*(a.x+a.outX) + 3*u*t*t*(b.x+b.inX) + t*t*t*b.x
        let y = u*u*u*a.y + 3*u*u*t*(a.y+a.outY) + 3*u*t*t*(b.y+b.inY) + t*t*t*b.y
        vertices.append(CGPoint(x: x, y: y))
      }
    }
    return vertices
  }
  public static func pathDistance(_ p: CGPoint, vertices: [CGPoint]) -> Double {
    guard vertices.count >= 3 else { return .infinity }
    let x = Double(p.x), y = Double(p.y)
    var distance = Double.infinity, winding = 0
    for i in vertices.indices {
      let a = vertices[i], b = vertices[(i + 1) % vertices.count]
      let ax = Double(a.x), ay = Double(a.y), bx = Double(b.x), by = Double(b.y)
      let dx = bx - ax, dy = by - ay, length2 = dx*dx + dy*dy
      let t = length2 > 0 ? min(1, max(0, ((x-ax)*dx + (y-ay)*dy) / length2)) : 0
      distance = min(distance, hypot(x - (ax+t*dx), y - (ay+t*dy)))
      let cross = dx * (y-ay) - (x-ax) * dy
      if ay <= y && by > y && cross > 0 { winding += 1 }
      if ay > y && by <= y && cross < 0 { winding -= 1 }
    }
    return winding == 0 ? distance : -distance
  }
  public static func coverage(distance: Double, feather: Double, scale: Double = 1) -> Double {
    let f = max(feather * scale, 1)
    let t = min(1, max(0, 0.5 - distance / f))
    return t*t*(3 - 2*t)
  }
  /// Point and distance are in render pixels. Geometry is converted once, including Bézier handles.
  public static func value(_ mask: EffectMask, at p: CGPoint, scale: Double = 1) throws -> Double {
    func rect(_ r: MaskRect) -> MaskRect {
      MaskRect(cx: r.cx*scale, cy: r.cy*scale, halfWidth: r.halfWidth*scale, halfHeight: r.halfHeight*scale, rotation: r.rotation)
    }
    let d: Double
    switch mask.shape {
    case .rectangle(let r): d = rectangleDistance(p, rect: rect(r))
    case .ellipse(let r): d = ellipseDistance(p, rect: rect(r))
    case .path(let points):
      let scaled = points.map { BezierPoint(x: $0.x*scale, y: $0.y*scale,
        inX: $0.inX*scale, inY: $0.inY*scale, outX: $0.outX*scale, outY: $0.outY*scale) }
      d = pathDistance(p, vertices: flatten(scaled))
    case .face: throw EditError.invalid(ColorPipeline.faceStubText)
    case .color: throw EditError.invalid("Color Mask is not built; requires WO-09")
    }
    let m = coverage(distance: d, feather: mask.feather, scale: scale)
    return mask.invert ? 1 - m : m
  }
  public static func value(_ set: MaskSet?, at p: CGPoint, scale: Double = 1) throws -> Double {
    let values = try (set?.masks ?? []).filter(\.enabled).map { mask -> (value: Double, enabled: Bool, invert: Bool, combine: MaskCombine) in
      var raw = mask; raw.invert = false
      return (try value(raw, at: p, scale: scale), true, mask.invert, mask.combine)
    }
    return combine(values, side: set?.side ?? .inside)
  }
  public static func combine(_ values: [(value: Double, enabled: Bool, invert: Bool, combine: MaskCombine)], side: MaskSide) -> Double {
    var result: Double?
    for mask in values where mask.enabled {
      let m = mask.invert ? 1-mask.value : mask.value
      guard let old = result else { result=m; continue }
      switch mask.combine { case .add: result=max(old,m); case .subtract: result=min(old,1-m); case .intersect: result=min(old,m) }
    }
    guard let result else { return 1 }
    return side == .outside ? 1-result : result
  }
}

public enum MaskEval {
  /// `tau` is content time: contentStart + (timelineTime - itemStart), never timeline time.
  public static func mask(_ input: EffectMask, at tau: Time) -> EffectMask {
    var result = input
    for track in input.tracks where !track.keys.isEmpty {
      // The validated path table makes this nonthrowing; corrupt input is never rendered.
      try? MaskEdits.setStatic(&result, path: track.path, value: MotionEval.value(track.keys, at: tau))
    }
    if case .path(let points) = result.shape, !input.shapeKeys.isEmpty {
      var evaluated = points
      let paths: [WritableKeyPath<BezierPoint, Double>] = [\.x, \.y, \.inX, \.inY, \.outX, \.outY]
      for i in points.indices {
        for path in paths {
          let keys = input.shapeKeys.map { Keyframe(time: $0.time, value: $0.points[i][keyPath: path], interp: $0.interp) }
          evaluated[i][keyPath: path] = MotionEval.value(keys, at: tau)
        }
      }
      result.shape = .path(evaluated)
    }
    switch result.shape {
    case .rectangle(var r): r.halfWidth = max(0.5, r.halfWidth); r.halfHeight = max(0.5, r.halfHeight); result.shape = .rectangle(r)
    case .ellipse(var r): r.halfWidth = max(0.5, r.halfWidth); r.halfHeight = max(0.5, r.halfHeight); result.shape = .ellipse(r)
    default: break
    }
    result.feather = max(0, result.feather)
    return result
  }
}

public enum PlaneMapping {
  /// `tau` is content time (MK-08). Returned coordinates are top-left, y down canvas pixels.
  public static func toCanvas(_ p: CGPoint, item: TimelineItem, project: Project, at tau: Time) -> CGPoint {
    p.applying(matrix(item: item, project: project, at: tau))
  }
  public static func fromCanvas(_ p: CGPoint, item: TimelineItem, project: Project, at tau: Time) -> CGPoint {
    p.applying(matrix(item: item, project: project, at: tau).inverted())
  }
  private static func matrix(item: TimelineItem, project: Project, at tau: Time) -> CGAffineTransform {
    let canvas = MotionModel.canvas(project.settings)
    let plane = KeyerEdits.plane(item: item, project: project)
    let fitted = MotionModel.fittedPicture(width: Int(plane.width), height: Int(plane.height), canvas: canvas)
    let t = MoveRows.shown(item, project: project, at: tau, picture: fitted)
    let fit = min(Double(canvas.width / plane.width), Double(canvas.height / plane.height))
    // Match FrameRenderer.apply's y-up concatenation, including nonuniform scale before rotation.
    let uprightToFit = CGAffineTransform(a: fit, b: 0, c: 0, d: -fit,
      tx: (canvas.width - plane.width*fit)/2, ty: (canvas.height + plane.height*fit)/2)
    let motion = CGAffineTransform(translationX: -canvas.width/2, y: -canvas.height/2)
      .concatenating(CGAffineTransform(scaleX: t.scaleX, y: t.scaleY))
      .concatenating(CGAffineTransform(rotationAngle: t.rotation * .pi / 180))
      .concatenating(CGAffineTransform(translationX: canvas.width/2 + t.x, y: canvas.height/2 + t.y))
    return uprightToFit.concatenating(motion).concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: canvas.height))
  }
}
