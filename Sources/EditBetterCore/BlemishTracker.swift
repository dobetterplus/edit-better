import Foundation
import CoreGraphics
import Accelerate

public enum BlemishTracker {
  /// Queue-owned dependencies are inherited only by this analysis task, never guessed from a key.
  @TaskLocal public static var scope: (FaceDemand,FaceCacheStore)?
  // Scoped durable-landing delivery; never installed outside the queue task.
  @TaskLocal static var landingForQueue: (@Sendable (FaceDataChange) -> Void)?
  public static func track(key: FaceSpotKey,spot: HealSpot,ranges: [FaceRange]) async throws -> SpotTrack { try await run(key:key,spot:spot,ranges:ranges) }
  public static func retrack(key: FaceSpotKey,spot: HealSpot,segment: FaceRange) async throws -> SpotTrack { try await run(key:key,spot:spot,ranges:[segment]) }

  public struct Parameters: Codable, Equatable, Sendable {
    public var radius: Double,referenceContrast: Double
    // SOURCE: Pace's linear cost, rescaled by r_P=20 and d_ref,P=10.9048.
    public var emission=1.0,threshold=4.5/10.9048,transition=0.05*20/10.9048,estimate=0.01*20/10.9048,candidate=3/10.9048
    public init(radius: Double,referenceContrast: Double) { self.radius=radius;self.referenceContrast=referenceContrast }
  }
  public struct Candidate: Codable, Equatable, Sendable {
    public var point: SIMD2<Double>,value: Double
    public init(_ point: SIMD2<Double>,value: Double) { self.point=point;self.value=value }
  }
  public struct Segment: Codable, Equatable, Sendable {
    public var start,end,origin: Int
    public var previous,next: SpotAnchor?
    public init(start: Int,end: Int,origin: Int,previous: SpotAnchor?,next: SpotAnchor?) { self.start=start;self.end=end;self.origin=origin;self.previous=previous;self.next=next }
    public var backward: Bool { previous == nil }
    public var last: Int { backward ? origin-start : end-origin-(next == nil ? 1 : 0) }
    public var ownedEnd: Int { backward ? last+1 : end-origin }
    public func frame(_ q: Int) -> Int { backward ? origin-q : origin+q }
    public func chain(_ frame: Int) -> Int { backward ? origin-frame : frame-origin }
    public func owns(_ frame: Int) -> Bool { frame >= start && frame < end }
  }
  public static func segments(spot: HealSpot,count: Int,index: (Time) -> Int) -> [Segment] {
    let anchors=([spot.reference]+spot.corrections).sorted { $0.time < $1.time }
    var unique=[SpotAnchor]()
    for a in anchors { if unique.last?.time == a.time { unique[unique.count-1]=a } else { unique.append(a) } }
    guard let first=unique.first else { return [] }
    var result=[Segment]()
    if index(first.time) > 0 { result.append(.init(start:0,end:index(first.time),origin:index(first.time),previous:nil,next:first)) }
    for i in unique.indices {
      let a=unique[i],b=i+1 < unique.count ? unique[i+1] : nil
      let start=index(a.time),end=b.map { index($0.time) } ?? count
      if end > start { result.append(.init(start:start,end:end,origin:start,previous:a,next:b)) }
    }
    return result
  }
  /// ONE dependency rule in chain coordinates (inclusive). The +905 covers prediction,
  /// SG, velocity and gate. E is the last frame in the RAW block, then 30 look-ahead.
  public static func support(segment: Segment,frames: Range<Int>) -> ClosedRange<Int> {
    if fault("support930") { return 0...min(segment.last,frames.upperBound+930) }
    let near=max(0,frames.lowerBound-5)
    let far=min(segment.last,((max(frames.lowerBound,frames.upperBound-1)+905)/300+1)*300-1+30)
    return min(near,far)...far
  }
  public static func segmentKey(_ segment: Segment,key: FaceSpotKey,spot: HealSpot) -> String {
    struct Recipe: Encodable { var target: FaceTargetKey;var reference: SpotAnchor;var radius: Double;var previous,next: SpotAnchor?;var version: String;var parameters: Parameters;var allCorrections: [SpotAnchor]? }
    return FaceCanonical.digest(Recipe(target:key.target,reference:spot.reference,radius:spot.radius,previous:segment.previous,next:segment.next,version:key.trackerVersion,parameters:.init(radius:spot.radius,referenceContrast:10.9048),allCorrections:fault("all-corrections") ? spot.corrections : nil))
  }
  // SELFTEST HOOK: WO09L1B. Child-only named faults; normal processes have no environment entry.
  private static let faultsForChecks=Set((ProcessInfo.processInfo.environment["EB_BLEMISH_FAULT"] ?? "").split(separator:",").map(String.init))
  public static func fault(_ name: String) -> Bool { faultsForChecks.contains(name) }
  public static func referenceKey(key: FaceSpotKey,spot: HealSpot) -> FaceSpotKey {
    var result=FaceSpotKey(target:key.target,spot:HealSpot(reference:spot.reference,radius:spot.radius),trackerVersion:key.trackerVersion)
    result.recipeDigest="reference-"+result.recipeDigest;return result
  }
  static func norm(_ p: SIMD2<Double>) -> Double { hypot(p.x,p.y) }
  static func point(_ p: FacePoint) -> SIMD2<Double> { .init(p.x,p.y) }
  static func point(_ a: SpotAnchor) -> SIMD2<Double> { .init(a.x,a.y) }

  /// Single product/answer-key core. Virtual is always last; strict comparisons preserve
  /// numpy argmin's first-state tie rule. Forced states are literal anchors.
  public static func viterbi(states: [[Candidate]],e: [SIMD2<Double>],params p: Parameters,forcedStart: SIMD2<Double>?=nil,forcedEnd: SIMD2<Double>?=nil) -> [Int] {
    guard !states.isEmpty,states.count == e.count,p.radius > 0,p.referenceContrast > 0 else { return [] }
    let squared=fault("squared-transition")
    var rows=states.enumerated().map { i,c in c+[Candidate(e[i],value:0)] }
    if let forcedStart { rows[0]=[Candidate(forcedStart,value:0)] }
    if let forcedEnd { rows[rows.count-1]=[Candidate(forcedEnd,value:0)] }
    func cost(_ c: Candidate,_ estimate: SIMD2<Double>,virtual: Bool) -> Double {
      (virtual ? 0 : -p.emission*(c.value/p.referenceContrast-p.threshold))+p.estimate*norm(c.point-estimate)/p.radius
    }
    var costs=rows[0].enumerated().map { j,c in cost(c,e[0],virtual:forcedStart != nil || j == rows[0].count-1) }
    var back=[[Int]]()
    if rows.count > 1 { for i in 1..<rows.count {
      var next=[Double](repeating:0,count:rows[i].count),indices=[Int](repeating:0,count:rows[i].count)
      for j in rows[i].indices {
        var best=Double.infinity,chosen=0
        for k in rows[i-1].indices {
          let displacement=norm((rows[i][j].point-rows[i-1][k].point)-(e[i]-e[i-1]))
          let transition=squared ? p.transition*pow(displacement/p.radius,2) : p.transition*displacement/p.radius
          let value=costs[k]+transition
          if value < best { best=value;chosen=k }
        }
        let forced=i == rows.count-1 && forcedEnd != nil
        next[j]=best+cost(rows[i][j],e[i],virtual:forced || j == rows[i].count-1);indices[j]=chosen
      }
      back.append(indices);costs=next
    } }
    var j=costs.indices.min { costs[$0] < costs[$1] } ?? 0,path=[Int](repeating:0,count:rows.count)
    path[rows.count-1]=j
    if rows.count > 1 { for i in stride(from:rows.count-1,through:1,by:-1) { j=back[i-1][j];path[i-1]=j } }
    return path
  }

  public struct Signal: Sendable {
    public var crop: FaceAnalyzer.Crop
    public var lightness,a,red,dark: [Double]
    public func values(dark: Bool) -> [Double] { dark ? self.dark : red }
  }
  /// Exact sRGB -> D65 XYZ -> Lab formula/constants, independent of OpenCV's rounding table.
  public static func signal(_ crop: FaceAnalyzer.Crop,radius: Double) throws -> Signal {
    guard crop.width > 0,crop.height > 0,crop.rgb.count == crop.width*crop.height*3,crop.rgb.allSatisfy({$0.isFinite}),radius.isFinite,radius > 0 else { throw EditError.invalid("analysis_incomplete: invalid blemish crop") }
    var l=[Double](),a=[Double]();l.reserveCapacity(crop.width*crop.height);a.reserveCapacity(crop.width*crop.height)
    let encoded=fault("signal-encoded")
    func linear(_ x: Double) -> Double { if encoded { return x };return x <= 0.04045 ? x/12.92 : pow((x+0.055)/1.055,2.4) }
    func f(_ t: Double) -> Double { t > 0.008856 ? cbrt(t) : 7.787*t+16.0/116 }
    for i in 0..<(crop.width*crop.height) {
      let r=linear(crop.rgb[i*3]),g=linear(crop.rgb[i*3+1]),b=linear(crop.rgb[i*3+2])
      let luminance=0.212671*r+0.715160*g+0.072169*b
      let x=f((0.412453*r+0.357580*g+0.180423*b)/0.950456),y=f(luminance)
      l.append(luminance > 0.008856 ? 116*y-16 : 903.3*luminance);a.append(500*(x-y))
    }
    let af=gaussian(a,width:crop.width,height:crop.height,sigma:0.15*radius),aslow=gaussian(a,width:crop.width,height:crop.height,sigma:0.75*radius)
    let lf=gaussian(l,width:crop.width,height:crop.height,sigma:0.15*radius),lslow=gaussian(l,width:crop.width,height:crop.height,sigma:0.75*radius)
    let red=zip(af,aslow).map(-)
    return .init(crop:crop,lightness:l,a:a,red:fault("absolute-red") ? red.map(abs) : red,dark:zip(lslow,lf).map(-))
  }
  private static func gaussian(_ image: [Double],width: Int,height: Int,sigma: Double) -> [Double] {
    let radius=Int((4*sigma).rounded()),weights=(-radius...radius).map { exp(-Double($0*$0)/(2*sigma*sigma)) },sum=weights.reduce(0,+),kernel=weights.map {$0/sum}
    func reflect(_ value: Int,_ size: Int) -> Int { if size == 1 { return 0 };var v=value;while v < 0 || v >= size { v=v < 0 ? -v : 2*size-2-v };return v }
    func rows(_ source: [Double],width: Int,height: Int) -> [Double] {
      var result=[Double](repeating:0,count:source.count),padded=[Double](repeating:0,count:width+2*radius)
      for y in 0..<height {
        for x in padded.indices { padded[x]=source[y*width+reflect(x-radius,width)] }
        padded.withUnsafeBufferPointer { p in kernel.withUnsafeBufferPointer { k in result.withUnsafeMutableBufferPointer { out in
          vDSP_convD(p.baseAddress!,1,k.baseAddress!,1,out.baseAddress!+y*width,1,vDSP_Length(width),vDSP_Length(kernel.count))
        } } }
      }
      return result
    }
    let horizontal=rows(image,width:width,height:height)
    var transpose=[Double](repeating:0,count:image.count)
    for y in 0..<height { for x in 0..<width { transpose[x*height+y]=horizontal[y*width+x] } }
    let vertical=rows(transpose,width:height,height:width)
    var result=[Double](repeating:0,count:image.count)
    for y in 0..<height { for x in 0..<width { result[y*width+x]=vertical[x*height+y] } }
    return result
  }
  static func mean(_ points: [FacePoint]) -> SIMD2<Double>? { points.isEmpty ? nil : points.map(point).reduce(.zero,+)/Double(points.count) }
  public static func referenceRotation(_ f: FaceFrame) throws -> Double {
    guard let a=mean(f.landmarks.leftEye),let b=mean(f.landmarks.rightEye) else { throw EditError.invalid("analysis_incomplete: reference eyes missing") }
    let left=a.x <= b.x ? a : b,right=a.x <= b.x ? b : a
    return atan2(right.y-left.y,right.x-left.x)
  }
  public static func contains(_ point: SIMD2<Double>,polygon: [FacePoint]) -> Bool {
    guard polygon.count >= 3 else { return false }
    var inside=false,j=polygon.count-1
    for i in polygon.indices {
      let a=polygon[i],b=polygon[j]
      if (a.y > point.y) != (b.y > point.y),point.x < (b.x-a.x)*(point.y-a.y)/(b.y-a.y)+a.x { inside.toggle() };j=i
    }
    return inside
  }
  static func contains(_ point: SIMD2<Double>,polygons: [FacePolygon]) -> Bool {
    polygons.contains { contains(point,polygon:$0.outer) && !$0.holes.contains(where:{contains(point,polygon:$0)}) }
  }
  static func protected(_ frame: FaceFrame,growth: Double) -> [[FacePoint]] {
    [frame.landmarks.innerLips,frame.landmarks.outerLips].map { FaceRegions.closed(FaceRegions.offset(FaceRegions.hull($0),by:growth)) }+FaceRegions.polygons(.eyes,frame:frame).map { FaceRegions.offset($0.outer,by:growth) }
  }
  /// `scale` > 1: `s` was computed on a radius-normalised crop (see `normalised`); its pixel X covers source
  /// [crop.x+X*scale, crop.x+(X+1)*scale), so peaks map back to SOURCE coordinates. scale 1 = the original full-res rule.
  public static func candidates(_ s: Signal,estimate: SIMD2<Double>,radius: Double,dark: Bool,referenceContrast: Double,frame: FaceFrame,offset: SIMD2<Double> = .zero,scale: Double=1) -> [Candidate] {
    let values=s.values(dark:dark),w=s.crop.width,h=s.crop.height,polygons=protected(frame,growth:0.2*radius)
    var result=[Candidate]()
    for y in 3..<(h-3) { for x in 3..<(w-3) {
      // DIAG-L1B: the peak (pixel centre) is the blemish; p is where the CLICK sits relative to it.
      // SELFTEST HOOK: BLEMISH-SPEED. Known-bad "scale-back-off": normalised peaks read as source pixels.
      let peak=scale == 1 || BlemishTracker.fault("scale-back-off") ? SIMD2(Double(s.crop.x+x)+0.5,Double(s.crop.y+y)+0.5) : SIMD2(Double(s.crop.x)+(Double(x)+0.5)*scale,Double(s.crop.y)+(Double(y)+0.5)*scale),p=peak+offset,v=values[y*w+x]
      guard norm(p-estimate) <= 3*radius,v >= (3/10.9048)*referenceContrast,!polygons.contains(where:{contains(peak,polygon:$0)}) else { continue }
      var maximum=true
      for dy in -3...3 { for dx in -3...3 where dy != 0 || dx != 0 {
        let other=values[(y+dy)*w+x+dx]
        if other > v || (other == v && (dy < 0 || (dy == 0 && dx < 0))) { maximum=false;break }
      };if !maximum { break } }
      if maximum { result.append(.init(p,value:v)) }
    } }
    result.sort { $0.value == $1.value ? ($0.point.y == $1.point.y ? $0.point.x < $1.point.x : $0.point.y < $1.point.y) : $0.value > $1.value }
    return Array(result.prefix(6))
  }
  public struct Raw: Codable, Equatable, Sendable {
    public var index,chain: Int
    public var time,duration: Time
    public var estimate,position: SIMD2<Double>
    public var radius,angle: Double
    public var state: SpotState
    public var missing: Bool
    public var heldOffset: SIMD2<Double>
    public var runStart: Int
    public init(index: Int,chain: Int,time: Time,duration: Time,estimate: SIMD2<Double>,position: SIMD2<Double>,radius: Double,angle: Double,state: SpotState,missing: Bool,heldOffset: SIMD2<Double>,runStart: Int) { self.index=index;self.chain=chain;self.time=time;self.duration=duration;self.estimate=estimate;self.position=position;self.radius=radius;self.angle=angle;self.state=state;self.missing=missing;self.heldOffset=heldOffset;self.runStart=runStart }
  }
  /// The same pure RAW-block operation serves the real crop pipeline and the math checks.
  /// Inputs contain at most 300 own frames + 30 look-ahead; previous is RAW, never FINAL.
  public static func rawBlock(inputs: [Raw],states: [[Candidate]],params: Parameters,previous: Raw?) throws -> [Raw] {
    guard !inputs.isEmpty,inputs.count <= 330,inputs.count == states.count,
      zip(inputs,inputs.dropFirst()).allSatisfy({$0.chain < $1.chain}) else { throw EditError.invalid("analysis_incomplete: invalid RAW block inputs") }
    let valid=inputs.indices.filter {!inputs[$0].missing}
    var sequence=valid.map {states[$0]},e=valid.map {inputs[$0].estimate}
    if let previous { sequence.insert([],at:0);e.insert(previous.estimate,at:0) }
    let start: SIMD2<Double>
    if let previous { start=fault("raw-final-state") && previous.state == .predicted ? previous.estimate+previous.heldOffset : previous.position }
    else { guard let first=valid.first,inputs[first].state == .forced else { throw EditError.invalid("analysis_incomplete: RAW origin is not forced") };start=inputs[first].position }
    let end=valid.last.flatMap {inputs[$0].state == .forced ? inputs[$0].position : nil}
    let path=viterbi(states:sequence,e:e,params:params,forcedStart:start,forcedEnd:end)
    guard path.count == sequence.count else { throw EditError.invalid("analysis_incomplete: invalid RAW state sequence") }
    var result=[Raw](),cursor=0,held=previous?.heldOffset ?? .zero,runStart=previous?.runStart ?? inputs[0].chain
    for i in inputs.indices {
      var row=inputs[i]
      if !row.missing {
        let state=path[cursor+(previous == nil ? 0 : 1)];cursor+=1
        if row.state != .forced {
          if state < states[i].count { row.state = .tracked;row.position=states[i][state].point }
          else { row.state = .predicted;row.position=row.estimate }
        }
        if row.state != .predicted { held=row.position-row.estimate;runStart=row.chain+1 }
      }
      row.heldOffset=held;row.runStart=runStart;result.append(row)
    }
    return result
  }

  /// Order-2 least squares on the five nearest in-segment samples; anchors are never filtered.
  public static func smooth(_ points: [SIMD2<Double>],forced: Set<Int>=[],indices: [Int]?=nil) -> [SIMD2<Double>] {
    guard points.count >= 5 else { return points }
    return points.indices.map { i in
      if forced.contains(i) { return points[i] }
      let lo=max(0,min(points.count-5,i-2)),xs=(lo..<(lo+5)).map { Double((indices?[$0] ?? $0)-(indices?[i] ?? i)) }
      let matrix=(0..<3).map { r in (0..<3).map { c in xs.reduce(0) {$0+pow($1,Double(r+c))} } }
      func fit(_ axis: Int) -> Double {
        let rhs=(0..<3).map { power in xs.enumerated().reduce(0.0) { $0+points[lo+$1.offset][axis]*pow($1.element,Double(power)) } }
        return solve(matrix,rhs)?[0] ?? points[i][axis]
      }
      return SIMD2(fit(0),fit(1))
    }
  }
  static func solve(_ matrix: [[Double]],_ rhs: [Double]) -> [Double]? {
    let n=rhs.count;var a=zip(matrix,rhs).map { $0+[$1] }
    for c in 0..<n {
      let pivot=(c..<n).max { abs(a[$0][c]) < abs(a[$1][c]) }!
      guard a[pivot][c] != 0 else { return nil };a.swapAt(c,pivot)
      let v=a[c][c];for j in c...n { a[c][j]/=v }
      for r in 0..<n where r != c { let v=a[r][c];for j in c...n { a[r][j]-=v*a[c][j] } }
    }
    return a.map {$0[n]}
  }

  // SELFTEST HOOK: WO09L1B. Nil in production; scoped callers restore hooks with defer.
  public nonisolated(unsafe) static var frameSourceForChecks: (@Sendable (Int,CGRect) throws -> FaceAnalyzer.Crop)?
  public nonisolated(unsafe) static var candidatesForChecks: (@Sendable (Int) -> (SIMD2<Double>,[Candidate]))?
  public nonisolated(unsafe) static var framesTrackedForChecks: (@Sendable (Int) -> Void)?
  public nonisolated(unsafe) static var readLogForChecks: (@Sendable (Int) -> Void)?
  public nonisolated(unsafe) static var writeLogForChecks: (@Sendable (String,Range<Int>,ClosedRange<Int>,Set<Int>) -> Void)?
  public nonisolated(unsafe) static var retainPerFrameForChecks: (@Sendable (Int) -> Void)?
  // SELFTEST HOOK: BLEMISH-SPEED. False in production (parallel detection); BS-C1 runs the serial path beside it.
  public nonisolated(unsafe) static var serialForChecks=false
  // SELFTEST HOOK: BLEMISH-SPEED change 2. True = the original full-res detection at every radius.
  public nonisolated(unsafe) static var fullResForChecks=false
  public nonisolated(unsafe) static var candidateLogForChecks: (@Sendable (Int,[Candidate]) -> Void)?
  public nonisolated(unsafe) static var batchBytesForChecks: (@Sendable (Int) -> Void)?
}

/// BLEMISH-SPEED (10/17): per-frame candidate detection (signal + candidates) is 93% of tracking time and has no
/// frame-to-frame dependency inside a read block, so batches of frames run concurrently with identical answers.
extension BlemishTracker {
  /// Frames per concurrent batch. Crops are owned [Double] copies (never pool buffers), so the extra memory is one
  /// batch of crops: measured 129 MB peak at r=66 on 6K (BS-C1), plus each worker's signal scratch.
  public static let detectBatch=8
  // SELFTEST HOOK: BLEMISH-SPEED. Worker cap for check legs beside a full set (EB_BLEMISH_WORKERS); production = one per batch slot.
  static let detectWorkers=max(1,min(detectBatch,Int(ProcessInfo.processInfo.environment["EB_BLEMISH_WORKERS"] ?? "") ?? detectBatch))
  static var serialDetection: Bool { serialForChecks || fault("serial-detect") || fault("serial-fullres") }
  /// Every blemish FaceSpotKey's default recipe version. "2" (10/17) = radius-normalised detection; a "1" cache row
  /// (full-res detection) has a different segment/reference digest and is never reused (BS-C3).
  public static let trackerVersion="3"
  /// Hand-over-face check (a second full 6K decode of the clip for Vision hand pose). Off by default since the lean
  /// fix of 11/29/2026; turn on only if a hand crossing a healed spot ever smears it.
  public nonisolated(unsafe) static var handCheck=false
  /// The working radius detection runs at: the tracker's parameters are Pace's at r_P=20.
  public static let workingRadius=20.0
  /// Per-spot downscale: r <= 20 stays full res (byte-identical to the original path); never upsamples.
  public static func detectScale(spotRadius: Double) -> Double { !fullResForChecks && !fault("full-res") && !fault("serial-fullres") && spotRadius > workingRadius ? spotRadius/workingRadius : 1 }
  /// Area-average resample of a source crop by `scale` (> 1). Keeps the SOURCE origin in x/y; only `candidates(scale:)` reads it.
  public static func normalised(_ c: FaceAnalyzer.Crop,scale s: Double) -> FaceAnalyzer.Crop {
    let w=Int(Double(c.width)/s),h=Int(Double(c.height)/s)
    guard s > 1,w > 0,h > 0 else { return c }
    func taps(_ n: Int) -> [[(Int,Double)]] {
      (0..<n).map { X in
        let a=Double(X)*s,b=Double(X+1)*s;var result=[(Int,Double)](),x=Int(a)
        while Double(x) < b { let lo=max(a,Double(x)),hi=min(b,Double(x+1));if hi > lo { result.append((x,(hi-lo)/s)) };x+=1 }
        return result
      }
    }
    let tx=taps(w),ty=taps(h)
    var rows=[Double](repeating:0,count:c.height*w*3)
    for y in 0..<c.height { for X in 0..<w { for (x,weight) in tx[X] { for k in 0..<3 { rows[(y*w+X)*3+k]+=weight*c.rgb[(y*c.width+x)*3+k] } } } }
    var rgb=[Double](repeating:0,count:h*w*3)
    for Y in 0..<h { for (y,weight) in ty[Y] { for X in 0..<w { for k in 0..<3 { rgb[(Y*w+X)*3+k]+=weight*rows[(y*w+X)*3+k] } } } }
    return .init(width:w,height:h,x:c.x,y:c.y,rgb:rgb)
  }
  struct DetectJob: Sendable { var image: FaceAnalyzer.Crop,estimate: SIMD2<Double>,radius: Double,frame: FaceFrame,offset: SIMD2<Double>,scale: Double }
  static func detectOne(_ j: DetectJob,dark: Bool,referenceContrast: Double) throws -> [Candidate] {
    guard j.scale > 1 else { return candidates(try signal(j.image,radius:j.radius),estimate:j.estimate,radius:j.radius,dark:dark,referenceContrast:referenceContrast,frame:j.frame,offset:j.offset) }
    return candidates(try signal(normalised(j.image,scale:j.scale),radius:j.radius/j.scale),estimate:j.estimate,radius:j.radius,dark:dark,referenceContrast:referenceContrast,frame:j.frame,offset:j.offset,scale:j.scale)
  }
  /// Each worker writes only its own slots; concurrentPerform returns after every worker has finished.
  private final class Slots: @unchecked Sendable {
    let results: UnsafeMutableBufferPointer<Result<[Candidate],Error>?>
    init(_ count: Int) { results = .allocate(capacity:count);results.initialize(repeating:nil) }
    deinit { results.deinitialize();results.deallocate() }
  }
  /// signal + candidates for independent frames. Each job is a pure function of its own inputs, so parallel and serial
  /// give identical arrays (BS-C1); a job error is rethrown in job order, and a missing result is an error, never [].
  static func detect(_ jobs: [DetectJob],dark: Bool,referenceContrast: Double) throws -> [[Candidate]] {
    guard !serialDetection,jobs.count > 1 else { return try jobs.map { try detectOne($0,dark:dark,referenceContrast:referenceContrast) } }
    let slots=Slots(jobs.count),workers=min(jobs.count,detectWorkers)
    DispatchQueue.concurrentPerform(iterations:workers) { w in
      for k in stride(from:w,to:jobs.count,by:workers) { slots.results[k]=Result { try detectOne(jobs[k],dark:dark,referenceContrast:referenceContrast) } }
    }
    return try withExtendedLifetime(slots) {
      try slots.results.map { result in
        guard let result else { throw EditError.invalid("analysis_incomplete: blemish detection result missing") }
        return try result.get()
      }
    }
  }
}

public struct SpotMoment: Equatable, Sendable {
  public var range: Range<Time>
  public var reason: String
  public init(range: Range<Time>,reason: String) { self.range=range;self.reason=reason }
}
public struct SpotReport: Equatable, Sendable {
  public var tracked=0,predicted=0,held=0,forced=0,hidden=0,uncovered=0
  public var weak=[SpotMoment](),hiddenMoments=[SpotMoment]()
  public var count: Int { tracked+predicted+held+forced+hidden+uncovered }
  public init() {}
}
public enum BlemishReport {
  /// One sampler/merger for strip and command consumers. End-exclusive content time.
  public static func make(track: SpotTrack,range: Range<Time>,frameDuration: Time) -> SpotReport {
    var report=SpotReport()
    guard frameDuration > .zero,range.upperBound > range.lowerBound else { return report }
    let frames=track.frames.sorted {$0.time < $1.time},half=MotionTime.seconds(frameDuration)/2
    var cursor=0,samples=[(Time,Time,SpotTrackFrame?)](),t=range.lowerBound
    while t < range.upperBound,let next=try? t+frameDuration {
      while cursor+1 < frames.count && frames[cursor+1].time <= t { cursor+=1 }
      let options=[cursor,cursor+1].filter { frames.indices.contains($0) }
      let frame=options.map { frames[$0] }.min { abs(MotionTime.seconds($0.time)-MotionTime.seconds(t)) < abs(MotionTime.seconds($1.time)-MotionTime.seconds(t)) }
      let found=frame.flatMap { abs(MotionTime.seconds($0.time)-MotionTime.seconds(t)) <= half ? $0 : nil }
      samples.append((t,min(next,range.upperBound),found));t=next
    }
    func merge(_ result: inout [SpotMoment],_ start: Time,_ end: Time,_ reason: String) {
      if let last=result.last,last.range.upperBound == start,(last.reason == reason || BlemishTracker.fault("report-reason")) { result[result.count-1].range=last.range.lowerBound..<end }
      else { result.append(.init(range:start..<end,reason:reason)) }
    }
    var weakRuns=[(Int,SpotMoment)]()
    for (start,end,frame) in samples {
      guard let frame else { report.uncovered+=1;continue }
      switch frame.state { case .tracked:report.tracked+=1;case .predicted:report.predicted+=1;case .held:report.held+=1;case .forced:report.forced+=1;case .hidden:report.hidden+=1 }
      if frame.state == .held || frame.state == .predicted {
        let reason=frame.state.rawValue
        if let last=weakRuns.last,last.1.reason == reason,last.1.range.upperBound == start { weakRuns[weakRuns.count-1]=(last.0+1,.init(range:last.1.range.lowerBound..<end,reason:reason)) }
        else { weakRuns.append((1,.init(range:start..<end,reason:reason))) }
      }
      if frame.gate == 0,frame.state == .hidden { merge(&report.hiddenMoments,start,end,frame.hiddenReason?.rawValue ?? "missing") }
    }
    report.weak=weakRuns.filter { $0.1.reason == "held" && !BlemishTracker.fault("report-held") || $0.0 >= 5 }.map {$0.1}
    return report
  }
}

extension BlemishTracker {
  static func index(_ time: Time,times: [Time]) -> Int {
    var low=0,high=times.count
    while low < high { let middle=(low+high)/2;if times[middle] < time { low=middle+1 } else { high=middle } }
    return [low-1,low].filter { times.indices.contains($0) }.min { abs(MotionTime.seconds(times[$0])-MotionTime.seconds(time)) < abs(MotionTime.seconds(times[$1])-MotionTime.seconds(time)) } ?? 0
  }
  /// A frame belongs to every requested interval it overlaps, including an off-grid start.
  /// With no blemish segment, the same rule selects face-target input blocks.
  static func ownedFrames(segment: Segment?=nil,ranges: [FaceRange],times: [Time],duration: Time) -> [Int] {
    times.indices.filter { i in
      let end=i+1 < times.count ? times[i+1] : duration
      return (segment?.owns(i) ?? true) && ranges.contains { times[i] < $0.end && end > $0.start }
    }
  }
  public static func prerequisiteRanges(spot: HealSpot,ranges: [FaceRange],times: [Time],duration: Time) -> [FaceRange] {
    guard !times.isEmpty else { return [] }
    let segments=segments(spot:spot,count:times.count,index:{index($0,times:times)})
    var result=[FaceRange]()
    for segment in segments {
      let touched=ownedFrames(segment:segment,ranges:ranges,times:times,duration:duration)
      guard !touched.isEmpty else { continue }
      let maximum=touched.map { segment.chain($0) }.max()!,blockEnd=min(segment.ownedEnd,(maximum/300+1)*300)
      let support=support(segment:segment,frames:(maximum/300*300)..<blockEnd)
      let a=segment.frame(0),b=segment.frame(support.upperBound),lo=min(a,b),hi=max(a,b)
      result.append(.init(start:times[lo],end:hi+1 < times.count ? times[hi+1] : duration))
    }
    for a in [spot.reference]+spot.corrections {
      let i=index(a.time,times:times);result.append(.init(start:times[i],end:i+1 < times.count ? times[i+1] : duration))
    }
    return FacePrerequisites.merged(result)
  }
  /// Vision constellation76 ordinal order, reconstructed from its overlapping named
  /// regions. SOURCE P5-76points f819: every named point maps exactly to allPoints.
  /// Keeping slots (rather than concatenating/compacting regions) preserves correspondence
  /// and the lower-point-index tie rule when a region is absent.
  static func landmarks(_ f: FaceFrame) -> [Int:FacePoint] {
    let l=f.landmarks
    let groups: [([FacePoint],[Int])]=[
      (l.faceContour,Array(59...75)),(l.leftEye,[0,4,5,1,3,2]),(l.rightEye,[7,11,12,8,10,9]),
      (l.leftEyebrow,[19,18,17,16,15,14]),(l.rightEyebrow,[25,24,23,22,21,20]),
      (l.nose,[47,56,54,53,52,51,50,55]),(l.noseCrest,[46,47,48,49,58,57]),
      (l.medianLine,[46,47,48,49,52,30,40,41,37,67]),(l.outerLips,[27,28,29,30,31,32,33,34,35,36,37,38,39,26]),
      (l.innerLips,[42,40,43,45,41,44]),(l.leftPupil,[6]),(l.rightPupil,[13])]
    var result=[Int:FacePoint]()
    for (points,slots) in groups { for (p,i) in zip(points,slots) where result[i] == nil { result[i]=p } }
    return result
  }
  struct Motion {
    var anchor: SpotAnchor,reference: [Int:FacePoint],selected: [Int]=[]
    init(_ anchor: SpotAnchor,frame: FaceFrame) throws {
      self.anchor=anchor;reference=landmarks(frame)
      // Lean fix 11/29: a spot at eye level or above (forehead, around the eyes) follows only RIGID points (nose
      // bridge/crest and face outline). Its nearest points were the eyebrows and eyelids, which jump every time
      // Chris raises his brows or blinks. Lower-face spots keep the original nearest-10 rule.
      let eyes=(frame.landmarks.leftEye+frame.landmarks.rightEye).map(\.y),eyeLine=eyes.isEmpty ? -Double.infinity : eyes.reduce(0,+)/Double(eyes.count)
      let rigid=Set(46...75),pool=anchor.y <= eyeLine+0.25*FaceRegions.height(frame) ? reference.keys.filter { rigid.contains($0) } : Array(reference.keys)
      let keys=pool.count >= 6 ? pool : Array(reference.keys)
      selected=keys.sorted { a,b in let da=norm(point(reference[a]!)-point(anchor)),db=norm(point(reference[b]!)-point(anchor));return da == db ? a < b : da < db }.prefix(10).map {$0}
      guard selected.count >= 6 else { throw EditError.invalid("analysis_incomplete: forced point has fewer than six landmarks") }
    }
    func apply(_ f: FaceFrame) -> (SIMD2<Double>,Double)? {
      let to=landmarks(f),usable=selected.filter {to[$0] != nil};guard usable.count >= 6 else { return nil }
      let a=usable.map { point(reference[$0]!) },b=usable.map { point(to[$0]!) },ca=a.reduce(.zero,+)/Double(a.count),cb=b.reduce(.zero,+)/Double(b.count)
      var dot=0.0,cross=0.0,den=0.0
      for i in a.indices { let p=a[i]-ca,q=b[i]-cb;dot+=p.x*q.x+p.y*q.y;cross+=p.x*q.y-p.y*q.x;den+=p.x*p.x+p.y*p.y }
      guard den > 0 else { return nil }
      let u=dot/den,v=cross/den,p=point(anchor)-ca
      let similarity=SIMD2(cb.x+u*p.x-v*p.y,cb.y+v*p.x+u*p.y),rotation=atan2(v,u)
      // DIAG-L1B: similarity only. The order's affine gate (>= 8 of K within 0.5*H_f) is vacuous on
      // Vision's 76 points (all 10 nearest a chin spot lie within 0.17*H_f), and a least-squares affine
      // on deforming lip points threw e up to 170 px off on PACE (measured: diag-acc/exp1.py).
      return (similarity,rotation)
    }
  }
  public static func rectangle(estimate: SIMD2<Double>,radius: Double,reference: Bool=false,paddingScale: Double=1) -> CGRect {
    let padding=fault("short-padding") ? 0 : (4*0.75*radius).rounded()+4,half=ceil((reference ? 4.5 : 3)*radius+paddingScale*padding)
    return CGRect(x:estimate.x.rounded()-half,y:estimate.y.rounded()-half,width:2*half+1,height:2*half+1)
  }
  /// Shared exact disc validity for automatic patches and the owned real-footage fixtures.
  public static func sourceDiscFits(center: SIMD2<Double>,radius: Double,frame: FaceFrame) -> Bool {
    func distance(_ poly: [FacePoint]) -> Double {
      guard !poly.isEmpty else { return .infinity };var best=Double.infinity
      for i in poly.indices {
        let a=point(poly[i]),b=point(poly[(i+1)%poly.count]),v=b-a,den=v.x*v.x+v.y*v.y
        let t=den > 0 ? max(0,min(1,((center-a).x*v.x+(center-a).y*v.y)/den)) : 0
        best=min(best,norm(center-(a+t*v)))
      }
      return best
    }
    guard radius > 0 else { return false }
    let skin=FaceRegions.polygons(.skin,frame:frame),protected=protected(frame,growth:2)
    return skin.contains {contains(center,polygon:$0.outer) && distance($0.outer) >= radius && $0.holes.allSatisfy({!contains(center,polygon:$0) && distance($0) >= radius})} && protected.allSatisfy {!contains(center,polygon:$0) && distance($0) >= radius}
  }
  static func chooseReference(_ s: Signal,spot: HealSpot,frame: FaceFrame) throws -> FaceCacheStore.BlemishReference {
    let anchor=point(spot.reference),r=spot.radius,w=s.crop.width
    let disc=s.red.indices.filter { i in norm(SIMD2(Double(s.crop.x+i%w)+0.5,Double(s.crop.y+i/w)+0.5)-anchor) <= 0.5*r }
    let red=disc.map { s.red[$0] }.max() ?? 0,dark=disc.map { s.dark[$0] }.max() ?? 0,isDark=dark > red,contrast=max(red,dark)
    let chosen=isDark ? s.dark : s.red,top=disc.max { a,b in chosen[a] == chosen[b] ? (a/w,a%w) > (b/w,b%w) : chosen[a] < chosen[b] }
    guard contrast.isFinite,contrast > 0 else { throw EditError.invalid("analysis_incomplete: no reference blemish signal") }
    let angle=try referenceRotation(frame),height=FaceRegions.height(frame)
    guard height > 0 else { throw EditError.invalid("analysis_incomplete: reference face height is zero") }
    var header=SpotTrackHeader(referenceRotation:angle,referenceHf:height)
    // DIAG-L1B: click relative to the reference's own peak, face units (multiples of r, face frame, like header.offset).
    let click: SIMD2<Double>=top.map { i in let v=anchor-SIMD2(Double(s.crop.x+i%w)+0.5,Double(s.crop.y+i/w)+0.5);return SIMD2((cos(angle)*v.x+sin(angle)*v.y)/r,(-sin(angle)*v.x+cos(angle)*v.y)/r) } ?? .zero
    // The user sourceOffset is a render override; never persist it as the automatic header.
    let values=s.values(dark:isDark)
    func sample(_ center: SIMD2<Double>,inner: Double,outer: Double) -> (Double,Double)? {
      var count=0,sum=0.0,squares=0.0
      for i in values.indices { let p=SIMD2(Double(s.crop.x+i%w)+0.5,Double(s.crop.y+i/w)+0.5),d=norm(p-center)
        if d >= inner && d <= outer { count+=1;sum+=values[i];squares+=values[i]*values[i] }
      }
      guard count > 0 else { return nil };let mean=sum/Double(count)
      return (mean,sqrt(max(0,squares/Double(count)-mean*mean)))
    }
    guard let ring=sample(anchor,inner:r,outer:1.5*r) else { return .init(header:header,dark:isDark,contrast:contrast,click:click) }
    var best=Double.infinity
    for d in [2.0,2.75,3.5] { for direction in 0..<16 {
      let theta=angle-Double(direction)*2*Double.pi/16,offset=SIMD2(cos(theta),sin(theta))*d*r,center=anchor+offset
      guard sourceDiscFits(center:center,radius:r,frame:frame),let patch=sample(center,inner:0,outer:r) else { continue }
      let cost=abs(patch.0-ring.0)+abs(patch.1-ring.1)
      if cost < best { best=cost;header.offset=SIMD2((cos(angle)*offset.x+sin(angle)*offset.y)/r,(-sin(angle)*offset.x+cos(angle)*offset.y)/r) }
    } }
    return .init(header:header,dark:isDark,contrast:contrast,click:click)
  }
  /// Exact ellipse/convex-hull intersection, including crossing edges and containment.
  public static func handIntersects(_ row: SpotTrackFrame,hulls: [[FacePoint]]) -> Bool {
    let speed=hypot(row.velocityX,row.velocityY),angle=speed > 0 ? atan2(row.velocityY,row.velocityX) : 0,a=row.radius+0.55*speed,b=row.radius
    guard a > 0,b > 0 else { return false }
    func local(_ p: SIMD2<Double>) -> SIMD2<Double> { let v=p-SIMD2(row.x,row.y);return SIMD2((cos(angle)*v.x+sin(angle)*v.y)/a,(-sin(angle)*v.x+cos(angle)*v.y)/b) }
    for hull in hulls where !hull.isEmpty {
      let center=hull.map(point).reduce(.zero,+)/Double(hull.count),grown=hull.map { center+1.1*(point($0)-center) }
      let p=grown.map(local)
      if contains(.zero,polygon:p.map { FacePoint(x:$0.x,y:$0.y) }) || p.contains(where:{norm($0) <= 1}) { return true }
      for i in p.indices { let v=p[(i+1)%p.count]-p[i],den=v.x*v.x+v.y*v.y,t=den > 0 ? max(0,min(1,-(p[i].x*v.x+p[i].y*v.y)/den)) : 0;if norm(p[i]+t*v) <= 1 { return true } }
    }
    return false
  }
  public static func hiddenReason(_ row: SpotTrackFrame,face: FaceFrame?,hands: [HandFrame]) -> SpotHiddenReason? {
    guard let face else { return .missing }
    if abs(face.yaw) > 40 { return .yaw }
    // Lean fix 11/29: a spot near the outline (upper forehead, temple) stays on; only one well off the face hides.
    let margin=0.2*FaceRegions.height(face)
    if !FaceRegions.polygons(.face,frame:face).contains(where:{ contains(SIMD2(row.x,row.y),polygon:FaceRegions.offset($0.outer,by:margin)) }) { return .outsideFace }
    if !fault("ignore-hulls") && handIntersects(row,hulls:hands.flatMap(\.hulls)) { return .hand }
    let speed=hypot(row.velocityX,row.velocityY),theta=speed > 0 ? atan2(row.velocityY,row.velocityX) : 0,a=row.radius+0.55*speed,b=row.radius
    let hx=sqrt(pow(a*cos(theta),2)+pow(b*sin(theta),2)),hy=sqrt(pow(a*sin(theta),2)+pow(b*cos(theta),2)),protected=protected(face,growth:0)
    var count=0,covered=0
    for y in 0..<32 { for x in 0..<32 {
      let dx=(Double(x)+0.5)/32*2*hx-hx,dy=(Double(y)+0.5)/32*2*hy-hy,u=cos(theta)*dx+sin(theta)*dy,v = -sin(theta)*dx+cos(theta)*dy
      if u*u/(a*a)+v*v/(b*b) <= 1 { count+=1;if protected.contains(where:{contains(SIMD2(row.x+dx,row.y+dy),polygon:$0)}) { covered+=1 } }
    } }
    // Lean fix 11/29: was > 30% of the motion-stretched ellipse, which switched off spots beside the eye whenever the
    // head moved. Now: the spot's centre is on the eye/lips, or over half of it covers them.
    if protected.contains(where:{contains(SIMD2(row.x,row.y),polygon:$0)}) { return .lipsEyes }
    return count > 0 && Double(covered)/Double(count) > 0.5 ? .lipsEyes : nil
  }
}

extension BlemishTracker {
  public static func interpolated(_ row: Raw,raw: [Int:Raw],segment: Segment) -> (SIMD2<Double>,SpotState) {
    var position=row.position,state=row.state
    if state == .predicted && !row.missing {
      let limit=min(segment.last,row.runStart+900)
      let endpoint=(row.chain...max(row.chain,limit)).compactMap { raw[$0] }.first { !$0.missing && $0.state != .predicted }
      if let endpoint,endpoint.chain-row.runStart <= 900 {
        let w=Double(row.chain-(row.runStart-1))/Double(endpoint.chain-(row.runStart-1))
        position=row.estimate+(1-w)*row.heldOffset+w*(endpoint.position-endpoint.estimate)
      } else { state = .held;position=row.estimate+row.heldOffset
        if fault("held-trend") { position.x+=0.01*Double(row.chain-row.runStart+1) }
        if fault("head-far") && segment.backward { position.x = .nan } }
    }
    return (position,state)
  }
  /// Pure FINAL derivation; candidate availability is checked here as well as by the queue.
  /// A nil result is pending work, never a successful empty track.
  public static func finalized(raw: [Int:Raw],segment: Segment,frames: Range<Int>,present: Set<Int>,face: (Int) -> FaceFrame?,hands: (Time) -> [HandFrame]) throws -> [SpotTrackFrame]? {
    let lo=frames.lowerBound,hi=frames.upperBound,required=support(segment:segment,frames:frames)
    guard fault("final-early") || present.isSuperset(of:Set(required)) else { return nil }
    let own=frames.filter { segment.owns(segment.frame($0)) }
    let near=max(0,lo-5),end=min(fault("sg-cross") ? raw.keys.max() ?? segment.last : segment.last,hi-1+5)
    var qRows=[Raw](),qPositions=[SIMD2<Double>](),states=[SpotState]()
    for q in near...end {
      guard let row=raw[q] else { throw EditError.invalid("analysis_incomplete: finalisation has a RAW hole") }
      let (position,state)=interpolated(row,raw:raw,segment:segment)
      qRows.append(row);qPositions.append(position);states.append(state)
    }
    let valid=qRows.indices.filter {!qRows[$0].missing}
    let filtered=smooth(valid.map {qPositions[$0]},forced:Set(valid.indices.filter {qRows[valid[$0]].state == .forced}),indices:valid.map {qRows[$0].chain})
    var positions=qPositions
    for i in valid.indices { positions[valid[i]]=filtered[i] }
    var expanded=[Int:SpotTrackFrame](),hidden=[Int:SpotHiddenReason]()
    for k in qRows.indices {
      let row=qRows[k],q=row.chain
      guard q >= max(0,lo-2),q <= min(segment.last,hi-1+2) else { continue }
      let before=valid.last(where:{$0 < k}) ?? k,after=valid.first(where:{$0 > k}) ?? k
      let den=Double(max(1,qRows[after].chain-qRows[before].chain))
      let velocity=row.missing ? SIMD2<Double>.zero : (positions[after]-positions[before])/den*(segment.backward ? -1.0 : 1.0)
      var result=SpotTrackFrame(time:row.time,x:positions[k].x,y:positions[k].y,radius:row.radius,angle:row.angle,velocityX:velocity.x,velocityY:velocity.y,state:states[k])
      if (segment.owns(row.index) || fault("gate-cross")),let reason=hiddenReason(result,face:face(row.index),hands:hands(row.time)) { hidden[q]=reason;result.state = .hidden;result.hiddenReason=reason;result.gate=0 }
      expanded[q]=result
    }
    var final=[SpotTrackFrame]()
    for q in own {
      guard var row=expanded[q] else { throw EditError.invalid("analysis_incomplete: final position missing") }
      let distance=hidden.keys.map {abs(q-$0)}.min() ?? 3
      row.gate=min(1,Double(distance)/3)
      if fault("pace-shift") { row.x+=10 }
      final.append(row)
    }
    return final
  }
  static func run(key: FaceSpotKey,spot: HealSpot,ranges: [FaceRange]) async throws -> SpotTrack {
    // SELFTEST HOOK: WO09L1B. Known-bad silent empty success without dependencies.
    if fault("accept-unscoped"),case nil=scope {return .init(frames:[])}
    guard let (demand,store)=scope,case .spot(let scopedKey)=demand.key,scopedKey == key,demand.spot == spot,let asset=demand.asset,FaceMediaKey.of(asset) == key.media,spot.radius.isFinite,spot.radius > 0 else { throw ColorCommandError("analysis_incomplete","Blemish tracking requires its scoped demand and cache") }
    let analyzer=try await FaceAnalyzer(asset:asset,key:key.target.frames)
    defer { analyzer.cancel() }
    let times=try analyzer.frameTimes()
    guard !times.isEmpty else { throw EditError.invalid("analysis_incomplete: no source frames") }
    let rows=store.targetBlocks(key.target).flatMap(\.records),target=Dictionary(rows.map {($0.index,$0)},uniquingKeysWith:{a,_ in a})
    func face(_ i: Int) -> FaceFrame? { if case .found(let f)?=target[i]?.lookup { return f };return nil }
    let referenceIndex=index(spot.reference.time,times:times)
    guard let referenceFace=face(referenceIndex) else { throw EditError.invalid("analysis_incomplete: blemish reference face is missing") }
    let referenceMotion=try Motion(spot.reference,frame:referenceFace),referenceHeight=FaceRegions.height(referenceFace)
    guard referenceHeight > 0 else { throw EditError.invalid("analysis_incomplete: zero reference face height") }
    // Color fix (Chris 11/30): brow-to-chin shrinks when he tips his head down while the forehead grows on screen, so the
    // zone also follows the eye-to-eye distance and takes whichever is larger.
    func eyeGap(_ f: FaceFrame) -> Double? {
      guard let a=mean(f.landmarks.leftEye),let b=mean(f.landmarks.rightEye) else { return nil };return norm(a-b)
    }
    let referenceGap=eyeGap(referenceFace)
    func zoneRadius(_ f: FaceFrame) -> Double {
      var scale=FaceRegions.height(f)/referenceHeight
      if spot.isColorFix,let g0=referenceGap,g0 > 0,let g=eyeGap(f) { scale=max(scale,g/g0) }
      return spot.radius*scale
    }
    var segments=segments(spot:spot,count:times.count,index:{index($0,times:times)})
    // SELFTEST HOOK: WO09L1B. The frozen cold-trim mutant incorrectly treats
    // the used start as a new forced anchor, dropping continuity from the real reference.
    var trimAnchor: SpotAnchor?
    if fault("trim-origin"),let start=ranges.map(\.start).min(),start > .zero {
      let first=index(start,times:times)
      guard let f=face(first),let estimate=referenceMotion.apply(f)?.0 else { throw EditError.invalid("trim mutant fixture has no face at its used start") }
      let anchor=SpotAnchor(time:times[first],x:estimate.x,y:estimate.y);trimAnchor=anchor
      segments=segments.compactMap { original in
        guard original.end > first else { return nil };var segment=original
        if segment.start < first { segment.start=first;segment.origin=first;segment.previous=anchor }
        return segment
      }
    }
    func subkey(_ segment: Segment) -> FaceSpotKey { var result=key;result.recipeDigest="segment-"+segmentKey(segment,key:key,spot:spot);return result }
    let referenceKey=Self.referenceKey(key:key,spot:spot)
    // A single fixed crop allocation covers this recipe's largest face scale and its reference.
    let largestRadius=max(spot.radius,rows.compactMap { row -> Double? in if case .found(let f)=row.lookup { return zoneRadius(f) };return nil }.max() ?? spot.radius)
    let largestRect=rectangle(estimate:.zero,radius:largestRadius,reference:true)
    let maximumSize=largestRect.size
    func crop(range: FaceRange,rectangle rect: (Int,Time) throws -> CGRect?,consume: (Int,Time,FaceAnalyzer.Crop) throws -> Void) throws {
      if let source=frameSourceForChecks {
        for i in times.indices where range.contains(times[i]) { try Task.checkCancellation();if let r=try rect(i,times[i]) { try consume(i,times[i],source(i,r)) } }
      } else { try analyzer.readCrops(range:range,maximumSize:maximumSize,rectangle:rect,consume:consume) }
    }
    let reference: FaceCacheStore.BlemishReference
    if let cached=store.blemishReference(referenceKey) { reference=cached }
    else {
      var result: FaceCacheStore.BlemishReference?
      let end=referenceIndex+1 < times.count ? times[referenceIndex+1] : asset.duration
      try crop(range:.init(start:times[referenceIndex],end:end),rectangle:{ i,_ in i == referenceIndex ? rectangle(estimate:point(spot.reference),radius:spot.radius,reference:true) : nil }) { _,_,image in
        result=try chooseReference(signal(image,radius:spot.radius),spot:spot,frame:referenceFace)
      }
      guard let result else { throw EditError.invalid("analysis_incomplete: reference crop was not rendered") }
      try store.writeBlemishReference(result,key:referenceKey);reference=result
    }
    if let replay=try store.bindSpot(key,segments:segments.map(subkey)) { landingForQueue?(replay) }
    let l1=store.rawFrames(key.target.frames),l1Indices=Set(l1.map(\.index)),handKey=FaceAnalysisKey.hands(.init(frames:key.target.frames))
    let handSnapshot=store.snapshot(keys:[handKey]),hands=handSnapshot.hands[handKey] ?? [:]
    let serial=serialDetection,scale=detectScale(spotRadius:spot.radius)
    var motions=[Time:Motion]()
    for a in [spot.reference]+spot.corrections { if let f=face(index(a.time,times:times)) { motions[a.time]=try Motion(a,frame:f) } }
    if let anchor=trimAnchor,let f=face(index(anchor.time,times:times)) { motions[anchor.time]=try Motion(anchor,frame:f) }
    for segment in segments {
      try Task.checkCancellation()
      let owned=ownedFrames(segment:segment,ranges:ranges,times:times,duration:asset.duration).filter { i in
        // SELFTEST HOOK: WO09L1B. Restore start-only output ownership for the old export faults.
        !(fault("spot-start-only") || fault("spot-no-progress-loop")) || ranges.contains {$0.contains(times[i])}
      }
      guard let far=owned.map({segment.chain($0)}).max() else { continue }
      let finalOrdinals=Set(owned.map {segment.chain($0)/300}).sorted(),segmentKey=subkey(segment)
      guard let originAnchor=segment.backward ? segment.next : segment.previous,let originMotion=motions[originAnchor.time] else { throw EditError.invalid("analysis_incomplete: forced point face is missing") }
      if let next=segment.previous == nil ? nil : segment.next,motions[next.time] == nil { throw EditError.invalid("analysis_incomplete: correction face is missing") }
      let finalEnd=min(segment.ownedEnd,(far/300+1)*300),needed=support(segment:segment,frames:(far/300*300)..<finalEnd)
      let present=Set((0...needed.upperBound).filter { q in let i=segment.frame(q);return l1Indices.contains(i) && target[i] != nil && (!handCheck || fault("ignore-hand-support") || hands[times[i]] != nil) })
      guard present.count == needed.upperBound+1 else { throw EditError.invalid("analysis_incomplete: blemish support lacks L1, L2 or hands") }
      func expected(_ i: Int,_ f: FaceFrame) -> (SIMD2<Double>,Double)? {
        guard let fromReference=referenceMotion.apply(f) else { return nil }
        if let a=segment.previous,let b=segment.next,let ma=motions[a.time]?.apply(f),let mb=motions[b.time]?.apply(f) {
          let ia=index(a.time,times:times),ib=index(b.time,times:times),w=Double(i-ia)/Double(ib-ia)
          return ((1-w)*ma.0+w*mb.0,reference.header.referenceRotation+fromReference.1)
        }
        guard let estimate=originMotion.apply(f) else { return nil }
        return (estimate.0,reference.header.referenceRotation+fromReference.1)
      }
      func forcedSupport(_ q: Int,_ anchor: SpotAnchor) throws -> Raw {
        let i=segment.frame(q)
        guard let f=face(i),let prediction=expected(i,f),let row=target[i] else { throw EditError.invalid("analysis_incomplete: forced support face is missing") }
        let position=point(anchor)
        return .init(index:i,chain:q,time:times[i],duration:row.duration,estimate:prediction.0,position:position,radius:zoneRadius(f),angle:prediction.1,state:.forced,missing:false,heldOffset:position-prediction.0,runStart:q+1)
      }
      // RAW blocks never consult FINAL. Each block sees 30 look-ahead candidates and
      // inherits the preceding RAW endpoint, including its held-offset checkpoint.
      var carry=[Int:[Candidate]]()
      for ordinal in 0...(min(segment.last,finalEnd-1+905)/300) {
        if store.blemishRaw(segmentKey,ordinal:ordinal) != nil { continue }
        let lo=ordinal*300,hi=min(segment.last+1,lo+300),readEnd=min(segment.last+1,hi+30)
        var previous: Raw?
        if ordinal > 0 {
          for block in stride(from:ordinal-1,through:0,by:-1) {
            guard let rows=store.blemishRaw(segmentKey,ordinal:block) else { throw EditError.invalid("analysis_incomplete: RAW chain predecessor missing") }
            if let row=rows.last(where:{!$0.missing}) { previous=row;break }
          }
        }
        if ordinal > 0 && previous == nil { previous=try forcedSupport(0,originAnchor) }
        var estimates=[Int:(SIMD2<Double>,Double,Double)](),candidates=carry.filter { $0.key >= lo && $0.key < readEnd }
        func forced(_ q: Int) -> Bool { q == 0 || q == segment.last && segment.next != nil && !segment.backward }
        for q in lo..<readEnd {
          let i=segment.frame(q)
          if let f=face(i),let prediction=expected(i,f) {
            let e=candidatesForChecks?(i).0 ?? prediction.0
            estimates[q]=(e,prediction.1,zoneRadius(f))
          }
        }
        for q in lo..<readEnd where forced(q) { candidates[q]=[];readLogForChecks?(segment.frame(q)) }
        // Color fix (Chris 11/30): no candidate search, so every frame is the face-point prediction (scales and turns with him).
        if spot.isColorFix { for q in lo..<readEnd where candidates[q] == nil { candidates[q]=[] } }
        let a=segment.frame(lo),b=segment.frame(readEnd-1),sourceLo=min(a,b),sourceHi=max(a,b)
        let readRange=FaceRange(start:times[sourceLo],end:sourceHi+1 < times.count ? times[sourceHi+1] : asset.duration)
        if let injected=candidatesForChecks {
          for q in lo..<readEnd { let i=segment.frame(q);if estimates[q] != nil && candidates[q] == nil { candidates[q]=injected(i).1;framesTrackedForChecks?(i);retainPerFrameForChecks?(i) };readLogForChecks?(i) }
        } else if estimates.keys.contains(where:{candidates[$0] == nil}) {
          // BLEMISH-SPEED: frames inside a read block are independent, so crops (owned copies, never pool buffers)
          // are detected in bounded batches; results land by chain index in read order.
          var batch=[(q:Int,i:Int,job:DetectJob)]()
          func flush() throws {
            guard !batch.isEmpty else { return }
            try Task.checkCancellation()
            batchBytesForChecks?(batch.reduce(0) { $0+$1.job.image.rgb.count*MemoryLayout<Double>.stride })
            let found=try detect(batch.map(\.job),dark:reference.dark,referenceContrast:reference.contrast)
            // SELFTEST HOOK: BLEMISH-SPEED. Known-bad: one batch's results written to the wrong chain index.
            let shift=fault("batch-misindex") && batch.count > 1 ? 1 : 0
            for (k,item) in batch.enumerated() {
              candidates[item.q]=found[(k+shift)%batch.count];candidateLogForChecks?(item.i,found[(k+shift)%batch.count])
              framesTrackedForChecks?(item.i);readLogForChecks?(item.i);retainPerFrameForChecks?(item.i)
            }
            batch.removeAll(keepingCapacity:true)
          }
          try crop(range:readRange,rectangle:{ i,_ in let q=segment.chain(i);guard q >= lo,q < readEnd,candidates[q] == nil,let p=estimates[q] else { return nil };return rectangle(estimate:p.0,radius:p.2) }) { i,_,image in
            let q=segment.chain(i);guard let prediction=estimates[q],let f=face(i) else { throw EditError.invalid("analysis_incomplete: crop has no face") }
            let c=reference.click,t=prediction.1,offset=SIMD2(cos(t)*c.x-sin(t)*c.y,sin(t)*c.x+cos(t)*c.y)*prediction.2
            batch.append((q,i,DetectJob(image:image,estimate:prediction.0,radius:prediction.2,frame:f,offset:offset,scale:scale)))
            if batch.count >= (serial ? 1 : detectBatch) { try flush() }
          }
          try flush()
        }
        let valid=(lo..<readEnd).filter { estimates[$0] != nil }
        guard valid.allSatisfy({candidates[$0] != nil}) else { throw EditError.invalid("analysis_incomplete: candidate crop was not rendered") }
        let inputs=(lo..<readEnd).map { q -> Raw in
          let i=segment.frame(q),prediction=estimates[q],anchor=q == 0 ? point(originAnchor) : segment.next.map(point)
          let position=forced(q) ? anchor! : prediction?.0 ?? .zero
          return .init(index:i,chain:q,time:times[i],duration:target[i]!.duration,estimate:prediction?.0 ?? .zero,position:position,radius:prediction?.2 ?? spot.radius,angle:prediction?.1 ?? 0,state:prediction == nil ? .hidden : forced(q) ? .forced : .predicted,missing:prediction == nil,heldOffset:.zero,runStart:q)
        }
        let processed=try rawBlock(inputs:inputs,states:inputs.map {candidates[$0.chain] ?? []},params:.init(radius:spot.radius,referenceContrast:reference.contrast),previous:previous)
        let block=processed.filter {$0.chain < hi}
        // Bounding forced points are read-only support for this segment. Persist them
        // only in their owning segment, rather than copying them into HEAD/INNER RAW.
        let ownedRows=block.filter {segment.owns($0.index)}
        if !ownedRows.isEmpty { try store.writeBlemishRaw(ownedRows,key:segmentKey,ordinal:ordinal,reference:reference,parameters:.init(radius:spot.radius,referenceContrast:reference.contrast)) }
        carry=candidates.filter { $0.key >= hi }
      }
      for ordinal in finalOrdinals {
        let lo=ordinal*300,hi=min(segment.ownedEnd,lo+300),support=support(segment:segment,frames:lo..<hi)
        let own=(lo..<hi).filter { segment.owns(segment.frame($0)) }
        let cached=store.snapshot(keys:[.spot(segmentKey)]).spots[.spot(segmentKey)] ?? [:]
        if own.allSatisfy({cached[times[segment.frame($0)]] != nil}) { continue }
        var raw=[Int:Raw]()
        for block in (max(0,lo-5)/300)...(min(segment.last,hi-1+905)/300) {
          if let records=store.blemishRaw(segmentKey,ordinal:block) { for row in records { raw[row.chain]=row } }
          else if block*300 != segment.last || segment.next == nil || segment.backward { throw EditError.invalid("analysis_incomplete: finalisation lacks RAW support") }
        }
        if raw[0] == nil { raw[0]=try forcedSupport(0,originAnchor) }
        if !segment.backward,let next=segment.next,raw[segment.last] == nil { raw[segment.last]=try forcedSupport(segment.last,next) }
        guard let final=try finalized(raw:raw,segment:segment,frames:lo..<hi,present:present,face:face,hands:{ hands[$0].map {[$0]} ?? [] }) else { throw EditError.invalid("analysis_incomplete: finalisation inputs are pending") }
        // SELFTEST HOOK: WO09L1B. The known-bad per-frame largest-person rebind
        // writes a visible centre from that person's box under the persisted target key.
        var storedFinal=final
        if fault("largest-target") {
          let byIndex=Dictionary(l1.map {($0.index,$0)},uniquingKeysWith:{a,_ in a})
          for j in storedFinal.indices {
            let i=index(storedFinal[j].time,times:times)
            if let detections=byIndex[i]?.faces,detections.count > 1,let face=detections.max(by:{$0.frame.box[2]*$0.frame.box[3] < $1.frame.box[2]*$1.frame.box[3]})?.frame,face.box.count == 4 {
              storedFinal[j].x=face.box[0]+face.box[2]/2;storedFinal[j].y=face.box[1]+face.box[3]/2;storedFinal[j].gate=1;storedFinal[j].state = .tracked
            }
          }
        }
        writeLogForChecks?(segmentKey.recipeDigest,lo..<hi,support,present)
        if let change=try store.writeSpot(storedFinal,header:reference.header,key:key,segment:segmentKey,ordinal:ordinal,frameDuration:target[segment.frame(own[0])]!.duration,durations:Dictionary(uniqueKeysWithValues:own.map { let row=target[segment.frame($0)]!;return (row.time,row.duration) }),reference:reference,parameters:.init(radius:spot.radius,referenceContrast:reference.contrast)) { landingForQueue?(change) }
      }
    }
    let snapshot=store.snapshot(keys:[.spot(key)]),records=snapshot.spots[.spot(key)] ?? [:]
    let result=records.values.compactMap { lookup -> SpotTrackFrame? in if case .found(let frame,_)=lookup,ranges.contains(where:{$0.contains(frame.time)}) { return frame };return nil }.sorted {$0.time < $1.time}
    return .init(frames:result,header:reference.header)
  }
}
