import Foundation

/// FX-DUCK E4: music that dips under Chris's voice. ONE setting lives on the music clip; the dip itself is never
/// stored. It is derived every time a plan is built, from the words heard on the EDITED timeline (CaptionLayout's one
/// time mapping), so a later cut, trim or move carries the dips with the words. The dip MULTIPLIES the clip's own
/// volume, keys, fades and transition ramps (it is one more factor in AudioEnvelope).
///
/// Ramp shape (documented; the FXDUCK truth check recomputes it independently):
/// speech is merged into intervals [s, e] (gaps shorter than `mergeGap` join). Each interval has a depth
///   d(t) = 0 before s − attack, rises LINEARLY to 1 at s (so the music is fully down when the first word starts,
///   house style "drop it before he speaks"), stays 1 through e, falls linearly to 0 at e + release.
/// Overlapping ramps take the deepest: D(t) = max over intervals. Gain = 10^(amountDB · D(t) / 20), i.e. linear in dB.
public struct MusicDucking: Codable, Equatable, Sendable {
  public var on: Bool
  /// How far the music goes down under speech, dB (negative).
  public var amountDB: Double
  /// Seconds the music takes to go down (ending as the first word starts) and to come back after the last word.
  public var attack: Double, release: Double
  public init(on: Bool = true, amountDB: Double = -12, attack: Double = 0.25, release: Double = 0.6) {
    self.on = on; self.amountDB = amountDB; self.attack = attack; self.release = release
  }
  /// Seed defaults (-12 dB, 0.25 s, 0.6 s); the House Style folder (11/2) measured no other ducking numbers.
  public static let defaults = MusicDucking()
  /// Pauses shorter than this stay ducked (the music doesn't pump between words).
  public static let mergeGap = 0.4
  public static let amountRange: ClosedRange<Double> = -40 ... -1
  public static let attackRange: ClosedRange<Double> = 0.01 ... 2
  public static let releaseRange: ClosedRange<Double> = 0.01 ... 5
  public func validate() throws {
    guard amountDB.isFinite, Self.amountRange.contains(amountDB) else { throw EditError.invalid("out_of_bounds: Ducking amount is -40 to -1 dB") }
    guard attack.isFinite, Self.attackRange.contains(attack) else { throw EditError.invalid("out_of_bounds: Ducking attack is 0.01 to 2 s") }
    guard release.isFinite, Self.releaseRange.contains(release) else { throw EditError.invalid("out_of_bounds: Ducking release is 0.01 to 5 s") }
  }
}

/// One merged stretch of speech, timeline seconds of the plan's sequence.
public struct DuckInterval: Equatable, Sendable {
  public var start: Double, end: Double
  public init(start: Double, end: Double) { self.start = start; self.end = end }
}

/// The speech a plan's music ducks under, plus the speech clips that could not be heard (no current transcript).
public struct DuckSpeech: Equatable, Sendable {
  public var intervals: [DuckInterval]
  public var notices: [String]
  public init(intervals: [DuckInterval], notices: [String]) { self.intervals = intervals; self.notices = notices }
}

/// A ducking setting resolved against speech: the factor AudioEnvelope multiplies in.
public struct DuckCurve: Equatable, Sendable {
  public var amountDB: Double, attack: Double, release: Double
  public var speech: [DuckInterval]
  public init(_ setting: MusicDucking, speech: [DuckInterval]) {
    amountDB = setting.amountDB; attack = setting.attack; release = setting.release; self.speech = speech
  }
  /// D(t), 0 (no dip) to 1 (full dip). Intervals are sorted and disjoint, so their ramp windows are ordered by both
  /// start and end: find the last window starting at or before t, then walk back while windows still reach t.
  public func depth(at t: Double) -> Double {
    if DuckFault.abrupt { return speech.contains { t >= $0.start && t <= $0.end } ? 1 : 0 }
    var lo = 0, hi = speech.count
    while lo < hi { let m = (lo + hi) / 2; if speech[m].start - attack <= t { lo = m + 1 } else { hi = m } }
    var i = lo - 1, best = 0.0
    while i >= 0 {
      let s = speech[i]
      if s.end + release <= t { break }
      let d: Double
      if t < s.start { d = (t - (s.start - attack)) / attack }
      else if t <= s.end { d = 1 }
      else { d = 1 - (t - s.end) / release }
      best = max(best, min(1, max(0, d)))
      if best >= 1 { break }
      i -= 1
    }
    return best
  }
  public func gain(at t: Double) -> Double {
    let d = depth(at: t)
    return d == 0 ? 1 : pow(10, amountDB * d / 20)
  }
  /// The windows where the gain changes (attack and release ramps), timeline seconds.
  public var rampWindows: [(Double, Double)] { speech.flatMap { [($0.start - attack, $0.start), ($0.end, $0.end + release)] } }
}

/// Check-only fault hooks (fire only in a binary named ebcheck): each makes one FXDUCK check fail at its own claim.
enum DuckFault {
  static let abrupt = RetimeFault.on("EB_FAULT_DUCK_ABRUPT")          // a step instead of the ramps
  static let sourceTimes = RetimeFault.on("EB_FAULT_DUCK_SOURCETIMES") // dips at the words' SOURCE times (baked, not edited)
  static let silent = RetimeFault.on("EB_FAULT_DUCK_SILENT")          // missing transcripts not reported
}

public enum MusicDuckingPlan {
  /// The setting on a placed item, when it is on.
  static func settings(_ sequence: Sequence) -> [UUID: MusicDucking] {
    var out: [UUID: MusicDucking] = [:]
    func walk(_ seq: Sequence) {
      for item in seq.items {
        visit(item)
        for c in item.connected { visit(c.item) }
      }
    }
    func visit(_ item: TimelineItem) {
      switch item.content {
      case .asset(let clip): if let d = clip.ducking, d.on { out[item.id] = d }
      case .compound(let s), .storyline(let s): walk(s)
      case .gap, .title: break
      }
    }
    walk(sequence)
    return out
  }
  /// Speech heard on an ALREADY BUILT plan (no second RenderPlan.make). Ducked clips never duck under themselves.
  public static func speech(plan: RenderPlan, project: Project, sequencePath: [UUID], excluding ducked: Set<UUID>) throws -> DuckSpeech {
    let heard = try CaptionLayout.heardWords(plan: plan, project: project, sequencePath: sequencePath)
    var intervals: [DuckInterval] = []
    for word in heard.words where !ducked.contains(word.itemID) {
      let a = MotionTime.seconds(DuckFault.sourceTimes ? word.word.start : word.start), b = MotionTime.seconds(DuckFault.sourceTimes ? word.word.end : word.end)
      guard b > a else { continue }
      intervals.append(DuckInterval(start: a, end: b))
    }
    intervals.sort { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
    var merged: [DuckInterval] = []
    for i in intervals {
      if let last = merged.last, i.start - last.end < MusicDucking.mergeGap { merged[merged.count - 1].end = max(last.end, i.end) }
      else { merged.append(i) }
    }
    return DuckSpeech(intervals: merged, notices: heard.notices)
  }
  /// The speech for a project's open (or given) sequence, before any export role filtering. nil = nothing ducks.
  public static func speech(project: Project, sequencePath: [UUID] = []) throws -> DuckSpeech? {
    let sequence = try TimelineAccess.sequence(project, path: sequencePath)
    let ducked = settings(sequence)
    guard !ducked.isEmpty else { return nil }
    let plan = try RenderPlan.make(project, sequencePath: sequencePath, duckSpeech: DuckSpeech(intervals: [], notices: []))
    return try speech(plan: plan, project: project, sequencePath: sequencePath, excluding: Set(ducked.keys))
  }
  /// Called once at the end of RenderPlan.make. `given` = speech worked out before an export filtered roles.
  static func attach(_ plan: inout RenderPlan, project: Project, sequence: Sequence, sequencePath: [UUID], given: DuckSpeech?) throws {
    let ducked = settings(sequence)
    guard !ducked.isEmpty, plan.segments.contains(where: { ducked[$0.itemID] != nil }) else { return }
    let speech = try given ?? speech(plan: plan, project: project, sequencePath: sequencePath, excluding: Set(ducked.keys))
    guard !speech.intervals.isEmpty else { return }
    for i in plan.segments.indices {
      guard let setting = ducked[plan.segments[i].itemID] else { continue }
      plan.segments[i].envelope.duck = DuckCurve(setting, speech: speech.intervals)
    }
  }
  /// Plain warnings for the panel tool and the inspector: speech clips the ducking can't hear. Empty = all heard.
  public static func warnings(project: Project, sequencePath: [UUID]) -> [String] {
    guard !DuckFault.silent, let speech = try? speech(project: project, sequencePath: sequencePath) else { return [] }
    return speech.notices.map { notice in
      let file = notice.split(separator: ":", maxSplits: 1).first.map { URL(fileURLWithPath: String($0)).lastPathComponent } ?? notice
      return "The music can't duck under \(file): it has no current transcript. Transcribe it and the dips appear."
    }
  }
}
