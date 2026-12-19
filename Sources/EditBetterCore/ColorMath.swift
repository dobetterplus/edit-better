import Foundation

/// Double-precision CPU oracle. No Core Image or Metal; all matrices are derived
/// from xy primaries, not rounded published matrices.
public enum ColorMath {
  public typealias RGB = SIMD3<Double>
  public struct Matrix: Equatable, Sendable {
    public let rows: [RGB]
    public init(_ rows: [RGB]) { precondition(rows.count == 3); self.rows = rows }
    public static let identity = Matrix([RGB(1,0,0), RGB(0,1,0), RGB(0,0,1)])
    public func applied(_ v: RGB) -> RGB {
      RGB(rows.map { $0.x*v.x + $0.y*v.y + $0.z*v.z })
    }
    public static func * (a: Matrix, b: Matrix) -> Matrix {
      Matrix(a.rows.map { r in b.rows[0]*r.x + b.rows[1]*r.y + b.rows[2]*r.z })
    }
    public var inverse: Matrix {
      let a=rows[0], b=rows[1], c=rows[2]
      let d=a.x*(b.y*c.z-b.z*c.y)-a.y*(b.x*c.z-b.z*c.x)+a.z*(b.x*c.y-b.y*c.x)
      return Matrix([RGB(b.y*c.z-b.z*c.y, a.z*c.y-a.y*c.z, a.y*b.z-a.z*b.y)/d,
        RGB(b.z*c.x-b.x*c.z, a.x*c.z-a.z*c.x, a.z*b.x-a.x*b.z)/d,
        RGB(b.x*c.y-b.y*c.x, a.y*c.x-a.x*c.y, a.x*b.y-a.y*b.x)/d])
    }
  }
  public enum Space: Sendable { case dwg, rec709 }
  public static let d65 = SIMD2<Double>(0.3127,0.3290)
  public static func xyz(_ xy: SIMD2<Double>) -> RGB { RGB(xy.x/xy.y,1,(1-xy.x-xy.y)/xy.y) }
  public static func npm(_ r: SIMD2<Double>, _ g: SIMD2<Double>, _ b: SIMD2<Double>) -> Matrix {
    let rv=xyz(r), gv=xyz(g), bv=xyz(b)
    let p=Matrix([RGB(rv.x,gv.x,bv.x),RGB(rv.y,gv.y,bv.y),RGB(rv.z,gv.z,bv.z)])
    let s=p.inverse.applied(xyz(d65))
    return Matrix(p.rows.map { $0*s })
  }
  public static let dwgToXYZ = npm(.init(0.8,0.313),.init(0.1682,0.9877),.init(0.079,-0.1155))
  public static let vGamutToXYZ = npm(.init(0.73,0.28),.init(0.165,0.84),.init(0.1,-0.03))
  public static let rec709ToXYZ = npm(.init(0.64,0.33),.init(0.3,0.6),.init(0.15,0.06))
  public static let rec2020ToXYZ = npm(.init(0.708,0.292),.init(0.17,0.797),.init(0.131,0.046))
  public static let vGamutToDWG = dwgToXYZ.inverse * vGamutToXYZ
  public static let dwgToVGamut = vGamutToDWG.inverse
  public static let rec2020ToDWG = dwgToXYZ.inverse * rec2020ToXYZ
  public static let dwgTo2020 = rec2020ToDWG.inverse
  public static let dwgTo709 = rec709ToXYZ.inverse * dwgToXYZ
  public static let rec709ToDWG = dwgTo709.inverse
  public static func map(_ v: RGB, _ f: (Double)->Double) -> RGB { RGB(f(v.x),f(v.y),f(v.z)) }
  public static func vLogDecode(_ v: Double) -> Double {
    v < 0.181 ? (v-0.125)/5.6 : pow(10,(v-0.598206)/0.241514)-0.00873
  }
  public static func vLogEncode(_ l: Double) -> Double {
    l < 0.01 ? 5.6*l+0.125 : 0.241514*log10(l+0.00873)+0.598206
  }
  public static func appleLogEncode(_ l: Double) -> Double {
    if l >= 0.01 { return 0.08550479*log2(l+0.00964052)+0.69336945 }
    if l >= -0.05641088 { return 47.28711236*pow(l+0.05641088,2) }
    return 0
  }
  public static func appleLogDecode(_ v: Double) -> Double {
    let pt=47.28711236*pow(0.01+0.05641088,2)
    if v >= pt { return pow(2,(v-0.69336945)/0.08550479)-0.00964052 }
    return v >= 0 ? sqrt(v/47.28711236)-0.05641088 : -0.05641088
  }
  public static func diEncode(_ l: Double) -> Double {
    l > 0.00262409 ? (log2(l+0.0075)+7)*0.07329248 : l*10.44426855
  }
  public static func diDecode(_ v: Double) -> Double {
    if v.isNaN { return 0 }
    return v > 0.02740668 ? pow(2,min(log2(65504+0.0075),v/0.07329248-7))-0.0075 : max(-65504,v/10.44426855)
  }
  public static func displayDecode(_ v: Double) -> Double { v.sign == .minus ? -pow(-v,2.4) : pow(v,2.4) }
  public static func displayEncode(_ v: Double) -> Double { v.sign == .minus ? -pow(-v,1/2.4) : pow(v,1/2.4) }
  public static func input(_ code: RGB, profile: InputProfile) -> RGB {
    profile == .appleLog ? rec2020ToDWG.applied(map(code,appleLogDecode)) : vGamutToDWG.applied(map(code,vLogDecode))
  }
  public static func flat(_ w: RGB, profile: InputProfile) -> RGB {
    profile == .appleLog ? map(dwgTo2020.applied(w),appleLogEncode) : map(dwgToVGamut.applied(w),vLogEncode)
  }
  private static func rawLocus(_ t: Double) -> SIMD2<Double> {
    let x = t <= 7000 ? -4.6070e9/pow(t,3)+2.9678e6/pow(t,2)+99.11/t+0.244063
      : -2.0064e9/pow(t,3)+1.9018e6/pow(t,2)+247.48/t+0.237040
    return SIMD2(x,-3*x*x+2.870*x-0.275)
  }
  public static func locus(_ t: Double) -> SIMD2<Double> { rawLocus(t)+d65-rawLocus(6504) }
  private static func uv(_ xy: SIMD2<Double>) -> SIMD2<Double> {
    let d = -2*xy.x+12*xy.y+3
    return SIMD2(4*xy.x/d,6*xy.y/d)
  }
  public static func sourceWhite(temperature: Double, tint: Double) -> SIMD2<Double> {
    let xy=locus(temperature)
    if tint == 0 { return xy }
    let tangent=uv(locus(temperature+1))-uv(locus(temperature-1))
    var normal=SIMD2(-tangent.y,tangent.x)
    if normal.y < 0 { normal = -normal }
    normal /= sqrt(normal.x*normal.x+normal.y*normal.y)
    let p=uv(xy)+normal*tint*0.0002, d=2*p.x-8*p.y+4
    return SIMD2(3*p.x/d,2*p.y/d)
  }
  public static func whiteBalance(temperature: Double, tint: Double, space: Space) -> Matrix {
    if temperature == 6504 && tint == 0 { return .identity }
    let b=Matrix([RGB(0.8951,0.2664,-0.1614),RGB(-0.7502,1.7135,0.0367),RGB(0.0389,-0.0685,1.0296)])
    let ratio=b.applied(xyz(d65))/b.applied(xyz(sourceWhite(temperature:temperature,tint:tint)))
    let adapt=b.inverse * Matrix([RGB(ratio.x,0,0),RGB(0,ratio.y,0),RGB(0,0,ratio.z)]) * b
    let n=space == .dwg ? dwgToXYZ : rec709ToXYZ
    return n.inverse * adapt * n
  }
  public static func luma(_ x: RGB) -> Double { 0.2126*x.x+0.7152*x.y+0.0722*x.z }
  public static func weights(_ x: RGB, logDomain: Bool, spanStops: Double = 5) -> RGB {
    let y=luma(x), t=min(1,max(0,logDomain ? 0.5+(y-0.336043)/(2*spanStops*0.07329248) : y))
    return RGB((1-t)*(1-t),2*t*(1-t),t*t)
  }
  public static func periodicDegrees(_ degrees: Double) -> Double {
    let r=degrees.truncatingRemainder(dividingBy:360)
    return r < 0 ? r+360 : r
  }
  public static func renderBrightness(_ value: Double) -> Double { min(1e6,max(-1e6,value)) }
  /// Only representation changes for values that cannot be packed as finite Float.
  /// Normal values retain the original expressions and rounding order.
  public static func offsetScale(_ zones: [WheelZone]) -> Int {
    let maximum=zones.map { abs($0.amount) }.max() ?? 0
    return maximum > Double(Float.greatestFiniteMagnitude)/4 ? max(0,maximum.exponent) : 0
  }
  public static func zoneOffset(_ zone: WheelZone, exponent: Int = 0) -> RGB {
    let scale=Double(sign:.plus,exponent:-exponent,significand:1)
    return RGB(repeating:renderBrightness(zone.brightness)*scale)+direction(zone.angle)*(zone.amount*scale)
  }
  private static func safeOffsets(_ input: RGB, zones:[WheelZone], weights:[Double]) -> RGB {
    let maximum=zip(zones,weights).filter { $0.1 != 0 }.map { abs($0.0.amount) }.max() ?? 0
    let exponent=max(0,maximum.exponent), scale=Double(sign:.plus,exponent:-exponent,significand:1)
    var result=input*scale
    for (zone,weight) in zip(zones,weights) where weight != 0 { result += zoneOffset(zone,exponent:exponent)*weight }
    return result*Double(sign:.plus,exponent:exponent,significand:1)
  }
  /// Zero chroma times an infinite product is still zero. A nonzero chroma's
  /// overflow approaches the signed existing finiteRGB ceiling, never black.
  /// D-A: numerical neutral at the saturation pivot, including log-primary residue.
  public static func saturationNeutral(_ x: RGB) -> Bool {
    let y=luma(x), tolerance=1e-12*max(1,abs(y))
    return (0..<3).allSatisfy { abs(x[$0]-y)<=tolerance }
  }
  private static func saturated(_ input:RGB, saturation:Double) -> RGB {
    let y=luma(input), delta=input-RGB(repeating:y)
    return RGB((0..<3).map { delta[$0] == 0 ? y : y+saturation*delta[$0] })
  }
  public static func direction(_ angle: Double) -> RGB {
    let radians=periodicDegrees(angle) * .pi/180
    let r=1.5748*sin(radians), b=1.8556*cos(radians)
    return RGB(r,-(0.2126*r+0.0722*b)/0.7152,b)
  }
  public static func chroma(_ x: RGB) -> SIMD2<Double> { let y=luma(x); return SIMD2((x.z-y)/1.8556,(x.x-y)/1.5748) }
  public static func hueRotate(_ x: RGB, degrees: Double) -> RGB {
    if degrees == 0 { return x }
    let y=luma(x), c=chroma(x), a=periodicDegrees(degrees) * .pi/180
    let cb=c.x*cos(a)-c.y*sin(a), cr=c.x*sin(a)+c.y*cos(a)
    let r=y+1.5748*cr, b=y+1.8556*cb
    return RGB(r,(y-0.2126*r-0.0722*b)/0.7152,b)
  }
  public static func isIdentity(_ p: WheelsParams) -> Bool { p == WheelsParams() || p.mix == 0 }
  /// Input/output are scene-linear in the entry's own primaries. Display-domain
  /// zone offsets use encoded 709; logarithmic zone offsets use DI.
  public static let finiteLimit = 65504.0
  public struct Stage: Sendable {
    public let name: String, rgb: RGB
  }
  public struct WheelResult: Sendable {
    public let rgb: RGB, guarded: Bool, stages: [Stage]
  }
  /// Numerical safety ceiling, not a 0…1/IRE levels clamp. Applied between ops,
  /// before any spatial filter can spread an invalid value to neighbouring pixels.
  public static func finite(_ x: RGB, guarded: inout Bool) -> RGB {
    map(x) { v in
      if v.isNaN { guarded=true;return 0 }
      if v > finiteLimit { guarded=true;return finiteLimit }
      if v < -finiteLimit { guarded=true;return -finiteLimit }
      return v
    }
  }
  /// Final display-code safety bound derived from the half-float linear ceiling.
  /// It is approximately ±101.6 encoded units (±10,160 IRE), not a levels clamp.
  public static func finiteDisplay(_ x: RGB,guarded: inout Bool) -> RGB {
    let limit=displayEncode(finiteLimit)
    return map(x) { v in
      if v.isNaN { guarded=true;return 0 }
      if v>limit { guarded=true;return limit }
      if v < -limit { guarded=true;return -limit }
      return v
    }
  }
  public static func blend(_ input: RGB, _ output: RGB, fraction: Double) -> RGB {
    if fraction >= 1 { return output }
    if fraction <= 0 { return input }
    return input*(1-fraction)+output*fraction
  }
  /// Signed extension is shared by all grading entries, not a change to canonical DI's published
  /// negative toe. It prevents negative linear values from becoming enormous DI
  /// excursions which hue/saturation can rotate into the positive exponential.
  public static func wheelEncode(_ l: Double) -> Double { l < 0 ? -diEncode(-l) : diEncode(l) }
  public static func wheelDecode(_ v: Double) -> Double { v < 0 ? -diDecode(-v) : diDecode(v) }
  public static func wheels(_ input: RGB, _ p: WheelsParams, logDomain: Bool) -> RGB {
    wheelsDetailed(input,p,logDomain:logDomain).rgb
  }
  public static func wheelsDetailed(_ input: RGB, _ p: WheelsParams, logDomain: Bool,
    trace: Bool = false, historicalLog: Bool = false) -> WheelResult {
    var guarded=false, stages: [Stage]=[]
    func record(_ name: String,_ value: RGB) { if trace { stages.append(Stage(name:name,rgb:value)) } }
    if isIdentity(p) { return WheelResult(rgb:finite(input,guarded:&guarded),guarded:guarded,stages:[]) }
    // historicalLog is a check-only trace of the original unguarded formula.
    func safe(_ value: RGB)->RGB { historicalLog ? value : finite(value,guarded:&guarded) }
    let original=safe(input)
    var w=safe(original*pow(2,p.exposure));record("exposure",w)
    if p.temperature != 6504 || p.tint != 0 { w=safe(whiteBalance(temperature:p.temperature,tint:p.tint,space:logDomain ? .dwg : .rec709).applied(w)) }
    record("white balance",w)
    let encode: (Double)->Double = { value in
      if !logDomain { return displayEncode(value) }
      return historicalLog ? diEncode(value) : wheelEncode(value)
    }
    var x=safe(map(w,encode));record("encoded",x)
    let weights=weights(x,logDomain:logDomain,spanStops:p.spanStops)
    let zones=[p.global,p.shadows,p.midtones,p.highlights], ws=[1.0,weights.x,weights.y,weights.z]
    let beforeOffsets=x
    for (z,a) in zip(zones,ws) { x += zoneOffset(z)*a }
    if !historicalLog && (0..<3).contains(where: { !x[$0].isFinite }) { x=safeOffsets(beforeOffsets,zones:zones,weights:ws) }
    x=safe(x);record("offsets",x)
    let saturation=p.global.saturation == 0 ? 0 : p.global.saturation*(weights.x*p.shadows.saturation+weights.y*p.midtones.saturation+weights.z*p.highlights.saturation)
    let y=luma(x), oldSaturation=RGB(repeating:y)+saturation*(x-RGB(repeating:y))
    if !historicalLog && saturationNeutral(x) { x=safe(RGB(repeating:y)) }
    else if !historicalLog && (0..<3).contains(where: { oldSaturation[$0].isNaN }) { x=safe(saturated(x,saturation:saturation)) }
    else { x=safe(oldSaturation) }
    record("saturation",x)
    x=safe(hueRotate(x,degrees:p.hue));record("hue",x)
    if logDomain {
      if historicalLog { w=map(x) { v in v>0.02740668 ? pow(2,v/0.07329248-7)-0.0075 : v/10.44426855 } }
      else {
        let maxDI=(log2(finiteLimit+0.0075)+7)*0.07329248
        if (0..<3).contains(where:{ abs(x[$0])>maxDI }) { guarded=true }
        w=safe(map(x,wheelDecode))
      }
    } else { w=safe(map(x,displayDecode)) }
    record("decoded linear",w)
    let result=safe(blend(original,w,fraction:p.mix/100));record("mix",result)
    return WheelResult(rgb:result,guarded:guarded,stages:stages)
  }
  /// Exact Hermite knots shared with the GPU program (x, y, tangent).
  public struct Spline: Sendable {
    public let knots: [RGB]
    public let defaultValue: Double, periodic: Bool, linearExtension: Bool
    public init(_ curve: Curve, defaultValue: Double, periodic: Bool = false, linearExtension: Bool = false) {
      self.defaultValue=defaultValue; self.periodic=periodic; self.linearExtension=linearExtension
      let points=curve.points.sorted { $0.x < $1.x }, n=points.count
      if n < 2 { knots=points.map { RGB($0.x,$0.y,0) }; return }
      var x=points.map(\.x), y=points.map(\.y)
      // Three copies give both seam-adjacent knots their cyclic neighbours. The
      // limiter runs over every seam segment as well as every interior segment.
      if periodic { x=points.map { $0.x-360 }+x+points.map { $0.x+360 }; y=y+y+y }
      let count=x.count
      let d=(0..<count-1).map { (y[$0+1]-y[$0])/(x[$0+1]-x[$0]) }
      var m=[Double](repeating:0,count:count);m[0]=d[0];m[count-1]=d[count-2]
      for i in 1..<count-1 { m[i]=d[i-1]*d[i] <= 0 ? 0 : (d[i-1]+d[i])/2 }
      for i in 0..<count-1 {
        if d[i] == 0 { m[i]=0;m[i+1]=0;continue }
        let a=m[i]/d[i],b=m[i+1]/d[i],norm=a*a+b*b
        if norm > 9 { let t=3/sqrt(norm);m[i]=t*a*d[i];m[i+1]=t*b*d[i] }
      }
      if periodic {
        // Endpoint secants on the outer copies cannot contaminate these central
        // tangents: each extremum has zero slope, every nonzero pair is cyclic.
        var central=Array((n..<2*n).map { RGB(x[$0],y[$0],m[$0]) })
        let first=central[0],last=central[n-1]
        central.insert(RGB(last.x-360,last.y,last.z),at:0)
        central.append(RGB(first.x+360,first.y,first.z));knots=central
      } else { knots=(0..<count).map { RGB(x[$0],y[$0],m[$0]) } }
    }
    public func value(_ input: Double) -> Double {
      guard let first=knots.first,let last=knots.last else { return defaultValue }
      // One knot: a hue/sat curve is that constant everywhere (HS-03); a Color
      // Curves channel/luma curve is an offset through the knot with slope 1, so
      // deleting down to one point never flattens the picture (N2-I1-04).
      if knots.count == 1 { return linearExtension ? first.y+(input-first.x) : first.y }
      let v=periodic ? input-floor(input/360)*360 : input
      if v <= first.x { return first.y+(linearExtension ? (v-first.x)*first.z : 0) }
      if v >= last.x { return last.y+(linearExtension ? (v-last.x)*last.z : 0) }
      var i=0;while i+1 < knots.count-1 && v > knots[i+1].x { i+=1 }
      let a=knots[i],b=knots[i+1],h=b.x-a.x,t=(v-a.x)/h,t2=t*t,t3=t2*t
      return (2*t3-3*t2+1)*a.y+(t3-2*t2+t)*h*a.z+(-2*t3+3*t2)*b.y+(t3-t2)*h*b.z
    }
  }
  /// A hue/sat curve whose every knot sits on its default is exactly that default
  /// everywhere (flat Fritsch-Carlson, flat/periodic extension); a Color Curves curve
  /// whose every knot sits on y = x is exactly identity (one knot = slope-1 offset).
  /// Both render as empty, so knots click-added on such a curve leave pixels
  /// bit-identical on CPU and GPU (N2-I1-03).
  public static func inert(_ c: Curve, defaultValue: Double) -> Bool { c.points.allSatisfy { $0.y == defaultValue } }
  public static func identityCurve(_ c: Curve) -> Bool { c.points.allSatisfy { $0.y == $0.x } }
  /// The curves the renderer evaluates: inert/identity curves emptied (same function).
  public static func effective(_ p: HueSatParams) -> HueSatParams {
    var r=p
    if inert(r.hueVsHue,defaultValue:0) { r.hueVsHue=Curve() }
    if inert(r.hueVsSat,defaultValue:1) { r.hueVsSat=Curve() }
    if inert(r.hueVsLuma,defaultValue:0) { r.hueVsLuma=Curve() }
    if inert(r.lumaVsSat,defaultValue:1) { r.lumaVsSat=Curve() }
    if inert(r.satVsSat,defaultValue:1) { r.satVsSat=Curve() }
    return r
  }
  public static func effective(_ p: CurvesParams) -> CurvesParams {
    var r=p
    if identityCurve(r.luma) { r.luma=Curve() }
    if identityCurve(r.red) { r.red=Curve() }
    if identityCurve(r.green) { r.green=Curve() }
    if identityCurve(r.blue) { r.blue=Curve() }
    return r
  }
  public static func isIdentity(_ p: HueSatParams) -> Bool {
    let e=effective(p)
    return p.mix == 0 || [e.hueVsHue,e.hueVsSat,e.hueVsLuma,e.lumaVsSat,e.satVsSat].allSatisfy { $0.points.isEmpty }
  }
  public static func isIdentity(_ p: CurvesParams) -> Bool {
    let e=effective(p)
    return p.mix == 0 || [e.luma,e.red,e.green,e.blue].allSatisfy { $0.points.isEmpty }
  }
  /// SD-01 is the sign-symmetric wheel domain, including its linear toe.
  public static func sd01Encode(_ v: RGB) -> RGB { map(v,wheelEncode) }
  public static func sd01Decode(_ v: RGB) -> RGB { map(v,wheelDecode) }
  public static func matchColor(_ v: RGB,_ p: MatchColorParams,logDomain: Bool) -> CurveResult {
    var guarded=false
    let input=finite(v,guarded:&guarded)
    guard p.mix != 0 && (p.light != 0 || p.color != 0) else { return .init(rgb:input,guarded:guarded) }
    let c=logDomain ? dwgTo709.applied(input) : map(input,displayDecode)
    let result=MatchColorMath.transform([c.x,c.y,c.z],source:p.source,target:p.target,light:p.light,color:p.color,mix:p.mix)
    let linear=RGB(result[0],result[1],result[2])
    let output=logDomain ? rec709ToDWG.applied(linear) : map(linear,displayEncode)
    return .init(rgb:finite(output,guarded:&guarded),guarded:guarded)
  }
  public struct CurveResult: Sendable { public let rgb: RGB, guarded: Bool }
  private static func curveOperation(_ input: RGB, logDomain: Bool, mix: Double, operation: (RGB)->RGB) -> CurveResult {
    var guarded=false
    let original=finite(input,guarded:&guarded)
    let x=map(original,logDomain ? wheelEncode : displayEncode)
    let result=finite(operation(x),guarded:&guarded)
    if logDomain && (0..<3).contains(where:{ abs(result[$0])>diEncode(finiteLimit) }) { guarded=true }
    let linear=finite(map(result,logDomain ? wheelDecode : displayDecode),guarded:&guarded)
    return CurveResult(rgb:finite(blend(original,linear,fraction:mix/100),guarded:&guarded),guarded:guarded)
  }
  public static func hueSat(_ input: RGB,_ raw: HueSatParams,logDomain: Bool) -> CurveResult {
    if isIdentity(raw) || (input.x == input.y && input.y == input.z) { var guarded=false;return CurveResult(rgb:finite(input,guarded:&guarded),guarded:guarded) }
    let p=effective(raw)
    let hh=Spline(p.hueVsHue,defaultValue:0,periodic:true),hs=Spline(p.hueVsSat,defaultValue:1,periodic:true),hl=Spline(p.hueVsLuma,defaultValue:0,periodic:true)
    let ls=Spline(p.lumaVsSat,defaultValue:1),ss=Spline(p.satVsSat,defaultValue:1)
    return curveOperation(input,logDomain:logDomain,mix:p.mix) { x in
      let y=luma(x),c=chroma(x),length=sqrt(c.x*c.x+c.y*c.y)
      // Exact zero chroma has no hue; 0 matches the shader (never atan2(0,0)).
      var hue=length>0 ? atan2(c.y,c.x)*180 / .pi : 0;if hue<0 { hue+=360 }
      let t=p.chromaGate == 0 ? (length>0 ? 1.0 : 0.0) : min(1,max(0,length/p.chromaGate)),gate=t*t*(3-2*t)
      let angle=(hue+gate*hh.value(hue)) * .pi/180
      let magnitude=length*(1+gate*(hs.value(hue)-1))*ls.value(y)*ss.value(length/0.5)
      // A neutral is exactly unchanged when its curves cannot affect it.
      if length == 0 && hl.value(hue)*gate == 0 { return x }
      let yy=y+gate*hl.value(hue),r=yy+1.5748*magnitude*sin(angle),b=yy+1.8556*magnitude*cos(angle)
      return RGB(r,(yy-0.2126*r-0.0722*b)/0.7152,b)
    }
  }
  public static func curves(_ input: RGB,_ raw: CurvesParams,logDomain: Bool) -> CurveResult {
    if isIdentity(raw) { var guarded=false;return CurveResult(rgb:finite(input,guarded:&guarded),guarded:guarded) }
    let p=effective(raw)
    let channel=[p.red,p.green,p.blue].map { Spline($0,defaultValue:0,linearExtension:true) },l=Spline(p.luma,defaultValue:0,linearExtension:true)
    return curveOperation(input,logDomain:logDomain,mix:p.mix) { x in
      var result=x
      for i in 0..<3 where !channel[i].knots.isEmpty { result[i]=channel[i].value(x[i]) }
      let y=luma(result)
      if !l.knots.isEmpty { result += RGB(repeating:l.value(y)-y) }
      return result
    }
  }
  public static func gamutCompress(_ r: RGB) -> RGB {
    let a=max(r.x,max(r.y,r.z));if a == 0 { return r }
    let limits=RGB(1.147,1.264,1.312),thresholds=RGB(0.815,0.803,0.880),power=1.2
    var result=r
    for i in 0..<3 {
      let d=(a-r[i])/abs(a),t=thresholds[i],l=limits[i]
      if d > t {
        let scale=(l-t)/pow(pow((1-t)/(l-t),-power)-1,1/power)
        let compressed=t+(d-t)/pow(1+pow((d-t)/scale,power),1/power)
        result[i]=a-compressed*abs(a)
      }
    }
    return result
  }
  public static func tonescale(_ n: Double) -> Double {
    if n<=0 { return 0 };let v=pow(n,1.22596374);return 0.9109035*v/(v+0.9907413)
  }
  public static func exactConversion(_ dwg: RGB) -> CurveResult {
    var guarded=false
    let r=finite(gamutCompress(dwgTo709.applied(finite(dwg,guarded:&guarded))),guarded:&guarded)
    let n=max(0,max(r.x,max(r.y,r.z))),t=n>0 ? r*(tonescale(n)/n) : .zero
    let result=map(t) { pow(max(0,$0),1/2.4) }
    return CurveResult(rgb:finite(result,guarded:&guarded),guarded:guarded)
  }
  /// Mask before rounding: low six padding bits are never signal.
  public static func p010Code(_ word: UInt16) -> UInt16 { (word & 0xffc0) >> 6 }
  /// LEFT: even-column cositing, vertical centre between luma rows. Coordinates
  /// are in source TOP-first rows, with border samples clamped.
  public static func chromaSample(x: Int, y: Int, width: Int, height: Int,
    offset: SIMD2<Double> = SIMD2(0,0.5), sample: (Int,Int)->SIMD2<Double>, rows: Int = 2) -> SIMD2<Double> {
    let p=(SIMD2(Double(x),Double(y))-offset)/SIMD2(2,Double(rows))
    let ix=Int(floor(p.x)), iy=Int(floor(p.y)), f=p-SIMD2(Double(ix),Double(iy))
    func read(_ x: Int,_ y: Int)->SIMD2<Double> { sample(min(width-1,max(0,x)),min(height-1,max(0,y))) }
    return read(ix,iy)*(1-f.x)*(1-f.y)+read(ix+1,iy)*f.x*(1-f.y)+read(ix,iy+1)*(1-f.x)*f.y+read(ix+1,iy+1)*f.x*f.y
  }
}
