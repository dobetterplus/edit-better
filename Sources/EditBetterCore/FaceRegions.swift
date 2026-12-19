import Foundation
import CoreGraphics

public struct FacePolygon: Equatable, Sendable {
  public var outer: [FacePoint]
  public var holes: [[FacePoint]]
  public var gate: Double
  public init(outer: [FacePoint],holes: [[FacePoint]]=[],gate: Double=1) { self.outer=outer;self.holes=holes;self.gate=gate }
}
/// Geometry only. Color tests and blur belong to lane 2's pixel oracle.
public enum FaceRegions {

  /// Exact maximum-area axis-aligned rectangle inside a convex polygon.
  /// Boundary functions are affine between vertex heights. On each branch the
  /// area is quadratic; its maximum lies on a domain edge (or a flat ridge).
  public static func largestInscribedBox(inConvexPolygon input: [FacePoint]) -> CGRect {
    let p=hull(open(input))
    guard p.count >= 3,p.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return .zero }
    let ys=Array(Set(p.map(\.y))).sorted()
    struct Line { var m,b: Double;func at(_ y: Double) -> Double { m*y+b } }
    struct Band { var low,high: Double;var left,right: Line }
    var bands=[Band]()
    for i in 0..<(ys.count-1) {
      let middle=(ys[i]+ys[i+1])/2
      var lines=[Line]()
      for j in p.indices {
        let a=p[j],b=p[(j+1)%p.count]
        if a.y != b.y,middle > min(a.y,b.y),middle < max(a.y,b.y) {
          let m=(b.x-a.x)/(b.y-a.y);lines.append(.init(m:m,b:a.x-m*a.y))
        }
      }
      lines.sort { $0.at(middle) < $1.at(middle) }
      guard let l=lines.first,let r=lines.last else { continue }
      bands.append(.init(low:ys[i],high:ys[i+1],left:l,right:r))
    }
    struct Constraint { var x,y,c: Double;func at(_ p: FacePoint) -> Double { x*p.x+y*p.y+c } }
    func clip(_ polygon: [FacePoint],by line: Constraint) -> [FacePoint] {
      guard !polygon.isEmpty else { return [] }
      var result=[FacePoint]()
      for i in polygon.indices {
        let a=polygon[i],b=polygon[(i+1)%polygon.count],fa=line.at(a),fb=line.at(b)
        if fa >= 0 { result.append(a) }
        if (fa >= 0) != (fb >= 0) {
          let t=fa/(fa-fb);result.append(.init(x:a.x+t*(b.x-a.x),y:a.y+t*(b.y-a.y)))
        }
      }
      return result
    }
    var best=CGRect.zero,bestArea=0.0
    for i in bands.indices { for j in bands.indices where j >= i {
      let lower=bands[i],upper=bands[j]
      for chooseLeft in 0...1 { for chooseRight in 0...1 {
        // The variable x is y0 and y is y1.
        let left0=Constraint(x:lower.left.m,y:0,c:lower.left.b),left1=Constraint(x:0,y:upper.left.m,c:upper.left.b)
        let right0=Constraint(x:lower.right.m,y:0,c:lower.right.b),right1=Constraint(x:0,y:upper.right.m,c:upper.right.b)
        let left=chooseLeft == 0 ? left0 : left1,otherLeft=chooseLeft == 0 ? left1 : left0
        let right=chooseRight == 0 ? right0 : right1,otherRight=chooseRight == 0 ? right1 : right0
        let width=Constraint(x:right.x-left.x,y:right.y-left.y,c:right.c-left.c)
        let constraints=[
          Constraint(x:-1,y:1,c:0),width,
          Constraint(x:left.x-otherLeft.x,y:left.y-otherLeft.y,c:left.c-otherLeft.c),
          Constraint(x:otherRight.x-right.x,y:otherRight.y-right.y,c:otherRight.c-right.c)]
        var domain=[FacePoint(x:lower.low,y:upper.low),.init(x:lower.high,y:upper.low),.init(x:lower.high,y:upper.high),.init(x:lower.low,y:upper.high)]
        for c in constraints { domain=clip(domain,by:c) }
        guard !domain.isEmpty else { continue }
        func consider(_ v: FacePoint) {
          let w=max(0,width.at(v)),h=max(0,v.y-v.x),area=w*h
          if area > bestArea { bestArea=area;best=CGRect(x:left.at(v),y:v.x,width:w,height:h) }
        }
        for k in domain.indices {
          let a=domain[k],b=domain[(k+1)%domain.count],dx=b.x-a.x,dy=b.y-a.y
          consider(a)
          let w=width.at(a),dw=width.x*dx+width.y*dy,h=a.y-a.x,dh=dy-dx
          let quadratic=dw*dh
          if quadratic < 0 {
            let t = -(w*dh+dw*h)/(2*quadratic)
            if t > 0,t < 1 { consider(.init(x:a.x+t*dx,y:a.y+t*dy)) }
          }
        }
      }}
    }}
    return best
  }

  private static func open(_ p: [FacePoint]) -> [FacePoint] { p.count > 1 && p.first == p.last ? Array(p.dropLast()) : p }
  public static func closed(_ p: [FacePoint]) -> [FacePoint] { guard let first=p.first else { return [] };return p.last == first ? p : p+[first] }
  private static func cross(_ a: FacePoint,_ b: FacePoint) -> Double { a.x*b.y-a.y*b.x }
  private static func sub(_ a: FacePoint,_ b: FacePoint) -> FacePoint { .init(x:a.x-b.x,y:a.y-b.y) }
  public static func offset(_ polygon: [FacePoint],by distance: Double) -> [FacePoint] {
    guard distance != 0 else { return polygon }
    let p=open(polygon);guard p.count >= 3,distance.isFinite,p.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return [] }
    let area=p.indices.reduce(0.0) { $0 + cross(p[$1],p[($1+1)%p.count]) }
    guard abs(area) > 0 else { return [] }
    let orientation=area > 0 ? 1.0 : -1.0
    var result=[FacePoint]()
    for i in p.indices {
      let v=p[i],a=p[(i+p.count-1)%p.count],b=p[(i+1)%p.count],u=sub(v,a),w=sub(b,v)
      let lu=hypot(u.x,u.y),lw=hypot(w.x,w.y)
      guard lu > 0,lw > 0 else { continue }
      let n1=FacePoint(x:orientation*u.y/lu,y:-orientation*u.x/lu),n2=FacePoint(x:orientation*w.y/lw,y:-orientation*w.x/lw)
      let e1=FacePoint(x:v.x+distance*n1.x,y:v.y+distance*n1.y),e2=FacePoint(x:v.x+distance*n2.x,y:v.y+distance*n2.y)
      let den=cross(u,w)
      if abs(den) <= 1e-14*lu*lw { result.append(e1);continue }
      let t=cross(sub(e2,e1),w)/den
      let intersection=FacePoint(x:e1.x+t*u.x,y:e1.y+t*u.y)
      let ratio=hypot(intersection.x-v.x,intersection.y-v.y)/abs(distance)
      // CoreGraphics miter limit 2: separated offset edges bevel; crossing edges intersect.
      if den*orientation*distance > 0 && ratio > 2 { result.append(e1);result.append(e2) }
      else { result.append(intersection) }
    }
    return polygon.first == polygon.last ? closed(result) : result
  }
  public static func hull(_ points: [FacePoint]) -> [FacePoint] {
    let p=Array(Set(points)).sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
    guard p.count > 2 else { return p }
    func half(_ values: [FacePoint]) -> [FacePoint] {
      var h=[FacePoint]()
      for p in values { while h.count >= 2 && cross(sub(h.last!,h[h.count-2]),sub(p,h.last!)) <= 0 { h.removeLast() };h.append(p) }
      return h
    }
    return Array(half(p).dropLast())+Array(half(Array(p.reversed())).dropLast())
  }
  /// Where a click counts as "on this face" (lean fix, 11/29/2026). Vision's face box stops around the eyebrows, so
  /// upper-forehead clicks were refused: grow the box up by 0.6x its height and out by 0.15x its width per side.
  /// `box` is [x, y, w, h] in plane px, top-left origin, y down.
  public static func hitBox(_ box: [Double]) -> CGRect? {
    guard box.count == 4 else { return nil }
    return CGRect(x:box[0]-0.15*box[2],y:box[1]-0.6*box[3],width:box[2]*1.3,height:box[3]*1.6)
  }
  public static func height(_ frame: FaceFrame) -> Double {
    let brow=frame.landmarks.leftEyebrow+frame.landmarks.rightEyebrow
    guard !brow.isEmpty,let chin=frame.landmarks.faceContour.max(by:{ $0.y < $1.y }) else { return frame.box.count == 4 ? frame.box[3] : 0 }
    let x=brow.map(\.x).reduce(0,+)/Double(brow.count),y=brow.map(\.y).reduce(0,+)/Double(brow.count)
    return hypot(x-chin.x,y-chin.y)
  }
  private static func foreheadArc(_ frame: FaceFrame) -> [FacePoint] {
    let l=frame.landmarks,brows=hull(l.leftEyebrow+l.rightEyebrow)
    guard !brows.isEmpty,let chin=l.faceContour.max(by:{ $0.y < $1.y }),let first=l.faceContour.first,let last=l.faceContour.last else { return [] }
    let cx=brows.map(\.x).reduce(0,+)/Double(brows.count),cy=brows.map(\.y).reduce(0,+)/Double(brows.count),h=height(frame)
    let length=hypot(cx-chin.x,cy-chin.y);guard length > 0 else { return [] }
    let up=FacePoint(x:(cx-chin.x)/length,y:(cy-chin.y)/length)
    var side=FacePoint(x:-up.y,y:up.x);if side.x < 0 { side = .init(x:-side.x,y:-side.y) }
    func u(_ p: FacePoint) -> Double { (p.x-cx)*side.x+(p.y-cy)*side.y }
    func v(_ p: FacePoint) -> Double { (p.x-cx)*up.x+(p.y-cy)*up.y }
    let low=brows.map(u).min()!,high=brows.map(u).max()!,left=min(u(first),u(last)),right=max(u(first),u(last))
    guard high > low else { return [] }
    let raised=brows.map { p -> FacePoint in
      let horizontal=left+(u(p)-low)/(high-low)*(right-left),vertical=v(p)+0.55*h
      return .init(x:cx+horizontal*side.x+vertical*up.x,y:cy+horizontal*side.y+vertical*up.y)
    }.sorted { u($0) < u($1) }
    var arc=[FacePoint]()
    for point in raised {
      while arc.count >= 2 {
        let a=arc[arc.count-2],b=arc.last!
        let turn=(u(b)-u(a))*(v(point)-v(b))-(v(b)-v(a))*(u(point)-u(b))
        if turn < 0 { break };arc.removeLast()
      }
      arc.append(point)
    }
    return u(first) > u(last) ? arc : Array(arc.reversed())
  }
  public static func forehead(_ frame: FaceFrame) -> [FacePoint] {
    closed(hull(frame.landmarks.leftEyebrow+frame.landmarks.rightEyebrow+foreheadArc(frame)))
  }
  /// The Teeth mask outline (10/13 diag-mask): the mouth opening corner to corner, as E+ drew it (outer-lip corners,
  /// inner-lip tops raised 1.5 pad, bottoms lowered 2.5 pad, pad = 0.22 x inner-lip height), but never more than 60 % of
  /// the way from the inner-lip line to the outer-lip line, so it never leaves the lips. Vision's six innerLips points span
  /// only the middle of the mouth (f7150 200 of 404 px), which left the side teeth and the stained bottom edges outside
  /// every Teeth mask. The colour test (FaceMath.colorTest) keeps lips, gums, tongue and the cavity out.
  /// Measurement outline shared by the planner and region reads; preserve inner-lip pixels.
  @_spi(Checks) public static func teethMeasurementOutline(_ frame: FaceFrame) -> [FacePoint] {
    closed(offset(frame.landmarks.innerLips,by:-0.004*height(frame)))
  }
  public static func polygons(_ region: FaceRegionKind,frame: FaceFrame) -> [FacePolygon] {
    let l=frame.landmarks,h=height(frame),faceGate=frame.faceGate
    func eye(_ p: [FacePoint],_ gate: Double) -> FacePolygon { .init(outer:closed(offset(p,by:0.004*h)),gate:gate*faceGate) }
    switch region {
    case .person,.foreground,.background,.clothing,.allSkin:return [] // No landmark substitute.
    case .teeth:return [.init(outer:closed(offset(l.outerLips,by:0.05*h)),gate:(frame.teeth?.gain ?? 0)*faceGate)]
    // Vision names image-left/right; labels mean the person's own left/right.
    case .leftEye:return [eye(l.rightEye,frame.rightEyeGate)]
    case .rightEye:return [eye(l.leftEye,frame.leftEyeGate)]
    case .eyes:return [eye(l.leftEye,frame.leftEyeGate),eye(l.rightEye,frame.rightEyeGate)]
    case .face,.skin:
      let outer=closed(open(l.faceContour)+foreheadArc(frame))
      if region == .face { return [.init(outer:outer,gate:faceGate)] }
      let nose=l.nose.sorted { $0.y > $1.y },lowest=Array(nose.prefix(max(3,nose.count/3)))
      let holes=[offset(hull(l.leftEye),by:0.012*h),offset(hull(l.rightEye),by:0.012*h),offset(hull(l.leftEyebrow),by:0.008*h),offset(hull(l.rightEyebrow),by:0.008*h),offset(hull(l.outerLips),by:0.006*h),offset(hull(lowest),by:0.004*h)].filter { $0.count >= 3 }.map(closed)
      return [.init(outer:outer,holes:holes,gate:faceGate)]
    }
  }
  /// Hard all-or-nothing limits applied AFTER resizing the model alpha into picture coordinates.
  /// nil means unlimited; [] means this frame has no usable face points.
  public static func modelFence(_ region: FaceRegionKind,frame: FaceFrame?,plane: CGSize) -> [FacePoint]? {
    guard region == .skin || region == .leftEye || region == .rightEye else {return nil}
    guard let frame,frame.faceGate > 0 else {return []}
    if region == .skin {
      guard let outer=polygons(.face,frame:frame).first?.outer,outer.count >= 3 else {return []}
      let center=FacePoint(x:outer.map(\.x).reduce(0,+)/Double(outer.count),y:outer.map(\.y).reduce(0,+)/Double(outer.count))
      return outer.map {.init(x:center.x+($0.x-center.x)*1.15,y:center.y+($0.y-center.y)*1.15)}
    }
    func center(_ p: [FacePoint]) -> FacePoint? {
      guard !p.isEmpty else {return nil}
      return .init(x:p.map(\.x).reduce(0,+)/Double(p.count),y:p.map(\.y).reduce(0,+)/Double(p.count))
    }
    guard let a=center(frame.landmarks.leftEye),let b=center(frame.landmarks.rightEye) else {return []}
    let dx=b.x-a.x,dy=b.y-a.y
    guard hypot(dx,dy) > 0 else {return []}
    let mx=(a.x+b.x)/2,my=(a.y+b.y)/2,sign=region == .leftEye ? 1.0 : -1.0
    func distance(_ p: FacePoint) -> Double {sign*((p.x-mx)*dx+(p.y-my)*dy)}
    let box=[FacePoint(x:0,y:0),.init(x:plane.width,y:0),.init(x:plane.width,y:plane.height),.init(x:0,y:plane.height)]
    var result=[FacePoint]()
    for i in box.indices {
      let p=box[i],q=box[(i+1)%box.count],dp=distance(p),dq=distance(q)
      if dp >= 0 {result.append(p)}
      if (dp >= 0) != (dq >= 0) {let t=dp/(dp-dq);result.append(.init(x:p.x+t*(q.x-p.x),y:p.y+t*(q.y-p.y)))}
    }
    return result
  }
  public static func shapeValue(_ params: FaceMaskParams,lookup: FaceLookup,at point: CGPoint,scale: Double=1) -> Double {
    guard case .found(let frame)=lookup else { return 0 }
    if params.region == .teeth {
      guard let teeth=frame.teeth,let bitmap=teeth.bitmap,teeth.gain > 0 else { return 0 }
      let plane=CGPoint(x:point.x/scale,y:point.y/scale)
      guard MaskMath.pathDistance(plane,vertices:TeethTracker.fence(frame).map(\.cgPoint)) <= 0 else { return 0 }
      return bitmap.sample(x:plane.x,y:plane.y)*teeth.gain*frame.faceGate
    }
    let polygons=polygons(params.region,frame:frame)
    let feather=max(0.003*height(frame)*scale,1)+2*params.erode*scale
    var result=0.0
    for polygon in polygons where polygon.outer.count >= 3 {
      let outer=polygon.outer.map { CGPoint(x:$0.x*scale,y:$0.y*scale) }
      var d=MaskMath.pathDistance(point,vertices:outer)
      for hole in polygon.holes { d=max(d,-MaskMath.pathDistance(point,vertices:hole.map { CGPoint(x:$0.x*scale,y:$0.y*scale) })) }
      let x=min(1,max(0,0.5-(d-params.shrinkExpand*scale)/feather))
      result=max(result,x*x*(3-2*x)*polygon.gate)
    }
    return result
  }
  public static func shapeValue(_ mask: EffectMask,lookup: FaceLookup,at point: CGPoint,scale: Double=1) throws -> Double {
    guard case .face(let p)=mask.shape else { throw EditError.invalid("bad_path: not a face mask") }
    return shapeValue(p,lookup:lookup,at:point,scale:scale)
  }
  public static func isEmpty(_ params: FaceMaskParams,lookup: FaceLookup) -> Bool {
    if params.region.usesAutoMask && FinalCutTeeth.available {return false}
    guard case .found(let frame)=lookup else { return false }
    return polygons(params.region,frame:frame).allSatisfy { $0.gate == 0 || $0.outer.count < 3 }
  }
  public static func measureBox(region: String,frame: FaceFrame) throws -> CGRect {
    let points: [FacePoint]
    switch region {
    case "face": points=polygons(.face,frame:frame).first?.outer ?? []
    case "teeth": points=teethMeasurementOutline(frame)
    case "forehead": points=forehead(frame)
    default: throw EditError.invalid("bad_request: face region")
    }
    guard points.count >= 3 else { throw EditError.invalid("no_face_at_time") }
    let minX=points.map(\.x).min()!,maxX=points.map(\.x).max()!,minY=points.map(\.y).min()!,maxY=points.map(\.y).max()!
    if region != "forehead" { return CGRect(x:minX,y:minY,width:maxX-minX,height:maxY-minY) }
    let best=largestInscribedBox(inConvexPolygon:points)
    guard !best.isEmpty else { throw EditError.invalid("no_face_at_time") };return best
  }
}
extension MaskCombine {
  public static func effectiveMasks(_ entry: Effect,at time: Time,faces: FaceFrameContext) -> [EffectMask] {
    (entry.masks?.masks ?? []).filter { mask in
      guard mask.enabled else { return false }
      if case .face(let p)=mask.shape {
        if case .missing(let reason)=faces.lookup(p.target),reason == FaceMissingReason.otherMedia.rawValue {return false}
        if p.region.modelOnly {return FinalCutTeeth.available}
        if p.region == .eyes && FinalCutTeeth.available {return true}
        if case .missing=faces.lookup(p.target) {return false}
      }
      return true
    }
  }
  public static func provablyZero(_ entry: Effect,at time: Time,faces: FaceFrameContext) -> Bool {
    if case .whitenTeeth(let p)=entry.payload {
      // Normal FCP route: no face record decides; the mask is read from the picture itself.
      if FinalCutTeeth.available { return p.mix == 0 }
      guard p.mix != 0,case .found(let f)=faces.lookup(p.target) else {return true}
      return f.teeth?.bitmap == nil || (f.teeth?.gain ?? 0)*f.faceGate == 0
    }
    let enabled=(entry.masks?.masks ?? []).filter(\.enabled),remaining=effectiveMasks(entry,at:time,faces:faces)
    if !enabled.isEmpty,remaining.isEmpty { return true }
    guard entry.masks?.side == .inside,!remaining.isEmpty,remaining.allSatisfy({ !$0.invert }) else { return false }
    guard remaining.allSatisfy({ if case .face = $0.shape { return true };return false }) else { return false }
    // The first remaining mask acts as Add regardless of its stored combine.
    for (i,mask) in remaining.enumerated() where i == 0 || mask.combine == .add {
      guard case .face(let p)=mask.shape,FaceRegions.isEmpty(p,lookup:faces.lookup(p.target)) else { return false }
    }
    return true
  }
}
