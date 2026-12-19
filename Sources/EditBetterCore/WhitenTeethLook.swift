import Foundation

public struct TeethSamples: Sendable {
  public struct Pixel: Sendable {
    public var x,y: Int
    public var analysis,entry: ColorMath.RGB
    public init(x: Int,y: Int,analysis: ColorMath.RGB,entry: ColorMath.RGB) { self.x=x;self.y=y;self.analysis=analysis;self.entry=entry }
  }
  public var pixels: [Pixel]
  public var landmarks: FaceLandmarks
  public var teeth: [FacePoint]
  public var time: Time
  public init(pixels: [Pixel],landmarks: FaceLandmarks,teeth: [FacePoint],time: Time) { self.pixels=pixels;self.landmarks=landmarks;self.teeth=teeth;self.time=time }
}
public struct TeethLook: Codable, Equatable, Sendable {
  public var cs,ct,cStain: SIMD2<Double>
  public var Ys,Ys95,Yt,L90,L20: Double
  public var teethCount,eyeCount,stainCount: Int
  public var time: Time
  public init(cs: SIMD2<Double>,ct: SIMD2<Double>,cStain: SIMD2<Double>,Ys: Double,Ys95: Double,Yt: Double,L90: Double,L20: Double,teethCount: Int=0,eyeCount: Int=0,stainCount: Int=0,time: Time = .zero) {
    self.cs=cs;self.ct=ct;self.cStain=cStain;self.Ys=Ys;self.Ys95=Ys95;self.Yt=Yt;self.L90=L90;self.L20=L20;self.teethCount=teethCount;self.eyeCount=eyeCount;self.stainCount=stainCount;self.time=time
  }
}
public struct WhitenTeethTuning: Codable, Equatable, Sendable {
  public var liftD=0.035,chromaMatch=1.0,ceilingPull=0.0,bandFull=20.0,bandEdge=40.0,stainSat=0.95,stainLift=0.06,darkSat=0.0
  public init() {}
  public static let current: WhitenTeethTuning = {
    var t=WhitenTeethTuning()
    t.liftD=0;t.chromaMatch=1.2;t.ceilingPull=1;t.bandFull=10;t.bandEdge=17.8125
    t.stainSat=0.246875;t.stainLift=0;t.darkSat=0.3125
    return t
  }()
}
public enum WhitenTeethMapping {
  public static func payloads(_ look: TeethLook,_ t: WhitenTeethTuning) -> (wheels: WheelsParams,hueSat: HueSatParams) {
    let dc=t.chromaMatch*(look.cs-look.ct),amount=hypot(dc.x,dc.y)
    let dy=min(look.Yt+t.liftD,look.Ys)-look.Yt
    var wheels=WheelsParams()
    wheels.global.angle=amount < 1e-9 ? 0 : ColorMath.periodicDegrees(atan2(dc.y,dc.x)*180 / .pi)
    wheels.global.amount=amount;wheels.global.brightness=dy
    wheels.highlights.brightness = -t.ceilingPull*max(0,look.L90+dy-look.Ys95)
    let stain=look.cStain+dc
    let h0=hypot(look.cStain.x,look.cStain.y) < 1e-9 || amount < 1e-9 || hypot(stain.x,stain.y) < 1e-9 ? 0 : ColorMath.periodicDegrees(atan2(stain.y,stain.x)*180 / .pi)
    let offsets=[-t.bandEdge,-t.bandFull,t.bandFull,t.bandEdge]
    func curve(_ values: [Double]) -> Curve {
      Curve(points:zip(offsets,values).map { CurvePoint(x:ColorMath.periodicDegrees(h0+$0.0),y:$0.1) }.sorted { $0.x < $1.x })
    }
    var hue=HueSatParams()
    hue.hueVsSat=curve([1,1-t.stainSat,1-t.stainSat,1])
    hue.hueVsLuma=curve([0,t.stainLift,t.stainLift,0])
    if t.darkSat != 0,look.L90-look.L20 >= 1e-6 {
      hue.lumaVsSat=Curve(points:[.init(x:look.L20+dy,y:1-t.darkSat),.init(x:look.L90+dy,y:1)])
    }
    return (wheels,hue)
  }
}
public enum TeethLookMeasure {
  // Check-only override. Production leaves this nil and never reads environment variables.
  public nonisolated(unsafe) static var saturationGuardForChecks: Bool? = nil
  public struct Selection: Sendable {
    public var look: TeethLook
    public var hard,core,stain,sclera: [Int]
  }
  public static func measure(_ samples: TeethSamples) -> TeethLook? { selection(samples)?.look }
  public static func percentile(_ values: [Double],_ fraction: Double) -> Double {
    guard !values.isEmpty else { return .nan }
    let v=values.sorted(),p=Double(v.count-1)*fraction,i=Int(p)
    return v[i]+(v[min(i+1,v.count-1)]-v[i])*(p-Double(i))
  }
  public static func hsv(_ rgb: ColorMath.RGB) -> (hue: Double,sat: Double) {
    let hi=max(rgb.x,max(rgb.y,rgb.z)),lo=min(rgb.x,min(rgb.y,rgb.z)),span=hi-lo
    var h=0.0
    if span > 1e-6 {
      if hi == rgb.x { h=(rgb.y-rgb.z)/span }
      else if hi == rgb.y { h=(rgb.z-rgb.x)/span+2 }
      else { h=(rgb.x-rgb.y)/span+4 }
      h=ColorMath.periodicDegrees(h*60)
    }
    return (h,hi > 0 ? span/max(hi,1e-6) : 0)
  }
  public static func inside(x: Double,y: Double,polygon: [FacePoint]) -> Bool {
    guard polygon.count >= 3 else { return false }
    var result=false,j=polygon.count-1
    for i in polygon.indices {
      let a=polygon[i],b=polygon[j]
      if (a.y > y) != (b.y > y),x < (b.x-a.x)*(y-a.y)/(b.y-a.y)+a.x { result.toggle() }
      j=i
    }
    return result
  }
  private static func band(_ hue: Double) -> Double {
    let d=abs((ColorMath.periodicDegrees(hue-45+180))-180)
    if d <= 15 { return 1 };if d >= 35 { return 0 }
    return 0.5*(1+cos(.pi*(d-15)/20))
  }
  public static func selection(_ s: TeethSamples) -> Selection? {
    guard s.pixels.allSatisfy({ p in (0..<3).allSatisfy { p.analysis[$0].isFinite && p.entry[$0].isFinite } }) else { return nil }
    let a=s.pixels.map { hsv($0.analysis) }
    let y=s.pixels.map { ColorMath.luma($0.analysis) }
    let polygon=s.pixels.indices.filter { inside(x:Double(s.pixels[$0].x),y:Double(s.pixels[$0].y),polygon:s.teeth) }
    func colorOK(_ i: Int) -> Bool { (2...80).contains(a[i].hue) || a[i].sat < 0.22 }
    let eligible=polygon.filter(colorOK)
    guard !eligible.isEmpty else { return nil }
    var histogram=[Double](repeating:0,count:256)
    for i in eligible where (0...1).contains(y[i]) { histogram[min(255,Int(y[i]*256))] += 1 }
    let count=histogram.reduce(0,+)
    guard count > 0 else { return nil }
    let total=histogram.enumerated().reduce(0.0) { $0+Double($1.offset)*$1.element/count }
    var weight=0.0,moment=0.0,best = -Double.infinity,threshold=0
    for i in 0..<256 {
      let p=histogram[i]/count;weight+=p;moment+=Double(i)*p
      let variance=pow(total*weight-moment,2)/(weight*(1-weight)+1e-12)
      if variance > best { best=variance;threshold=i }
    }
    let t=Double(threshold)/255
    let core=polygon.filter { colorOK($0) && y[$0] > t }
    // MaxFilter(21) is a square in native plane pixels. Row intervals avoid
    // allocating a whole 6K picture or comparing every candidate with every core.
    var rows=[Int:[Int]]()
    for i in core { rows[s.pixels[i].y,default:[]].append(s.pixels[i].x) }
    for row in Array(rows.keys) { rows[row]!.sort() }
    func near(_ i: Int) -> Bool {
      let p=s.pixels[i]
      for row in (p.y-10)...(p.y+10) {
        guard let xs=rows[row] else { continue }
        var lo=0,hi=xs.count
        while lo < hi { let m=(lo+hi)/2;if xs[m] < p.x-10 { lo=m+1 } else { hi=m } }
        if lo < xs.count,xs[lo] <= p.x+10 { return true }
      }
      return false
    }
    let stain=polygon.filter { (5...60).contains(a[$0].hue) && a[$0].sat > 0.15 && y[$0] > 0.5*t && near($0) }
    let hard=Array(Set(core).union(stain)).sorted()
    // Parted lips without visible teeth can pass the mouth gate and Otsu.
    // Real teeth median saturation 0.094-0.251; F4 lip line 0.537.
    guard hard.count >= 200,
      percentile(hard.map { a[$0].sat },0.5) <= 0.37 || saturationGuardForChecks == false else { return nil }
    var sclera=[Int](),eyeMeans=[Double]()
    for (eye,pupil) in [(s.landmarks.leftEye,s.landmarks.leftPupil),(s.landmarks.rightEye,s.landmarks.rightPupil)] {
      guard let minX=eye.map(\.x).min(),let maxX=eye.map(\.x).max(),maxX > minX else { continue }
      let centrePoints=pupil.isEmpty ? eye : pupil
      let cx=centrePoints.map(\.x).reduce(0,+)/Double(centrePoints.count),cy=centrePoints.map(\.y).reduce(0,+)/Double(centrePoints.count)
      let candidates=s.pixels.indices.filter {
        let p=s.pixels[$0]
        return a[$0].sat < 0.35 && inside(x:Double(p.x),y:Double(p.y),polygon:eye) &&
          hypot(Double(p.x)-cx,Double(p.y)-cy) > 0.24*(maxX-minX)
      }
      guard candidates.count >= 20 else { continue }
      let median=percentile(candidates.map { y[$0] },0.5),kept=candidates.filter { y[$0] >= median }
      eyeMeans.append(kept.map { ColorMath.luma(s.pixels[$0].entry) }.reduce(0,+)/Double(kept.count))
      sclera += kept
    }
    sclera=Array(Set(sclera)).sorted()
    guard let Ys=eyeMeans.max(),sclera.count >= 20 else { return nil }
    func mean(_ indices: [Int]) -> ColorMath.RGB { indices.reduce(.zero) { $0+s.pixels[$1].entry }/Double(indices.count) }
    let mid=((s.landmarks.innerLips.map(\.y).min() ?? 0)+(s.landmarks.innerLips.map(\.y).max() ?? 0))/2
    var bottom=hard.filter { Double(s.pixels[$0].y) > mid }
    if bottom.count < 200 { bottom=hard }
    func score(_ i: Int) -> Double { band(a[i].hue)*a[i].sat*(1-y[i]) }
    let cutoff=percentile(bottom.map(score),0.9),stained=bottom.filter { score($0) >= cutoff }
    let chromas=stained.map { ColorMath.chroma(s.pixels[$0].entry) },teethMean=mean(hard)
    let look=TeethLook(cs:ColorMath.chroma(mean(sclera)),ct:ColorMath.chroma(teethMean),
      cStain:.init(percentile(chromas.map(\.x),0.5),percentile(chromas.map(\.y),0.5)),
      Ys:Ys,Ys95:percentile(sclera.map { ColorMath.luma(s.pixels[$0].entry) },0.95),Yt:ColorMath.luma(teethMean),
      L90:percentile(hard.map { ColorMath.luma(s.pixels[$0].entry) },0.9),L20:percentile(hard.map { ColorMath.luma(s.pixels[$0].entry) },0.2),
      teethCount:hard.count,eyeCount:sclera.count,stainCount:stained.count,time:s.time)
    return Selection(look:look,hard:hard,core:core,stain:stain,sclera:sclera)
  }
}

/// Frozen NEW E+ per-clip measurements, encoded without rounding in the project.
public struct TeethLookK: Codable, Equatable, Sendable {
  public struct Stain: Codable, Equatable, Sendable {
    public var hc,left,right,clean_sat,stain_sat,cleanC,Lclean,Yclean: Double
    public init(hc: Double,left: Double,right: Double,clean_sat: Double,stain_sat: Double,cleanC: Double,Lclean: Double,Yclean: Double) {
      self.hc=hc;self.left=left;self.right=right;self.clean_sat=clean_sat;self.stain_sat=stain_sat;self.cleanC=cleanC;self.Lclean=Lclean;self.Yclean=Yclean
    }
  }
  public var Yt: Double
  public var ct,cs: [Double]
  public var Ys,Ys95,h0,L90,L20,s90,nrm: Double
  public var his: Stain
  public init(Yt: Double,ct: [Double],cs: [Double],Ys: Double,Ys95: Double,h0: Double,L90: Double,L20: Double,s90: Double,nrm: Double,his: Stain) {
    self.Yt=Yt;self.ct=ct;self.cs=cs;self.Ys=Ys;self.Ys95=Ys95;self.h0=h0;self.L90=L90;self.L20=L20;self.s90=s90;self.nrm=nrm;self.his=his
  }
}
public struct WhitenTeethParams: Codable, Equatable, Sendable {
  public var target: FaceTarget
  public var look: TeethLookK
  public var mix: Double
  /// Face height (source pixels) measured with the look at apply time; scales the look's blurs (TEETH-FCP F1).
  /// Absent on rows saved before it, so their project bytes are unchanged.
  public var faceHeight: Double? = nil
  public init(target: FaceTarget,look: TeethLookK,mix: Double=1,faceHeight: Double?=nil) { self.target=target;self.look=look;self.mix=mix;self.faceHeight=faceHeight }
}
