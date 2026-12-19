import CoreGraphics
import Foundation

/// RP-08: Double-precision image oracle. Pixels are premultiplied, row-major,
/// top-left first. Spatial evaluation is deliberately bounded to 512 × 512.
public enum KeyerMath {
  public static var vGamutTo709: ColorMath.Matrix { ColorMath.dwgTo709*ColorMath.vGamutToDWG }
  public struct Image: Equatable, Sendable {
    public let width: Int, height: Int
    public var pixels: [SIMD4<Double>]
    public init(width: Int, height: Int, pixels: [SIMD4<Double>]) throws {
      guard width > 0, height > 0, width <= 512, height <= 512,
        pixels.count == width * height,
        pixels.allSatisfy({ p in (0..<4).allSatisfy { p[$0].isFinite } && p.w >= 0 && p.w <= 1 }) else {
        throw EditError.invalid("keyer_oracle_image: requires finite premultiplied pixels, 1…512 per axis")
      }
      self.width=width; self.height=height; self.pixels=pixels
    }
  }
  public struct Signal: Equatable, Sendable {
    public let luminance: Double
    public let chroma: SIMD2<Double>
    public let distance: Double
    public let matte: Double
  }
  public struct Tap: Equatable, Sendable {
    public let alpha: [Double]
    public let beforeLinear709: [ColorMath.RGB]
    public let afterLinear709: [ColorMath.RGB]
  }
  public struct Render: Sendable {
    public let image: Image
    public let taps: [UUID: Tap]
    public let guardedPixels: Int
  }
  /// AM-1's default. A display-referred alternative must be selected by a
  /// foreman ruling from PROBE-KEYDOMAIN, never silently by the renderer.
  public static func linear709(_ rgb: ColorMath.RGB, domain: KeySourceDomain) -> ColorMath.RGB {
    domain == .sceneLinearDWG ? ColorMath.dwgTo709.applied(rgb) : ColorMath.map(rgb, ColorMath.displayDecode)
  }
  public static func fromLinear709(_ rgb: ColorMath.RGB, domain: KeySourceDomain) -> ColorMath.RGB {
    domain == .sceneLinearDWG ? ColorMath.rec709ToDWG.applied(rgb) : ColorMath.map(rgb, ColorMath.displayEncode)
  }
  public static func straight(_ p: SIMD4<Double>) -> ColorMath.RGB {
    p.w > 0 ? ColorMath.RGB(p.x,p.y,p.z)/p.w : .zero
  }
  public static func chroma(_ rgb: ColorMath.RGB, lumaFloor: Double = 0.01) -> SIMD2<Double> {
    let y=ColorMath.luma(rgb), denominator=max(y,lumaFloor)
    return SIMD2((rgb.z-y)/denominator,(rgb.x-y)/denominator)
  }
  public static func distance(_ n: SIMD2<Double>, key: [Double]) throws -> Double {
    guard key.count == 2, key.allSatisfy(\.isFinite), hypot(key[0],key[1]) >= 0.05 else {
      throw EditError.invalid("key_too_neutral")
    }
    let length=hypot(key[0],key[1]), direction=SIMD2(key[0],key[1])/length
    let projection=n.x*direction.x+n.y*direction.y, perpendicular=n-direction*projection
    return hypot(max(0,length-projection),hypot(perpendicular.x,perpendicular.y))/length
  }
  public static func signal(_ rgb: ColorMath.RGB, params: KeyerParams) throws -> Signal {
    guard let key=params.key else { throw EditError.invalid("keyer_oracle_signal: no sampled key") }
    let n=chroma(rgb,lumaFloor:params.lumaFloor), d=try distance(n,key:key)
    let m=min(1,max(0,(d-params.tolerance/100)/max(params.softness/100,1e-4)))
    return Signal(luminance:ColorMath.luma(rgb),chroma:n,distance:d,matte:m)
  }
  public static func gaussianTaps(sigma: Double) throws -> [Double] {
    guard sigma.isFinite, sigma >= 0, sigma <= 512 else { throw EditError.invalid("keyer_oracle_sigma") }
    if sigma < 0.05 { return [1] }
    let radius=Int(ceil(3*sigma))
    var taps=(-radius...radius).map { exp(-Double($0*$0)/(2*sigma*sigma)) }
    let total=taps.reduce(0,+)
    for i in taps.indices { taps[i] /= total }
    return taps
  }
  public static func gaussian(_ values: [Double], width: Int, height: Int, sigma: Double) throws -> [Double] {
    guard width > 0, height > 0, width <= 512, height <= 512,
      values.count == width*height, values.allSatisfy(\.isFinite) else { throw EditError.invalid("keyer_oracle_gaussian_image") }
    let taps=try gaussianTaps(sigma:sigma)
    if taps.count == 1 { return values }
    let radius=taps.count/2
    var horizontal=[Double](repeating:0,count:values.count), output=horizontal
    for y in 0..<height { for x in 0..<width {
      for i in taps.indices { horizontal[y*width+x] += taps[i]*values[y*width+max(0,min(width-1,x+i-radius))] }
    } }
    for y in 0..<height { for x in 0..<width {
      for i in taps.indices { output[y*width+x] += taps[i]*horizontal[max(0,min(height-1,y+i-radius))*width+x] }
    } }
    return output
  }
  public static func matte(_ source: Image, params: KeyerParams, domain: KeySourceDomain,
    spatialScale: Double = 1, displayReferred: Bool = false) throws -> [Double] {
    guard spatialScale.isFinite, spatialScale > 0, params.lumaFloor.isFinite, params.lumaFloor > 0 else {
      throw EditError.invalid("keyer_oracle_parameters")
    }
    guard let key=params.key else { return [Double](repeating:1,count:source.pixels.count) }
    var base=params;base.fillHoles=0;base.shrinkExpand=0;base.soften=0
    let all=try mattes(source,params:base,keys:[key]+(params.extraKeys ?? []),domain:domain,spatialScale:spatialScale,displayReferred:displayReferred)
    // 12/11: added greens combine like the render: the most keyed-out value wins.
    let values=all.dropFirst().reduce(all[0]) { a,b in zip(a,b).map { params.invert ? max($0,$1) : min($0,$1) } }
    return try tools(values,width:source.width,height:source.height,params:params,spatialScale:spatialScale)
  }
  /// Independent keys over the SAME source share its normalized/smoothed
  /// chroma. This keeps the full-plane FCPA CPU probe bounded to <=512px
  /// images without recomputing the two separable passes for each key.
  public static func mattes(_ source: Image, params: KeyerParams, keys: [[Double]], domain: KeySourceDomain,
    spatialScale: Double = 1, displayReferred: Bool = false) throws -> [[Double]] {
    guard spatialScale.isFinite, spatialScale > 0, params.lumaFloor.isFinite, params.lumaFloor > 0,
      params.fillHoles == 0, params.shrinkExpand == 0, params.soften == 0 else { throw EditError.invalid("keyer_oracle_parameters") }
    let geometry=try keys.map { key -> (Double,SIMD2<Double>) in
      // The same validation and arithmetic as distance(_:key:), hoisted out
      // of the pixel loop; key direction is constant over an image.
      _ = try distance(.zero,key:key)
      let length=hypot(key[0],key[1])
      return (length,SIMD2(key[0],key[1])/length)
    }
    let n=source.pixels.map { p -> SIMD2<Double> in
      if p.w == 0 { return .zero }
      let rgb=straight(p)
      return chroma(displayReferred && domain == .display709 ? rgb : linear709(rgb,domain:domain),lumaFloor:params.lumaFloor)
    }
    let u=try gaussian(n.map(\.x),width:source.width,height:source.height,sigma:params.chromaSmoothing*spatialScale)
    let v=try gaussian(n.map(\.y),width:source.width,height:source.height,sigma:params.chromaSmoothing*spatialScale)
    return geometry.map { length,direction in
      u.indices.map { i in
        let n=SIMD2(u[i],v[i]),projection=n.x*direction.x+n.y*direction.y
        let perpendicular=n-direction*projection
        let d=hypot(max(0,length-projection),hypot(perpendicular.x,perpendicular.y))/length
        let m=min(1,max(0,(d-params.tolerance/100)/max(params.softness/100,1e-4)))
        return params.invert ? 1-m : m
      }
    }
  }
  public static func tools(_ values: [Double],width: Int,height: Int,params p: KeyerParams,spatialScale s: Double = 1) throws -> [Double] {
    guard width > 0,height > 0,width <= 512,height <= 512,values.count == width*height,
      values.allSatisfy(\.isFinite),s.isFinite,s > 0 else { throw EditError.invalid("matte_tools_image") }
    let r=Int((p.fillHoles*s).rounded(.toNearestOrAwayFromZero)),e=Int((p.edgeDistance*s).rounded(.toNearestOrAwayFromZero)),shift=Int((p.shrinkExpand*s).rounded(.toNearestOrAwayFromZero))
    func extrema(_ input: [Double],_ radius: Int,_ maximum: Bool) -> [Double] {
      if radius == 0 { return input };var horizontal=input,output=input
      for y in 0..<height { for x in 0..<width {
        var v=input[y*width+x]
        for k in max(0,x-radius)...min(width-1,x+radius) { v=maximum ? max(v,input[y*width+k]) : min(v,input[y*width+k]) }
        horizontal[y*width+x]=v
      } }
      for y in 0..<height { for x in 0..<width {
        var v=horizontal[y*width+x]
        for k in max(0,y-radius)...min(height-1,y+radius) { v=maximum ? max(v,horizontal[k*width+x]) : min(v,horizontal[k*width+x]) }
        output[y*width+x]=v
      } }
      return output
    }
    var output=values
    if r > 0 { let closed=extrema(extrema(values,r,true),r+e,false);output=zip(values,closed).map { max($0,$1) } }
    if shift != 0 { output=extrema(output,abs(shift),shift > 0) }
    let sigma=p.soften*s
    if sigma <= 512 { return try gaussian(output,width:width,height:height,sigma:sigma) }
    guard sigma.isFinite,sigma <= 16384 else { throw EditError.invalid("matte tools sigma") }
    let radius = Int(ceil(3 * sigma));var total=0.0
    for i in -radius...radius { total += exp(-Double(i*i)/(2*sigma*sigma)) }
    var horizontal=output,vertical=output
    for y in 0..<height { for x in 0..<width {
      var v=0.0;for i in -radius...radius { v += exp(-Double(i*i)/(2*sigma*sigma))/total*output[y*width+max(0,min(width-1,x+i))] };horizontal[y*width+x]=v
    } }
    for y in 0..<height { for x in 0..<width {
      var v=0.0;for i in -radius...radius { v += exp(-Double(i*i)/(2*sigma*sigma))/total*horizontal[max(0,min(height-1,y+i))*width+x] };vertical[y*width+x]=v
    } }
    return vertical
  }
  /// AK-K12: given before/after stand-ins test blend only, not filter math.
  public static func blend(before: SIMD4<Double>,after: SIMD4<Double>,mask m: Double,premultiplied: Bool) -> SIMD4<Double> {
    if m == 0 { return before }
    if premultiplied { return before+m*(after-before) }
    if before.w == 0 { return .zero }
    let rgb=straight(before)+m*(straight(after)-straight(before))
    return SIMD4(rgb.x*before.w,rgb.y*before.w,rgb.z*before.w,before.w)
  }
  public static func spill(_ rgb: ColorMath.RGB, level: Double) -> ColorMath.RGB {
    if level == 0 { return rgb }
    let e=level/100*max(0,rgb.y-max(rgb.x,rgb.z))
    return rgb+ColorMath.RGB(0.7152,-0.2848,0.7152)*e
  }
  public static func apply(_ code: ColorMath.RGB, keySource: ColorMath.RGB, effect: Effect, domain: KeySourceDomain) throws -> ColorMath.RGB {
    guard effect.enabled, case .keyer(let params)=effect.payload, params.key != nil else { return code }
    guard params.fillHoles == 0, params.shrinkExpand == 0, params.soften == 0,
      !(effect.masks?.masks.contains { $0.enabled } ?? false) else { throw EditError.invalid("RGB-only oracle needs an image for matte tools or masks") }
    // The RGB-only compatibility stub cannot return alpha. Image callers use
    // render below, which computes the spatial signal and alpha separately.
    _ = try signal(linear709(keySource,domain:domain),params:params)
    if params.mix == 0 || params.spillLevel == 0 { return code }
    let despilled=fromLinear709(spill(linear709(code,domain:domain),level:params.spillLevel),domain:domain)
    return code+(despilled-code)*(params.mix/100)
  }
  public static func mask(_ set: MaskSet?, width: Int, height: Int, at tau: Time = .zero,
    spatialScale: Double = 1, origin: CGPoint = .zero, faces: FaceMathInputs? = nil) throws -> [Double] {
    guard width > 0, height > 0, width <= 512, height <= 512,
      spatialScale.isFinite, spatialScale > 0 else { throw EditError.invalid("keyer_oracle_mask_image") }
    var evaluated=set
    evaluated?.masks=(set?.masks ?? []).map { MaskEval.mask($0,at:tau) }
    if let faces {
      let masks=FaceMath.effectiveMasks(evaluated,context:faces.context)
      let rasters=try masks.map { m -> [Double]? in
        guard case .face(let params)=m.shape,case .found(let frame)=faces.context.lookup(params.target) else { return nil }
        return try FaceMath.raster(region:params.region,params:params,frame:frame,width:width,height:height,origin:origin,
          coordinateScale:1,controlScale:spatialScale,keyPicture:faces.keyPicture)
      }
      return try (0..<(width*height)).map { i in
        let point=CGPoint(x:origin.x+Double(i%width)+0.5,y:origin.y+Double(i/width)+0.5)
        let values=try masks.enumerated().map { j,m -> (value:Double,enabled:Bool,invert:Bool,combine:MaskCombine) in
          var bare=m;bare.invert=false
          let value=try rasters[j]?[i] ?? MaskMath.value(bare,at:point,scale:spatialScale)
          return (value,true,m.invert,m.combine)
        }
        return MaskMath.combine(values,side:set?.side ?? .inside)
      }
    }
    var values=[Double](); values.reserveCapacity(width*height)
    for y in 0..<height { for x in 0..<width {
      values.append(try MaskMath.value(evaluated,at:CGPoint(x:origin.x+Double(x)+0.5,y:origin.y+Double(y)+0.5),scale:spatialScale))
    } }
    return values
  }
  public static func render(_ input: Image, effects: [Effect], profile: InputProfile,
    resources: RenderResources, at tau: Time = .zero, spatialScale: Double = 1,
    origin: CGPoint = .zero,faces: FaceMathInputs? = nil,bypass: Set<UUID> = []) throws -> Render {
    let boundary=ColorDomains.boundary(effects,profile:profile,looks:[])
    try ColorPipeline.validateFaceContext(effects,boundary:boundary,faces:faces?.context,bypass:bypass)
    var faceInputs=faces
    if let faces,faces.keyPicture == nil,effects.enumerated().contains(where:{ index,effect in
      guard effect.enabled && index != boundary && !bypass.contains(effect.id) && !ColorPipeline.maskedIdentity(effect) else { return false }
      if case .skinSmooth(let p)=effect.payload,case .found=faces.context.lookup(p.target) { return true }
      return FaceMath.effectiveMasks(effect.masks,context:faces.context).contains { m in
          if case .face(let p)=m.shape { return p.colorTest && (p.region == .teeth || p.region == .skin) };return false
        }
    }) {
      let pixels=input.pixels.map { p -> SIMD4<Double> in
        let code=straight(p),rgb=profile.isLog ? ColorMath.exactConversion(ColorMath.input(code,profile:profile)).rgb : code
        return SIMD4(rgb.x*p.w,rgb.y*p.w,rgb.z*p.w,p.w)
      }
      faceInputs=FaceMathInputs(context:faces.context,keyPicture:try Image(width:input.width,height:input.height,pixels:pixels))
    }
    var image=input, domain: KeySourceDomain=profile.isLog ? .sceneLinearDWG : .display709
    var taps=[UUID:Tap](), guarded=Set<Int>()
    if profile.isLog {
      for i in image.pixels.indices {
        let p=image.pixels[i]; var finite=false
        let rgb=ColorMath.finite(ColorMath.input(straight(p),profile:profile),guarded:&finite)
        image.pixels[i]=SIMD4(rgb.x*p.w,rgb.y*p.w,rgb.z*p.w,p.w)
        if finite { guarded.insert(i) }
      }
    }
      for (index,effect) in effects.enumerated() where effect.enabled {
        if bypass.contains(effect.id),index != boundary { continue }
        var effect=effect
        if index != boundary,let faces {
          guard let effective=FaceMath.effectiveEntry(effect,context:faces.context) else { continue }
          effect=effective
        }
        if index != boundary,let faces,MaskCombine.provablyZero(effect,at:tau,faces:faces.context) { continue }
        let masked=index != boundary && effect.masks?.masks.contains(where: { $0.enabled }) == true
        if masked,ColorPipeline.maskedIdentity(effect) { continue }
        let coverage=masked ? try mask(effect.masks,width:image.width,height:image.height,at:tau,spatialScale:spatialScale,origin:origin,faces:faceInputs) : [Double](repeating:1,count:image.pixels.count)
      if effect.payload.kind == "look",masked { throw EditError.invalid("mask_on_look") }
      switch effect.payload {
      case .keyer(let params):
        guard params.key != nil else { continue }
        let m=try matte(image,params:params,domain:domain,spatialScale:spatialScale)
        var before=[ColorMath.RGB](), after=before, alpha=[Double]()
        before.reserveCapacity(m.count); after.reserveCapacity(m.count); alpha.reserveCapacity(m.count)
        for i in image.pixels.indices {
          let p=image.pixels[i], rgb=straight(p), c=linear709(rgb,domain:domain)
          let changed=spill(c,level:params.spillLevel), fraction=params.mix/100*coverage[i]
          let output=applyRGB(rgb,despilled:fromLinear709(changed,domain:domain),fraction:fraction,identity:params.spillLevel == 0)
          let a=p.w*(1-fraction+fraction*m[i])
          image.pixels[i]=SIMD4(output.x*a,output.y*a,output.z*a,a)
          before.append(c); after.append(linear709(output,domain:domain)); alpha.append(a)
        }
        taps[effect.id]=Tap(alpha:alpha,beforeLinear709:before,afterLinear709:after)
      case .matte(let params):
        guard effect.masks?.masks.contains(where: { $0.enabled }) == true else { continue }
        let m=try mask(effect.masks,width:image.width,height:image.height,at:tau,spatialScale:spatialScale,origin:origin)
        for i in image.pixels.indices { image.pixels[i] *= 1-params.mix/100+params.mix/100*m[i] }
      case .heal(let params):
        guard params.strength != 0,params.mix != 0,params.spots.contains(where: \.enabled) else { continue }
        guard let faces=faceInputs else { throw EditError.invalid(ColorPipeline.faceContextMissingText) }
        switch faces.context.lookup(params.target) {
        case .missing:continue
        case .uncovered:throw EditError.invalid("analysis_incomplete: heal target not covered")
        case .found(let frame):
          let spots=try FaceMath.healSpots(effect,context:faces.context)
          if spots.isEmpty { continue }
          let protect=try FaceMath.protect(frame:frame,width:image.width,height:image.height,origin:origin,spatialScale:spatialScale)
          let after=try FaceMath.heal(image,params:params,spots:spots,protect:protect,spatialScale:spatialScale,
            axisScale:SIMD2(faces.context.scaleX,faces.context.scaleY),logDomain:domain == .sceneLinearDWG,origin:origin)
          for i in image.pixels.indices { image.pixels[i]=masked ? blend(before:image.pixels[i],after:after.pixels[i],mask:coverage[i],premultiplied:false) : after.pixels[i] }
        }
      case .whitenTeeth(let params) where FinalCutTeeth.available:
        // CPU twin of the normal FCP route: the SAME saved/remembered soft mask, sampled at pixel centres.
        guard params.mix != 0,let faces=faceInputs else {continue}
        guard let found=try FinalCutTeeth.known(effects:Array(effects[...index]),profile:profile,context:faces.context,target:params.target) else {throw EditError.invalid("analysis_incomplete: teeth mask not read")}
        guard let bitmap=found else {continue}
        let placed=FinalCutTeeth.placed(bitmap,size:CGSize(width:image.width,height:image.height))
        let m=(0..<(image.width*image.height)).map {i in placed.sample(x:Double(i%image.width)+Double(origin.x)+0.5,y:Double(i/image.width)+Double(origin.y)+0.5)}
        let original=image.pixels.map {p -> SIMD3<Double> in let c=p.w > 0 ? SIMD3(p.x,p.y,p.z)/p.w : .zero;return domain == .sceneLinearDWG ? ColorMath.map(c,ColorMath.wheelEncode) : c}
        let fh=FinalCutTeeth.faceHeight(params,planeHeight:Double(image.height)/max(spatialScale,1e-9))*spatialScale
        let result=try TeethLookMath.apply(.init(width:image.width,height:image.height,pixels:original),mask:m,k:params.look,faceHeight:fh,mix:params.mix,gain:1)
        for i in image.pixels.indices where m[i] > 0 {
          let alpha=image.pixels[i].w,c=domain == .sceneLinearDWG ? ColorMath.map(result.pixels[i],ColorMath.wheelDecode) : result.pixels[i]
          let next=SIMD4(c.x*alpha,c.y*alpha,c.z*alpha,alpha)
          image.pixels[i]=masked ? blend(before:image.pixels[i],after:next,mask:coverage[i],premultiplied:false) : next
        }
      case .whitenTeeth(let params):
        guard params.mix != 0,let faces=faceInputs,case .found(let frame)=faces.context.lookup(params.target),frame.teeth?.gain ?? 0 > 0 else {continue}
        let m=try FaceMath.raster(region:.teeth,params:.init(region:.teeth,target:params.target),frame:frame,width:image.width,height:image.height,origin:origin,coordinateScale:1,controlScale:spatialScale,keyPicture:nil)
        let original=image.pixels.map {p -> SIMD3<Double> in let c=p.w > 0 ? SIMD3(p.x,p.y,p.z)/p.w : .zero;return domain == .sceneLinearDWG ? ColorMath.map(c,ColorMath.wheelEncode) : c}
        let result=try TeethLookMath.apply(.init(width:image.width,height:image.height,pixels:original),mask:m,k:params.look,faceHeight:FaceRegions.height(frame),mix:params.mix,gain:(frame.teeth?.gain ?? 0)*frame.faceGate)
        for i in image.pixels.indices where m[i] > 0 {
          let alpha=image.pixels[i].w,c=domain == .sceneLinearDWG ? ColorMath.map(result.pixels[i],ColorMath.wheelDecode) : result.pixels[i]
          let next=SIMD4(c.x*alpha,c.y*alpha,c.z*alpha,alpha)
          image.pixels[i]=masked ? blend(before:image.pixels[i],after:next,mask:coverage[i],premultiplied:false) : next
        }
      case .skinSmooth(let params):
        guard params.amount != 0,params.mix != 0 else { continue }
        guard let faces=faceInputs else { throw EditError.invalid(ColorPipeline.faceContextMissingText) }
        switch faces.context.lookup(params.target) {
        case .missing: continue
        case .uncovered: throw EditError.invalid("analysis_incomplete: skin target not covered")
        case .found(let frame):
          let m=try FaceMath.raster(region:.skin,params:.init(region:.skin,target:params.target),frame:frame,
            width:image.width,height:image.height,origin:origin,coordinateScale:1,controlScale:spatialScale,keyPicture:faces.keyPicture)
          let after=try FaceMath.smooth(image,params:params,mSkin:m,hf:FaceRegions.height(frame),spatialScale:spatialScale,logDomain:domain == .sceneLinearDWG)
          for i in image.pixels.indices { image.pixels[i]=masked ? blend(before:image.pixels[i],after:after.pixels[i],mask:coverage[i],premultiplied:false) : after.pixels[i] }
        }
      case .coreImage:
        throw EditError.invalid("keyer_oracle_spatial: unsupported Core Image entry")
        default:
          var bare=effect;bare.masks=nil
          var nextDomain=domain
        for i in image.pixels.indices {
          let p=image.pixels[i]
            let step=try ColorPipeline.referenceEntry(straight(p),effect:bare,index:index,boundary:boundary,
            domain:domain,profile:profile,resources:resources)
          let after=SIMD4(step.rgb.x*p.w,step.rgb.y*p.w,step.rgb.z*p.w,p.w)
          image.pixels[i]=masked ? blend(before:p,after:after,mask:coverage[i],premultiplied:false) : after
          nextDomain=step.domain
          if step.guarded { guarded.insert(i) }
        }
        domain=nextDomain
      }
    }
    for i in image.pixels.indices {
      let p=image.pixels[i]; var finite=false
      let codes=ColorMath.finiteDisplay(domain == .sceneLinearDWG ? ColorMath.flat(straight(p),profile:profile) : straight(p),guarded:&finite)
      image.pixels[i]=SIMD4(codes.x*p.w,codes.y*p.w,codes.z*p.w,p.w)
      if finite { guarded.insert(i) }
    }
    return Render(image:image,taps:taps,guardedPixels:guarded.count)
  }
  private static func applyRGB(_ rgb: ColorMath.RGB, despilled: ColorMath.RGB, fraction: Double, identity: Bool) -> ColorMath.RGB {
    if fraction == 0 || identity { return rgb }
    return rgb+fraction*(despilled-rgb)
  }
}

extension ColorPipeline {
  public static func referenceImage(_ input: KeyerMath.Image, effects: [Effect], profile: InputProfile,
    resources: RenderResources, at tau: Time = .zero, spatialScale: Double = 1,
    origin: CGPoint = .zero,faces: FaceMathInputs? = nil,bypass: Set<UUID> = []) throws -> KeyerMath.Render {
    try KeyerMath.render(input,effects:effects,profile:profile,resources:resources,at:tau,spatialScale:spatialScale,origin:origin,faces:faces,bypass:bypass)
  }
}
