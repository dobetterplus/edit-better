import Foundation
import CoreGraphics
import CoreImage
import CoreMedia

/// Four extra soft channels from the SAME prediction as teeth. Crops retain every nonzero alpha.
public struct FinalCutLayers: Codable, Equatable, Sendable {
  public var skin,eyes,person,clothing: TeethBitmap?
  public init(skin: TeethBitmap?,eyes: TeethBitmap?,person: TeethBitmap?,clothing: TeethBitmap?) {
    self.skin=skin;self.eyes=eyes;self.person=person;self.clothing=clothing
  }
  public func bitmap(_ region: FaceRegionKind) -> TeethBitmap? {
    switch region {
    case .skin,.allSkin:return skin
    case .eyes,.leftEye,.rightEye:return eyes
    case .person,.foreground,.background:return person
    case .clothing:return clothing
    case .teeth,.face:return nil
    }
  }
}
public struct FinalCutLayerRecord: Codable, Equatable, Sendable {
  public var index: Int
  public var time,duration: Time
  // Keep resident read-ahead records compressed too: whole-frame masks must not retain
  // four uncompressed 1024x768 buffers for every frame of a 30-minute clip.
  private var payload: Data
  public var failure: String?
  public var layers: FinalCutLayers { get throws {
    if let failure {throw TeethReadError.prediction(failure)}
    return try PropertyListDecoder().decode(FinalCutLayers.self,from:(payload as NSData).decompressed(using:.lzfse) as Data)
  }}
  public init(index: Int,time: Time,duration: Time,layers: FinalCutLayers) throws {
    self.index=index;self.time=time;self.duration=duration;self.failure=nil
    let e=PropertyListEncoder();e.outputFormat = .binary
    payload=try (e.encode(layers) as NSData).compressed(using:.lzfse) as Data
  }
  public init(index: Int,time: Time,duration: Time,failure: String) {
    self.index=index;self.time=time;self.duration=duration;self.failure=failure;self.payload=Data()
  }
}

public struct FacePoint: Codable, Hashable, Sendable {
  public var x, y: Double
  public init(x: Double,y: Double) { self.x=x; self.y=y }
  public var cgPoint: CGPoint { CGPoint(x:x,y:y) }
}
public struct FaceLandmarks: Codable, Equatable, Sendable {
  public var faceContour, leftEye, rightEye, leftEyebrow, rightEyebrow, nose, noseCrest, medianLine, outerLips, innerLips, leftPupil, rightPupil: [FacePoint]
  public init(faceContour: [FacePoint]=[],leftEye: [FacePoint]=[],rightEye: [FacePoint]=[],leftEyebrow: [FacePoint]=[],rightEyebrow: [FacePoint]=[],nose: [FacePoint]=[],noseCrest: [FacePoint]=[],medianLine: [FacePoint]=[],outerLips: [FacePoint]=[],innerLips: [FacePoint]=[],leftPupil: [FacePoint]=[],rightPupil: [FacePoint]=[]) {
    self.faceContour=faceContour;self.leftEye=leftEye;self.rightEye=rightEye;self.leftEyebrow=leftEyebrow;self.rightEyebrow=rightEyebrow;self.nose=nose;self.noseCrest=noseCrest;self.medianLine=medianLine;self.outerLips=outerLips;self.innerLips=innerLips;self.leftPupil=leftPupil;self.rightPupil=rightPupil
  }
  public func scaled(x: Double,y: Double) -> FaceLandmarks {
    func scale(_ a: [FacePoint]) -> [FacePoint] { a.map { .init(x:$0.x*x,y:$0.y*y) } }
    return .init(faceContour:scale(faceContour),leftEye:scale(leftEye),rightEye:scale(rightEye),leftEyebrow:scale(leftEyebrow),rightEyebrow:scale(rightEyebrow),nose:scale(nose),noseCrest:scale(noseCrest),medianLine:scale(medianLine),outerLips:scale(outerLips),innerLips:scale(innerLips),leftPupil:scale(leftPupil),rightPupil:scale(rightPupil))
  }
}
public struct FaceFrame: Codable, Equatable, Sendable {
  public var time: Time
  public var box: [Double]
  public var landmarks: FaceLandmarks
  public var roll, yaw: Double
  public var pitch: Double?
  public var confidence, faceGate, mouthGate, leftEyeGate, rightEyeGate, teethY: Double
  public var skinLow, skinHigh: [Double]
  public var provisional: Bool
  public var teethYMeasured: Bool = false
  public var teeth: TeethMaskFrame? = nil
  enum CodingKeys: String, CodingKey { case time,box,landmarks,roll,yaw,pitch,confidence,faceGate,mouthGate,leftEyeGate,rightEyeGate,teethY,skinLow,skinHigh,provisional,teethYMeasured }
  public init(time: Time,box: [Double],landmarks: FaceLandmarks,roll: Double=0,yaw: Double=0,pitch: Double?=nil,confidence: Double=1,faceGate: Double=1,mouthGate: Double=1,leftEyeGate: Double=1,rightEyeGate: Double=1,teethY: Double=0.55,skinLow: [Double]=[],skinHigh: [Double]=[],provisional: Bool=false) {
    self.time=time;self.box=box;self.landmarks=landmarks;self.roll=roll;self.yaw=yaw;self.pitch=pitch;self.confidence=confidence;self.faceGate=faceGate;self.mouthGate=mouthGate;self.leftEyeGate=leftEyeGate;self.rightEyeGate=rightEyeGate;self.teethY=teethY;self.skinLow=skinLow;self.skinHigh=skinHigh;self.provisional=provisional
  }
  public func scaled(x: Double,y: Double) -> FaceFrame {
    guard x != 1 || y != 1 else {return self}
    var f=self;f.landmarks=landmarks.scaled(x:x,y:y)
    if box.count == 4 { f.box=[box[0]*x,box[1]*y,box[2]*x,box[3]*y] }
    if var t=f.teeth,var bitmap=t.bitmap { bitmap.x*=x;bitmap.y*=y;bitmap.yScale=(bitmap.yScale ?? bitmap.scale)*y;bitmap.scale*=x;t.bitmap=bitmap;f.teeth=t }
    return f
  }
}
public enum FaceMissingReason: String, Codable, Hashable, Sendable {
  case notDetected="not_detected", notConfirmed="not_confirmed", otherMedia="other_media", pastCut="past_cut", ambiguous, failed
}
public enum FaceLookup: Equatable, Sendable, Codable { case found(FaceFrame), missing(String), uncovered }
public struct HandFrame: Codable, Equatable, Sendable {
  public var time: Time
  public var hulls: [[FacePoint]]
  public init(time: Time,hulls: [[FacePoint]]) { self.time=time;self.hulls=hulls }
}
public enum HandLookup: Equatable, Sendable { case found(HandFrame), uncovered }
public enum SpotState: String, Codable, Sendable { case tracked, predicted, held, forced, hidden }
public enum SpotHiddenReason: String, Codable, Sendable { case missing, yaw, outsideFace, hand, lipsEyes }
public struct SpotTrackHeader: Codable, Equatable, Sendable {
  public var offset: SIMD2<Double>?
  public var referenceRotation, referenceHf: Double
  public init(offset: SIMD2<Double>?=nil,referenceRotation: Double,referenceHf: Double) {
    self.offset=offset;self.referenceRotation=referenceRotation;self.referenceHf=referenceHf
  }
}
public struct SpotTrackFrame: Codable, Equatable, Sendable {
  public var time: Time
  public var x, y, radius, angle, velocityX, velocityY, gate: Double
  public var state: SpotState { didSet { if state != .hidden { hiddenReason=nil } } }
  public var hiddenReason: SpotHiddenReason? { didSet { if state != .hidden { hiddenReason=nil } } }
  public init(time: Time,x: Double,y: Double,radius: Double,angle: Double=0,velocityX: Double=0,velocityY: Double=0,gate: Double=1,state: SpotState = .tracked,hiddenReason: SpotHiddenReason?=nil) {
    self.time=time;self.x=x;self.y=y;self.radius=radius;self.angle=angle;self.velocityX=velocityX;self.velocityY=velocityY;self.gate=gate;self.state=state
    self.hiddenReason=state == .hidden ? hiddenReason : nil
  }
  enum CodingKeys: String, CodingKey { case time,x,y,radius,angle,velocityX,velocityY,gate,state,hiddenReason }
  public init(from decoder: Decoder) throws {
    let c=try decoder.container(keyedBy:CodingKeys.self)
    self.init(time:try c.decode(Time.self,forKey:.time),x:try c.decode(Double.self,forKey:.x),y:try c.decode(Double.self,forKey:.y),radius:try c.decode(Double.self,forKey:.radius),angle:try c.decode(Double.self,forKey:.angle),velocityX:try c.decode(Double.self,forKey:.velocityX),velocityY:try c.decode(Double.self,forKey:.velocityY),gate:try c.decode(Double.self,forKey:.gate),state:try c.decode(SpotState.self,forKey:.state))
    let reason=try c.decodeIfPresent(SpotHiddenReason.self,forKey:.hiddenReason)
    guard state == .hidden || reason == nil else { throw DecodingError.dataCorruptedError(forKey:.hiddenReason,in:c,debugDescription:"Only hidden spot frames carry a reason") }
    hiddenReason=reason
  }
}
public struct SpotTrack: Codable, Equatable, Sendable {
  public var frames: [SpotTrackFrame]
  public var header: SpotTrackHeader?
  public init(frames: [SpotTrackFrame],header: SpotTrackHeader?=nil) { self.frames=frames;self.header=header }
}
public enum SpotLookup: Equatable, Sendable { case found(SpotTrackFrame,header: SpotTrackHeader? = nil), missing(String), uncovered }
public enum FaceAnalysisStatus: Equatable, Sendable { case queued, running(Double), skimming, noneFound, done, failed(String) }
public struct FaceRange: Codable, Hashable, Sendable {
  public var start, end: Time
  public init(start: Time,end: Time) { self.start=start;self.end=end }
  public func contains(_ t: Time) -> Bool { t >= start && t < end }
}
public struct FaceGap: Equatable, Sendable {
  public var itemID: UUID
  public var key: FaceAnalysisKey?
  public var range: FaceRange
  public var reason: String
  public init(itemID: UUID,key: FaceAnalysisKey?=nil,range: FaceRange,reason: String) { self.itemID=itemID;self.key=key;self.range=range;self.reason=reason }
}
public struct FaceFrameKey: Codable, Hashable, Sendable {
  public var media: FaceMediaKey
  public var profile: InputProfile
  public var conversionID, conversionRevision, analysisFilter, analysisVersion: String
  // Compatibility label for diagnostic callers. Computed so synthesized Codable,
  // equality and hashing (including nested layer digests) cannot include the OS.
  // Old records decode normally: Codable ignores their obsolete osBuild field.
  public var osBuild: String { get { ProcessInfo.processInfo.operatingSystemVersionString } set {} }
  public var analysisWidth, rectangleRevision, landmarkRevision: Int
  public init(media: FaceMediaKey,profile: InputProfile,conversionID: String="eb_exact_v1",conversionRevision: String="1",analysisFilter: String="Lanczos",analysisVersion: String="1",osBuild: String=ProcessInfo.processInfo.operatingSystemVersionString,analysisWidth: Int=1920,rectangleRevision: Int=3,landmarkRevision: Int=3) {
    self.media=media;self.profile=profile;self.conversionID=conversionID;self.conversionRevision=conversionRevision;self.analysisFilter=analysisFilter;self.analysisVersion=analysisVersion;self.analysisWidth=analysisWidth;self.rectangleRevision=rectangleRevision;self.landmarkRevision=landmarkRevision
  }
  public var digest: String { FaceCanonical.digest(self) }
}
public struct FaceTargetKey: Codable, Hashable, Sendable {
  public var frames: FaceFrameKey
  public var seedDigest, smoothingVersion: String
  public var media: FaceMediaKey { frames.media }
  public init(frames: FaceFrameKey,target: FaceTarget,smoothingVersion: String="3") { self.frames=frames;self.seedDigest=FaceCanonical.digest(target.seeds);self.smoothingVersion=smoothingVersion }
}
public struct FaceHandKey: Codable, Hashable, Sendable {
  public var frames: FaceFrameKey
  public var media: FaceMediaKey { frames.media }
  public init(frames: FaceFrameKey) { self.frames=frames }
}
public struct FaceSpotKey: Codable, Hashable, Sendable {
  public var target: FaceTargetKey
  public var recipeDigest, trackerVersion: String
  public var media: FaceMediaKey { target.media }
  public init(target: FaceTargetKey,spot: HealSpot,trackerVersion: String=BlemishTracker.trackerVersion) {
    self.target=target;self.trackerVersion=trackerVersion
    struct Recipe: Encodable { var reference: SpotAnchor;var corrections: [SpotAnchor];var radius: Double;var method: String? }
    self.recipeDigest=FaceCanonical.digest(Recipe(reference:spot.reference,corrections:spot.corrections,radius:spot.radius,method:spot.method))
  }
}
public struct FaceTeethKey: Codable, Hashable, Sendable {
  public var target: FaceTargetKey
  public var modelDigest, trackerVersion: String
  /// Normal FCP route (version 6) only: identity of the picture entering Whiten Teeth. Absent (never
  /// encoded) on legacy keys, so version-4/5 records keep their directories and digests.
  public var inputDigest: String? = nil
  public var media: FaceMediaKey { target.media }
  public init(target: FaceTargetKey,modelDigest: String=TeethModels.modelDigest,trackerVersion: String=TeethTracker.trackerVersion) {
    self.target=target;self.modelDigest=modelDigest;self.trackerVersion=trackerVersion
  }
  /// The version-6 key: Final Cut's model fed the whole picture entering Whiten Teeth.
  public static func finalCut(target: FaceTargetKey,inputDigest: String) -> FaceTeethKey {
    var k=FaceTeethKey(target:target,modelDigest:"anst_large_v29",trackerVersion:FinalCutTeeth.readerVersion);k.inputDigest=inputDigest;return k
  }
  /// Reuses the cache envelope and source-frame clock, with an independent namespace and payload.
  public static func finalCutLayers(target: FaceTargetKey,inputDigest: String) -> FaceTeethKey {
    var k=FaceTeethKey(target:target,modelDigest:"anst_large_v29",trackerVersion:"fcp-layers-1");k.inputDigest=inputDigest;return k
  }
  public var isFinalCutLayers: Bool { trackerVersion == "fcp-layers-1" && inputDigest != nil }
  public var isFinalCut: Bool { trackerVersion == FinalCutTeeth.readerVersion && inputDigest != nil }
}
/// What the read-ahead needs to rebuild the picture entering Whiten Teeth (never part of a durable key).
public struct TeethEntryRecipe: Equatable, Sendable {
  public var effects: [Effect]
  public var profile: InputProfile
  public init(effects: [Effect],profile: InputProfile) { self.effects=effects;self.profile=profile }
}
public enum FaceAnalysisKey: Codable, Hashable, Sendable {
  case frames(FaceFrameKey), target(FaceTargetKey), hands(FaceHandKey), spot(FaceSpotKey), teeth(FaceTeethKey)
  public var media: FaceMediaKey { switch self { case .frames(let k):k.media;case .target(let k):k.media;case .hands(let k):k.media;case .spot(let k):k.media;case .teeth(let k):k.media } }
  /// Installed Auto Mask reads its own missing frame at render time. Legacy
  /// face/spot/teeth analysis still must finish before a committed export.
  public var requiresExportRead: Bool {
    if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_EXPFACE_WAIT"] == "1" {return true}
    if case .teeth(let key)=self,FinalCutTeeth.available,key.isFinalCut || key.isFinalCutLayers {return false}
    return true
  }
}
public struct FaceDataChange: Sendable, Equatable {
  public var generation: UInt64
  public var key: FaceAnalysisKey
  public var sourceRanges: [ClosedRange<Time>]
  public var failure: String? = nil
  public init(generation: UInt64,key: FaceAnalysisKey,sourceRanges: [ClosedRange<Time>],failure: String? = nil) { self.generation=generation;self.key=key;self.sourceRanges=sourceRanges;self.failure=failure }
}
public struct FaceStoreSnapshot: Sendable {
  public var generation: UInt64
  public var faces: [FaceAnalysisKey:[Time:FaceLookup]]
  public var hands: [FaceAnalysisKey:[Time:HandFrame]]
  public var spots: [FaceAnalysisKey:[Time:SpotLookup]]
  public var teeth: [FaceAnalysisKey:[Time:TeethRecord]]
  public var teethFailures: [FaceAnalysisKey:String]
  public var layers: [FaceAnalysisKey:[Time:FinalCutLayerRecord]]
  public var coverage: [FaceAnalysisKey:[FaceRange]]
  public init(generation: UInt64=0,faces: [FaceAnalysisKey:[Time:FaceLookup]]=[:],hands: [FaceAnalysisKey:[Time:HandFrame]]=[:],spots: [FaceAnalysisKey:[Time:SpotLookup]]=[:],teeth: [FaceAnalysisKey:[Time:TeethRecord]]=[:],teethFailures: [FaceAnalysisKey:String]=[:],coverage: [FaceAnalysisKey:[FaceRange]]=[:],layers: [FaceAnalysisKey:[Time:FinalCutLayerRecord]]=[:]) {
    self.generation=generation;self.faces=faces;self.hands=hands;self.spots=spots;self.teeth=teeth;self.teethFailures=teethFailures;self.coverage=coverage;self.layers=layers
  }
}
public protocol FaceStore: AnyObject, Sendable {
  var faceDataGeneration: UInt64 { get }
  func snapshot(keys: Set<FaceAnalysisKey>) -> FaceStoreSnapshot
}
public final class InMemoryFaceStore: FaceStore, @unchecked Sendable {
  private let lock=NSLock()
  private var records=FaceStoreSnapshot()
  public init() {}
  public var faceDataGeneration: UInt64 { lock.withLock { records.generation } }
  public func snapshot(keys: Set<FaceAnalysisKey>) -> FaceStoreSnapshot {
    lock.withLock { .init(generation:records.generation,faces:records.faces.filter { keys.contains($0.key) },hands:records.hands.filter { keys.contains($0.key) },spots:records.spots.filter { keys.contains($0.key) },teeth:records.teeth.filter { keys.contains($0.key) },teethFailures:records.teethFailures.filter {keys.contains($0.key)},coverage:records.coverage.filter { keys.contains($0.key) },layers:records.layers.filter { keys.contains($0.key) }) }
  }
  public func put(_ lookup: FaceLookup,key: FaceTargetKey,at: Time) {
    lock.withLock {
      let k=FaceAnalysisKey.target(key)
      guard records.faces[k]?[at] == nil else { return }
      if case .uncovered=lookup { return }
      records.faces[k,default:[:]][at]=lookup;records.generation &+= 1
    }
  }
  public func put(_ frame: HandFrame,key: FaceHandKey) {
    lock.withLock { let k=FaceAnalysisKey.hands(key);guard records.hands[k]?[frame.time] == nil else { return };records.hands[k,default:[:]][frame.time]=frame;records.generation &+= 1 }
  }
  public func put(_ lookup: SpotLookup,key: FaceSpotKey,at: Time) {
    lock.withLock { let k=FaceAnalysisKey.spot(key);guard records.spots[k]?[at] == nil else { return };if case .uncovered=lookup { return };records.spots[k,default:[:]][at]=lookup;records.generation &+= 1 }
  }
  public func put(_ record: TeethRecord,key: FaceTeethKey) {
    lock.withLock { let k=FaceAnalysisKey.teeth(key);guard records.teeth[k]?[record.time] == nil else { return };records.teeth[k,default:[:]][record.time]=record;records.generation &+= 1 }
  }
  public func put(_ record: FinalCutLayerRecord,key: FaceTeethKey) {
    lock.withLock { let k=FaceAnalysisKey.teeth(key);guard records.layers[k]?[record.time] == nil else {return};records.layers[k,default:[:]][record.time]=record;records.generation &+= 1 }
  }
  public func cover(_ key: FaceAnalysisKey,range: FaceRange) {
    lock.withLock { guard range.end > range.start,!records.coverage[key,default:[]].contains(range) else { return };records.coverage[key,default:[]].append(range);records.generation &+= 1 }
  }
}
public struct FaceDemand: Equatable, Sendable {
  public var key: FaceAnalysisKey
  public var ranges: [FaceRange]
  // Decode inputs and recipes travel with a demand, never in the durable cache key.
  public var asset: Asset?
  public var target: FaceTarget?
  public var spot: HealSpot?
  public var teethEntry: TeethEntryRecipe?
  public init(key: FaceAnalysisKey,ranges: [FaceRange],asset: Asset?=nil,target: FaceTarget?=nil,spot: HealSpot?=nil,teethEntry: TeethEntryRecipe?=nil) { self.key=key;self.ranges=ranges;self.asset=asset;self.target=target;self.spot=spot;self.teethEntry=teethEntry }
}
public enum FaceDemandConsumer: Hashable, Sendable { case document, export, service }
public final class FaceDemandLease: @unchecked Sendable {
  public let id: UUID
  private let lock=NSLock()
  private var ended=false
  private let replaceBody: @Sendable ([FaceDemand]) -> Void
  private let releaseBody: @Sendable () -> Void
  public init(id: UUID=UUID(),replace: @escaping @Sendable ([FaceDemand]) -> Void={ _ in },release: @escaping @Sendable () -> Void={}) { self.id=id;self.replaceBody=replace;self.releaseBody=release }
  public func replace(demands: [FaceDemand]) { lock.withLock { if !ended { replaceBody(demands) } } }
  public func release() { lock.withLock { guard !ended else { return };ended=true;releaseBody() } }
  deinit { release() }
}
public protocol FaceDemandLeasing: AnyObject {
  func lease(consumer: FaceDemandConsumer,demands: [FaceDemand]) -> FaceDemandLease
  func prioritize(media: FaceMediaKey?,at: Time)
}
@MainActor public protocol FaceDataChangeSource: AnyObject {
  func subscribe(_ f: @escaping @MainActor ([FaceDataChange]) -> Void) -> UUID
  func unsubscribe(_ id: UUID)
}
public enum FaceStoreRegistry {
  private static let lock=NSLock()
  private nonisolated(unsafe) static var store: (any FaceStore)?
  public static var current: (any FaceStore)? {
    get { lock.withLock { store } }
    set { lock.withLock { store=newValue }; RenderInputs.changed() }
  }
}
public enum FacePrerequisites {
  public static func items(_ project: Project) -> [TimelineItem] {
    var result=[TimelineItem]()
    func visit(_ item: TimelineItem) {
      result.append(item)
      switch item.content { case .compound(let s),.storyline(let s):s.items.forEach(visit);default:break }
      item.connected.forEach { visit($0.item) }
    }
    project.root.items.forEach(visit);return result
  }
  public static func targets(_ item: TimelineItem) -> [FaceTarget] {
    var result=[FaceTarget]()
    func append(_ t: FaceTarget) { if !result.contains(t) { result.append(t) } }
    for effect in item.effects where effect.enabled {
      switch effect.payload { case .heal(let p):append(p.target);case .skinSmooth(let p):append(p.target);case .whitenTeeth(let p):append(p.target);case .matchColor(let p):if let t=p.sourceTarget,p.region == .face { append(t) };default:break }
      for mask in effect.masks?.masks ?? [] where mask.enabled { if case .face(let p)=mask.shape { append(p.target) } }
    }
    return result
  }
  /// Whiten Teeth rows read through Final Cut's model (normal route): no face analysis, no face target demand.
  public static func finalCutTeeth(_ item: TimelineItem,target: FaceTarget) -> Bool {
    FinalCutTeeth.available && item.effects.contains { e in
      if case .whitenTeeth(let p)=e.payload { return e.enabled && p.target == target };return false
    }
  }
  /// Targets that still need face points. Model-only masks, Smooth Skin and Whiten Teeth do not.
  public static func faceTargets(_ item: TimelineItem) -> [FaceTarget] {
    targets(item).filter {target in
      item.effects.contains {effect in
        guard effect.enabled else {return false}
        switch effect.payload {
        case .heal(let p):if p.target == target {return true}
        case .skinSmooth(let p):if p.target == target && !FinalCutTeeth.available {return true}
        case .whitenTeeth(let p):if p.target == target && !FinalCutTeeth.available {return true}
        case .matchColor(let p):if p.sourceTarget == target && p.region == .face {return true}
        default:break
        }
        return effect.masks?.masks.contains {m in
          guard m.enabled,case .face(let p)=m.shape,p.target == target else {return false}
          return p.region.needsFacePoints || (!FinalCutTeeth.available && !p.region.modelOnly)
        } == true
      }
    }
  }
  /// The version-6 key + recipe for an item's Whiten Teeth row, from the committed (expanded) list.
  public static func finalCutTeethDemand(item: TimelineItem,project: Project,target: FaceTarget) -> (FaceTeethKey,TeethEntryRecipe)? {
    guard finalCutTeeth(item,target:target),let base=frameKey(item:item,project:project) else { return nil }
    let effects=ColorDomains.expanded(item.effects,looks:project.looks)
    guard let index=effects.firstIndex(where:{ e in if case .whitenTeeth(let p)=e.payload { return e.enabled && p.target == target };return false }),
      let digest=FinalCutTeeth.inputDigest(effects,profile:item.effectiveInputProfile(in:project)) else { return nil }
    return (.finalCut(target:.init(frames:base,target:target),inputDigest:digest),.init(effects:Array(effects[...index]),profile:item.effectiveInputProfile(in:project)))
  }
  public static func needsTeeth(_ item: TimelineItem,target: FaceTarget) -> Bool {
    item.effects.contains { effect in
      guard effect.enabled else {return false}
      if case .whitenTeeth(let p)=effect.payload {return p.target == target}
      return (effect.masks?.masks.contains { mask in
        guard mask.enabled,case .face(let p)=mask.shape else { return false };return p.region == .teeth && p.target == target
      } ?? false)
    }
  }
  public static func frameKey(item: TimelineItem,project: Project) -> FaceFrameKey? {
    guard case .asset(let clip)=item.content,let asset=project.assets.first(where: { $0.id == clip.assetID }) else { return nil }
    let profile=item.effectiveInputProfile(in:project)
    return .init(media:.of(asset),profile:profile,conversionID:profile.isLog ? "eb_exact_v1" : "managed")
  }
  public static func ranges(for item: TimelineItem,project: Project) -> [FaceDemand] {
    guard let base=frameKey(item:item,project:project),let asset=project.assets.first(where: { FaceMediaKey.of($0) == base.media }),let bounds=try? MotionTime.contentBounds(of: item) else { return [] }
    let fps=asset.frameRate ?? project.settings.frameRate
    let margin=(try? fps.time(60)) ?? .zero
    let one=(try? Time(1)) ?? .zero
    let start=bounds.lowerBound,end=bounds.upperBound
    let visible=FaceRange(start:max(.zero,(try? start-one) ?? start),end:min(asset.duration,(try? end+one) ?? end))
    var demands=[FaceDemand]()
    func add(_ key: FaceAnalysisKey,_ ranges: [FaceRange],target: FaceTarget?=nil,spot: HealSpot?=nil) { demands.append(.init(key:key,ranges:merged(ranges),asset:asset,target:target,spot:spot)) }
    if FinalCutTeeth.available {
      let effects=ColorDomains.expanded(item.effects,looks:project.looks)
      let needsLayers=effects.contains {e in
        guard e.enabled else {return false}
        switch e.payload {case .skinSmooth:return true;default:break}
        return e.masks?.masks.contains {m in m.enabled && {if case .face(let p)=m.shape {return p.region.usesAutoMask};return false}()} == true
      }
      if needsLayers {
        let recipe=FinalCutAutoMask.recipe(effects:effects,profile:item.effectiveInputProfile(in:project))
        let key=FinalCutAutoMask.key(frames:base,inputDigest:recipe.digest)
        add(.teeth(key),[.init(start:start,end:end)],target:targets(item).first)
        demands[demands.count-1].teethEntry = .init(effects:recipe.effects,profile:item.effectiveInputProfile(in:project))
      }
    }
    for target in targets(item) where target.media == base.media {
      // Normal route: the whole mapped content bounds, read straight from the picture entering Whiten Teeth.
      guard let (teethKey,recipe)=finalCutTeethDemand(item:item,project:project,target:target) else { continue }
      add(.teeth(teethKey),[.init(start:start,end:end)],target:target)
      demands[demands.count-1].teethEntry=recipe
    }
    for target in faceTargets(item) {
      guard target.media == base.media,let earliest=target.seeds.first?.time else { continue }
      // Full continuity from the seed, aligned L2 blocks and both smoothing margins, regardless of trims/blades.
      let blockSeconds=Double(300)*Double(fps.denominator)/Double(fps.numerator)
      let lo=floor(MotionTime.seconds(visible.start)/blockSeconds)*blockSeconds
      let hi=ceil(MotionTime.seconds(visible.end)/blockSeconds)*blockSeconds
      let a=FaceTime.time(lo) ?? visible.start,b=FaceTime.time(hi) ?? visible.end
      let continuity=FaceRange(start:max(.zero,(try? min(a,earliest)-margin) ?? earliest),end:min(asset.duration,(try? max(b,earliest)+margin) ?? b))
      let seeds=target.seeds.map { FaceRange(start:$0.time,end:min(asset.duration,(try? $0.time+fps.frame) ?? $0.time)) }
      add(.frames(base),[continuity]+seeds);let targetKey=FaceTargetKey(frames:base,target:target)
      add(.target(targetKey),[visible]+seeds,target:target)
      // Legacy reader: teeth-region face masks, or Whiten Teeth when Final Cut's model is missing/changed.
      let teethMasks=item.effects.contains { e in e.enabled && (e.masks?.masks.contains { m in if m.enabled,case .face(let p)=m.shape { return p.region == .teeth && p.target == target };return false } ?? false) }
      if needsTeeth(item,target:target) && (teethMasks || !finalCutTeeth(item,target:target)) {
        // Teeth demand follows mapped content bounds. The face visibility
        // probe's extra second must not pull another source block into it.
        let ta=FaceTime.time(floor(MotionTime.seconds(start)/blockSeconds)*blockSeconds) ?? start
        let tb=FaceTime.time(ceil(MotionTime.seconds(end)/blockSeconds)*blockSeconds) ?? end
        let reading=FaceRange(start:max(.zero,(try? ta-margin) ?? ta),end:min(asset.duration,(try? tb+margin) ?? tb))
        var teethKey=FaceTeethKey(target:targetKey)
        // Check-only planted key leak: a creative LUT must never select a new reader record.
        if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_TEETH_KEY_LUT"] == "1" {
          let luts=item.effects.filter {switch $0.payload {case .customLUT,.conversion:return true;default:return false}}
          if !luts.isEmpty {teethKey.target.seedDigest += "-LUT-"+FaceCanonical.digest(luts)}
        }
        add(.teeth(teethKey),[reading],target:target)
        add(.target(targetKey),[reading],target:target);add(.frames(base),[reading])
      }
      for effect in item.effects where effect.enabled {
        guard case .heal(let heal)=effect.payload,heal.target == target else { continue }
        var trackingRanges=[visible]
        for spot in heal.spots where spot.enabled {
          let anchors=[spot.reference]+spot.corrections
          let forcedStart=anchors.map(\.time).min() ?? start
          let forcedEnd=anchors.map(\.time).max() ?? end
          let tracking=FaceRange(start:max(.zero,(try? min(forcedStart,visible.start)-margin) ?? forcedStart),end:min(asset.duration,(try? max(forcedEnd,visible.end)+margin) ?? forcedEnd))
          trackingRanges.append(tracking)
          add(.spot(.init(target:targetKey,spot:spot)),[tracking],target:target,spot:spot)
        }
        // Lean fix 11/29: the hand pass (a second full 6K read of the clip) only when the hand check is switched on.
        if BlemishTracker.handCheck { add(.hands(.init(frames:base)),trackingRanges) }
        add(.frames(base),trackingRanges);add(.target(targetKey),trackingRanges,target:target)
      }
    }
    return demands
  }
  public static func demands(_ project: Project) -> [FaceDemand] {
    let all=items(project).flatMap { ranges(for:$0,project:project) }
    return Dictionary(grouping:all,by:\.key).map { group in let recipe=group.value.first!;return FaceDemand(key:group.key,ranges:merged(group.value.flatMap(\.ranges)),asset:recipe.asset,target:recipe.target,spot:recipe.spot,teethEntry:recipe.teethEntry) }.sorted { FaceCanonical.digest($0.key) < FaceCanonical.digest($1.key) }
  }
  public static func merged(_ ranges: [FaceRange]) -> [FaceRange] {
    var output=[FaceRange]()
    for range in ranges.filter({ $0.end > $0.start }).sorted(by:{ $0.start < $1.start }) {
      if let last=output.last,last.end >= range.start { output[output.count-1].end=max(last.end,range.end) } else { output.append(range) }
    }
    return output
  }
}
enum FaceTime {
  static func time(_ seconds: Double) -> Time? {
    guard seconds.isFinite,abs(seconds) < Double(Int64.max)/600_000_000 else { return nil }
    return try? Time(Int64((seconds*600_000_000).rounded()),600_000_000)
  }
}
private final class FaceResourceCounts: @unchecked Sendable {
  let lock=NSLock()
  var lookups=0,keys=0
}
public struct FaceResources: Sendable {
  private var counts: FaceResourceCounts?
  // SELFTEST HOOK: opt in by resetting a counter before measurement; nil in production.
  public var lookupCountForChecks: Int {
    get { guard let counts else { return 0 };return counts.lock.withLock { counts.lookups } }
    set { if counts == nil { counts=FaceResourceCounts() };counts!.lock.withLock { counts!.lookups=newValue } }
  }
  public var keyResolutionCountForChecks: Int {
    get { guard let counts else { return 0 };return counts.lock.withLock { counts.keys } }
    set { if counts == nil { counts=FaceResourceCounts() };counts!.lock.withLock { counts!.keys=newValue } }
  }
  public let keys: Set<FaceAnalysisKey>
  public let generationID: UInt64
  private let bindings: [UUID:FaceFrameKey]
  private let spotMedia: [ColorPreviewStore.Key:FaceMediaKey]
  private let spotKeys: [ColorPreviewStore.Key:[UUID:FaceSpotKey]]
  private let frameSeconds: [UUID:Double]
  private let retimedFrameRates: [UUID:FrameRate]
  private let frameRates: [UUID:FrameRate]
  private let snapshot: FaceStoreSnapshot
  private init(keys: Set<FaceAnalysisKey>=[],bindings: [UUID:FaceFrameKey]=[:],spotKeys: [ColorPreviewStore.Key:[UUID:FaceSpotKey]]=[:],spotMedia: [ColorPreviewStore.Key:FaceMediaKey]=[:],frameSeconds: [UUID:Double]=[:],retimedFrameRates: [UUID:FrameRate]=[:],frameRates: [UUID:FrameRate]=[:],snapshot: FaceStoreSnapshot=FaceStoreSnapshot()) {
    self.keys=keys;self.bindings=bindings;self.spotKeys=spotKeys;self.spotMedia=spotMedia;self.frameSeconds=frameSeconds;self.retimedFrameRates=retimedFrameRates;self.frameRates=frameRates;self.snapshot=snapshot;self.generationID=snapshot.generation
    self.teeth=Self.teethAttachments(snapshot)
  }
  /// Teeth ride on the face frame a lookup returns. Attaching per lookup keeps capture/refresh
  /// O(targets) on the viewer's main thread and shares the store's face table (FA-C18: an eager
  /// copy of every 30-minute frame cost ~10 ms per capture). Same rows, gains and reasons as before.
  fileprivate final class TeethAttachment: @unchecked Sendable {
    let failure: String?,records: [Time:TeethRecord],noGate: Bool
    private let lock=NSLock();private var cachedGains: [Int:Double]?
    init(failure: String?,records: [Time:TeethRecord],noGate: Bool) { self.failure=failure;self.records=records;self.noGate=noGate }
    private var gains: [Int:Double] {
      lock.withLock {
        if let cachedGains { return cachedGains }
        let g=TeethGate.gains(Array(records.values))
        cachedGains=g;return g
      }
    }
    func attach(_ lookup: FaceLookup) -> FaceLookup {
      guard case .found(var frame)=lookup else { return lookup }
      if let failure {frame.teeth = .init(bitmap:nil,gain:0,reason:failure)}
      else if let row=records[frame.time] { frame.teeth = .init(bitmap:row.bitmap,gain:noGate ? 1 : gains[row.index] ?? 0,reason:row.reason) }
      else { frame.teeth=nil }
      return .found(frame)
    }
  }
  private let teeth: [FaceAnalysisKey:TeethAttachment]
  private static func teethAttachments(_ source: FaceStoreSnapshot) -> [FaceAnalysisKey:TeethAttachment] {
    let noGate=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_TEETH_NOGATE"] == "1"
    var result=[FaceAnalysisKey:TeethAttachment]()
    for key in source.faces.keys {
      guard case .target(let target)=key else { continue }
      let teethKey=FaceAnalysisKey.teeth(.init(target:target))
      result[key]=TeethAttachment(failure:source.teethFailures[teethKey],records:source.teeth[teethKey] ?? [:],noGate:noGate)
    }
    return result
  }
  public static let empty=FaceResources()
  /// Refresh only the frozen resource keys/bindings. Document demand walks belong
  /// to capture(), never a player/skim frame. Preserve optional check counters.
  public func refreshing(from store: any FaceStore,force: Bool = false) -> FaceResources {
    guard !keys.isEmpty,force || store.faceDataGeneration != generationID else { return self }
    var refreshed=FaceResources(keys:keys,bindings:bindings,spotKeys:spotKeys,spotMedia:spotMedia,
      frameSeconds:frameSeconds,retimedFrameRates:retimedFrameRates,frameRates:frameRates,snapshot:store.snapshot(keys:keys))
    refreshed.counts=counts
    return refreshed
  }
  public static func capture(_ project: Project,store: FaceStore?) -> FaceResources {
    // Normal FCP route: Whiten Teeth needs the item bindings even while no face store is installed (library not yet
    // available at launch); its masks then come from the picture itself. Legacy lookups read the same empty snapshot
    // (uncovered), exactly as before. Only a project with an enabled Whiten Teeth row gets that stand-in store; every other
    // project without a store stays .empty (APP-RES empty-store identity).
    guard let store=store ?? (FinalCutTeeth.available && FacePrerequisites.items(project).contains(where:{ $0.effects.contains { e in guard e.enabled else {return false}
      if case .whitenTeeth=e.payload {return true}
      return e.masks?.masks.contains {m in if case .face(let p)=m.shape {return m.enabled && p.region.usesAutoMask};return false} == true } }) ? InMemoryFaceStore() : nil) else { return .empty }
    let keys=Set(FacePrerequisites.items(project).flatMap { FacePrerequisites.ranges(for:$0,project:project).map(\.key) })
    var bindings=[UUID:FaceFrameKey](),spots=[ColorPreviewStore.Key:[UUID:FaceSpotKey]](),spotMedia=[ColorPreviewStore.Key:FaceMediaKey](),rates=[UUID:Double]()
    var retimedRates=[UUID:FrameRate](),allRates=[UUID:FrameRate]()
    for item in FacePrerequisites.items(project) {
      guard let base=FacePrerequisites.frameKey(item:item,project:project) else { continue }
      bindings[item.id]=base
      let rate: FrameRate
      if case .asset(let c)=item.content { rate=project.assets.first(where: { $0.id == c.assetID })?.frameRate ?? project.settings.frameRate } else { rate=project.settings.frameRate }
      rates[item.id]=Double(rate.denominator)/Double(rate.numerator);allRates[item.id]=rate
      if item.retime != nil { retimedRates[item.id]=rate }
      for e in item.effects { if case .heal(let h)=e.payload { spotMedia[.init(itemID:item.id,effectID:e.id)]=h.target.media;spots[.init(itemID:item.id,effectID:e.id)]=Dictionary(uniqueKeysWithValues:h.spots.map { ($0.id,FaceSpotKey(target:.init(frames:base,target:h.target),spot:$0)) }) } }
    }
    return .init(keys:keys,bindings:bindings,spotKeys:spots,spotMedia:spotMedia,frameSeconds:rates,retimedFrameRates:retimedRates,frameRates:allRates,snapshot:store.snapshot(keys:keys))
  }
  /// Normal FCP route: the version-6 key the render's own effect list selects, and whether it is a durable demand.
  public func finalCutTeethKey(itemID: UUID,target: FaceTarget,inputDigest: String) -> (key: FaceTeethKey,durable: Bool)? {
    guard let base=bindings[itemID],base.media == target.media else { return nil }
    let key=FaceTeethKey.finalCut(target:.init(frames:base,target:target),inputDigest:inputDigest)
    return (key,keys.contains(.teeth(key)))
  }
  public func finalCutLayersKey(itemID: UUID,inputDigest: String) -> FaceTeethKey? {
    guard let base=bindings[itemID] else {return nil}
    // Whole-frame masks are independent of a picked face and share one read per item/frame/recipe.
    return FinalCutAutoMask.key(frames:base,inputDigest:inputDigest)
  }
  public func finalCutLayersRecord(_ key: FaceTeethKey,itemID: UUID,at time: Time) -> FinalCutLayerRecord? {
    nearest(snapshot.layers[.teeth(key)],at:time,itemID:itemID)
  }
  /// The source frame shown at content time `at`: its start time, ordinal and duration (decoder frame grid).
  public func finalCutTeethFrame(itemID: UUID,at: Time) -> (time: Time,index: Int,duration: Time)? {
    guard let rate=frameRates[itemID],let t=try? rate.floor(at),let d=try? rate.frame else { return nil }
    return (t,Int(MotionTime.frames(in:t,rate:rate)),d)
  }
  /// The saved record for exactly that source frame. A decoder PTS that is not on the nominal grid
  /// still belongs to the same frame (within half a frame); no other frame's mask is ever substituted.
  public func finalCutTeethRecord(_ key: FaceTeethKey,itemID: UUID,at frame: Time) -> TeethRecord? {
    guard let records=snapshot.teeth[.teeth(key)] else { return nil }
    if let exact=records[frame] { return exact }
    guard let t=records.keys.min(by:{ abs(MotionTime.seconds($0,minus:frame)) < abs(MotionTime.seconds($1,minus:frame)) }),
      abs(MotionTime.seconds(t,minus:frame)) < (frameSeconds[itemID] ?? 0)/2 else { return nil }
    return records[t]
  }
  public func finalCutTeethFailure(_ key: FaceTeethKey) -> String? { snapshot.teethFailures[.teeth(key)] }
  private func nearest<T>(_ records: [Time:T]?,at: Time,itemID: UUID) -> T? {
    // This is a source-frame pick, not a new content clock. Keep all upstream positions exact.
    let at = retimedFrameRates[itemID].flatMap { try? $0.floor(at) } ?? at
    guard let records else { return nil }
    if let exact=records[at] { return exact }
    guard let t=records.keys.min(by: { a,b in let x=abs(MotionTime.seconds(a,minus:at)),y=abs(MotionTime.seconds(b,minus:at));return x == y ? a < b : x < y }),
      abs(MotionTime.seconds(t,minus:at)) <= (frameSeconds[itemID] ?? 0)/2 else { return nil }
    return records[t]
  }
  public func faceFrame(itemID: UUID,target: FaceTarget,at: Time) -> FaceLookup {
    if let counts { counts.lock.withLock { counts.lookups += 1 } }
    guard let base=bindings[itemID] else { return .uncovered }
    guard base.media == target.media else { return .missing(FaceMissingReason.otherMedia.rawValue) }
    let key=FaceAnalysisKey.target(.init(frames:base,target:target))
    guard keys.contains(key),let found=nearest(snapshot.faces[key],at:at,itemID:itemID) else { return .uncovered }
    return teeth[key]?.attach(found) ?? found
  }
  /// A render-identity reader binds one target to this immutable snapshot once.
  /// Picture rendering continues to use faceFrame; both paths share nearest.
  public struct Reader: Sendable {
    fileprivate let resources: FaceResources
    fileprivate let itemID: UUID
    fileprivate let records: [Time:FaceLookup]?
    fileprivate let fallback: FaceLookup
    fileprivate let offset: Time?
    fileprivate let teeth: TeethAttachment?
    public func frame(at time: Time) -> FaceLookup {
      if let counts=resources.counts { counts.lock.withLock { counts.lookups += 1 } }
      let at=offset.flatMap { try? time + $0 } ?? time
      guard let found=resources.nearest(records,at:at,itemID:itemID) else { return fallback }
      return teeth?.attach(found) ?? found
    }
  }
  public func reader(for target: FaceTarget,itemID: UUID,offsetForChecks: Bool=false) -> Reader {
    var records: [Time:FaceLookup]?,fallback=FaceLookup.uncovered,teeth: TeethAttachment?
    if let base=bindings[itemID] {
      if base.media != target.media { fallback = .missing(FaceMissingReason.otherMedia.rawValue) }
      else {
        let key=FaceAnalysisKey.target(.init(frames:base,target:target))
        if keys.contains(key) { records=snapshot.faces[key];teeth=self.teeth[key] }
      }
    }
    // The caller hoists the fault environment once, outside the sample loop.
    let offset=offsetForChecks ? frameSeconds[itemID].flatMap(FaceTime.time) : nil
    return Reader(resources:self,itemID:itemID,records:records,fallback:fallback,offset:offset,teeth:teeth)
  }
  public func handFrame(itemID: UUID,at: Time) -> HandLookup {
    guard let base=bindings[itemID],let f=nearest(snapshot.hands[.hands(.init(frames:base))],at:at,itemID:itemID) else { return .uncovered }
    return .found(f)
  }
  public func spotFrame(itemID: UUID,effectID: UUID,spotID: UUID,at: Time) -> SpotLookup {
    if let counts { counts.lock.withLock { counts.lookups += 1 } }
    if let media=spotMedia[.init(itemID:itemID,effectID:effectID)],let current=bindings[itemID]?.media,media != current { return .missing(FaceMissingReason.otherMedia.rawValue) }
    if let counts { counts.lock.withLock { counts.keys += 1 } }
    guard let key=spotKeys[.init(itemID:itemID,effectID:effectID)]?[spotID] else { return .uncovered }
    return nearest(snapshot.spots[.spot(key)],at:at,itemID:itemID) ?? .uncovered
  }
  public func spotTrack(itemID: UUID,effectID: UUID,spotID: UUID,range: Range<Time>,frameDuration: Time) -> SpotTrack {
    guard frameDuration > .zero,range.upperBound > range.lowerBound else { return .init(frames:[]) }
    let itemKey=ColorPreviewStore.Key(itemID:itemID,effectID:effectID)
    if let counts { counts.lock.withLock { counts.keys += 1 } }
    let key=spotKeys[itemKey]?[spotID]
    let records=key.flatMap { snapshot.spots[.spot($0)] }
    let ordered=(records ?? [:]).sorted { $0.key < $1.key }
    var cursor=0
    let otherMedia=spotMedia[itemKey].map { $0 != bindings[itemID]?.media } ?? false
    var frames=[SpotTrackFrame](),header: SpotTrackHeader?
    let start=MotionTime.seconds(range.lowerBound),end=MotionTime.seconds(range.upperBound),step=MotionTime.seconds(frameDuration)
    var index=0.0
    while let time=FaceTime.time(start+index*step),start+index*step < end {
      while cursor+1 < ordered.count,ordered[cursor+1].key <= time { cursor+=1 }
      var nearestRecord: (key: Time,value: SpotLookup)?=ordered.isEmpty ? nil : ordered[cursor]
      if cursor+1 < ordered.count,let previous=nearestRecord,
        abs(MotionTime.seconds(ordered[cursor+1].key,minus:time)) < abs(MotionTime.seconds(previous.key,minus:time)) { nearestRecord=ordered[cursor+1] }
      let inRange=nearestRecord.map { abs(MotionTime.seconds($0.key,minus:time)) <= (frameSeconds[itemID] ?? 0)/2 } ?? false
      let sample: SpotLookup=otherMedia ? .missing(FaceMissingReason.otherMedia.rawValue) : (inRange ? nearestRecord!.value : .uncovered)
      switch sample {
      case .found(let frame,let carried):frames.append(frame);if let carried { header=carried }
      case .missing(let reason):frames.append(.init(time:time,x:0,y:0,radius:0,gate:0,state:.hidden,hiddenReason:SpotHiddenReason(rawValue:reason) ?? .missing))
      case .uncovered:break
      }
      index += 1
    }
    return .init(frames:frames,header:header)
  }
  public func missingMoments(itemID: UUID,target: FaceTarget,range: FaceRange,frameDuration: Double) -> [FaceGap] {
    guard frameDuration.isFinite,frameDuration > 0,range.end > range.start else { return [] }
    // Reporting needs only the lookup's missing reason; attaching teeth cannot change that reason.
    // Bind and sort once, keeping the render-path nearest() untouched.
    let base=bindings[itemID]
    let otherMedia=base.map { $0.media != target.media } ?? false
    let key=base.map { FaceAnalysisKey.target(.init(frames:$0,target:target)) }
    let records=key.flatMap { keys.contains($0) ? snapshot.faces[$0] : nil } ?? [:]
    let times=records.keys.sorted()
    var result=[FaceGap]()
    let start=MotionTime.seconds(range.start),end=MotionTime.seconds(range.end)
    var k=0.0
    while true {
      let seconds=start+k*frameDuration
      guard seconds < end,let t=FaceTime.time(seconds),let last=FaceTime.time(min(end,start+(k+1)*frameDuration)) else { break }
      if let counts { counts.lock.withLock { counts.lookups += 1 } }
      let at=retimedFrameRates[itemID].flatMap { try? $0.floor(t) } ?? t
      let lookup: FaceLookup=otherMedia ? .missing(FaceMissingReason.otherMedia.rawValue)
        : missingMomentLookup(records,times:times,at:at,tolerance:(frameSeconds[itemID] ?? 0)/2)
      if case .missing(let reason)=lookup {
        if let gap=result.last,gap.reason == reason,gap.range.end == t { result[result.count-1].range.end=last }
        else { result.append(.init(itemID:itemID,range:.init(start:t,end:last),reason:reason)) }
      }
      k += 1
    }
    return result
  }
  /// Same exact hit, earlier-time tie and inclusive half-frame tolerance as nearest().
  private func missingMomentLookup(_ records: [Time:FaceLookup],times: [Time],at: Time,tolerance: Double) -> FaceLookup {
    if let exact=records[at] { return exact }
    var low=0,high=times.count
    while low < high {
      let mid=low+(high-low)/2
      if times[mid] < at { low=mid+1 } else { high=mid }
    }
    var best: Time?=low > 0 ? times[low-1] : nil
    if low < times.count, best.map({ abs(MotionTime.seconds(times[low],minus:at)) < abs(MotionTime.seconds($0,minus:at)) }) ?? true { best=times[low] }
    guard let best,abs(MotionTime.seconds(best,minus:at)) <= tolerance else { return .uncovered }
    return records[best] ?? .uncovered
  }
  public func incomplete(project: Project,range: FaceRange?=nil) -> [FaceGap] {
    var gaps=[FaceGap]()
    let dropTeeth=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_TEETH_EXPORT_UNREAD"] == "1"
    let sequence=try? Editor.current(project)
    for item in FacePrerequisites.items(project) {
      var scoped=item
      if let range,let sequence,let placement=MotionTime.placement(of:item.id,in:sequence) {
        let start=max(range.start,placement.visibleStart),end=min(range.end,placement.visibleEnd)
        guard end > start,let sourceStart=placement.content(at:start),let sourceEnd=placement.content(at:end),let duration=try? sourceEnd-sourceStart else { continue }
        if case .asset(var clip)=scoped.content { clip.sourceIn=sourceStart;clip.retime=nil;scoped.content = .asset(clip);scoped.duration=duration }
      }
      for demand in FacePrerequisites.ranges(for:scoped,project:project) {
        if case .teeth=demand.key,(dropTeeth || snapshot.teethFailures[demand.key] != nil) {continue}
        for wanted in demand.ranges {
          var remaining=[wanted]
          for covered in snapshot.coverage[demand.key] ?? [] {
            remaining=remaining.flatMap { r -> [FaceRange] in
              guard covered.end > r.start,covered.start < r.end else { return [r] }
              var parts=[FaceRange]()
              if covered.start > r.start { parts.append(.init(start:r.start,end:covered.start)) }
              if covered.end < r.end { parts.append(.init(start:covered.end,end:r.end)) }
              return parts
            }
          }
          for r in remaining { gaps.append(.init(itemID:item.id,key:demand.key,range:r,reason:"analysis_incomplete")) }
        }
      }
    }
    return gaps
  }
}
public protocol FaceOnDemandProviding: AnyObject {
  func read(image: CIImage,plane: CGSize,target: FaceTarget,at: Time) -> FaceLookup
}
public final class FaceFrameContext {
  public let itemID: UUID,time: Time,resources: FaceResources
  public let scaleX,scaleY: Double
  public let onDemand: (any FaceOnDemandProviding)?
  private var cache=[String:FaceLookup]()
  private var scaledCache=[String:FaceLookup]()
  public init(itemID: UUID,at: Time,resources: FaceResources,scaleX: Double=1,scaleY: Double=1,onDemand: (any FaceOnDemandProviding)?=nil) { self.itemID=itemID;self.time=at;self.resources=resources;self.scaleX=scaleX;self.scaleY=scaleY;self.onDemand=onDemand }
  /// Pre-resolved values use full-size coordinates. Rescaling reuses them without a store lookup.
  public convenience init(lookups: [(target: FaceTarget,lookup: FaceLookup)],itemID: UUID,at: Time,resources: FaceResources = .empty,scaleX: Double=1,scaleY: Double=1,onDemand: (any FaceOnDemandProviding)?=nil) {
    self.init(itemID:itemID,at:at,resources:resources,scaleX:scaleX,scaleY:scaleY,onDemand:onDemand)
    for (target,lookup) in lookups { cache[FaceCanonical.digest(target)]=lookup }
  }
  public func rescaled(x: Double,y: Double) -> FaceFrameContext {
    let result=FaceFrameContext(itemID:itemID,at:time,resources:resources,scaleX:x,scaleY:y,onDemand:onDemand)
    result.cache=cache
    return result
  }
  public func lookup(_ target: FaceTarget) -> FaceLookup {
    let key=FaceCanonical.digest(target)
    if let result=scaledCache[key] { return result }
    let result: FaceLookup
    if let value=cache[key] { result=value }
    else { result=resources.faceFrame(itemID:itemID,target:target,at:time);cache[key]=result }
    let scaled: FaceLookup
    if case .found(let frame)=result { scaled = .found(frame.scaled(x:scaleX,y:scaleY)) } else { scaled=result }
    scaledCache[key]=scaled
    return scaled
  }
}
