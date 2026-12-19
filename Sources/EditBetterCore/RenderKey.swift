@preconcurrency import AVFoundation
import CryptoKit
import Darwin
import Foundation
import MachO

public struct RenderKey: Hashable, Codable, Sendable, CustomStringConvertible {
  public let hex: String
  public var description: String { hex }
  init(digest: Data) { hex = SHA256.hash(data: digest).map { String(format: "%02x", $0) }.joined() }
}
public enum RenderFormat {
  public static let divisor: Int = 4
  public static let codec: AVVideoCodecType = .proRes422LT
  public static let chunkFrames: Int64 = 300
  public static var identity: String { "\(divisor)|\(codec.rawValue)" }
  public static func size(project: CGSize) -> CGSize {
    func even(_ side: CGFloat) -> CGFloat { max(2, (side / CGFloat(divisor) / 2).rounded() * 2) }
    return CGSize(width: even(project.width), height: even(project.height))
  }
}
public struct RenderChunk: Sendable, Equatable {
  public let start: Time, duration: Time
  public let key: RenderKey?
  public let blocked: String?
}
public struct RenderMap: Sendable, Equatable {
  public let projectID: UUID
  public let chunks: [RenderChunk]
  public var keys: Set<RenderKey> { Set(chunks.compactMap(\.key)) }
  public static func make(_ project: Project, resources: RenderResources) throws -> RenderMap {
    let faults = RenderFault.environment
    if faults["EB_FAULT_RENDER_MAP_THROW"] == "1" { throw EditError.invalid("RN-C7 fault: map could not be planned") }
    let profile = faults["EB_RENDER_KEY_PROFILE"] == "1" ? RenderKeyProfile() : nil
    defer { profile?.report() }
    let plan = try RenderPlan.make(project)
    let boundaries = try plan.unitBoundaries()
    let captions = project.captions?.enabled == true ? CaptionLayout.layout(project: project).table : nil
    // Disk cube bytes are one map snapshot, shared by all chunks. The writer's
    // independent re-capture still reads them afresh before revision validation.
    var cubeDigests: [URL: String] = [:]
    func cubeDigest(_ url: URL) throws -> String {
      if let digest = cubeDigests[url] { return digest }
      let digest = try RenderIdentity.diskDigest(url); cubeDigests[url] = digest; return digest
    }
    var chunks: [RenderChunk] = []
    for (a, b) in zip(boundaries, boundaries.dropFirst()) where b > a {
      let active = try RenderIdentity.active(plan.roots, at: a)
      let plain = RenderIdentity.plain(active, plan: plan, captions: captions, range: a..<b)
      var start = a
      while start < b {
        let end = min(b, try start + plan.settings.frameRate.time(RenderFormat.chunkFrames))
        let duration = try end - start - ((faults["EB_FAULT_RENDER_CHUNK_END"] == "1") ? plan.settings.frameRate.frame : .zero)
        if plain { chunks.append(RenderChunk(start: start, duration: duration, key: nil, blocked: nil)) }
        else {
          let inputs = try RenderIdentity.capture(project: project, plan: plan, nodes: active,
            resources: resources, captions: captions, unitStart: a, start: start, duration: duration, profile: profile, faults: faults, cubeDigest: cubeDigest)
          chunks.append(RenderChunk(start: start, duration: duration, key: inputs.key, blocked: inputs.blocked))
        }
        start = end
      }
    }
    return RenderMap(projectID: project.id, chunks: chunks)
  }
  public static func make(package: URL) throws -> RenderMap {
    var project = try ProjectStore.decode(Data(contentsOf: package.appendingPathComponent("project.json")))
    project.timelineHistory = []
    let resources = RenderResources.capture(project, package: package)
    let map = try make(project, resources: resources)
    if let blocked = map.chunks.compactMap(\.blocked).first { throw EditError.invalid(blocked) }
    return map
  }
}

public struct RenderedLayer: Sendable, Equatable {
  public let trackID: CMPersistentTrackID, key: RenderKey, chunkStart: Time, generation: UInt64
  init(trackID: CMPersistentTrackID, key: RenderKey, chunkStart: Time, generation: UInt64) {
    self.trackID = trackID; self.key = key; self.chunkStart = chunkStart; self.generation = generation
  }
}

/// One boundary walk for both native instructions and render units. Coverage edges
/// are loaded-media details and remain the composition builder's responsibility.
extension RenderPlan {
  func unitBoundaries() throws -> [Time] {
    var points = [Time.zero, duration]
    func collect(_ nodes: [RenderNode]) throws {
      for node in nodes {
        points.append(max(.zero, min(duration, node.start)))
        points.append(max(.zero, min(duration, try node.end)))
        try collect(node.children)
      }
    }
    try collect(roots)
    return Array(Set(points)).sorted()
  }
}

/// Check faults cannot alter the application, even if its environment inherits one.
enum RenderFault {
  static var environment: [String: String] {
    guard URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == "ebcheck" else { return [:] }
    return ProcessInfo.processInfo.environment
  }
  static func value(_ name: String) -> String? { environment[name] }
  static func on(_ name: String) -> Bool { value(name) == "1" }
}

/// All preview decisions read the same thread-bound snapshots as the live engine.
public enum RenderOverrides {
  public static func active(_ instruction: FrameInstruction) -> Bool {
    let ignore = RenderFault.value("EB_FAULT_RENDER_BYPASS_IGNORE")
    let color = ColorPreviewStore.shared.snapshot(), motion = MotionPreviewStore.shared.snapshot()
    let kit = KitPreviewStore.shared.snapshot(), keyer = KeyerViewStore.shared.snapshot()
    if ignore != "color", color.compareConversion != nil { return true }
    func visit(_ roots: [CompositorNode]) -> Bool {
      for root in roots {
        let node = root.node
        if ignore != "motion", motion.states[node.itemID] != nil { return true }
        if ignore != "kit", kit.states[node.itemID] != nil { return true }
        for effect in node.effects {
          let key = ColorPreviewStore.Key(itemID: node.itemID, effectID: effect.id)
          if ignore != "color", color.effects[key] != nil { return true }
          if ignore != "keyer", keyer.views[.init(itemID: node.itemID, effectID: effect.id)] != nil { return true }
          if ignore != "face", FaceMaskViewStore.shared.value(itemID: node.itemID, effectID: effect.id) != .off { return true }
        }
        if visit(root.children) { return true }
      }
      return false
    }
    return visit(instruction.roots)
  }
}

/// Codable mirrors contain picture inputs only. Process-local track IDs, preview
/// state, audio and diagnostic counters never enter the content address.
enum RenderIdentity {
  struct Stamp: Codable, Sendable {
    var path: String, device: Int32, inode: UInt64, size: Int64
    var modifiedSeconds, modifiedNanos, changedSeconds, changedNanos: Int64
    init(_ path: String, _ s: SourceFileStamp) {
      self.path = path; device = s.device; inode = s.inode; size = s.size
      modifiedSeconds = s.modifiedSeconds; modifiedNanos = s.modifiedNanos
      changedSeconds = s.changedSeconds; changedNanos = s.changedNanos
    }
    func verify() throws -> Bool {
      let current = try SourceFileStamp.read(URL(fileURLWithPath: path))
      return try canonical(self) == canonical(Stamp(path, current))
    }
  }
  struct Cube: Codable, Sendable {
    var reference: String, digest: String, path: String?, diskDigest: String?
    func verify(resources: RenderResources) throws -> Bool {
      guard resources.cubes[reference]?.digest == digest else { return false }
      if let path { return try CubeLUT.digest(Data(contentsOf: URL(fileURLWithPath: path))) == diskDigest }
      return true
    }
  }
  struct Segment: Codable {
    var asset: Asset
    var start, duration, sourceIn: Time
    var transforms: [Transform], components: MediaComponents
    var retime: RetimeMap?
    var fullClipStart, fullClipDuration: Time?
    init(_ s: RenderSegment, origin: Time, drop: String?) throws {
      asset = s.asset
      // The original picture is independent of proxy jobs, transcripts and audio metadata.
      asset.proxy = nil; asset.proxyCancelled = nil; asset.proxyRequestedSize = nil; asset.proxyFailure = nil
      asset.transcripts = []; asset.audioTracks = []
      asset.identity.hintSessionID = nil; asset.identity.resourceIdentifier = nil; asset.identity.fileReferenceURL = nil
      start = try s.start - origin; duration = s.duration; sourceIn = s.sourceIn
      transforms = s.transforms; components = s.components; retime = s.retime
      fullClipStart = try s.fullClipStart.map { try $0 - origin }; fullClipDuration = s.fullClipDuration
      if drop == "retime" { retime = nil }
      if drop == "transform" { transforms = [] }
    }
  }
  struct TransitionValue: Codable {
    var kind: TransitionKind, color: [Double]?, direction: TransitionDirection?, motion: TransitionMotion
    var whipBlur: Double, start: Time, duration: Time, outgoingID: UUID?, incomingID: UUID?
    /// FX-ZOOM: present for a zoom-through only, so every other transition's key is byte-identical to before.
    var amount: Double?
    init(_ t: RenderTransition, origin: Time) throws {
      kind = t.kind; color = t.color; direction = t.direction; motion = t.motion; whipBlur = t.whipBlur
      amount = t.kind == .zoomThrough ? t.amount : nil
      start = try t.start - origin; duration = t.duration; outgoingID = t.outgoingID; incomingID = t.incomingID
    }
  }
  struct Node: Codable {
    var itemID: UUID, start: Time, duration: Time, lane: Int, transform: Transform, effects: [Effect]
    var children: [Node], legacyEffectOrder: Bool?, inputProfile: InputProfile, inputProfileSource: String?
    var contentStart: Time, retime: RetimeMap?, animation: [KeyTrack], frame: PictureFrame?
    var itemStart, itemEnd: Time, videoFades: FadePair?, suspendedEdges: Int
    var title: TitleContent?, transition: TransitionValue?, opaqueBlack: Bool, segment: Segment?
    /// FX-PUNCH: Blur Punch-In rows draw a look the keys alone don't name; absent (nil) for every other node.
    var blurPunchIn: [MoveRow]?
    init(_ n: RenderNode, segments: [Int: RenderSegment], origin: Time, drop: String?) throws {
      itemID = n.itemID; start = try n.start - origin; duration = n.duration; lane = n.lane
      transform = n.transform; effects = n.effects
      children = try n.children.map { try Node($0, segments: segments, origin: origin, drop: drop) }
      legacyEffectOrder = n.legacyEffectOrder; inputProfile = n.inputProfile; inputProfileSource = n.inputProfileSource
      contentStart = n.contentStart; retime = n.retime; animation = n.animation; frame = n.frame
      itemStart = try n.itemStart - origin; itemEnd = try n.itemEnd - origin
      videoFades = n.videoFades; suspendedEdges = n.suspendedEdges.rawValue; title = n.title
      transition = try n.transition.map { try TransitionValue($0, origin: origin) }; opaqueBlack = n.opaqueBlack
      segment = try n.segmentOrder.flatMap { segments[$0] }.map { try Segment($0, origin: origin, drop: drop) }
      if drop == "transform" { transform = Transform() }
      if drop == "retime" { retime = nil }
      let punches = n.moves?.rows.filter { row in
        if case .move(let r) = row.spec { return row.enabled && r.kind == .blurPunchIn }; return false } ?? []
      if !punches.isEmpty { blurPunchIn = punches }
    }
  }
  struct CaptionWord: Codable { var word: TranscriptWord, start, end: Time }
  struct CaptionPageValue: Codable { var start, end: Time, words: [CaptionWord] }
  struct CaptionValue: Codable { var style: CaptionStyle, rate: FrameRate, pages: [CaptionPageValue] }
  struct FaceValue: Codable {
    var item: UUID, frameKey: FaceFrameKey?, targets: [FaceTarget], digest: String?, records: [Data]?
  }
  private static let emptyTeethBitmapDigest=TeethModels.hex(Data())
  private enum TeethRecord: Encodable { case found(String, Double), missing(String), uncovered }
  private enum HandRecord: Encodable { case found(HandFrame), uncovered }
  private enum SpotRecord: Encodable { case found(SpotTrackFrame, header: SpotTrackHeader?), missing(String), uncovered }
  struct Payload: Codable {
    var nodes: [Node], stamps: [Stamp], cubes: [Cube], faces: [FaceValue], settings: Settings
    var chunkOffset, chunkDuration: Time, captions: CaptionValue?, format: String, renderer: String
  }
  struct Inputs: Sendable {
    var key: RenderKey, stamps: [Stamp], cubes: [Cube], blocked: String?
    func verify(resources: RenderResources) throws -> Bool {
      for stamp in stamps { if try !stamp.verify() { return false } }
      for cube in cubes { if try !cube.verify(resources: resources) { return false } }
      return true
    }
  }
  static func canonical<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
  }
  static func active(_ nodes: [RenderNode], at time: Time) throws -> [RenderNode] {
    try nodes.compactMap { node in
      guard node.start <= time, try node.end > time else { return nil }
      var copy = node; copy.children = try active(node.children, at: time); return copy
    }
  }
  static func flattened(_ nodes: [RenderNode]) -> [RenderNode] { nodes.flatMap { [$0] + flattened($0.children) } }
  static func plain(_ nodes: [RenderNode], plan: RenderPlan, captions: CaptionFrameTable?, range: Range<Time>) -> Bool {
    func hasPicture(_ n: RenderNode) -> Bool {
      if n.title != nil || n.transition != nil || n.opaqueBlack { return true }
      if let order = n.segmentOrder, let segment = plan.segments.first(where: { $0.order == order }),
        segment.components != .audioOnly, segment.asset.kind != .audioOnly { return true }
      return n.children.contains(where: hasPicture)
    }
    let picture = nodes.filter(hasPicture)
    guard picture.count == 1, let n = picture.first, n.children.isEmpty, let order = n.segmentOrder,
      let segment = plan.segments.first(where: { $0.order == order }), segment.asset.kind != .audioOnly,
      segment.components != .audioOnly, !ColorPipeline.active(n.effects), n.transform == Transform(),
      n.animation.isEmpty, n.retime == nil, n.transition == nil, n.title == nil,
      n.videoFades == nil, n.frame == nil, !n.opaqueBlack else { return false }
    return captions?.pages.contains { $0.end > range.lowerBound && $0.start < range.upperBound } != true
  }
  static func diskDigest(_ url: URL) throws -> String { CubeLUT.digest(try Data(contentsOf: url)) }
  static func capture(project: Project, plan: RenderPlan, nodes: [RenderNode], resources: RenderResources,
    captions: CaptionFrameTable?, unitStart: Time, start: Time, duration: Time, profile: RenderKeyProfile? = nil, faults: [String: String]? = nil, cubeDigest: (URL) throws -> String = diskDigest) throws -> Inputs {
    let faults = faults ?? RenderFault.environment
    let drop = faults["EB_FAULT_RENDER_KEY_DROP"], slow = faults["EB_FAULT_RENDER_SLOW_KEY"] == "1"
    let captureStart = profile?.now()
    let walkStart = profile?.now()
    let segments = Dictionary(uniqueKeysWithValues: plan.segments.map { ($0.order, $0) })
    let all = flattened(nodes), ids = Set(all.map(\.itemID)), end = try start + duration
    profile?.add("walks", since: walkStart)
    var blocked: [String] = [], stamps: [Stamp] = [], cubes: [Cube] = []
    let assets = all.compactMap { $0.segmentOrder.flatMap { segments[$0]?.asset } }
    let stampStart = profile?.now()
    // GLASS: a glass title's shape-pass movie is part of its picture (its file identity enters the key; the glass code's
    // revision rides in `renderer`, the build's own identity).
    for path in Set(assets.map(\.path) + assets.compactMap(GlassTitles.companionPath(of:))).sorted() {
      do { stamps.append(Stamp(path, try SourceFileStamp.read(URL(fileURLWithPath: path)))) }
      catch { blocked.append("Source unavailable: \(URL(fileURLWithPath: path).lastPathComponent)") }
    }
    profile?.add("stamps", since: stampStart)
    for asset in assets where asset.status != .online { blocked.append("Media offline: \(URL(fileURLWithPath: asset.path).lastPathComponent)") }
    for issue in resources.issues where ids.contains(issue.itemID) { blocked.append("\(issue.name): \(issue.reason)") }
    let cubeStart = profile?.now()
    for ref in all.flatMap(\.effects).filter(\.enabled).compactMap({ effect -> LUTReference? in
      if case .customLUT(let r) = effect.payload, r.enabled { return r }; return nil
    }).sorted(by: { $0.digest < $1.digest }) {
      guard !cubes.contains(where: { $0.reference == ref.digest }) else { continue }
      guard let cube = resources.cubes[ref.digest] else { blocked.append("LUT missing: \(ref.title)"); continue }
      var disk: String?, path: String?
      if let package = resources.packageRoot {
        let url = package.appendingPathComponent(ref.path); path = url.path
        do {
          disk = try cubeDigest(url)
          if disk != cube.digest { blocked.append("LUT changed on disk: \(ref.title)") }
        } catch { blocked.append("LUT unavailable: \(ref.title)") }
      }
      if cube.digest != ref.digest { blocked.append("LUT revision changed: \(ref.title)") }
      cubes.append(Cube(reference: ref.digest, digest: cube.digest, path: path, diskDigest: disk))
    }
    profile?.add("cubes", since: cubeStart)
    var root = project; root.timelineHistory = []
    let gapStart = profile?.now()
    let gaps = resources.faces.incomplete(project: root, range: .init(start: start, end: end)).filter { ids.contains($0.itemID) }
    profile?.add("incomplete", since: gapStart)
    if !gaps.isEmpty { blocked.append("Face reading incomplete for \(Set(gaps.map(\.itemID)).count) clips") }
    let itemsStart = profile?.now()
    let items = Dictionary(uniqueKeysWithValues: FacePrerequisites.items(project).map { ($0.id, $0) })
    profile?.add("walks", since: itemsStart)
    var faces: [FaceValue] = []
    for node in all {
      guard let item = items[node.itemID] else { continue }
      let targets = FacePrerequisites.targets(item)
      guard !targets.isEmpty else { continue }
      var records: [Data] = [], digest = RenderRecordDigest(), time = start
      // Incomplete chunks stay dotted and cannot be played or rendered. Their
      // marker cannot equal a completed digest, and completion always re-plans.
      let incomplete = gaps.contains { $0.itemID == item.id }
      let readers = incomplete ? [] : targets.map {
        (resources.faces.reader(for: $0, itemID: item.id, offsetForChecks: faults["EB_FAULT_RENDER_FACE_READER_OFFSET"] == "1"),FacePrerequisites.needsTeeth(item,target:$0))
      }
      while !incomplete && time < end {
        let content = try node.contentTime(at: time)
        for (reader,needsTeeth) in readers {
          let lookupStart = profile?.now()
          let lookup = reader.frame(at: content)
          profile?.add("lookup", since: lookupStart)
          let encodeStart = profile?.now()
          if slow { records.append(try canonical(lookup)) } else { try digest.append(lookup, kind: 1) }
          if needsTeeth,drop != "teeth" {
            let teeth: TeethRecord
            switch lookup {
            case .found(let f):
              if let t=f.teeth {
                if let reason=t.reason {teeth = .missing(reason)}
                else {teeth = .found(t.bitmap?.digest ?? emptyTeethBitmapDigest,t.gain)}
              } else {teeth = .uncovered}
            case .missing(let reason):teeth = .missing(reason)
            case .uncovered:teeth = .uncovered
            }
            if slow { records.append(try canonical(teeth)) } else { try digest.append(teeth,kind:4) }
          }
          profile?.add("records", since: encodeStart)
        }
        let handStart = profile?.now()
        let hand = resources.faces.handFrame(itemID: item.id, at: content)
        profile?.add("hand-lookup", since: handStart)
        let handEncodeStart = profile?.now()
        switch hand {
        case .found(let frame):
          if slow { records.append(try canonical(frame)) } else { try digest.append(HandRecord.found(frame), kind: 2) }
        case .uncovered:
          if !slow { try digest.append(HandRecord.uncovered, kind: 2) }
        }
        profile?.add("records", since: handEncodeStart)
        for effect in item.effects where effect.enabled {
          if case .heal(let heal) = effect.payload {
            for spot in heal.spots where spot.enabled {
              let spotStart = profile?.now()
              let lookup = resources.faces.spotFrame(itemID: item.id, effectID: effect.id, spotID: spot.id, at: content)
              profile?.add("lookup", since: spotStart)
              let spotEncodeStart = profile?.now()
              switch lookup {
              case .found(let frame, let header):
                if slow { records.append(try canonical(frame)); records.append(try canonical(header)) }
                else { try digest.append(SpotRecord.found(frame, header: header), kind: 3) }
              case .missing(let reason):
                if slow { records.append(try canonical(reason)) } else { try digest.append(SpotRecord.missing(reason), kind: 3) }
              case .uncovered:
                if slow { records.append(try canonical("uncovered")) } else { try digest.append(SpotRecord.uncovered, kind: 3) }
              }
              profile?.add("records", since: spotEncodeStart)
            }
          }
        }
        time = try time + plan.settings.frameRate.frame
      }
      faces.append(FaceValue(item: item.id, frameKey: FacePrerequisites.frameKey(item: item, project: project), targets: targets,
        digest: incomplete ? "incomplete" : (slow ? nil : digest.finish()), records: slow && !incomplete ? records : nil))
    }

    let captionValue: CaptionValue? = try captions.flatMap { table in
      let pages = table.pages.filter { $0.end > start && $0.start < end }
      guard !pages.isEmpty else { return nil }
      return CaptionValue(style: table.style, rate: table.frameRate, pages: try pages.map { page in
        CaptionPageValue(start: try page.start - unitStart, end: try page.end - unitStart,
          words: try page.words.map { CaptionWord(word: $0.word, start: try $0.start - unitStart, end: try $0.end - unitStart) })
      })
    }
    var payload = Payload(nodes: try nodes.map { try Node($0, segments: segments, origin: unitStart, drop: drop) }, stamps: stamps,
      cubes: cubes, faces: faces, settings: project.settings, chunkOffset: try start - unitStart,
      chunkDuration: duration, captions: captionValue, format: RenderFormat.identity, renderer: rendererIdentity)
    if drop == "faces" { payload.faces = [] }
    if drop == "cube" { payload.cubes = [] }
    if drop == "chunk" { payload.chunkOffset = .zero }
    if let format = faults["EB_FAULT_RENDER_FORMAT"] { payload.format += format }
    if let renderer = faults["EB_FAULT_RENDER_IDENTITY"] { payload.renderer += renderer }
    let payloadStart = profile?.now()
    let key = RenderKey(digest: try canonical(payload))
    profile?.add("payload+SHA", since: payloadStart)
    profile?.add("capture", since: captureStart)
    return Inputs(key: key, stamps: stamps, cubes: cubes,
      blocked: blocked.isEmpty ? nil : Array(Set(blocked)).sorted().joined(separator: "; "))
  }
  /// The image containing Core is the application/ebcheck binary in this package.
  /// LC_UUID is stable across launches and changes with every renderer build.
  static let rendererIdentity: String = {
    guard let header = _dyld_get_image_header(0), header.pointee.magic == MH_MAGIC_64 else { return "unavailable-build-uuid" }
    let h = UnsafeRawPointer(header).assumingMemoryBound(to: mach_header_64.self)
    var command = UnsafeRawPointer(h).advanced(by: MemoryLayout<mach_header_64>.size)
    for _ in 0..<h.pointee.ncmds {
      let load = command.assumingMemoryBound(to: load_command.self).pointee
      if load.cmd == LC_UUID {
        let uuid = command.assumingMemoryBound(to: uuid_command.self).pointee.uuid
        return withUnsafeBytes(of: uuid) { $0.map { String(format: "%02x", $0) }.joined() }
      }
      guard load.cmdsize >= MemoryLayout<load_command>.size else { break }
      command = command.advanced(by: Int(load.cmdsize))
    }
    return "unavailable-build-uuid"
  }()
}

/// Check-only split; nil at every call site outside the explicitly enabled measurement.
final class RenderKeyProfile {
  private var totals: [String: Double] = [:]
  func now() -> Double { ProcessInfo.processInfo.systemUptime }
  func add(_ name: String, since start: Double?) { if let start { totals[name, default: 0] += now() - start } }
  func report() {
    for name in totals.keys.sorted() { print(String(format: "  REPORT RN-COST split %@ ms=%.3f", name, totals[name]! * 1000)) }
  }
}


/// Codable drives the field list. Container counts, field names, primitive tags and
/// little-endian lengths make the byte stream unambiguous without formatting numbers.
/// Only ordered record values enter this encoder; no Dictionary or Set is encoded.
private final class RenderRecordEncoder: Encoder, SingleValueEncodingContainer {
  var codingPath: [any CodingKey] { [] }
  var userInfo: [CodingUserInfoKey: Any] { [:] }
  // A new stored field automatically disables the bulk path; Codable then
  // includes it. This is type metadata, held only by this record encoder.
  private let pointFieldsAreXY = Mirror(reflecting: FacePoint(x: 0, y: 0)).children.map { $0.label } == ["x", "y"]
  private var storage: UnsafeMutableRawPointer
  private var capacity = 4096
  private(set) var count = 0
  init() { storage = .allocate(byteCount: 4096, alignment: 8) }
  deinit { storage.deallocate() }
  private func reserve(_ extra: Int) {
    guard extra > capacity - count else { return }
    let size = max(capacity * 2, count + extra)
    let next = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
    next.copyMemory(from: storage, byteCount: count)
    storage.deallocate(); storage = next; capacity = size
  }
  func clear() { count = 0 }
  func tag(_ value: UInt8) {
    reserve(1); storage.storeBytes(of: value, toByteOffset: count, as: UInt8.self); count += 1
  }
  func word(_ value: UInt64) {
    reserve(8)
    var v = value.littleEndian
    withUnsafeBytes(of: &v) { storage.advanced(by: count).copyMemory(from: $0.baseAddress!, byteCount: 8) }
    count += 8
  }
  func string(_ value: String) {
    word(UInt64(value.utf8.count))
    var value = value
    value.withUTF8 { bytes in
      guard !bytes.isEmpty else { return }
      reserve(bytes.count)
      storage.advanced(by: count).copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
      count += bytes.count
    }
  }
  func countSlot(_ value: UInt8) -> Int {
    tag(value); let offset = count; word(0); return offset
  }
  func increment(_ offset: Int) {
    // Offsets (rather than pointers) survive buffer growth. Counts are little endian.
    for i in 0..<8 {
      let pointer = storage.advanced(by: offset + i)
      let value = pointer.load(as: UInt8.self) &+ 1
      pointer.storeBytes(of: value, as: UInt8.self)
      if value != 0 { break }
    }
  }
  func withBytes<T>(_ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
    try body(UnsafeRawBufferPointer(start: storage, count: count))
  }
  func value<T: Encodable>(_ value: T) throws {
    if pointFieldsAreXY, T.self == [FacePoint].self, let points = value as? [FacePoint] {
      // Point tag 0x12 has exactly two tagged fields, x then y. The field-list
      // guard above sends any added field through Codable instead. Separate
      // hull arrays keep their lengths; coordinates retain primitive type tags.
      tag(0x11); word(UInt64(points.count))
      for point in points {
        tag(0x12)
        tag(0x78); try encode(point.x) // x
        tag(0x79); try encode(point.y) // y
      }
      return
    }
    try value.encode(to: self)
  }
  func container<K: CodingKey>(keyedBy: K.Type) -> KeyedEncodingContainer<K> {
    KeyedEncodingContainer(Fields<K>(encoder: self, slot: countSlot(0x10)))
  }
  func unkeyedContainer() -> any UnkeyedEncodingContainer { Values(encoder: self, slot: countSlot(0x11)) }
  func singleValueContainer() -> any SingleValueEncodingContainer { self }
  func encodeNil() throws { tag(0) }
  func encode(_ value: Bool) throws { tag(1); tag(value ? 1 : 0) }
  func encode(_ value: String) throws { tag(2); string(value) }
  func encode(_ value: Double) throws {
    guard value.isFinite else { throw EditError.invalid("Non-finite face record") }
    tag(3); word(value.bitPattern)
  }
  func encode(_ value: Float) throws {
    guard value.isFinite else { throw EditError.invalid("Non-finite face record") }
    tag(4); word(UInt64(value.bitPattern))
  }
  func encode(_ value: Int) throws { tag(5); word(UInt64(bitPattern: Int64(value))) }
  func encode(_ value: Int8) throws { tag(6); word(UInt64(bitPattern: Int64(value))) }
  func encode(_ value: Int16) throws { tag(7); word(UInt64(bitPattern: Int64(value))) }
  func encode(_ value: Int32) throws { tag(8); word(UInt64(bitPattern: Int64(value))) }
  func encode(_ value: Int64) throws { tag(9); word(UInt64(bitPattern: Int64(value))) }
  func encode(_ value: UInt) throws { tag(10); word(UInt64(value)) }
  func encode(_ value: UInt8) throws { tag(11); word(UInt64(value)) }
  func encode(_ value: UInt16) throws { tag(12); word(UInt64(value)) }
  func encode(_ value: UInt32) throws { tag(13); word(UInt64(value)) }
  func encode(_ value: UInt64) throws { tag(14); word(UInt64(value)) }
  func encode<T: Encodable>(_ value: T) throws { try self.value(value) }

  private struct Fields<K: CodingKey>: KeyedEncodingContainerProtocol {
    let encoder: RenderRecordEncoder, slot: Int
    var codingPath: [any CodingKey] { [] }
    func field(_ key: K) { encoder.increment(slot); encoder.string(key.stringValue) }
    mutating func encodeNil(forKey key: K) throws { field(key); try encoder.encodeNil() }
    mutating func encode(_ value: Bool, forKey key: K) throws { field(key); try encoder.encode(value) }
    mutating func encodeIfPresent(_ value: Bool?, forKey key: K) throws {
      field(key); if let value { encoder.tag(0x20); try encoder.encode(value) } else { try encoder.encodeNil() }
    }
    mutating func encode(_ value: String, forKey key: K) throws { field(key); try encoder.encode(value) }
    mutating func encodeIfPresent(_ value: String?, forKey key: K) throws {
      field(key); if let value { encoder.tag(0x20); try encoder.encode(value) } else { try encoder.encodeNil() }
    }
    mutating func encode(_ value: Double, forKey key: K) throws { field(key); try encoder.encode(value) }
    mutating func encodeIfPresent(_ value: Double?, forKey key: K) throws {
      field(key); if let value { encoder.tag(0x20); try encoder.encode(value) } else { try encoder.encodeNil() }
    }
    mutating func encode(_ value: Float, forKey key: K) throws { field(key); try encoder.encode(value) }
    mutating func encodeIfPresent(_ value: Float?, forKey key: K) throws {
      field(key); if let value { encoder.tag(0x20); try encoder.encode(value) } else { try encoder.encodeNil() }
    }
    mutating func encode(_ value: Int, forKey key: K) throws { field(key); try encoder.encode(value) }
    mutating func encodeIfPresent(_ value: Int?, forKey key: K) throws {
      field(key); if let value { encoder.tag(0x20); try encoder.encode(value) } else { try encoder.encodeNil() }
    }
    mutating func encode(_ value: Int8, forKey key: K) throws { field(key); try encoder.encode(value) }
    mutating func encodeIfPresent(_ value: Int8?, forKey key: K) throws {
      field(key); if let value { encoder.tag(0x20); try encoder.encode(value) } else { try encoder.encodeNil() }
    }
    mutating func encode(_ value: Int16, forKey key: K) throws { field(key); try encoder.encode(value) }
    mutating func encodeIfPresent(_ value: Int16?, forKey key: K) throws {
      field(key); if let value { encoder.tag(0x20); try encoder.encode(value) } else { try encoder.encodeNil() }
    }
    mutating func encode(_ value: Int32, forKey key: K) throws { field(key); try encoder.encode(value) }
    mutating func encodeIfPresent(_ value: Int32?, forKey key: K) throws {
      field(key); if let value { encoder.tag(0x20); try encoder.encode(value) } else { try encoder.encodeNil() }
    }
    mutating func encode(_ value: Int64, forKey key: K) throws { field(key); try encoder.encode(value) }
    mutating func encodeIfPresent(_ value: Int64?, forKey key: K) throws {
      field(key); if let value { encoder.tag(0x20); try encoder.encode(value) } else { try encoder.encodeNil() }
    }
    mutating func encode(_ value: UInt, forKey key: K) throws { field(key); try encoder.encode(value) }
    mutating func encodeIfPresent(_ value: UInt?, forKey key: K) throws {
      field(key); if let value { encoder.tag(0x20); try encoder.encode(value) } else { try encoder.encodeNil() }
    }
    mutating func encode(_ value: UInt8, forKey key: K) throws { field(key); try encoder.encode(value) }
    mutating func encodeIfPresent(_ value: UInt8?, forKey key: K) throws {
      field(key); if let value { encoder.tag(0x20); try encoder.encode(value) } else { try encoder.encodeNil() }
    }
    mutating func encode(_ value: UInt16, forKey key: K) throws { field(key); try encoder.encode(value) }
    mutating func encodeIfPresent(_ value: UInt16?, forKey key: K) throws {
      field(key); if let value { encoder.tag(0x20); try encoder.encode(value) } else { try encoder.encodeNil() }
    }
    mutating func encode(_ value: UInt32, forKey key: K) throws { field(key); try encoder.encode(value) }
    mutating func encodeIfPresent(_ value: UInt32?, forKey key: K) throws {
      field(key); if let value { encoder.tag(0x20); try encoder.encode(value) } else { try encoder.encodeNil() }
    }
    mutating func encode(_ value: UInt64, forKey key: K) throws { field(key); try encoder.encode(value) }
    mutating func encodeIfPresent(_ value: UInt64?, forKey key: K) throws {
      field(key); if let value { encoder.tag(0x20); try encoder.encode(value) } else { try encoder.encodeNil() }
    }
    mutating func encode<T: Encodable>(_ value: T, forKey key: K) throws { field(key); try encoder.encode(value) }
    mutating func encodeIfPresent<T: Encodable>(_ value: T?, forKey key: K) throws {
      field(key); if let value { encoder.tag(0x20); try encoder.encode(value) } else { try encoder.encodeNil() }
    }
    mutating func nestedContainer<N: CodingKey>(keyedBy: N.Type, forKey key: K) -> KeyedEncodingContainer<N> {
      field(key); return encoder.container(keyedBy: keyedBy)
    }
    mutating func nestedUnkeyedContainer(forKey key: K) -> any UnkeyedEncodingContainer {
      field(key); return encoder.unkeyedContainer()
    }
    mutating func superEncoder() -> any Encoder { encoder }
    mutating func superEncoder(forKey key: K) -> any Encoder { field(key); return encoder }
  }
  private struct Values: UnkeyedEncodingContainer {
    let encoder: RenderRecordEncoder, slot: Int
    var codingPath: [any CodingKey] { [] }
    var count = 0
    mutating func next() { count += 1; encoder.increment(slot) }
    mutating func encodeNil() throws { next(); try encoder.encodeNil() }
    mutating func encode(_ value: Bool) throws { next(); try encoder.encode(value) }
    mutating func encode(_ value: String) throws { next(); try encoder.encode(value) }
    mutating func encode(_ value: Double) throws { next(); try encoder.encode(value) }
    mutating func encode(_ value: Float) throws { next(); try encoder.encode(value) }
    mutating func encode(_ value: Int) throws { next(); try encoder.encode(value) }
    mutating func encode(_ value: Int8) throws { next(); try encoder.encode(value) }
    mutating func encode(_ value: Int16) throws { next(); try encoder.encode(value) }
    mutating func encode(_ value: Int32) throws { next(); try encoder.encode(value) }
    mutating func encode(_ value: Int64) throws { next(); try encoder.encode(value) }
    mutating func encode(_ value: UInt) throws { next(); try encoder.encode(value) }
    mutating func encode(_ value: UInt8) throws { next(); try encoder.encode(value) }
    mutating func encode(_ value: UInt16) throws { next(); try encoder.encode(value) }
    mutating func encode(_ value: UInt32) throws { next(); try encoder.encode(value) }
    mutating func encode(_ value: UInt64) throws { next(); try encoder.encode(value) }
    mutating func encode<T: Encodable>(_ value: T) throws { next(); try encoder.encode(value) }
    mutating func nestedContainer<N: CodingKey>(keyedBy: N.Type) -> KeyedEncodingContainer<N> {
      next(); return encoder.container(keyedBy: keyedBy)
    }
    mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer { next(); return encoder.unkeyedContainer() }
    mutating func superEncoder() -> any Encoder { next(); return encoder }
  }
}

/// One streaming hash per face value, with a boundary and type for every record.
private struct RenderRecordDigest {
  private var hasher = SHA256()
  private let encoder = RenderRecordEncoder()
  mutating func append<T: Encodable>(_ value: T, kind: UInt8) throws {
    encoder.clear()
    encoder.tag(kind)
    try encoder.value(value)
    var length = UInt64(encoder.count).littleEndian
    withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
    encoder.withBytes { hasher.update(bufferPointer: $0) }
  }
  mutating func finish() -> String { hasher.finalize().map { String(format: "%02x", $0) }.joined() }
}
