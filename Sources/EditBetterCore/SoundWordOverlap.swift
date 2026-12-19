import Foundation

/// FX-DUCK E5 (read-only): every placed sound effect that overlaps a spoken word on the EDITED timeline. Sounds and words
/// come from ONE plan: the sound's whole span as it plays (a peak-aligned sound's lead-in included), the words from
/// CaptionLayout's heard-word mapping of that same plan. Overlap is half-open: a sound starting exactly where a word ends
/// does not overlap it. A speech clip with no current transcript makes the answer INCOMPLETE, never "no overlaps".
public enum SoundWordOverlap {
  public struct Overlap: Equatable, Sendable {
    public var sound: UUID, soundName: String, word: String, wordStart: Time, wordEnd: Time, start: Time, end: Time
  }
  public struct Result: Equatable, Sendable {
    public var overlaps: [Overlap], soundsChecked: Int, incomplete: [String]
  }
  public static func find(project: Project, sequencePath: [UUID]) throws -> Result {
    let plan = try RenderPlan.make(project, sequencePath: sequencePath)
    var items: [UUID: TimelineItem] = [:]
    func walk(_ seq: Sequence) {
      for item in seq.items {
        items[item.id] = item
        if case .compound(let inner) = item.content { walk(inner) }
        if case .storyline(let inner) = item.content { walk(inner) }
        for c in item.connected { walk(Sequence(items: [c.item])) }
      }
    }
    walk(try TimelineAccess.sequence(project, path: sequencePath))
    // One span per sound clip (retimed pieces of one clip are contiguous).
    var spans: [UUID: (Time, Time)] = [:]
    for s in plan.segments where s.components != .videoOnly && !s.audioTracks.isEmpty {
      guard let item = items[s.itemID], case .asset(let clip) = item.content, clip.effectiveRole(in: project) == .effects else { continue }
      let end = try s.end
      if let old = spans[s.itemID] { spans[s.itemID] = (min(old.0, s.start), max(old.1, end)) } else { spans[s.itemID] = (s.start, end) }
    }
    let heard = try CaptionLayout.heardWords(plan: plan, project: project, sequencePath: sequencePath)
    var overlaps: [Overlap] = []
    for (id, span) in spans {
      for w in heard.words where w.itemID != id {
        let a = max(span.0, w.start), b = min(span.1, w.end)
        guard a < b || (RetimeFault.on("EB_FAULT_OVERLAP_CLOSED") && a == b) else { continue }
        overlaps.append(Overlap(sound: id, soundName: items[id]?.name ?? "a sound", word: w.word.text, wordStart: w.start, wordEnd: w.end, start: a, end: b))
      }
    }
    overlaps.sort { $0.start == $1.start ? ($0.sound == $1.sound ? $0.wordStart < $1.wordStart : $0.sound.uuidString < $1.sound.uuidString) : $0.start < $1.start }
    let incomplete = heard.notices.map { notice -> String in
      let file = notice.split(separator: ":", maxSplits: 1).first.map { URL(fileURLWithPath: String($0)).lastPathComponent } ?? notice
      return "incomplete: \(file) has no current transcript"
    }
    return Result(overlaps: overlaps, soundsChecked: spans.count, incomplete: incomplete)
  }
  public static func reply(project: Project, sequencePath: [UUID]) throws -> [String: Any] {
    let r = try find(project: project, sequencePath: sequencePath)
    func s(_ t: Time) -> Double { MotionTime.seconds(t) }
    var out: [String: Any] = [
      "overlaps": r.overlaps.map { o -> [String: Any] in
        ["sound": o.sound.uuidString, "sound_name": o.soundName, "word": o.word, "word_start_s": s(o.wordStart), "word_end_s": s(o.wordEnd),
         "overlap_start_s": s(o.start), "overlap_end_s": s(o.end)]
      },
      "count": r.overlaps.count, "sounds_checked": r.soundsChecked, "complete": r.incomplete.isEmpty,
      "units": ["*_s": "s on the timeline of the sequence read (the edited timeline)"],
    ]
    if !r.incomplete.isEmpty { out["incomplete"] = r.incomplete }
    return out
  }
}
