import Foundation

public enum CaptionExport {
  public static var isAvailable: Bool { true }
  /// The caller supplies a staging URL. Atomic UTF-8 writing finishes before
  /// Exporter's existing movie/stems/SRT replacement transaction is installed.
  public static func writeSRT(project: Project, sequencePath: [UUID] = [], start: Time = .zero, to url: URL) throws {
    try project.validate()
    guard start >= .zero else { throw EditError.invalid("bad_range") }
    let result = CaptionLayout.layout(project: project, sequencePath: sequencePath)
    if let failure = result.notices.first(where: { $0.hasPrefix("Captions could not") }) { throw EditError.invalid(failure) }
    let rate = result.table.frameRate
    let duration = try RenderPlan.make(project, sequencePath: sequencePath).duration
    let exportEnd = try rate.time(CaptionLayout.firstFrame(duration, rate: rate))
    var cues: [String] = []
    for page in result.pages {
      let shown = try rate.time(CaptionLayout.firstFrame(page.start, rate: rate))
      let hidden = try min(exportEnd, rate.time(CaptionLayout.firstFrame(page.end, rate: rate)))
      guard hidden > max(shown, start) else { continue }
      let a = try max(shown, start) - start, b = try hidden - start
      let text = page.words.map(\.word.text).joined(separator: " ")
      cues.append("\(cues.count + 1)\n\(try timestamp(a)) --> \(try timestamp(b))\n\(text)\n\n")
    }
    try Data(cues.joined().utf8).write(to: url, options: .atomic)
  }
  private static func timestamp(_ t: Time) throws -> String {
    let n = Int128(t.value) * 1000, d = Int128(t.timescale)
    guard n >= 0, let ms = Int64(exactly: (2 * n + d) / (2 * d)) else { throw EditError.invalid("caption_time_overflow") }
    return String(format: "%02lld:%02lld:%02lld,%03lld", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
  }
}
