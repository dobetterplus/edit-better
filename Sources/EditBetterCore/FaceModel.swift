import Foundation
import CoreGraphics
import CryptoKit

public enum FaceRegionKind: String, Codable, Sendable, CaseIterable { case teeth, eyes, leftEye = "left_eye", rightEye = "right_eye", skin, face
  case person, foreground, background, clothing, allSkin = "all_skin"
  /// These kinds have no face-point fallback and never require a detected face.
  public var modelOnly: Bool { [.person,.foreground,.background,.clothing,.allSkin].contains(self) }
  public var usesAutoMask: Bool { self != .teeth && self != .face }
  public var needsFacePoints: Bool { self == .leftEye || self == .rightEye || self == .skin || self == .face || self == .teeth }
  /// The region's own name, the ONE table (the row menu's "Add Face Mask ▸ <title>", the inspector's "Type: <title>", and the
  /// name of a face mask that replaces a matte's untouched default shape).
  public var title: String {
    switch self {
    case .teeth: return "Teeth"
    case .eyes: return "Eyes"
    case .leftEye: return "Left Eye"
    case .rightEye: return "Right Eye"
    case .skin: return "Skin"
    case .face: return "Face"
    case .person: return "Person"
    case .foreground: return "Foreground"
    case .background: return "Background"
    case .clothing: return "Clothes"
    case .allSkin: return "All Skin"
    }
  }
}
public enum MatchRegion: String, Codable, Sendable { case frame, face }
public struct FaceMediaKey: Codable, Equatable, Hashable, Sendable {
  public var fileSize: Int64
  public var modificationDate: Date
  public var duration: Time
  public init(fileSize: Int64, modificationDate: Date, duration: Time) {
    self.fileSize=fileSize
    self.modificationDate=modificationDate
    self.duration=duration
  }
  enum CodingKeys: String, CodingKey { case fileSize = "file_size"; case modificationDate = "modification_date"; case duration }
  public func encode(to encoder: Encoder) throws {
    var c=encoder.container(keyedBy:CodingKeys.self)
    try c.encode(fileSize,forKey:.fileSize)
    try c.encode(modificationDate,forKey:.modificationDate)
    try c.encode(duration,forKey:.duration)
  }
  public static func of(_ asset: Asset) -> FaceMediaKey { .init(fileSize: asset.identity.fileSize, modificationDate: asset.identity.modificationDate, duration: asset.identity.duration) }
}
public struct FaceSeed: Codable, Equatable, Sendable {
  public var time: Time
  public var box: [Double]
  public init(time: Time, box: [Double]) {
    self.time=time
    self.box=box
  }
  enum CodingKeys: String, CodingKey { case time; case box }
  public func encode(to encoder: Encoder) throws {
    var c=encoder.container(keyedBy:CodingKeys.self)
    try c.encode(time,forKey:.time)
    try c.encode(box,forKey:.box)
  }

}
public struct FaceTarget: Codable, Equatable, Sendable {
  public var media: FaceMediaKey
  public var seeds: [FaceSeed]
  public var picked: Bool
  public init(media: FaceMediaKey, seeds: [FaceSeed], picked: Bool = false) {
    self.media=media
    self.seeds=seeds
    self.picked=picked
  }
  enum CodingKeys: String, CodingKey { case media; case seeds; case picked }
  public func encode(to encoder: Encoder) throws {
    var c=encoder.container(keyedBy:CodingKeys.self)
    try c.encode(media,forKey:.media)
    try c.encode(seeds,forKey:.seeds)
    try c.encode(picked,forKey:.picked)
  }

}
public struct FaceMaskParams: Codable, Equatable, Sendable {
  public var region: FaceRegionKind
  public var target: FaceTarget
  public var shrinkExpand: Double
  public var erode: Double
  public var blur: Double
  public var colorTest: Bool
  public init(region: FaceRegionKind, target: FaceTarget, shrinkExpand: Double = 0, erode: Double = 0, blur: Double = 0, colorTest: Bool = true) {
    self.region=region
    self.target=target
    self.shrinkExpand=shrinkExpand
    self.erode=erode
    self.blur=blur
    self.colorTest=colorTest
  }
  enum CodingKeys: String, CodingKey { case region; case target; case shrinkExpand = "shrink_expand"; case erode; case blur; case colorTest = "color_test" }
  public func encode(to encoder: Encoder) throws {
    var c=encoder.container(keyedBy:CodingKeys.self)
    try c.encode(region,forKey:.region)
    try c.encode(target,forKey:.target)
    try c.encode(shrinkExpand,forKey:.shrinkExpand)
    try c.encode(erode,forKey:.erode)
    try c.encode(blur,forKey:.blur)
    try c.encode(colorTest,forKey:.colorTest)
  }

}
public struct SpotAnchor: Codable, Equatable, Sendable {
  public var time: Time
  public var x: Double
  public var y: Double
  public init(time: Time, x: Double, y: Double) {
    self.time=time
    self.x=x
    self.y=y
  }
  enum CodingKeys: String, CodingKey { case time; case x; case y }
  public func encode(to encoder: Encoder) throws {
    var c=encoder.container(keyedBy:CodingKeys.self)
    try c.encode(time,forKey:.time)
    try c.encode(x,forKey:.x)
    try c.encode(y,forKey:.y)
  }

}
public struct HealSpot: Codable, Equatable, Sendable, Identifiable {
  public var id: UUID
  public var enabled: Bool
  public var reference: SpotAnchor
  public var corrections: [SpotAnchor]
  public var radius: Double
  public var feather: Double
  public var sourceOffset: [Double]?
  /// "color" (Chris 11/30): the spot's zone rides the face points (no snapping) and only the spot's color and darkness
  /// are pulled toward the skin around it, grain kept. nil = the older copy-a-patch heal (projects made before 11/30).
  public var method: String?
  public var isColorFix: Bool { method == "color" }
  public init(id: UUID = UUID(), enabled: Bool = true, reference: SpotAnchor, corrections: [SpotAnchor] = [], radius: Double, feather: Double = 0, sourceOffset: [Double]? = nil, method: String? = nil) {
    self.method=method
    self.id=id
    self.enabled=enabled
    self.reference=reference
    self.corrections=corrections
    self.radius=radius
    self.feather=feather
    self.sourceOffset=sourceOffset
  }
  enum CodingKeys: String, CodingKey { case id; case enabled; case reference; case corrections; case radius; case feather; case sourceOffset = "source_offset"; case method }
  public func encode(to encoder: Encoder) throws {
    var c=encoder.container(keyedBy:CodingKeys.self)
    try c.encode(id,forKey:.id)
    try c.encode(enabled,forKey:.enabled)
    try c.encode(reference,forKey:.reference)
    try c.encode(corrections,forKey:.corrections)
    try c.encode(radius,forKey:.radius)
    try c.encode(feather,forKey:.feather)
    try c.encodeIfPresent(sourceOffset,forKey:.sourceOffset)
    try c.encodeIfPresent(method,forKey:.method)
  }

}
public struct HealParams: Codable, Equatable, Sendable {
  public var target: FaceTarget
  public var spots: [HealSpot]
  public var strength: Double
  public var mix: Double
  public init(target: FaceTarget, spots: [HealSpot] = [], strength: Double = 100, mix: Double = 100) {
    self.target=target
    self.spots=spots
    self.strength=strength
    self.mix=mix
  }
  enum CodingKeys: String, CodingKey { case target; case spots; case strength; case mix }
  public func encode(to encoder: Encoder) throws {
    var c=encoder.container(keyedBy:CodingKeys.self)
    try c.encode(target,forKey:.target)
    try c.encode(spots,forKey:.spots)
    try c.encode(strength,forKey:.strength)
    try c.encode(mix,forKey:.mix)
  }

}
public struct SkinSmoothParams: Codable, Equatable, Sendable {
  public var target: FaceTarget
  public var amount: Double
  public var detail: Double
  public var edge: Double
  public var mix: Double
  public init(target: FaceTarget, amount: Double = 40, detail: Double = 0.8, edge: Double = 2, mix: Double = 100) {
    self.target=target
    self.amount=amount
    self.detail=detail
    self.edge=edge
    self.mix=mix
  }
  enum CodingKeys: String, CodingKey { case target; case amount; case detail; case edge; case mix }
  public func encode(to encoder: Encoder) throws {
    var c=encoder.container(keyedBy:CodingKeys.self)
    try c.encode(target,forKey:.target)
    try c.encode(amount,forKey:.amount)
    try c.encode(detail,forKey:.detail)
    try c.encode(edge,forKey:.edge)
    try c.encode(mix,forKey:.mix)
  }

}
public struct MatchReference: Codable, Equatable, Sendable {
  public var itemID: UUID?
  public var stillPath: String?
  public var time: Time
  public var label: String
  public var target: FaceTarget?
  public init(itemID: UUID? = nil, stillPath: String? = nil, time: Time = .zero, label: String = "", target: FaceTarget? = nil) {
    self.itemID=itemID
    self.stillPath=stillPath
    self.time=time
    self.label=label
    self.target=target
  }
  enum CodingKeys: String, CodingKey { case itemID = "item_id"; case stillPath = "still_path"; case time; case label; case target }
  public func encode(to encoder: Encoder) throws {
    var c=encoder.container(keyedBy:CodingKeys.self)
    try c.encodeIfPresent(itemID,forKey:.itemID)
    try c.encodeIfPresent(stillPath,forKey:.stillPath)
    try c.encode(time,forKey:.time)
    try c.encode(label,forKey:.label)
    try c.encodeIfPresent(target,forKey:.target)
  }

}
public struct MatchStats: Codable, Equatable, Sendable {
  public var mean: [Double]
  public var sd: [Double]
  public var count: Int
  public init(mean: [Double], sd: [Double], count: Int) {
    self.mean=mean
    self.sd=sd
    self.count=count
  }
  enum CodingKeys: String, CodingKey { case mean; case sd; case count }
  public func encode(to encoder: Encoder) throws {
    var c=encoder.container(keyedBy:CodingKeys.self)
    try c.encode(mean,forKey:.mean)
    try c.encode(sd,forKey:.sd)
    try c.encode(count,forKey:.count)
  }

}
public struct MatchColorParams: Codable, Equatable, Sendable {
  public var reference: MatchReference
  public var region: MatchRegion
  public var sourceTarget: FaceTarget?
  public var source: MatchStats
  public var target: MatchStats
  public var measuredAt: Time
  public var upstreamDigest: String
  public var light: Double
  public var color: Double
  public var mix: Double
  public init(reference: MatchReference, region: MatchRegion = .frame, sourceTarget: FaceTarget? = nil, source: MatchStats, target: MatchStats, measuredAt: Time, upstreamDigest: String, light: Double = 100, color: Double = 100, mix: Double = 100) {
    self.reference=reference
    self.region=region
    self.sourceTarget=sourceTarget
    self.source=source
    self.target=target
    self.measuredAt=measuredAt
    self.upstreamDigest=upstreamDigest
    self.light=light
    self.color=color
    self.mix=mix
  }
  enum CodingKeys: String, CodingKey { case reference; case region; case sourceTarget = "source_target"; case source; case target; case measuredAt = "measured_at"; case upstreamDigest = "upstream_digest"; case light; case color; case mix }
  public func encode(to encoder: Encoder) throws {
    var c=encoder.container(keyedBy:CodingKeys.self)
    try c.encode(reference,forKey:.reference)
    try c.encode(region,forKey:.region)
    try c.encodeIfPresent(sourceTarget,forKey:.sourceTarget)
    try c.encode(source,forKey:.source)
    try c.encode(target,forKey:.target)
    try c.encode(measuredAt,forKey:.measuredAt)
    try c.encode(upstreamDigest,forKey:.upstreamDigest)
    try c.encode(light,forKey:.light)
    try c.encode(color,forKey:.color)
    try c.encode(mix,forKey:.mix)
  }

}

public enum FaceItemFrameState: Hashable, Sendable, Codable {
  case applied, provisional, pending(String), missing(String), notNeeded
}
public struct FaceItemFrameStatus: Hashable, Sendable, Codable {
  public var itemID: UUID
  public var state: FaceItemFrameState
  public init(itemID: UUID, state: FaceItemFrameState) { self.itemID=itemID; self.state=state }
}
public struct FaceFrameStatus: Hashable, Sendable, Codable {
  public var documentGeneration: UInt64
  public var renderGeneration: UInt64
  public var faceDataGeneration: UInt64
  public var final: Bool
  public var items: [FaceItemFrameStatus]
  public init(documentGeneration: UInt64 = 0, renderGeneration: UInt64 = 0, faceDataGeneration: UInt64 = 0, final: Bool, items: [FaceItemFrameStatus] = []) {
    self.documentGeneration=documentGeneration; self.renderGeneration=renderGeneration; self.faceDataGeneration=faceDataGeneration
    self.final=final; self.items=items.sorted { $0.itemID.uuidString < $1.itemID.uuidString }
  }
  public static let notNeeded = FaceFrameStatus(final: true)
  public var digest: String { FaceCanonical.digest(self) }
  enum CodingKeys: String, CodingKey { case documentGeneration="document_generation", renderGeneration="render_generation", faceDataGeneration="face_data_generation", final, items }
  public func encode(to encoder: Encoder) throws {
    var c=encoder.container(keyedBy:CodingKeys.self)
    try c.encode(documentGeneration,forKey:.documentGeneration); try c.encode(renderGeneration,forKey:.renderGeneration)
    try c.encode(faceDataGeneration,forKey:.faceDataGeneration); try c.encode(final,forKey:.final); try c.encode(items,forKey:.items)
  }
}
/// Only hashes use a canonical sorted encoding. Project encoders keep their existing behavior.
enum FaceCanonical {
  static func digest<T: Encodable>(_ value: T) -> String {
    let encoder=JSONEncoder(); encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
    guard let data=try? encoder.encode(value) else { return "" }
    return SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
  }
}
public enum FaceMaskView: String, Sendable { case off, tint }
public final class FaceMaskViewStore: @unchecked Sendable {
  public static let shared=FaceMaskViewStore()
  private let lock=NSLock()
  private var values=[ColorPreviewStore.Key:FaceMaskView]()
  private var version: UInt64=0
  public init() {}
  public var generation: UInt64 { lock.withLock { version } }
  public func value(itemID: UUID,effectID: UUID) -> FaceMaskView { lock.withLock { values[.init(itemID:itemID,effectID:effectID)] ?? .off } }
  public func set(_ value: FaceMaskView,itemID: UUID,effectID: UUID) {
    lock.withLock { let k=ColorPreviewStore.Key(itemID:itemID,effectID:effectID); guard (values[k] ?? .off) != value else { return }; values[k]=value; version &+= 1 }
  }
  public func clear() { lock.withLock { guard !values.isEmpty else { return }; values.removeAll(); version &+= 1 } }
}
public enum FacePickMode: Equatable, Sendable {
  case reference(items: Set<UUID>, effect: UUID?), white(item: UUID,effect: UUID), hue(item: UUID,effect: UUID,curve: String)
  case colorMask(item: UUID,effect: UUID,mask: UUID?)
  case face(item: UUID,effect: UUID,mask: UUID?), continueFace(item: UUID,effect: UUID,mask: UUID?)
}
public enum FaceValidation {
  static func bound(_ value: Double,_ range: ClosedRange<Double>) throws {
    guard value.isFinite,range.contains(value) else { throw EditError.invalid("out_of_bounds") }
  }
  static func time(_ value: Time) throws { try bound(abs(MotionTime.seconds(value,minus:.zero)),0...86400) }
  public static func target(_ value: FaceTarget) throws {
    guard value.media.modificationDate.timeIntervalSinceReferenceDate.isFinite else { throw EditError.invalid("out_of_bounds: media date") }
    guard (1...1000).contains(value.seeds.count) else { throw EditError.invalid("out_of_bounds: seeds") }
    for (i,seed) in value.seeds.enumerated() {
      try time(seed.time)
      guard seed.box.count == 4,seed.box.allSatisfy(\.isFinite),seed.box[2] > 0,seed.box[3] > 0,
        i == 0 || value.seeds[i-1].time < seed.time else { throw EditError.invalid("out_of_bounds: seed") }
    }
  }
  public static func mask(_ value: FaceMaskParams) throws {
    try target(value.target); guard value.shrinkExpand.isFinite else { throw EditError.invalid("out_of_bounds") }
    try bound(value.erode,0...Double.greatestFiniteMagnitude); try bound(value.blur,0...Double.greatestFiniteMagnitude)
  }
  public static func stats(_ value: MatchStats) throws {
    guard value.mean.count == 3,value.sd.count == 3,value.mean.allSatisfy(\.isFinite),
      value.sd.allSatisfy({ $0.isFinite && $0 >= 0 }),value.count >= 1 else { throw EditError.invalid("out_of_bounds: stats") }
  }
  public static let percentage: ClosedRange<Double> = 0...100
  public static let healDetail: ClosedRange<Double> = 0.1...5
  public static let healEdge: ClosedRange<Double> = 0.1...20
  public static let sourceOffset: ClosedRange<Double> = -8...8
  public static func payload(_ value: EffectPayload) throws {
    switch value {
    case .heal(let p):
      try target(p.target); try bound(p.strength,percentage); try bound(p.mix,percentage)
      guard p.spots.count <= 64,Set(p.spots.map(\.id)).count == p.spots.count else { throw EditError.invalid("out_of_bounds: spots") }
      for spot in p.spots {
        try time(spot.reference.time); guard [spot.reference.x,spot.reference.y,spot.radius,spot.feather].allSatisfy(\.isFinite),spot.radius > 0,spot.feather >= 0 else { throw EditError.invalid("out_of_bounds: spot") }
        if let offset=spot.sourceOffset { guard offset.count == 2 else { throw EditError.invalid("out_of_bounds: source_offset") }; for v in offset { try bound(v,sourceOffset) } }
        guard spot.corrections.count <= 10000 else { throw EditError.invalid("out_of_bounds: corrections") }
        for (i,a) in spot.corrections.enumerated() {
          try time(a.time); guard a.x.isFinite,a.y.isFinite,i == 0 || spot.corrections[i-1].time < a.time else { throw EditError.invalid("out_of_bounds: correction") }
          guard a.time != spot.reference.time else { throw EditError.invalid("correction_on_reference") }
        }
      }
    case .whitenTeeth(let p):
      try target(p.target);try bound(p.mix,0...1)
      let k=p.look,h=k.his
      guard k.cs.count == 3,k.ct.count == 3,(k.cs+k.ct+[k.Yt,k.Ys,k.Ys95,k.h0,k.L90,k.L20,k.s90,k.nrm,h.hc,h.left,h.right,h.clean_sat,h.stain_sat,h.cleanC,h.Lclean,h.Yclean]).allSatisfy(\.isFinite),h.left > 0,h.right > 0 else {throw EditError.invalid("out_of_bounds: teeth look")}
    case .skinSmooth(let p):
      try target(p.target); try bound(p.amount,percentage); try bound(p.detail,healDetail); try bound(p.edge,healEdge); try bound(p.mix,percentage)
    case .matchColor(let p):
      try stats(p.source); try stats(p.target); try time(p.measuredAt); try time(p.reference.time)
      try bound(p.light,percentage); try bound(p.color,percentage); try bound(p.mix,percentage)
      guard (p.reference.itemID != nil) != (p.reference.stillPath != nil) else { throw EditError.invalid("out_of_bounds: reference") }
      if let target=p.sourceTarget { try self.target(target) }; if let target=p.reference.target { try self.target(target) }
      if p.region == .face,p.sourceTarget == nil || p.reference.target == nil { throw EditError.invalid("no_face_at_time") }
    default: break
    }
  }
  public static func normalized(_ target: FaceTarget,plane: CGSize,bounds: KeyerValidationBounds?=nil) throws -> FaceTarget {
    var target=target; try self.target(target)
    let w=bounds.map { $0.positionX.lowerBound+$0.positionX.upperBound } ?? Double(plane.width),h=bounds.map { $0.positionY.lowerBound+$0.positionY.upperBound } ?? Double(plane.height),limit=bounds?.sizeLimit ?? 8*max(w,h)
    for i in target.seeds.indices {
      target.seeds[i].box[0]=w/2 + (try KeyerValidation.snap(target.seeds[i].box[0]-w/2,-limit...limit))
      target.seeds[i].box[1]=h/2 + (try KeyerValidation.snap(target.seeds[i].box[1]-h/2,-limit...limit))
      for j in 2...3 { target.seeds[i].box[j]=try KeyerValidation.snap(target.seeds[i].box[j],0...limit) }
    }
    return target
  }
  public static func normalized(_ mask: FaceMaskParams,plane: CGSize,bounds: KeyerValidationBounds?=nil) throws -> FaceMaskParams {
    var p=mask; try self.mask(p); let limit=(bounds?.keyerLimit ?? max(Double(plane.width),Double(plane.height)))/8
    p.target=try normalized(p.target,plane:plane,bounds:bounds); p.shrinkExpand=try KeyerValidation.snap(p.shrinkExpand,-limit...limit)
    p.erode=try KeyerValidation.snap(p.erode,0...limit); p.blur=try KeyerValidation.snap(p.blur,0...limit)
    return p
  }
}

