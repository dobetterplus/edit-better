import Foundation
import CoreGraphics

/// Double-precision, bounded image oracle. Geometry uses the shared face polygons;
/// the pixel calculation is independent of the Metal implementation.
public struct FaceMathInputs {
  public let context: FaceFrameContext
  public let keyPicture: KeyerMath.Image?
  public init(context: FaceFrameContext, keyPicture: KeyerMath.Image? = nil) {
    self.context=context;self.keyPicture=keyPicture
  }
}

public enum FaceMath {
  public static func smoothstep(_ low: Double,_ high: Double,_ value: Double) -> Double {
    guard low.isFinite,high.isFinite,value.isFinite else { return 0 }
    if high <= low { return value >= high ? 1 : 0 }
    let t=min(1,max(0,(value-low)/(high-low)))
    return t*t*(3-2*t)
  }
  public static func colorTest(region: FaceRegionKind,frame: FaceFrame,rgb: ColorMath.RGB) -> Double {
    let y=0.2126*rgb.x+0.7152*rgb.y+0.0722*rgb.z
    let cb=(rgb.z-y)/1.8556,cr=(rgb.x-y)/1.5748
    switch region {
    case .skin:
      guard frame.skinLow.count == 3,frame.skinHigh.count == 3 else { return 0 }
      return zip([y,cb,cr],0..<3).reduce(1.0) { q,pair in
        let (value,k)=pair,lo=frame.skinLow[k],hi=frame.skinHigh[k]
        let delta=(k == 1 ? 0.5 : 0.25)*(hi-lo),softness=0.5*delta
        guard delta > 0 else { return 0 }
        return q*smoothstep(lo-delta-softness/2,lo-delta+softness/2,value)
          * (1-smoothstep(hi+delta-softness/2,hi+delta+softness/2,value))
      }
    default:return 1
    }
  }
  /// Removes unavailable contributors before combine/Outside/Invert. The original
  /// context stays untouched, so a live uncovered target still reports pending.
  static func effectiveMasks(_ set: MaskSet?,context: FaceFrameContext?) -> [EffectMask] {
    (set?.masks ?? []).filter { mask in
      guard mask.enabled else { return false }
      guard case .face(let params)=mask.shape else { return true }
      guard let context else { return false } // low-level sampling/overlay only
      if case .missing(let reason)=context.lookup(params.target),reason == FaceMissingReason.otherMedia.rawValue {return false}
      if params.region.modelOnly {return FinalCutTeeth.available}
      if params.region == .eyes && FinalCutTeeth.available {return true}
      if case .found=context.lookup(params.target) { return true }
      return false
    }
  }
  static func effectiveEntry(_ source: Effect,context: FaceFrameContext) -> Effect? {
    var entry=source
    // SELFTEST HOOK: FCPL-FALLBACK's named failure — silently substitute legacy Skin for All Skin.
    if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_FCPL"] == "fallback" {
      let masks=entry.masks?.masks ?? []
      entry.masks?.masks=masks.map {mask in
        var mask=mask
        if case .face(var p)=mask.shape,p.region == .allSkin {p.region = .skin;mask.shape = .face(p)}
        return mask
      }
    }
    guard entry.masks?.masks.contains(where:{ $0.enabled }) == true else { return entry }
    let masks=effectiveMasks(entry.masks,context:context)
    guard !masks.isEmpty else { return nil }
    var effective=entry;effective.masks?.masks=masks
    return effective
  }
  static func polygons(region: FaceRegionKind,frame: FaceFrame,coordinateScale: Double) throws -> [FacePolygon] {
    let polygons=FaceRegions.polygons(region,frame:frame)
    guard polygons.allSatisfy({ p in
      p.gate.isFinite && p.gate >= 0 && p.gate <= 1 &&
      ([p.outer]+p.holes).allSatisfy { a in a.allSatisfy { $0.x.isFinite && $0.y.isFinite } }
    }),polygons.reduce(0,{ $0+$1.outer.count+$1.holes.reduce(0,{ $0+$1.count }) }) <= 128 else {
      throw EditError.invalid("face polygon exceeds 128 finite vertices")
    }
    return polygons.map { p in
      func scaled(_ a: [FacePoint]) -> [FacePoint] { a.map { .init(x:$0.x*coordinateScale,y:$0.y*coordinateScale) } }
      return .init(outer:scaled(p.outer),holes:p.holes.map(scaled),gate:p.gate)
    }
  }
  /// Bounded CPU twin for a model region. Input alpha is never thresholded; the same
  /// hard face limit precedes the existing morphology and Gaussian controls.
  public static func modelRaster(params: FaceMaskParams,layers: FinalCutLayers,frame: FaceFrame?,
    width: Int,height: Int,plane: CGSize? = nil,origin: CGPoint = .zero,spatialScale: Double=1) throws -> [Double] {
    guard params.region.usesAutoMask,width > 0,height > 0,width <= 512,height <= 512,
      spatialScale.isFinite,spatialScale > 0,params.shrinkExpand.isFinite,
      params.erode.isFinite,params.erode >= 0,params.blur.isFinite,params.blur >= 0 else {throw EditError.invalid("face_oracle_image")}
    let size=plane ?? CGSize(width:width,height:height),bitmap=layers.bitmap(params.region).map {FinalCutTeeth.placed($0,size:size)}
    let fence=FaceRegions.modelFence(params.region,frame:frame,plane:size)?.map(\.cgPoint)
    var values=[Double](repeating:0,count:width*height)
    if let fence,fence.count < 3 {return values}
    for y in 0..<height {for x in 0..<width {
      let p=CGPoint(x:origin.x+Double(x)+0.5,y:origin.y+Double(y)+0.5)
      var value=bitmap?.sample(x:p.x,y:p.y) ?? 0
      if params.region == .background {value=1-value}
      if let fence,MaskMath.pathDistance(p,vertices:fence) > 0 {value=0}
      values[y*width+x]=value
    }}
    for (value,maximum) in [(params.shrinkExpand,params.shrinkExpand >= 0),(-params.erode,false)] {
      let radius=Int((abs(value)*spatialScale).rounded())
      if radius > 0 {values=TeethTracker.morphology(values.map(Float.init),width:width,height:height,radius:radius,maximum:maximum).map(Double.init)}
    }
    return try KeyerMath.gaussian(values,width:width,height:height,sigma:params.blur*spatialScale)
  }
  public static func raster(region: FaceRegionKind,params: FaceMaskParams,frame: FaceFrame,
    width: Int,height: Int,origin: CGPoint = .zero,spatialScale: Double = 1,
    keyPicture: KeyerMath.Image? = nil) throws -> [Double] {
    try raster(region:region,params:params,frame:frame,width:width,height:height,origin:origin,
      coordinateScale:spatialScale,controlScale:spatialScale,keyPicture:keyPicture)
  }
  static func raster(region: FaceRegionKind,params: FaceMaskParams,frame: FaceFrame,
    width: Int,height: Int,origin: CGPoint,coordinateScale: Double,controlScale: Double,
    keyPicture: KeyerMath.Image?) throws -> [Double] {
    guard width > 0,height > 0,(region == .teeth || (width <= 512 && height <= 512)),
      coordinateScale.isFinite,coordinateScale > 0,controlScale.isFinite,controlScale > 0,
      params.shrinkExpand.isFinite,params.erode.isFinite,params.erode >= 0,
      params.blur.isFinite,params.blur >= 0 else { throw EditError.invalid("face_oracle_image") }
    if region == .teeth {
      var values=[Double](repeating:0,count:width*height)
      guard let t=frame.teeth,let bitmap=t.bitmap,t.gain > 0 else { return values }
      let fence=TeethTracker.fence(frame).map { CGPoint(x:$0.x*coordinateScale,y:$0.y*coordinateScale) }
      for y in 0..<height { for x in 0..<width { values[y*width+x]=bitmap.sample(x:(origin.x+Double(x)+0.5)/coordinateScale,y:(origin.y+Double(y)+0.5)/coordinateScale)*t.gain*frame.faceGate } }
      func filter(_ a: [Double],_ radius: Int,_ maximum: Bool) -> [Double] { TeethTracker.morphology(a.map(Float.init),width:width,height:height,radius:radius,maximum:maximum).map(Double.init) }
      let growth=Int((abs(params.shrinkExpand)*controlScale).rounded()),erosion=Int((params.erode*controlScale).rounded())
      values=filter(values,growth,params.shrinkExpand >= 0);values=filter(values,erosion,false)
      values=try teethGaussian(values,width:width,height:height,sigma:params.blur*controlScale)
      if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_TEETH_NOFENCE"] == "1" {return values}
      for y in 0..<height { for x in 0..<width where MaskMath.pathDistance(CGPoint(x:origin.x+Double(x)+0.5,y:origin.y+Double(y)+0.5),vertices:fence) > 0 { values[y*width+x]=0 } }
      return values
    }
    let polygons=try polygons(region:region,frame:frame,coordinateScale:coordinateScale)
    let feather=max(0.003*FaceRegions.height(frame)*coordinateScale,1)+2*params.erode*controlScale
    let prepared=polygons.map { p in
      (outer:p.outer.map(\.cgPoint),holes:p.holes.map { $0.map(\.cgPoint) },gate:p.gate)
    }
    var values=[Double](repeating:0,count:width*height)
    for y in 0..<height { for x in 0..<width {
      let point=CGPoint(x:origin.x+Double(x)+0.5,y:origin.y+Double(y)+0.5)
      for p in prepared where p.outer.count >= 3 && p.gate > 0 {
        var distance=MaskMath.pathDistance(point,vertices:p.outer)
        for hole in p.holes { distance=max(distance,-MaskMath.pathDistance(point,vertices:hole)) }
        let t=min(1,max(0,0.5-(distance-params.shrinkExpand*controlScale)/feather))
        values[y*width+x]=max(values[y*width+x],t*t*(3-2*t)*p.gate)
      }
    } }
    values=try KeyerMath.gaussian(values,width:width,height:height,sigma:params.blur*controlScale)
    if params.colorTest && region == .skin {
      guard let picture=keyPicture,picture.width == width,picture.height == height else {
        throw EditError.invalid("face analysis key picture missing")
      }
      for i in values.indices {
        let p=picture.pixels[i],rgb=p.w > 0 ? ColorMath.RGB(p.x,p.y,p.z)/p.w : .zero
        values[i] *= colorTest(region:region,frame:frame,rgb:rgb)
      }
    }
    return values
  }
  /// Native teeth reference crops reuse the existing <=512 Gaussian in tiles
  /// with its full kernel halo. Only the bounded oracle call is tiled.
  private static func teethGaussian(_ values: [Double],width: Int,height: Int,sigma: Double) throws -> [Double] {
    let radius=try KeyerMath.gaussianTaps(sigma:sigma).count/2
    if radius == 0 {return values}
    if width <= 512 && height <= 512 {return try KeyerMath.gaussian(values,width:width,height:height,sigma:sigma)}
    let step=512-2*radius
    guard step > 0 else {throw EditError.invalid("face_oracle_gaussian_radius")}
    var output=values
    for y in stride(from:0,to:height,by:step) {for x in stride(from:0,to:width,by:step) {
      let right=min(width,x+step),bottom=min(height,y+step),left=max(0,x-radius),top=max(0,y-radius)
      let tw=min(width,right+radius)-left,th=min(height,bottom+radius)-top
      let tile=(0..<th).flatMap {Array(values[((top+$0)*width+left)..<((top+$0)*width+left+tw)])}
      let blurred=try KeyerMath.gaussian(tile,width:tw,height:th,sigma:sigma)
      for row in y..<bottom {output.replaceSubrange((row*width+x)..<(row*width+right),with:blurred[((row-top)*tw+x-left)..<((row-top)*tw+right-left)])}
    }}
    return output
  }
  public static func smooth(_ image: KeyerMath.Image,params: SkinSmoothParams,mSkin: [Double],
    hf: Double,spatialScale: Double,logDomain: Bool) throws -> KeyerMath.Image {
    guard image.width <= 512,image.height <= 512,mSkin.count == image.pixels.count,
      hf.isFinite,hf > 0,spatialScale.isFinite,spatialScale > 0,
      [params.amount,params.mix,params.detail,params.edge].allSatisfy(\.isFinite),params.detail >= 0 else {
      throw EditError.invalid("smooth_oracle_image")
    }
    guard params.amount != 0,params.mix != 0 else { return image }
    let rho=params.detail/100*hf
    guard rho.isFinite,rho <= 4095 else { throw EditError.invalid("smooth_oracle_radius") }
    let radius=max(1,Int(rho.rounded())),epsilon=pow(params.edge/100,2)
    func box(_ values: [Double]) -> [Double] {
      var horizontal=values,vertical=values
      for y in 0..<image.height { for x in 0..<image.width {
        var sum=0.0
        for d in -radius...radius { sum += values[y*image.width+min(image.width-1,max(0,x+d))] }
        horizontal[y*image.width+x]=sum/Double(2*radius+1)
      } }
      for y in 0..<image.height { for x in 0..<image.width {
        var sum=0.0
        for d in -radius...radius { sum += horizontal[min(image.height-1,max(0,y+d))*image.width+x] }
        vertical[y*image.width+x]=sum/Double(2*radius+1)
      } }
      return vertical
    }
    let straight=image.pixels.map { p -> ColorMath.RGB in
      let rgb=p.w > 0 ? ColorMath.RGB(p.x,p.y,p.z)/p.w : .zero
      return logDomain ? ColorMath.sd01Encode(rgb) : rgb
    }
    let luma=straight.map { 0.2126*$0.x+0.7152*$0.y+0.0722*$0.z }
    let mean=box(luma),square=box(luma.map { $0*$0 })
    let a=mean.indices.map { i -> Double in
      let v=max(0,square[i]-mean[i]*mean[i]);return v+epsilon > 0 ? v/(v+epsilon) : 0
    }
    let ma=box(a),mb=box(mean.indices.map { (1-a[$0])*mean[$0] })
    var output=image
    for i in output.pixels.indices {
      let weight=params.mix/100*params.amount/100*mSkin[i]
      if weight == 0 { continue }
      let delta=weight*(ma[i]*luma[i]+mb[i]-luma[i])
      if delta == 0 { continue }
      let x=straight[i]+ColorMath.RGB(repeating:delta),rgb=logDomain ? ColorMath.sd01Decode(x) : x,alpha=image.pixels[i].w
      output.pixels[i]=SIMD4(rgb.x*alpha,rgb.y*alpha,rgb.z*alpha,alpha)
    }
    return output
  }

  /// One conversion from persistent full-plane spot data to output-plane pixels.
  /// The tuple's angle includes the persistent reference rotation; offset stays
  /// in face units until this conversion (including independent x/y scales).
  public static func healOffset(_ offset: [Double]?,radius: Double,angle: Double,
    axisScale: SIMD2<Double> = SIMD2(1,1)) throws -> SIMD2<Double>? {
    guard let offset else { return nil }
    guard offset.count == 2,offset.allSatisfy(\.isFinite),radius.isFinite,angle.isFinite,
      axisScale.x.isFinite,axisScale.y.isFinite,axisScale.x > 0,axisScale.y > 0 else {
      throw EditError.invalid("invalid heal source offset")
    }
    let c=cos(angle),s=sin(angle)
    return SIMD2((radius*(c*offset[0]-s*offset[1])*axisScale.x).rounded(.toNearestOrAwayFromZero),
      (radius*(s*offset[0]+c*offset[1])*axisScale.y).rounded(.toNearestOrAwayFromZero))
  }
  static func healSpots(_ effect: Effect,context: FaceFrameContext) throws -> [(HealSpot,SpotTrackFrame,offset:[Double]?)] {
    guard case .heal(let params)=effect.payload else { return [] }
    var result=[(HealSpot,SpotTrackFrame,offset:[Double]?)]()
    for spot in params.spots where spot.enabled {
      switch context.resources.spotFrame(itemID:context.itemID,effectID:effect.id,spotID:spot.id,at:context.time) {
      case .missing:continue
      case .uncovered:throw EditError.invalid("analysis_incomplete: heal spot not covered")
      case .found(var frame,let header):
        guard let header else { throw EditError.invalid("analysis_incomplete: heal spot header absent") }
        if frame.state == .hidden || frame.gate == 0 { continue }
        frame.angle += header.referenceRotation
        let offset=spot.sourceOffset ?? header.offset.map { [$0.x,$0.y] }
        result.append((spot,frame,offset))
      }
    }
    return result
  }
  static func protectPolygons(_ frame: FaceFrame) throws -> [FacePolygon] {
    let regions=[frame.landmarks.innerLips+frame.landmarks.outerLips,frame.landmarks.leftEye,frame.landmarks.rightEye]
    guard regions.allSatisfy({ $0.allSatisfy { $0.x.isFinite && $0.y.isFinite } }),
      FaceRegions.height(frame).isFinite,FaceRegions.height(frame) > 0 else { throw EditError.invalid("invalid heal protection geometry") }
    return regions.map { FacePolygon(outer:FaceRegions.hull($0)) }.filter { $0.outer.count >= 3 }
  }
  public static func protect(frame: FaceFrame,width: Int,height: Int,origin: CGPoint = .zero,
    spatialScale: Double = 1) throws -> [Double] {
    guard width > 0,height > 0,width <= 512,height <= 512,spatialScale.isFinite,spatialScale > 0 else {
      throw EditError.invalid("heal_protect_image")
    }
    let polygons=try protectPolygons(frame).map { $0.outer.map(\.cgPoint) }
    let feather=max(1,0.003*FaceRegions.height(frame)),plateau=2*spatialScale
    var result=[Double](repeating:0,count:width*height)
    for y in 0..<height { for x in 0..<width {
      let point=CGPoint(x:origin.x+Double(x)+0.5,y:origin.y+Double(y)+0.5)
      for polygon in polygons {
        let d=MaskMath.pathDistance(point,vertices:polygon)
        result[y*width+x]=max(result[y*width+x],min(1,max(0,(plateau+feather-d)/feather)))
      }
    } }
    return result
  }
  public static func heal(_ image: KeyerMath.Image,params: HealParams,
    spots: [(HealSpot,SpotTrackFrame,offset:[Double]?)],protect: [Double],spatialScale: Double = 1,
    axisScale: SIMD2<Double> = SIMD2(1,1),logDomain: Bool,origin: CGPoint = .zero,
    plane: CGSize? = nil,blurModeThresholdForChecks: Double = 512) throws -> KeyerMath.Image {
    guard image.width > 0,image.height > 0,image.width <= 512,image.height <= 512,
      protect.count == image.pixels.count,spatialScale.isFinite,spatialScale > 0,
      [axisScale.x,axisScale.y,params.strength,params.mix].allSatisfy(\.isFinite),axisScale.x > 0,axisScale.y > 0 else {
      throw EditError.invalid("heal_oracle_image")
    }
    guard params.strength != 0,params.mix != 0 else { return image }
    let width=image.width,height=image.height,n=width*height
    func gaussian(_ values: [SIMD4<Double>],sigma: Double) throws -> [SIMD4<Double>] {
      let taps: [Double]
      if sigma <= blurModeThresholdForChecks { taps=try KeyerMath.gaussianTaps(sigma:sigma) }
      else {
        guard sigma.isFinite,sigma <= 16384 else { throw EditError.invalid("heal_oracle_sigma") }
        let r=Int(ceil(3*sigma)),weights=(-r...r).map { exp(-Double($0*$0)/(2*sigma*sigma)) },total=weights.reduce(0,+)
        taps=weights.map { $0/total }
      }
      let radius=taps.count/2
      var a=values,b=values
      for y in 0..<height { for x in 0..<width {
        var sum=SIMD4<Double>.zero
        for k in taps.indices { sum += values[y*width+min(width-1,max(0,x+k-radius))]*taps[k] }
        a[y*width+x]=sum
      } }
      for y in 0..<height { for x in 0..<width {
        var sum=SIMD4<Double>.zero
        for k in taps.indices { sum += a[min(height-1,max(0,y+k-radius))*width+x]*taps[k] }
        b[y*width+x]=sum
      } }
      return b
    }
    var output=image
    for (spot,record,offset) in spots where spot.enabled && record.state != .hidden && record.gate != 0 {
      guard [record.x,record.y,record.radius,record.angle,record.velocityX,record.velocityY,record.gate,spot.feather].allSatisfy(\.isFinite),
        record.radius > 0,spot.feather >= 0 else { throw EditError.invalid("invalid heal track") }
      let maxRadius=max(Double(plane?.width ?? CGFloat(width)),Double(plane?.height ?? CGFloat(height)))/4
      let radius=min(maxRadius,record.radius*spatialScale),cx=record.x*axisScale.x-origin.x,cy=record.y*axisScale.y-origin.y
      let vx=record.velocityX*axisScale.x,vy=record.velocityY*axisScale.y,speed=hypot(vx,vy)
      let ux=speed > 0 ? vx/speed : 1,uy=speed > 0 ? vy/speed : 0,major=radius+0.55*speed
      let dilation=Int((3*spatialScale).rounded(.toNearestOrAwayFromZero))
      func ellipse(_ x: Double,_ y: Double) -> Bool {
        let dx=x-cx,dy=y-cy
        let along=dx*ux+dy*uy,across = -dx*uy+dy*ux
        let r2=radius*radius,m2=major*major
        return along*along*r2+across*across*m2 <= m2*r2
      }
      var e=[Bool](repeating:false,count:n),hole=e
      for y in 0..<height { for x in 0..<width {
        let i=y*width+x;e[i]=ellipse(Double(x)+0.5,Double(y)+0.5)
        // The frozen AK-H definition is a square dilation, not an enlarged ellipse.
        outer:for dy in -dilation...dilation { for dx in -dilation...dilation {
          if ellipse(Double(x+dx)+0.5,Double(y+dy)+0.5) { hole[i]=true;break outer }
        } }
      } }
      let straight=output.pixels.map { p -> SIMD4<Double> in
        var rgb=p.w > 0 ? ColorMath.RGB(p.x,p.y,p.z)/p.w : .zero
        if logDomain { rgb=ColorMath.sd01Encode(rgb) }
        return SIMD4(rgb.x,rgb.y,rgb.z,1)
      }
      let packed=straight.indices.map { hole[$0] ? SIMD4<Double>.zero : straight[$0] }
      let blurred=try gaussian(packed,sigma:radius)
      let fill=straight.indices.map { i -> SIMD4<Double> in
        guard hole[i],blurred[i].w > 0 else { return straight[i] }
        return SIMD4(blurred[i].x/blurred[i].w,blurred[i].y/blurred[i].w,blurred[i].z/blurred[i].w,1)
      }
      let gf=try gaussian(fill,sigma:radius/4)
      let o=try healOffset(offset,radius:radius/spatialScale,angle:record.angle,axisScale:axisScale)
      let gx=try o.map { _ in try gaussian(straight,sigma:radius/4) }
      let alpha=try gaussian(e.map { SIMD4<Double>(repeating:$0 ? 1 : 0) },sigma:radius/5+spot.feather*spatialScale)
      for y in 0..<height { for x in 0..<width {
        let i=y*width+x,weight=params.mix/100*params.strength/100*record.gate*(1-protect[i])*min(1,max(0,1.25*alpha[i].x))
        if weight == 0 { continue }
        var replacement=gf[i]
        if let o,let gx {
          let j=min(height-1,max(0,y+Int(o.y)))*width+min(width-1,max(0,x+Int(o.x)))
          replacement += straight[j]-gx[j]
        }
        let value=straight[i]+weight*(replacement-straight[i])
        let rgb=logDomain ? ColorMath.sd01Decode(ColorMath.RGB(value.x,value.y,value.z)) : ColorMath.RGB(value.x,value.y,value.z)
        let a=output.pixels[i].w;output.pixels[i]=SIMD4(rgb.x*a,rgb.y*a,rgb.z*a,a)
      } }
    }
    return output
  }

}
