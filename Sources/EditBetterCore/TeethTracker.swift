import CoreImage
import Foundation
import CoreGraphics
import simd
import Darwin

public struct TeethBitmap: Codable, Equatable, Sendable {
  public var width, height: Int
  public var x, y, scale: Double
  public var yScale: Double? = nil
  public let bytes: Data
  public let digest: String
  public init(width: Int,height: Int,x: Double,y: Double,scale: Double,bytes: Data) {
    self.width=width;self.height=height;self.x=x;self.y=y;self.scale=scale;self.bytes=bytes
    digest=TeethModels.hex(bytes)
  }
  /// Plane-space pixel centres, with zero beyond the cropped bitmap.
  public func sample(x px: Double,y py: Double) -> Double {
    guard width > 0,height > 0,scale > 0,bytes.count == width*height else { return 0 }
    let u=(px-x)/scale-0.5,v=(py-y)/(yScale ?? scale)-0.5,ix=Int(floor(u)),iy=Int(floor(v)),a=u-Double(ix),b=v-Double(iy)
    func read(_ xx: Int,_ yy: Int) -> Double { xx >= 0 && xx < width && yy >= 0 && yy < height ? Double(bytes[yy*width+xx])/255 : 0 }
    return (read(ix,iy)*(1-a)+read(ix+1,iy)*a)*(1-b)+(read(ix,iy+1)*(1-a)+read(ix+1,iy+1)*a)*b
  }
}
public struct TeethMaskFrame: Equatable, Sendable {
  public var bitmap: TeethBitmap?, gain: Double
  public var reason: String?
  public init(bitmap: TeethBitmap?,gain: Double,reason: String?=nil) { self.bitmap=bitmap;self.gain=gain;self.reason=reason }
}
public struct TeethRecord: Codable, Equatable, Sendable {
  public var index: Int
  public var time, duration: Time
  public var metrics: TeethMetrics
  public var bitmap: TeethBitmap?
  public var reason: String?
  // Absent in every pre-TI1027 record. Do not encode a new field on legacy rows:
  // their payloads and frozen version-4 goldens must remain byte-for-byte identical.
  public var finalCutReaderVersion: String? = nil
  public var readerVersion: String {finalCutReaderVersion ?? "4"}
  public init(index: Int,time: Time,duration: Time,metrics: TeethMetrics,bitmap: TeethBitmap?=nil,reason: String?=nil) {
    self.index=index;self.time=time;self.duration=duration;self.metrics=metrics;self.bitmap=bitmap;self.reason=reason
  }
}
/// Route 1, frozen K2. Model state is process-owned; each stretch owns its bank.
public enum TeethTracker {
  public static let trackerVersion="5"
  private static let timingLock=NSLock()
  private nonisolated(unsafe) static var timingHook: (@Sendable (String,Double) -> Void)?
  @_spi(Checks) public static var timingForChecks: (@Sendable (String,Double) -> Void)? {
    get {timingLock.withLock {timingHook}}
    set {timingLock.withLock {timingHook=newValue}}
  }
  /// W6 profile timer: inert (one nil test) unless a check installed `timingForChecks`.
  @inline(__always) static func timed<T>(_ name: String,_ body: () throws -> T) rethrows -> T {
    guard let trace=timingForChecks else { return try body() }
    let start=CFAbsoluteTimeGetCurrent();defer {trace(name,CFAbsoluteTimeGetCurrent()-start)}
    return try body()
  }
  struct Grid: Sendable {
    var width, height: Int
    var values: [Float]
    init(_ width: Int,_ height: Int,_ values: [Float]) { self.width=width;self.height=height;self.values=values }
  }
  struct Square: Sendable { var x,y,side: Int;var rect: CGRect { CGRect(x:x,y:y,width:side,height:side) } }
  struct Memory { var features: TeethTensor;var pointer,low: [Float];var score: Float }
  /// The same separable triangle filter serves frame crops and seed masks.
  static func resize(_ image: Grid,width: Int,height: Int,antialias requested: Bool) -> Grid {
    let trace=timingForChecks,start=timingForChecks == nil ? 0 : CFAbsoluteTimeGetCurrent()
    defer {trace?(requested ? "resizeAA" : "resizeBilinear",CFAbsoluteTimeGetCurrent()-start)}
    let antialias=requested && !(ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_TEETH_PLAINRESIZE"] == "1")
    let wx=weights(image.width,width,antialias:antialias),wy=weights(image.height,height,antialias:antialias)
    var tmp=[Float](repeating:0,count:image.height*width),out=[Float](repeating:0,count:width*height)
    for y in 0..<image.height { for x in 0..<width { var v: Float=0;for (j,w) in wx[x] { v+=image.values[y*image.width+j]*w };tmp[y*width+x]=v } }
    for y in 0..<height { for x in 0..<width { var v: Float=0;for (j,w) in wy[y] { v+=tmp[j*width+x]*w };out[y*width+x]=v } }
    return Grid(width,height,out)
  }
  /// The separable triangle filter's taps: ONE source for `resize` and the W6 crop resampler.
  static func weights(_ ni: Int,_ no: Int,antialias: Bool) -> [[(Int,Float)]] {
    let scale=Double(ni)/Double(no),support=antialias ? max(scale,1) : 1
    return (0..<no).map { i in
      if !antialias {
        let s=max(0,(Double(i)+0.5)*scale-0.5),lo=min(Int(floor(s)),ni-1),hi=min(lo+1,ni-1),a=Float(s-Double(lo))
        return [(lo,1-a),(hi,a)]
      }
      let c=scale*(Double(i)+0.5),a=max(Int(c-support+0.5),0),b=min(Int(c+support+0.5),ni)
      let v=(a..<b).map { j in (j,max(0,1-abs((Double(j)-c+0.5)/support))) },sum=v.reduce(0) { $0+$1.1 }
      return v.map { ($0.0,Float($0.1/sum)) }
    }
  }
  /// W6 A1: exact crop → 1024² RGB8 for the models. The SAME arithmetic as the pre-W6 path (`legacyRGBForChecks`):
  /// integer analysis code → Float, horizontal then vertical triangle filter with the same Float weights in the same tap
  /// order, separate Float multiply and add per tap (no fused multiply-add, no re-association), round half-even, clamp.
  /// The three channels run side by side in SIMD lanes, each lane its own IEEE operation, so every byte is unchanged.
  /// Flattened taps are cached per input size for one read (bounded); the row buffer is reused.
  final class Resampler: @unchecked Sendable {
    struct Taps { var start=[Int](),count=[Int](),index=[Int](),weight=[Float]() }
    private var taps=[Int:Taps](),scratch=[SIMD4<Float>]()
    let antialias=ProcessInfo.processInfo.processName != "ebcheck" || ProcessInfo.processInfo.environment["EB_FAULT_TEETH_PLAINRESIZE"] != "1"
    func taps(_ ni: Int) -> Taps {
      if let t=taps[ni] { return t }
      var t=Taps()
      for row in TeethTracker.weights(ni,1024,antialias:antialias) {
        t.start.append(t.index.count);t.count.append(row.count)
        for (j,w) in row { t.index.append(j);t.weight.append(w) }
      }
      if taps.count >= 16 { taps.removeAll(keepingCapacity:true) }
      taps[ni]=t;return t
    }
    func rgb(_ crop: FaceAnalyzer.CropCodes) -> [UInt8] {
      TeethTracker.timed("cropRGB8") {
        let w=crop.width,h=crop.height,n=1024,wx=taps(w),wy=taps(h)
        if scratch.count < h*n { scratch=[SIMD4<Float>](repeating:.zero,count:h*n) }
        var result=[UInt8](repeating:0,count:n*n*3)
        crop.codes.withUnsafeBufferPointer { c in scratch.withUnsafeMutableBufferPointer { t in result.withUnsafeMutableBufferPointer { out in
          wx.index.withUnsafeBufferPointer { xi in wx.weight.withUnsafeBufferPointer { xw in wy.index.withUnsafeBufferPointer { yi in wy.weight.withUnsafeBufferPointer { yw in
            for y in 0..<h {
              let row=y*w*3,dst=y*n
              for x in 0..<n {
                var v=SIMD4<Float>.zero
                for k in wx.start[x]..<wx.start[x]+wx.count[x] {
                  let p=row+xi[k]*3,px=SIMD4<Float>(Float(c[p]),Float(c[p+1]),Float(c[p+2]),0)
                  v+=px*SIMD4<Float>(repeating:xw[k])
                }
                t[dst+x]=v
              }
            }
            var acc=[SIMD4<Float>](repeating:.zero,count:n)
            acc.withUnsafeMutableBufferPointer { a in
              for y in 0..<n {
                for x in 0..<n { a[x] = .zero }
                for k in wy.start[y]..<wy.start[y]+wy.count[y] {
                  let src=yi[k]*n,weight=SIMD4<Float>(repeating:yw[k])
                  for x in 0..<n { a[x]+=t[src+x]*weight }
                }
                let o=y*n*3
                for x in 0..<n { let v=a[x];for ch in 0..<3 { out[o+x*3+ch]=UInt8(min(255,max(0,v[ch].rounded(.toNearestOrEven)))) } }
              }
            }
          } } } }
        } } }
        return result
      }
    }
  }
  static func bf16(_ a: [Float]) -> [Float] {
    a.map { v in guard !v.isNaN else { return v };let u=v.bitPattern;return Float(bitPattern:(u &+ 0x7fff &+ ((u>>16)&1)) & 0xffff0000) }
  }
  static func image(_ rgb: [UInt8],model: TeethModels,ep: Bool) throws -> [String:TeethTensor] {
    guard rgb.count == 1024*1024*3 else { throw TeethReadError.unreadableBlock("RGB size") }
    let name=ep ? "easyportrait" : "edgetam_img",mean=model.constants[name+"_mean"]!.values,std=model.constants[name+"_std"]!.values
    let input=timed(ep ? "EPnormalize" : "trackerNormalize") { () -> [Float] in
      var input=[Float](repeating:0,count:rgb.count)
      for i in 0..<(1024*1024) { for c in 0..<3 { input[c*1024*1024+i]=(Float(rgb[i*3+c])/(ep ? 1 : 255)-mean[c])/std[c] } }
      return input
    }
    return try model.run(ep ? "easyportrait_1024_fp32" : "edgetam_img",["image":TeethTensor([1,3,1024,1024],input)])
  }
  static func probability(_ rgb: [UInt8],model: TeethModels) throws -> Grid {
    let lg=try image(rgb,model:model,ep:true)["logits"]!.values,n=1024*1024
    return timed("EPsoftmax") {
      var out=[Float](repeating:0,count:n)
      for i in 0..<n { var mx = -Float.infinity;for c in 0..<8 { mx=max(mx,lg[c*n+i]) };var sum: Float=0;for c in 0..<8 { sum+=exp(lg[c*n+i]-mx) };out[i]=exp(lg[7*n+i]-mx)/sum }
      return Grid(1024,1024,out)
    }
  }
  static func transposeFeature(_ a: [Float],toTokens: Bool) -> [Float] {
    var out=[Float](repeating:0,count:a.count)
    for c in 0..<256 { for i in 0..<4096 { if toTokens { out[i*256+c]=a[c*4096+i] } else { out[c*4096+i]=a[i*256+c] } } };return out
  }
  static func decode(_ pix: TeethTensor,_ dense: TeethTensor,_ im: [String:TeethTensor],model m: TeethModels) throws -> [String:TeethTensor] {
    try m.run("edgetam_dec",["emb":pix,"pe":m.constants["image_pe"]!,"sparse":m.constants["sparse_no_points"]!,"dense":dense,"hr0":im["hr0"]!,"hr1":im["hr1"]!])
  }
  static func pointer(_ token: [Float],object: Bool,model m: TeethModels) throws -> [Float] {
    let p=try m.run("edgetam_objptr",["token":TeethTensor([1,256],token)])["ptr"]!.values
    return object ? p : m.constants["no_obj_ptr"]!.values
  }
  static func memory(_ feat: TeethTensor,_ mask: [Float],model m: TeethModels) throws -> (features: TeethTensor,position: [Float]) {
    let o=try m.run("edgetam_memenc",["pix":feat,"mask":TeethTensor([1,1,1024,1024],mask)])
    let p=try m.run("edgetam_perc",["x":o["feat"]!,"pos":o["pos"]!])
    return (TeethTensor.noCopyFault ? p["lat"]! : TeethTensor([512,64],bf16(p["lat"]!.values)),p["latpos"]!.values)
  }
  static func stretch(count: Int,seed: Int,mask: Grid,model m: TeethModels,frame: (Int) throws -> [UInt8],consume: (Int,Grid,Float) throws -> Void) throws {
    let seedMask=resize(mask,width:1024,height:1024,antialias:true).values.map { $0 >= 0.5 ? Float(1) : 0 }
    let im=try image(frame(seed),model:m,ep:false)
    let low=resize(Grid(1024,1024,seedMask.map {$0*20-10}),width:256,height:256,antialias:true)
    let dense=try m.run("edgetam_maskprompt",["mask":TeethTensor([1,1,1024,1024],seedMask)])["dense"]!
    let dec=try decode(im["feat"]!,dense,im,model:m)
    var ptr=try pointer(Array(dec["tokens"]!.values[0..<256]),object:dec["objscore"]!.values[0] > 0,model:m)
    let hasMask=seedMask.contains(1);if !hasMask { ptr=m.constants["no_obj_ptr"]!.values }
    let high=resize(low,width:1024,height:1024,antialias:false).values.map { $0 > 0 ? Float(10) : -10 }
    let mem=try memory(im["feat"]!,high,model:m),position=mem.position
    let initial=Memory(features:mem.features,pointer:ptr,low:low.values,score:hasMask ? 10 : -10)
    try consume(seed,low,initial.score)
    var bank=[Int:Memory]()
    let currentPosition=TeethTensor([1,4096,256],transposeFeature(m.constants["vision_pos_64"]!.values,toTokens:true))
    for reverse in [false,true] {
      let order=reverse ? Array(stride(from:seed-1,through:0,by:-1)) : Array((seed+1)..<count)
      for f in order {
        try Task.checkCancellation()
        let im=try image(frame(f),model:m,ep:false)
        var memories=[(0,initial)]
        for t in 1...6 { let prev=reverse ? f+(7-t) : f-(7-t);if let v=bank[prev] { memories.append((t,v)) } }
        var tokens=[Float](),positions=[Float]();tokens.reserveCapacity(3648*64);positions.reserveCapacity(3648*64)
        for (t,v) in memories {
          tokens+=v.features.values;let temporal=m.constants["maskmem_tpos_enc"]!.values
          positions+=position.indices.map { position[$0]+temporal[(6-t)*64+$0%64] }
        }
        var pointers=initial.pointer
        for td in 1..<min(count,16) { let q=reverse ? f+td : f-td;if q < 0 || q >= count { break };if let v=bank[q] { pointers+=v.pointer } }
        tokens+=pointers;positions += [Float](repeating:0,count:pointers.count)
        let n=tokens.count/64
        guard n <= 3648 else { throw TeethReadError.prediction("memory bank overflow") }
        tokens += [Float](repeating:0,count:(3648-n)*64);positions += [Float](repeating:0,count:(3648-n)*64)
        var kc=[Float](repeating:1,count:3648*128),ks=[Float](repeating:0,count:3648*128)
        for k in memories.indices { let first=(k*512+256)*128;kc.replaceSubrange(first..<first+256*128,with:m.constants["memattn_key_cos"]!.values);ks.replaceSubrange(first..<first+256*128,with:m.constants["memattn_key_sin"]!.values) }
        let kb=[Float](repeating:0,count:n)+[Float](repeating:-1e4,count:3648-n)
        let a=try m.run("edgetam_memattn",["curr":TeethTensor([1,4096,256],transposeFeature(im["feat"]!.values,toTokens:true)),"curr_pos":currentPosition,"memory":TeethTensor([1,3648,64],tokens),"memory_pos":TeethTensor([1,3648,64],positions),"kc":TeethTensor([3648,128],kc),"ks":TeethTensor([3648,128],ks),"kbias":TeethTensor([1,1,3648],kb)])["out"]!
        let d=try decode(TeethTensor([1,256,64,64],transposeFeature(a.values,toTokens:false)),m.constants["dense_no_mask"]!,im,model:m)
        let iou=d["iou"]!.values;var best=1;for i in 2...3 where iou[i] > iou[best] { best=i }
        let score=d["objscore"]!.values[0],object=score > 0
        let lo=object ? Array(d["masks"]!.values[best*256*256..<(best+1)*256*256]) : [Float](repeating:-1024,count:256*256)
        let pointer=try pointer(Array(d["tokens"]!.values[best*256..<(best+1)*256]),object:object,model:m)
        let high=resize(Grid(256,256,lo),width:1024,height:1024,antialias:false).values.map { Float(1/(1+exp(-Double($0))))*20-10 }
        let mem=try memory(im["feat"]!,high,model:m)
        bank[f]=Memory(features:mem.features,pointer:pointer,low:lo,score:score)
        try consume(f,Grid(256,256,lo),score)
      }
    }
  }
}

extension TeethTracker {
  static func morphology(_ image: [Float],width: Int,height: Int,radius: Int,maximum: Bool) -> [Float] {
    guard radius > 0 else {return image}
    // A monotone deque is the exact min/max window in linear time; it serves
    // both Route 1's binary morphology and the sampled-mask control filters.
    func pass(_ input: [Float],horizontal: Bool) -> [Float] {
      let length=horizontal ? width : height,lines=horizontal ? height : width
      var out=[Float](repeating:0,count:input.count),queue=[Int](repeating:0,count:length)
      for line in 0..<lines {
        var head=0,tail=0,next=0
        func offset(_ p: Int) -> Int {horizontal ? line*width+p : p*width+line}
        for position in 0..<length {
          let right=min(length-1,position+radius)
          while next <= right {
            let value=input[offset(next)]
            while tail > head {
              let old=input[offset(queue[tail-1])]
              if maximum ? old <= value : old >= value {tail-=1} else {break}
            }
            queue[tail]=next;tail+=1;next+=1
          }
          while head < tail,queue[head] < position-radius {head+=1}
          out[offset(position)]=input[offset(queue[head])]
        }
      }
      return out
    }
    return pass(pass(image,horizontal:true),horizontal:false)
  }
  static func components(_ mask: [Bool],width: Int,height: Int) -> [[Int]] {
    var seen=[Bool](repeating:false,count:mask.count),result=[[Int]]()
    for start in mask.indices where mask[start] && !seen[start] {
      var queue=[start],cursor=0;seen[start]=true
      while cursor < queue.count {
        let i=queue[cursor],x=i%width,y=i/width;cursor+=1
        for yy in max(0,y-1)...min(height-1,y+1) { for xx in max(0,x-1)...min(width-1,x+1) {
          let j=yy*width+xx;if mask[j] && !seen[j] { seen[j]=true;queue.append(j) }
        } }
      }
      result.append(queue)
    };return result
  }
  static func dilate(_ a: [Bool],width: Int,height: Int,radius: Int) -> [Bool] { morphology(a.map {$0 ? 1 : 0},width:width,height:height,radius:radius,maximum:true).map {$0 > 0} }
  static func speck(_ a: [Bool],width: Int,height: Int) -> [Bool] {
    let pieces=components(a,width:width,height:height),largest=pieces.map(\.count).max() ?? 0
    var out=[Bool](repeating:false,count:a.count)
    for p in pieces where Double(p.count) >= 0.04*Double(largest) { for i in p { out[i]=true } };return out
  }
  static func gaussian1(_ a: Grid) -> Grid {
    var taps=(-3...3).map { Float(exp(-0.5*Double($0*$0))) };let sum=taps.reduce(0,+);taps=taps.map {$0/sum}
    var tmp=a.values,out=a.values
    for y in 0..<a.height { for x in 0..<a.width { var v: Float=0;for k in -3...3 { v+=a.values[y*a.width+min(a.width-1,max(0,x+k))]*taps[k+3] };tmp[y*a.width+x]=v } }
    for y in 0..<a.height { for x in 0..<a.width { var v: Float=0;for k in -3...3 { v+=tmp[min(a.height-1,max(0,y+k))*a.width+x]*taps[k+3] };out[y*a.width+x]=min(1,max(0,v)) } }
    return Grid(a.width,a.height,out)
  }
  static func percentile(_ a: [Double],_ q: Double) -> Double {
    guard !a.isEmpty else { return 0 };let s=a.sorted(),p=Double(s.count-1)*q,i=Int(p),f=p-Double(i)
    return s[i]*(1-f)+s[min(i+1,s.count-1)]*f
  }
  // OpenCV COLOR_RGB2LAB(float32) uses a quantized 33^3 sRGB/D65 LUT,
  // rather than the analytic conversion. Keep its integer interpolation and
  // soft-cbrt rounding: a small Lab difference can include a whole extra piece.
  // Sources/notices: docs/WO11-TEETH-ATTRIBUTION.md. LOOK remains gamma 2.4.
  private static let toothLabNodes: [SIMD3<Int32>] = {
    let gamma=(0..<33).map {i -> Float in let x=Double(i)/32;return Float(x <= 0.04045 ? x/12.92 : pow((x+0.055)/1.055,2.4))}
    let matrix: [[Double]]=[[0.412453,0.357580,0.180423],[0.212671,0.715160,0.072169],[0.019334,0.119193,0.950227]]
    let white=[0.950456,1.0,1.088754]
    let coefficients=(0..<3).map {j in matrix[j].map {Float($0/white[j])}}
    let rootBits: [UInt64]=[0x4046a09e6653ba70,0x406808f46c6116e0,0x405dca97439cae14,0x402add70d2827500,0x3fc4f15f83f55d2d,0x402d9e20660edb21,0x4062ff15c0285815,0x406510d06a8112ce,0x4040fecbc9e2c375]
    let rootCoefficients=rootBits.map {Double(bitPattern:$0)}
    func softCubeRoot(_ x: Float) -> Float {
      guard x != 0 else {return 0}
      let bits=x.bitPattern,ex=Int((bits>>23)&255)-127
      var sh=ex%3;if sh >= 0 {sh-=3}
      let exponent=(ex-sh)/3-1
      var f=Double(bitPattern:UInt64(sh+1023)<<52 | UInt64(bits&0x7fffff)<<29)
      let a=rootCoefficients
      f=((((a[0]*f+a[1])*f+a[2])*f+a[3])*f+a[4])/((((a[5]*f+a[6])*f+a[7])*f+a[8])*f+1)
      return Float(bitPattern:UInt32(exponent+127)<<23 | UInt32((f.bitPattern&0xfffffffffffff)>>29))
    }
    let threshold=Float(216)/Float(24389),scale=Float(841)/Float(108),bias=Float(16)/Float(116)
    func curve(_ x: Float) -> Float {x > threshold ? softCubeRoot(x) : bias.addingProduct(x,scale)}
    var nodes=[SIMD3<Int32>]();nodes.reserveCapacity(33*33*33)
    for r in 0..<33 {for g in 0..<33 {for b in 0..<33 {
      let xyz=coefficients.map {(gamma[b]*$0[2]+gamma[g]*$0[1])+gamma[r]*$0[0]}
      let fx=curve(xyz[0]),fy=curve(xyz[1]),fz=curve(xyz[2])
      let light=xyz[1] > threshold ? 116*fy-16 : (Float(24389)/Float(27))*xyz[1]
      let red=500*(fx-fy),yellow=200*(fy-fz)
      nodes.append(SIMD3(Int32((16384*light/100).rounded(.toNearestOrEven)),Int32((16384*(red+128)/256).rounded(.toNearestOrEven)),Int32((16384*(yellow+128)/256).rounded(.toNearestOrEven))))
    }}}
    return nodes
  }()
  private static let toothLabCoordinates: [(Int,Int32)]=(0..<256).map {i in
    let q=Int((Float(i)/255*16384).rounded(.toNearestOrEven));return (q>>9,Int32((q>>5)&15))
  }
  @_spi(Checks) public static func toothLab(_ r: UInt8,_ g: UInt8,_ b: UInt8) -> SIMD3<Double> {
    let (ri,rf)=toothLabCoordinates[Int(r)],(gi,gf)=toothLabCoordinates[Int(g)],(bi,bf)=toothLabCoordinates[Int(b)]
    var sum=SIMD3<Int32>.zero
    for j in 0..<8 {
      let dr=(j>>2)&1,dg=(j>>1)&1,db=j&1
      let weight=(dr == 1 ? rf : 16-rf)*(dg == 1 ? gf : 16-gf)*(db == 1 ? bf : 16-bf)
      sum &+= toothLabNodes[(min(32,ri+dr)*33+min(32,gi+dg))*33+min(32,bi+db)] &* SIMD3(repeating:weight)
    }
    let quantized=(sum &+ SIMD3(repeating:2048)) &>> SIMD3(repeating:12)
    return SIMD3(Double(Float(quantized.x)*(100/16384)),Double(Float(quantized.y)/64-128),Double(Float(quantized.z)/64-128))
  }
  struct ToothStats { var mean: SIMD3<Double>;var inverse: simd_double3x3;var cleanL,cleanA: Double }
  static func toothStats(_ lab: [SIMD3<Double>],core: [Bool],width: Int,height: Int) -> ToothStats? {
    let eroded=morphology(core.map {$0 ? 1 : 0},width:width,height:height,radius:1,maximum:false).map {$0 > 0}
    let selection=eroded.filter {$0}.count < 200 ? core : eroded
    let x=selection.indices.filter { selection[$0] }.map {lab[$0]};guard x.count >= 50 else { return nil }
    var mean=SIMD3(percentile(x.map(\.x),0.5),percentile(x.map(\.y),0.5),percentile(x.map(\.z),0.5))
    func covariance(_ x: [SIMD3<Double>]) -> simd_double3x3 {
      let mu=x.reduce(SIMD3<Double>.zero,+)/Double(x.count)
      var c=simd_double3x3(diagonal:SIMD3(repeating:0.001))
      for v in x { let d=v-mu;for j in 0..<3 { c[j]+=d*d[j]/Double(max(1,x.count-1)) } };return c
    }
    var inverse=covariance(x).inverse
    for _ in 0..<2 {
      let distances=x.map { let d=$0-mean;return simd_dot(d,inverse*d) },cut=percentile(distances,0.9)
      let selected=x.indices.filter {distances[$0] <= cut}.map {x[$0]}
      guard selected.count >= 2 else { return nil };mean=selected.reduce(.zero,+)/Double(selected.count);inverse=covariance(selected).inverse
    }
    let cut=percentile(x.map(\.x),0.7),bright=x.filter {$0.x >= cut}
    return ToothStats(mean:mean,inverse:inverse,cleanL:percentile(bright.map(\.x),0.5),cleanA:percentile(bright.map(\.y),0.5))
  }
  static func toothTest(_ v: SIMD3<Double>,stats s: ToothStats) -> Bool { let d=v-s.mean;return simd_dot(d,s.inverse*d) <= 9 && v.y <= s.cleanA+6 && v.x >= s.cleanL-20 }
  static func ellipticalDilate(_ mask: [Bool],width: Int,height: Int,radius: Int) -> [Bool] {
    guard radius > 0 else {return mask}
    var minX=width,minY=height,maxX = -1,maxY = -1
    for i in mask.indices where mask[i] {let x=i%width,y=i/width;minX=min(minX,x);maxX=max(maxX,x);minY=min(minY,y);maxY=max(maxY,y)}
    guard maxX >= minX else {return mask}
    var out=mask
    // Each row of OpenCV's ellipse is one horizontal interval. A prefix sum
    // answers that interval exactly; searching every pixel in it made the
    // Swift port slower than the frozen NumPy/OpenCV reader.
    let stride=width+1
    var prefix=[Int32](repeating:0,count:stride*height)
    for y in minY...maxY {for x in 0..<width {prefix[y*stride+x+1]=prefix[y*stride+x]+(mask[y*width+x] ? 1 : 0)}}
    for dy in -radius...radius {
      let dx=Int((Double(radius)*sqrt(max(0,1-Double(dy*dy)/Double(radius*radius)))).rounded())
      for y in max(0,minY-radius)...min(height-1,maxY+radius) {let sy=y+dy;guard sy >= minY,sy <= maxY else {continue}
        for x in max(0,minX-radius)...min(width-1,maxX+radius) where !out[y*width+x] {
          if prefix[sy*stride+min(width,x+dx+1)] != prefix[sy*stride+max(0,x-dx)] {out[y*width+x]=true}
        }
      }
    };return out
  }
  static func finish(_ a: Grid,_ b: Grid,keep: [Bool]) -> Grid {
    let support=dilate(speck(keep,width:a.width,height:a.height),width:a.width,height:a.height,radius:1)
    return gaussian1(Grid(a.width,a.height,a.values.indices.map {support[$0] ? max(a.values[$0],b.values[$0]) : 0}))
  }
  static func addedNonTooth(_ original: Grid,_ final: Grid,rgb: [UInt8],faceHeight: Double) -> Double {
    let core=original.values.indices.filter {original.values[$0] >= 0.9}
    guard core.count > 50 else {return 0}
    let labs=core.map {toothLab(rgb[$0*3],rgb[$0*3+1],rgb[$0*3+2])},cut=percentile(labs.map(\.x),0.7),bright=labs.filter {$0.x >= cut}
    let light=percentile(bright.map(\.x),0.5),red=percentile(bright.map(\.y),0.5)
    var count=0
    for i in final.values.indices where final.values[i] >= 0.5 && original.values[i] < 0.5 {
      let l=toothLab(rgb[i*3],rgb[i*3+1],rgb[i*3+2])
      if !(l.x > light-28 && l.y < red+10) {count+=1}
    }
    return Double(count)/(faceHeight*faceHeight)
  }
  static func fuse(_ a: Grid,_ b: Grid,fence: [Bool],outer: [Bool],rgb: [UInt8],faceHeight: Double) -> (mask: Grid,leftOut: Double,baseKeep: [Bool],extra: [Bool]) {
    let trace=timingForChecks,start=timingForChecks == nil ? 0 : CFAbsoluteTimeGetCurrent()
    defer {trace?("F4Fuse",CFAbsoluteTimeGetCurrent()-start)}
    let n=a.values.count,w=a.width,h=a.height
    let core=(0..<n).map {a.values[$0] >= 0.5 && b.values[$0] >= 0.5},hi=(0..<n).map {max(a.values[$0],b.values[$0]) >= 0.5 && fence[$0]}
    let near=dilate(core,width:w,height:h,radius:6),keep0=(0..<n).map {hi[$0] && near[$0]}
    var keep=keep0,extra=[Bool](repeating:false,count:n)
    for p in components(hi,width:w,height:h) where p.contains(where:{core[$0]}) { for i in p where !keep0[i] { extra[i]=true } }
    // Only core colors fit the distribution; only extras or tracker-seen
    // fenced pixels can use the test. Unused window pixels need no Lab work.
    let needed=(0..<n).map {core[$0] || extra[$0] || (b.values[$0] >= 0.5 && fence[$0])}
    var lab=[SIMD3<Double>](repeating:.zero,count:n),tt=[Bool](repeating:false,count:n)
    for i in 0..<n where needed[i] {lab[i]=toothLab(rgb[i*3],rgb[i*3+1],rgb[i*3+2])}
    let stats=toothStats(lab,core:core,width:w,height:h)
    if let stats {for i in 0..<n where needed[i] {tt[i]=toothTest(lab[i],stats:stats)}}
    if !(ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_TEETH_OLDFUSE"] == "1"),extra.contains(true),Double(core.filter {$0}.count) >= max(50,0.002*faceHeight*faceHeight),stats != nil {
      let lip=ellipticalDilate(outer,width:w,height:h,radius:max(1,Int((0.02*faceHeight).rounded(.toNearestOrEven))))
      let candidates=(0..<n).map {extra[$0] && tt[$0] && lip[$0]},touch=dilate(keep0,width:w,height:h,radius:1)
      for p in components(candidates,width:w,height:h) where Double(p.count) >= 0.0002*faceHeight*faceHeight && p.contains(where:{touch[$0]}) { for i in p { keep[i]=true } }
    }
    let final=finish(a,b,keep:keep)
    let missing=(0..<n).map {b.values[$0] >= 0.5 && final.values[$0] < 0.5 && fence[$0] && tt[$0]}
    let left=components(missing,width:w,height:h).filter {Double($0.count) >= 0.0006*faceHeight*faceHeight}.reduce(0) {$0+$1.count}
    return (final,Double(left)/(faceHeight*faceHeight),keep0,extra)
  }
}

extension TeethTracker {
  static func fence(_ frame: FaceFrame) -> [FacePoint] { FaceRegions.closed(FaceRegions.offset(frame.landmarks.outerLips,by:0.05*FaceRegions.height(frame))) }
  static func square(_ frame: FaceFrame,raw: FaceFrame? = nil) -> Square {
    let b=raw?.box.count == 4 ? raw!.box : frame.box,side=1.6*max(b[2],b[3]),cx=b[0]+b[2]/2,cy=b[1]+b[3]/2
    let x=Int((cx-side/2).rounded(.toNearestOrEven)),y=Int((cy-side/2).rounded(.toNearestOrEven))
    return Square(x:x,y:y,side:Int((cx+side/2).rounded(.toNearestOrEven))-x)
  }
  static func mouthWindow(_ frames: [FaceFrame],plane: CGSize) -> Square? {
    let points=frames.flatMap(fence),xs=points.map(\.x),ys=points.map(\.y)
    guard let minX=xs.min(),let maxX=xs.max(),let minY=ys.min(),let maxY=ys.max() else {return nil}
    return mouthWindow(minX:minX,maxX:maxX,minY:minY,maxY:maxY,plane:plane)
  }
  /// The window of fence points spanning these bounds: ONE source for the tracker and the W6 decode-once superset.
  static func mouthWindow(minX: Double,maxX: Double,minY: Double,maxY: Double,plane: CGSize) -> Square? {
    let side=Int(min(plane.width,plane.height,1.3*max(maxX-minX,maxY-minY)).rounded(.toNearestOrEven))
    guard side > 0 else {return nil}
    let x=Int(min(max((minX+maxX-Double(side))/2,0),plane.width-Double(side)).rounded(.toNearestOrEven)),y=Int(min(max((minY+maxY-Double(side))/2,0),plane.height-Double(side)).rounded(.toNearestOrEven))
    return Square(x:x,y:y,side:side)
  }
  /// W6 decode once. A stretch is a run of 3+ consecutive face frames of one block, and its tracker window depends only on
  /// those frames' fences, so before any frame is decoded the reader knows every window a stretch through a frame could
  /// get. Per face frame: the bounding rectangle of the windows of EVERY such run containing it (exact min/max over the
  /// same fence points `mouthWindow` uses). Saving those codes during the one EP sweep lets the tracker cut its window
  /// from them after the EP decisions, without a second decode or retaining full frames.
  static func mouthSupersets(_ list: [Int],faces: [Int:FaceFrame],plane: CGSize) -> [Int:CGRect] {
    let bounds=list.map { i -> (Double,Double,Double,Double)? in
      let p=fence(faces[i]!),xs=p.map(\.x),ys=p.map(\.y)
      guard let a=xs.min(),let b=xs.max(),let c=ys.min(),let d=ys.max() else { return nil }
      return (a,b,c,d)
    }
    let n=list.count
    var union=[(Int,Int,Int,Int)?](repeating:nil,count:n)
    for p in 0..<n {
      var box: (Double,Double,Double,Double)?
      for q in p..<n {
        if let b=bounds[q] { box=box.map { (min($0.0,b.0),max($0.1,b.1),min($0.2,b.2),max($0.3,b.3)) } ?? b }
        guard q-p >= 2,let box,let w=mouthWindow(minX:box.0,maxX:box.1,minY:box.2,maxY:box.3,plane:plane) else { continue }
        for f in p...q { union[f]=union[f].map { (min($0.0,w.x),min($0.1,w.y),max($0.2,w.x+w.side),max($0.3,w.y+w.side)) } ?? (w.x,w.y,w.x+w.side,w.y+w.side) }
      }
    }
    var result=[Int:CGRect]()
    for (k,i) in list.enumerated() { if let u=union[k] { result[i]=CGRect(x:u.0,y:u.1,width:u.2-u.0,height:u.3-u.1) } }
    return result
  }
  /// The window's codes cut from a frame's stored superset (rows copied, nothing resampled).
  static func cut(_ c: FaceAnalyzer.CropCodes,_ r: Square) throws -> FaceAnalyzer.CropCodes {
    let dx=r.x-c.x,dy=r.y-c.y
    guard dx >= 0,dy >= 0,dx+r.side <= c.width,dy+r.side <= c.height else { throw TeethReadError.unreadableBlock("tracker window outside the stored mouth crop") }
    var out=[UInt8](repeating:0,count:r.side*r.side*3)
    out.withUnsafeMutableBufferPointer { o in c.codes.withUnsafeBufferPointer { src in
      for y in 0..<r.side { let from=((dy+y)*c.width+dx)*3;(o.baseAddress!+y*r.side*3).update(from:src.baseAddress!+from,count:r.side*3) }
    } }
    return .init(width:r.side,height:r.side,x:r.x,y:r.y,codes:out)
  }
  /// W6 B: EP is skipped only on a closed mouth far from any open one. `closedMouthTau` is the measured threshold (inner-lip
  /// area / face height², half the smallest opening of any base frame whose EP area exceeded 0.00005; ledger row W6-SKIP);
  /// nil = no skip adopted. A candidate is opening ≤ τ and |yaw| ≤ 25°; a candidate is skipped only when no non-candidate
  /// face frame lies within 3 frames of it, so every frame a stretch can take (a run member, its pad or a gap frame) still
  /// gets EP. Skipped frames keep zero EP metrics; they can never be stretch frames.
  static let closedMouthTau: Double? = nil
  static func opening(_ f: FaceFrame) -> Double { let h=FaceRegions.height(f);return h > 0 ? FaceSmoothing.area(f.landmarks.innerLips)/(h*h) : .infinity }
  @_spi(Checks) public static func skipped(_ indices: [Int],faces: [Int:FaceFrame],tau: Double?) -> Set<Int> {
    guard let tau,tau > 0 else { return [] }
    let face=indices.filter {faces[$0] != nil},open=Set(face.filter {abs(faces[$0]!.yaw) > 25 || !(opening(faces[$0]!) <= tau)})
    return Set(face.filter {i in !open.contains(i) && !((i-3)...(i+3)).contains(where:open.contains)})
  }
  @_spi(Checks) public static var closedMouthTauForChecks: Double? { closedMouthTau }
  @_spi(Checks) public static func mouthSupersetsForChecks(_ faces: [Int:FaceFrame],plane: CGSize) -> [Int:CGRect] { mouthSupersets(faces.keys.sorted(),faces:faces,plane:plane) }
  @_spi(Checks) public static func stretchesForChecks(_ indices: [Int],areas: [Int:Double]) -> [[Int]] { stretches(indices,areas:areas) }
  @_spi(Checks) public static func openingForChecks(_ f: FaceFrame) -> Double { opening(f) }
  /// W6 checks: the production crop conversion, square and mouth window, without exposing the reader's internals.
  @_spi(Checks) public static func cutForChecks(_ c: FaceAnalyzer.CropCodes,_ r: CGRect) throws -> FaceAnalyzer.CropCodes { try cut(c,Square(x:Int(r.minX),y:Int(r.minY),side:Int(r.width))) }
  @_spi(Checks) public static func rgbForChecks(_ crop: FaceAnalyzer.CropCodes) -> [UInt8] { Resampler().rgb(crop) }
  @_spi(Checks) public static func squareForChecks(_ frame: FaceFrame,raw: FaceFrame?) -> CGRect { square(frame,raw:raw).rect }
  @_spi(Checks) public static func mouthWindowForChecks(_ frames: [FaceFrame],plane: CGSize) -> CGRect? { mouthWindow(frames,plane:plane)?.rect }
  /// The pre-W6 crop conversion, verbatim: W6-RESAMPLE's reference for the exact port above. Not used by the reader.
  @_spi(Checks) public static func legacyRGBForChecks(_ crop: FaceAnalyzer.Crop) -> [UInt8] {
    let aa=ProcessInfo.processInfo.processName != "ebcheck" || ProcessInfo.processInfo.environment["EB_FAULT_TEETH_PLAINRESIZE"] != "1"
    var result=[UInt8](repeating:0,count:1024*1024*3)
    for c in 0..<3 {
      let channel=Grid(crop.width,crop.height,(0..<(crop.width*crop.height)).map {Float(min(255,max(0,(crop.rgb[$0*3+c]*255).rounded(.toNearestOrEven))))})
      let p=resize(channel,width:1024,height:1024,antialias:aa)
      for i in p.values.indices { result[i*3+c]=UInt8(min(255,max(0,p.values[i].rounded(.toNearestOrEven)))) }
    };return result
  }
  /// Monochrome polygon fill rules used by the frozen Pillow fixtures:
  /// integer vertices, float scan intersections, inclusive edges and corner repair.
  /// Reference: python-pillow/Pillow, src/libImaging/Draw.c (PIL Software License;
  /// Fredrik Lundh / Secret Labs AB), https://github.com/python-pillow/Pillow/blob/main/src/libImaging/Draw.c
  static func polygonMask(_ points: [FacePoint],width: Int,height: Int) -> [Bool] {
    var mask=[Bool](repeating:false,count:width*height)
    guard points.count >= 3,points.allSatisfy({$0.x.isFinite && $0.y.isFinite}) else {return mask}
    struct Edge {var x,y,low,high: Int;var slope: Float}
    let p=points.map {(Int($0.x),Int($0.y))};var edges=[Edge](),lowest=height-1,highest=0
    func line(_ y: Int,_ left: Int,_ right: Int) {
      guard y >= 0,y < height else {return};let lo=max(0,left),hi=min(width-1,right)
      if lo <= hi {for x in lo...hi {mask[y*width+x]=true}}
    }
    for i in p.indices {
      let a=p[i],b=p[(i+1)%p.count]
      lowest=min(lowest,a.1,b.1);highest=max(highest,a.1,b.1)
      if a.1 == b.1 {line(a.1,min(a.0,b.0),max(a.0,b.0))}
      else {edges.append(Edge(x:a.0,y:a.1,low:min(a.1,b.1),high:max(a.1,b.1),slope:Float(b.0-a.0)/Float(b.1-a.1)))}
    }
    let lo=max(0,lowest),hi=min(height,highest);guard lo <= hi else {return mask}
    func at(_ e: Edge,_ y: Int) -> Float {Float(y-e.y)*e.slope+Float(e.x)}
    func up(_ x: Float) -> Int {x >= 0 ? Int(floor(x+0.5)) : -Int(floor(abs(x)+0.5))}
    func down(_ x: Float) -> Int {x >= 0 ? Int(ceil(x-0.5)) : -Int(ceil(abs(x)-0.5))}
    for y in lo...hi {
      var crossings=[Float]()
      for (i,e) in edges.enumerated() where y >= e.low && y <= e.high {
        let x=at(e,y);crossings.append(x)
        if y == e.high && y < hi {crossings.append(x)}
        else if (y == e.low || y == e.high) && e.slope != 0 {
          for other in edges.prefix(i) where (y == other.low || y == other.high) && other.slope != 0 && x.rounded(.toNearestOrAwayFromZero) == at(other,y).rounded(.toNearestOrAwayFromZero) {
            let adjacent=y+(y == e.high ? -1 : 1)
            guard adjacent >= other.low,adjacent <= other.high else {continue}
            let a=at(e,adjacent),b=at(other,adjacent)
            if x > a+1 && x > b+1 {crossings[crossings.count-1]=max(a,b).rounded(.toNearestOrAwayFromZero)+1}
            else if x < a-1 && x < b-1 {crossings[crossings.count-1]=min(a,b).rounded(.toNearestOrAwayFromZero)-1}
            break
          }
        }
      }
      crossings.sort()
      for i in stride(from:1,to:crossings.count,by:2) {line(y,up(crossings[i-1]),down(crossings[i]))}
    }
    return mask
  }
  static func raster(_ points: [FacePoint],square: Square,n: Int=1024) -> [Bool] {
    let k=Double(n)/Double(square.side)
    return polygonMask(points.map {.init(x:($0.x-Double(square.x))*k-0.5,y:($0.y-Double(square.y))*k-0.5)},width:n,height:n)
  }
  /// Frozen OpenCV 5 warpAffine: float32 matrix and fused float32 coordinates,
  /// full bilinear fractions (not OpenCV 4's 1/32-pixel interpolation table).
  static func toGrid(_ a: Grid,from source: Square,to dest: Square) -> Grid {
    let factor=Double(dest.side)/Double(source.side),n=a.width
    let scale=Float(factor),tx=Float(Double(dest.x-source.x)*Double(n)/Double(source.side)+0.5*factor-0.5),ty=Float(Double(dest.y-source.y)*Double(n)/Double(source.side)+0.5*factor-0.5)
    var out=[Float](repeating:0,count:n*n)
    func sample(_ x: Int,_ y: Int) -> Float {x >= 0 && y >= 0 && x < n && y < n ? a.values[y*n+x] : 0}
    for y in 0..<n {for x in 0..<n {
      let xx=tx.addingProduct(scale,Float(x)),yy=ty.addingProduct(scale,Float(y)),ix=Int(floor(xx)),iy=Int(floor(yy)),fx=xx-Float(ix),fy=yy-Float(iy)
      out[y*n+x]=(sample(ix,iy)*(1-fx)+sample(ix+1,iy)*fx)*(1-fy)+(sample(ix,iy+1)*(1-fx)+sample(ix+1,iy+1)*fx)*fy
    }}
    return Grid(n,n,out)
  }
  static func bitmap(_ grid: Grid,square: Square) -> TeethBitmap? {
    let trace=timingForChecks,start=timingForChecks == nil ? 0 : CFAbsoluteTimeGetCurrent()
    defer {trace?("bitmap",CFAbsoluteTimeGetCurrent()-start)}
    let bytes=grid.values.map {UInt8(min(255,max(0,($0*255).rounded(.toNearestOrEven))))}
    var x0=grid.width,y0=grid.height,x1 = -1,y1 = -1
    for i in bytes.indices where bytes[i] > 0 { x0=min(x0,i%grid.width);x1=max(x1,i%grid.width);y0=min(y0,i/grid.width);y1=max(y1,i/grid.width) }
    guard x1 >= x0 else { return nil };x0=max(0,x0-2);x1=min(grid.width-1,x1+2);y0=max(0,y0-2);y1=min(grid.height-1,y1+2)
    var data=Data();for y in y0...y1 { data.append(contentsOf:bytes[y*grid.width+x0...y*grid.width+x1]) }
    let scale=Double(square.side)/Double(grid.width)
    return TeethBitmap(width:x1-x0+1,height:y1-y0+1,x:Double(square.x)+Double(x0)*scale,y:Double(square.y)+Double(y0)*scale,scale:scale,bytes:data)
  }
  static func stretches(_ indices: [Int],areas: [Int:Double]) -> [[Int]] {
    let have=indices.sorted();guard let first=have.first,let last=have.last else { return [] }
    var runs=[[Int]]()
    for i in have where (areas[i] ?? 0) > 0.0002 { if let end=runs.last?.last,i-end <= 2 { runs[runs.count-1].append(i) } else { runs.append([i]) } }
    var result=[[Int]]()
    for r in runs {
      let a=max(first,r.first!-1),b=min(last,r.last!+1),st=have.filter {$0 >= a && $0 <= b}
      for block in Set(st.map {$0/300}).sorted() { let p=st.filter {$0/300 == block};if p.count >= 3 { result.append(p) } }
    };return result
  }
  /// W6 block order: the block holding the requested time first, then the later blocks, then the earlier ones (the L1
  /// reader's jump rule); ascending when nothing is requested. Pure, so W6-ORDER pins it.
  @_spi(Checks) public static func nextBlock(_ pending: [Int],requested: Int?) -> Int? {
    guard let requested,!(ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_W6_ORDER"] == "source-order") else { return pending.min() }
    return pending.filter {$0 >= requested}.min() ?? pending.min()
  }
  /// Retire spools abandoned by a quit/crash. A live owner's file is never touched, regardless of age.
  @_spi(Checks) public static func removeAbandonedSpools(root: URL) throws {
    // SELFTEST HOOK: W6-SPOOL fail-first (ebcheck only).
    if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_W6_SPOOL_KEEP"] == "1" { return }
    let fm=FileManager.default
    for file in try fm.contentsOfDirectory(at:root,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey]) {
      let name=file.lastPathComponent
      guard name.hasPrefix("teeth-crops-"),name.hasSuffix(".tmp") else { continue }
      let properties=try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
      guard properties.isRegularFile == true,properties.isSymbolicLink != true else { continue }
      let owner=String(name.dropFirst("teeth-crops-".count).dropLast(".tmp".count))
      if UUID(uuidString:owner) != nil { try fm.removeItem(at:file);continue } // pre-PID format
      let parts=owner.split(separator:"-",maxSplits:1)
      guard parts.count == 2,let pid=Int32(parts[0]),pid > 0,UUID(uuidString:String(parts[1])) != nil else { continue }
      if kill(pid,0) != 0,errno == ESRCH { try fm.removeItem(at:file) }
    }
  }
  /// Phase C p442: (21.9 GB at 8 workers - 8.6 GB at 1) / 7 ~= 1.9 GB.
  /// Reserve 2 GiB for each admitted block until its EP sweep has passed its peak.
  private static let workerReservation: UInt64=2<<30
  public static let defaultWorkers=8
  /// SELFTEST HOOK (foreman 10/25): W6-ORDER / W6-BLEMISH pin fewer workers than blocks in-process, so a yield has
  /// unpicked blocks left to overtake (the long-take case). Never set by the app.
  private nonisolated(unsafe) static var workerPin: Int?
  @_spi(Checks) public static var workersForChecks: Int? {
    get {timingLock.withLock {workerPin}}
    set {timingLock.withLock {workerPin=newValue}}
  }
  public static var workers: Int {
    get throws {
      var count=defaultWorkers
      // SELFTEST HOOK: product reads never inspect check overrides.
      if ProcessInfo.processInfo.processName == "ebcheck" {
        func parsed(_ value: String) throws -> Int {
          guard let n=Int(value),n > 0 else {throw TeethReadError.unavailable("unknown EB_TEETH_WORKERS/teethworkers value: \(value)")}
          return n
        }
        if let value=ProcessInfo.processInfo.environment["EB_TEETH_WORKERS"] {count=try parsed(value)}
        if let select=CommandLine.arguments.firstIndex(of:"--select") {
          let tokens=CommandLine.arguments.dropFirst(select+1).filter {$0.hasPrefix("teethworkers=")}
          guard tokens.count <= 1 else {throw TeethReadError.unavailable("duplicate teethworkers override")}
          if let token=tokens.first {count=try parsed(String(token.dropFirst("teethworkers=".count)))}
        }
        if let pinned=workersForChecks {count=pinned}
      }
      return max(1,min(count,ProcessInfo.processInfo.activeProcessorCount-2))
    }
  }
  private static func freeMemory() -> UInt64 {
    // SELFTEST HOOK: W6P2-STOP low-memory admission leg, never read by the app.
    if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_TEETH_LOW_MEMORY"] == "1" {return 0}
    var stats=vm_statistics64(),count=mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size/MemoryLayout<integer_t>.size)
    let result=withUnsafeMutablePointer(to:&stats) {$0.withMemoryRebound(to:integer_t.self,capacity:Int(count)) {host_statistics64(mach_host_self(),HOST_VM_INFO64,$0,&count)}}
    guard result == KERN_SUCCESS else {return 0}
    return (UInt64(stats.free_count)+UInt64(stats.inactive_count)+UInt64(stats.purgeable_count))*UInt64(getpagesize())
  }
  private final class BlockWork: @unchecked Sendable {
    let compute: (Int,FaceAnalyzer,Resampler,() throws -> Void,() -> Void) throws -> [TeethRecord]
    init(_ compute: @escaping (Int,FaceAnalyzer,Resampler,() throws -> Void,() -> Void) throws -> [TeethRecord]) {self.compute=compute}
  }
  private final class BlockState: @unchecked Sendable {
    let condition=NSCondition()
    var results=[Int:Result<[TeethRecord],Error>](),completionOrder=[Int](),beforePeak=Set<Int>()
    var stopped=false,firstError: Error?,progress=0
    func stop() {condition.lock();stopped=true;condition.broadcast();condition.unlock()}
    func checkStopped() throws {
      condition.lock();let stop=stopped,error=firstError;condition.unlock()
      if let error {throw error}
      if stop {throw CancellationError()}
    }
    func admit(_ ordinal: Int) {condition.lock();beforePeak.insert(ordinal);condition.unlock()}
    func passedPeak(_ ordinal: Int) {condition.lock();beforePeak.remove(ordinal);condition.unlock()}
    var reserved: UInt64 {condition.lock();defer {condition.unlock()};return UInt64(beforePeak.count)*workerReservation}
    func worked() {condition.lock();progress+=1;condition.broadcast();condition.unlock()}
    func takeProgress() -> Bool {condition.lock();defer {condition.unlock()};let value=progress;progress=0;return value > 0}
    func finish(_ ordinal: Int,_ result: Result<[TeethRecord],Error>) {
      condition.lock();results[ordinal]=result;completionOrder.append(ordinal)
      if case .failure(let error)=result,firstError == nil {firstError=error;stopped=true}
      condition.broadcast();condition.unlock()
    }
    func take(_ ordinal: Int,unordered: Bool,check: () throws -> Void) throws -> (Int,[TeethRecord]) {
      while true {
        try check()
        condition.lock()
        if let error=firstError {condition.unlock();throw error}
        let next=unordered ? completionOrder.first ?? ordinal : ordinal
        if let result=results.removeValue(forKey:next) {
          completionOrder.removeAll {$0 == next};condition.unlock();return (next,try result.get())
        }
        _ = condition.wait(until:Date(timeIntervalSinceNow:0.1));condition.unlock()
      }
    }
  }
  /// Returns true when it stopped early at a durable block boundary because `shouldYield` asked it to (the queue then
  /// reconsiders priorities and demands; the remaining coverage stays queued). `priority` is the queue's current
  /// same-media priority time (source time), re-read at every block boundary.
  @discardableResult
  public static func analyze(key: FaceTeethKey,demand: FaceDemand,store: FaceCacheStore,analyzer: FaceAnalyzer,
    priority: () -> Time? = { nil },shouldYield: () -> Bool = { false },
    landed: (FaceDataChange) -> Void) throws -> Bool {
    if key.isFinalCut || key.isFinalCutLayers { return try analyzeFinalCut(key:key,demand:demand,store:store,analyzer:analyzer,priority:priority,shouldYield:shouldYield,landed:landed) }
    try removeAbandonedSpools(root:store.root)
    guard let asset=demand.asset else { throw TeethReadError.unreadableBlock("media missing") }
    guard key.modelDigest == TeethModels.modelDigest,["4",trackerVersion].contains(key.trackerVersion) else { throw TeethReadError.unavailable("model/tracker version mismatch") }
    let finalCut=key.trackerVersion == "5" ? try? FinalCutTeethModel.shared() : nil
    let count=try workers
    let model=try TeethModels.shared(),times=try analyzer.frameTimes()
    let targets=store.targetBlocks(key.target).flatMap(\.records),byIndex=Dictionary(uniqueKeysWithValues:targets.map {($0.index,$0)})
    let covered=store.coverage(.teeth(key))
    // A durable landing owns complete source blocks, including blocks touched by the
    // smoothing margin. Extending a trim cannot replace a partial block's seed/bank.
    let blocks=Set(times.indices.filter {i in demand.ranges.contains {$0.contains(times[i])}}.map {$0/300})
    let wanted=times.indices.filter {i in blocks.contains(i/300) && !covered.contains {$0.contains(times[i])}}
    let plane=CGSize(width:asset.width,height:asset.height)
    guard plane.width > 0,plane.height > 0 else { throw TeethReadError.unreadableBlock("plane missing") }
    let spoolRoot=store.root,state=BlockState()
    let largest=targets.compactMap { row -> Int? in if case .found(let f)=row.lookup,f.box.count == 4 { return square(f,raw:row.raw).side };return nil }.max() ?? 1
    var lastProgress=ProcessInfo.processInfo.systemUptime
    func completedWork() throws {
      try Task.checkCancellation()
      let now=ProcessInfo.processInfo.systemUptime
      guard now-lastProgress >= 5 else { return }
      lastProgress=now
      // Wake the existing stall waiter only after real EP/tracker work. This
      // neither advances the generation nor claims coverage of an unread block.
      landed(.init(generation:store.faceDataGeneration,key:.teeth(key),sourceRanges:[]))
    }
    var pending=Array(Set(wanted.map {$0/300})).sorted()
    func requestedBlock() -> Int? {
      guard let t=priority() else { return nil }
      var lo=0,hi=times.count
      while lo < hi { let mid=(lo+hi)/2;if times[mid] <= t { lo=mid+1 } else { hi=mid } }
      return max(0,lo-1)/300
    }
    let noYield=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_W6_ORDER"] == "no-yield"
    func readBlock(_ ordinal: Int,analyzer: FaceAnalyzer,resampler: Resampler,completedWork: () throws -> Void,passedPeak: () -> Void,useFinalCut: Bool=true) throws -> [TeethRecord] {
      let indices=wanted.filter {$0/300 == ordinal};guard let start=indices.first,let last=indices.last else {throw TeethReadError.unreadableBlock("empty block \(ordinal)")}
      func range(_ a: Int,_ b: Int) -> FaceRange { .init(start:times[a],end:b+1 < times.count ? times[b+1] : asset.duration) }
      var faces=[Int:FaceFrame](),squares=[Int:Square](),probabilities=[Int:Grid](),rows=[Int:TeethRecord]()
      for i in indices {
        guard let record=byIndex[i] else { throw TeethReadError.unreadableBlock("L2 frame \(i) missing") }
        rows[i]=TeethRecord(index:i,time:times[i],duration:record.duration,metrics:.init())
        if case .found(let f)=record.lookup,f.box.count == 4,FaceRegions.height(f) > 0 { faces[i]=f;squares[i]=square(f,raw:record.raw) }
      }
      if useFinalCut,let finalCut {
        var prediction: FinalCutTeethModel.Prediction?,predictionFailed=false
        let side=CGFloat(max(1,largest,Int(min(plane.width,plane.height))))
        try analyzer.readCropCodes(range:range(start,last),maximumSize:CGSize(width:side,height:side),
          rectangles:{i,_ in squares[i].map {[$0.rect]} ?? []},wholeFrame:{i,_,image in
            guard faces[i] != nil,!predictionFailed else {return}
            do {prediction=try analyzer.finalCutTeeth(finalCut,image:image)}
            catch {predictionFailed=true;prediction=nil}
          }) {i,_,_,crop in
            guard let face=faces[i],let sq=squares[i] else {return}
            let rgb=resampler.rgb(crop),epStart=CFAbsoluteTimeGetCurrent()
            let a=try probability(rgb,model:model)
            timingForChecks?("EPinclusive",CFAbsoluteTimeGetCurrent()-epStart)
            let fn=raster(fence(face),square:sq),ma=a.values.map {$0 >= 0.5},n=ma.filter {$0}.count
            let fh=FaceRegions.height(face),scale=Double(sq.side)/1024
            rows[i]!.metrics.aArea=Double(n)*scale*scale/(fh*fh)
            rows[i]!.metrics.outA=n > 0 ? Double(ma.indices.filter {ma[$0] && !fn[$0]}.count)/Double(n) : 0
            // SELFTEST HOOK: preservation check must detect a real A-output perturbation.
            if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_EXACT_A"] == "1" {rows[i]!.metrics.aArea+=0.000001}
            // Keep A's own soft edge. Clipping every value below .5 before
            // bilinear rendering erodes the .5 contour. Only the one-pixel
            // neighbourhood can contribute to that contour; no distant tails,
            // tracker values, fusion, or blur enter this A-only mask.
            let support=dilate(ma,width:1024,height:1024,radius:1)
            let mask=Grid(1024,1024,a.values.indices.map {support[$0] && fn[$0] ? a.values[$0] : 0})
            rows[i]!.bitmap=bitmap(mask,square:sq)
            if let prediction {
              let measured=finalCutAgreement(mask:rows[i]!.bitmap,second:prediction.teeth,square:sq,plane:plane,faceHeight:fh,rgb:rgb,fence:fn)
              rows[i]!.metrics.presence=10;rows[i]!.metrics.iou=measured.iou;rows[i]!.metrics.leftOut=measured.leftOut
            } else {predictionFailed=true}
            prediction=nil
            try completedWork()
          }
        // A failed prediction cannot strand this clip or leak a half-FCP block.
        // Re-run the unchanged legacy path and persist its version-4 mode instead.
        if predictionFailed {return try readBlock(ordinal,analyzer:analyzer,resampler:resampler,completedWork:completedWork,passedPeak:passedPeak,useFinalCut:false)}
        for i in indices {rows[i]!.finalCutReaderVersion="5"}
        passedPeak()
        return indices.map {rows[$0]!}
      }
      let maxSide=max(1,largest,Int(min(plane.width,plane.height)))
      let supersets=timed("mouthSupersets") { mouthSupersets(indices.filter {faces[$0] != nil},faces:faces,plane:plane) }
      // A superset can exceed the fixed crop pool even though every individual window fits. Only that block
      // uses the pre-W6 per-window decode; ordinary blocks keep the lossless decode-once spool.
      let poolSide=CGFloat(maxSide)
      // SELFTEST HOOK: lower the superset limit for exactly one block (ebcheck only), without shrinking the real pool.
      let forcedWide=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_W6_WIDE_BLOCK"] == String(ordinal)
      let windowDecode=supersets.values.contains {max($0.width,$0.height) > (forcedWide ? 0 : poolSide)}
      if windowDecode {
        // SELFTEST HOOK: W6-WIDE fail-first restores the old whole-read throw.
        if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_W6_WIDE_THROW"] == "1" {
          throw TeethReadError.unreadableBlock("mouth region wider than the reader's crop size \(maxSide)")
        }
        timingForChecks?("wideWindowBlock \(ordinal)",0)
      }
      let mouthFile=windowDecode ? nil : spoolRoot.appendingPathComponent("teeth-crops-\(getpid())-\(UUID().uuidString).tmp")
      defer { if let mouthFile { try? FileManager.default.removeItem(at:mouthFile) } }
      if let mouthFile,!FileManager.default.createFile(atPath:mouthFile.path,contents:nil) { throw TeethReadError.unreadableBlock("cannot create mouth crop spool") }
      let mouthWriter=try mouthFile.map {try FileHandle(forWritingTo:$0)}
      defer { try? mouthWriter?.close() }
      var mouths=[Int:(offset:UInt64,crop:FaceAnalyzer.CropCodes)](),mouthBytes:UInt64=0
      // SELFTEST HOOK: W6-SKIP fail-first (ebcheck only): EB_FAULT_W6_SKIP=<frame> forces EP off on that frame.
      var skip=skipped(indices,faces:faces,tau:closedMouthTau)
      if ProcessInfo.processInfo.processName == "ebcheck",let forced=ProcessInfo.processInfo.environment["EB_FAULT_W6_SKIP"].flatMap(Int.init),indices.contains(forced) { skip.insert(forced) }
      try timed("EPsweep") { try analyzer.readCropCodes(range:range(start,last),maximumSize:CGSize(width:poolSide,height:poolSide),
        rectangles:{ i,_ in
          if windowDecode { return skip.contains(i) ? [] : squares[i].map {[$0.rect]} ?? [] }
          return skip.contains(i) ? supersets[i].map { [$0] } ?? [] : [squares[i]?.rect,supersets[i]].compactMap { $0 } }) { i,_,slot,crop in
        if slot == 1 || skip.contains(i) {
          try mouthWriter?.write(contentsOf:Data(crop.codes))
          mouths[i]=(mouthBytes,.init(width:crop.width,height:crop.height,x:crop.x,y:crop.y,codes:[]))
          mouthBytes += UInt64(crop.codes.count);return
        }
        guard let f=faces[i],let sq=squares[i] else { return }
        let input=resampler.rgb(crop)
        let modelStart=CFAbsoluteTimeGetCurrent(),a=try probability(input,model:model)
        timingForChecks?("EPinclusive",CFAbsoluteTimeGetCurrent()-modelStart)
        timed("EPmetrics") {
          let ma=a.values.map {$0 >= 0.5},fence=raster(fence(f),square:sq)
          let count=ma.filter {$0}.count,fh=FaceRegions.height(f),scale=Double(sq.side)/1024
          rows[i]!.metrics.aArea=Double(count)*scale*scale/(fh*fh)
          rows[i]!.metrics.outA=count > 0 ? Double(ma.indices.filter {ma[$0] && !fence[$0]}.count)/Double(count) : 0
        }
        probabilities[i]=a
        try completedWork()
      } }
      passedPeak()
      let mouthReader=try mouthFile.map {try FileHandle(forReadingFrom:$0)}
      defer { try? mouthReader?.close() }
      if ProcessInfo.processInfo.processName == "ebcheck" {
        print("REPORT W6-DECODE block=\(ordinal) frames=\(indices.count) epSkipped=\(skip.count) mouthCrops=\(mouths.count) mouthSpoolMiB=\(Double(mouthBytes)/1048576)")
      }
      let wrongFrame=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_W6_CROPFRAME"] == "1"
      for st in stretches(indices.filter {faces[$0] != nil},areas:rows.mapValues { $0.metrics.aArea }) {
        guard let window=mouthWindow(st.map {faces[$0]!},plane:plane) else {continue}
        let side=window.side
        let seed=st.max { a,b in rows[a]!.metrics.aArea*pow(FaceRegions.height(faces[a]!),2)*cos(faces[a]!.yaw * .pi/180) < rows[b]!.metrics.aArea*pow(FaceRegions.height(faces[b]!),2)*cos(faces[b]!.yaw * .pi/180) }!
        if ProcessInfo.processInfo.processName == "ebcheck" {print("REPORT WT-TRACK block=\(ordinal) stretch=\(st.first!)...\(st.last!) seed=\(seed) window=\(window.x),\(window.y),\(side)")}
        let seedMask=toGrid(probabilities[seed]!,from:squares[seed]!,to:window)
        // Normal blocks cut the stored superset; wide blocks use the original per-window decoder below.
        var last: (Int,[UInt8])?
        var windowCache=[Int:[UInt8]](),lastRead: Int?
        func load(_ q: Int) throws -> [UInt8] {
          if let last,last.0 == q { return last.1 }
          if windowDecode {
            // Original bounded 32-frame window cache, same window and RGB codes as base.
            if let rgb=windowCache[q] { return rgb }
            windowCache.removeAll(keepingCapacity:true)
            let reverse=lastRead.map {q < $0} ?? false
            let lo=reverse ? max(0,q-31) : q,hi=reverse ? q : min(st.count-1,q+31)
            lastRead=q
            let selection=Dictionary(uniqueKeysWithValues:(lo...hi).map {(st[$0],$0)})
            try analyzer.readCropCodes(range:range(st[lo],st[hi]),maximumSize:CGSize(width:poolSide,height:poolSide),rectangle:{i,_ in selection[i] == nil ? nil : window.rect}) {i,_,crop in
              if let q=selection[i] { windowCache[q]=resampler.rgb(crop) }
            }
            guard let result=windowCache[q] else { throw TeethReadError.unreadableBlock("tracker frame \(st[q])") };return result
          }
          return try timed("trackerLoad") { try autoreleasepool {
            // SELFTEST HOOK: W6 EB_FAULT_W6_CROPFRAME (ebcheck only): the neighbouring frame's crop.
            let source=wrongFrame ? st[q == st.count-1 ? q-1 : q+1] : st[q]
            guard let mouthReader,let stored=mouths[source] else { throw TeethReadError.unreadableBlock("tracker frame \(st[q]) has no stored mouth crop") }
            var mouth=stored.crop
            let count=mouth.width*mouth.height*3
            try mouthReader.seek(toOffset:stored.offset)
            guard let data=try mouthReader.read(upToCount:count),data.count == count else { throw TeethReadError.unreadableBlock("tracker mouth crop spool incomplete") }
            mouth.codes=Array(data)
            let rgb=resampler.rgb(try cut(mouth,window));last=(q,rgb);return rgb
          } }
        }
        try timed("trackerStretch") { try stretch(count:st.count,seed:st.firstIndex(of:seed)!,mask:Grid(1024,1024,seedMask.values.map {$0 >= 0.5 ? 1 : 0}),model:model,frame:load) { q,low,score in try timed("trackerConsume") {
          let i=st[q],f=faces[i]!,a=toGrid(probabilities[i]!,from:squares[i]!,to:window)
          let b=Grid(1024,1024,resize(low,width:1024,height:1024,antialias:false).values.map {score > 0 ? 1/(1+exp(-min(40,max(-40,$0)))) : 0})
          let ma=a.values.map {$0 >= 0.5},mb=b.values.map {$0 >= 0.5},fn=raster(fence(f),square:window),outer=raster(f.landmarks.outerLips,square:window),count=mb.filter {$0}.count
          let union=ma.indices.filter {ma[$0] || mb[$0]}.count,intersection=ma.indices.filter {ma[$0] && mb[$0]}.count
          let merged=fuse(a,b,fence:fn,outer:outer,rgb:try load(q),faceHeight:FaceRegions.height(f)*1024/Double(side))
          rows[i]!.metrics.presence=Double(score);rows[i]!.metrics.iou=Double(intersection)/Double(max(1,union))
          rows[i]!.metrics.outB=count > 0 ? Double(mb.indices.filter {mb[$0] && !fn[$0]}.count)/Double(count) : 0
          rows[i]!.metrics.leftOut=merged.leftOut;rows[i]!.bitmap=bitmap(merged.mask,square:window)
          try completedWork()
        } } }
      }
      return indices.map {rows[$0]!}
    }
    let workerCount=min(count,pending.count)
    guard workerCount > 0 else {return false}
    let readers=try (0..<workerCount).map {_ in try analyzer.teethWorkerCopy()}
    let resamplers=(0..<workerCount).map {_ in Resampler()}
    let queues=(0..<workerCount).map {DispatchQueue(label:"EditBetter.teeth.worker.\($0)",qos:.utility)}
    let group=DispatchGroup(),work=BlockWork {ordinal,reader,resampler,completed,peak in
      try readBlock(ordinal,analyzer:reader,resampler:resampler,completedWork:completed,passedPeak:peak)
    }
    var picked=[(ordinal:Int,slot:Int,start:Double)](),free=Array((0..<workerCount).reversed()),yielding=false
    // SELFTEST HOOK: land actual completed blocks out of pick order; W6P2-STOP must reject this.
    let unordered=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_TEETH_UNORDERED"] == "1"
    // SELFTEST HOOK: W6P2-PLAY. Restores the early yield (a read returning before it picked any block); W6P2-PLAY must fail.
    let earlyYield=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_TEETH_EARLY_YIELD"] == "1"
    var started=0
    timingForChecks?("teethReadBegin",0)
    defer {
      state.stop();readers.forEach {$0.cancel()};group.wait()
      timingForChecks?("teethReadReturn",0)
    }
    func check() throws {
      try Task.checkCancellation()
      if analyzer.teethReadCancelled {throw FaceReadError.cancelled}
      try state.checkStopped()
      if !noYield,shouldYield() {yielding=true}
      if state.takeProgress() {try completedWork()}
    }
    func schedule() throws {
      while !free.isEmpty,!pending.isEmpty {
        try check()
        // Every read lands at least one block before it yields (as the one-block-at-a-time reader did): playback
        // re-prioritizes on every preview frame, so a read that yields before its first pick would never advance.
        guard !yielding || (started == 0 && !earlyYield) else {return}
        // Include the new worker's reservation, and retain every earlier reservation until its EP sweep ends.
        // Capture reservations BEFORE the snapshot: an EP completion during the snapshot may only over-reserve.
        let reserved=state.reserved+workerReservation
        guard picked.isEmpty || freeMemory() >= ProcessInfo.processInfo.physicalMemory/4+reserved else {return}
        guard let ordinal=nextBlock(pending,requested:requestedBlock()) else {return}
        pending.removeAll {$0 == ordinal}
        let slot=free.removeLast(),reader=readers[slot],resampler=resamplers[slot]
        picked.append((ordinal,slot,CFAbsoluteTimeGetCurrent()));state.admit(ordinal);started+=1
        timingForChecks?("teethPick \(ordinal)",0)
        group.enter()
        queues[slot].async {
          defer {group.leave()}
          timingForChecks?("teethWorkerBegin \(ordinal)",0)
          let result=Result {try autoreleasepool {
            try state.checkStopped()
            return try work.compute(ordinal,reader,resampler,{
              try state.checkStopped()
              if analyzer.teethReadCancelled {throw FaceReadError.cancelled}
              state.worked()
            },{state.passedPeak(ordinal)})
          }}
          // SELFTEST observation: a check may hold an already computed block to force reversed completion.
          timingForChecks?("teethComputed \(ordinal)",0)
          state.finish(ordinal,result)
          if case .failure=result {readers.forEach {$0.cancel()}}
          timingForChecks?("teethWorkerEnd \(ordinal)",0)
        }
      }
    }
    try schedule()
    while !picked.isEmpty {
      let (ordinal,rows)=try state.take(picked[0].ordinal,unordered:unordered,check:check)
      try check()
      guard let index=picked.firstIndex(where:{$0.ordinal == ordinal}) else {throw TeethReadError.unreadableBlock("unpicked block \(ordinal)")}
      let next=picked.remove(at:index)
      if let change=try timed("storeWrite",{try store.writeTeeth(rows,key:key,ordinal:ordinal)}) {
        landed(change);lastProgress=ProcessInfo.processInfo.systemUptime
      }
      timingForChecks?("teethBlock",CFAbsoluteTimeGetCurrent()-next.start)
      timingForChecks?("teethBlockOrdinal \(ordinal)",0)
      free.append(next.slot)
      try schedule()
    }
    if !yielding,!pending.isEmpty {throw TeethReadError.unreadableBlock("incomplete scheduling")}
    if yielding {timingForChecks?("teethReadYield",0)}
    return yielding
  }
}

extension TeethTracker {
  /// Shared 2-plane-pixel grid, as in the independent aonly/gate_a.py measurement.
  /// Mask comparisons and the tooth-colour test happen ONLY during the read.
  static func finalCutAgreement(mask: TeethBitmap?,second: TeethBitmap?,square: Square,plane: CGSize,faceHeight: Double,rgb: [UInt8],fence: [Bool]) -> (iou: Double,leftOut: Double) {
    guard let mask else {return (0,0)}
    let sx=Double(plane.width)/1024,sy=Double(plane.height)/768
    // Ignore storage padding when anchoring the measurement grid.
    var ax0=mask.width,ay0=mask.height,ax1 = -1,ay1 = -1
    for k in mask.bytes.indices where mask.bytes[k] >= 128 {ax0=min(ax0,k%mask.width);ay0=min(ay0,k/mask.width);ax1=max(ax1,k%mask.width);ay1=max(ay1,k/mask.width)}
    guard ax1 >= ax0 else {return (0,0)}
    var x0=mask.x+Double(ax0)*mask.scale,y0=mask.y+Double(ay0)*mask.scale
    var x1=mask.x+Double(ax1+1)*mask.scale,y1=mask.y+Double(ay1+1)*mask.scale
    if let second {x0=min(x0,second.x*sx);y0=min(y0,second.y*sy);x1=max(x1,(second.x+Double(second.width))*sx);y1=max(y1,(second.y+Double(second.height))*sy)}
    let w=Int((x1-x0)/2)+1,h=Int((y1-y0)/2)+1
    var a=[Bool](repeating:false,count:w*h),b=a,inside=a,lab=[SIMD3<Double>](repeating:.zero,count:w*h)
    for y in 0..<h {for x in 0..<w {
      let px=x0+2*(Double(x)+0.5),py=y0+2*(Double(y)+0.5),k=y*w+x
      let u=Int(floor((px-mask.x)/mask.scale)),v=Int(floor((py-mask.y)/mask.scale))
      a[k]=u >= 0 && v >= 0 && u < mask.width && v < mask.height && mask.bytes[v*mask.width+u] >= 128
      b[k]=(second?.sample(x:px/sx,y:py/sy) ?? 0) >= 0.5
      let cu=Int(floor((px-Double(square.x))*1024/Double(square.side))),cv=Int(floor((py-Double(square.y))*1024/Double(square.side)))
      if cu >= 0,cv >= 0,cu < 1024,cv < 1024 {
        let q=cv*1024+cu;inside[k]=fence[q]
        if a[k] || b[k] {lab[k]=toothLab(rgb[q*3],rgb[q*3+1],rgb[q*3+2])}
      }
    }}
    let union=a.indices.filter {a[$0] || b[$0]}.count,intersection=a.indices.filter {a[$0] && b[$0]}.count
    let core=a.indices.map {a[$0] && b[$0]},stats=toothStats(lab,core:core,width:w,height:h)
    var missing=a
    for k in a.indices {
      let x=k%w,y=k/w
      let near=a[k] || (x > 0 && a[k-1]) || (x+1 < w && a[k+1]) || (y > 0 && a[k-w]) || (y+1 < h && a[k+w])
      missing[k]=b[k] && !near && inside[k] && (stats.map {toothTest(lab[k],stats:$0)} ?? true)
    }
    let fh2=faceHeight*faceHeight
    let left=components(missing,width:w,height:h).filter {Double($0.count)*4 >= 0.0006*fh2}.reduce(0) {$0+$1.count}
    return (Double(intersection)/Double(max(1,union)),Double(left)*4/fh2)
  }
  /// Frozen-crop input door: invokes the same models, resize, stretch, fusion and metrics code.
  @_spi(Checks) public struct FixtureFrame: Sendable {
    public var index: Int,face: FaceFrame,epSquare: [Int],window: [Int]?,epRGB: [UInt8],trackerRGB: [UInt8]?
    public init(index: Int,face: FaceFrame,epSquare: [Int],window: [Int]?,epRGB: [UInt8],trackerRGB: [UInt8]?) {self.index=index;self.face=face;self.epSquare=epSquare;self.window=window;self.epRGB=epRGB;self.trackerRGB=trackerRGB}
  }
  @_spi(Checks) public struct FixtureOutput: Sendable {
    public var index: Int,metrics: TeethMetrics,mask: [Float],epProbability: [Float],trackerProbability: [Float]
    public var extraPixels: Int,baseIdentity: Bool,addedNonTooth: Double
  }
  /// Diagnostic native inputs for the SAME frozen-crop port door. Used to
  /// separate the actual f923 cavity failure into picture vs L2/window causes.
  @_spi(Checks) public static func readFixtureCrops(asset: Asset,key: FaceFrameKey,frames: [Int:FaceFrame],epSquares: [Int:[Int]]? = nil,window supplied: [Int]? = nil) async throws -> [Int:FixtureFrame] {
    let indices=frames.keys.sorted()
    guard let first=indices.first,let last=indices.last else {throw TeethReadError.unreadableBlock("diagnostic frames empty")}
    let analyzer=try await FaceAnalyzer(asset:asset,key:key);defer {analyzer.cancel()}
    let times=try analyzer.frameTimes()
    guard first >= 0,last < times.count else {throw TeethReadError.unreadableBlock("diagnostic frame outside clip")}
    let range=FaceRange(start:times[first],end:last+1 < times.count ? times[last+1] : asset.duration)
    let window: Square
    if let supplied,supplied.count == 3 {window=Square(x:supplied[0],y:supplied[1],side:supplied[2])}
    else if let derived=mouthWindow(indices.map {frames[$0]!},plane:CGSize(width:asset.width,height:asset.height)) {window=derived}
    else {throw TeethReadError.unreadableBlock("diagnostic mouth window missing")}
    let squares=Dictionary(uniqueKeysWithValues:indices.map {i -> (Int,Square) in
      if let p=epSquares?[i],p.count == 3 {return (i,Square(x:p[0],y:p[1],side:p[2]))}
      return (i,square(frames[i]!))
    })
    let side=max(window.side,squares.values.map(\.side).max() ?? 1),size=CGSize(width:side,height:side)
    var result=[Int:FixtureFrame](),resampler=Resampler()
    try analyzer.readCropCodes(range:range,maximumSize:size,rectangle:{i,_ in squares[i]?.rect}) {i,_,crop in
      let s=squares[i]!
      result[i]=FixtureFrame(index:i,face:frames[i]!,epSquare:[s.x,s.y,s.side],window:[window.x,window.y,window.side],epRGB:resampler.rgb(crop),trackerRGB:nil)
    }
    try analyzer.readCropCodes(range:range,maximumSize:size,rectangle:{i,_ in frames[i] == nil ? nil : window.rect}) {i,_,crop in result[i]?.trackerRGB=resampler.rgb(crop)}
    guard result.count == indices.count,result.values.allSatisfy({$0.trackerRGB != nil}) else {throw TeethReadError.unreadableBlock("diagnostic crops incomplete")}
    return result
  }
  @_spi(Checks) public static func runFixture(indices: [Int],load: (Int) throws -> FixtureFrame,consume: (FixtureOutput) throws -> Void) throws {
    let model=try TeethModels.shared()
    var probabilities=[Int:Grid](),metrics=[Int:TeethMetrics](),squares=[Int:Square](),faces=[Int:FaceFrame]()
    for i in indices {
      let f=try load(i),a=try probability(f.epRGB,model:model),sq=Square(x:f.epSquare[0],y:f.epSquare[1],side:f.epSquare[2]),ma=a.values.map {$0 >= 0.5},fn=raster(fence(f.face),square:sq),count=ma.filter {$0}.count,fh=FaceRegions.height(f.face),scale=Double(sq.side)/1024
      probabilities[i]=a;squares[i]=sq;faces[i]=f.face
      metrics[i]=TeethMetrics(aArea:Double(count)*scale*scale/(fh*fh),outA:count > 0 ? Double(ma.indices.filter {ma[$0] && !fn[$0]}.count)/Double(count) : 0)
    }
    var processed=Set<Int>()
    for st in stretches(indices,areas:metrics.mapValues(\.aArea)) {
      let supplied=try load(st[0]);guard let win=supplied.window else {throw TeethReadError.unreadableBlock("fixture tracker window missing \(st[0])")}
      let window=Square(x:win[0],y:win[1],side:win[2])
      let seed=st.max {a,b in metrics[a]!.aArea*pow(FaceRegions.height(faces[a]!),2)*cos(faces[a]!.yaw * .pi/180) < metrics[b]!.aArea*pow(FaceRegions.height(faces[b]!),2)*cos(faces[b]!.yaw * .pi/180)}!
      let seedMask=toGrid(probabilities[seed]!,from:squares[seed]!,to:window)
      try stretch(count:st.count,seed:st.firstIndex(of:seed)!,mask:Grid(1024,1024,seedMask.values.map {$0 >= 0.5 ? 1 : 0}),model:model,frame:{q in guard let rgb=try load(st[q]).trackerRGB else {throw TeethReadError.unreadableBlock("fixture tracker picture")};return rgb}) {q,low,score in
        let i=st[q],f=faces[i]!,a=toGrid(probabilities[i]!,from:squares[i]!,to:window),b=Grid(1024,1024,resize(low,width:1024,height:1024,antialias:false).values.map {score > 0 ? 1/(1+exp(-min(40,max(-40,$0)))) : 0})
        let ma=a.values.map {$0 >= 0.5},mb=b.values.map {$0 >= 0.5},fn=raster(fence(f),square:window),outer=raster(f.landmarks.outerLips,square:window),count=mb.filter {$0}.count
        let union=ma.indices.filter {ma[$0] || mb[$0]}.count,intersection=ma.indices.filter {ma[$0] && mb[$0]}.count
        guard let picture=try load(i).trackerRGB else {throw TeethReadError.unreadableBlock("fixture tracker picture")}
        let result=fuse(a,b,fence:fn,outer:outer,rgb:picture,faceHeight:FaceRegions.height(f)*1024/Double(window.side))
        var m=metrics[i]!;m.presence=Double(score);m.iou=Double(intersection)/Double(max(1,union));m.outB=count > 0 ? Double(mb.indices.filter {mb[$0] && !fn[$0]}.count)/Double(count) : 0;m.leftOut=result.leftOut
        metrics[i]=m;processed.insert(i)
        let original=finish(a,b,keep:result.baseKeep),extras=result.extra.filter {$0}.count
        let nonTooth=addedNonTooth(original,result.mask,rgb:picture,faceHeight:FaceRegions.height(f)*1024/Double(window.side))
        try consume(FixtureOutput(index:i,metrics:m,mask:result.mask.values,epProbability:probabilities[i]!.values,trackerProbability:b.values,extraPixels:extras,baseIdentity:original.values == result.mask.values,addedNonTooth:nonTooth))
      }
    }
    for i in indices where !processed.contains(i) {try consume(FixtureOutput(index:i,metrics:metrics[i]!,mask:[Float](repeating:0,count:1024*1024),epProbability:probabilities[i]!.values,trackerProbability:[],extraPixels:0,baseIdentity:true,addedNonTooth:0))}
  }
}

extension TeethTracker {
  /// Read-ahead frames per durable landing (about one second of footage): progress stays visible.
  static let finalCutChunk=30
  /// Normal FCP route read-ahead: every decoded source frame in the demand gets a saved record (empty masks
  /// included). Starts at the playhead, lands small chunks, skips frames a requested-frame read already saved.
  /// Returns true when it yielded at a durable chunk boundary.
  static func analyzeFinalCut(key: FaceTeethKey,demand: FaceDemand,store: FaceCacheStore,analyzer: FaceAnalyzer,
    priority: () -> Time?,shouldYield: () -> Bool,landed: (FaceDataChange) -> Void) throws -> Bool {
    guard let asset=demand.asset,let recipe=demand.teethEntry,let digest=key.inputDigest else { throw TeethReadError.unreadableBlock("Auto Mask recipe missing") }
    let inputRecipe=FinalCutAutoMask.recipe(effects:recipe.effects,profile:recipe.profile)
    // Only a layer demand pays for extra channel extraction and storage. Teeth-only stays v6.
    // SELFTEST: F2 restores the unused copies/records made by a plain teeth read.
    let includingLayers=key.isFinalCutLayers || (ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_FCPL"] == "unused-layers")
    let layerKey=FinalCutAutoMask.key(frames:key.target.frames,inputDigest:digest)
    let toothKey: FaceTeethKey? = recipe.effects.last.flatMap {e in
      if case .whitenTeeth(let p)=e.payload {return .finalCut(target:.init(frames:key.target.frames,target:p.target),inputDigest:digest)}
      return nil
    }
    guard FinalCutTeeth.available else { throw TeethReadError.unavailable("Final Cut model identity changed") }
    var cubes=[String:CubeLUT]()
    for effect in recipe.effects where effect.enabled {
      guard case .customLUT(let ref)=effect.payload,ref.enabled,cubes[ref.digest] == nil else { continue }
      guard let cube=LUTStore.cube(digest:ref.digest) else { throw TeethReadError.unreadableBlock("LUT missing: \(ref.title)") }
      cubes[ref.digest]=cube
    }
    let resources=RenderResources(packageRoot:nil,cubes:cubes),engine=try MetalFrameEngine.shared()
    let times=try analyzer.frameTimes(),plane=CGSize(width:asset.width,height:asset.height)
    func wanted() -> [Int] {
      let covered=store.coverage(.teeth(key))
      return times.indices.filter { i in demand.ranges.contains { $0.contains(times[i]) } && !covered.contains { $0.contains(times[i]) } }
    }
    func index(_ t: Time) -> Int { var lo=0,hi=times.count;while lo < hi { let m=(lo+hi)/2;if times[m] <= t { lo=m+1 } else { hi=m } };return max(0,lo-1) }
    var landedAny=false
    while true {
      let pending=wanted();guard !pending.isEmpty else { return false }
      if landedAny,shouldYield() { return true }
      // Contiguous runs, starting at the requested frame and wrapping around once.
      let start=priority().map(index) ?? pending[0]
      let ordered=pending.filter { $0 >= start }+pending.filter { $0 < start }
      var runs=[[Int]]()
      for i in ordered { if let l=runs.last?.last,l+1 == i { runs[runs.count-1].append(i) } else { runs.append([i]) } }
      let anchor=priority()
      var restart=false
      for run in runs where !restart {
        let set=Set(run),range=FaceRange(start:times[run[0]],end:run.last!+1 < times.count ? times[run.last!+1] : asset.duration)
        var rows=[TeethRecord](),layerRows=[FinalCutLayerRecord]()
        func land() throws {
          guard !rows.isEmpty || !layerRows.isEmpty else { return }
          if let toothKey,!rows.isEmpty,let change=try timed("storeWrite",{try store.writeFinalCutTeeth(rows,key:toothKey)}) {landed(change)}
          if !layerRows.isEmpty {
            do {if let change=try store.writeFinalCutLayers(layerRows,key:layerKey) {landed(change)}}
            catch {
              if key.isFinalCutLayers {throw error}
              // Extra-layer storage must never mark a successful teeth read failed.
              FinalCutAutoMask.failed(media:key.media)
              FileHandle.standardError.write(Data("Auto Mask layers not saved: \(error)\n".utf8))
            }
          }
          rows.removeAll(keepingCapacity:true);layerRows.removeAll(keepingCapacity:true);landedAny=true
        }
        // Lean speed-up 11/29: this (decode) thread grades a SMALL copy of each frame and renders the model input;
        // predictions run on worker threads across the model copies. The input pool bounds frames in flight.
        let model=try FinalCutTeethModel.shared(),pipe=FinalCutPipe()
        func drain() throws {
          let (more,moreLayers)=try pipe.drain()
          rows+=more;layerRows+=moreLayers
          rows.sort { $0.index < $1.index };layerRows.sort { $0.index < $1.index }
        }
        let small=max(1024/plane.width,768/plane.height)
        do {
          try analyzer.readWholeFrames(range:range) { i,t,d,image in
            try Task.checkCancellation()
            if analyzer.teethReadCancelled { throw FaceReadError.cancelled }
            try pipe.check()
            guard set.contains(i) else { return }
            let rendered: FinalCutTeethModel.Input,input: CIImage
            do {
              (rendered,input)=try autoreleasepool {
                // Grade ~1.1 M pixels instead of the full 6K frame (the model only ever sees 1024 x 768).
                let reduced=image.transformed(by:.init(translationX:-image.extent.minX,y:-image.extent.minY)).transformed(by:.init(scaleX:small*plane.width/image.extent.width,y:small*plane.height/image.extent.height))
                let entry=try ColorPipeline.keySource(recipe.effects,before:inputRecipe.before,profile:recipe.profile,to:reduced,
                  unmanaged:recipe.profile.isLog,resources:resources,colorSpace:engine.colorSpace,at:t,spatialScale:small,plane:plane)
                let input=try FinalCutTeeth.modelInput(entry.image,logDomain:entry.domain == .sceneLinearDWG,profile:recipe.profile,state:ColorKernelRenderState())
                return (try FinalCutTeeth.render(entry:input,model:model),input)
              }
            } catch {
              if !key.isFinalCutLayers {throw error}
              FileHandle.standardError.write(Data("Auto Mask frame \(i) unavailable: \(error)\n".utf8))
              FinalCutAutoMask.failed(media:key.media)
              layerRows.append(.init(index:i,time:t,duration:d,failure:String(describing:error)));return
            }
            let job=FinalCutJob(rendered:rendered,input:input,index:i,time:t,duration:d)
            let layersWanted=includingLayers,layered=key.isFinalCutLayers,media=key.media,tooth=toothKey
            pipe.run {
              let prediction: FinalCutTeethModel.Prediction
              do { prediction=try model.infer(job.rendered,soft:true,includingLayers:layersWanted) }
              catch {
                // Existing teeth keeps its established failure policy. New layer failures
                // are per frame; renderer retries/falls back without poisoning other effects.
                if !layered { throw error }
                FileHandle.standardError.write(Data("Auto Mask frame \(job.index) unavailable: \(error)\n".utf8))
                FinalCutAutoMask.failed(media:media)
                return (nil,.init(index:job.index,time:job.time,duration:job.duration,failure:String(describing:error)))
              }
              var row: TeethRecord?,layerRow: FinalCutLayerRecord?
              if let tooth {
                FinalCutTeeth.observeForChecks?(tooth,job.time,prediction.teeth,job.input)
                var r=TeethRecord(index:job.index,time:job.time,duration:job.duration,metrics:.init(),bitmap:prediction.teeth)
                r.finalCutReaderVersion=FinalCutTeeth.readerVersion;row=r
              }
              if layersWanted {
                if let layers=prediction.layers {
                  do {layerRow=try .init(index:job.index,time:job.time,duration:job.duration,layers:layers)}
                  catch {FinalCutAutoMask.failed(media:media);layerRow = .init(index:job.index,time:job.time,duration:job.duration,failure:String(describing:error))}
                } else {FinalCutAutoMask.failed(media:media);layerRow = .init(index:job.index,time:job.time,duration:job.duration,failure:prediction.layersFailure ?? "Auto Mask layers missing")}
              }
              return (row,layerRow)
            }
            if max(rows.count,layerRows.count)+pipe.count >= finalCutChunk {
              try drain();try land()
              // A moved playhead or a changed demand restarts from the new requested frame.
              if shouldYield() || priority() != anchor { throw FinalCutStop() }
            }
          }
          try drain();try land()
        } catch is FinalCutStop { try drain();try land();restart=true }
        catch { pipe.wait();throw error }
      }
    }
  }
  private struct FinalCutStop: Error {}
}

/// Lean speed-up 11/29/2026: one Whiten Teeth scan's in-flight predictions (worker threads), drained in frame order.
struct FinalCutJob: @unchecked Sendable {
  let rendered: FinalCutTeethModel.Input,input: CIImage,index: Int,time: Time,duration: Time
}
final class FinalCutPipe: @unchecked Sendable {
  private let lock=NSLock(),group=DispatchGroup()
  private var rows=[TeethRecord](),layerRows=[FinalCutLayerRecord](),failure: Error?,submitted=0
  var count: Int { lock.withLock { submitted } }
  func run(_ work: @escaping @Sendable () throws -> (TeethRecord?,FinalCutLayerRecord?)) {
    lock.withLock { submitted+=1 }
    group.enter()
    DispatchQueue.global(qos:.userInitiated).async { [self] in
      defer { group.leave() }
      autoreleasepool {
        do { let (row,layer)=try work();lock.withLock { if let row {rows.append(row)};if let layer {layerRows.append(layer)} } }
        catch { lock.withLock { if failure == nil { failure=error } } }
      }
    }
  }
  func check() throws { if let error=lock.withLock({failure}) { throw error } }
  func wait() { group.wait() }
  func drain() throws -> ([TeethRecord],[FinalCutLayerRecord]) {
    group.wait();try check()
    return lock.withLock { let out=(rows,layerRows);rows.removeAll();layerRows.removeAll();submitted=0;return out }
  }
}
