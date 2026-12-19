import CoreMedia
import Foundation

public enum EditError: Error, CustomStringConvertible {
  case invalid(String)
  public var description: String {
    if case .invalid(let s) = self { return s }
    return "Invalid edit"
  }
}

/// Rational seconds with checked arithmetic. No rounded Core Media arithmetic is used for edits.
public struct Time: Codable, Hashable, Comparable, Sendable {
  public let value: Int64
  public let timescale: Int32
  private init(canonical value: Int64, scale: Int32) {
    self.value = value
    self.timescale = scale
  }
  public init(_ value: Int64, _ timescale: Int32 = 1) throws {
    self = try Self.checked(Int128(value), Int128(timescale))
  }
  public init(_ time: CMTime) throws {
    guard time.isNumeric else { throw EditError.invalid("Non-numeric time") }
    try self.init(time.value, time.timescale)
  }
  private static func checked(_ value: Int128, _ scale: Int128) throws -> Time {
    guard scale > 0 else { throw EditError.invalid("Time timescale must be positive") }
    var a = value.magnitude
    var b = UInt128(scale)
    while b != 0 { (a, b) = (b, a % b) }
    let divisor = Int128(max(a, 1))
    if let v = Int64(exactly: value / divisor), let s = Int32(exactly: scale / divisor) { return Time(canonical: v, scale: s) }
    return try approximated(value / divisor, scale / divisor)
  }
  /// One flick = 1/705,600,000 s. It divides every frame duration (24, 25, 30, 48, 50, 60, 120 fps and the
  /// 1001-based NTSC rates) and every common sample rate, so frame boundaries stay exact.
  static let flicks: Int128 = 705_600_000
  /// A fraction too fine for an Int32 timescale (an odd playhead time through a speed change, Chris 11/30) is
  /// rounded to the nearest flick instead of stopping the app. Exact results are unchanged: this runs only
  /// where the old code threw "Rational time overflow".
  private static func approximated(_ value: Int128, _ scale: Int128) throws -> Time {
    let negative = value < 0, magnitude = value.magnitude, s = UInt128(scale), f = UInt128(flicks)
    let whole = magnitude / s, rest = magnitude % s
    let (wholeFlicks, o1) = whole.multipliedReportingOverflow(by: f)
    let (restFlicks, o2) = rest.multipliedReportingOverflow(by: f)
    guard !o1, !o2 else { throw EditError.invalid("Rational time overflow") }
    let (total, o3) = wholeFlicks.addingReportingOverflow((restFlicks + s / 2) / s)
    guard !o3, let signed = Int128(exactly: total) else { throw EditError.invalid("Rational time overflow") }
    var g = total, b = f
    while b != 0 { (g, b) = (b, g % b) }
    let d = Int128(max(g, 1))
    guard let v = Int64(exactly: (negative ? -signed : signed) / d), let ts = Int32(exactly: flicks / d) else {
      throw EditError.invalid("Rational time overflow")
    }
    return Time(canonical: v, scale: ts)
  }
  public static let zero = Time(canonical: 0, scale: 1)
  public var cmTime: CMTime { CMTime(value: value, timescale: timescale) }
  public static func < (a: Time, b: Time) -> Bool {
    Int128(a.value) * Int128(b.timescale) < Int128(b.value) * Int128(a.timescale)
  }
  public static func + (a: Time, b: Time) throws -> Time {
    try checked(
      Int128(a.value) * Int128(b.timescale) + Int128(b.value) * Int128(a.timescale),
      Int128(a.timescale) * Int128(b.timescale))
  }
  public static func - (a: Time, b: Time) throws -> Time {
    try checked(
      Int128(a.value) * Int128(b.timescale) - Int128(b.value) * Int128(a.timescale),
      Int128(a.timescale) * Int128(b.timescale))
  }
  public static func * (a: Time, b: Int64) throws -> Time {
    try checked(Int128(a.value) * Int128(b), Int128(a.timescale))
  }
  public func scaled(by numerator: Int64, over denominator: Int64) throws -> Time {
    try Self.checked(Int128(value) * Int128(numerator), Int128(timescale) * Int128(denominator))
  }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(c.decode(Int64.self, forKey: .value), c.decode(Int32.self, forKey: .timescale))
  }
}
public struct FrameRate: Codable, Hashable, Sendable {
  public var numerator: Int32
  public var denominator: Int32
  public init(_ numerator: Int32, _ denominator: Int32 = 1) {
    precondition(numerator > 0 && denominator > 0)
    var a = numerator
    var b = denominator
    while b != 0 { (a, b) = (b, a % b) }
    self.numerator = numerator / a
    self.denominator = denominator / a
  }
  public static let ntsc = FrameRate(30000, 1001)
  public static let presets = [
    FrameRate(24000, 1001), FrameRate(24), FrameRate(25), .ntsc, FrameRate(30), FrameRate(60),
  ]
  public var frame: Time {
    get throws {
      guard numerator > 0, denominator > 0 else { throw EditError.invalid("Invalid frame rate") }
      return try Time(Int64(denominator), numerator)
    }
  }
  public func time(_ frames: Int64) throws -> Time { try frame * frames }
  public func isAligned(_ time: Time) -> Bool {
    guard numerator > 0, denominator > 0 else { return false }
    return (Int128(time.value) * Int128(numerator)) % (Int128(time.timescale) * Int128(denominator))
      == 0
  }
  public func floor(_ time: Time) throws -> Time {
    guard numerator > 0, denominator > 0 else { throw EditError.invalid("Invalid frame rate") }
    let scaled = Int128(time.value) * Int128(numerator)
    let divisor = Int128(time.timescale) * Int128(denominator)
    let quotient = scaled / divisor - (scaled < 0 && scaled % divisor != 0 ? 1 : 0)
    guard let frames = Int64(exactly: quotient) else {
      throw EditError.invalid("Frame count overflow")
    }
    return try self.time(frames)
  }
}
public struct Settings: Codable, Equatable, Sendable {
  public var width: Int
  public var height: Int
  public var frameRate: FrameRate
  public var colorSpace = "Rec.709"
  public init(width: Int = 3840, height: Int = 2160, frameRate: FrameRate = .ntsc) {
    self.width = width
    self.height = height
    self.frameRate = frameRate
  }
  public static let presets = [
    Settings(width: 1920, height: 1080), Settings(), Settings(width: 5952, height: 3136),
    Settings(width: 1080, height: 1920), Settings(width: 1080, height: 1080),
  ]
}
public enum AudioRole: String, Codable, Sendable { case dialogue, music, effects }
public enum MediaKind: String, Codable, Sendable {
  case videoAudio, videoOnly, audioOnly, stillImage
}
public enum MediaStatus: String, Codable, Sendable { case online, offline, needsConfirmation }
public struct AudioTrackInfo: Codable, Equatable, Sendable {
  public var index: Int
  public var channelCount: Int
  public var sampleRate: Double
  public var meanDB: Double
  public var silent: Bool { meanDB < -80 }
  public init(index: Int, channelCount: Int, sampleRate: Double, meanDB: Double) {
    self.index = index
    self.channelCount = channelCount
    self.sampleRate = sampleRate
    self.meanDB = meanDB
  }
}
public struct MediaIdentity: Codable, Equatable, Sendable {
  public var fileSize: Int64
  public var modificationDate: Date
  public var duration: Time
  public var resourceIdentifier: String?
  public var fileReferenceURL: String?
  public var volumeUUIDString: String?
  public var fileIdentifier: UInt64?
  /// Transient hints are valid only for this launch/session, never durable matching keys.
  public var hintSessionID: UUID?
  public init(
    fileSize: Int64, modificationDate: Date, duration: Time, resourceIdentifier: String? = nil,
    fileReferenceURL: String? = nil, volumeUUIDString: String? = nil,
    fileIdentifier: UInt64? = nil, hintSessionID: UUID? = nil
  ) {
    self.fileSize = fileSize
    self.modificationDate = modificationDate
    self.duration = duration
    self.resourceIdentifier = resourceIdentifier
    self.fileReferenceURL = fileReferenceURL
    self.volumeUUIDString = volumeUUIDString
    self.fileIdentifier = fileIdentifier
    self.hintSessionID = hintSessionID
  }
}
public struct Asset: Codable, Equatable, Identifiable, Sendable {
  public var transcripts: [Transcript] = []
  public var alpha: AlphaMode?
  public var generated: GeneratedSource?
  public var buildMarks: BuildMarks?
  public var verifiedMedia = MediaVerification()
  public var startTimecode: SourceTimecode?
  public var timecodeInspected: Bool?
  public var inputProfile: InputProfile?
  public var inputProfileOverride: InputProfile?
  public var inputProfileSource: String?
  public var proxy: ProxyReference?
  public var proxyCancelled: Bool?
  public var proxyRequestedSize: ProxySize?
  public var proxyFailure: String?
  public var id = UUID()
  public var path: String
  public var identity: MediaIdentity
  public var kind: MediaKind
  public var duration: Time
  public var width: Int
  public var height: Int
  public var frameRate: FrameRate?
  public var codec: String
  public var audioTracks: [AudioTrackInfo]
  public var role: AudioRole
  public var status: MediaStatus = .online
  public var sourceDuration: Time? { kind == .stillImage ? nil : duration }
  public var defaultVoiceTrack: Int? { audioTracks.first(where: { !$0.silent })?.index }
  public var defaultEnabledTracks: [Int] {
    if buildMarks != nil { return [] }
    if kind == .audioOnly && audioTracks.count == 1 { return [audioTracks[0].index] }
    return defaultVoiceTrack.map { [$0] } ?? []
  }
  public init(
    path: String, identity: MediaIdentity, kind: MediaKind, duration: Time, width: Int = 0,
    height: Int = 0, frameRate: FrameRate? = nil, codec: String = "",
    audioTracks: [AudioTrackInfo] = [], role: AudioRole? = nil
  ) {
    self.path = path
    self.identity = identity
    self.kind = kind
    self.duration = duration
    self.width = width
    self.height = height
    self.frameRate = frameRate
    self.codec = codec
    self.audioTracks = audioTracks
    self.role =
      role ?? ImportAudioRole.infer(kind: kind, path: path, codec: codec, tracks: audioTracks)
  }
  private enum CodingKeys: String, CodingKey { case id, path, identity, kind, duration, width, height, codec, audioTracks, role, status, startTimecode, timecodeInspected, inputProfile, inputProfileOverride, inputProfileSource, proxy, proxyCancelled, proxyRequestedSize, proxyFailure, frameRate, alpha, generated, transcripts, buildMarks }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    path = try c.decode(String.self, forKey: .path)
    identity = try c.decode(MediaIdentity.self, forKey: .identity)
    kind = try c.decode(MediaKind.self, forKey: .kind)
    duration = try c.decode(Time.self, forKey: .duration)
    width = try c.decode(Int.self, forKey: .width)
    height = try c.decode(Int.self, forKey: .height)
    codec = try c.decode(String.self, forKey: .codec)
    audioTracks = try c.decode([AudioTrackInfo].self, forKey: .audioTracks)
    role = try c.decode(AudioRole.self, forKey: .role)
    status = try c.decode(MediaStatus.self, forKey: .status)
    startTimecode = try c.decodeIfPresent(SourceTimecode.self, forKey: .startTimecode)
    timecodeInspected = try c.decodeIfPresent(Bool.self, forKey: .timecodeInspected)
    inputProfile = try c.decodeIfPresent(InputProfile.self, forKey: .inputProfile)
    inputProfileOverride = try c.decodeIfPresent(InputProfile.self, forKey: .inputProfileOverride)
    inputProfileSource = try c.decodeIfPresent(String.self, forKey: .inputProfileSource)
    proxy = try c.decodeIfPresent(ProxyReference.self, forKey: .proxy)
    proxyCancelled = try c.decodeIfPresent(Bool.self, forKey: .proxyCancelled)
    proxyRequestedSize = try c.decodeIfPresent(ProxySize.self, forKey: .proxyRequestedSize)
    proxyFailure = try c.decodeIfPresent(String.self, forKey: .proxyFailure)
    frameRate = try c.decodeIfPresent(FrameRate.self, forKey: .frameRate)
    alpha = try c.decodeIfPresent(AlphaMode.self, forKey: .alpha)
    generated = try c.decodeIfPresent(GeneratedSource.self, forKey: .generated)
    buildMarks = try c.decodeIfPresent(BuildMarks.self, forKey: .buildMarks)
    transcripts = try c.decodeIfPresent([Transcript].self, forKey: .transcripts) ?? []
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(path, forKey: .path)
    try c.encode(identity, forKey: .identity)
    try c.encode(kind, forKey: .kind)
    try c.encode(duration, forKey: .duration)
    try c.encode(width, forKey: .width)
    try c.encode(height, forKey: .height)
    try c.encode(codec, forKey: .codec)
    try c.encode(audioTracks, forKey: .audioTracks)
    try c.encode(role, forKey: .role)
    try c.encode(status, forKey: .status)
    try c.encodeIfPresent(startTimecode, forKey: .startTimecode)
    try c.encodeIfPresent(timecodeInspected, forKey: .timecodeInspected)
    try c.encodeIfPresent(inputProfile, forKey: .inputProfile)
    try c.encodeIfPresent(inputProfileOverride, forKey: .inputProfileOverride)
    try c.encodeIfPresent(inputProfileSource, forKey: .inputProfileSource)
    try c.encodeIfPresent(proxy, forKey: .proxy)
    try c.encodeIfPresent(proxyCancelled, forKey: .proxyCancelled)
    try c.encodeIfPresent(proxyRequestedSize, forKey: .proxyRequestedSize)
    try c.encodeIfPresent(proxyFailure, forKey: .proxyFailure)
    try c.encodeIfPresent(frameRate, forKey: .frameRate)
    try c.encodeIfPresent(alpha, forKey: .alpha)
    try c.encodeIfPresent(generated, forKey: .generated)
    try c.encodeIfPresent(buildMarks, forKey: .buildMarks)
    if !transcripts.isEmpty { try c.encode(transcripts, forKey: .transcripts) }
  }

}
public struct Transform: Codable, Equatable, Sendable {
  public var x = 0.0, y = 0.0, scaleX = 1.0, scaleY = 1.0, rotation = 0.0
  public var cropTop = 0.0, cropBottom = 0.0, cropLeft = 0.0, cropRight = 0.0, opacity = 1.0
  public init() {}
}
public enum MediaComponents: String, Codable, Sendable { case videoAndAudio, videoOnly, audioOnly }
public struct AssetClip: Codable, Equatable, Sendable {
  public var assetID: UUID
  public var sourceIn: Time
  public var enabledAudioTracks: [Int]
  public var volumeDB: Double
  public var volumeKeys: [Keyframe]?
  public var components: MediaComponents
  public var roleOverride: AudioRole?
  public var retime: RetimeMap?
  /// FX-DUCK: the music clip's "duck under voice" setting (nil on every older project; the dip is derived, never stored).
  public var ducking: MusicDucking?
  public init(
    assetID: UUID, sourceIn: Time = .zero, enabledAudioTracks: [Int] = [], volumeDB: Double = 0,
    components: MediaComponents = .videoAndAudio
  ) {
    self.assetID = assetID
    self.sourceIn = sourceIn
    self.enabledAudioTracks = enabledAudioTracks
    self.volumeDB = volumeDB
    self.components = components
  }
  public func effectiveRole(in project: Project) -> AudioRole? {
    roleOverride ?? project.assets.first(where: { $0.id == assetID })?.role
  }
}
public indirect enum ItemContent: Codable, Equatable, Sendable {
  case asset(AssetClip)
  case gap
  case compound(Sequence)
  case storyline(Sequence)
  case title(TitleContent)
  private enum Keys: String, CodingKey { case kind, clip, sequence, title }
  private enum Kind: String, Codable { case assetClip, gap, compound, connectedStoryline, title }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: Keys.self)
    switch try c.decode(Kind.self, forKey: .kind) {
    case .assetClip: self = .asset(try c.decode(AssetClip.self, forKey: .clip))
    case .title: self = .title(try c.decode(TitleContent.self, forKey: .title))
    case .gap: self = .gap
    case .compound: self = .compound(try c.decode(Sequence.self, forKey: .sequence))
    case .connectedStoryline: self = .storyline(try c.decode(Sequence.self, forKey: .sequence))
    }
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: Keys.self)
    switch self {
    case .asset(let clip):
      try c.encode(Kind.assetClip, forKey: .kind)
      try c.encode(clip, forKey: .clip)
    case .title(let title):
      try c.encode(Kind.title, forKey: .kind)
      try c.encode(title, forKey: .title)
    case .gap: try c.encode(Kind.gap, forKey: .kind)
    case .compound(let s):
      try c.encode(Kind.compound, forKey: .kind)
      try c.encode(s, forKey: .sequence)
    case .storyline(let s):
      try c.encode(Kind.connectedStoryline, forKey: .kind)
      try c.encode(s, forKey: .sequence)
    }
  }
}
public struct TimelineItem: Codable, Equatable, Identifiable, Sendable {
  public var id = UUID()
  public var name: String
  public var duration: Time
  public var content: ItemContent
  /// Offset into compound/connected-storyline content; asset source in is in AssetClip.
  public var sequenceIn: Time = .zero
  public var enabled = true
  public var captionSource: Bool?
  public var legacyEffectOrder: Bool?
  public var effects: [Effect] = []
  public var transform = Transform()
  public var connected: [ConnectedItem] = []
  /// WO-05 MM-01: Transform/Crop/Opacity keyframes (content time), focus point and PiP frame.
  /// Decoded if present and encoded ONLY when non-empty / non-nil, so an untouched item keeps its v3 JSON shape.
  public var animation: [KeyTrack] = []
  public var moves: [MoveRow] = []
  public var focus: FocusPoint? = nil
  public var audioFades: FadePair? = nil
  public var videoFades: FadePair? = nil
  public var frame: PictureFrame? = nil
  public init(name: String = "Clip", duration: Time, content: ItemContent) {
    self.name = name
    self.duration = duration
    self.content = content
  }
  private enum CodingKeys: String, CodingKey { case id, name, duration, content, sequenceIn, enabled, effects, transform, connected, legacyEffectOrder, customLUT, animation, moves, focus, frame, audioFades, videoFades, captionSource }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    name = try c.decode(String.self, forKey: .name)
    duration = try c.decode(Time.self, forKey: .duration)
    content = try c.decode(ItemContent.self, forKey: .content)
    sequenceIn = try c.decodeIfPresent(Time.self, forKey: .sequenceIn) ?? .zero
    enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    effects = try c.decodeIfPresent([Effect].self, forKey: .effects) ?? []
    transform = try c.decodeIfPresent(Transform.self, forKey: .transform) ?? Transform()
    connected = try c.decodeIfPresent([ConnectedItem].self, forKey: .connected) ?? []
    animation = try c.decodeIfPresent([KeyTrack].self, forKey: .animation) ?? []
    moves = try c.decodeIfPresent([MoveRow].self, forKey: .moves) ?? []
    focus = try c.decodeIfPresent(FocusPoint.self, forKey: .focus)
    frame = try c.decodeIfPresent(PictureFrame.self, forKey: .frame)
    audioFades = try c.decodeIfPresent(FadePair.self, forKey: .audioFades)
    videoFades = try c.decodeIfPresent(FadePair.self, forKey: .videoFades)
    captionSource = try c.decodeIfPresent(Bool.self, forKey: .captionSource)
    legacyEffectOrder = try c.decodeIfPresent(Bool.self, forKey: .legacyEffectOrder)
    let raw = try c.decodeIfPresent([LegacyShape].self, forKey: .effects) ?? []
    if raw.contains(where: { $0.kind == nil }) { legacyEffectOrder = true }
    for index in effects.indices where raw[index].id == nil {
      effects[index].id = Effect.migratedID(itemID: id, kind: effects[index].payload.kind, index: index)
    }
    if let lut = try c.decodeIfPresent(LUTReference.self, forKey: .customLUT) {
      effects.append(Effect(id: Effect.migratedID(itemID: id, kind: "custom_lut", index: effects.count), name: "Custom LUT 1", payload: .customLUT(lut)))
    }
  }
  private struct LegacyShape: Decodable { var kind: String?; var id: UUID? }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encode(duration, forKey: .duration)
    try c.encode(content, forKey: .content)
    try c.encode(sequenceIn, forKey: .sequenceIn)
    try c.encode(enabled, forKey: .enabled)
    try c.encode(effects, forKey: .effects)
    try c.encode(transform, forKey: .transform)
    try c.encode(connected, forKey: .connected)
    try c.encodeIfPresent(captionSource, forKey: .captionSource)
    try c.encodeIfPresent(legacyEffectOrder, forKey: .legacyEffectOrder)
    if !animation.isEmpty { try c.encode(animation, forKey: .animation) }
    if !moves.isEmpty { try c.encode(moves, forKey: .moves) }
    try c.encodeIfPresent(focus, forKey: .focus)
    try c.encodeIfPresent(frame, forKey: .frame)
    try c.encodeIfPresent(audioFades, forKey: .audioFades)
    try c.encodeIfPresent(videoFades, forKey: .videoFades)
  }
  public static func gap(_ duration: Time) -> TimelineItem {
    TimelineItem(name: "Gap", duration: duration, content: .gap)
  }
  public static func clip(_ asset: Asset, rate: FrameRate, duration: Time? = nil) throws
    -> TimelineItem
  {
    try TimelineItem(
      name: URL(fileURLWithPath: asset.path).lastPathComponent,
      duration: duration
        ?? (asset.kind == .stillImage
          ? rate.time(
            (Int64(rate.numerator) * 4 + Int64(rate.denominator) / 2) / Int64(rate.denominator))
          : rate.floor(asset.duration)),
      content: .asset(
        AssetClip(
          assetID: asset.id, enabledAudioTracks: asset.defaultEnabledTracks,
          components: asset.kind == .audioOnly ? .audioOnly : .videoAndAudio)))
  }
}
public struct ConnectedItem: Codable, Equatable, Identifiable, Sendable {
  public var id: UUID { item.id }
  public var parentID: UUID
  public var anchor: Time
  public var lane: Int
  public var item: TimelineItem
  public init(parentID: UUID, anchor: Time, lane: Int, item: TimelineItem) {
    self.parentID = parentID
    self.anchor = anchor
    self.lane = lane
    self.item = item
  }
}
public struct Sequence: Codable, Equatable, Identifiable, Sendable {
  public var id = UUID()
  public var items: [TimelineItem]
  public var transitions: [Transition] = []
  public init(items: [TimelineItem] = [], transitions: [Transition] = []) { self.items = items; self.transitions = transitions }
  private enum CodingKeys: String, CodingKey { case id, items, transitions }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    items = try c.decode([TimelineItem].self, forKey: .items)
    transitions = try c.decodeIfPresent([Transition].self, forKey: .transitions) ?? []
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id); try c.encode(items, forKey: .items)
    if !transitions.isEmpty { try c.encode(transitions, forKey: .transitions) }
  }
  public var duration: Time { get throws { try items.reduce(.zero) { try $0 + $1.duration } } }
  public func location(at time: Time) throws -> (index: Int, offset: Time)? {
    var start = Time.zero
    for (i, item) in items.enumerated() {
      if try time >= start && time < start + item.duration { return (i, try time - start) }
      start = try start + item.duration
    }
    return nil
  }
  public func start(of index: Int) throws -> Time {
    try items.prefix(index).reduce(.zero) { try $0 + $1.duration }
  }
}
/// Transient, never encoded, never part of equality (a decoded v3 project with notes still equals its re-open).
public struct TransientNotes: Equatable, Sendable {
  public var values: [String] = []
  public init(_ values: [String] = []) { self.values = values }
  public static func == (a: TransientNotes, b: TransientNotes) -> Bool { true }
}
public struct Project: Codable, Equatable, Sendable {
  /// WO-05 D9/MM-08: v4 adds keyframes, focus and frame on TimelineItem. v3 → v4 is the identity plus
  /// defaults; an older build refuses a v4 file instead of silently stripping its moves on save.
  public static let currentVersion = 10
  public var version = Project.currentVersion
  private var transientMigrationNotes = TransientNotes()
  /// MM-08: what the v3 → v4 decode clamped (expected empty; no UI ever wrote an out-of-range value).
  /// Lane 2 shows these in the status bar on open. Never encoded.
  public var migrationNotes: [String] {
    get { transientMigrationNotes.values }
    set { transientMigrationNotes.values = newValue }
  }
  public var wordFixes: [WordFix] = []
  public var captionBreaks: [CaptionBreak] = []
  public var captions: CaptionTrack?
  public var notes: [ViewerNote] = []
  public var looks: [Look] = []
  public var id = UUID()
  public var name: String
  public var settings: Settings
  public var assets: [Asset] = []
  public var root = Sequence()
  public var timelineHistory: [UUID] = []
  public var timelineForward: [UUID] = []
  public var clipAppearance = ClipAppearance()
  public var viewerMedia: ViewerMedia = .proxy
  public var proxySize: ProxySize = .longEdge1920
  public var formatSource: ProjectFormatSource = .automatic
  public init(name: String = "Untitled") {
    self.name = name
    self.settings = Settings()
  }
  public init(name: String = "Untitled", settings: Settings) {
    self.name = name
    self.settings = settings
    self.formatSource = .explicit
  }
  private enum CodingKeys: String, CodingKey {
    case version, id, name, settings, assets, root, timelineHistory, timelineForward,
      clipAppearance,
      formatSource, viewerMedia, proxySize, looks, wordFixes, captionBreaks, captions, notes
  }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = try c.decode(Int.self, forKey: .version)
    if version > Self.currentVersion && !W3Fault.on("EB_FAULT_W3_LATE_VERSION") {
      throw EditError.invalid("This project was saved by a newer Edit Better (project format \(version)); this copy opens formats 1 to \(Self.currentVersion). Nothing was changed.")
    }
    wordFixes = try c.decodeIfPresent([WordFix].self, forKey: .wordFixes) ?? []
    captionBreaks = try c.decodeIfPresent([CaptionBreak].self, forKey: .captionBreaks) ?? []
    captions = try c.decodeIfPresent(CaptionTrack.self, forKey: .captions)
    notes = try c.decodeIfPresent([ViewerNote].self, forKey: .notes) ?? []
    looks = try c.decodeIfPresent([Look].self, forKey: .looks) ?? []
    id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    name = try c.decode(String.self, forKey: .name)
    settings = try c.decode(Settings.self, forKey: .settings)
    assets = try c.decode([Asset].self, forKey: .assets)
    root = try c.decode(Sequence.self, forKey: .root)
    timelineHistory = try c.decodeIfPresent([UUID].self, forKey: .timelineHistory) ?? []
    timelineForward = try c.decodeIfPresent([UUID].self, forKey: .timelineForward) ?? []
    formatSource =
      try c.decodeIfPresent(ProjectFormatSource.self, forKey: .formatSource) ?? .explicit
    clipAppearance =
      try c.decodeIfPresent(ClipAppearance.self, forKey: .clipAppearance) ?? ClipAppearance()
    viewerMedia = try c.decodeIfPresent(ViewerMedia.self, forKey: .viewerMedia) ?? .proxy
    proxySize = try c.decodeIfPresent(ProxySize.self, forKey: .proxySize) ?? .longEdge1920
    if version < 4 {
      // WO05-SOL-01: the clamp sizes its bounds from the canvas, so a damaged older file (a zero or
      // negative size, a zero frame rate, version 0) gets the plain refusal here, before it runs.
      try Self.validateFormat(version: version, settings: settings)
      migrationNotes = MotionModel.clampStaticTransforms(&root, settings: settings, assets: assets)
    }
    try Self.validateFormat(version: version, settings: settings)
    try KitValidation.requireFormat(self)
    try KeyerValidation.requireFormat(self)
    try KeyerValidation.normalizeDecoded(&self)
    migrationNotes += TransitionRules.reconcile(&self)
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(version, forKey: .version)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encode(settings, forKey: .settings)
    try c.encode(assets, forKey: .assets)
    try c.encode(root, forKey: .root)
    try c.encode(timelineHistory, forKey: .timelineHistory)
    try c.encode(timelineForward, forKey: .timelineForward)
    try c.encode(clipAppearance, forKey: .clipAppearance)
    try c.encode(formatSource, forKey: .formatSource)
    try c.encode(viewerMedia, forKey: .viewerMedia)
    try c.encode(proxySize, forKey: .proxySize)
    try c.encode(looks, forKey: .looks)
    if !wordFixes.isEmpty { try c.encode(wordFixes, forKey: .wordFixes) }
    if !captionBreaks.isEmpty { try c.encode(captionBreaks, forKey: .captionBreaks) }
    if !notes.isEmpty { try c.encode(notes, forKey: .notes) }
    try c.encodeIfPresent(captions, forKey: .captions)
  }
  /// The format number and the canvas every later step relies on: a known version, a canvas whose
  /// sides are above zero and a frame rate above zero. Shared by `validate` and the v3 → v4 decode.
  static func validateFormat(version: Int, settings: Settings) throws {
    if version > currentVersion {
      throw EditError.invalid("This project was saved by a newer Edit Better (project format \(version)); this copy opens formats 1 to \(currentVersion). Nothing was changed.")
    }
    guard (1...currentVersion).contains(version), settings.width > 0, settings.height > 0,
      settings.frameRate.numerator > 0,
      settings.frameRate.denominator > 0
    else { throw EditError.invalid("Unsupported project or settings") }
  }
  public func validate() throws {
    try clipAppearance.validate()
    try Self.validateFormat(version: version, settings: settings)
    try KeyerEdits.validateLooks(self)
    for look in looks { guard !look.effects.contains(where: { FaceEdits.isFaceKind($0.payload) || ($0.masks?.masks.contains { if case .face = $0.shape { return true };return false } ?? false) }) else { throw EditError.invalid("face_in_look") } }
    guard Set(looks.map(\.id)).count == looks.count else { throw EditError.invalid("Duplicate Look id") }
    for look in looks {
      for effect in look.effects {
        try effect.validate()
        if case .look = effect.payload { throw EditError.invalid("Nested Looks are not supported") }
      }
    }
    var ids = Set<UUID>()
    let rate = settings.frameRate
    func unique(_ id: UUID) throws {
      guard ids.insert(id).inserted else { throw EditError.invalid("Duplicate stable id") }
    }
    let library = Dictionary(assets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    for asset in assets {
      try unique(asset.id)
      guard asset.path.hasPrefix("/"), asset.kind == .stillImage || asset.duration > .zero,
        asset.identity.duration == asset.duration
      else { throw EditError.invalid("Asset path or duration invalid") }
      if let marks = asset.buildMarks { try marks.validate(asset: asset) }
    }
    func sequence(_ s: Sequence, allowLocalZero: Bool = false) throws {
      try unique(s.id)
      for t in s.transitions { try unique(t.id) }
      _ = try s.duration
      for i in s.items {
        try item(i, allowLocalZero: allowLocalZero)
      }
    }
    func item(_ i: TimelineItem, allowStoryline: Bool = false, allowLocalZero: Bool = false) throws
    {
      try unique(i.id)
      if let map = i.retime {
        _ = try RetimeMap(pieces: map.pieces, frameRate: map.frameRate, preservePitch: map.preservePitch, phase: map.phase)
        guard map.frameRate == rate, map.duration == i.duration else { throw EditError.invalid("invalid_retime_map") }
      }
      for effect in i.effects { try effect.validate() }
      try KeyerEdits.validate(item: i, project: self)
      try FaceEdits.validate(item: i, project: self)
      guard i.duration > .zero, rate.isAligned(i.duration), rate.isAligned(i.sequenceIn),
        i.sequenceIn >= .zero
      else { throw EditError.invalid("Invalid duration or frame alignment") }
      switch i.content {
      case .asset(let clip):
        guard let a = library[clip.assetID] else { throw EditError.invalid("Asset reference or source range invalid") }
        if clip.retime != nil {
          guard a.buildMarks == nil, a.generated == nil, a.kind != .stillImage else { throw EditError.invalid("retime_unsupported") }
        }
        if a.buildMarks == nil {
          let inRange: Bool
          if let map = clip.retime {
            let last = try clip.sourceIn + map.content(atLocal: i.duration - rate.frame)
            inRange = try (a.frameRate ?? rate).floor(last) < a.duration
          } else { inRange = try a.kind == .stillImage || clip.sourceIn + RetimeMap.content(nil, atLocal: i.duration) <= a.duration }
          guard clip.sourceIn >= .zero, rate.isAligned(clip.sourceIn),
            inRange
          else { throw EditError.invalid("Asset reference or source range invalid") }
        }
        if a.buildMarks != nil, !clip.enabledAudioTracks.isEmpty {
          throw BuildMarksError.enabledAudio(itemID: i.id)
        }
        guard Set(clip.enabledAudioTracks).count == clip.enabledAudioTracks.count,
          clip.enabledAudioTracks.allSatisfy({ n in a.audioTracks.contains { $0.index == n } })
        else { throw EditError.invalid("Invalid audio track selection") }
      case .compound(let s), .storyline(let s):
        if case .storyline = i.content, !allowStoryline {
          throw EditError.invalid("Connected storyline must be a connected item")
        }
        guard try i.sequenceIn + i.duration <= s.duration else {
          throw EditError.invalid("Compound range exceeds contents")
        }
        try sequence(s, allowLocalZero: allowStoryline || allowLocalZero)
      case .title(let title): try KitValidation.validate(title)
      case .gap: break
      }
      if allowStoryline && !i.connected.isEmpty {
        throw EditError.invalid("Connections belong on storyline items, not on connected items")
      }
      for c in i.connected {
        guard c.parentID == i.id, c.anchor >= .zero, c.anchor < i.duration,
          rate.isAligned(c.anchor), c.lane != 0 || allowLocalZero
        else { throw EditError.invalid("Connected anchor/parent/lane invalid") }
        if case .gap = c.item.content { throw EditError.invalid("Connected gap is forbidden") }
        try item(c.item, allowStoryline: true)
      }
    }
    try sequence(root)
    var current = root
    for id in timelineHistory {
      let candidates = current.items + current.items.flatMap { $0.connected.map(\.item) }
      guard let found = candidates.first(where: { $0.id == id }) else {
        throw EditError.invalid("Invalid compound history")
      }
      switch found.content {
      case .compound(let s), .storyline(let s): current = s
      default: throw EditError.invalid("Invalid sequence history")
      }
    }
    try MotionModel.validate(self)
    try KitValidation.validate(self)
    try StepThreeEdits.validate(project: self)
  }
}
