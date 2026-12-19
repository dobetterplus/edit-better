import Foundation
import CoreVideo

/// Scope settings are view state, never project edits or render overlays.
public final class ScopeRegionStore: @unchecked Sendable {
  public static let shared = ScopeRegionStore()
  private let lock = NSLock()
  private var box: ScopeRegion?
  private var activeKey: String?
  private var regionMode = false
  private var token: UInt64 = 0
  public var generation: UInt64 { lock.withLock { token } }
  public var snapshot: (region:ScopeRegion?,generation:UInt64) { lock.withLock { (box,token) } }
  public var region: ScopeRegion? { lock.withLock { box } }
  public var enabled: Bool { lock.withLock { regionMode } }
  public func activate(projectKey: String) {
    let switched=lock.withLock {
      guard activeKey != projectKey else { return false }
      activeKey = projectKey; token &+= 1
      box = UserDefaults.standard.data(forKey: "ScopeRegion." + projectKey).flatMap { try? JSONDecoder().decode(ScopeRegion.self, from: $0) }
      regionMode = box != nil
      return true
    }
    if switched { changed() }
  }
  /// The one sink for the hand overlay and the `scope` command (PARITY "scope Region
  /// toggle"): boxes are stored on a 1e-6 grid (0.006 px across a 6K frame), so a mouse
  /// box carrying view/window conversion noise (0.10000000000000028) and the same typed
  /// box (0.1) are the same state. A box too thin for the grid is kept as given.
  public static func stored(_ region: ScopeRegion) -> ScopeRegion {
    func grid(_ v: Double) -> Double { (v*1_000_000).rounded()/1_000_000 }
    let r=ScopeRegion(x0:grid(region.x0),y0:grid(region.y0),x1:grid(region.x1),y1:grid(region.y1))
    return r.x0<r.x1 && r.y0<r.y1 ? r : region
  }
  public func set(_ region: ScopeRegion?) {
    let region=region.map(Self.stored)
    lock.withLock {
      token &+= 1; box = region; regionMode = region != nil || regionMode
      if let key = activeKey {
        if let region, let data = try? JSONEncoder().encode(region) { UserDefaults.standard.set(data, forKey: "ScopeRegion." + key) }
        else { UserDefaults.standard.removeObject(forKey: "ScopeRegion." + key) }
      }
    }
    changed()
  }
  public func setEnabled(_ value: Bool) {
    lock.withLock { regionMode = value; token &+= 1 }
    if !value { set(nil) } else { changed() }
  }
  private func changed() { NotificationCenter.default.post(name: .editBetterScopeRegionChanged, object: nil) }
}
public enum ScopeSettings {
  public static var skinLine: Bool {
    get { UserDefaults.standard.object(forKey: "ScopeSkinLine") as? Bool ?? true }
    set { UserDefaults.standard.set(newValue, forKey: "ScopeSkinLine"); changed() }
  }
  public static var targets: String {
    get { UserDefaults.standard.string(forKey: "ScopeTargets") ?? "both" }
    set { UserDefaults.standard.set(newValue, forKey: "ScopeTargets"); changed() }
  }
  public static var mode: ScopeMode {
    get { ScopeMode(rawValue: UserDefaults.standard.string(forKey: "ScopeMode") ?? "") ?? .paradeLuma }
    set { UserDefaults.standard.set(newValue.rawValue, forKey: "ScopeMode"); changed() }
  }
  private static func changed() { NotificationCenter.default.post(name: .editBetterScopeRegionChanged, object: nil) }
}
public enum ScopeMeasureError: Error { case unsupportedBuffer, internalNonfinite, busy }
public enum ScopeMeasure {
  public struct GPUChannel: Sendable {
    public var bins: [UInt32], count: Int, sum: Double, low: Double, high: Double
    public var under: Int, over: Int, below: Int, above: Int, above105: Int
  }
  public struct GPUAccumulators: Sendable {
    public var channels: [GPUChannel], cb: Double, cr: Double
    public var columns: [GPUChannel], bands: [SIMD4<Double>], hueWeights: [Double], chromaBins:[UInt32], chromaOverflow:Int, chromaLow:Double, chromaHigh:Double, outOfGamut:Int
  }
  private static let measurementEngine: Result<MetalScopes,Error> = Result { try MetalScopes() }
  public static func measuredSummary(_ buffer:CVPixelBuffer,frame:ScopeSummary.Frame = .init(),region:ScopeRegion? = nil) async throws -> ScopeSummary {
    if MetalFrameEngine.isAvailable {
      return try await measurementEngine.get().measure(buffer,frame:frame,region:region)
    }
    return try summary(buffer,frame:frame,region:region)
  }
  public static let percentiles = [0.1, 1, 5, 25, 50, 75, 95, 99, 99.9]
  /// Raw half-float tap; row zero is the displayed picture's TOP (no CI flip).
  public static func pixels(_ buffer: CVPixelBuffer) throws -> [SIMD3<Float>] {
    let format = CVPixelBufferGetPixelFormatType(buffer)
    guard format == kCVPixelFormatType_64RGBAHalf || format == kCVPixelFormatType_128RGBAFloat else { throw ScopeMeasureError.unsupportedBuffer }
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw ScopeMeasureError.unsupportedBuffer }
    let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
    var pixels = [SIMD3<Float>](); pixels.reserveCapacity(w*h)
    for y in 0..<h {
      let row = base.advanced(by: y*stride)
      for x in 0..<w {
        if format == kCVPixelFormatType_64RGBAHalf {
          let p = row.assumingMemoryBound(to: UInt16.self).advanced(by: x*4)
          pixels.append(SIMD3(Float(Float16(bitPattern:p[0])), Float(Float16(bitPattern:p[1])), Float(Float16(bitPattern:p[2]))))
        } else {
          let p = row.assumingMemoryBound(to: Float.self).advanced(by:x*4)
          pixels.append(SIMD3(p[0],p[1],p[2]))
        }
      }
    }
    return pixels
  }
  public static func summary(_ buffer: CVPixelBuffer, frame: ScopeSummary.Frame = .init(), region: ScopeRegion? = nil, accumulators: GPUAccumulators? = nil) throws -> ScopeSummary {
    let format=CVPixelBufferGetPixelFormatType(buffer)
    guard format == kCVPixelFormatType_64RGBAHalf || format == kCVPixelFormatType_128RGBAFloat else { throw ScopeMeasureError.unsupportedBuffer }
    CVPixelBufferLockBaseAddress(buffer,.readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer,.readOnly) }
    guard let base=CVPixelBufferGetBaseAddress(buffer) else { throw ScopeMeasureError.unsupportedBuffer }
    let width=CVPixelBufferGetWidth(buffer),height=CVPixelBufferGetHeight(buffer),stride=CVPixelBufferGetBytesPerRow(buffer)
    return try calculate(width:width,height:height,frame:frame,region:region,accumulators:accumulators) { i in
      let row=base.advanced(by:(i/width)*stride),x=i%width
      if format == kCVPixelFormatType_64RGBAHalf {
        let p=row.assumingMemoryBound(to:UInt16.self).advanced(by:x*4)
        return SIMD3(Float(Float16(bitPattern:p[0])),Float(Float16(bitPattern:p[1])),Float(Float16(bitPattern:p[2])))
      }
      let p=row.assumingMemoryBound(to:Float.self).advanced(by:x*4)
      return SIMD3(p[0],p[1],p[2])
    }
  }
  private struct Sample {
    let rgb: SIMD3<Float>, column: Int
    var r: Double { Double(rgb.x) }; var g: Double { Double(rgb.y) }; var b: Double { Double(rgb.z) }
    var y: Double { 0.2126*r+0.7152*g+0.0722*b }
    var cb: Double { (b-y)/1.8556 }; var cr: Double { (r-y)/1.5748 }; var c: Double { hypot(cb,cr) }
    init(_ rgb: SIMD3<Float>, column: Int) { self.rgb=rgb; self.column=column }
  }
  /// Independent 8192-bin measurement distribution, never the clipped display bins.
  private struct Distribution {
    var bins = [Int](repeating:0,count:8192), under = 0, over = 0, count = 0
    var sum = 0.0, low = Double.infinity, high = -Double.infinity
    var below = 0, above = 0, above105 = 0
    mutating func add(_ v: Double) {
      count += 1; sum += v; low=min(low,v); high=max(high,v)
      if v < 0 { below += 1 }; if v > 100 { above += 1 }; if v > 105 { above105 += 1 }
      if v < -100 { under += 1 } else if v > 400 { over += 1 }
      else { bins[min(8191,Int((v+100)/500*8192))] += 1 }
    }
    func percentile(_ pct: Double) -> Double? {
      guard count > 0 else { return nil }
      let rank = pct/100*Double(count-1)
      guard rank >= Double(under), rank < Double(count-over) else { return nil }
      func at(_ index: Int) -> Double? {
        guard index >= under, index < count-over else { return nil }
        var n=under
        for (i,hits) in bins.enumerated() where hits > 0 {
          if index < n+hits {
            let value = -100+(Double(i)+(Double(index-n)+0.5)/Double(hits))*500/8192
            return max(low,min(high,value))
          }
          n += hits
        }
        return nil
      }
      let index=Int(floor(rank)), fraction=rank-Double(index)
      guard let a=at(index) else { return nil }
      if fraction == 0 { return a }
      guard let b=at(min(count-1,index+1)) else { return nil }
      return a+(b-a)*fraction
    }
  }
  public static func summary(pixels: [SIMD3<Float>], width: Int, height: Int, frame: ScopeSummary.Frame = .init(), region: ScopeRegion? = nil, accumulators: GPUAccumulators? = nil) throws -> ScopeSummary {
    guard width >= 0, height >= 0, pixels.count == width*height else { throw ScopeMeasureError.unsupportedBuffer }
    return try calculate(width:width,height:height,frame:frame,region:region,accumulators:accumulators) { pixels[$0] }
  }
  private static func calculate(width:Int,height:Int,frame:ScopeSummary.Frame,region:ScopeRegion?,accumulators:GPUAccumulators?,read:(Int)->SIMD3<Float>) throws -> ScopeSummary {
    var result = ScopeSummary(); result.frame=frame; result.frame.size=[width,height]
    if frame.item == nil { result.validity["frame.item"]="not_supplied" }
    var regionSamples = [Sample]()
    var count=0, outOfGamut=0, sumCb=0.0,sumCr=0.0
    var chromas=[Float](), hues=[Double](repeating:0,count:12)
    var ds=[Distribution](repeating:Distribution(),count:4)
    var columns=[Distribution](repeating:Distribution(),count:8)
    var bands=[SIMD4<Double>](repeating:.zero,count:3), bandVectors=[SIMD2<Double>](repeating:.zero,count:3)
    let needsFrameCPU=accumulators == nil || (accumulators?.chromaOverflow ?? 0) > 0
    if let region {
      guard region.x0.isFinite,region.y0.isFinite,region.x1.isFinite,region.y1.isFinite,
        (0...1).contains(region.x0),(0...1).contains(region.y0),(0...1).contains(region.x1),(0...1).contains(region.y1),region.x0 < region.x1,region.y0 < region.y1 else { throw ScopeMeasureError.unsupportedBuffer }
    }
    let x0=region.map { Int(ceil($0.x0*Double(width)-0.5)) } ?? 0
    let x1=region.map { Int(ceil($0.x1*Double(width)-0.5)) } ?? width
    let y0=region.map { Int(ceil($0.y0*Double(height)-0.5)) } ?? 0
    let y1=region.map { Int(ceil($0.y1*Double(height)-0.5)) } ?? height
    let left=needsFrameCPU ? 0 : x0,right=needsFrameCPU ? width : (region == nil ? 0 : x1)
    let top=needsFrameCPU ? 0 : y0,bottom=needsFrameCPU ? height : (region == nil ? 0 : y1)
    if needsFrameCPU { chromas.reserveCapacity(width*height) }
    if region != nil { regionSamples.reserveCapacity(max(0,x1-x0)*max(0,y1-y0)) }
    for y in top..<bottom { for x in left..<right {
      if !needsFrameCPU && region == nil { continue }
      let pixel=read(y*width+x)
      guard pixel.x.isFinite && pixel.y.isFinite && pixel.z.isFinite else { throw ScopeMeasureError.internalNonfinite }
      let sample=Sample(pixel,column:min(7,x*8/max(1,width)))
      if region != nil && x >= x0 && x < x1 && y >= y0 && y < y1 { regionSamples.append(sample) }
      if !needsFrameCPU { continue }
      let r=sample.r,g=sample.g,b=sample.b,sy=sample.y,cb=sample.cb,cr=sample.cr,c=hypot(cb,cr)
      count += 1
      if accumulators == nil { ds[0].add(r*100); ds[1].add(g*100); ds[2].add(b*100); ds[3].add(sy*100); columns[sample.column].add(sy*100) }
      sumCb += cb; sumCr += cr; chromas.append(Float(c))
      if c >= 0.02 { hues[min(11,Int(angle(cb,cr)/30))] += c }
      if r < -0.05 || r > 1.05 || g < -0.05 || g > 1.05 || b < -0.05 || b > 1.05 { outOfGamut += 1 }
      if sy >= 0 && sy <= 0.2 { bands[0] += SIMD4(r,g,b,1); bandVectors[0] += SIMD2(cb,cr) }
      if sy >= 0.35 && sy <= 0.65 { bands[1] += SIMD4(r,g,b,1); bandVectors[1] += SIMD2(cb,cr) }
      if sy >= 0.8 && sy <= 1 { bands[2] += SIMD4(r,g,b,1); bandVectors[2] += SIMD2(cb,cr) }
    } }
    if let gpu=accumulators,!needsFrameCPU { count=gpu.channels[0].count }
    let denom=Double(max(1,count))
    if let gpu = accumulators {
      guard gpu.channels.count == 4, gpu.channels.allSatisfy({ $0.count == count }) else { throw ScopeMeasureError.unsupportedBuffer }
      for k in 0..<4 {
        let g=gpu.channels[k]
        ds[k].bins=g.bins.map(Int.init); ds[k].count=g.count; ds[k].sum=g.sum*100; ds[k].low=g.low*100; ds[k].high=g.high*100
        ds[k].under=g.under; ds[k].over=g.over; ds[k].below=g.below; ds[k].above=g.above; ds[k].above105=g.above105
      }
      sumCb=gpu.cb; sumCr=gpu.cr; outOfGamut=gpu.outOfGamut; hues=gpu.chromaOverflow > 0 ? hues : gpu.hueWeights; bands=gpu.bands
      for k in 0..<3 { let b=bands[k],y=0.2126*b.x+0.7152*b.y+0.0722*b.z; bandVectors[k]=SIMD2((b.z-y)/1.8556,(b.x-y)/1.5748) }
      for k in 0..<8 {
        let g=gpu.columns[k]; columns[k].bins=g.bins.map(Int.init); columns[k].count=g.count; columns[k].low=g.low*100; columns[k].high=g.high*100; columns[k].under=g.under; columns[k].over=g.over
      }
    }
    func pct(_ d: Distribution,_ p: Double,_ path: String) -> Double? {
      let v=d.percentile(p)
      if v == nil { result.validity[path]=d.count == 0 ? "empty" : "beyond_measurement_range" }
      return v
    }
    for p in percentiles { let key=String(format:"%g",p); result.luma.p[key] = .some(pct(ds[3],p,"luma.p."+key)) }
    if count > 0 {
      result.luma.mean=ds[3].sum/denom; result.luma.extents=[ds[3].low,ds[3].high]
      result.luma.pctBelow0=Double(ds[3].below)/denom*100; result.luma.pctAbove100=Double(ds[3].above)/denom*100; result.luma.pctAbove105=Double(ds[3].above105)/denom*100
      result.rgb.mean = .init(R:ds[0].sum/denom,G:ds[1].sum/denom,B:ds[2].sum/denom)
    } else {
      for path in ["luma.mean","luma.extents","luma.pct_below_0","luma.pct_above_100","luma.pct_above_105","rgb.mean.R","rgb.mean.G","rgb.mean.B"] { result.validity[path]="empty" }
    }
    func rgb(_ p:Double,_ name:String) -> ScopeSummary.RGB { .init(R:pct(ds[0],p,"rgb."+name+".R"),G:pct(ds[1],p,"rgb."+name+".G"),B:pct(ds[2],p,"rgb."+name+".B")) }
    result.rgb.p1=rgb(1,"p1"); result.rgb.p50=rgb(50,"p50"); result.rgb.p99=rgb(99,"p99")
    for (k,name) in ["shadows_0_20","mids_35_65","highlights_80_100"].enumerated() {
      let band=bands[k], n=band.w; var value=ScopeSummary.Band()
      value.pct=n/denom*100
      if n == 0 {
        for field in ["R","G","B","Cb","Cr"] { result.validity["balance_by_band."+name+"."+field]="empty_band" }
      } else { value.R=band.x/n*100; value.G=band.y/n*100; value.B=band.z/n*100; value.Cb=bandVectors[k].x/n; value.Cr=bandVectors[k].y/n }
      result.balanceByBand[name]=value
    }
    let cb=sumCb/denom, cr=sumCr/denom, chroma=hypot(cb,cr)
    if count > 0 { result.vectorscope.meanVec.chroma=chroma; result.vectorscope.outOfGamutPct=Double(outOfGamut)/denom*100; result.vectorscope.p99Chroma=chromaPercentile(&chromas,99)
      if let gpu=accumulators,gpu.chromaOverflow == 0 {
        // Chroma has its own 16384-bin distribution on 0...16; it is
        // independent of the +/-0.6 vector display grid.
        let merged=gpu.chromaBins
        let rank=0.99*Double(count-1)
        func at(_ n:Int)->Double {
          var before=0
          for (bin,hits) in merged.enumerated() where hits > 0 {
            if n < before+Int(hits) { return min(gpu.chromaHigh,max(gpu.chromaLow,(Double(bin)+(Double(n-before)+0.5)/Double(hits))/1024)) }
            before += Int(hits)
          }
          return gpu.chromaHigh
        }
        let n=Int(rank),a=at(n),b=at(min(count-1,n+1)); result.vectorscope.p99Chroma=a+(b-a)*(rank-Double(n))
      } }
    else { for field in ["mean_vec.chroma","p99_chroma","out_of_gamut_pct"] { result.validity["vectorscope."+field]="empty" } }
    if chroma >= 0.002 { result.vectorscope.meanVec.angle=angle(cb,cr) } else { result.validity["vectorscope.mean_vec.angle"]=count == 0 ? "empty" : "zero_resultant" }
    let total=hues.reduce(0,+)
    if total > 0 { result.vectorscope.hueHist12=hues.map{$0/total} } else { result.validity["vectorscope.hue_hist_12"]="no_chromatic_pixels" }
    result.spatialLuma.columns8P50=columns.enumerated().map { pct($0.element,50,"spatial_luma.columns_8_p50[\($0.offset)]") }
    if let region { result.region=regionStats(regionSamples,box:region,validity:&result.validity) }
    else { result.validity["region"]="not_requested" }
    return result
  }
  private static func chromaPercentile(_ a:inout [Float],_ p:Double) -> Double? {
    guard !a.isEmpty else { return nil }
    func select(_ k:Int) -> Float {
      var left=0,right=a.count-1
      while left < right {
        let pivot=a[(left+right)/2]; var i=left,j=right
        while i <= j {
          while a[i] < pivot { i += 1 }; while a[j] > pivot { j -= 1 }
          if i <= j { a.swapAt(i,j); i += 1; j -= 1 }
        }
        if k <= j { right=j } else if k >= i { left=i } else { return a[k] }
      }
      return a[k]
    }
    let rank=p/100*Double(a.count-1),k=Int(rank),lo=Double(select(k)),hi=Double(select(min(k+1,a.count-1)))
    return lo+(hi-lo)*(rank-Double(k))
  }
  private static func selectedPercentile(_ values:inout [Double],_ p:Double) -> Double? {
    guard !values.isEmpty else { return nil }
    func select(_ k:Int) -> Double {
      var left=0,right=values.count-1
      while left < right {
        let pivot=values[(left+right)/2]; var i=left,j=right
        while i <= j {
          while values[i] < pivot { i += 1 }; while values[j] > pivot { j -= 1 }
          if i <= j { values.swapAt(i,j); i += 1; j -= 1 }
        }
        if k <= j { right=j } else if k >= i { left=i } else { return values[k] }
      }
      return values[k]
    }
    let rank=p/100*Double(values.count-1),k=Int(rank),a=select(k),b=select(min(k+1,values.count-1))
    return a+(b-a)*(rank-Double(k))
  }
  private static func angle(_ cb:Double,_ cr:Double) -> Double { let v=atan2(cr,cb)*180/Double.pi; return v < 0 ? v+360 : v }
  public static func skinDelta(_ hue:Double) -> Double { var d=(123-hue).truncatingRemainder(dividingBy:360); if d <= -180 { d += 360 }; if d > 180 { d -= 360 }; return d }
  private static func regionStats(_ samples:[Sample],box:ScopeRegion,validity:inout [String:String]) -> ScopeSummary.Region {
    var ys=samples.map(\.y),cs=samples.map(\.c)
    let lo=selectedPercentile(&ys,5) ?? 0,hi=selectedPercentile(&ys,95) ?? 0,median=selectedPercentile(&cs,50) ?? 0
    for i in cs.indices { cs[i]=abs(cs[i]-median) }
    let mad=selectedPercentile(&cs,50) ?? 0
    let kept=samples.filter { $0.y >= lo && $0.y <= hi && (mad == 0 || abs($0.c-median) <= 3*mad) }
    var r=ScopeSummary.Region(box:box,n:kept.count,rejectedPct:samples.isEmpty ? 0 : Double(samples.count-kept.count)/Double(samples.count)*100)
    func missing(_ fields:[String],_ reason:String) { for field in fields { validity["region."+field]=reason } }
    guard kept.count >= 500 else { missing(["Y_mean","rgb_mean","hue","streak_axis","chroma","hue_spread","delta_to_skin_line"],"too_few_pixels"); return r }
    let n=Double(kept.count)
    r.yMean=kept.reduce(0){$0+$1.y}/n*100; r.rgbMean = .init(R:kept.reduce(0){$0+$1.r}/n*100,G:kept.reduce(0){$0+$1.g}/n*100,B:kept.reduce(0){$0+$1.b}/n*100)
    let eligible=kept.filter{$0.c >= 0.002}, sumC=eligible.reduce(0){$0+$1.c}
    guard eligible.count >= 50, sumC/Double(eligible.count) >= 0.005 else { missing(["hue","streak_axis","chroma","hue_spread","delta_to_skin_line"],"insufficient_chroma"); return r }
    let cb=eligible.reduce(0){$0+$1.cb}, cr=eligible.reduce(0){$0+$1.cr}, length=hypot(cb,cr)
    r.chroma=length/Double(eligible.count)
    if r.chroma! >= 0.002 { r.hue=angle(cb,cr); r.deltaToSkinLine=skinDelta(r.hue!) } else { missing(["hue","delta_to_skin_line"],"zero_resultant") }
    let resultant=min(1,max(0,length/sumC))
    if resultant >= 1e-3 { r.hueSpread=sqrt(-2*log(resultant))*180/Double.pi } else { missing(["hue_spread"],"zero_resultant") }
    let a=eligible.reduce(0){$0+$1.cb*$1.cb}, b=eligible.reduce(0){$0+$1.cr*$1.cr}, cross=eligible.reduce(0){$0+$1.cb*$1.cr}
    if hypot(a-b,2*cross)/max(Double.leastNormalMagnitude,a+b) < 0.05 { missing(["streak_axis"],"ambiguous_axis") }
    else {
      var axis=0.5*atan2(2*cross,a-b)*180/Double.pi
      while axis < 0 { axis += 180 }
      if let hue=r.hue { while axis-hue > 90 { axis -= 180 }; while axis-hue < -90 { axis += 180 }; if axis < 0 { axis += 360 } }
      axis=axis.truncatingRemainder(dividingBy:360)
      if axis < 0 { axis += 360 }
      r.streakAxis=axis
    }
    return r
  }
  public static func encoded(_ summary:ScopeSummary) throws -> Data {
    do {
      let data=try JSONEncoder().encode(summary)
      var object=try JSONSerialization.jsonObject(with:data) as! [String:Any]
      object["stats_scope"]="frame"
      return try JSONSerialization.data(withJSONObject:object,options:.sortedKeys)
    } catch { throw ScopeMeasureError.internalNonfinite }
  }
}
