import Foundation
import CoreImage

public enum TeethLookPlanner {
  public static let noOpenMouth=ColorCommandError("no_open_mouth","No clear look at your teeth and eyes near here")
  public static let incomplete=ColorCommandError("analysis_incomplete","Edit Better is still reading the faces in this clip. Try again when it's done.")
  // SELFTEST HOOKS: production always uses the existing reader, queue and store.
  @MainActor public static var frameSourceForChecks: (@Sendable (TimelineItem,FaceTarget,FaceFrame,Project) async throws -> TeethSamples)?
  @MainActor public static var leaseTimeoutForChecks: Duration?
  @MainActor public static var leasingForChecks: (any FaceDemandLeasing)?
  @MainActor public static var changesForChecks: (any FaceDataChangeSource)?
  @MainActor public static func payloads(item: TimelineItem,target: FaceTarget,time: Time,project: Project,faces: FaceResources) async throws -> (wheels: WheelsParams,hueSat: HueSatParams) {
    try Task.checkCancellation()
    // Only the private copy receives identity entries; this makes its target key
    // discoverable without adding history or bytes to the user's project.
    var measurement=try Editor(project)
    try measurement.apply(FaceEdits.whitenTeeth(wheels:WheelsParams(),hueSat:HueSatParams(),target:target,item:item,project:project))
    let m=measurement.project
    guard let base=FacePrerequisites.frameKey(item:item,project:m),
      let asset=m.assets.first(where: { FaceMediaKey.of($0) == target.media }),
      let bounds=try? MotionTime.contentBounds(of: item) else { throw incomplete }
    let start=bounds.lowerBound,end=bounds.upperBound
    // Content time of THIS item only (ColorPlanning maps the playhead the same way and refuses first). Outside it the
    // playhead block below would cross the item's range: a Range trap, never a refusal (10/13 parity teethLookBuilt).
    guard time >= start,time < end else { throw EditError.invalid("time_outside_item") }
    let queue=leasingForChecks ?? FaceAnalysisQueue.shared
    let changes: any FaceDataChangeSource=changesForChecks ?? FaceAnalysisQueue.shared
    let store=FaceStoreRegistry.current,key=FaceAnalysisKey.target(.init(frames:base,target:target))
    func search(_ captured: FaceResources) async throws -> TeethLook? {
      // Finished records carry actual decoder PTS. Do not manufacture n/fps
      // times or let a half-frame neighbor silently become the selected record.
      let records=store?.snapshot(keys:[key]).faces[key] ?? [:]
      let candidates=records.keys.filter { $0 >= start && $0 < end && abs(MotionTime.seconds($0,minus:time)) <= 120 }.sorted {
        let a=abs(MotionTime.seconds($0,minus:time)),b=abs(MotionTime.seconds($1,minus:time))
        return a == b ? $0 < $1 : a < b
      }
      for at in candidates {
        try Task.checkCancellation()
        guard case .found(let frame)=captured.faceFrame(itemID:item.id,target:target,at:at),
          !frame.provisional,frame.faceGate >= 1,frame.mouthGate >= 1,
          frame.leftEyeGate >= 1 || frame.rightEyeGate >= 1 else { continue }
        let samples: TeethSamples
        if let source=frameSourceForChecks { samples=try await source(item,target,frame,m) }
        else { samples=try await sample(item:item,target:target,frame:frame,project:project) }
        guard samples.time == frame.time else { throw incomplete }
        if let look=TeethLookMeasure.measure(samples) { return look }
      }
      return nil
    }
    // The playhead's 300-frame block in whole frames, exactly (10/13 L1): binary64 seconds/block landed one
    // block early on some exact boundaries (29.97 k=7,14,28…), an empty range at a clip's first frame.
    let rate=asset.frameRate ?? m.settings.frameRate,index=MotionTime.frames(in:time,rate:rate)/300
    guard let lo=try? Time(index*300*Int64(rate.denominator),rate.numerator),
      let hi=try? Time((index+1)*300*Int64(rate.denominator),rate.numerator) else { throw incomplete }
    let blockStart=max(start,lo),blockEnd=min(end,hi)
    guard blockStart < blockEnd else { throw incomplete }
    // The playhead block lands before selection: a farther cached open mouth
    // cannot pre-empt a nearer frame whose analysis is still arriving.
    let captured=try await FaceCoverage.await(target:target,itemID:item.id,range:blockStart..<blockEnd,
      measurementProject:m,store:store,leasing:queue,changes:changes,timeout:leaseTimeoutForChecks ?? .seconds(20),
      isCancelled:{ Task.isCancelled })
    let look=try await search(captured)
    guard let look else { throw noOpenMouth }
    let payload=WhitenTeethMapping.payloads(look,.current)
    try Effect(name:"Teeth",payload:.colorWheels(payload.wheels)).validate()
    try Effect(name:"Teeth",payload:.hueSatCurves(payload.hueSat)).validate()
    return payload
  }
  /// Narrow test bridge to the same internal primitive; no alternate waiter.
  @MainActor public static func coverageForChecks(target: FaceTarget,itemID: UUID,range: Range<Time>,
    measurementProject: Project,store: FaceStore?,leasing: FaceDemandLeasing,
    changes: FaceDataChangeSource,timeout: Duration,isCancelled: @Sendable () -> Bool) async throws -> FaceResources {
    try await FaceCoverage.await(target:target,itemID:itemID,range:range,measurementProject:measurementProject,
      store:store,leasing:leasing,changes:changes,timeout:timeout,isCancelled:isCancelled)
  }
  private static func sample(item: TimelineItem,target: FaceTarget,frame: FaceFrame,project: Project) async throws -> TeethSamples {
    let input=try await KeySourceProbe.originalInput(project:project,itemID:item.id,at:frame.time)
    var landmarks=frame.landmarks
    if frame.leftEyeGate < 1 { landmarks.leftEye=[];landmarks.leftPupil=[] }
    if frame.rightEyeGate < 1 { landmarks.rightEye=[];landmarks.rightPupil=[] }
    let points=landmarks.innerLips+landmarks.outerLips+landmarks.leftEye+landmarks.rightEye
    guard let x0=points.map(\.x).min(),let x1=points.map(\.x).max(),
      let y0=points.map(\.y).min(),let y1=points.map(\.y).max(),frame.box.count == 4 else { throw noOpenMouth }
    let face=CGRect(x:frame.box[0],y:frame.box[1],width:frame.box[2],height:frame.box[3])
    let rect=CGRect(x:floor(x0)-1,y:floor(y0)-1,width:ceil(x1)-floor(x0)+3,height:ceil(y1)-floor(y0)+3)
      .intersection(face).intersection(CGRect(origin:.zero,size:input.plane)).integral
    guard !rect.isNull,rect.width > 0,rect.height > 0 else { throw noOpenMouth }
    let ciRect=CGRect(x:rect.minX,y:input.plane.height-rect.maxY,width:rect.width,height:rect.height)
    let codes=input.profile.isLog ? input.image : (input.image.matchedFromWorkingSpace(to:input.engine.colorSpace) ?? input.image)
    let rgb=try KeySourceProbe.readRGBTopLeft(codes.cropped(to:ciRect),engine:input.engine)
    // Analysis is exact camera conversion, independent of the creative stack.
    let exact=[Effect(name:"Analysis",payload:.conversion(.ebExactV1))]
    var pixels=[TeethSamples.Pixel]();pixels.reserveCapacity(rgb.count/3)
    let width=Int(rect.width)
    let boxes=[landmarks.outerLips,landmarks.leftEye,landmarks.rightEye].compactMap { points -> CGRect? in
      guard let x0=points.map(\.x).min(),let x1=points.map(\.x).max(),let y0=points.map(\.y).min(),let y1=points.map(\.y).max() else { return nil }
      return CGRect(x:x0,y:y0,width:x1-x0,height:y1-y0)
    }
    for i in 0..<(rgb.count/3) {
      let x=Int(rect.minX)+i%width,y=Int(rect.minY)+i/width
      // Only mouth and eye boxes enter the CPU sample set.
      guard boxes.contains(where: { Double(x) >= $0.minX && Double(x) <= $0.maxX && Double(y) >= $0.minY && Double(y) <= $0.maxY }) else { continue }
      let code=ColorMath.RGB(Double(rgb[i*3]),Double(rgb[i*3+1]),Double(rgb[i*3+2]))
      let analysis=try ColorPipeline.referenceDetailed(code,effects:input.profile.isLog ? exact : [],profile:input.profile,resources:input.resources).rgb
      let entry: ColorMath.RGB
      if input.profile.isLog {
        let before=try ColorPipeline.referenceKeySource(code,effects:ColorDomains.expanded(item.effects,looks:project.looks),before:0,profile:input.profile,resources:input.resources)
        entry=ColorMath.map(before.rgb,ColorMath.wheelEncode)
      } else { entry=analysis }
      pixels.append(.init(x:x,y:y,analysis:analysis,entry:entry))
    }
    let polygon=FaceRegions.teethMeasurementOutline(frame)
    return .init(pixels:pixels,landmarks:landmarks,teeth:polygon,time:frame.time)
  }
}

extension TeethLookPlanner {
  @_spi(Checks) @MainActor public static var measurementForChecks: ((Time,CGRect,Double,TeethBitmap,[Bool]) -> Void)?
  private static var acceptFadeForChecks: Bool {ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_TEETH_PLAN_FADE"] == "1"}
  /// Normal FCP route (TEETH-FCP F1): ONE face/eye read of the frame under the playhead (else the next few frames
  /// that show teeth and eye whites), measured on Final Cut's mask of that same frame. The face-height scale is saved
  /// with the look. No whole-clip face read and no wait on any block. Legacy route: `look` unchanged.
  /// The picture entering the new row at `time` and Final Cut's mask of it. Needs no face, so ColorPlan starts it
  /// alongside the target's face read.
  public struct Entry: @unchecked Sendable { let input: KeySourceProbe.OriginalInput,display: CIImage,model: TeethBitmap?,time: Time }
  @MainActor public static func entry(item: TimelineItem,time: Time,project: Project,faces: FaceResources) async throws -> Entry {
    var clock=CFAbsoluteTimeGetCurrent()
    func stage(_ name: String) { let now=CFAbsoluteTimeGetCurrent();TeethTracker.timingForChecks?("plan "+name,now-clock);clock=now }
    let input=try await KeySourceProbe.originalInput(project:project,itemID:item.id,at:time)
    stage("decode")
    let position=ColorEdits.resolvedIndex(ColorEdits.defaultPlacement(for:"whiten_teeth",effects:item.effects),item:item,project:project)
    let expanded=ColorDomains.expanded(Array(item.effects.prefix(position)),looks:project.looks)
    let picture=try ColorPipeline.apply(expanded,profile:input.profile,to:input.image,unmanaged:input.profile.isLog,resources:input.resources,colorSpace:input.engine.colorSpace,at:time,plane:input.plane,faces:FaceFrameContext(itemID:item.id,at:time,resources:faces))
    let display=picture.matchedFromWorkingSpace(to:input.engine.colorSpace) ?? picture
    stage("entry picture")
    let model=try await Task.detached(priority:.userInitiated,operation:{ try FinalCutTeeth.mask(entry:display) }).value
    stage("mask")
    return Entry(input:input,display:display,model:model,time:time)
  }
  @MainActor public static func measuredLook(item: TimelineItem,target: FaceTarget,time: Time,project: Project,faces: FaceResources,prepared: Entry?=nil) async throws -> (look: TeethLookK,faceHeight: Double?) {
    guard FinalCutTeeth.available else { return (try await look(item:item,target:target,time:time,project:project,faces:faces),nil) }
    guard let bounds=try? MotionTime.contentBounds(of:item),bounds.lowerBound < bounds.upperBound else {throw noOpenMouth}
    guard let key=FacePrerequisites.frameKey(item:item,project:project),case .asset(let clip)=item.content,
      let asset=project.assets.first(where:{$0.id == clip.assetID}) else {throw incomplete}
    var candidates=[Time]()
    if bounds.contains(time) {
      candidates=[time]
      for k in 1...6 { if let t=FaceTime.time(MotionTime.seconds(time)+0.5*Double(k)),t < bounds.upperBound { candidates.append(t) } }
    }
    // Keep today's successful plans unchanged. Only after the local window fails,
    // search the visible source span, nearest to the requested content time first.
    // Three seconds spreads the expensive original-picture/model reads across a
    // talking clip without doing a whole-clip face analysis.
    var spread=[Time]()
    let rate=asset.frameRate ?? project.settings.frameRate
    let step=try Time(3)
    var at=bounds.lowerBound
    while at < bounds.upperBound {
      if !candidates.contains(at) {spread.append(at)}
      at=try at+step
    }
    let last=max(bounds.lowerBound,try bounds.upperBound-rate.frame)
    if !candidates.contains(last),!spread.contains(last) {spread.append(last)}
    spread.sort {
      let a=abs(MotionTime.seconds($0,minus:time)),b=abs(MotionTime.seconds($1,minus:time))
      return a == b ? $0 < $1 : a < b
    }
    // SELFTEST: the old three-second-only search, for TT-SEARCH-C1's fail-first.
    if ProcessInfo.processInfo.processName != "ebcheck" || ProcessInfo.processInfo.environment["EB_FAULT_TEETH_SEARCH"] != "window" {candidates += spread}
    for t in candidates {
      try Task.checkCancellation()
      let ready: Entry
      if let prepared,prepared.time == t { ready=prepared } else { ready=try await entry(item:item,time:t,project:project,faces:faces) }
      guard let sample=try await finalCutSample(ready,target:target,asset:asset,key:key) else {continue}
      // SELFTEST HOOK: WT-PLAN (ebcheck only): eye whites unusable on the first frame / on every frame.
      if ProcessInfo.processInfo.processName == "ebcheck",let fault=ProcessInfo.processInfo.environment["EB_FAULT_TEETH_PLAN_EYES"],fault == "all" || (fault == "first" && t == candidates[0]) {continue}
      let began=CFAbsoluteTimeGetCurrent()
      let measured=try? await Task.detached(priority:.userInitiated) {
        try TeethLookMath.measure(sample.image,hard:sample.hard,landmarks:sample.landmarks,faceHeight:sample.height)
      }.value
      TeethTracker.timingForChecks?("plan measure",CFAbsoluteTimeGetCurrent()-began)
      try Task.checkCancellation()
      if let k=measured {
        measurementForChecks?(t,sample.box,1,sample.bitmap,sample.hard)
        // The new row's first render of this frame reuses this exact mask (no second prediction).
        FinalCutTeeth.seed(item:item,project:project,target:target,look:k,time:t,bitmap:sample.bitmap)
        return (k,sample.height)
      }
    }
    throw noOpenMouth
  }
  @MainActor private static func finalCutSample(_ ready: Entry,target: FaceTarget,asset: Asset,key: FaceFrameKey) async throws -> (image: TeethLookMath.Image,hard: [Bool],landmarks: FaceLandmarks,height: Double,box: CGRect,bitmap: TeethBitmap)? {
    var clock=CFAbsoluteTimeGetCurrent()
    func stage(_ name: String) { let now=CFAbsoluteTimeGetCurrent();TeethTracker.timingForChecks?("plan "+name,now-clock);clock=now }
    let input=ready.input,display=ready.display,sourceTime=input.sourceTime
    // The target resolution just read this exact frame: reuse that one face read (no second decode + Vision).
    let row: FaceAnalyzedFrame
    if let last=FaceTargeting.lastRead,last.media == .of(asset),abs(MotionTime.seconds(last.row.time,minus:sourceTime)) <= MotionTime.seconds(last.row.duration)/2 { row=last.row }
    else {
      row=try await Task.detached(priority:.userInitiated) {
        let analyzer=try await FaceAnalyzer(asset:asset,key:key);return try analyzer.singleFrame(at:sourceTime)
      }.value
    }
    stage("face read")
    let seed=target.seeds.first
    let found=row.faces.map(\.frame).filter { $0.box.count == 4 }
    guard let frame=found.max(by:{ a,b in
      if let seed { return FaceIdentity.iou(a.box,seed.box) < FaceIdentity.iou(b.box,seed.box) }
      return a.box[2]*a.box[3] < b.box[2]*b.box[3]
    }) else { return nil }
    // Final Cut's mask of this same entry picture (the one the row will render with).
    guard let model=ready.model else { return nil }
    let bitmap=FinalCutTeeth.placed(model,size:input.plane)
    let points=frame.landmarks.leftEye+frame.landmarks.rightEye+TeethTracker.fence(frame)
    let left=min(bitmap.x,points.map(\.x).min() ?? bitmap.x),right=max(bitmap.x+Double(bitmap.width)*bitmap.scale,points.map(\.x).max() ?? bitmap.x)
    let top=min(bitmap.y,points.map(\.y).min() ?? bitmap.y),bottom=max(bitmap.y+Double(bitmap.height)*(bitmap.yScale ?? bitmap.scale),points.map(\.y).max() ?? bitmap.y)
    let planeRect=CGRect(x:left,y:top,width:right-left,height:bottom-top).insetBy(dx:-1,dy:-1).integral.intersection(CGRect(origin:.zero,size:input.plane))
    guard !planeRect.isNull,planeRect.width > 0,planeRect.height > 0 else { return nil }
    let ciRect=planeRect.applying(MaskGeometry.ciTransform(plane:input.plane))
    let width=Int(planeRect.width),height=Int(planeRect.height)
    // One readback (same context, same values as the strip reader).
    var block=[SIMD4<Float>](repeating:.zero,count:width*height)
    block.withUnsafeMutableBytes { input.engine.context.render(display,toBitmap:$0.baseAddress!,rowBytes:width*16,bounds:ciRect,format:.RGBAf,colorSpace:nil) }
    let pixels=block.map {p in SIMD3<Double>(Double((p.x*255).rounded())/255,Double((p.y*255).rounded())/255,Double((p.z*255).rounded())/255)}
    let hard=(0..<(width*height)).map { i in bitmap.sample(x:planeRect.minX+Double(i%width)+0.5,y:planeRect.minY+Double(i/width)+0.5) >= 0.5 }
    guard hard.contains(true) else { return nil }
    stage("readback")
    var landmarks=frame.landmarks
    func shift(_ p: [FacePoint]) -> [FacePoint] {p.map {.init(x:$0.x-planeRect.minX,y:$0.y-planeRect.minY)}}
    landmarks.leftEye=shift(landmarks.leftEye);landmarks.leftPupil=shift(landmarks.leftPupil)
    landmarks.rightEye=shift(landmarks.rightEye);landmarks.rightPupil=shift(landmarks.rightPupil)
    return (.init(width:width,height:height,pixels:pixels),hard,landmarks,FaceRegions.height(frame),planeRect,model)
  }
  /// NEW E+ planner entry for the ColorPlan hook. Existing projects keep their rows.
  @MainActor public static func look(item: TimelineItem,target: FaceTarget,time: Time,project: Project,faces: FaceResources) async throws -> TeethLookK {
    guard let bounds=try? MotionTime.contentBounds(of:item),time >= bounds.lowerBound,time < bounds.upperBound else {throw EditError.invalid("time_outside_item")}
    var trial=try Editor(project)
    // A private teeth-mask identity row demands the same record without needing an unmeasured K.
    var identity=Effect(name:"Teeth measurement",payload:.colorWheels(WheelsParams()))
    identity.masks=MaskSet(masks:[EffectMask(name:"Teeth",shape:.face(.init(region:.teeth,target:target)))])
    try trial.apply(.addEffect([item.id],identity,at:.bottom))
    let measurement=trial.project
    guard let base=FacePrerequisites.frameKey(item:item,project:measurement),let asset=project.assets.first(where:{FaceMediaKey.of($0) == target.media}) else {throw incomplete}
    let rate=asset.frameRate ?? project.settings.frameRate,index=MotionTime.frames(in:time,rate:rate)/300
    let lo=max(bounds.lowerBound,try rate.time(index*300)),hi=min(bounds.upperBound,try rate.time((index+1)*300))
    let queue=leasingForChecks ?? FaceAnalysisQueue.shared,changes:any FaceDataChangeSource=changesForChecks ?? FaceAnalysisQueue.shared,store=FaceStoreRegistry.current
    let captured=try await FaceCoverage.await(target:target,itemID:item.id,range:lo..<hi,measurementProject:measurement,store:store,leasing:queue,changes:changes,timeout:leaseTimeoutForChecks ?? .seconds(120),isCancelled:{Task.isCancelled})
    let teethKey=FaceAnalysisKey.teeth(.init(target:.init(frames:base,target:target)))
    if let reason=store?.snapshot(keys:[teethKey]).teethFailures[teethKey] {throw ColorCommandError("analysis_failed",reason)}
    let records=store?.snapshot(keys:[.target(.init(frames:base,target:target))]).faces[.target(.init(frames:base,target:target))] ?? [:]
    let candidates=records.keys.filter {$0 >= bounds.lowerBound && $0 < bounds.upperBound && abs(MotionTime.seconds($0,minus:time)) <= 120}.sorted {
      let a=abs(MotionTime.seconds($0,minus:time)),b=abs(MotionTime.seconds($1,minus:time));return a == b ? $0 < $1 : a < b
    }
    for at in candidates {
      guard case .found(let frame)=captured.faceFrame(itemID:item.id,target:target,at:at),(frame.teeth?.gain == 1 || (acceptFadeForChecks && (frame.teeth?.gain ?? 0) > 0)),!frame.provisional,frame.faceGate == 1,frame.leftEyeGate == 1 || frame.rightEyeGate == 1 else {continue}
      let sample=try await lookSample(item:item,target:target,frame:frame,project:project,faces:captured)
      let measured=try? await Task.detached(priority:.userInitiated) {
        try TeethLookMath.measure(sample.image,hard:sample.hard,landmarks:sample.landmarks,faceHeight:sample.height)
      }.value
      try Task.checkCancellation()
      if let k=measured {
        if let bitmap=frame.teeth?.bitmap {measurementForChecks?(frame.time,sample.box,frame.teeth?.gain ?? 0,bitmap,sample.hard)}
        return k
      }
    }
    throw noOpenMouth
  }
  private static func lookSample(item: TimelineItem,target: FaceTarget,frame: FaceFrame,project: Project,faces: FaceResources) async throws -> (image: TeethLookMath.Image,hard: [Bool],landmarks: FaceLandmarks,height: Double,box: CGRect) {
    guard let bitmap=frame.teeth?.bitmap,frame.teeth?.gain == 1 || (acceptFadeForChecks && (frame.teeth?.gain ?? 0) > 0) else {throw noOpenMouth}
    let input=try await KeySourceProbe.originalInput(project:project,itemID:item.id,at:frame.time)
    let position=ColorEdits.resolvedIndex(ColorEdits.defaultPlacement(for:"whiten_teeth",effects:item.effects),item:item,project:project)
    let expanded=ColorDomains.expanded(Array(item.effects.prefix(position)),looks:project.looks)
    let picture=try ColorPipeline.apply(expanded,profile:input.profile,to:input.image,unmanaged:input.profile.isLog,resources:input.resources,colorSpace:input.engine.colorSpace,at:frame.time,plane:input.plane,faces:FaceFrameContext(itemID:item.id,at:frame.time,resources:faces))
    let display=picture.matchedFromWorkingSpace(to:input.engine.colorSpace) ?? picture
    let points=frame.landmarks.leftEye+frame.landmarks.rightEye+TeethTracker.fence(frame)
    let left=min(bitmap.x,points.map(\.x).min() ?? bitmap.x),right=max(bitmap.x+Double(bitmap.width)*bitmap.scale,points.map(\.x).max() ?? bitmap.x)
    let top=min(bitmap.y,points.map(\.y).min() ?? bitmap.y),bottom=max(bitmap.y+Double(bitmap.height)*bitmap.scale,points.map(\.y).max() ?? bitmap.y)
    let planeRect=CGRect(x:left,y:top,width:right-left,height:bottom-top).insetBy(dx:-1,dy:-1).integral.intersection(CGRect(origin:.zero,size:input.plane))
    let ciRect=planeRect.applying(MaskGeometry.ciTransform(plane:input.plane))
    let rgb=try KeySourceProbe.readRGBTopLeft(display.cropped(to:ciRect),engine:input.engine),width=Int(planeRect.width),height=Int(planeRect.height)
    let pixels=stride(from:0,to:rgb.count,by:3).map {i in SIMD3<Double>(Double((rgb[i]*255).rounded())/255,Double((rgb[i+1]*255).rounded())/255,Double((rgb[i+2]*255).rounded())/255)}
    // Measure the exact mask used by the picture stage, including its final
    // lip-fence clamp. The stored bitmap alone still has a filtered edge.
    let mask=try FaceMaskKernel.raster(.init(region:.teeth,target:target),frame:frame,extent:CGRect(origin:.zero,size:input.plane))
    let samples=try KeySourceProbe.readRGBTopLeft(mask.cropped(to:ciRect),engine:input.engine),gain=frame.teeth!.gain
    let hard=(0..<(width*height)).map {samples[$0*3]/Float(gain) >= 0.5}
    var landmarks=frame.landmarks
    func shift(_ p: [FacePoint]) -> [FacePoint] {p.map {.init(x:$0.x-planeRect.minX,y:$0.y-planeRect.minY)}}
    landmarks.leftEye=frame.leftEyeGate == 1 ? shift(landmarks.leftEye) : [];landmarks.leftPupil=shift(landmarks.leftPupil)
    landmarks.rightEye=frame.rightEyeGate == 1 ? shift(landmarks.rightEye) : [];landmarks.rightPupil=shift(landmarks.rightPupil)
    return (.init(width:width,height:height,pixels:pixels),hard,landmarks,FaceRegions.height(frame),planeRect)
  }
}
