import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

public struct DocumentBinding: Equatable, Sendable {
  public let generation: UInt64
  public let revision: UInt64
  public let sequencePath: [UUID]
  public init(generation: UInt64, revision: UInt64, sequencePath: [UUID]) {
    self.generation=generation;self.revision=revision;self.sequencePath=sequencePath
  }
  public func mismatch(live: DocumentBinding) -> String? {
    if generation != live.generation { return "generation" }
    if revision != live.revision { return "revision" }
    if sequencePath != live.sequencePath { return "sequencePath" }
    return nil
  }
}
public typealias KeySourceProbing = @MainActor (Project, UUID, Time, KeySourcePosition) async throws -> KeySourceFrame
public enum KeyMathSpace: Equatable, Sendable { case linear709, display709 }
/// Original source RGB, top-left origin. A sample owns one frame, then releases it.
public final class KeySourceFrame: Sendable {
  public let width: Int, height: Int
  public let rgb: [Float]
  public let itemID: UUID
  public let assetID: UUID?
  public let assetPath: String?
  public let mediaIdentity: MediaIdentity?
  public let inputProfile: InputProfile
  public let inputProfileOverride: InputProfile?
  public let sourceTime: Time
  public let space: KeyMathSpace
  public let content: ItemContent?
  private static let countLock=NSLock()
  nonisolated(unsafe) private static var live=0, peak=0
  private let counted: Bool
  public static var liveInstancesForChecks: Int { countLock.withLock { live } }
  public static var peakInstancesForChecks: Int { countLock.withLock { peak } }
  public static func resetPeakForChecks() { countLock.withLock { peak=live } }
  public init(width: Int, height: Int, rgb: [Float], itemID: UUID, assetID: UUID? = nil, assetPath: String? = nil,
    mediaIdentity: MediaIdentity? = nil, inputProfile: InputProfile, inputProfileOverride: InputProfile? = nil, sourceTime: Time, space: KeyMathSpace, content: ItemContent? = nil) {
    self.width=width;self.height=height;self.rgb=rgb;self.itemID=itemID;self.assetID=assetID;self.assetPath=assetPath
    self.mediaIdentity=mediaIdentity;self.inputProfile=inputProfile;self.inputProfileOverride=inputProfileOverride;self.sourceTime=sourceTime;self.space=space;self.content=content
    counted=URL(fileURLWithPath:CommandLine.arguments.first ?? "").lastPathComponent == "ebcheck"
    if counted { Self.countLock.withLock { Self.live += 1;Self.peak=max(Self.peak,Self.live) } }
  }
  deinit { if counted { Self.countLock.withLock { Self.live -= 1 } } }
}
public struct KeyUpstream: Equatable, Sendable {
  public let entryIndex: Int
  public let digest: String
  nonisolated(unsafe) public static var encodeFailureForChecks=false
  public init(entryIndex: Int, digest: String) { self.entryIndex=entryIndex;self.digest=digest }
  public static func of(_ item: TimelineItem, entryIndex: Int) throws -> KeyUpstream {
    if encodeFailureForChecks { throw EditError.invalid("check-only upstream encoding failure") }
    let n=max(0,min(item.effects.count,entryIndex)),encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
    let data=try encoder.encode(Array(item.effects[0..<n]))
    return KeyUpstream(entryIndex:n,digest:SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined())
  }
}
public struct KeySampleCapture: Equatable, Sendable {
  public let itemID: UUID
  public let assetID: UUID?
  public let assetPath: String?
  public let mediaIdentity: MediaIdentity?
  public let inputProfile: InputProfile
  public let inputProfileOverride: InputProfile?
  public let sourceTime: Time, timelineTime: Time
  public let key: [Double]?
  public let keyPicked: Bool
  public let content: ItemContent?
  public let upstream: KeyUpstream
  public init(itemID: UUID, assetID: UUID?, assetPath: String?, mediaIdentity: MediaIdentity?, inputProfile: InputProfile,
    inputProfileOverride: InputProfile?, sourceTime: Time, timelineTime: Time, key: [Double]?, keyPicked: Bool, content: ItemContent? = nil, upstream: KeyUpstream) {
    self.itemID=itemID;self.assetID=assetID;self.assetPath=assetPath;self.mediaIdentity=mediaIdentity;self.inputProfile=inputProfile
    self.inputProfileOverride=inputProfileOverride;self.sourceTime=sourceTime;self.timelineTime=timelineTime;self.key=key;self.keyPicked=keyPicked;self.content=content;self.upstream=upstream
  }
}
public struct KeySampleOutcome: Equatable, Sendable {
  public let itemID: UUID
  public let key: [Double]?
  public let message: String?
  public init(itemID: UUID, key: [Double]?, message: String? = nil) { self.itemID=itemID;self.key=key;self.message=message }
}
public struct KeySampleRequest: Sendable {
  public let intent: KeySampleIntent
  public let document: DocumentBinding
  public let source: HistorySource
  public let effectID: UUID?
  public let items: [KeySampleCapture]
  public let outcomes: [KeySampleOutcome]
  public init(intent: KeySampleIntent, document: DocumentBinding, source: HistorySource, effectID: UUID?, items: [KeySampleCapture], outcomes: [KeySampleOutcome] = []) {
    self.intent=intent;self.document=document;self.source=source;self.effectID=effectID;self.items=items;self.outcomes=outcomes
  }
}
public enum KeySampleBinding {
  public static func mismatch(_ r: KeySampleRequest, document live: DocumentBinding?, project: Project) -> String? {
    if let live,let mismatch=r.document.mismatch(live:live) { return mismatch }
    guard Set(r.items.map(\.itemID)) == r.intent.items else { return "itemIDs" }
    guard r.effectID == r.intent.effectID else { return "effectID" }
    guard let sequence=try? Editor.current(project) else { return "sequencePath" }
    for captured in r.items {
      guard let item=TimelineAccess.item(captured.itemID,in:sequence) else { return "itemID" }
      if case .asset(let clip)=item.content {
        guard clip.assetID == captured.assetID,let asset=project.assets.first(where: { $0.id == clip.assetID }) else { return "assetID" }
        if asset.path != captured.assetPath { return "assetPath" }
        if asset.identity != captured.mediaIdentity { return "MediaIdentity" }
        if asset.inputProfileOverride != captured.inputProfileOverride { return "inputProfile" }
      } else {
        guard captured.assetID == nil,captured.assetPath == nil,captured.mediaIdentity == nil,captured.content == item.content else { return "content" }
      }
      if item.effectiveInputProfile(in:project) != captured.inputProfile { return "inputProfile" }
      if MotionTime.contentTime(of:item.id,at:captured.timelineTime,in:sequence) != captured.sourceTime { return "sourceTime" }
      if let effectID=r.effectID {
        guard let effect=item.effects.first(where: { $0.id == effectID }),case .keyer(let k)=effect.payload else { return "effectID" }
        if k.key != captured.key { return "key" }
        if k.keyPicked != captured.keyPicked { return "keyPicked" }
        if item.effects.firstIndex(where: { $0.id == effectID }) != captured.upstream.entryIndex { return "upstream" }
      }
      do { if try KeyUpstream.of(item,entryIndex:captured.upstream.entryIndex) != captured.upstream { return "upstream" } }
      catch { return "upstream" }
    }
    return nil
  }
}
public enum KeySampler {
  public static let noGreenMessage="No green screen found at the left and right edges of the frame. Click the green in the viewer."
  public static let neutralMessage="That spot has almost no color; click the green."
  private static func checked(_ frame: KeySourceFrame) throws {
    guard frame.width > 0, frame.height > 0, frame.width <= Int.max / frame.height / 3,
      frame.rgb.count == frame.width*frame.height*3,frame.rgb.allSatisfy(\.isFinite) else { throw EditError.invalid("invalid_key_source") }
  }
  private static func chroma(_ f: KeySourceFrame, x: Int, y: Int) -> (Double,Double) {
    let i=(y*f.width+x)*3,r=Double(f.rgb[i]),g=Double(f.rgb[i+1]),b=Double(f.rgb[i+2])
    let luminance=0.2126*r+0.7152*g+0.0722*b,denominator=max(luminance,0.01)
    return ((b-luminance)/denominator,(r-luminance)/denominator)
  }
  private static func median(_ values: [Double]) -> Double { values.sorted()[(values.count-1)/2] }
  public static func auto(_ frame: KeySourceFrame) throws -> [Double] {
    try checked(frame)
    let w=frame.width,h=frame.height,band=Int(floor(0.15*Double(w))),inset=Int(floor(0.05*Double(h))),step=max(1,w/1500)
    var u=[Double](),v=[Double](),samples=0
    for y in stride(from:0,to:h,by:step) where y >= inset && y < h-inset {
      for x in stride(from:0,to:w,by:step) where x < band || x >= w-band {
        samples += 1
        let n=chroma(frame,x:x,y:y),angle=atan2(n.1,n.0)*180/Double.pi
        let distance=abs((angle-225).truncatingRemainder(dividingBy:360))
        if hypot(n.0,n.1) >= 0.5 && min(distance,360-distance) <= 50 { u.append(n.0);v.append(n.1) }
      }
    }
    guard samples > 0,!u.isEmpty,Double(u.count) >= 0.02*Double(samples) else { throw EditError.invalid(noGreenMessage) }
    return [median(u),median(v)]
  }
  public static func pick(_ frame: KeySourceFrame, at point: CGPoint) throws -> [Double] {
    try checked(frame)
    guard point.x.isFinite,point.y.isFinite,point.x >= 0,point.y >= 0,point.x < Double(frame.width),point.y < Double(frame.height) else { throw EditError.invalid("out_of_bounds") }
    let radius=WO07Fault.value("pick3x3") == nil ? 2 : 1,cx=Int(floor(point.x)),cy=Int(floor(point.y))
    var u=[Double](),v=[Double]()
    for dy in -radius...radius { for dx in -radius...radius {
      let n=chroma(frame,x:max(0,min(frame.width-1,cx+dx)),y:max(0,min(frame.height-1,cy+dy)));u.append(n.0);v.append(n.1)
    } }
    let key=[median(u),median(v)]
    guard hypot(key[0],key[1]) >= 0.05 else { throw EditError.invalid(neutralMessage) }
    return key
  }
}
extension KeySampler {
  /// 12/11 (Chris): the greens inside a dragged box (source-plane pixels). Learns up to three keys that cover the box's
  /// range of greens: pixels are split by hue into thirds and each third gives a key at its mean hue and a LOW strength
  /// (20th percentile), since anything stronger along that hue keys out anyway. Pixels whose hue is more than 40
  /// degrees off the main key (hair, jacket, skin caught in the box) are ignored, so the box never teaches the keyer
  /// a colour that isn't green screen.
  public static func samples(_ frame: KeySourceFrame, in rect: CGRect, near main: [Double]) throws -> [[Double]] {
    try checked(frame)
    let box = rect.standardized.intersection(CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
    guard !box.isNull, box.width >= 1, box.height >= 1 else { throw EditError.invalid("out_of_bounds") }
    let mainAngle = atan2(main[1], main[0])
    let x0 = Int(box.minX), x1 = min(frame.width - 1, Int(box.maxX)), y0 = Int(box.minY), y1 = min(frame.height - 1, Int(box.maxY))
    let step = max(1, Int((Double((x1 - x0 + 1) * (y1 - y0 + 1)) / 40000).squareRoot()))
    var found: [(angle: Double, length: Double)] = []
    var y = y0
    while y <= y1 {
      var x = x0
      while x <= x1 {
        let n = chroma(frame, x: x, y: y), length = hypot(n.0, n.1)
        if length >= 0.05 {
          let angle = atan2(n.1, n.0)
          var off = abs(angle - mainAngle).truncatingRemainder(dividingBy: 2 * .pi); if off > .pi { off = 2 * .pi - off }
          if off <= 40 * .pi / 180 { found.append((mainAngle + (angle - mainAngle).remainder(dividingBy: 2 * .pi), length)) }
        }
        x += step
      }
      y += step
    }
    guard found.count >= 4 else { throw ColorCommandError("no_green","No green inside that box") }
    found.sort { $0.angle < $1.angle }
    var keys: [[Double]] = []
    let groups = found.count >= 30 ? 3 : 1
    for g in 0..<groups {
      let part = found[(g * found.count / groups)..<((g + 1) * found.count / groups)]
      let angle = part.map(\.angle).reduce(0, +) / Double(part.count)
      let lengths = part.map(\.length).sorted()
      let length = max(0.05, lengths[Int(Double(lengths.count - 1) * 0.2)])
      let key = [cos(angle) * length, sin(angle) * length]
      // Skip a key that nearly repeats one already learned from this box.
      if !keys.contains(where: { hypot($0[0] - key[0], $0[1] - key[1]) < 0.02 }) { keys.append(key) }
    }
    return keys
  }
}
public enum KeySampling {
  @MainActor public static func plan(_ intent: KeySampleIntent, project: Project, document: DocumentBinding, source: HistorySource,
    probe: KeySourceProbing = KeySourceProbe.frame, playhead: Time? = nil) async throws -> (EditOperation, KeySampleRequest) {
    try KeyerValidation.requireEditableFormat(project)
    guard !intent.items.isEmpty else { throw ColorCommandError("unknown_item","Select an item to sample") }
    switch intent.purpose {
    case .add: guard intent.effectID == nil else { throw ColorCommandError("bad_request","Adding a keyer does not take an effect id") }
    case .resample,.pick,.addSamples: guard intent.effectID != nil,intent.placement == nil,intent.overrides.isEmpty else { throw ColorCommandError("bad_request","Resampling needs a keyer id and no placement or overrides") }
    }
    let sequence=try Editor.current(project)
    var pending: [(TimelineItem,Time,Time,KeyerParams?,Int)]=[]
    // Complete preflight for ALL targets before the first asynchronous probe.
    for id in intent.items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item=TimelineAccess.item(id,in:sequence) else { throw ColorCommandError("unknown_item",id.uuidString) }
      guard item.hasVideo(in:project) else { throw ColorCommandError("not_video","Sampling requires picture content") }
      guard let placement=MotionTime.placement(of:id,in:sequence) else { throw ColorCommandError("unknown_item",id.uuidString) }
      let t=intent.requestedTime ?? (playhead.flatMap { placement.contains($0) ? $0 : nil } ?? placement.visibleStart)
      guard let tau=MotionTime.contentTime(of:id,at:t,in:sequence) else { throw ColorCommandError("time_outside_item","Sample time is outside the item") }
      var current: KeyerParams?,index: Int
      if let effectID=intent.effectID {
        guard let n=item.effects.firstIndex(where: { $0.id == effectID }) else { throw ColorCommandError("unknown_effect",effectID.uuidString) }
        guard case .keyer(let p)=item.effects[n].payload else { throw ColorCommandError("not_a_keyer","Select a keyer") };current=p;index=n
      } else {
        index=ColorEdits.resolvedIndex(intent.placement ?? ColorEdits.defaultPlacement(for:"keyer",effects:item.effects),item:item,project:project)
        var effect=Effect(name:"Keyer",payload:.keyer(KeyerParams()))
        for path in intent.overrides.keys.sorted() { effect=try EffectPath.set(effect,path:path,value:intent.overrides[path]!) }
        _=try KeyerValidation.normalized(effect,plane:KeyerEdits.plane(item:item,project:project))
      }
      if case .addSamples(let rect)=intent.purpose {
        let size=KeyerEdits.plane(item:item,project:project)
        guard current?.key != nil else { throw ColorCommandError("no_key","Pick the main green first, then drag over the darker greens") }
        guard rect.width.isFinite,rect.height.isFinite,!rect.standardized.intersection(CGRect(origin:.zero,size:size)).isNull else { throw ColorCommandError("out_of_bounds","Box outside the picture") }
      }
      if case .pick(let point)=intent.purpose {
        let size=KeyerEdits.plane(item:item,project:project)
        guard point.x.isFinite,point.y.isFinite,point.x >= 0,point.y >= 0,point.x < size.width,point.y < size.height else { throw ColorCommandError("out_of_bounds","Pick outside source plane") }
      }
      pending.append((item,t,tau,current,index))
    }
    var captures=[KeySampleCapture](),outcomes=[KeySampleOutcome](),keys=[UUID:[Double]?](),added=[UUID:[[Double]]]()
    for (item,t,tau,current,index) in pending {
      let upstream=try KeyUpstream.of(item,entryIndex:index)
      // The frame never escapes this iteration; the next probe cannot overlap its lifetime.
      let frame=try await probe(project,item.id,tau,KeySourcePosition(entryIndex:index))
      let key: [Double]?,message: String?
      do {
        if case .addSamples(let rect)=intent.purpose, let main=current?.key {
          let learned=try KeySampler.samples(frame,in:rect,near:main);added[item.id]=learned;key=learned.first
        } else if case .pick(let point)=intent.purpose { key=try KeySampler.pick(frame,at:point) } else { key=try KeySampler.auto(frame) }
        message=nil
      } catch {
        guard intent.purpose == .add,String(describing:error).contains(KeySampler.noGreenMessage) else { throw error }
        key=nil;message=KeySampler.noGreenMessage
      }
      keys[item.id] = .some(key);outcomes.append(.init(itemID:item.id,key:key,message:message))
      captures.append(.init(itemID:frame.itemID,assetID:frame.assetID,assetPath:frame.assetPath,mediaIdentity:frame.mediaIdentity,
        inputProfile:frame.inputProfile,inputProfileOverride:frame.inputProfileOverride,sourceTime:frame.sourceTime,timelineTime:t,
        key:current?.key,keyPicked:current?.keyPicked ?? false,content:frame.assetID == nil ? (frame.content ?? item.content) : nil,upstream:upstream))
    }
    let operation: EditOperation
    switch intent.purpose {
    case .add: operation=try KeyerEdits.addKeyer(intent:intent,project:project,keys:keys)
    case .resample: operation=try KeyerEdits.setKey(items:intent.items,effectID:intent.effectID!,project:project,keys:keys,picked:false,undoName:intent.undoName)
    case .pick: operation=try KeyerEdits.setKey(items:intent.items,effectID:intent.effectID!,project:project,keys:keys,picked:true,undoName:intent.undoName)
    case .addSamples: operation=try KeyerEdits.addSamples(items:intent.items,effectID:intent.effectID!,project:project,keys:added,undoName:intent.undoName)
    }
    return (operation,KeySampleRequest(intent:intent,document:document,source:source,effectID:intent.effectID,items:captures,outcomes:outcomes))
  }
  public static func commitCheck(_ r: KeySampleRequest, live: DocumentBinding, project: Project) throws {
    if KeySampleBinding.mismatch(r,document:live,project:project) != nil { throw EditError.invalid("Sampling cancelled: the project changed.") }
  }
}

// Shared FIRST-statement preflight for every granted mask builder. Opening an offline
// project never calls this; only an attempted mask edit needs readable still media.
enum MaskMediaValidation {
  static func requireOnline(items: Set<UUID>, project: Project) throws {
    let sequence=try Editor.current(project)
    for id in items {
      guard let item=TimelineAccess.item(id,in:sequence),case .asset(let clip)=item.content,
        let asset=project.assets.first(where: { $0.id == clip.assetID }),asset.kind == .stillImage else { continue }
      let url=URL(fileURLWithPath:asset.path)
      let options=[kCGImageSourceShouldCache:false] as CFDictionary
      guard let source=CGImageSourceCreateWithURL(url as CFURL,options),
        let properties=CGImageSourceCopyPropertiesAtIndex(source,0,options) as? [CFString:Any],
        let width=properties[kCGImagePropertyPixelWidth] as? NSNumber,width.doubleValue > 0,
        let height=properties[kCGImagePropertyPixelHeight] as? NSNumber,height.doubleValue > 0,
        MediaImporter.displaySize(of:asset) != nil else {
        throw EditError.invalid("media_offline: \(URL(fileURLWithPath:asset.path).lastPathComponent) cannot be read")
      }
    }
  }
}
