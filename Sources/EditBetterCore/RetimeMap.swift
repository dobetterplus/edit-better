import Foundation

public struct RetimeRate: Codable, Equatable, Hashable, Sendable {
  public let numerator: Int64, denominator: Int64
  public static let normal = RetimeRate(1, 1), hold = RetimeRate(0, 1)
  public init(_ numerator: Int64, _ denominator: Int64) {
    precondition(numerator >= 0 && denominator > 0)
    var a = numerator, b = denominator
    while b != 0 { (a, b) = (b, a % b) }
    self.numerator = numerator / a; self.denominator = denominator / a
  }
  public init(percent: Double) throws {
    guard percent.isFinite, percent >= 2, percent <= 2000 else { throw EditError.invalid("speed_out_of_range") }
    self.init(Int64((percent * 10).rounded()), 1000)
  }
  public var percent: Double { Double(numerator) / Double(denominator) * 100 }
  public var isHold: Bool { numerator == 0 }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let n = try c.decode(Int64.self, forKey: .numerator), d = try c.decode(Int64.self, forKey: .denominator)
    guard n >= 0, d > 0 else { throw EditError.invalid("invalid_retime_rate") }
    self.init(n, d)
  }
}

/// The sole clip-local/content clock. Positions remain rational; only frame selection floors.
public struct RetimeMap: Codable, Equatable, Sendable {
  public struct Piece: Codable, Equatable, Sendable {
    public var duration: Time
    public var rate: RetimeRate
    public init(duration: Time, rate: RetimeRate) { self.duration = duration; self.rate = rate }
  }
  public var pieces: [Piece]
  public var preservePitch: Bool
  public let frameRate: FrameRate
  public var phase: Time
  public init(pieces: [Piece], frameRate: FrameRate, preservePitch: Bool = true, phase: Time = .zero) throws {
    guard !pieces.isEmpty, phase >= .zero, phase < (try frameRate.frame),
      pieces.allSatisfy({ $0.duration > .zero && frameRate.isAligned($0.duration) && ($0.rate.isHold || ($0.rate.percent >= 2 && $0.rate.percent <= 2000)) })
    else { throw EditError.invalid("invalid_retime_map") }
    // Prove that all subsequent nonthrowing clock arithmetic is representable.
    var total = Time.zero, span = Time.zero
    for p in pieces {
      total = try total + p.duration
      span = try span + p.duration.scaled(by: p.rate.numerator, over: p.rate.denominator)
    }
    _ = try phase + span
    self.pieces = pieces; self.frameRate = frameRate; self.preservePitch = preservePitch; self.phase = phase
  }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(pieces: c.decode([Piece].self, forKey: .pieces), frameRate: c.decode(FrameRate.self, forKey: .frameRate),
      preservePitch: c.decodeIfPresent(Bool.self, forKey: .preservePitch) ?? true, phase: c.decodeIfPresent(Time.self, forKey: .phase) ?? .zero)
  }
  public var duration: Time { pieces.reduce(.zero) { try! $0 + $1.duration } }
  public var sourceSpan: Time { pieces.reduce(.zero) { try! $0 + $1.duration.scaled(by: $1.rate.numerator, over: $1.rate.denominator) } }
  public var consumedFrames: Int64 { Self.frames(try! phase + sourceSpan, at: frameRate) }
  static func frames(_ time: Time, at rate: FrameRate) -> Int64 {
    let n = Int128(time.value) * Int128(rate.numerator), d = Int128(time.timescale) * Int128(rate.denominator)
    return Int64(n / d - (n < 0 && n % d != 0 ? 1 : 0))
  }
  static func roundedFrames(_ time: Time, at rate: FrameRate) -> Int64 {
    let n = Int128(time.value) * Int128(rate.numerator), d = Int128(time.timescale) * Int128(rate.denominator)
    return Int64(RetimeFault.on("EB_FAULT_RETIME_CEIL") ? (n + d - 1) / d : (n + d / 2) / d)
  }
  public func piece(atLocal t: Time) -> (index: Int, localStart: Time, contentStart: Time) {
    var local = Time.zero, source = phase
    for (i, p) in pieces.enumerated() {
      if t < (try! local + p.duration) || i == pieces.count - 1 { return (i, local, source) }
      local = try! local + p.duration
      source = try! source + p.duration.scaled(by: p.rate.numerator, over: p.rate.denominator)
    }
    preconditionFailure("Validated retime map is nonempty")
  }
  public func content(atLocal t: Time) -> Time {
    let p = piece(atLocal: t), rate = pieces[p.index].rate
    let source = RetimeFault.on("EB_FAULT_FLOOR_POSITION") && p.index > 0 ? try! frameRate.floor(p.contentStart) : p.contentStart
    return try! source + (t - p.localStart).scaled(by: rate.numerator, over: rate.denominator)
  }
  public func local(ofContent c: Time) -> Time? {
    guard c >= (RetimeFault.on("EB_FAULT_INVERSE_UNPHASED") ? .zero : phase) else { return nil }
    if RetimeFault.on("EB_FAULT_INVERSE_UNPHASED"), c >= (try! frameRate.time(Self.frames(sourceSpan, at: frameRate))) { return nil }
    var local = Time.zero, source = phase
    for p in pieces {
      if p.rate.isHold {
        if c == source { return local }
      } else {
        let end = try! source + p.duration.scaled(by: p.rate.numerator, over: p.rate.denominator)
        if c >= source && c < end { return try! local + (c - source).scaled(by: p.rate.denominator, over: p.rate.numerator) }
        source = end
      }
      local = try! local + p.duration
    }
    return nil
  }
  public func split(atLocal t: Time) throws -> (RetimeMap, RetimeMap) {
    guard t > .zero, t < duration, frameRate.isAligned(t) else { throw EditError.invalid("invalid_retime_split") }
    return try (window(from: .zero, duration: t).map, window(from: t, duration: duration - t).map)
  }
  /// Cut/extend a timeline window. The whole source part belongs to sourceIn; only its remainder stays here.
  func window(from start: Time, duration length: Time) throws -> (map: RetimeMap, sourceAdvance: Time) {
    guard length > .zero, frameRate.isAligned(start), frameRate.isAligned(length) else { throw EditError.invalid("invalid_retime_window") }
    let source = content(atLocal: start), whole = try frameRate.floor(source), end = try start + length
    var result: [Piece] = [], local = Time.zero
    if start < .zero { result.append(Piece(duration: try min(end, .zero) - start, rate: pieces[0].rate)) }
    for p in pieces {
      let next = try local + p.duration, a = max(start, local), b = min(end, next)
      if b > a { result.append(Piece(duration: try b - a, rate: p.rate)) }
      local = next
    }
    if end > duration { result.append(Piece(duration: try end - max(start, duration), rate: pieces.last!.rate)) }
    return (try RetimeMap(pieces: result, frameRate: frameRate, preservePitch: preservePitch, phase: source - whole), whole)
  }
  func edgeHandles(sourceIn: Time, assetDuration: Time) throws -> (head: Time, tail: Time) {
    let first = pieces[0].rate, last = pieces[pieces.count - 1].rate
    let sourceStart = try sourceIn + content(atLocal: .zero)
    let remaining = try max(.zero, assetDuration - sourceIn - content(atLocal: duration))
    return (try frameRate.floor(first.isHold ? Time(30) : sourceStart.scaled(by: first.denominator, over: first.numerator)),
      try frameRate.floor(last.isHold ? Time(30) : remaining.scaled(by: last.denominator, over: last.numerator)))
  }
  public static func content(_ map: RetimeMap?, atLocal t: Time) -> Time { map?.content(atLocal: t) ?? t }
  public static func local(_ map: RetimeMap?, ofContent c: Time) -> Time? { if let map { return map.local(ofContent: c) }; return c }
}

public extension TimelineItem {
  var retime: RetimeMap? { if case .asset(let clip) = content { return clip.retime }; return nil }
}

/// Fail-firsts are inert in the editor and enabled only in the check executable.
enum RetimeFault {
  private static let isCheck = URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == "ebcheck"
  static func value(_ key: String) -> String? {
    guard isCheck, let value = getenv(key) else { return nil }
    return String(cString: value)
  }
  static func on(_ key: String) -> Bool { value(key) == "1" }
}
