import Foundation
import Dispatch
import Darwin
public struct LUTExportPlan: Sendable {
  public var item: TimelineItem
  public var project: Project
  public var size: Int
  public var included,leftOut,notActive,domains: [String]
  public var lossNote: String?
  public var bypass: Set<UUID>
  public var inputDomain, outputDomain: LUTDomain
  public var resources: RenderResources
  public var nodes: [ColorMath.RGB]
  public var evaluationSeconds: Double
  public init(item: TimelineItem,project: Project,size: Int,included: [String]=[],leftOut: [String]=[],notActive: [String]=[],domains: [String]=[],bypass: Set<UUID>=[],lossNote: String?=nil,inputDomain: LUTDomain = .rec709,outputDomain: LUTDomain = .rec709,resources: RenderResources = .empty,nodes: [ColorMath.RGB]=[],evaluationSeconds: Double=0) {
    self.item=item;self.project=project;self.size=size;self.included=included;self.leftOut=leftOut;self.notActive=notActive;self.domains=domains;self.bypass=bypass;self.lossNote=lossNote
    self.inputDomain=inputDomain;self.outputDomain=outputDomain;self.resources=resources;self.nodes=nodes;self.evaluationSeconds=evaluationSeconds
  }
}
public enum LUTExport {
  // Measured on P1000444 5/20/60s, every fourth native pixel, F82 PACE-M:
  // build-WO09-L3a/measurements/LX-C4-f82-draft.json, stackSHA 0711970816ff8067.
  public static let paceBenchmark=[0.008276458507888322,0.06218814424541941,0.002665057628169689,0.02403620593442879]
  public static func defaultName(_ name: String) -> String { name.isEmpty ? "My Look 1" : name }
  // SELFTEST HOOKS: nil/zero in production, applied only at the named boundary.
  public nonisolated(unsafe) static var perNodeDelayForChecks=0.0
  public nonisolated(unsafe) static var headerRewriteForChecks: (@Sendable (String) -> String)?
  public static func plan(item: TimelineItem,project: Project,size: Int) throws -> LUTExportPlan {
    guard size == 33 || size == 65 else { throw ColorCommandError("out_of_bounds","Choose a 33- or 65-point LUT") }
    let profile=item.effectiveInputProfile(in:project)
    guard profile != .unknown else { throw ColorCommandError("unsupported_profile","Choose a known input colour profile before saving this look") }
    let input: LUTDomain=profile == .vLog ? .vLog : (profile == .appleLog ? .appleLog : .rec709)
    let effects=ColorDomains.expanded(item.effects,looks:project.looks)
    let boundary=ColorDomains.boundary(effects,profile:profile,looks:[])
    // Resolve only this clip's active acceptable tables. The original list and
    // boundary above stay intact for evaluation and explanation.
    var resourceProject=project,resourceItem=item
    resourceItem.effects=effects.filter { effect in
      guard effect.enabled else { return false }
      if case .customLUT(let reference)=effect.payload {
        guard reference.enabled,ColorPipeline.accepts(reference,profile:profile) else { return false }
        do { try reference.validate() } catch { return false }
        guard let known=LUTStore.reference(digest:reference.digest,project:project,package:nil) else { return false }
        return known.inputDomain == reference.inputDomain && known.outputDomain == reference.outputDomain
      }
      return true
    }
    resourceProject.root.items=[resourceItem];resourceProject.looks=[]
    let resources=try KeySourceProbe.resources(resourceProject)
    var result=LUTExportPlan(item:item,project:project,size:size,inputDomain:input,outputDomain:boundary == nil ? input : .rec709,resources:resources)
    var lossy=[String]()
    for (index,effect) in effects.enumerated() {
      let label=effect.name.isEmpty ? effect.payload.kind : effect.name
      let domain=ColorDomains.domain(at:index,in:effects,profile:profile,looks:[]).rawValue
      result.domains.append("\(label): \(domain)")
      var inactive = !effect.enabled
      switch effect.payload {
      case .look:inactive=true
      case .conversion:inactive = inactive || index != boundary
      case .customLUT(let reference):
        inactive = inactive || !reference.enabled || !ColorPipeline.accepts(reference,profile:profile)
        inactive = inactive || resources.cubes[reference.digest] == nil
        do { try reference.validate() } catch { inactive=true }
        if let cube=resources.cubes[reference.digest] {
          inactive = inactive || (cube.inputDomain != nil && cube.inputDomain != reference.inputDomain) || (cube.outputDomain != nil && cube.outputDomain != reference.outputDomain)
        }
        if profile.isLog,reference.inputDomain.profile.isLog,reference.outputDomain == .rec709,index != boundary { inactive=true }
      default:break
      }
      if inactive {
        result.notActive.append("\(label) (not active)");result.bypass.insert(effect.id);continue
      }
      if index == boundary {
        result.included.append(label + ((effect.masks?.masks.contains { $0.enabled } ?? false) ? " (masks ignored, as in your picture)" : ""))
        continue
      }
      let masked=effect.masks?.masks.contains { $0.enabled } ?? false
      if masked {
        result.leftOut.append("\(label) (mask; left out)");result.bypass.insert(effect.id);continue
      }
      switch effect.payload {
      case .colorWheels,.hueSatCurves,.colorCurves,.customLUT,.matchColor:
        result.included.append(label)
        switch effect.payload {
        case .hueSatCurves,.colorCurves:lossy.append(label)
        case .customLUT(let ref) where !ref.inputDomain.profile.isLog:lossy.append(label)
        default:break
        }
      default:
        result.leftOut.append("\(label) (\(masked ? "mask" : "spatial or deferred tool"); left out)")
        result.bypass.insert(effect.id)
      }
    }
    guard !result.included.isEmpty else { throw ColorCommandError("nothing_global","This look has no active global colour tools to save") }
    let lattice=Lattice(count:size*size*size)
    let delay=perNodeDelayForChecks
    let bypass=result.bypass
    let evaluate: @Sendable (Int) -> Void = { node in
      do {
        let n=Double(size-1)
        let code=ColorMath.RGB(Double(node%size)/n,Double((node/size)%size)/n,Double(node/(size*size))/n)
        lattice.buffer[node]=try ColorPipeline.referenceDetailed(code,effects:effects,profile:profile,resources:resources,bypass:bypass).rgb
      } catch { lattice.failed(error) }
      if delay > 0 {
        let until=ProcessInfo.processInfo.systemUptime+delay
        while ProcessInfo.processInfo.systemUptime < until {}
      }
    }
    let start=ProcessInfo.processInfo.systemUptime
    if delay > 0 { for node in 0..<lattice.buffer.count { evaluate(node) } }
    else {
      let workers=min(8,ProcessInfo.processInfo.activeProcessorCount),count=lattice.buffer.count
      DispatchQueue.concurrentPerform(iterations:workers) { worker in
        for node in (worker*count/workers)..<((worker+1)*count/workers) { evaluate(node) }
      }
    }
    result.evaluationSeconds=ProcessInfo.processInfo.systemUptime-start
    if let error=lattice.error { throw error }
    result.nodes=Array(lattice.buffer)
    if !lossy.isEmpty {
      let cube=try write(plan:result,name:defaultName(item.name),resources:resources)
      var state: UInt64=0x090920261010,errors=[Double]()
      func next() -> Double { state=state &* 6364136223846793005 &+ 1442695040888963407;return Double(state >> 11)/9007199254740992 }
      for _ in 0..<4096 {
        let code=ColorMath.RGB(next(),next(),next())
        let direct=try ColorPipeline.referenceDetailed(code,effects:effects,profile:profile,resources:resources,bypass:result.bypass).rgb
        let delta=cube.sample(code)-direct
        errors.append(max(abs(delta.x),max(abs(delta.y),abs(delta.z)))*1023)
      }
      errors.sort()
      let mean=errors.reduce(0,+)/Double(errors.count),p=Double(errors.count-1)*0.99,i=Int(p)
      let p99=errors[i]+(errors[min(i+1,errors.count-1)]-errors[i])*(p-Double(i))
      result.lossNote="Close, not exact: with \(lossy.joined(separator:", ")) in this look, the \(size)-point LUT is off by about \(number(mean))/1023 on average (\(number(p99))/1023 on the worst 1 %) across a spread of colours. On a V-Log test look we measured \(number(paceBenchmark[0]*1023)) / \(number(paceBenchmark[1]*1023)) at 33 points and \(number(paceBenchmark[2]*1023)) / \(number(paceBenchmark[3]*1023)) at 65."
    }
    return result
  }
  private static func number(_ value: Double) -> String { String(format:"%.9f",locale:Locale(identifier:"en_US_POSIX"),value) }
  public static func write(plan: LUTExportPlan,name: String,resources: RenderResources) throws -> CubeLUT {
    guard plan.size >= 2,plan.nodes.count == plan.size*plan.size*plan.size,
      plan.nodes.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else {
      throw ColorCommandError("invalid_lattice","This LUT has no complete evaluated colour table")
    }
    // Name text cannot introduce a cube directive or a second comment line.
    func line(_ s: String) -> String { s.components(separatedBy:.newlines).joined(separator:" ").replacingOccurrences(of:"\"",with:"'").replacingOccurrences(of:"#",with:"") }
    var names=["TITLE \"\(line(defaultName(name)))\"","# Clip: \(line(plan.item.name))"]
    names += plan.included.map { "# Included: \(line($0))" }
    names += plan.leftOut.map { "# Left out: \(line($0))" }
    names += plan.notActive.map { "# Not active: \(line($0))" }
    let domains=["# Input: \(plan.inputDomain.title)","# Output: \(plan.outputDomain.title)"]
    for i in names.indices {
      let parsed=CubeLUT.headerDomains(domains+[names[i]])
      if parsed.0 != plan.inputDomain || parsed.1 != plan.outputDomain {
        if let rewrite=headerRewriteForChecks { names[i]=rewrite(names[i]) }
        else {
          names[i]=names[i].replacingOccurrences(of:"->",with:"▸").replacingOccurrences(of:"→",with:"▸")
          names[i]=names[i].replacingOccurrences(of:"(?i)\\bto\\b",with:"▸",options:.regularExpression)
        }
      }
    }
    let parsed=CubeLUT.headerDomains(domains+names)
    guard parsed.0 == plan.inputDomain,parsed.1 == plan.outputDomain else {
      throw ColorCommandError("ambiguous_lut_domains","The LUT name conflicts with its input or output colour space; choose another name")
    }
    let date=ISO8601DateFormatter().string(from:Date()).prefix(10)
    let text=(names+domains+["# Date: \(date)","# Build: Edit Better WO09","LUT_3D_SIZE \(plan.size)","DOMAIN_MIN 0 0 0","DOMAIN_MAX 1 1 1"]).joined(separator:"\n")+"\n"
    var bytes=Data(text.utf8);bytes.reserveCapacity(bytes.count+plan.nodes.count*36)
    guard let locale=newlocale(LC_NUMERIC_MASK,"C",nil) else { throw ColorCommandError("lut_serialization","POSIX number formatting unavailable") }
    let previous=uselocale(locale)
    defer { uselocale(previous);freelocale(locale) }
    var row=[CChar](repeating:0,count:512)
    for v in plan.nodes {
      let count=row.withUnsafeMutableBufferPointer { buffer in
        withVaList([v.x,v.y,v.z]) { vsnprintf(buffer.baseAddress!,buffer.count,"%.6f %.6f %.6f\n",$0) }
      }
      guard count > 0,count < row.count else { throw ColorCommandError("lut_serialization","A colour value could not be written to the LUT") }
      row.withUnsafeBytes { bytes.append(contentsOf:$0.prefix(Int(count))) }
    }
    let cube=try CubeLUT(bytes:bytes)
    guard cube.inputDomain == plan.inputDomain,cube.outputDomain == plan.outputDomain else {
      throw ColorCommandError("ambiguous_lut_domains","The LUT name conflicts with its input or output colour space; choose another name")
    }
    return cube
  }
  private final class Lattice: @unchecked Sendable {
    let buffer: UnsafeMutableBufferPointer<ColorMath.RGB>
    private let lock=NSLock()
    private(set) var error: Error?
    init(count: Int) { buffer = .allocate(capacity:count);buffer.initialize(repeating:.zero) }
    func failed(_ error: Error) { lock.withLock { if self.error == nil { self.error=error } } }
    deinit { buffer.deinitialize();buffer.deallocate() }
  }
}
