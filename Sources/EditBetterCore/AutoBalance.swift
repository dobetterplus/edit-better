import Foundation

public struct AutoBalanceOutcome: Sendable {
  public var operation: EditOperation
  public var message: String?
  public init(operation: EditOperation,message: String?=nil) { self.operation=operation;self.message=message }
}
public enum AutoBalance {
  // SELFTEST HOOK: WO09L3; scoped by each caller and nil in production.
  @_spi(Checks) @MainActor public static var passObserverForChecks: ((Int,[Double],[Double],[Bool]) -> Void)?
  @_spi(Checks) @concurrent public static func inspect(project:Project,itemID:UUID,at:Time,wholeClip:Bool,includeCandidates:Bool=false) async throws -> [String:[Double]] {
    let item=try ColorMeasure.item(itemID,project),content=at
    try ColorMeasure.validateContentTime(at,item:item)
    let times=try BalanceMeasure.times(item:item,project:project,at:content,wholeClip:wholeClip)
    let (_,rows)=try await BalanceMeasure.prepare(project:project,item:item,times:times)
    let m=try BalanceMeasure.aggregate(rows)
    var result=["times":times.map { MotionTime.seconds($0) },"band_count":m.bands.map(\.count),"candidates":m.bands.map(\.candidates),"band_share":m.bands.map(\.share),"coverage":m.bands.map(\.coverage),"mean":m.bands.flatMap { [$0.mean.x,$0.mean.y] },"cast":m.bands.flatMap { [$0.cast.x,$0.cast.y] },"levels":[m.levels.black,m.levels.high,m.levels.p999,m.levels.areaShare,m.levels.areaMedian]]
    if includeCandidates,let first=rows.first {
      let frame=try ColorMeasure.item(itemID,project),plane=KeyerEdits.plane(item:frame,project:project),width=Int(plane.width),n=width*Int(plane.height)
      for band in 0..<2 {
        let every=max(1,Int(ceil(first.bands[band].candidates/2000))),bits=first.masks[band]
        var points=[Double](),seen=0
        for i in 0..<n where bits[i] { if seen%every == 0 { points += [Double(i%width),Double(i/width)] };seen+=1 }
        result[band == 0 ? "shadow_points" : "highlight_points"]=points
      }
    }
    return result
  }
  public static func plan(items: Set<UUID>,project: Project,at: Time,wholeClip: Bool) async throws -> AutoBalanceOutcome {
    try await planned(items:items,project:project,at:at,wholeClip:wholeClip)
  }
  @concurrent private static func planned(items: Set<UUID>,project: Project,at: Time,wholeClip: Bool) async throws -> AutoBalanceOutcome {
    guard items.count == 1,let id=items.first else { throw ColorCommandError("bad_path","Balance measures one clip at a time") }
    let item=try ColorMeasure.item(id,project),time=at
    try ColorMeasure.validateContentTime(at,item:item)
    let times=try BalanceMeasure.times(item:item,project:project,at:time,wholeClip:wholeClip)
    let (frames,initial)=try await BalanceMeasure.prepare(project:project,item:item,times:times)
    let base=try BalanceMeasure.aggregate(initial),n=Double(frames[0].width*frames[0].height)
    for band in base.bands where band.share >= 0.10 && hypot(band.mean.x,band.mean.y) > 0.05 && band.coverage < 0.05 {
      _=band
      throw ColorCommandError("left_alone","Strong color left alone: looks intentional. Use Color Wheels if it isn't.")
    }
    let corrected=base.bands.map { $0.candidates >= 200 && $0.candidates >= 0.005*$0.count }
    let large=base.levels.areaShare >= 0.05
    func satisfied(_ pop: BalanceMeasure.Population) -> Bool {
      let lev=pop.levels
      let high=large ? lev.high <= 0.90 && lev.areaMedian <= 0.90 : abs(lev.high-0.90) <= 0.01
      return lev.black >= 0 && lev.black <= 0.02 && high && (0..<2).allSatisfy { !corrected[$0] || hypot(pop.bands[$0].cast.x,pop.bands[$0].cast.y) <= 0.005 }
    }
    if satisfied(base) { throw ColorCommandError("already_balanced","Already balanced: nothing to change.") }
    // Black is always solved: an in-range black can drift out while the other axes move, and then no pass could ever stop.
    var active=[0]
    if corrected[0] { active += [1,2] }
    if !(large ? base.levels.high <= 0.90 && base.levels.areaMedian <= 0.90 : abs(base.levels.high-0.90) <= 0.01) { active.append(3) }
    if corrected[1] { active += [4,5] }
    let representatives=try zip(frames,initial).map { try BalanceMeasure.representatives($0.0,population:$0.1) }
    func residual(_ pop: BalanceMeasure.Population) -> [Double] {
      [pop.levels.black-0.01,pop.bands[0].cast.x,pop.bands[0].cast.y,
       (large ? max(pop.levels.high,pop.levels.areaMedian) : pop.levels.high)-(large ? 0.895 : 0.90),pop.bands[1].cast.x,pop.bands[1].cast.y]
    }
    func model(_ x: [Double]) throws -> [Double] {
      var rows=[BalanceMeasure.Population]()
      for (frame,reps) in zip(frames,representatives) {
        var effects=ColorDomains.expanded(item.effects,looks:project.looks);effects.insert(Effect(name:"Balance",payload:.colorWheels(BalanceMeasure.wheels(x))),at:0)
        let boundary=ColorDomains.boundary(effects,profile:frame.input.profile,looks:[])
        // B3: the shared face/spatial rule is called, never copied. The model
        // alone bypasses non-evaluable entries; measured pictures include them.
        let spatial=Set(effects.filter { e in
          e.enabled && ((e.masks?.masks.contains(where: { $0.enabled }) ?? false) || ["keyer","matte","core_image"].contains(e.payload.kind))
        }.map(\.id))
        let bypass=ColorPipeline.samplingBypass(effects,boundary:boundary).union(spatial)
        rows.append(try BalanceMeasure.model(reps,frame:frame,effects:effects,bypass:bypass))
      }
      return residual(try BalanceMeasure.aggregate(rows))
    }
    var x=[Double](repeating:0,count:6),current=base,best=x,bestScore=Double.infinity,converged=false
    for pass in 1...3 {
      try Task.checkCancellation()
      let r=residual(current)
      var jacobian=[[Double]](repeating:[Double](repeating:0,count:active.count),count:active.count)
      for (col,axis) in active.enumerated() {
        var plus=x,minus=x;plus[axis]+=0.002;minus[axis]-=0.002
        let a=try model(plus),b=try model(minus)
        for (row,target) in active.enumerated() { jacobian[row][col]=(a[target]-b[target])/0.004 }
      }
      let raw=BalanceMeasure.leastSquares(jacobian,active.map { -r[$0] })
      var step=[Double](repeating:0,count:6)
      for (i,axis) in active.enumerated() { step[axis]=raw[i] }
      var hits=[Bool]()
      for band in 0..<2 {
        let i=band*3,cap=2*hypot(current.bands[band].cast.x,current.bands[band].cast.y)+0.01
        let length=hypot(step[i+1],step[i+2]);hits.append(abs(step[i]) > 0.10 || length > cap)
        step[i]=min(0.10,max(-0.10,step[i]))
        if length > cap { step[i+1]*=cap/length;step[i+2]*=cap/length }
      }
      x=zip(x,step).map(+)
      var effects=ColorDomains.expanded(item.effects,looks:project.looks);effects.insert(Effect(name:"Balance",payload:.colorWheels(BalanceMeasure.wheels(x))),at:0)
      current=try BalanceMeasure.aggregate(zip(frames,initial).map { try BalanceMeasure.measure($0.0,effects:effects,frozen:$0.1) })
      let after=residual(current),score=sqrt(active.reduce(0) { $0+after[$1]*after[$1] })
      print("Balance pass=\(pass) pixels=\(Int(n)) times=\(times) residual=\(after) step=\(step) capHits=\(hits)")
      let measuredStep=step,measuredCaps=hits
      await MainActor.run { passObserverForChecks?(pass,after,measuredStep,measuredCaps) }
      if score < bestScore { best=x;bestScore=score }
      if satisfied(current) { best=x;bestScore=score;converged=true;break }
    }
    var notes=[String]()
    for band in 0..<2 where !corrected[band] { notes.append("Not enough grey in the \(band == 0 ? "shadows" : "highlights") to judge; left alone.") }
    if !converged { notes.append("close: residual \(bestScore)") }
    var name="Balance",suffix=2
    while item.effects.contains(where: { $0.name == name }) { name="Balance \(suffix)";suffix+=1 }
    let effect=Effect(name:name,payload:.colorWheels(BalanceMeasure.wheels(best)))
    try effect.validate()
    return .init(operation:.named("Balance",.addEffect([id],effect,at:.top)),message:notes.isEmpty ? nil : notes.joined(separator:" "))
  }
}

internal enum BalanceMeasure {
  typealias RGB=ColorMath.RGB
  struct Bits {
    var words:[UInt64]
    init(_ n: Int) { words=Array(repeating:0,count:(n+63)/64) }
    subscript(_ i:Int) -> Bool {
      get { words[i/64] & (UInt64(1)<<UInt64(i%64)) != 0 }
      set { if newValue { words[i/64] |= UInt64(1)<<UInt64(i%64) } else { words[i/64] &= ~(UInt64(1)<<UInt64(i%64)) } }
    }
  }
  /// Exact linear order statistics: histogram locates ranks, only requested
  /// buckets are collected. Equal values are counted instead of duplicated.
  struct Quantiles {
    var counts=[Int](repeating:0,count:4096),n=0,selected=Set<Int>(),values=[Int:[Double:Int]]()
    static func bin(_ v:Double) -> Int { Int(min(4095,max(0,floor((v+1)*512)))) }
    mutating func add(_ v:Double) { counts[Self.bin(v)]+=1;n+=1 }
    func bucket(_ rank:Int) -> Int {
      var total=0
      for (i,c) in counts.enumerated() { total+=c;if total > rank { return i } };return 4095
    }
    mutating func prepare(_ qs:[Double]) {
      guard n > 0 else { return }
      for q in qs { let rank=Double(n-1)*q;selected.insert(bucket(Int(floor(rank))));selected.insert(bucket(Int(ceil(rank)))) }
    }
    mutating func collect(_ v:Double) { let b=Self.bin(v);if selected.contains(b) { values[b,default:[:]][v,default:0]+=1 } }
    func at(_ q:Double) throws -> Double {
      guard n > 0 else { throw ColorCommandError("out_of_bounds","There are no pixels to measure") }
      func rank(_ r:Int) throws -> Double {
        let b=bucket(r),offset=r-counts.prefix(b).reduce(0,+)
        guard let entries=values[b] else { throw EditError.invalid("missing_measurement_statistic") }
        var total=0
        for (v,c) in entries.sorted(by: { $0.key < $1.key }) { total+=c;if total > offset { return v } }
        throw EditError.invalid("missing_measurement_statistic")
      }
      let p=Double(n-1)*q,lo=Int(floor(p)),a=try rank(lo),b=try rank(Int(ceil(p)))
      return a+(b-a)*(p-Double(lo))
    }
  }
  struct Band {
    var count=0.0,share=0.0,mean=SIMD2<Double>.zero,p30:Double?,candidates=0.0,coverage=0.0,cast=SIMD2<Double>.zero
  }
  struct Levels {
    var black=0.0,high=0.0,p999=0.0,areaShare=0.0,areaMedian=0.0
  }
  struct Population {
    var bands=[Band(),Band()],levels=Levels(),masks:[Bits]=[],low:Bits?,high:Bits?,area:Bits?
  }
  @concurrent static func prepare(project:Project,item:TimelineItem,times:[Time]) async throws -> ([ColorMeasure.Frame],[Population]) {
    var cache=[Time:(ColorMeasure.Frame,Population)](),frames=[ColorMeasure.Frame](),rows=[Population]()
    for time in times {
      let pair:(ColorMeasure.Frame,Population)
      if let reused=cache[time] { pair=reused }
      else {
        let frame=try await ColorMeasure.frame(project:project,item:item,time:time)
        pair=(frame,try measure(frame,effects:item.effects));cache[time]=pair
      }
      frames.append(pair.0);rows.append(pair.1)
    };return (frames,rows)
  }
  static func times(item:TimelineItem,project:Project,at:Time,wholeClip:Bool) throws -> [Time] {
    guard wholeClip else { return [at] }
    let start=MotionTime.contentStart(of:item)
    let rate:FrameRate
    if case .asset(let c)=item.content { rate=project.assets.first(where: { $0.id == c.assetID })?.frameRate ?? project.settings.frameRate } else { rate=project.settings.frameRate }
    return try (0..<5).map { k in try rate.floor(start + RetimeMap.content(item.retime, atLocal: item.duration.scaled(by:Int64(2*k+1),over:10))) }
  }
  static func wheels(_ x:[Double]) -> WheelsParams {
    var p=WheelsParams()
    for band in 0..<2 {
      let i=3*band;var zone=WheelZone();zone.brightness=x[i];zone.amount=hypot(x[i+1],x[i+2])
      zone.angle=zone.amount == 0 ? 0 : ColorMath.periodicDegrees(atan2(x[i+2],x[i+1])*180 / .pi)
      if band == 0 { p.shadows=zone } else { p.highlights=zone }
    };return p
  }
  static func read(_ frame:ColorMeasure.Frame,_ key:KeySourceImage,_ body:(Int,RGB,Double,SIMD2<Double>)->Void) throws {
    try ColorMeasure.rows(key.image,engine:frame.input.engine,density:.dense) { x,y,v in
      let d=frame.display(v,domain:key.domain);body(y*frame.width+x,d,ColorMath.luma(d),ColorMath.chroma(d))
    }
  }
  static func measure(_ frame:ColorMeasure.Frame,effects:[Effect],frozen:Population?=nil) throws -> Population {
    let key=try frame.image(effects,before:effects.count),n=frame.width*frame.height
    // Check-only integer PNG input: reuse every statistics/decision operation
    // below, without a Float GPU round trip before the exact oracle comparison.
    func read(_ frame:ColorMeasure.Frame,_ key:KeySourceImage,_ body:(Int,RGB,Double,SIMD2<Double>)->Void) throws {
      if effects.isEmpty,let codes=frame.exactDisplayForChecks {
        for i in 0..<(frame.width*frame.height) {
          let d=RGB(codes[i*3],codes[i*3+1],codes[i*3+2]);body(i,d,ColorMath.luma(d),ColorMath.chroma(d))
        }
      } else { try Self.read(frame,key,body) }
    }
    var bands=frozen?.bands ?? [Band(),Band()],chroma=[Quantiles(),Quantiles()],ys=Quantiles()
    for band in 0..<2 { bands[band].candidates=0;bands[band].cast = .zero }
    try read(frame,key) { _,_,y,c in
      ys.add(y)
      if frozen == nil {
        for band in 0..<2 where band == 0 ? (y >= 0 && y <= 0.2) : (y >= 0.8 && y <= 1) {
          bands[band].count+=1;bands[band].mean+=c;chroma[band].add(hypot(c.x,c.y))
        }
      }
    }
    ys.prepare([0.0025,0.005,0.0075,0.9925,0.995,0.9975,0.999])
    for band in 0..<2 { chroma[band].prepare([0.3]) }
    try read(frame,key) { _,_,y,c in
      ys.collect(y)
      if frozen == nil { for band in 0..<2 where band == 0 ? (y >= 0 && y <= 0.2) : (y >= 0.8 && y <= 1) { chroma[band].collect(hypot(c.x,c.y)) } }
    }
    if frozen == nil { for band in 0..<2 {
      bands[band].share=bands[band].count/Double(n)
      if bands[band].count > 0 { bands[band].mean/=bands[band].count;bands[band].p30=try chroma[band].at(0.3) }
    } }
    let p995=try ys.at(0.995),low0=try ys.at(0.0025),low1=try ys.at(0.0075),high0=try ys.at(0.9925),high1=try ys.at(0.9975)
    var above=Bits(n),masks=frozen?.masks ?? [Bits(n),Bits(n)],low=Bits(n),high=Bits(n)
    try read(frame,key) { i,d,y,c in
      above[i]=y > p995;low[i]=y >= low0 && y <= low1;high[i]=y >= high0 && y <= high1
      for band in 0..<2 {
        if frozen == nil {
          let inBand=band == 0 ? y >= 0 && y <= 0.2 : y >= 0.8 && y <= 1
          masks[band][i]=inBand && hypot(c.x,c.y) <= (bands[band].p30 ?? -1) && hypot(c.x,c.y) < 0.05 && !ColorMeasure.clipped(d) // a clipped pixel is no evidence of grey
        }
        if masks[band][i] { bands[band].candidates+=1;bands[band].cast+=c }
      }
    }
    for band in 0..<2 {
      if bands[band].candidates > 0 { bands[band].cast/=bands[band].candidates }
      bands[band].coverage=bands[band].count > 0 ? bands[band].candidates/bands[band].count : 0
    }
    // Only the <=0.5% above-P99.5 population enters connected-component work.
    var visited=Bits(n),removed=Bits(n)
    for i in 0..<n where above[i] && !visited[i] {
      var blob=[i],cursor=0;visited[i]=true
      while cursor < blob.count {
        let at=blob[cursor],x=at%frame.width,y=at/frame.width;cursor+=1
        for dy in -1...1 { for dx in -1...1 {
          let xx=x+dx,yy=y+dy
          if xx < 0 || yy < 0 || xx >= frame.width || yy >= frame.height { continue }
          let next=yy*frame.width+xx
          if above[next] && !visited[next] { visited[next]=true;blob.append(next) }
        } }
      }
      if Double(blob.count) < 0.001*Double(n) { for index in blob { removed[index]=true } }
    }
    var ordinary=Quantiles(),top = -Double.infinity
    try read(frame,key) { i,_,y,_ in if !removed[i] { ordinary.add(y);top=max(top,y) } }
    ordinary.prepare([0.995]);var area=Bits(n),bright=Quantiles()
    try read(frame,key) { i,_,y,_ in
      if !removed[i] { ordinary.collect(y);if y >= top-0.02 { area[i]=true;bright.add(y) } }
    }
    bright.prepare([0.5])
    try read(frame,key) { i,_,y,_ in if area[i] { bright.collect(y) } }
    let lev=Levels(black:try ys.at(0.005),high:try ordinary.at(0.995),p999:try ys.at(0.999),areaShare:Double(bright.n)/Double(n),areaMedian:try bright.at(0.5))
    print("Balance DENSE frozenCandidates=\(frozen != nil) contentTime=\(frame.faces.time) decodeRequest=\(frame.input.sourceTime) bands=\(bands.map(\.count)) candidates=\(bands.map(\.candidates)) p0.5=\(lev.black) p99.5=\(lev.high) p99.9=\(lev.p999) brightShare=\(lev.areaShare) brightMedian=\(lev.areaMedian)")
    return Population(bands:bands,levels:lev,masks:masks,low:low,high:high,area:area)
  }
  static func median(_ values:[Double]) -> Double {
    let v=values.sorted(),m=v.count/2;return v.count%2 == 0 ? (v[m-1]+v[m])/2 : v[m]
  }
  static func aggregate(_ rows:[Population]) throws -> Population {
    guard !rows.isEmpty else { throw EditError.invalid("missing_measurement_statistic") }
    var result=Population()
    for band in 0..<2 {
      let b=rows.map { $0.bands[band] },defined=b.compactMap(\.p30)
      if !defined.isEmpty && defined.count != b.count { throw ColorCommandError("out_of_bounds","A frame has too little tonal information to balance this clip") }
      if b.contains(where: { $0.candidates == 0 }) && b.contains(where: { $0.candidates > 0 }) { throw ColorCommandError("out_of_bounds","A frame has too little neutral colour to balance this clip") }
      result.bands[band]=Band(count:median(b.map(\.count)),share:median(b.map(\.share)),mean:.init(median(b.map { $0.mean.x }),median(b.map { $0.mean.y })),p30:defined.isEmpty ? nil : median(defined),candidates:median(b.map(\.candidates)),coverage:median(b.map(\.coverage)),cast:.init(median(b.map { $0.cast.x }),median(b.map { $0.cast.y })))
    }
    let l=rows.map(\.levels)
    result.levels=Levels(black:median(l.map(\.black)),high:median(l.map(\.high)),p999:median(l.map(\.p999)),areaShare:median(l.map(\.areaShare)),areaMedian:median(l.map(\.areaMedian)))
    return result
  }
  struct Representative { var code:RGB,groups:[Bool] }
  static func representatives(_ frame:ColorMeasure.Frame,population:Population) throws -> [Representative] {
    let groups=population.masks+[population.low!,population.high!,population.area!]
    let n=frame.width*frame.height
    let counts=groups.map { bits in (0..<n).reduce(0) { $0+(bits[$1] ? 1 : 0) } }
    let caps=[2000,2000,32,32,2000],steps=zip(counts,caps).map { max(1,Int(ceil(Double($0)/Double($1)))) }
    var seen=[Int](repeating:0,count:5),reps=[Representative]()
    let original=frame.input.unmanaged ? frame.input.image : (frame.input.image.matchedFromWorkingSpace(to:frame.input.engine.colorSpace) ?? frame.input.image)
    try ColorMeasure.rows(original,engine:frame.input.engine,density:.dense) { x,y,code in
      let i=y*frame.width+x;var belongs=[Bool](repeating:false,count:5)
      for group in 0..<5 where groups[group][i] { belongs[group]=seen[group]%steps[group] == 0;seen[group]+=1 }
      if belongs.contains(true) { reps.append(.init(code:code,groups:belongs)) }
    }
    return reps
  }
  static func model(_ reps:[Representative],frame:ColorMeasure.Frame,effects:[Effect],bypass:Set<UUID>) throws -> Population {
    var values=[[RGB]](repeating:[],count:5)
    for rep in reps {
      let v=try ColorPipeline.referenceDetailed(rep.code,effects:effects,profile:frame.input.profile,resources:frame.input.resources,bypass:bypass).rgb
      for group in 0..<5 where rep.groups[group] { values[group].append(v) }
    }
    var result=Population()
    for band in 0..<2 where !values[band].isEmpty {
      let c=values[band].map(ColorMath.chroma).reduce(SIMD2<Double>.zero,+)/Double(values[band].count)
      result.bands[band].cast=c;result.bands[band].candidates=Double(values[band].count)
    }
    guard !values[2].isEmpty,!values[3].isEmpty,!values[4].isEmpty else { throw EditError.invalid("missing_measurement_statistic") }
    result.levels=Levels(black:median(values[2].map(ColorMath.luma)),high:median(values[3].map(ColorMath.luma)),p999:0,areaShare:1,areaMedian:median(values[4].map(ColorMath.luma)))
    return result
  }
  /// Small Moore–Penrose solve via symmetric Jacobi eigenvectors of JᵀJ.
  /// Rank-deficient directions are omitted, never replaced by huge steps.
  static func leastSquares(_ j:[[Double]],_ rhs:[Double]) -> [Double] {
    let n=rhs.count;guard n > 0 else { return [] }
    var a=[[Double]](repeating:[Double](repeating:0,count:n),count:n),v=a,b=[Double](repeating:0,count:n)
    for i in 0..<n { v[i][i]=1;for row in 0..<n { b[i]+=j[row][i]*rhs[row];for k in 0..<n { a[i][k]+=j[row][i]*j[row][k] } } }
    for _ in 0..<100 {
      var p=0,q=0,big=0.0
      for i in 0..<n { for k in (i+1)..<n where abs(a[i][k]) > big { p=i;q=k;big=abs(a[i][k]) } }
      if big < 1e-15 { break }
      let angle=0.5*atan2(2*a[p][q],a[q][q]-a[p][p]),c=cos(angle),s=sin(angle)
      let pp=a[p][p],qq=a[q][q],pq=a[p][q]
      for i in 0..<n where i != p && i != q { let ip=a[i][p],iq=a[i][q];a[i][p]=c*ip-s*iq;a[p][i]=a[i][p];a[i][q]=s*ip+c*iq;a[q][i]=a[i][q] }
      a[p][p]=c*c*pp-2*c*s*pq+s*s*qq;a[q][q]=s*s*pp+2*c*s*pq+c*c*qq;a[p][q]=0;a[q][p]=0
      for i in 0..<n { let ip=v[i][p],iq=v[i][q];v[i][p]=c*ip-s*iq;v[i][q]=s*ip+c*iq }
    }
    let largest=(0..<n).map { abs(a[$0][$0]) }.max() ?? 0
    var x=[Double](repeating:0,count:n)
    for k in 0..<n where a[k][k] > max(1e-20,largest*1e-12) {
      let projection=(0..<n).reduce(0) { $0+v[$1][k]*b[$1] }/a[k][k]
      for i in 0..<n { x[i]+=v[i][k]*projection }
    };return x
  }
}
