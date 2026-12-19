import CoreGraphics
import CoreImage
import Foundation
public struct MatteRegionSummary: Equatable, Sendable {
  public let alphaMean: Double?, residualPct: Double?, holePct: Double?
  public let greenExcessMedianBefore: Double?, greenExcessMedianAfter: Double?
  public let validity: [String: String]
  public init(alphaMean: Double?, residualPct: Double?, holePct: Double?, greenExcessMedianBefore: Double?, greenExcessMedianAfter: Double?, validity: [String: String] = [:]) {
    self.alphaMean=alphaMean;self.residualPct=residualPct;self.holePct=holePct
    self.greenExcessMedianBefore=greenExcessMedianBefore;self.greenExcessMedianAfter=greenExcessMedianAfter;self.validity=validity
  }
}
public struct MatteSummary: Equatable, Sendable {
  public let transparentPct: Double?, opaquePct: Double?, mixedPct: Double?
  public let boundaryPx: Double?, meanEdgeWidthPx: Double?
  public let regions: [String: MatteRegionSummary]
  public let key: [Double]?
  public let source: String, media: String
  public let validity: [String: String]
  public init(transparentPct: Double?, opaquePct: Double?, mixedPct: Double?, boundaryPx: Double?, meanEdgeWidthPx: Double?, regions: [String: MatteRegionSummary], key: [Double]?, source: String = "render", media: String = "original", validity: [String: String] = [:]) {
    self.transparentPct=transparentPct;self.opaquePct=opaquePct;self.mixedPct=mixedPct;self.boundaryPx=boundaryPx;self.meanEdgeWidthPx=meanEdgeWidthPx
    self.regions=regions;self.key=key;self.source=source;self.media=media;self.validity=validity
  }
}
public enum MatteMetrics {
  private static let lock=NSLock()
  nonisolated(unsafe) private static var busy=false
  // One original, committed entry tap at a time. Never sample a transformed
  // canvas or the opaque background beneath the keyer.
  public static func measure(project: Project, itemID: UUID, effectID: UUID?, at: Time, regions: [String: CGRect]) async throws -> MatteSummary {
    guard lock.withLock({ if busy { return false };busy=true;return true }) else { throw ScopeMeasureError.busy }
    defer { lock.withLock { busy=false } }
    let sequence=try Editor.current(project)
    guard let tau=MotionTime.contentTime(of:itemID,at:at,in:sequence) else { throw EditError.invalid("time_outside_item") }
    let source=try await KeySourceProbe.originalInput(project:project,itemID:itemID,at:tau)
    return try autoreleasepool {
      var effects=source.item.effects
      if WO07Fault.value("measure_preview") != nil {
        KeyerKernel.acted("measure_preview")
        let snapshot=ColorPreviewStore.shared.snapshot()
        effects=effects.map { snapshot.effects[.init(itemID:itemID,effectID:$0.id)] ?? $0 }
      }
      guard let index=effects.firstIndex(where: { $0.enabled && (effectID == nil || $0.id == effectID) && ($0.payload.kind == "keyer" || $0.payload.kind == "matte") }) else { throw EditError.invalid("matte_measure_entry_missing") }
      let entry=effects[index]
      let input=try ColorPipeline.keySource(effects,before:index,profile:source.profile,to:source.image,unmanaged:source.unmanaged,
        resources:source.resources,colorSpace:source.engine.colorSpace,at:tau,spatialScale:1,plane:source.plane)
      let output: CIImage,key: [Double]?
      if case .keyer(let params)=entry.payload {
        output=try KeyerKernel.apply(input.image,keySource:input,effect:entry,contentTime:tau,spatialScale:1,plane:source.plane);key=params.key
      } else { output=try MaskKernel.apply(input.image,before:input.image,effect:entry,contentTime:tau,spatialScale:1,plane:source.plane);key=nil }
      let pixels=try KeySourceProbe.readTopLeft(output,engine:source.engine)
      let before=try KeySourceProbe.readTopLeft(KeyerKernel.linearSource(input),engine:source.engine)
      let after=try KeySourceProbe.readTopLeft(KeyerKernel.linearSource(.init(image:output,domain:input.domain)),engine:source.engine)
      return try summarize(alpha:pixels.map { Double($0.w) },before:before.map { SIMD3(Double($0.x),Double($0.y),Double($0.z)) },
        after:after.map { SIMD3(Double($0.x),Double($0.y),Double($0.z)) },width:Int(source.plane.width),height:Int(source.plane.height),regions:regions,key:key)
    }
  }
  /// Exact KC-02 definitions; also consumed by checks and the GPU/FCP watch
  /// reporter. Boundary counts include both pixels of every 4-neighbour crossing.
  public static func summarize(alpha: [Double],before: [ColorMath.RGB],after: [ColorMath.RGB],width: Int,height: Int,
    regions: [String:CGRect],key: [Double]?) throws -> MatteSummary {
    guard width > 0,height > 0,alpha.count == width*height,before.count == alpha.count,after.count == alpha.count,
      alpha.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }),before.allSatisfy({ p in (0..<3).allSatisfy { p[$0].isFinite } }),after.allSatisfy({ p in (0..<3).allSatisfy { p[$0].isFinite } }) else { throw EditError.invalid("matte_measure_invalid_pixels") }
    var transparent=0,opaque=0,boundary=0
    for y in 0..<height { for x in 0..<width {
      let i=y*width+x,a=alpha[i]
      if a <= 0.02 { transparent += 1 };if a >= 0.98 { opaque += 1 }
      let inside=a >= 0.5
      if (x>0 && (alpha[i-1]>=0.5) != inside) || (x+1<width && (alpha[i+1]>=0.5) != inside) ||
        (y>0 && (alpha[i-width]>=0.5) != inside) || (y+1<height && (alpha[i+width]>=0.5) != inside) { boundary += 1 }
    } }
    let count=alpha.count,mixed=count-transparent-opaque
    var summaries=[String:MatteRegionSummary]()
    for (name,rect) in regions {
      guard rect.origin.x.isFinite,rect.origin.y.isFinite,rect.width.isFinite,rect.height.isFinite,rect.width>0,rect.height>0 else {
        summaries[name]=MatteRegionSummary(alphaMean:nil,residualPct:nil,holePct:nil,greenExcessMedianBefore:nil,greenExcessMedianAfter:nil,validity:["region":"invalid_region"]);continue
      }
      var values=[Double](),greenBefore=[Double](),greenAfter=[Double](),residual=0,holes=0
      for y in 0..<height { for x in 0..<width {
        let center=CGPoint(x:(Double(x)+0.5)/Double(width),y:(Double(y)+0.5)/Double(height))
        if center.x >= rect.minX && center.x < rect.maxX && center.y >= rect.minY && center.y < rect.maxY {
          let i=y*width+x,a=alpha[i];values.append(a)
          if a > 0.02 { residual += 1 };if a < 0.98 { holes += 1 }
          greenBefore.append(max(0,before[i].y-max(before[i].x,before[i].z)))
          greenAfter.append(max(0,after[i].y-max(after[i].x,after[i].z)))
        }
      } }
      if values.isEmpty { summaries[name]=MatteRegionSummary(alphaMean:nil,residualPct:nil,holePct:nil,greenExcessMedianBefore:nil,greenExcessMedianAfter:nil,validity:["region":"empty_region"]);continue }
      func median(_ values: [Double]) -> Double { let v=values.sorted(),n=v.count;return n%2 == 1 ? v[n/2] : (v[n/2-1]+v[n/2])/2 }
      summaries[name]=MatteRegionSummary(alphaMean:values.reduce(0,+)/Double(values.count),residualPct:100*Double(residual)/Double(values.count),holePct:100*Double(holes)/Double(values.count),greenExcessMedianBefore:median(greenBefore),greenExcessMedianAfter:median(greenAfter))
    }
    return MatteSummary(transparentPct:100*Double(transparent)/Double(count),opaquePct:100*Double(opaque)/Double(count),mixedPct:100*Double(mixed)/Double(count),
      boundaryPx:Double(boundary),meanEdgeWidthPx:boundary>0 ? Double(mixed)/Double(boundary) : 0,regions:summaries,key:key)
  }
}
