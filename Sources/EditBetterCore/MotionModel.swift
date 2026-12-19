import CoreGraphics
import Foundation

// WO-05 STEP 0 (MM-01 to MM-08): the keyframe model, the one unit table, content
// time, the one evaluator and project validation. Frozen after step 0: a later
// change here is a foreman decision.

/// MM-01. Canonical order = declaration order (tracks are stored in this order).
public enum MotionPath: String, CaseIterable, Codable, Sendable {
  case positionX = "position.x", positionY = "position.y", scaleX = "scale.x", scaleY = "scale.y", rotation,
    cropLeft = "crop.left", cropRight = "crop.right", cropTop = "crop.top", cropBottom = "crop.bottom", opacity
}
/// The interpolation of the segment that STARTS at this key.
public enum KeyInterp: String, Codable, Sendable { case smooth, linear, hold }
public struct Keyframe: Codable, Equatable, Sendable {
  /// CONTENT time (MM-03), exact rational.
  public var time: Time
  /// STORED units (MM-02).
  public var value: Double
  public var interp: KeyInterp = .smooth
  /// Stored units per second; nil = automatic (MM-05).
  public var inSlope: Double? = nil
  public var outSlope: Double? = nil
  public init(time: Time, value: Double, interp: KeyInterp = .smooth, inSlope: Double? = nil, outSlope: Double? = nil) {
    self.time = time; self.value = value; self.interp = interp; self.inSlope = inSlope; self.outSlope = outSlope
  }
}
public struct KeyTrack: Codable, Equatable, Sendable {
  public var path: MotionPath
  public var keys: [Keyframe]
  public init(path: MotionPath, keys: [Keyframe]) { self.path = path; self.keys = keys }
}
/// Upright picture, top-left origin, y down, 0…1.
public struct FocusPoint: Codable, Equatable, Sendable {
  public var u: Double
  public var v: Double
  public init(u: Double, v: Double) { self.u = u; self.v = v }
}
/// Night B (MR-06); project px; the defaults draw no frame.
public struct PictureFrame: Codable, Equatable, Sendable {
  public var borderWidth = 0.0, borderColor = [1.0, 1.0, 1.0], shadowOpacity = 0.0, shadowBlur = 0.0,
    shadowDistance = 0.0, shadowAngle = 315.0
  public init() {}
}
public struct MotionState: Codable, Equatable, Sendable {
  public var transform: Transform
  public var animation: [KeyTrack]
  public var moves: [MoveRow]
  public var focus: FocusPoint?
  public var frame: PictureFrame?
  public init(transform: Transform = Transform(), animation: [KeyTrack] = [], focus: FocusPoint? = nil, frame: PictureFrame? = nil, moves: [MoveRow] = []) {
    self.transform = transform; self.animation = animation; self.focus = focus; self.frame = frame; self.moves = moves
  }
  private enum CodingKeys: String, CodingKey { case transform, animation, focus, frame, moves }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    transform = try c.decode(Transform.self, forKey: .transform)
    animation = try c.decodeIfPresent([KeyTrack].self, forKey: .animation) ?? []
    focus = try c.decodeIfPresent(FocusPoint.self, forKey: .focus)
    frame = try c.decodeIfPresent(PictureFrame.self, forKey: .frame)
    moves = try c.decodeIfPresent([MoveRow].self, forKey: .moves) ?? []
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(transform, forKey: .transform); try c.encode(animation, forKey: .animation)
    try c.encodeIfPresent(focus, forKey: .focus); try c.encodeIfPresent(frame, forKey: .frame)
    if !moves.isEmpty { try c.encode(moves, forKey: .moves) }
  }
}

/// Typed refusals shared by the builders, the operations and the command router (MC-03 codes).
public enum MotionEditError: Error, Equatable, Sendable, CustomStringConvertible {
  case unknownItem(String), badPath(String), outOfBounds(String), notVideo(String), playheadOutsideItem,
    noKeyAtTime, paramIsAnimated(String), rotationAnimated, tooShort, badDuration, noSuchMove(String),
    notBuilt(String), invalid(String)
  public var code: String {
    switch self {
    case .unknownItem: return "unknown_item"
    case .badPath: return "bad_path"
    case .outOfBounds: return "out_of_bounds"
    case .notVideo: return "not_video"
    case .playheadOutsideItem: return "playhead_outside_item"
    case .noKeyAtTime: return "no_key_at_time"
    case .paramIsAnimated: return "param_is_animated"
    case .rotationAnimated: return "rotation_animated"
    case .tooShort: return "too_short"
    case .badDuration: return "bad_duration"
    case .noSuchMove: return "no_such_move"
    case .notBuilt: return "not_built"
    case .invalid: return "invalid"
    }
  }
  public var description: String {
    switch self {
    case .unknownItem(let id): return "Unknown item " + id
    case .badPath(let path): return "Unknown motion parameter " + path
    case .outOfBounds(let message): return message
    case .notVideo(let message): return message
    case .playheadOutsideItem: return "Move the playhead into the clip to change a keyframed value"
    case .noKeyAtTime: return "No keyframe at that time"
    case .paramIsAnimated(let path): return path + " is keyframed; set it at the playhead or clear its keyframes"
    case .rotationAnimated: return "This clip's rotation is keyframed over the move; clear the rotation keyframes first"
    case .tooShort: return "Not enough clip left for a move (needs 2 frames)"
    case .badDuration: return "A move needs at least 2 frames"
    case .noSuchMove(let name): return "No saved move named " + name
    case .notBuilt(let what): return what + " is not built yet"
    case .invalid(let message): return message
    }
  }
}

// MARK: - MM-02 units and bounds (the ONE table)

public enum MotionUnit: String, Sendable { case px, percent = "%", degrees = "°" }
public enum MotionAxis: Sendable { case horizontal, vertical, none }

extension MotionPath {
  /// Position in declaration order (canonical track order).
  public var order: Int {
    switch self {
    case .positionX: return 0
    case .positionY: return 1
    case .scaleX: return 2
    case .scaleY: return 3
    case .rotation: return 4
    case .cropLeft: return 5
    case .cropRight: return 6
    case .cropTop: return 7
    case .cropBottom: return 8
    case .opacity: return 9
    }
  }
  public var unit: MotionUnit {
    switch self {
    case .scaleX, .scaleY, .opacity: return .percent
    case .rotation: return .degrees
    default: return .px
    }
  }
  public var axis: MotionAxis {
    switch self {
    case .positionX, .cropLeft, .cropRight: return .horizontal
    case .positionY, .cropTop, .cropBottom: return .vertical
    default: return .none
    }
  }
  public var isSpatial: Bool {
    switch self {
    case .positionX, .positionY, .cropLeft, .cropRight, .cropTop, .cropBottom: return true
    default: return false
    }
  }
  public var isCrop: Bool { [.cropLeft, .cropRight, .cropTop, .cropBottom].contains(self) }
  /// Human name for undo titles and messages.
  public var title: String {
    switch self {
    case .positionX: return "Position X"
    case .positionY: return "Position Y"
    case .scaleX: return "Scale X"
    case .scaleY: return "Scale Y"
    case .rotation: return "Rotation"
    case .cropLeft: return "Crop Left"
    case .cropRight: return "Crop Right"
    case .cropTop: return "Crop Top"
    case .cropBottom: return "Crop Bottom"
    case .opacity: return "Opacity"
    }
  }
  /// UI/command units → stored units (% → factor for scale and opacity; px and ° unchanged).
  public func toStored(_ display: Double) -> Double { unit == .percent ? display / 100 : display }
  /// Stored units → UI/command units.
  public func toDisplay(_ stored: Double) -> Double { unit == .percent ? stored * 100 : stored }
  /// The valid stored range for one value, relative to the item's own fitted picture (R2-02).
  /// Crop pairs additionally need left + right < width and top + bottom < height (strict).
  /// WO05-SOL-01: never traps. A side that isn't finite and above zero (which `checkPicture` refuses;
  /// validation and the v3 → v4 clamp check it first) counts as 0, so no reversed range is ever built.
  public func bounds(picture: CGSize) -> ClosedRange<Double> {
    let w = Self.usableSide(picture.width), h = Self.usableSide(picture.height)
    switch self {
    case .positionX: return -8 * w...8 * w
    case .positionY: return -8 * h...8 * h
    case .scaleX, .scaleY: return 0.01...10
    case .rotation: return -3600...3600
    case .cropLeft, .cropRight: return 0...w
    case .cropTop, .cropBottom: return 0...h
    case .opacity: return 0...1
    }
  }
  /// WO05-SOL-01: a picture size the bounds and slope limits can be measured against: both sides
  /// finite and above zero. Anything else (a damaged canvas, NaN) is refused, never turned into a range.
  static func checkPicture(_ picture: CGSize) throws {
    let w = Double(picture.width), h = Double(picture.height)
    guard w.isFinite, h.isFinite, w > 0, h > 0 else {
      throw MotionEditError.invalid("The picture size \(String(format: "%g", w)) × \(String(format: "%g", h)) px is not usable")
    }
  }
  /// One side of a picture as the bounds use it: the side itself when finite and above zero, else 0.
  static func usableSide(_ side: CGFloat) -> Double {
    let d = Double(side)
    return d.isFinite && d > 0 ? d : 0
  }
  /// Largest allowed |slope|, stored units per second (MM-02, R2-02). Never negative or NaN (SOL-01).
  public func slopeLimit(picture: CGSize) -> Double {
    switch self {
    case .positionX, .cropLeft, .cropRight: return 1000 * Self.usableSide(picture.width)
    case .positionY, .cropTop, .cropBottom: return 1000 * Self.usableSide(picture.height)
    case .scaleX, .scaleY: return 1000
    case .rotation: return 1e6
    case .opacity: return 1000
    }
  }
  public func get(_ t: Transform) -> Double {
    switch self {
    case .positionX: return t.x
    case .positionY: return t.y
    case .scaleX: return t.scaleX
    case .scaleY: return t.scaleY
    case .rotation: return t.rotation
    case .cropLeft: return t.cropLeft
    case .cropRight: return t.cropRight
    case .cropTop: return t.cropTop
    case .cropBottom: return t.cropBottom
    case .opacity: return t.opacity
    }
  }
  public func set(_ t: inout Transform, _ value: Double) {
    switch self {
    case .positionX: t.x = value
    case .positionY: t.y = value
    case .scaleX: t.scaleX = value
    case .scaleY: t.scaleY = value
    case .rotation: t.rotation = value
    case .cropLeft: t.cropLeft = value
    case .cropRight: t.cropRight = value
    case .cropTop: t.cropTop = value
    case .cropBottom: t.cropBottom = value
    case .opacity: t.opacity = value
    }
  }
  /// Display / command parameter names. `scale.all` exists only at this boundary and
  /// writes both axes; `position` (both axes) serves the inspector's keyframe button.
  public static func paths(forDisplay name: String) throws -> [MotionPath] {
    switch name {
    case "scale.all": return [.scaleX, .scaleY]
    case "position": return [.positionX, .positionY]
    default:
      guard let path = MotionPath(rawValue: name) else { throw MotionEditError.badPath(name) }
      return [path]
    }
  }
  /// A bounds message in display units.
  func boundsMessage(_ stored: Double, picture: CGSize) -> String {
    let range = bounds(picture: picture)
    func f(_ v: Double) -> String { String(format: "%g", toDisplay(v)) }
    return "\(title) \(f(stored)) \(unit.rawValue) is outside \(f(range.lowerBound))…\(f(range.upperBound)) \(unit.rawValue)"
  }
}

// MARK: - MM-03 content time

public enum MotionTime {
  public static let maxAbsKeyTime = try! Time(86_400)
  /// Where an item sits in a sequence's own timeline basis.
  public struct Placement: Equatable, Sendable {
    /// Timeline time of the item's (unclipped) start; content time there is `contentAtFullStart`.
    public var fullStart: Time
    public var visibleStart: Time
    public var visibleEnd: Time
    public var contentAtFullStart: Time
    public var retime: RetimeMap?
    /// τ at the visible start (the "visible content start", MM-03 / SM-02).
    public var visibleContentStart: Time { content(at: visibleStart) ?? contentAtFullStart }
    public func contains(_ t: Time) -> Bool { t >= visibleStart && t < visibleEnd }
    /// τ(T) = contentStart + (T − T_item), defined for any T (keys outside the visible range stay addressable).
    public func content(at t: Time) -> Time? { try? contentAtFullStart + RetimeMap.content(retime, atLocal: t - fullStart) }
    public func timeline(at content: Time) -> Time? {
      guard let offset = try? content - contentAtFullStart, let local = RetimeMap.local(retime, ofContent: offset) else { return nil }
      return try? fullStart + local
    }
  }
  /// `sourceIn` for a clip, `sequenceIn` for a compound or storyline, zero for a gap.
  public static func contentStart(of item: TimelineItem) -> Time {
    switch item.content {
    case .asset(let clip): return clip.sourceIn
    case .title: return item.sequenceIn
    case .compound, .storyline: return item.sequenceIn
    case .gap: return .zero
    }
  }
  public static func contentBounds(of item: TimelineItem) throws -> Range<Time> {
    let base = contentStart(of: item)
    let first = try base + RetimeMap.content(item.retime, atLocal: .zero)
    let last = try base + RetimeMap.content(item.retime, atLocal: item.duration)
    guard last >= first else { throw EditError.invalid("invalid_retime_range") }
    return first..<last
  }
  /// Primaries, connected items and items inside connected storylines (not compound children:
  /// those belong to another sequence and are edited after opening the compound).
  /// Inside a connected storyline only its visible window shows, for its primaries AND its connected
  /// children (WO05-SOL-02), and a storyline nested in another is cut to the outer one's window too,
  /// exactly as `RenderPlan.make` clips them. `fullStart` and `contentAtFullStart` stay unclipped.
  public static func placement(of id: UUID, in seq: Sequence) -> Placement? {
    /// `base` is the timeline time of internal time `windowStart`; `windowEnd` (internal) is where the
    /// visible window ends, already cut to every enclosing window. The root has no window (nil).
    func search(_ s: Sequence, base: Time, windowStart: Time, windowEnd: Time?) -> Placement? {
      var hi: Time?
      if let windowEnd {
        guard let end = try? base + (windowEnd - windowStart) else { return nil }
        hi = end
      }
      func place(_ item: TimelineItem, from start: Time, to end: Time) -> Placement {
        var visible = (start, end)
        if let hi { visible = (max(start, base), min(end, hi)) }
        return Placement(fullStart: start, visibleStart: visible.0, visibleEnd: visible.1, contentAtFullStart: contentStart(of: item), retime: item.retime)
      }
      var local = Time.zero
      for item in s.items {
        guard let start = try? base + (local - windowStart), let end = try? start + item.duration else { return nil }
        if item.id == id { return place(item, from: start, to: end) }
        for c in item.connected {
          guard let at = try? start + c.anchor, let cEnd = try? at + c.item.duration else { continue }
          if c.item.id == id { return place(c.item, from: at, to: cEnd) }
          if case .storyline(let inner) = c.item.content {
            // The storyline's own visible part, in its internal time (RenderPlan: sequenceIn + offset).
            let shown = place(c.item, from: at, to: cEnd)
            guard let innerStart = try? c.item.sequenceIn + (shown.visibleStart - at),
              let innerEnd = try? c.item.sequenceIn + (shown.visibleEnd - at)
            else { continue }
            if let found = search(inner, base: shown.visibleStart, windowStart: innerStart, windowEnd: innerEnd) {
              return found
            }
          }
        }
        guard let next = try? local + item.duration else { return nil }
        local = next
      }
      return nil
    }
    return search(seq, base: .zero, windowStart: .zero, windowEnd: nil)
  }
  /// nil when the item is not under T.
  public static func contentTime(of id: UUID, at t: Time, in seq: Sequence) -> Time? {
    guard let p = placement(of: id, in: seq), p.contains(t) else { return nil }
    return p.content(at: t)
  }
  public static func seconds(_ t: Time) -> Double { Double(t.value) / Double(t.timescale) }
  /// (a − b) in seconds, computed exactly in Int128 before the one division.
  public static func seconds(_ a: Time, minus b: Time) -> Double {
    let n = Int128(a.value) * Int128(b.timescale) - Int128(b.value) * Int128(a.timescale)
    let d = Int128(a.timescale) * Int128(b.timescale)
    return Double(n) / Double(d)
  }
  /// |a − b| ≤ half a frame at `rate`, exactly.
  public static func withinHalfFrame(_ a: Time, _ b: Time, rate: FrameRate) -> Bool {
    let n = (Int128(a.value) * Int128(b.timescale) - Int128(b.value) * Int128(a.timescale)).magnitude
    let lhs = UInt128(n) * 2 * UInt128(rate.numerator)
    let rhs = UInt128(rate.denominator) * UInt128(a.timescale) * UInt128(b.timescale)
    return lhs <= rhs
  }
  /// Whole frames in a non-negative span (floor).
  public static func frames(in span: Time, rate: FrameRate) -> Int64 {
    guard span > .zero else { return 0 }
    return TimelineAccess.frames(span, rate: rate)
  }
}

// MARK: - MM-04 / MM-05 evaluation (the ONE evaluator)

public enum MotionEval {
  /// Effective (in, out) slopes of key `i`, stored units per second (manual or MM-05 automatic).
  public static func slopes(_ keys: [Keyframe], at i: Int) -> (inSlope: Double, outSlope: Double) {
    keys.withUnsafeBufferPointer { slopes($0,at:i) }
  }
  public static func slopes(_ keys: UnsafeBufferPointer<Keyframe>, at i: Int) -> (inSlope: Double, outSlope: Double) {
    let auto = automaticSlope(keys, at: i)
    return (keys[i].inSlope ?? auto, keys[i].outSlope ?? auto)
  }
  /// MM-05: 0 at the first and last key; Fritsch-Butland PCHIP at interior keys.
  public static func automaticSlope(_ keys: [Keyframe], at i: Int) -> Double {
    keys.withUnsafeBufferPointer { automaticSlope($0,at:i) }
  }
  public static func automaticSlope(_ keys: UnsafeBufferPointer<Keyframe>, at i: Int) -> Double {
    guard i > 0, i < keys.count - 1 else { return 0 }
    let h1 = MotionTime.seconds(keys[i].time, minus: keys[i - 1].time)
    let h2 = MotionTime.seconds(keys[i + 1].time, minus: keys[i].time)
    guard h1 > 0, h2 > 0 else { return 0 }
    let d1 = (keys[i].value - keys[i - 1].value) / h1
    let d2 = (keys[i + 1].value - keys[i].value) / h2
    guard d1 * d2 > 0 else { return 0 }
    let w1 = 2 * h2 + h1, w2 = h2 + 2 * h1
    return (w1 + w2) / (w1 / d1 + w2 / d2)
  }
  /// Index of the last key with time ≤ τ (binary search); nil before the first key.
  public static func segment(_ keys: [Keyframe], at tau: Time) -> Int? {
    keys.withUnsafeBufferPointer { segment($0,at:tau) }
  }
  public static func segment(_ keys: UnsafeBufferPointer<Keyframe>, at tau: Time) -> Int? {
    guard let first = keys.first, tau >= first.time else { return nil }
    var lo = 0, hi = keys.count - 1
    while lo < hi {
      let mid = (lo + hi + 1) / 2
      if keys[mid].time <= tau { lo = mid } else { hi = mid - 1 }
    }
    return lo
  }
  /// MM-04, unclamped. O(log keys), no allocation.
  public static func value(_ track: KeyTrack, at tau: Time) -> Double {
    value(track.keys, at: tau)
  }
  public static func value(_ keys: [Keyframe], at tau: Time) -> Double {
    keys.withUnsafeBufferPointer { value($0,at:tau) }
  }
  public static func value(_ keys: UnsafeBufferPointer<Keyframe>, at tau: Time) -> Double {
    guard let first = keys.first, let last = keys.last else { return 0 }
    guard tau > first.time else { return first.value }
    guard tau < last.time, let k = segment(keys, at: tau), k < keys.count - 1 else { return last.value }
    let a = keys[k], b = keys[k + 1]
    let h = MotionTime.seconds(b.time, minus: a.time)
    guard h > 0 else { return b.value }
    let s = MotionTime.seconds(tau, minus: a.time) / h
    switch a.interp {
    case .hold: return a.value
    case .linear: return a.value + s * (b.value - a.value)
    case .smooth:
      let mk = slopes(keys, at: k).outSlope, mk1 = slopes(keys, at: k + 1).inSlope
      let s2 = s * s, s3 = s2 * s
      return (2 * s3 - 3 * s2 + 1) * a.value + (s3 - 2 * s2 + s) * h * mk + (-2 * s3 + 3 * s2) * b.value
        + (s3 - s2) * h * mk1
    }
  }
  /// The static Transform with every animated path replaced by its evaluated value, then
  /// clamped per MM-02 (scale, opacity, crop; crop pairs against `picture` when given).
  public static func state(transform: Transform, animation: [KeyTrack], at tau: Time, picture: CGSize? = nil) -> Transform {
    var t = transform
    for track in animation { track.path.set(&t, value(track, at: tau)) }
    return clamped(t, picture: picture)
  }
  public static func state(_ item: TimelineItem, at tau: Time, picture: CGSize? = nil) -> Transform {
    state(transform: item.transform, animation: item.animation, at: tau, picture: picture)
  }
  public static func state(_ motion: MotionState, at tau: Time, picture: CGSize? = nil) -> Transform {
    state(transform: motion.transform, animation: motion.animation, at: tau, picture: picture)
  }
  /// Fix round 2 (WO05-I1-02): how much of the fitted picture a crop pair always leaves on its axis,
  /// in project px: 1 px, or half the dimension when the picture is under 2 px on that axis. The same
  /// 1 px the v3 → v4 migration leaves (`clampStaticTransforms`).
  public static func cropResidual(_ dimension: Double) -> Double {
    dimension > 0 ? min(1, dimension / 2) : 0
  }
  /// The most a crop pair (left + right, or top + bottom) may remove at render: the fitted-picture
  /// dimension minus `cropResidual`, so it is always strictly below the dimension (0 for no picture).
  public static func cropPairLimit(_ dimension: Double) -> Double {
    dimension > 0 && dimension.isFinite ? dimension - cropResidual(dimension) : 0
  }
  /// Render clamps (MM-02): scale [0.01, 10], opacity [0, 1], crop ≥ 0. With `picture` (the item's
  /// fitted picture; every render and edit caller passes it), each crop pair is scaled down, keeping
  /// its proportion, to at most `cropPairLimit`, so at least `cropResidual` (1 px) of picture always
  /// remains on each axis. That holds at every evaluated time, including between keys where a manual
  /// slope overshoots (fix round 2, WO05-I1-02); a pair that exactly equals the dimension (which
  /// validation refuses as a stored value) is clamped too.
  public static func clamped(_ input: Transform, picture: CGSize?) -> Transform {
    var t = input
    func c(_ v: Double, _ lo: Double, _ hi: Double) -> Double { v.isNaN ? lo : min(hi, max(lo, v)) }
    t.scaleX = c(t.scaleX, 0.01, 10); t.scaleY = c(t.scaleY, 0.01, 10); t.opacity = c(t.opacity, 0, 1)
    t.cropLeft = max(0, t.cropLeft.isNaN ? 0 : t.cropLeft); t.cropRight = max(0, t.cropRight.isNaN ? 0 : t.cropRight)
    t.cropTop = max(0, t.cropTop.isNaN ? 0 : t.cropTop); t.cropBottom = max(0, t.cropBottom.isNaN ? 0 : t.cropBottom)
    if let picture {
      func pair(_ a: inout Double, _ b: inout Double, _ dimension: Double) {
        let limit = cropPairLimit(dimension)
        if a == .infinity { a = limit }
        if b == .infinity { b = limit }
        let sum = a + b
        guard sum > limit else { return }
        // One side alone lands exactly on the limit; two sides keep their proportion.
        if b == 0 { a = limit } else if a == 0 { b = limit } else { a = a * limit / sum; b = b * limit / sum }
      }
      pair(&t.cropLeft, &t.cropRight, Double(picture.width))
      pair(&t.cropTop, &t.cropBottom, Double(picture.height))
    }
    return t
  }
  /// True when the track's value cannot change anywhere in [from, to] (used by the MV-01 rotation rule).
  public static func isConstant(_ track: KeyTrack, from: Time, to: Time) -> Bool {
    let keys = track.keys
    guard keys.count > 1 else { return true }
    var indices: [Int] = []
    if let before = segment(keys, at: from) { indices.append(before) }
    for i in keys.indices where keys[i].time > from && keys[i].time < to { indices.append(i) }
    if let after = keys.firstIndex(where: { $0.time >= to }) { indices.append(after) }
    let relevant = Array(Set(indices)).sorted()
    guard let first = relevant.first else { return true }
    let v = keys[first].value
    guard relevant.allSatisfy({ keys[$0].value == v }) else { return false }
    for (a, b) in zip(relevant, relevant.dropFirst()) {
      guard b == a + 1 else { return false }
      if keys[a].interp == .smooth && (slopes(keys, at: a).outSlope != 0 || slopes(keys, at: b).inSlope != 0) {
        return false
      }
    }
    return true
  }
}

// MARK: - The model helpers, validation, migration and spatial remap

public enum MotionModel {
  public typealias AssetLookup = [UUID: Asset]
  public static func lookup(_ assets: [Asset]) -> AssetLookup {
    Dictionary(assets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
  }
  /// Animation is allowed on `.asset` items with picture (video, still) and on compounds (MM-02).
  public static func isPicture(_ item: TimelineItem, assets: AssetLookup) -> Bool {
    switch item.content {
    case .asset(let clip):
      guard clip.components != .audioOnly, let asset = assets[clip.assetID] else { return false }
      return asset.kind != .audioOnly
    case .title: return true
    case .compound: return true
    case .storyline, .gap: return false
    }
  }
  public static func isPicture(_ item: TimelineItem, in project: Project) -> Bool {
    isPicture(item, assets: lookup(project.assets))
  }
  /// The item's upright source fitted into the canvas (the canvas itself for a compound, or when the
  /// source size is unknown). A still's orientation tag is applied exactly as the renderer applies it
  /// (`MediaImporter.displaySize`, fix round 1 M2), so a portrait phone photo stored sideways gets the
  /// same size as the same picture saved upright. Only while a still's file can't be read is its
  /// stored pixel size used (the renderer then shows the offline picture anyway).
  public static func fittedPicture(_ item: TimelineItem, canvas: CGSize, assets: AssetLookup) -> CGSize {
    guard case .asset(let clip) = item.content, let asset = assets[clip.assetID] else { return canvas }
    let size = uprightSize(asset)
    return fittedPicture(width: size.width, height: size.height, canvas: canvas)
  }
  /// M2: the size every motion calculation uses for an asset (fitted picture, remap k, focus math).
  static func uprightSize(_ asset: Asset) -> (width: Int, height: Int) {
    MediaImporter.displaySize(of: asset) ?? (asset.width, asset.height)
  }
  /// M2: the picture the MM-02 sanity bounds are checked against (`validate`, and the v3 → v4 clamp).
  /// Same as `fittedPicture`, except for a still whose file can't be read right now (its orientation
  /// is unknown): the larger of its two possible orientations on each axis, so an unplugged drive or a
  /// moved photo can never make a saved project fail to open.
  static func boundsPicture(_ item: TimelineItem, canvas: CGSize, assets: AssetLookup) -> CGSize {
    if case .asset(let clip) = item.content, let asset = assets[clip.assetID], asset.kind == .stillImage,
      MediaImporter.displaySize(of: asset) == nil
    {
      let a = fittedPicture(width: asset.width, height: asset.height, canvas: canvas)
      let b = fittedPicture(width: asset.height, height: asset.width, canvas: canvas)
      return CGSize(width: max(a.width, b.width), height: max(a.height, b.height))
    }
    return fittedPicture(item, canvas: canvas, assets: assets)
  }
  public static func fittedPicture(width: Int, height: Int, canvas: CGSize) -> CGSize {
    guard width > 0, height > 0, canvas.width > 0, canvas.height > 0 else { return canvas }
    let w = Double(width), h = Double(height)
    let s = min(Double(canvas.width) / w, Double(canvas.height) / h)
    return CGSize(width: w * s, height: h * s)
  }
  public static func fittedPicture(_ item: TimelineItem, in project: Project) -> CGSize {
    fittedPicture(item, canvas: canvas(project.settings), assets: lookup(project.assets))
  }
  public static func canvas(_ settings: Settings) -> CGSize {
    CGSize(width: settings.width, height: settings.height)
  }
  public static func state(of item: TimelineItem) -> MotionState {
    MotionState(transform: item.transform, animation: item.animation, focus: item.focus, frame: item.frame, moves: item.moves)
  }
  /// Writes a state wholesale; tracks are put into canonical order.
  public static func apply(_ state: MotionState, to item: inout TimelineItem) {
    item.transform = state.transform
    item.animation = canonical(state.animation)
    item.moves = state.moves
    item.focus = state.focus
    item.frame = state.frame
  }
  public static func canonical(_ tracks: [KeyTrack]) -> [KeyTrack] {
    tracks.enumerated().sorted { $0.element.path.order == $1.element.path.order ? $0.offset < $1.offset : $0.element.path.order < $1.element.path.order }.map(\.element)
  }
  public static func track(_ path: MotionPath, in item: TimelineItem) -> KeyTrack? {
    item.animation.first { $0.path == path }
  }
  /// Replaces (or removes, with nil) the track for `path`, keeping canonical order.
  public static func setTrack(_ track: KeyTrack?, for path: MotionPath, in tracks: inout [KeyTrack]) {
    tracks.removeAll { $0.path == path }
    if let track { tracks.append(KeyTrack(path: path, keys: track.keys)); tracks = canonical(tracks) }
  }
  /// Global mutation by stable id (ids are unique project-wide, `Project.validate`).
  @discardableResult public static func mutate(_ id: UUID, in seq: inout Sequence, _ body: (inout TimelineItem) throws -> Void) rethrows -> Bool {
    for i in seq.items.indices {
      if try mutate(id, item: &seq.items[i], body) { return true }
    }
    return false
  }
  @discardableResult private static func mutate(_ id: UUID, item: inout TimelineItem, _ body: (inout TimelineItem) throws -> Void) rethrows -> Bool {
    if item.id == id { try body(&item); return true }
    switch item.content {
    case .compound(var inner):
      if try mutate(id, in: &inner, body) { item.content = .compound(inner); return true }
    case .storyline(var inner):
      if try mutate(id, in: &inner, body) { item.content = .storyline(inner); return true }
    default: break
    }
    for j in item.connected.indices {
      if try mutate(id, item: &item.connected[j].item, body) { return true }
    }
    return false
  }
  public static func find(_ id: UUID, in seq: Sequence) -> TimelineItem? {
    func search(_ item: TimelineItem) -> TimelineItem? {
      if item.id == id { return item }
      switch item.content {
      case .compound(let inner), .storyline(let inner):
        for child in inner.items { if let found = search(child) { return found } }
      default: break
      }
      for c in item.connected { if let found = search(c.item) { return found } }
      return nil
    }
    for item in seq.items { if let found = search(item) { return found } }
    return nil
  }

  /// The first project format that can hold keyframes, focus points and picture frames (MM-08, D9).
  public static let motionFormat = 4
  public static let moveRowFormat = 10
  /// Fix round 1 M1: shown when a project is still in an older format (its before-upgrade backup could
  /// not be saved, so `Workspace.configure` left it at v3) and something would add moves to it.
  public static let needsUpgradeMessage = "Moves need the newer project format, and this project is still in the older one because its safety backup before the upgrade could not be saved. Make sure the project's drive has free space and can be written to, then reopen the project."

  // MM-02 validation, called by Project.validate.
  public static func validate(_ project: Project) throws {
    let canvas = canvas(project.settings), assets = lookup(project.assets)
    // M1: an older-format project never holds keyframes, focus or frames, so a save can never write
    // `"version": 3` with moves that an older Edit Better would open and silently strip.
    let motionAllowed = project.version >= motionFormat
    func visit(_ item: TimelineItem) throws {
      if !item.moves.isEmpty, project.version < moveRowFormat { throw MotionEditError.invalid(needsUpgradeMessage) }
      try MoveRows.validate(item.moves, rate: project.settings.frameRate)
      if !motionAllowed, !item.animation.isEmpty || item.focus != nil || item.frame != nil {
        throw MotionEditError.invalid(needsUpgradeMessage + " (\(item.name))")
      }
      try validate(item, canvas: canvas, assets: assets)
      switch item.content {
      case .compound(let s), .storyline(let s): for child in s.items { try visit(child) }
      default: break
      }
      for c in item.connected { try visit(c.item) }
    }
    for item in project.root.items { try visit(item) }
  }
  public static func validate(_ item: TimelineItem, canvas: CGSize, assets: AssetLookup) throws {
    if case .title = item.content, item.focus != nil { throw MotionEditError.notVideo("Titles cannot have a focus point") }
    let t = item.transform
    guard MotionPath.allCases.allSatisfy({ $0.get(t).isFinite }) else {
      throw MotionEditError.outOfBounds("Non-finite Transform value on \(item.name)")
    }
    guard isPicture(item, assets: assets) else {
      guard item.animation.isEmpty, item.focus == nil, item.frame == nil else {
        throw MotionEditError.notVideo("Keyframes, focus and frame are only allowed on video, still and compound items (\(item.name))")
      }
      return
    }
    let picture = boundsPicture(item, canvas: canvas, assets: assets)
    // WO05-SOL-01: an unusable picture size is refused before any range is measured against it.
    try MotionPath.checkPicture(picture)
    let w = Double(picture.width), h = Double(picture.height)
    for path in MotionPath.allCases {
      let v = path.get(t)
      guard path.bounds(picture: picture).contains(v) else {
        throw MotionEditError.outOfBounds(path.boundsMessage(v, picture: picture) + " on \(item.name)")
      }
    }
    var lastOrder = -1
    let day = MotionTime.maxAbsKeyTime, negativeDay = (try? Time.zero - day) ?? .zero
    for track in item.animation {
      guard track.path.order > lastOrder else {
        throw MotionEditError.invalid("Keyframe tracks must be unique and in canonical order (\(item.name))")
      }
      lastOrder = track.path.order
      guard (1...10_000).contains(track.keys.count) else {
        throw MotionEditError.outOfBounds("A keyframe track holds 1 to 10,000 keys (\(track.path.title) on \(item.name))")
      }
      let range = track.path.bounds(picture: picture), limit = track.path.slopeLimit(picture: picture)
      var previous: Time?
      for key in track.keys {
        guard key.time <= day, key.time >= negativeDay else {
          throw MotionEditError.outOfBounds("Keyframe time beyond 24 hours (\(track.path.title) on \(item.name))")
        }
        if let previous, !(key.time > previous) {
          throw MotionEditError.invalid("Keyframe times must strictly increase (\(track.path.title) on \(item.name))")
        }
        previous = key.time
        guard key.value.isFinite, range.contains(key.value) else {
          throw MotionEditError.outOfBounds(track.path.boundsMessage(key.value, picture: picture) + " (keyframe on \(item.name))")
        }
        for slope in [key.inSlope, key.outSlope].compactMap({ $0 }) {
          guard slope.isFinite, abs(slope) <= limit else {
            throw MotionEditError.outOfBounds("\(track.path.title) slope is outside ±\(String(format: "%g", track.path.toDisplay(limit))) \(track.path.unit.rawValue)/s on \(item.name)")
          }
        }
      }
    }
    // Crop pairs (strict), statically and at the union of their key times.
    func pairCheck(_ a: MotionPath, _ b: MotionPath, _ limit: Double) throws {
      let ta = track(a, in: item), tb = track(b, in: item)
      var times: [Time] = []
      if ta == nil && tb == nil { times = [.zero] } else { times = (ta?.keys.map(\.time) ?? []) + (tb?.keys.map(\.time) ?? []) }
      for time in times {
        let va = ta.map { MotionEval.value($0, at: time) } ?? a.get(t)
        let vb = tb.map { MotionEval.value($0, at: time) } ?? b.get(t)
        guard va + vb < limit else {
          throw MotionEditError.outOfBounds("\(a.title) + \(b.title) must leave some picture (\(String(format: "%g", va + vb)) px of \(String(format: "%g", limit)) px) on \(item.name)")
        }
      }
    }
    try pairCheck(.cropLeft, .cropRight, w)
    try pairCheck(.cropTop, .cropBottom, h)
    if let focus = item.focus {
      guard focus.u.isFinite, focus.v.isFinite, (0...1).contains(focus.u), (0...1).contains(focus.v) else {
        throw MotionEditError.outOfBounds("Focus point must be inside the picture (0 to 100 %) on \(item.name)")
      }
    }
    if let frame = item.frame {
      let small = min(w, h), large = max(w, h)
      guard frame.borderWidth.isFinite, (0...small).contains(frame.borderWidth),
        frame.shadowBlur.isFinite, (0...small).contains(frame.shadowBlur),
        frame.shadowDistance.isFinite, (0...(4 * large)).contains(frame.shadowDistance),
        frame.shadowOpacity.isFinite, (0...1).contains(frame.shadowOpacity),
        frame.shadowAngle.isFinite, frame.borderColor.count == 3,
        frame.borderColor.allSatisfy({ $0.isFinite && (0...1).contains($0) })
      else { throw MotionEditError.outOfBounds("Picture frame values out of range on \(item.name)") }
    }
  }

  /// MM-08: v3 → v4 clamps out-of-range STATIC values into MM-02 and returns one note per change.
  public static func clampStaticTransforms(_ root: inout Sequence, settings: Settings, assets: [Asset]) -> [String] {
    let canvas = canvas(settings), lookup = lookup(assets)
    var notes: [String] = []
    func visit(_ item: inout TimelineItem) {
      // WO05-SOL-01: `Project(from:)` refuses a bad canvas before calling this; an unusable picture
      // size here anyway is left untouched for `validate` to refuse, never clamped against.
      if isPicture(item, assets: lookup), case let picture = boundsPicture(item, canvas: canvas, assets: lookup),
        (try? MotionPath.checkPicture(picture)) != nil
      {
        var t = item.transform
        for path in MotionPath.allCases {
          let v = path.get(t), range = path.bounds(picture: picture)
          let fixed = v.isFinite ? min(range.upperBound, max(range.lowerBound, v)) : path.get(Transform())
          if fixed != v {
            path.set(&t, fixed)
            notes.append("\(item.name): \(path.title) \(String(format: "%g", path.toDisplay(v))) \(path.unit.rawValue) was out of range, set to \(String(format: "%g", path.toDisplay(fixed))) \(path.unit.rawValue)")
          }
        }
        func pair(_ a: MotionPath, _ b: MotionPath, _ limit: Double) {
          let sum = a.get(t) + b.get(t)
          guard sum >= limit, sum > 0 else { return }
          let k = max(0, limit - 1) / sum
          let oldA = a.get(t), oldB = b.get(t)
          a.set(&t, oldA * k); b.set(&t, oldB * k)
          notes.append("\(item.name): \(a.title) + \(b.title) removed the whole picture, reduced to leave 1 px")
        }
        pair(.cropLeft, .cropRight, Double(picture.width))
        pair(.cropTop, .cropBottom, Double(picture.height))
        item.transform = t
      }
      switch item.content {
      case .compound(var s):
        for i in s.items.indices { visit(&s.items[i]) }
        item.content = .compound(s)
      case .storyline(var s):
        for i in s.items.indices { visit(&s.items[i]) }
        item.content = .storyline(s)
      default: break
      }
      for j in item.connected.indices { visit(&item.connected[j].item) }
    }
    for i in root.items.indices { visit(&root.items[i]) }
    return notes
  }

  /// MM-07b: the uniform spatial factor k for one item between two canvases.
  public static func spatialFactor(_ item: TimelineItem, from: Settings, to: Settings, assets: AssetLookup) -> Double {
    let oldCanvas = canvas(from), newCanvas = canvas(to)
    // M2: a sideways-stored phone photo uses its upright size, exactly as `fittedPicture` does.
    if case .asset(let clip) = item.content, let asset = assets[clip.assetID], case let size = uprightSize(asset), size.width > 0, size.height > 0 {
      let w = Double(size.width), h = Double(size.height)
      return min(Double(newCanvas.width) / w, Double(newCanvas.height) / h) / min(Double(oldCanvas.width) / w, Double(oldCanvas.height) / h)
    }
    return min(Double(newCanvas.width) / Double(oldCanvas.width), Double(newCanvas.height) / Double(oldCanvas.height))
  }
  /// MM-07b (R1-02, R2-01, R2-02): position, crop and frame sizes (static values, key values AND
  /// slopes) × k; scale, rotation, opacity, focus and every time untouched. Recursive over compound
  /// and storyline children and connected items. Same canvas size = no change at all.
  public static func remapSpatial(_ item: inout TimelineItem, from: Settings, to: Settings, assets: [Asset]) {
    guard from.width != to.width || from.height != to.height else { return }
    let lookup = lookup(assets), newCanvas = canvas(to)
    func visit(_ item: inout TimelineItem) {
      if isPicture(item, assets: lookup) {
        let k = spatialFactor(item, from: from, to: to, assets: lookup)
        scaleSpatial(&item, by: k, picture: fittedPicture(item, canvas: newCanvas, assets: lookup))
      }
      switch item.content {
      case .compound, .storyline, .title:
        let k = spatialFactor(item, from: from, to: to, assets: lookup)
        MaskModel.scaleSpatial(&item.effects, k: k, from: canvas(from), to: newCanvas)
      default: break
      }
      switch item.content {
      case .compound(var s):
        for i in s.items.indices { visit(&s.items[i]) }
        item.content = .compound(s)
      case .storyline(var s):
        for i in s.items.indices { visit(&s.items[i]) }
        item.content = .storyline(s)
      default: break
      }
      for j in item.connected.indices { visit(&item.connected[j].item) }
    }
    visit(&item)
  }
  /// Scales the spatial values of ONE item by k, then sets a value pushed past a bound only by
  /// floating rounding (relative excess ≤ 1e-9) to that bound.
  public static func scaleSpatial(_ item: inout TimelineItem, by k: Double, picture: CGSize, paths: Set<MotionPath>? = nil) {
    let wanted = paths ?? Set(MotionPath.allCases.filter(\.isSpatial))
    for path in wanted where path.isSpatial {
      path.set(&item.transform, snapToBound(path.get(item.transform) * k, path.bounds(picture: picture)))
    }
    for t in item.animation.indices where wanted.contains(item.animation[t].path) && item.animation[t].path.isSpatial {
      let path = item.animation[t].path, range = path.bounds(picture: picture), limit = path.slopeLimit(picture: picture)
      for i in item.animation[t].keys.indices {
        item.animation[t].keys[i].value = snapToBound(item.animation[t].keys[i].value * k, range)
        if let s = item.animation[t].keys[i].inSlope { item.animation[t].keys[i].inSlope = snapToBound(s * k, -limit...limit) }
        if let s = item.animation[t].keys[i].outSlope { item.animation[t].keys[i].outSlope = snapToBound(s * k, -limit...limit) }
      }
    }
    if paths == nil, var frame = item.frame {
      // SOL-01: measured on usable sides, so an unusable picture can never build a reversed range.
      let pw = MotionPath.usableSide(picture.width), ph = MotionPath.usableSide(picture.height)
      let small = min(pw, ph), large = max(pw, ph)
      frame.borderWidth = snapToBound(frame.borderWidth * k, 0...small)
      frame.shadowBlur = snapToBound(frame.shadowBlur * k, 0...small)
      frame.shadowDistance = snapToBound(frame.shadowDistance * k, 0...(4 * large))
      item.frame = frame
    }
    // Strict crop pairs: a rounding-only overrun is pulled just inside.
    func pair(_ a: MotionPath, _ b: MotionPath, _ limit: Double) {
      let sum = a.get(item.transform) + b.get(item.transform)
      if sum >= limit, sum > 0, sum - limit <= 1e-9 * limit {
        let f = limit * (1 - 1e-12) / sum
        a.set(&item.transform, a.get(item.transform) * f); b.set(&item.transform, b.get(item.transform) * f)
      }
    }
    pair(.cropLeft, .cropRight, Double(picture.width))
    pair(.cropTop, .cropBottom, Double(picture.height))
  }
  public static func snapToBound(_ v: Double, _ range: ClosedRange<Double>) -> Double {
    if v > range.upperBound, v - range.upperBound <= 1e-9 * max(abs(range.upperBound), 1e-300) { return range.upperBound }
    if v < range.lowerBound, range.lowerBound - v <= 1e-9 * max(abs(range.lowerBound), 1e-300) { return range.lowerBound }
    if v < range.lowerBound, range.lowerBound == 0, v > -1e-9 { return 0 }
    return v
  }
}
