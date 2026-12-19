import Foundation
import simd

/// Double reference for the frozen lib2.eplus_final; input/output are display Rec.709.
public enum TeethLookMath {
  public struct Image: Sendable {
    public var width,height: Int
    public var pixels: [SIMD3<Double>]
    public init(width: Int,height: Int,pixels: [SIMD3<Double>]) { self.width=width;self.height=height;self.pixels=pixels }
  }
  static let lw=SIMD3<Double>(0.2126,0.7152,0.0722)
  static let matrix=simd_double3x3(rows:[SIMD3(0.4124564,0.3575761,0.1804375),SIMD3(0.2126729,0.7151522,0.0721750),SIMD3(0.0193339,0.1191920,0.9503041)])
  static let white=SIMD3<Double>(0.95047,1,1.08883)
  static func clamp(_ x: Double) -> Double { min(1,max(0,x)) }
  static func clipped(_ v: SIMD3<Double>) -> SIMD3<Double> { SIMD3(clamp(v.x),clamp(v.y),clamp(v.z)) }
  public static func lab(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
    let c=clipped(rgb),xyz=(matrix*SIMD3(pow(c.x,2.4),pow(c.y,2.4),pow(c.z,2.4)))/white
    func f(_ v: Double) -> Double { v > 216/24389 ? cbrt(v) : (24389/27*v+16)/116 }
    let x=f(xyz.x),y=f(xyz.y),z=f(xyz.z);return SIMD3(116*y-16,500*(x-y),200*(y-z))
  }
  public static func labInverse(_ lab: SIMD3<Double>) -> SIMD3<Double> {
    let fy=(lab.x+16)/116,fx=fy+lab.y/500,fz=fy-lab.z/200
    func f(_ x: Double) -> Double { pow(x,3) > 216/24389 ? pow(x,3) : (116*x-16)/(24389/27) }
    let c=clipped(matrix.inverse*(SIMD3(f(fx),f(fy),f(fz))*white))
    return SIMD3(pow(c.x,1/2.4),pow(c.y,1/2.4),pow(c.z,1/2.4))
  }
  static func hsv(_ c: SIMD3<Double>) -> (h: Double,s: Double) {
    let mx=max(c.x,c.y,c.z),mn=min(c.x,c.y,c.z),d=mx-mn;var h=0.0
    if d > 1e-6 { if mx == c.x { h=((c.y-c.z)/d).truncatingRemainder(dividingBy:6) } else if mx == c.y { h=(c.z-c.x)/d+2 } else { h=(c.x-c.y)/d+4 };h*=60;if h < 0 { h+=360 } }
    return (h,mx > 0 ? d/max(mx,1e-6) : 0)
  }
  static func distance(_ h: Double,_ hc: Double) -> Double { var d=(h-hc+180).truncatingRemainder(dividingBy:360);if d < 0 {d+=360};return d-180 }
  static func band(_ h: Double,_ hc: Double,_ full: Double,_ edge: Double) -> Double { let d=abs(distance(h,hc));return d <= full ? 1 : d >= edge ? 0 : 0.5*(1+cos(.pi*(d-full)/(edge-full))) }
  static func asym(_ h: Double,_ k: TeethLookK.Stain) -> Double { let d=distance(h,k.hc);return 0.5*(1+cos(.pi*clamp(abs(d)/(d < 0 ? k.left : k.right)))) }
  /// Element-wise map in parallel chunks: each element's value is the same expression as `map` (bit-identical).
  static func pmap<T,U>(_ a: [T],_ f: (T) -> U) -> [U] {
    guard a.count > 65536 else { return a.map(f) }
    return [U](unsafeUninitializedCapacity:a.count) { out,count in
      let base=out.baseAddress!,chunks=(a.count+16383)/16384
      a.withUnsafeBufferPointer { src in
        DispatchQueue.concurrentPerform(iterations:chunks) { c in for i in c*16384..<min(a.count,(c+1)*16384) { (base+i).initialize(to:f(src[i])) } }
      }
      count=a.count
    }
  }
  static func reflect(_ i: Int,_ n: Int) -> Int { guard n > 1 else {return 0};let period=2*n-2;var p=i%period;if p < 0 {p+=period};return p < n ? p : period-p }
  /// OpenCV float32 GaussianBlur: exact kernel width and REFLECT_101 border.
  public static func gaussian(_ values: [Double],width: Int,height: Int,sigma: Double,radius: Int?=nil) -> [Double] {
    let radius=radius ?? Int(sigma*3)
    var taps=(-radius...radius).map { exp(-0.5*Double($0*$0)/(sigma*sigma)) };let sum=taps.reduce(0,+);taps=taps.map {$0/sum}
    let kernel=taps.map(Float.init),a=values.map(Float.init)
    var tmp=a,out=a
    // Rows run in parallel; every output value keeps the exact same Float operations in the same order (bit-identical).
    a.withUnsafeBufferPointer { a in kernel.withUnsafeBufferPointer { kernel in tmp.withUnsafeMutableBufferPointer { tmp in
      let t=tmp.baseAddress!
      DispatchQueue.concurrentPerform(iterations:height) { y in for x in 0..<width { var v: Float=0;for k in -radius...radius {v+=a[y*width+reflect(x+k,width)]*kernel[k+radius]};t[y*width+x]=v } }
    } } }
    tmp.withUnsafeBufferPointer { tmp in kernel.withUnsafeBufferPointer { kernel in out.withUnsafeMutableBufferPointer { out in
      let o=out.baseAddress!
      DispatchQueue.concurrentPerform(iterations:height) { y in for x in 0..<width { var v: Float=0;for k in -radius...radius {v+=tmp[reflect(y+k,height)*width+x]*kernel[k+radius]};o[y*width+x]=v } }
    } } }
    return out.map(Double.init)
  }
  static func local(_ y: [Double],weights: [Double],width: Int,height: Int,fh: Double) -> [Double] {
    let num=gaussian(zip(y,weights).map(*),width:width,height:height,sigma:max(0.03*fh,2)),den=gaussian(weights,width:width,height:height,sigma:max(0.03*fh,2))
    return y.indices.map {Float(den[$0]) > Float(1e-3) ? Double(Float(num[$0])/max(Float(den[$0]),1e-6)) : y[$0]}
  }
  static func lifted(_ y: [Double],weights: [Double],clean: [Double],width: Int,height: Int,fh: Double) -> [Double] {
    let local=local(y,weights:clean,width:width,height:height,fh:fh),base=gaussian(y,width:width,height:height,sigma:max(0.006*fh,1))
    return y.indices.map {i in let q=base[i]/max(local[i],1e-4),gate=0.5+0.5*clamp((q-0.2)/0.25);return y[i]+max(0,local[i]-base[i])*weights[i]*gate}
  }
  public static func stain(_ image: Image,mask: [Double],k: TeethLookK.Stain,faceHeight fh: Double) -> Image {
    let original=image.pixels
    let pairs=pmap(original) { c -> (SIMD3<Double>,Double) in
      let h=hsv(c).h,l=SIMD3(pow(c.x,2.4),pow(c.y,2.4),pow(c.z,2.4)),sat=hsv(l).s,bd=asym(h,k)
      let dk=clamp(1-simd_dot(c,lw)/max(k.Yclean,1e-3)),fs=k.clean_sat*(1+0.5*dk)
      let floor=sat > 1e-4 ? min(fs/max(sat,1e-4),1) : 1,r=max(1-bd,floor),mx=max(l.x,l.y,l.z),v=SIMD3(repeating:mx)-(SIMD3(repeating:mx)-l)*r
      return (SIMD3(pow(v.x,1/2.4),pow(v.y,1/2.4),pow(v.z,1/2.4)),bd*clamp((sat-k.clean_sat)/max(0.5*(k.stain_sat-k.clean_sat),1e-3)))
    }
    var out=pairs.map(\.0)
    let weights=pairs.map(\.1)
    let y=out.map {simd_dot($0,lw)},clean=weights.indices.map {mask[$0] >= 0.5 && weights[$0] < 0.15 ? 1.0 : 0}
    let target=lifted(y,weights:weights.map {0.9*pow($0,0.7)},clean:clean,width:image.width,height:image.height,fh:fh)
    for i in out.indices {out[i]=clipped(out[i]+SIMD3(repeating:target[i]-y[i]))}
    return Image(width:image.width,height:image.height,pixels:out)
  }
  public static func apply(_ image: Image,mask gainedMask: [Double],k: TeethLookK,faceHeight fh: Double,mix: Double=1,gain: Double=1) throws -> Image {
    guard gainedMask.count == image.pixels.count,image.pixels.count == image.width*image.height,k.ct.count == 3,k.cs.count == 3,fh > 0 else {throw EditError.invalid("teeth look inputs")}
    guard gain > 0,mix != 0,gainedMask.contains(where:{$0 > 0}) else {return image}
    // The picked look is measured at full strength. Only its final blend fades.
    let mask=gain == 1 ? gainedMask : gainedMask.map {$0/gain}
    let a=image.pixels,cleaned=stain(image,mask:mask,k:k.his,faceHeight:fh).pixels,cs=SIMD3(k.cs[0],k.cs[1],k.cs[2]),ct=SIMD3(k.ct[0],k.ct[1],k.ct[2])
    var out=a
    for i in a.indices {
      let c=a[i]*(1-mask[i])+cleaned[i]*mask[i],y=simd_dot(c,lw),ch=c-SIMD3(repeating:y)
      let target=min(k.Yt+0.035,k.Ys);var dy=y+target-k.Yt;if dy > k.Ys95 {dy=k.Ys95+(dy-k.Ys95)*0.3}
      let shift=clamp(y/max(0.6*k.Yt,1e-3));var o=clipped(SIMD3(repeating:dy)+ch+(cs-ct)*shift)
      let hs=hsv(a[i]),y0=simd_dot(a[i],lw),orange=band(hs.h,k.h0,20,40)*clamp(hs.s/max(k.s90,1e-3)),dark=clamp((k.L90-y0)/max(k.L90-k.L20,1e-3)),se=clamp(orange*dark/max(k.nrm,1e-4)),weight=0.95*pow(se,0.6)*shift
      let yo=simd_dot(o,lw),co=o-SIMD3(repeating:yo)
      o=clipped(SIMD3(repeating:yo)+co+(cs*shift-co)*weight);out[i]=o
    }
    let labs=out.map(lab),core=mask.indices.filter {mask[$0] >= 0.9}
    let lr=core.count > 50 ? TeethLookMeasure.percentile(core.map {labs[$0].x},0.8) : 70
    let floorFault=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_WT_NOFLOOR"] == "1"
    if !floorFault {for i in out.indices {let nb=max(labs[i].z,-clamp(labs[i].x/lr));if nb > labs[i].z+1e-6 {out[i]=labInverse(SIMD3(labs[i].x,labs[i].y,nb))}}}
    let ya=a.map {simd_dot($0,lw)},cut=core.count > 50 ? TeethLookMeasure.percentile(core.map {ya[$0]},0.5) : 0
    let weights=ya.indices.map {mask[$0] >= 0.9 && (core.count <= 50 || ya[$0] >= cut) ? 1.0 : 0}
    let local=local(ya,weights:weights,width:image.width,height:image.height,fh:fh),base=gaussian(ya,width:image.width,height:image.height,sigma:max(0.003*fh,1))
    var gap=ya.indices.map {1-clamp((base[$0]/max(local[$0],1e-4)-0.4)/0.5)},gum=[Double](repeating:0,count:a.count)
    for i in a.indices {let l=lab(a[i]),h=atan2(l.z,l.y)*180 / .pi,c=hypot(l.y,l.z);gum[i]=clamp((42-h)/12)*(h > -120 ? 1 : 0)*clamp((c-6)/6)}
    gum=gaussian(gum,width:image.width,height:image.height,sigma:0.7,radius:1)
    let faults=ProcessInfo.processInfo.processName == "ebcheck" ? ProcessInfo.processInfo.environment : [:]
    if faults["EB_FAULT_WT_NOFROST"] == "1" {gap=gap.map {_ in 0};gum=gum.map {_ in 0}}
    for i in a.indices {
      guard gainedMask[i] > 0 else {out[i]=a[i];continue}
      let yo=simd_dot(out[i],lw),yn=yo*(1-gap[i])+ya[i]*gap[i]
      var ch=(out[i]-SIMD3(repeating:yo))*(yn/max(yo,1e-4));ch+=((a[i]-SIMD3(repeating:ya[i]))-ch)*(0.5*gap[i])
      let o=clipped(SIMD3(repeating:yn)+ch),m=gainedMask[i]*(1-gum[i])*mix
      out[i]=a[i]*(1-m)+o*m
    }
    return Image(width:image.width,height:image.height,pixels:out)
  }
}

extension TeethLookMath {
  public typealias EyeMeasure=(cs: SIMD3<Double>,Ys: Double,Ys95: Double,h0: Double,L90: Double,L20: Double,s90: Double,nrm: Double)
  public static func measureEyes(_ image: Image,hard: [Bool],landmarks: FaceLandmarks) throws -> EyeMeasure {
    let a=image.pixels,indices=hard.indices.filter {hard[$0]}
    guard indices.count >= 50 else {throw TeethLookPlanner.noOpenMouth}
    let y=a.map {simd_dot($0,lw)},hs=pmap(a,hsv)
    func pct(_ v: [Double],_ q: Double) -> Double {TeethLookMeasure.percentile(v,q)}
    func mean(_ selected: [Int]) -> SIMD3<Double> {selected.reduce(.zero) {$0+a[$1]}/Double(selected.count)}
    var sclera=Set<Int>(),eyeMeans=[Double]()
    for (eye,pupil) in [(landmarks.leftEye,landmarks.leftPupil),(landmarks.rightEye,landmarks.rightPupil)] where eye.count >= 3 {
      let width=eye.map(\.x).max()!-eye.map(\.x).min()!,p=pupil.isEmpty ? eye : pupil,cx=p.map(\.x).reduce(0,+)/Double(p.count),cy=p.map(\.y).reduce(0,+)/Double(p.count)
      let eyeMask=TeethTracker.polygonMask(eye,width:image.width,height:image.height)
      let candidates=a.indices.filter {i in let x=Double(i%image.width),yy=Double(i/image.width);return eyeMask[i] && hs[i].s < 0.35 && hypot(x-cx,yy-cy) > 0.24*width}
      guard candidates.count >= 20 else {continue};let cut=pct(candidates.map {y[$0]},0.5),selected=candidates.filter {y[$0] >= cut}
      eyeMeans.append(selected.map {y[$0]}.reduce(0,+)/Double(selected.count));sclera.formUnion(selected)
    }
    guard let ys=eyeMeans.max(),sclera.count >= 20 else {throw TeethLookPlanner.noOpenMouth}
    let sc=mean(sclera.sorted()),cs=sc-SIMD3(repeating:simd_dot(sc,lw)),ys95=pct(sclera.map {y[$0]},0.95)
    let ymin=indices.map {$0/image.width}.min()!,ymax=indices.map {$0/image.width}.max()!,mid=Double(ymin+ymax)/2
    var bottom=indices.filter {Double($0/image.width) > mid};if bottom.count < 200 {bottom=indices}
    let scores=bottom.map {band(hs[$0].h,45,15,35)*hs[$0].s*(1-y[$0])},cut=pct(scores,0.9)
    let h0=pct(bottom.indices.filter {scores[$0] >= cut}.map {hs[bottom[$0]].h},0.5)
    let l90=pct(indices.map {y[$0]},0.9),l20=pct(indices.map {y[$0]},0.2),s90=pct(indices.map {hs[$0].s},0.9)
    let nrm=pct(indices.map {band(hs[$0].h,h0,20,40)*clamp(hs[$0].s/max(s90,1e-3))*clamp((l90-y[$0])/max(l90-l20,1e-3))},0.95)
    return (cs,ys,ys95,h0,l90,l20,s90,nrm)
  }
  /// The teeth part is independent of the eye crop and uses the same bounded
  /// mouth neighborhood as the picture stage, including every blur's support.
  public static func measureTeeth(_ input: Image,hard inputHard: [Bool],eyes: EyeMeasure,faceHeight fh: Double) throws -> TeethLookK {
    let selected=inputHard.indices.filter {inputHard[$0]}
    guard selected.count >= 50 else {throw TeethLookPlanner.noOpenMouth}
    let pad=Int(max(0.03*fh,2)*3)+1
    let x0=max(0,selected.map {$0%input.width}.min()!-pad),x1=min(input.width-1,selected.map {$0%input.width}.max()!+pad)
    let y0=max(0,selected.map {$0/input.width}.min()!-pad),y1=min(input.height-1,selected.map {$0/input.width}.max()!+pad)
    var pixels=[SIMD3<Double>](),hard=[Bool]()
    for y in y0...y1 {let range=y*input.width+x0...y*input.width+x1;pixels.append(contentsOf:input.pixels[range]);hard.append(contentsOf:inputHard[range])}
    let image=Image(width:x1-x0+1,height:y1-y0+1,pixels:pixels),a=pixels,indices=hard.indices.filter {hard[$0]}
    let y=a.map {simd_dot($0,lw)},hs=pmap(a,hsv),lb=pmap(a,lab)
    func pct(_ v: [Double],_ q: Double) -> Double {TeethLookMeasure.percentile(v,q)}
    let eroded=TeethTracker.morphology(hard.map {$0 ? 1 : 0},width:image.width,height:image.height,radius:max(Int(0.01*fh),1),maximum:false)
    var core=indices.filter {eroded[$0] > 0};if core.count < 200 {core=indices}
    let family=core.filter {hs[$0].h >= 15 && hs[$0].h <= 60};guard !family.isEmpty else {throw TeethLookPlanner.noOpenMouth}
    // All selected hues are in 15...60: circular median equals their ordinary median.
    let hc=pct(family.map {hs[$0].h},0.5),brightCut=pct(indices.map {lb[$0].x},0.7),bright=indices.filter {lb[$0].x >= brightCut}
    func linearSat(_ i: Int) -> Double {let c=a[i];return hsv(SIMD3(pow(c.x,2.4),pow(c.y,2.4),pow(c.z,2.4))).s}
    let stain=TeethLookK.Stain(hc:hc,left:27,right:21,clean_sat:pct(bright.map(linearSat),0.5),stain_sat:pct(family.map(linearSat),0.95),cleanC:pct(bright.map {hypot(lb[$0].y,lb[$0].z)},0.5),Lclean:pct(bright.map {lb[$0].x},0.5),Yclean:pct(bright.map {y[$0]},0.5))
    let cleaned=self.stain(image,mask:hard.map {$0 ? 1 : 0},k:stain,faceHeight:fh),th=indices.reduce(SIMD3<Double>.zero) {$0+cleaned.pixels[$1]}/Double(indices.count),yt=simd_dot(th,lw),ct=th-SIMD3(repeating:yt)
    return TeethLookK(Yt:yt,ct:[ct.x,ct.y,ct.z],cs:[eyes.cs.x,eyes.cs.y,eyes.cs.z],Ys:eyes.Ys,Ys95:eyes.Ys95,h0:eyes.h0,L90:eyes.L90,L20:eyes.L20,s90:eyes.s90,nrm:eyes.nrm,his:stain)
  }
  public static func measure(_ image: Image,hard: [Bool],landmarks: FaceLandmarks,faceHeight: Double) throws -> TeethLookK {
    let eyes=try measureEyes(image,hard:hard,landmarks:landmarks)
    return try measureTeeth(image,hard:hard,eyes:eyes,faceHeight:faceHeight)
  }
}
