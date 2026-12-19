import Foundation
import CoreVideo
import CoreImage

public enum ColorMatchAnalysis {
  // SELFTEST HOOK: WO09L3 AB-C5. Only the frozen PNG adapter supplies this;
  // the production movie reader and solver are unchanged when it is nil.
  @_spi(Checks) public struct DecodedFrameForChecks: Sendable {
    public let width:Int,height:Int,rgb:[Double]
    public init(width:Int,height:Int,rgb:[Double]) { self.width=width;self.height=height;self.rgb=rgb }
  }
  @_spi(Checks) @MainActor public static var decodedFrameForChecks: ((UUID,Time) throws -> DecodedFrameForChecks?)?

  public static func isStale(effectID: UUID,item: TimelineItem,project: Project) throws -> Bool {
    guard let index=item.effects.firstIndex(where: { $0.id == effectID }),case .matchColor(let params)=item.effects[index].payload else { throw EditError.invalid("unknown_effect") }
    var list=item.effects;list.remove(at:index)
    return params.upstreamDigest != (try ColorMeasure.digest(list,index:index,item:item,project:project))
  }
  public static func stats(buffer: CVPixelBuffer,region: MatchRegion) throws -> MatchStats {
    guard region == .frame else { throw ColorMeasure.noSkin }
    let engine=try MetalFrameEngine.shared(),image=CIImage(cvPixelBuffer:buffer)
    var values=[[Double]]()
    try ColorMeasure.rows(image,engine:engine,density:.grid) { _,_,rgb in
      if !ColorMeasure.clipped(rgb) { values.append(MatchColorMath.forward([ColorMath.displayDecode(rgb.x),ColorMath.displayDecode(rgb.y),ColorMath.displayDecode(rgb.z)])) }
    }
    guard values.count >= 2000 else { throw ColorMeasure.clippedFrame }
    return ColorMeasure.stats(values)
  }
  public static func measure(intent: ColorPlanIntent,project: Project) async throws -> MatchColorParams {
    guard intent.items.count == 1,let id=intent.items.first else { throw ColorCommandError("bad_path","Match Color measures one clip at a time") }
    let item=try ColorMeasure.item(id,project),time=try ColorMeasure.contentTime(item,intent.requestedTime,project)
    var list=item.effects,index:Int,stored:MatchColorParams?
    if let effectID=intent.effectID {
      guard let i=list.firstIndex(where: { $0.id == effectID }),case .matchColor(let p)=list[i].payload else { throw EditError.invalid("unknown_effect") }
      index=i;stored=p;list.remove(at:i)
    } else {
      guard case .rematch=intent.kind else {
        return try await measureNew(intent:intent,project:project,item:item,time:time)
      }
      throw EditError.invalid("unknown_effect")
    }
    return try await measured(intent:intent,project:project,item:item,time:time,list:list,index:index,stored:stored)
  }
  @concurrent private static func measureNew(intent: ColorPlanIntent,project: Project,item: TimelineItem,time: Time) async throws -> MatchColorParams {
    let index=try ColorEdits.resolvedIndex(ColorEdits.defaultPlacement(for:"match_color",effects:item.effects),item:item,project:project)
    return try await measured(intent:intent,project:project,item:item,time:time,list:item.effects,index:index,stored:nil)
  }
  @concurrent private static func measured(intent: ColorPlanIntent,project: Project,item: TimelineItem,time: Time,list: [Effect],index: Int,stored: MatchColorParams?) async throws -> MatchColorParams {
    var reference:MatchReference,region:MatchRegion
    switch intent.kind {
    case .matchColor(let r,let g):reference=r;region=g
    case .rematch:guard let stored else { throw EditError.invalid("unknown_effect") };reference=stored.reference;region=stored.region
    default:throw ColorCommandError("bad_path","Choose a Match Color reference")
    }
    if reference.stillPath != nil { throw ColorCommandError("not_built","Matching to a still image comes in a later build") }
    guard let referenceID=reference.itemID else { throw EditError.invalid("unknown_item") }
    let referenceItem=try ColorMeasure.item(referenceID,project)
    try ColorMeasure.validateContentTime(reference.time,item:referenceItem)
    var sourceTarget:FaceTarget?
    if region == .face {
      sourceTarget=stored?.sourceTarget ?? intent.sourceTarget
      if sourceTarget == nil { sourceTarget=try await FaceTargeting.resolve(item:item,time:time,point:nil,project:project) }
      if let old=stored?.reference,stored?.region == region,old.itemID == reference.itemID,old.stillPath == reference.stillPath,old.time == reference.time { reference.target=old.target }
      if reference.target == nil { reference.target=try await FaceTargeting.resolve(item:referenceItem,time:reference.time,point:nil,project:project) }
    }
    let same=referenceID == item.id && reference.time == time
    var sourceTargets=sourceTarget.map { [$0] } ?? []
    if same,region == .face,let target=reference.target,!sourceTargets.contains(target) { sourceTargets.append(target) }
    var itemWithoutEntry=item;itemWithoutEntry.effects=list
    let source=try await ColorMeasure.frame(project:project,item:itemWithoutEntry,time:time,extraTargets:sourceTargets)
    let ref:ColorMeasure.Frame
    if same { ref=source }
    else { ref=try await ColorMeasure.frame(project:project,item:referenceID == item.id ? itemWithoutEntry : referenceItem,time:reference.time,extraTargets:region == .face ? reference.target.map { [$0] } ?? [] : []) }
    let refList=referenceID == item.id ? list : referenceItem.effects
    let identity=same && refList == list && (region == .frame || sourceTarget == reference.target)
    let base=try source.grid(list,before:list.count)
    let input=try (index == list.count ? base : source.grid(list,before:index))
    let rPoints=same && refList == list ? base : try ref.grid(refList,before:refList.count)
    let mask=try source.mask(base,target:sourceTarget,region:region)
    let refMask=try (identity ? mask : ref.mask(rPoints,target:reference.target,region:region))
    let s=try ColorMeasure.selectedStats(input,mask:mask,region:region)
    let f=try (index == list.count ? s : ColorMeasure.selectedStats(base,mask:mask,region:region))
    let r=try (identity ? f : ColorMeasure.selectedStats(rPoints,mask:refMask,region:region))
    var params=MatchColorParams(reference:reference,region:region,sourceTarget:sourceTarget,source:s,target:s,measuredAt:time,
      upstreamDigest:try ColorMeasure.digest(list,index:index,item:item,project:project),light:stored?.light ?? 100,color:stored?.color ?? 100,mix:stored?.mix ?? 100)
    let solution=try solve(source:s,reference:r,base:f,identity:identity,bottom:index == list.count) { target,pass in
      params.target=target
      var candidate=list;candidate.insert(Effect(name:"Match Color",payload:.matchColor(params)),at:index)
      let result=try ColorMeasure.selectedStats(source.grid(candidate,before:candidate.count),mask:mask,region:region)
      print("Match Color pass=\(pass) index=\(index) residual=\(ColorMeasure.residual(result,r))")
      return result
    }
    params.target=solution.target
    try FaceValidation.stats(params.source);try FaceValidation.stats(params.target)
    return params
  }
  /// The same scalar solver serves real pictures and independent synthetic oracles.
  @_spi(Checks) public static func solve(source s:MatchStats,reference r:MatchStats,base f:MatchStats,identity:Bool,bottom:Bool,render:(MatchStats,Int) throws -> MatchStats) throws -> (target:MatchStats,passes:Int) {
    if identity { return (s,0) };if bottom { return (r,0) }
    var target=MatchStats(mean:(0..<3).map { s.mean[$0]+r.mean[$0]-f.mean[$0] },sd:(0..<3).map { f.sd[$0] == 0 ? s.sd[$0] : s.sd[$0]*r.sd[$0]/f.sd[$0] },count:r.count)
    var best=target,bestError=Double.infinity,previous=Double.infinity,growth=0,passes=0
    for pass in 1...4 {
      try Task.checkCancellation();passes=pass
      let result=try render(target,pass),error=ColorMeasure.residual(result,r).max() ?? 0
      if error < bestError { best=target;bestError=error }
      if error <= 0.005 { break }
      growth=error > previous ? growth+1 : 0;if growth >= 2 { break };previous=error
      for axis in 0..<3 {
        target.mean[axis]+=r.mean[axis]-result.mean[axis]
        if result.sd[axis] != 0 && r.sd[axis] != 0 { target.sd[axis]*=r.sd[axis]/result.sd[axis] }
      }
    };return (best,passes)
  }
  @_spi(Checks) public static func sampledStatistics(width:Int,height:Int,values:[[Double]],finished:[[Double]],skin:[Double]?=nil) -> (points:[[Int]],mask:[Bool],stats:MatchStats) {
    let g=ColorMeasure.gridStride(width,height);var points=[[Int]](),mask=[Bool](),labs=[[Double]]()
    for y in stride(from:0,to:height,by:g) { for x in stride(from:0,to:width,by:g) {
      let i=y*width+x,d=finished[i],v=values[i]
      let keep = !ColorMeasure.clipped(.init(d)) && (skin == nil || skin![i] >= 0.5)
      points.append([x,y]);mask.append(keep)
      if keep { labs.append(MatchColorMath.forward(v.map(ColorMath.displayDecode))) }
    } }
    return (points,mask,ColorMeasure.stats(labs))
  }
  @_spi(Checks) public static func population(_ values:[[Double]]) -> MatchStats { ColorMeasure.stats(values) }

}

/// One original decode per frame, one row reader and two sampling densities.
/// Dense consumers keep only histogram/candidate state, never an RGB plane.
internal enum ColorMeasure {
  typealias RGB=ColorMath.RGB
  enum Density { case grid,dense }
  static let noSkin=ColorCommandError("no_face_at_time","There is not enough visible skin to match. Choose a frame where the face is clear.")
  static let clippedFrame=ColorCommandError("out_of_bounds","The frame is almost all clipped; choose another frame")
  static func item(_ id: UUID,_ project: Project) throws -> TimelineItem {
    guard let item=TimelineAccess.item(id,in:try Editor.current(project)),item.hasVideo(in:project) else { throw EditError.invalid("unknown_item") };return item
  }
  static func contentTime(_ item: TimelineItem,_ timelineTime: Time?,_ project: Project) throws -> Time {
    guard let placement=MotionTime.placement(of:item.id,in:try Editor.current(project)) else { throw EditError.invalid("unknown_item") }
    let t=try timelineTime ?? (placement.visibleStart+project.settings.frameRate.floor(try (placement.visibleEnd-placement.visibleStart).scaled(by:1,over:2)))
    guard placement.contains(t),let content=placement.content(at:t) else { throw EditError.invalid("time_outside_item") };return content
  }
  static func validateContentTime(_ time: Time,item: TimelineItem) throws {
    let start=try MotionTime.contentBounds(of: item).lowerBound
    guard time >= start,time < (try MotionTime.contentBounds(of: item).upperBound) else { throw EditError.invalid("time_outside_item") }
  }
  static func digest(_ effects: [Effect],index: Int,item: TimelineItem,project: Project) throws -> String {
    try ColorKernelDiagnostics.digest(effects,profile:item.effectiveInputProfile(in:project))+"@\(index)"
  }
  static func clipped(_ d: RGB) -> Bool { max(d.x,max(d.y,d.z)) >= 0.98 || max(d.x,max(d.y,d.z)) <= 0.02 }
  static func stats(_ values: [[Double]]) -> MatchStats {
    guard let first=values.first else { return .init(mean:[0,0,0],sd:[0,0,0],count:0) }
    var mean=[Double](repeating:0,count:3),sd=mean
    for axis in 0..<3 {
      if values.allSatisfy({ $0[axis] == first[axis] }) { mean[axis]=first[axis];continue }
      mean[axis]=values.reduce(0) { $0+$1[axis] }/Double(values.count)
      sd[axis]=sqrt(values.reduce(0) { $0+pow($1[axis]-mean[axis],2) }/Double(values.count))
    }
    return .init(mean:mean,sd:sd,count:values.count)
  }
  static func residual(_ a: MatchStats,_ b: MatchStats) -> [Double] { (0..<3).map { abs(a.mean[$0]-b.mean[$0]) }+(0..<3).map { abs(a.sd[$0]-b.sd[$0]) } }
  struct Point { var x,y:Int;var value,display:RGB;var lab:[Double] }
  static func selectedStats(_ points: [Point],mask: [Bool],region: MatchRegion) throws -> MatchStats {
    let values=zip(points,mask).compactMap { $1 ? $0.lab : nil }
    guard values.count >= 2000 else { throw region == .face ? noSkin : clippedFrame };return stats(values)
  }
  static func gridStride(_ width:Int,_ height:Int) -> Int { max(4,Int((4*Double(max(width,height))/1920).rounded())) }
  static func rows(_ image: CIImage,engine: MetalFrameEngine,density: Density,body: (Int,Int,RGB) throws -> Void) throws {
    let width=Int(image.extent.width),height=Int(image.extent.height)
    let g=density == .dense ? 1 : gridStride(width,height)
    for top in stride(from:0,to:height,by:32) {
      try Task.checkCancellation()
      let count=min(32,height-top),rect=CGRect(x:image.extent.minX,y:image.extent.maxY-Double(top+count),width:Double(width),height:Double(count))
      var block=[SIMD4<Float>](repeating:.zero,count:width*count)
      block.withUnsafeMutableBytes { engine.context.render(image,toBitmap:$0.baseAddress!,rowBytes:width*16,bounds:rect,format:.RGBAf,colorSpace:nil) }
      try ColorKernelDiagnostics.shared.waitForChecks()
      for local in 0..<count where (top+local)%g == 0 {
        for x in stride(from:0,to:width,by:g) {
          let v=block[local*width+x],rgb=RGB(Double(v.x),Double(v.y),Double(v.z))
          guard rgb.x.isFinite,rgb.y.isFinite,rgb.z.isFinite else { throw EditError.invalid("measurement_nonfinite") }
          try body(x,top+local,rgb)
        }
      }
    }
  }
  final class Frame {
    let input:KeySourceProbe.OriginalInput,faces:FaceFrameContext,looks:[Look]
    var exactDisplayForChecks:[Double]?
    init(_ input:KeySourceProbe.OriginalInput,faces:FaceFrameContext,looks:[Look]) { self.input=input;self.faces=faces;self.looks=looks }
    var width:Int { Int(input.plane.width) };var height:Int { Int(input.plane.height) }
    func image(_ effects: [Effect],before: Int) throws -> KeySourceImage {
      do {
        let expanded=ColorDomains.expanded(effects,looks:looks),position=ColorDomains.expanded(Array(effects.prefix(before)),looks:looks).count
        return try ColorPipeline.keySource(expanded,before:position,profile:input.profile,to:input.image,unmanaged:input.unmanaged,resources:input.resources,colorSpace:input.engine.colorSpace,itemID:input.item.id,at:faces.time,plane:input.plane,faces:faces)
      } catch {
        if String(describing:error).contains("analysis") || String(describing:error).contains("uncovered") { throw TeethLookPlanner.incomplete };throw error
      }
    }
    func display(_ value: RGB,domain: KeySourceDomain) -> RGB { domain == .sceneLinearDWG ? ColorMath.flat(value,profile:input.profile) : value }
    func grid(_ effects: [Effect],before: Int) throws -> [Point] {
      let key=try image(effects,before:before);var points=[Point]()
      try rows(key.image,engine:input.engine,density:.grid) { x,y,v in
        let c=key.domain == .sceneLinearDWG ? ColorMath.dwgTo709.applied(v) : ColorMath.map(v,ColorMath.displayDecode)
        points.append(.init(x:x,y:y,value:v,display:display(v,domain:key.domain),lab:MatchColorMath.forward([c.x,c.y,c.z])))
      };return points
    }
    func mask(_ points: [Point],target: FaceTarget?,region: MatchRegion) throws -> [Bool] {
      if region == .frame { return points.map { !clipped($0.display) } }
      guard let target else { throw noSkin }
      let lookup=faces.lookup(target)
      if case .uncovered=lookup { throw TeethLookPlanner.incomplete }
      guard case .found(let face)=lookup,face.faceGate > 0,!face.provisional else { throw noSkin }
      // Picture A is the existing exact conversion, independent of the creative grade.
      let analysis=try image(input.profile.isLog ? [Effect(name:"Analysis",payload:.conversion(.ebExactV1))] : [],before:input.profile.isLog ? 1 : 0)
      var skin=[Bool]();let params=FaceMaskParams(region:.skin,target:target)
      var i=0
      try rows(analysis.image,engine:input.engine,density:.grid) { x,y,rgb in
        let q=FaceRegions.shapeValue(params,lookup:lookup,at:CGPoint(x:x,y:y))*FaceMath.colorTest(region:.skin,frame:face,rgb:rgb)
        skin.append(q >= 0.5 && !clipped(points[i].display));i+=1
      };return skin
    }
  }
  @concurrent static func frame(project: Project,item: TimelineItem,time: Time,extraTargets: [FaceTarget]=[]) async throws -> Frame {
    try Task.checkCancellation()
    try validateContentTime(time,item:item)
    let captured=try await coverage(project:project,item:item,time:time,extraTargets:extraTargets)
    if let decoded=try await MainActor.run(body:{ try ColorMatchAnalysis.decodedFrameForChecks?(item.id,time) }) {
      guard decoded.width > 0,decoded.height > 0,decoded.rgb.count == decoded.width*decoded.height*3 else { throw EditError.invalid("invalid decoded check frame") }
      let engine=try MetalFrameEngine.shared(),space=try CompositorDisplayImage.native709()
      var rgba=[Float]();rgba.reserveCapacity(decoded.width*decoded.height*4)
      for i in stride(from:0,to:decoded.rgb.count,by:3) { rgba += [Float(decoded.rgb[i]),Float(decoded.rgb[i+1]),Float(decoded.rgb[i+2]),1] }
      let data=rgba.withUnsafeBytes { Data($0) }
      let image=CIImage(bitmapData:data,bytesPerRow:decoded.width*16,size:CGSize(width:decoded.width,height:decoded.height),format:.RGBAf,colorSpace:space).transformed(by:CGAffineTransform(a:1,b:0,c:0,d:-1,tx:0,ty:CGFloat(decoded.height)))
      let input=KeySourceProbe.OriginalInput(image:image,item:item,asset:project.assets.first(where:{ asset in if case .asset(let clip)=item.content { return clip.assetID == asset.id };return false }),sourceTime:time,profile:.rec709,plane:CGSize(width:decoded.width,height:decoded.height),unmanaged:false,resources:try KeySourceProbe.resources(project),engine:engine)
      let frame=Frame(input,faces:FaceFrameContext(itemID:item.id,at:time,resources:captured,onDemand:nil),looks:project.looks)
      frame.exactDisplayForChecks=decoded.rgb;return frame
    }
    let input=try await KeySourceProbe.originalInput(project:project,itemID:item.id,at:time)
    return Frame(input,faces:FaceFrameContext(itemID:item.id,at:time,resources:captured,onDemand:nil),looks:project.looks)
  }
  @MainActor private static func coverage(project:Project,item:TimelineItem,time:Time,extraTargets:[FaceTarget]) async throws -> FaceResources {
    var m=project
    if !extraTargets.isEmpty {
      var measurement=try Editor(project)
      let placeholder=MatchStats(mean:[0,0,0],sd:[0,0,0],count:2000)
      for target in extraTargets {
        let p=MatchColorParams(reference:.init(itemID:item.id,time:time,target:target),region:.face,sourceTarget:target,source:placeholder,target:placeholder,measuredAt:time,upstreamDigest:"")
        try measurement.apply(.addEffect([item.id],Effect(name:"Measurement",payload:.matchColor(p)),at:.top))
      }
      m=measurement.project
    }
    let store=FaceStoreRegistry.current
    var targets=extraTargets
    for effect in ColorDomains.expanded(item.effects,looks:project.looks) where effect.enabled && !ColorPipeline.maskedIdentity(effect) {
      switch effect.payload { case .heal(let p):targets.append(p.target);case .skinSmooth(let p):if p.amount != 0 && p.mix != 0 { targets.append(p.target) };case .whitenTeeth(let p):if p.mix != 0 {targets.append(p.target)};default:break }
      for mask in effect.masks?.masks ?? [] where mask.enabled { if case .face(let p)=mask.shape { targets.append(p.target) } }
    }
    var captured=FaceResources.capture(m,store:store),seen=Set<String>()
    let rate:FrameRate
    if case .asset(let c)=item.content { rate=project.assets.first(where: { $0.id == c.assetID })?.frameRate ?? project.settings.frameRate } else { rate=project.settings.frameRate }
    let sourceEnd = try RetimeFault.on("EB_FAULT_MEASURE_END_LINEAR") ? MotionTime.contentStart(of: item) + RetimeMap.content(nil, atLocal: item.duration) : MotionTime.contentBounds(of: item).upperBound
    let end=min(sourceEnd,try time+Time(Int64(rate.denominator),rate.numerator))
    guard end > time else { throw EditError.invalid("invalid_measurement_source_range") }
    for target in targets where seen.insert(FaceCanonical.digest(target)).inserted {
      captured=try await FaceCoverage.await(target:target,itemID:item.id,range:time..<end,measurementProject:m,store:store,
        leasing:TeethLookPlanner.leasingForChecks ?? FaceAnalysisQueue.shared,changes:TeethLookPlanner.changesForChecks ?? FaceAnalysisQueue.shared,
        timeout:TeethLookPlanner.leaseTimeoutForChecks ?? .seconds(20),isCancelled:{ Task.isCancelled })
    }
    return captured
  }
}
