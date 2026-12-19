import Foundation

public enum FadeShape: String, Codable, Equatable, Sendable, CaseIterable {
  case linear, sCurve = "s_curve", plus3dB = "plus_3db", minus3dB = "minus_3db"
}
public enum FadeMedia: String, Codable, Sendable { case audio, video }
public enum FadeEdge: String, Codable, Sendable { case `in`, out }
public struct Fade: Codable, Equatable, Sendable {
  public var length: Time
  public var hidden: Time
  public var shape: FadeShape
  public init(length: Time, hidden: Time = .zero, shape: FadeShape = .sCurve) {
    self.length = length; self.hidden = hidden; self.shape = shape
  }
}
public struct FadePair: Codable, Equatable, Sendable {
  public var fadeIn: Fade?, fadeOut: Fade?
  public init(fadeIn: Fade? = nil, fadeOut: Fade? = nil) { self.fadeIn = fadeIn; self.fadeOut = fadeOut }
}
public struct FadeEdgeSet: OptionSet, Equatable, Sendable {
  public let rawValue: Int
  public init(rawValue: Int) { self.rawValue = rawValue }
  public static let head = Self(rawValue: 1), tail = Self(rawValue: 2)
}
public enum TransitionKind: String, Codable, Sendable { case crossDissolve = "cross_dissolve", dipToColor = "dip_to_color", slide, push, zoomThrough = "zoom_through" }
/// FX-ZOOM E2: the zoom-through's two knobs. `amount` = how far the picture zooms at the cut (1.2x to 4x); the blur strength
/// rides in `Transition.whipBlur` (0 to 2, 1 = default). Both are saved for a zoom-through only.
public enum TransitionZoom {
  public static let defaultAmount = 2.5
  public static let amountRange = 1.2...4.0
  public static let blurRange = 0.0...2.0
  public static let defaultSeconds = 0.4
  public static let oneSidedMessage = "bad_request: Zoom Through needs a clip on both sides of the cut, so it can't go at the very start or end."
}
public enum TransitionDirection: String, Codable, Sendable { case left, right, up, down }
public enum TransitionMotion: String, Codable, Sendable { case smooth, whip }
public struct Transition: Codable, Equatable, Identifiable, Sendable {
  public var id: UUID
  public var outgoing: UUID?, incoming: UUID?
  public var duration: Time
  public var kind: TransitionKind
  public var color: [Double]?
  public var direction: TransitionDirection?
  public var audioCrossfade: Bool
  public var fadeInType: FadeShape, fadeOutType: FadeShape
  public var motion: TransitionMotion
  public var whipBlur: Double
  /// Zoom-through only: the zoom at the cut (TransitionZoom.amountRange); every other kind keeps the default.
  public var amount: Double
  public init(id: UUID = UUID(), outgoing: UUID? = nil, incoming: UUID? = nil, duration: Time,
              kind: TransitionKind = .crossDissolve, color: [Double]? = nil, direction: TransitionDirection? = nil,
              audioCrossfade: Bool = true, fadeInType: FadeShape = .sCurve, fadeOutType: FadeShape = .sCurve,
              motion: TransitionMotion = .smooth, whipBlur: Double = 1, amount: Double = TransitionZoom.defaultAmount) {
    self.id = id; self.outgoing = outgoing; self.incoming = incoming; self.duration = duration
    self.kind = kind; self.color = color; self.direction = direction; self.audioCrossfade = audioCrossfade
    self.fadeInType = fadeInType; self.fadeOutType = fadeOutType; self.motion = motion; self.whipBlur = whipBlur; self.amount = amount
  }
  private enum CodingKeys: String, CodingKey { case id, outgoing, incoming, duration, kind, color, direction, audioCrossfade, fadeInType, fadeOutType, motion, whipBlur, amount }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    outgoing = try c.decodeIfPresent(UUID.self, forKey: .outgoing); incoming = try c.decodeIfPresent(UUID.self, forKey: .incoming)
    duration = try c.decode(Time.self, forKey: .duration); kind = try c.decode(TransitionKind.self, forKey: .kind)
    color = try c.decodeIfPresent([Double].self, forKey: .color); direction = try c.decodeIfPresent(TransitionDirection.self, forKey: .direction)
    audioCrossfade = try c.decodeIfPresent(Bool.self, forKey: .audioCrossfade) ?? true
    fadeInType = try c.decodeIfPresent(FadeShape.self, forKey: .fadeInType) ?? .sCurve
    fadeOutType = try c.decodeIfPresent(FadeShape.self, forKey: .fadeOutType) ?? .sCurve
    motion = try c.decodeIfPresent(TransitionMotion.self, forKey: .motion) ?? .smooth
    whipBlur = try c.decodeIfPresent(Double.self, forKey: .whipBlur) ?? 1
    amount = try c.decodeIfPresent(Double.self, forKey: .amount) ?? TransitionZoom.defaultAmount
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id); try c.encodeIfPresent(outgoing, forKey: .outgoing); try c.encodeIfPresent(incoming, forKey: .incoming)
    try c.encode(duration, forKey: .duration); try c.encode(kind, forKey: .kind)
    try c.encodeIfPresent(color, forKey: .color); try c.encodeIfPresent(direction, forKey: .direction)
    try c.encode(audioCrossfade, forKey: .audioCrossfade); try c.encode(fadeInType, forKey: .fadeInType); try c.encode(fadeOutType, forKey: .fadeOutType)
    if motion == .whip { try c.encode(motion, forKey: .motion); try c.encode(whipBlur, forKey: .whipBlur) }
    // FX-ZOOM: a zoom-through saves both knobs whatever its motion; every other kind's file bytes are unchanged.
    // (EB_FAULT_FXZ_NOSAVE: checker-only, FXZ-PANEL fail-first: the knobs are not written.)
    if kind == .zoomThrough && !W3Fault.on("EB_FAULT_FXZ_NOSAVE") { try c.encode(whipBlur, forKey: .whipBlur); try c.encode(amount, forKey: .amount) }
  }
}
public struct TransitionPlacement: Equatable, Sendable {
  public var sequencePath: [UUID]
  public var transition: Transition
  public init(sequencePath: [UUID] = [], transition: Transition) { self.sequencePath = sequencePath; self.transition = transition }
}
public enum TitleTemplate: String, Codable, Sendable { case basic, lowerThird = "lower_third", card }
public enum TitleBuild: String, Codable, Sendable { case none, fade, barWipe = "bar_wipe" }
public struct TitleLine: Codable, Equatable, Sendable {
  public var text: String, fontPostScript: String, fontFamily: String
  public var size: Double, color: [Double], tracking: Double
  public init(text: String, fontPostScript: String, fontFamily: String = "Sora", size: Double, color: [Double] = [1,1,1,1], tracking: Double = 0) {
    self.text = text; self.fontPostScript = fontPostScript; self.fontFamily = fontFamily; self.size = size; self.color = color; self.tracking = tracking
  }
}
public struct TitleContent: Codable, Equatable, Sendable {
  public var template: TitleTemplate, lines: [TitleLine], alignment: String, position: [Double]
  public var barColor: [Double]?, plate: Bool, background: [Double]?
  public var buildIn: TitleBuild, buildOut: TitleBuild, buildInSeconds: Double, buildOutSeconds: Double
  public init(template: TitleTemplate, lines: [TitleLine], alignment: String = "center", position: [Double] = [0,0], barColor: [Double]? = nil,
              plate: Bool = false, background: [Double]? = nil, buildIn: TitleBuild = .fade, buildOut: TitleBuild = .fade,
              buildInSeconds: Double = 0.5, buildOutSeconds: Double = 0.5) {
    self.template = template; self.lines = lines; self.alignment = alignment; self.position = position; self.barColor = barColor
    self.plate = plate; self.background = background; self.buildIn = buildIn; self.buildOut = buildOut
    self.buildInSeconds = buildInSeconds; self.buildOutSeconds = buildOutSeconds
  }
}
public enum TitleTemplates {
  public static let gold: [Double] = [252.0/255,188.0/255,4.0/255,1]
  public static let navy: [Double] = [8.0/255,72.0/255,143.0/255,1]
  public static let blue: [Double] = [22.0/255,102.0/255,186.0/255,1]
  public static func make(_ template: TitleTemplate) -> TitleContent {
    switch template {
    case .basic: return TitleContent(template: template, lines: [TitleLine(text: "Title", fontPostScript: "Sora-SemiBold", size: 0.06)])
    case .lowerThird: return TitleContent(template: template, lines: [TitleLine(text: "Name", fontPostScript: "Sora-Bold", size: 0.042), TitleLine(text: "Role", fontPostScript: "Sora-Regular", size: 0.026)], alignment: "left", position: [-0.425,-0.36], barColor: gold, plate: true, buildIn: .barWipe, buildInSeconds: 0.65, buildOutSeconds: 0.4)
    case .card: return TitleContent(template: template, lines: [TitleLine(text: "Title", fontPostScript: "Sora-Bold", size: 0.07)], background: navy)
    }
  }
}
public enum TitleBuildMath {
  public struct Factors: Equatable, Sendable { public var alpha: Double, bar: Double, reveal: Double }
  public static func smooth(_ x: Double) -> Double { let x = min(1,max(0,x)); return x*x*(3-2*x) }
  public static func edge(_ build: TitleBuild, seconds: Double, duration: Double) -> Factors {
    guard duration > 0 else { return Factors(alpha: 1, bar: 1, reveal: 1) }
    switch build {
    case .none: return Factors(alpha: 1, bar: 1, reveal: 1)
    case .fade: return Factors(alpha: smooth(seconds/duration), bar: 1, reveal: 1)
    case .barWipe: return Factors(alpha: 1, bar: smooth(seconds/(6*duration/13)), reveal: smooth((seconds-3*duration/13)/(10*duration/13)))
    }
  }
  public static func factors(_ title: TitleContent, elapsed: Double, remaining: Double) -> Factors {
    let a = edge(title.buildIn, seconds: elapsed, duration: title.buildInSeconds)
    let b = edge(title.buildOut, seconds: remaining, duration: title.buildOutSeconds)
    return Factors(alpha: a.alpha*b.alpha, bar: min(a.bar,b.bar), reveal: min(a.reveal,b.reveal))
  }
}
public struct KitPasteboardPayload: Codable, Equatable, Sendable {
  public static let pasteboardType = "com.editbetter.kit-item"
  public var kind: String, template: TitleTemplate?, transitionKind: TransitionKind?, direction: TransitionDirection?, color: [Double]?, motion: TransitionMotion?
  public init(kind: String, template: TitleTemplate? = nil, transitionKind: TransitionKind? = nil, direction: TransitionDirection? = nil, color: [Double]? = nil, motion: TransitionMotion? = nil) {
    self.kind = kind; self.template = template; self.transitionKind = transitionKind; self.direction = direction; self.color = color; self.motion = motion
  }
}

public enum FadeMath {
  public static func shape(_ shape: FadeShape, _ u: Double) -> Double {
    guard u > 0 else { return 0 }; guard u < 1 else { return 1 }
    switch shape { case .linear: return u; case .sCurve: return (1-cos(.pi*u))/2
    case .plus3dB: return sin(.pi*u/2); case .minus3dB: return 1-cos(.pi*u/2) }
  }
  /// Integer cross products keep the subtraction exact until the final division.
  public static func ratio(_ t: Time, over duration: Time) -> Double {
    Double(Int128(t.value)*Int128(duration.timescale)) / Double(Int128(t.timescale)*Int128(duration.value))
  }
  public static func gain(_ pair: FadePair?, start: Time, end: Time, at t: Time, suspended: FadeEdgeSet = []) -> Double {
    var gain = 1.0
    if let f = pair?.fadeIn, !suspended.contains(.head), let elapsed = try? t-start+f.hidden { gain *= shape(f.shape, ratio(elapsed, over: f.length)) }
    if let f = pair?.fadeOut, !suspended.contains(.tail), let remaining = try? end-t+f.hidden { gain *= shape(f.shape, ratio(remaining, over: f.length)) }
    return gain
  }
  public static func sliced(_ pair: FadePair?, duration: Time, cut: Time) throws -> (FadePair?, FadePair?) {
    guard let pair else { return (nil,nil) }
    var left = pair, right = pair
    left.fadeOut = nil; right.fadeIn = nil
    if var f = pair.fadeIn, try cut+f.hidden < f.length { f.hidden = try f.hidden+cut; right.fadeIn = f }
    if var f = pair.fadeOut, try duration-cut+f.hidden < f.length { f.hidden = try f.hidden+(duration-cut); left.fadeOut = f }
    return (left,right)
  }
  public static func slice(_ original: TimelineItem, left: inout TimelineItem, right: inout TimelineItem, cut: Time) throws {
    (left.audioFades,right.audioFades) = try sliced(original.audioFades, duration: original.duration, cut: cut)
    (left.videoFades,right.videoFades) = try sliced(original.videoFades, duration: original.duration, cut: cut)
  }
}
public struct TransitionRamp: Equatable, Sendable {
  public var start: Time, duration: Time, edit: Time
  public var incoming: Bool, audioCrossfade: Bool, shape: FadeShape
  public init(start: Time, duration: Time, edit: Time, incoming: Bool, audioCrossfade: Bool = true, shape: FadeShape = .sCurve) {
    self.start = start; self.duration = duration; self.edit = edit; self.incoming = incoming; self.audioCrossfade = audioCrossfade; self.shape = shape
  }
  public func gain(at t: Time) -> Double {
    if !audioCrossfade { return incoming ? (t < edit ? 0 : 1) : (t < edit ? 1 : 0) }
    guard let elapsed = try? t-start else { return 0 }
    let p = FadeMath.ratio(elapsed, over: duration)
    return FadeMath.shape(shape, incoming ? p : 1-p)
  }
}
public struct AncestorTerm: Equatable, Sendable {
  public var start: Time, end: Time, audioFades: FadePair?, suspendedEdges: FadeEdgeSet, ramps: [TransitionRamp]
  public init(start: Time, end: Time, audioFades: FadePair? = nil, suspendedEdges: FadeEdgeSet = [], ramps: [TransitionRamp] = []) {
    self.start = start; self.end = end; self.audioFades = audioFades; self.suspendedEdges = suspendedEdges; self.ramps = ramps
  }
  public func gain(at t: Time) -> Double {
    var g = FadeMath.gain(audioFades, start: start, end: end, at: t, suspended: suspendedEdges)
    for ramp in ramps { g *= ramp.gain(at: t) }; return g
  }
}
public typealias AncestorFade = AncestorTerm
public struct AudioEnvelope: Equatable, Sendable {
  public var volumeDB: Double, volumeKeys: [Keyframe]?, itemStart: Time, itemEnd: Time, contentStart: Time
  public var audioFades: FadePair?, ramps: [TransitionRamp], suspendedEdges: FadeEdgeSet, ancestors: [AncestorTerm]
  public var retime: RetimeMap?
  /// FX-DUCK: the derived music dip (RenderPlan.make fills it); one more factor, nil = none.
  public var duck: DuckCurve? = nil
  public init(volumeDB: Double = 0, volumeKeys: [Keyframe]? = nil, itemStart: Time = .zero, itemEnd: Time = .zero, contentStart: Time = .zero,
              audioFades: FadePair? = nil, ramps: [TransitionRamp] = [], suspendedEdges: FadeEdgeSet = [], ancestors: [AncestorTerm] = [], retime: RetimeMap? = nil) {
    self.retime = retime
    self.volumeDB = volumeDB; self.volumeKeys = volumeKeys; self.itemStart = itemStart; self.itemEnd = itemEnd; self.contentStart = contentStart
    self.audioFades = audioFades; self.ramps = ramps; self.suspendedEdges = suspendedEdges; self.ancestors = ancestors
  }
  public static let unity = AudioEnvelope()
  public var isConstant: Bool { (volumeKeys?.isEmpty ?? true) && audioFades == nil && ramps.isEmpty && ancestors.isEmpty && duck == nil }
  public var isUnity: Bool { isConstant && volumeDB == 0 }
  public static func make(item: TimelineItem, itemStart: Time, itemEnd: Time, contentStart: Time,
                          ramps: [TransitionRamp] = [], suspendedEdges: FadeEdgeSet = [], ancestors: [AncestorFade] = [], project: Project) -> AudioEnvelope {
    var db = 0.0, keys: [Keyframe]?
    if case .asset(let clip) = item.content { db = clip.volumeDB; keys = clip.volumeKeys }
    return AudioEnvelope(volumeDB: db, volumeKeys: keys, itemStart: itemStart, itemEnd: itemEnd, contentStart: contentStart,
                         audioFades: item.audioFades, ramps: ramps, suspendedEdges: suspendedEdges, ancestors: ancestors, retime: item.retime)
  }
  public func gain(atTimelineTime t: Time) -> Double {
    if isConstant { return Double(AudioMixPolicy.gain(volumeDB)) }
    var db = volumeDB
    if let keys = volumeKeys, !keys.isEmpty, let tau = try? contentStart + RetimeMap.content(retime, atLocal: t - itemStart) { db = MotionEval.value(keys, at: tau) }
    var g = pow(10,AudioVolume.clamp(db)/20)
    g *= FadeMath.gain(audioFades, start: itemStart, end: itemEnd, at: t, suspended: suspendedEdges)
    for ramp in ramps { g *= ramp.gain(at: t) }
    for term in ancestors { g *= term.gain(at: t) }
    if let duck { g *= duck.gain(at: MotionTime.seconds(t)) }
    return g
  }
  public func gain(sample n: Int64, rate: Int32) -> Double {
    guard let time = try? Time(n,rate) else { return 0 }; return gain(atTimelineTime: time)
  }
  /// All allocation happens at preparation: regions, fades, ramps and ancestor descriptors are
  /// immutable flat arrays. Regions hold key ranges; evaluation borrows the flat keys without
  /// copying an array-owning region on the audio thread. MotionEval remains the shared evaluator.
  public struct Table: Sendable {
    public struct Region: Sendable {
      public var start: Int64, end: Int64, envelope: AudioEnvelope
      public init(start: Int64, end: Int64, envelope: AudioEnvelope) { self.start = start; self.end = end; self.envelope = envelope }
    }
    private struct PreparedRegion: Sendable {
      var start: Int64, end: Int64, volumeDB: Double, keys: Range<Int>, itemStart: Time, contentStart: Time
      var ownFade: Int, ramps: Range<Int>, ancestors: Range<Int>, constant: Bool
      var retime: RetimeMap?
      var duck: DuckCurve?
    }
    private struct FadeTerm: Sendable {
      var start: Time, end: Time, fades: FadePair?, suspended: FadeEdgeSet
      func gain(at time: Time) -> Double { FadeMath.gain(fades,start:start,end:end,at:time,suspended:suspended) }
    }
    private struct Ancestor: Sendable { var fade: Int, ramps: Range<Int> }
    public let rate: Int32
    private let keys: [Keyframe]
    private let prepared: [PreparedRegion], fades: [FadeTerm], ramps: [TransitionRamp], ancestors: [Ancestor]
    public var count: Int { prepared.count }
    public func sampleRange(region: Int) -> Range<Int64> { prepared[region].start..<prepared[region].end }
    public init(regions: [Region], rate: Int32) {
      self.rate = rate
      var keys: [Keyframe] = []
      var prepared: [PreparedRegion] = [], fades: [FadeTerm] = [], ramps: [TransitionRamp] = [], ancestors: [Ancestor] = []
      prepared.reserveCapacity(regions.count)
      for region in regions {
        let envelope = region.envelope, ownFade = fades.count
        fades.append(FadeTerm(start:envelope.itemStart,end:envelope.itemEnd,fades:envelope.audioFades,suspended:envelope.suspendedEdges))
        let rampStart = ramps.count; ramps.append(contentsOf:envelope.ramps); let rampEnd = ramps.count
        let ancestorStart = ancestors.count
        for term in envelope.ancestors {
          let fade = fades.count, start = ramps.count
          fades.append(FadeTerm(start:term.start,end:term.end,fades:term.audioFades,suspended:term.suspendedEdges))
          ramps.append(contentsOf:term.ramps)
          ancestors.append(Ancestor(fade:fade,ramps:start..<ramps.count))
        }
        let keyStart = keys.count; keys.append(contentsOf:envelope.volumeKeys ?? [])
        prepared.append(PreparedRegion(start:region.start,end:region.end,volumeDB:envelope.volumeDB,keys:keyStart..<keys.count,
          itemStart:envelope.itemStart,contentStart:envelope.contentStart,ownFade:ownFade,ramps:rampStart..<rampEnd,
          ancestors:ancestorStart..<ancestors.count,constant:envelope.isConstant,retime:envelope.retime,duck:envelope.duck))
      }
      self.keys = keys; self.prepared = prepared; self.fades = fades; self.ramps = ramps; self.ancestors = ancestors
    }
    public init(_ envelope: AudioEnvelope, rate: Int32) {
      self.init(regions:[Region(start:.min,end:.max,envelope:envelope)],rate:rate)
    }
    public func gain(sample: Int64, region: Int) -> Double {
      let r = prepared[region]
      if r.constant { return Double(AudioMixPolicy.gain(r.volumeDB)) }
      guard let time = try? Time(sample,rate) else { return 0 }
      var db = r.volumeDB
      if !r.keys.isEmpty, let tau = try? r.contentStart + RetimeMap.content(r.retime, atLocal: time - r.itemStart) {
        db = keys.withUnsafeBufferPointer { buffer in
          MotionEval.value(UnsafeBufferPointer(rebasing:buffer[r.keys]),at:tau)
        }
      }
      var gain = pow(10,AudioVolume.clamp(db)/20)
      gain *= fades[r.ownFade].gain(at:time)
      for i in r.ramps { gain *= ramps[i].gain(at:time) }
      for i in r.ancestors {
        let ancestor = ancestors[i]
        var factor = fades[ancestor.fade].gain(at:time)
        for j in ancestor.ramps { factor *= ramps[j].gain(at:time) }
        gain *= factor
      }
      if let duck = r.duck { gain *= duck.gain(at: Double(sample) / Double(rate)) }
      return gain
    }
  }
}

public enum TransitionGeometry {
  public struct Span: Equatable, Sendable {
    public var start: Time, end: Time, edit: Time, before: Time, after: Time
    public var duration: Time { get throws { try end-start } }
    public func progress(at t: Time) throws -> Double { try FadeMath.ratio(t-start, over: duration) }
  }
  public static func frames(_ time: Time, rate: FrameRate) -> Int64 {
    let n = Int128(time.value)*Int128(rate.numerator)/(Int128(time.timescale)*Int128(rate.denominator))
    return Int64(clamping: n)
  }
  public static func endpoints(_ t: Transition, in seq: Sequence) throws -> (Int?,Int?) {
    let a = t.outgoing.flatMap { id in seq.items.firstIndex { $0.id == id } }
    let b = t.incoming.flatMap { id in seq.items.firstIndex { $0.id == id } }
    guard (t.outgoing == nil || a != nil), (t.incoming == nil || b != nil), a != nil || b != nil else { throw EditError.invalid("Transition endpoints missing") }
    if let a, let b { guard b == a+1 else { throw EditError.invalid("Transition endpoints are not adjacent") } }
    else if let b { guard b == 0 || isGap(seq.items[b-1]) else { throw EditError.invalid("Transition lost its head edge") } }
    else if let a { guard a == seq.items.count-1 || isGap(seq.items[a+1]) else { throw EditError.invalid("Transition lost its tail edge") } }
    for i in [a,b].compactMap({$0}) where isGap(seq.items[i]) { throw EditError.invalid("Gap is not a transition endpoint") }
    return (a,b)
  }
  private static func isGap(_ item: TimelineItem) -> Bool { if case .gap = item.content { return true }; return false }
  public static func span(_ t: Transition, in seq: Sequence, rate: FrameRate) throws -> Span {
    let (a,b) = try endpoints(t,in: seq)
    if a != nil, let b {
      let edit = try seq.start(of: b), n = frames(t.duration,rate: rate)
      let before = try rate.time((n+1)/2), after = try rate.time(n/2)
      return try Span(start: edit-before, end: edit+after, edit: edit, before: before, after: after)
    }
    if let b { let start = try seq.start(of:b); return try Span(start:start,end:start+t.duration,edit:start,before:.zero,after:t.duration) }
    guard let a else { throw EditError.invalid("Transition has no endpoint") }
    let end = try seq.start(of:a)+seq.items[a].duration
    return try Span(start:end-t.duration,end:end,edit:end,before:t.duration,after:.zero)
  }
  public static func handles(_ item: TimelineItem, project: Project) throws -> (head: Time, tail: Time) {
    switch item.content {
    case .asset(let clip):
      guard let asset = project.assets.first(where: {$0.id == clip.assetID}) else { throw EditError.invalid("Transition asset missing") }
      if asset.kind == .stillImage { return (try Time(30),try Time(30)) }
      if let map = clip.retime { return try map.edgeHandles(sourceIn: clip.sourceIn, assetDuration: asset.duration) }
      return (clip.sourceIn, try max(.zero, project.settings.frameRate.floor(asset.duration) - clip.sourceIn - RetimeMap.content(nil, atLocal: item.duration)))
    case .compound(let s), .storyline(let s): return (item.sequenceIn,try max(.zero,s.duration-(item.sequenceIn+item.duration)))
    case .title: return (try Time(30),try Time(30))
    case .gap: return (.zero,.zero)
    }
  }
  public static func fits(_ t: Transition, in seq: Sequence, project: Project, accepted: [Transition] = []) throws -> Bool {
    let (a,b) = try endpoints(t,in:seq), span = try span(t,in:seq,rate:project.settings.frameRate)
    if let a, let b {
      guard try span.before <= handles(seq.items[b],project:project).head,
            try span.after <= handles(seq.items[a],project:project).tail,
            try span.start >= seq.start(of:a),
            try span.end <= seq.start(of:b)+seq.items[b].duration else { return false }
    } else if let i = a ?? b { guard t.duration <= seq.items[i].duration else { return false } }
    for old in accepted {
      let other = try self.span(old,in:seq,rate:project.settings.frameRate)
      if span.start < other.end && other.start < span.end { return false }
    }
    return true
  }
  /// One preparation per sequence, outside pointer-move duration trials.
  struct Prepared {
    let seq: Sequence, rate: FrameRate
    let starts: [Time], indices: [UUID:Int], handles: [(head:Time,tail:Time)?]
    init(_ seq:Sequence, project:Project) throws {
      self.seq = seq;rate = project.settings.frameRate
      var starts:[Time] = [],indices:[UUID:Int] = [:],handles:[(head:Time,tail:Time)?] = []
      var cursor = Time.zero
      for (index,item) in seq.items.enumerated() {
        starts.append(cursor);cursor = try cursor + item.duration
        if indices[item.id] == nil { indices[item.id] = index }
        handles.append(try? TransitionGeometry.handles(item,project:project))
      }
      self.starts = starts;self.indices = indices;self.handles = handles
    }
    func endpoints(_ t:Transition) throws -> (Int?,Int?) {
      let a = t.outgoing.flatMap { indices[$0] },b = t.incoming.flatMap { indices[$0] }
      guard (t.outgoing == nil || a != nil), (t.incoming == nil || b != nil), a != nil || b != nil else { throw EditError.invalid("Transition endpoints missing") }
      if let a,let b { guard b == a+1 else { throw EditError.invalid("Transition endpoints are not adjacent") } }
      else if let b { guard b == 0 || isGap(seq.items[b-1]) else { throw EditError.invalid("Transition lost its head edge") } }
      else if let a { guard a == seq.items.count-1 || isGap(seq.items[a+1]) else { throw EditError.invalid("Transition lost its tail edge") } }
      for i in [a,b].compactMap({$0}) where isGap(seq.items[i]) { throw EditError.invalid("Gap is not a transition endpoint") }
      return (a,b)
    }
    func span(_ t:Transition) throws -> Span {
      let (a,b) = try endpoints(t)
      if a != nil,let b {
        let edit = starts[b],n = frames(t.duration,rate:rate)
        let before = try rate.time((n+1)/2),after = try rate.time(n/2)
        return try Span(start:edit-before,end:edit+after,edit:edit,before:before,after:after)
      }
      if let b { let start = starts[b];return try Span(start:start,end:start+t.duration,edit:start,before:.zero,after:t.duration) }
      guard let a else { throw EditError.invalid("Transition has no endpoint") }
      let end = try starts[a]+seq.items[a].duration
      return try Span(start:end-t.duration,end:end,edit:end,before:t.duration,after:.zero)
    }
    func fits(_ t:Transition,accepted:[Span]) -> Bool {
      guard let (a,b) = try? endpoints(t),let span = try? span(t) else { return false }
      if let a,let b {
        guard let incoming = handles[b],let outgoing = handles[a],span.before <= incoming.head,span.after <= outgoing.tail,
          span.start >= starts[a],let end = try? starts[b]+seq.items[b].duration,span.end <= end else { return false }
      } else if let i = a ?? b { guard t.duration <= seq.items[i].duration else { return false } }
      return !accepted.contains { span.start < $0.end && $0.start < span.end }
    }
  }
  public static func ramps(_ t: Transition, in seq: Sequence, rate: FrameRate, itemID: UUID) throws -> [TransitionRamp] {
    guard t.outgoing == itemID || t.incoming == itemID else { return [] }
    let s = try span(t,in:seq,rate:rate), incoming = t.incoming == itemID
    return [TransitionRamp(start:s.start,duration:t.duration,edit:s.edit,incoming:incoming,audioCrossfade:t.audioCrossfade,shape:incoming ? t.fadeInType : t.fadeOutType)]
  }
  public static func suspendedEdges(_ itemID: UUID, in seq: Sequence) -> FadeEdgeSet {
    var edges: FadeEdgeSet = []
    for t in seq.transitions { if t.incoming == itemID { edges.insert(.head) }; if t.outgoing == itemID { edges.insert(.tail) } }; return edges
  }
}

public enum TransitionRules {
  /// Kit-free pointer-move edits do just a recursive scan, without asset dictionaries or arrays.
  public static func hasTransitions(_ seq: Sequence) -> Bool {
    if !seq.transitions.isEmpty { return true }
    func visit(_ item: TimelineItem) -> Bool {
      switch item.content { case .compound(let s), .storyline(let s): if hasTransitions(s) { return true }; default: break }
      for c in item.connected { if visit(c.item) { return true } }; return false
    }
    for item in seq.items { if visit(item) { return true } }; return false
  }
  public static func reconcile(_ project: inout Project) -> [String] {
    guard hasTransitions(project.root) else { return [] }
    let context = project
    var notes: [String] = []
    func sequence(_ seq: inout Sequence) {
      for i in seq.items.indices { item(&seq.items[i]) }
      guard !seq.transitions.isEmpty else { return }
      let rate = context.settings.frameRate
      guard let geometry = try? TransitionGeometry.Prepared(seq,project:context) else { return }
      let ordered = seq.transitions.enumerated().sorted {
        let a = (try? geometry.span($0.element).edit) ?? .zero
        let b = (try? geometry.span($1.element).edit) ?? .zero
        return a == b ? $0.offset < $1.offset : a < b
      }.map(\.element)
      var kept: [Transition] = [], accepted: [TransitionGeometry.Span] = []
      for var t in ordered {
        guard (try? geometry.endpoints(t)) != nil else { notes.append("Transition removed: endpoints are no longer adjacent"); continue }
        // Invalid stored numbers belong to validation, never silently sanitize them here.
        guard rate.isAligned(t.duration), t.duration >= ((try? rate.time(2)) ?? .zero), t.duration <= ((try? Time(30)) ?? .zero) else { kept.append(t); if let span = try? geometry.span(t) { accepted.append(span) }; continue }
        if geometry.fits(t,accepted:accepted) {
          kept.append(t); if let span = try? geometry.span(t) { accepted.append(span) }; continue
        }
        let requested = TransitionGeometry.frames(t.duration,rate:rate)
        var lo: Int64 = 2, hi = requested, best: Int64 = 0
        while lo <= hi {
          let mid = lo+(hi-lo)/2; var trial = t; trial.duration = (try? rate.time(mid)) ?? t.duration
          if geometry.fits(trial,accepted:accepted) { best = mid; lo = mid+1 } else { hi = mid-1 }
        }
        guard best >= 2 else { notes.append("Transition removed: not enough media"); continue }
        if best < requested { t.duration = (try? rate.time(best)) ?? t.duration; notes.append("Transition shortened to \(Timecode.format(t.duration, rate: rate)): not enough media") }
        kept.append(t); if let span = try? geometry.span(t) { accepted.append(span) }
      }
      seq.transitions = kept
    }
    func item(_ i: inout TimelineItem) {
      switch i.content { case .compound(var s): sequence(&s); i.content = .compound(s)
      case .storyline(var s): sequence(&s); i.content = .storyline(s); default: break }
      for j in i.connected.indices { item(&i.connected[j].item) }
    }
    sequence(&project.root); return notes
  }
  public static func bladeAllowed(in seq: Sequence, at time: Time, rate: FrameRate, selection: Set<UUID> = [], all: Bool = false) throws -> Bool {
    for transition in seq.transitions {
      let span = try TransitionGeometry.span(transition,in:seq,rate:rate)
      let affected = all || selection.isEmpty || transition.outgoing.map(selection.contains) == true || transition.incoming.map(selection.contains) == true
      if affected && time > span.start && time < span.end {
        if time == span.edit { return false }
        throw EditError.invalid("Can't blade inside a transition. Move the playhead outside it or delete the transition.")
      }
    }
    return true
  }
  public static func rekeyOutgoing(_ seq: inout Sequence, from: UUID, to: UUID) {
    for i in seq.transitions.indices where seq.transitions[i].outgoing == from { seq.transitions[i].outgoing = to }
  }
  public static func internalTransitions(_ transitions: [Transition], items: [TimelineItem]) -> [Transition] {
    let ids = Set(items.map(\.id))
    return transitions.filter { t in t.outgoing.map(ids.contains) == true && t.incoming.map(ids.contains) == true }
  }
}
public enum IdentityRemap {
  public static func fresh(_ original: TimelineItem) -> (TimelineItem,[UUID:UUID]) {
    var map: [UUID:UUID] = [:]
    func id(_ old: UUID) -> UUID { if let v = map[old] { return v }; let v = UUID(); map[old] = v; return v }
    func collect(_ item: TimelineItem) {
      _ = id(item.id)
      switch item.content { case .compound(let s), .storyline(let s): _ = id(s.id); for t in s.transitions { _ = id(t.id) }; s.items.forEach(collect); default: break }
      item.connected.forEach { collect($0.item) }
    }
    func sequence(_ s: Sequence) -> Sequence {
      var s = s; s.id = id(s.id); s.items = s.items.map(copy)
      s.transitions = s.transitions.map { t in var t = t; t.id = id(t.id); t.outgoing = t.outgoing.map { map[$0] ?? $0 }; t.incoming = t.incoming.map { map[$0] ?? $0 }; return t }; return s
    }
    func copy(_ original: TimelineItem) -> TimelineItem {
      var item = original; item.id = id(original.id)
      switch item.content { case .compound(let s): item.content = .compound(sequence(s)); case .storyline(let s): item.content = .storyline(sequence(s)); default: break }
      item.connected = item.connected.map { c in var c = c; c.parentID = map[c.parentID] ?? item.id; c.item = copy(c.item); return c }; return item
    }
    collect(original); return (copy(original),map)
  }
  public static func transitions(_ transitions: [Transition], through map: [UUID:UUID]) -> [Transition] {
    transitions.compactMap { t in
      guard let a = t.outgoing, let b = t.incoming, let outgoing = map[a], let incoming = map[b] else { return nil }
      var t = t; t.id = UUID(); t.outgoing = outgoing; t.incoming = incoming; return t
    }
  }
}
public enum BreakApartPolicy {
  public static func treatment(of item: TimelineItem, in parent: Sequence) -> [String] {
    var lost: [String] = []
    if !item.effects.isEmpty { lost.append("effects") }
    if item.transform != Transform() { lost.append("Transform") }
    if !item.animation.isEmpty { lost.append("keyframes") }
    if !item.moves.isEmpty { lost.append("moves") }
    if item.frame != nil { lost.append("frame") }
    if item.audioFades != nil { lost.append("audio fades") }
    if item.videoFades != nil { lost.append("video fades") }
    if parent.transitions.contains(where: {$0.outgoing == item.id || $0.incoming == item.id}) { lost.append("parent transitions") }
    if parent.items.contains(where: {$0.connected.contains(where: {$0.id == item.id})}), case .compound(let s) = item.content, !s.transitions.isEmpty { lost.append("internal transitions") }
    return lost
  }
  /// Chris-facing wording; the policy labels above remain stable for callers.
  public static func plainTreatment(of item:TimelineItem,in parent:Sequence) -> [String] {
    var words:[String] = []
    if item.audioFades?.fadeIn != nil { words.append("an audio fade-in") }
    if item.audioFades?.fadeOut != nil { words.append("a fade-out on its audio") }
    if item.videoFades?.fadeIn != nil { words.append("a fade-in on its picture") }
    if item.videoFades?.fadeOut != nil { words.append("a fade-out on its picture") }
    func name(_ t:Transition) -> String {
      switch t.kind { case .crossDissolve:return "a dissolve";case .dipToColor:return "a dip to color";case .slide:return "a slide";case .push:return t.motion == .whip ? "a whip" : "a push";case .zoomThrough:return "a zoom through" }
    }
    for t in parent.transitions where t.outgoing == item.id || t.incoming == item.id { words.append(name(t)+" at its edge") }
    if parent.items.contains(where:{$0.connected.contains(where:{$0.id == item.id})}),case .compound(let child) = item.content {
      for t in child.transitions { words.append(name(t)+" inside") }
    }
    for label in treatment(of:item,in:parent) {
      switch label { case "effects":words.append("color effects");case "Transform":words.append("picture adjustments");case "keyframes":words.append("animated picture adjustments");case "moves":words.append("camera moves");case "focus":words.append("a focus point");case "frame":words.append("framing");default:break }
    }
    return words
  }

}

public enum KitValidation {
  public static let kitFormat = 5
  public static let needsUpgradeMessage = "This project needs an upgrade to format 5 before adding transitions, fades, volume keys or titles."
  public static let volumeRange = -96.0...12.0
  public static let maximumKeys = 10_000
  private static func color(_ values: [Double]?, count: Int) throws {
    if let values { guard values.count == count, values.allSatisfy({$0.isFinite && (0...1).contains($0)}) else { throw EditError.invalid("Invalid kit color") } }
  }
  public static func validate(_ title: TitleContent) throws {
    guard (1...4).contains(title.lines.count), ["left","center","right"].contains(title.alignment), title.position.count == 2,
          title.position.allSatisfy(\.isFinite) else { throw EditError.invalid("Invalid title lines, alignment or position") }
    for line in title.lines {
      guard line.text.count <= 500, !line.fontPostScript.isEmpty, !line.fontFamily.isEmpty, line.size.isFinite, line.size > 0,
            line.tracking.isFinite, (-50...200).contains(line.tracking) else { throw EditError.invalid("Invalid title line") }
      try color(line.color,count:4)
    }
    try color(title.barColor,count:4); try color(title.background,count:4)
    guard title.background == nil || title.template == .card else { throw EditError.invalid("Title background is card-only") }
    guard title.buildInSeconds.isFinite, title.buildOutSeconds.isFinite, (0...5).contains(title.buildInSeconds), (0...5).contains(title.buildOutSeconds),
          title.template == .lowerThird || (title.buildIn != .barWipe && title.buildOut != .barWipe) else { throw EditError.invalid("bad_build: Invalid title build") }
  }
  public static func validate(_ fade: Fade, rate: FrameRate) throws {
    guard fade.length >= (try rate.frame), fade.length <= (try Time(600)), fade.hidden >= .zero, fade.hidden < fade.length,
          rate.isAligned(fade.length), rate.isAligned(fade.hidden) else { throw EditError.invalid("Invalid fade length, hidden time or alignment") }
  }
  public static func validate(_ t: Transition, rate: FrameRate) throws {
    guard t.outgoing != nil || t.incoming != nil, t.outgoing != t.incoming, t.duration >= (try rate.time(2)),
          t.duration <= (try Time(30)), rate.isAligned(t.duration), t.whipBlur.isFinite,
          (t.kind == .zoomThrough ? TransitionZoom.blurRange : 0...1).contains(t.whipBlur) else { throw EditError.invalid("Invalid transition duration, endpoints or whip blur") }
    try color(t.color,count:3)
    guard (t.kind == .dipToColor ? t.color != nil : t.color == nil),
          ((t.kind == .slide || t.kind == .push) ? t.direction != nil : t.direction == nil),
          t.motion != .whip || t.kind == .push,
          t.motion == .whip || t.kind == .zoomThrough || t.whipBlur == 1,
          t.amount.isFinite, t.kind == .zoomThrough ? TransitionZoom.amountRange.contains(t.amount) : t.amount == TransitionZoom.defaultAmount
    else { throw EditError.invalid("Invalid transition preset parameters") }
    // FX-ZOOM M2: the zoom cuts from one picture to the other at its midpoint, so it needs a picture on both sides.
    guard t.kind != .zoomThrough || (t.outgoing != nil && t.incoming != nil) else { throw EditError.invalid(TransitionZoom.oneSidedMessage) }
  }
  public static func requireFormat(_ project: Project) throws {
    guard project.version < kitFormat else { return }
    func seq(_ s: Sequence) -> Bool {
      if !s.transitions.isEmpty { return true }
      for i in s.items { if item(i) { return true } }; return false
    }
    func item(_ i: TimelineItem) -> Bool {
      if i.audioFades != nil || i.videoFades != nil { return true }
      switch i.content {
      case .title: return true
      case .asset(let c): if c.volumeKeys != nil { return true }
      case .compound(let s), .storyline(let s): if seq(s) { return true }
      case .gap: break
      }
      for c in i.connected { if item(c.item) { return true } }; return false
    }
    if seq(project.root) { throw EditError.invalid(needsUpgradeMessage) }
  }
  public static func validate(_ project: Project) throws {
    let rate = project.settings.frameRate
    func gate(_ kit: Bool) throws { if kit && project.version < kitFormat { throw EditError.invalid(needsUpgradeMessage) } }
    func seq(_ s: Sequence) throws {
      try gate(!s.transitions.isEmpty)
      var previous: Time?, edits = Set<Time>()
      for t in s.transitions {
        try validate(t,rate:rate)
        let span = try TransitionGeometry.span(t,in:s,rate:rate)
        guard previous == nil || span.edit >= previous!, edits.insert(span.edit).inserted else { throw EditError.invalid("Transitions must be ordered and unique per edit") }
        previous = span.edit
      }
      for i in s.items { try item(i) }
    }
    func item(_ i: TimelineItem) throws {
      try gate(i.audioFades != nil || i.videoFades != nil)
      for pair in [i.audioFades,i.videoFades].compactMap({$0}) { for f in [pair.fadeIn,pair.fadeOut].compactMap({$0}) { try validate(f,rate:rate) } }
      switch i.content {
      case .asset(let c):
        guard c.volumeDB.isFinite, volumeRange.contains(c.volumeDB) else { throw EditError.invalid("Volume must be -96 to +12 dB and finite") }
        try gate(c.volumeKeys != nil)
        if let keys = c.volumeKeys {
          guard keys.count <= maximumKeys else { throw EditError.invalid("Too many volume keys") }
          var previous: Time?
          for key in keys {
            guard key.time >= .zero, previous == nil || key.time > previous!, key.value.isFinite, volumeRange.contains(key.value),
                  key.inSlope.map(\.isFinite) ?? true, key.outSlope.map(\.isFinite) ?? true else { throw EditError.invalid("Invalid volume key") }
            previous = key.time
          }
        }
      case .title(let t):
        try gate(true); try validate(t)
        if i.audioFades != nil { throw EditError.invalid("Titles have no audio") }
      case .compound(let s), .storyline(let s): try seq(s)
      case .gap: break
      }
      for c in i.connected { try item(c.item) }
    }
    try seq(project.root)
  }
}

/// Operation bodies only; S0b supplies the UI and command builders.
enum KitVolumeOperations {
  static func perform(_ operation: EditOperation, in sequence: inout Sequence, rate: FrameRate) throws {
    let snapshot = sequence
    func checkDB(_ value: Double?) throws {
      if let value { guard value.isFinite, KitValidation.volumeRange.contains(value) else { throw EditError.invalid("Volume must be -96 to +12 dB and finite") } }
    }
    func write(_ id: UUID, _ body: (inout AssetClip, TimelineItem) throws -> Void) throws {
      guard let item = MotionModel.find(id, in: snapshot), case .asset(var clip) = item.content,
            clip.components != .videoOnly, !clip.enabledAudioTracks.isEmpty else { throw EditError.invalid("not_audio") }
      try body(&clip,item)
      MotionModel.mutate(id,in:&sequence) { $0.content = .asset(clip) }
    }
    func tau(_ id: UUID, _ at: Time, visible: Bool = true) throws -> Time {
      let time = visible ? MotionTime.contentTime(of:id,at:at,in:snapshot) : MotionTime.placement(of:id,in:snapshot)?.content(at:at)
      guard let time else { throw EditError.invalid("playhead_outside_item") }; return time
    }
    func upsert(_ clip: inout AssetClip, at time: Time, db: Double?, interp: KeyInterp?) {
      var keys = clip.volumeKeys ?? []
      if let i = MotionEdits.nearestKey(keys,to:time,rate:rate) { if let db { keys[i].value = db }; if let interp { keys[i].interp = interp } }
      else {
        let value = db ?? (keys.isEmpty ? clip.volumeDB : AudioVolume.clamp(MotionEval.value(keys,at:time)))
        keys.insert(Keyframe(time:time,value:value,interp:interp ?? .linear), at: keys.firstIndex(where: {$0.time > time}) ?? keys.count)
      }
      clip.volumeKeys = keys
    }
    switch operation {
    case .setVolumeValue(let ids, let db, let at):
      try checkDB(db)
      for id in ids { try write(id) { clip,_ in
        if let keys = clip.volumeKeys, !keys.isEmpty { upsert(&clip,at:try tau(id,at),db:db,interp:nil) } else { clip.volumeDB = db }
      } }
    case .setVolumeKey(let ids, let at, let db, let interp):
      try checkDB(db)
      for id in ids { try write(id) { clip,_ in upsert(&clip,at:try tau(id,at),db:db,interp:interp) } }
    case .removeVolumeKey(let ids, let at):
      for id in ids { try write(id) { clip,_ in
        let time = try tau(id,at,visible:ids.count != 1)
        guard var keys = clip.volumeKeys, let i = MotionEdits.nearestKey(keys,to:time,rate:rate) else { throw EditError.invalid("no_key_at_time") }
        let old = keys.remove(at:i); if keys.isEmpty { clip.volumeDB = old.value; clip.volumeKeys = nil } else { clip.volumeKeys = keys }
      } }
    case .moveVolumeKey(let id, let from, let to, let db):
      try checkDB(db)
      try write(id) { clip,_ in
        guard var keys = clip.volumeKeys, let i = MotionEdits.nearestKey(keys,to:try tau(id,from,visible:false),rate:rate) else { throw EditError.invalid("no_key_at_time") }
        let destination = try tau(id,to,visible:false)
        guard (i == 0 || destination > keys[i-1].time), (i == keys.count-1 || destination < keys[i+1].time) else { throw EditError.invalid("A keyframe can't pass its neighbour") }
        keys[i].time = destination; if let db { keys[i].value = db }; clip.volumeKeys = keys
      }
    case .clearVolumeKeys(let ids): for id in ids { try write(id) { clip,_ in clip.volumeKeys = nil } }
    case .setDucking(let ids, let setting):
      try setting?.validate()
      for id in ids { try write(id) { clip,_ in clip.ducking = setting } }
    default: throw EditError.invalid("Not a volume-key operation")
    }
  }
}
