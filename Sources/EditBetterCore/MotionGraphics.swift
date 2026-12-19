import CryptoKit
import Darwin
import Foundation

/// WO-08 lane 3b (L3b; `retime` goes to L3d after merge): HyperFrames titles made to order and My Titles.
/// Pure file + text work, no rendering (that is `HyperFramesRunner`) and no history (routers build the operations).
///
/// A render job folder `<Library>/Generated/Motion/<key>/` is CONTENT-ADDRESSED: `key` = SHA-256 over the pristine
/// composition, the variable values, the canvas, the render rate and the pinned HyperFrames version, so identical
/// inputs land in the same folder and reuse its render (MG-09 / MG-C4). Inside:
///   `src/`        the pristine composition (template copy, or Claude's index.html + the bundled vendor/fonts)
///   `stage/`      what HyperFrames renders: `src/` + the stage injection (VENDOR.md contract, byte-equal to
///                 eb-inject.py) + the MG-12 page policy as the first element of `<head>`
///   `values.json` the variable values (`--variables-file`), `render.mov` the ProRes 4444 render,
///   `receipt.json` what was rendered (key, seconds, frames, size, rate, version)
public enum MotionGraphics {
  public static let setA5Name = "Reading Reddit - Set A5"
  /// Finished media stays in place (the 4K loop trimmed to his 5952x3136 frame shape, so it fills edge to edge); tests can point the same browser path at a fixture.
  public static let setA5MovieKey = "EditBetterSetA5Movie"
  /// The movie's own place: the `EditBetterSetA5Movie` preference, else `<Library>/Backgrounds/`. nil thumbnail = tile hidden.
  public static var setA5Movie: URL {
    if let path = ProcessInfo.processInfo.environment["EDITBETTER_BG_A5_MOVIE"] ?? UserDefaults.standard.string(forKey: setA5MovieKey) { return URL(fileURLWithPath: path) }
    return (LibraryLocator.shared.location ?? URL(fileURLWithPath: NSTemporaryDirectory())).appendingPathComponent("Backgrounds/reading-reddit-set-6k-frame.mp4")
  }
  public static let backgrounds: [(folder: String, name: String)] = [
    ("navy-light-shaft", "Navy Light Shaft"),
    ("reading-reddit-set-a5", setA5Name)]
  /// Single ordered catalogue. Seeding, My Titles ordering and display names derive from this table.
  public static let bundledTitles: [(folder: String, name: String)] = [
    ("listicle-a", "Listicle (Plus Tag Stack)"),
    ("listicle-glass", "Listicle (Glass)"),
    ("arrows", "Hand-drawn Arrow"),
    ("subscribe-click", "Subscribe Click"),
    ("plus-swell", "Plus Swell"),
    ("plus-stamp", "Plus Stamp"),
    ("keyword-slam", "Keyword Slam"),
    ("progress-bar", "Progress Bar"),
    ("tile-wall", "Tile Wall"),
    ("focus-brackets", "Focus Brackets"),
    ("thumb-strip", "Thumbnail Strip"),
    ("icon-drop", "Icon Drop"),
    ("3d-card-depth", "Cards in Depth"),
    ("3d-particle-plus", "Particle Plus"),
    ("3d-plus-hero", "Three Dimensional Plus"),
    ("data-bars", "Bar Chart"),
    ("data-before-after", "Before and After"),
    ("data-big-number", "Big Number"),
    ("data-donut", "Donut Chart"),
    ("data-line-glow", "Glowing Line Chart"),
    ("ic-bell-alert", "Bell Alert"),
    ("ic-draw-fill-bounce", "Draw Fill Bounce"),
    ("ic-grid-assemble", "Icon Grid"),
    ("ic-morph-chain", "Morphing Icons"),
    ("ic-orbit", "Orbiting Icons"),
    ("kt-char-cascade", "Character Cascade"),
    ("kt-flyby", "Flyby Type"),
    ("kt-line-mask", "Line Reveal"),
    ("kt-marker-sweep", "Marker Sweep"),
    ("kt-odometer", "Odometer"),
    ("kt-typewriter", "Typewriter"),
    ("kt-word-punch", "Word Punch"),
    ("lt-check-type", "Check and Type"),
    ("lt-email-count", "Email Counter"),
    ("lt-grid-nine", "Animated Grid"),
    ("lt-piggy-savings", "Savings"),
    ("lt-signature-type", "Signature"),
    ("lt-status-check", "Status Check"),
    ("sp-blob-morph", "Morphing Blob"),
    ("sp-paper-plane", "Paper Plane"),
    ("sp-plus-wipe", "Plus Transition"),
    ("sp-route-pins", "Route Pins"),
    ("animated-icon", "Animated Icon"),
    ("day-label", "Day Label"),
    ("confetti", "Confetti")] + backgrounds.filter { $0.name != setA5Name }
  public static let kitFolders = bundledTitles.map(\.folder)
  public static let displayNames = Dictionary(uniqueKeysWithValues: bundledTitles.map { ($0.folder, $0.name) })
  public static let excludedKitFolders = ["keyword-echo", "plus-wipe", "listicle-b", "listicle-c"]
  public static let libraryFolder = "Motion Library"
  public static let generatedFolder = "Generated/Motion"
  /// The seeding marker inside a seeded My Titles folder: the digest of what Edit Better put there.
  public static let seedMarker = ".eb-seed.json"
  /// The values a saved title starts from (Clip › Save to My Titles…, `motion_graphic_save`).
  public static let savedValuesFile = "saved-values.json"
  public static let posterFile = "poster.png"

  // MARK: MG-02 rate

  /// HyperFrames renders 24, 30 or 60: 23.976 / 24 → 24; 25, 29.97, 30 → 30; 50, 59.94, 60 → 60.
  public static func renderRate(for rate: FrameRate) -> Int {
    let fps = Double(rate.numerator) / Double(rate.denominator)
    if fps < 24.5 { return 24 }
    if fps < 45 { return 30 }
    return 60
  }

  // MARK: the stage contract (graphics/panel-kit/VENDOR.md "Stage contract"; reference eb-inject.py)

  public struct Stage: Equatable, Sendable {
    public var W: Double, H: Double, s: Double, canvasW: Int, canvasH: Int
    public init(canvasW: Int, canvasH: Int) {
      self.canvasW = canvasW; self.canvasH = canvasH
      W = 1080.0 * Double(canvasW) / Double(canvasH); H = 1080; s = Double(canvasH) / 1080.0
    }
  }
  /// Shortest round-trip form; whole numbers without a point (Python `repr` / JavaScript `toString` for doubles).
  public static func stageNumber(_ x: Double) -> String {
    if x == x.rounded(), abs(x) < 1e15 { return String(Int64(x)) }
    return "\(x)"
  }
  /// Byte-for-byte eb-inject.py `inject` (VENDOR.md): root size, viewport meta, the stage's custom properties,
  /// `window.__eb` in front of the first `<script`. Refuses a template that isn't stage-policy ready.
  public static func stageInject(_ source: String, canvasW: Int, canvasH: Int) throws -> String {
    guard canvasW > 0, canvasH > 0 else { throw EditError.invalid("bad_canvas") }
    let st = Stage(canvasW: canvasW, canvasH: canvasH)
    var html = source
    guard html.contains("window.__eb") else { throw EditError.invalid("template does not read window.__eb (not stage-policy ready)") }
    let roots = matches(#"<div id="root"[^>]*>"#, html)
    guard roots.count == 1 else { throw EditError.invalid("expected one #root tag, found \(roots.count)") }
    let tag = roots[0]
    guard matches(#"data-width="\d+""#, tag).count == 1, matches(#"data-height="\d+""#, tag).count == 1 else {
      throw EditError.invalid("#root needs exactly one data-width and one data-height")
    }
    var newTag = replacing(#"data-width="\d+""#, in: tag, with: "data-width=\"\(canvasW)\"")
    newTag = replacing(#"data-height="\d+""#, in: newTag, with: "data-height=\"\(canvasH)\"")
    html = replacingFirst(tag, in: html, with: newTag)
    let viewport = matches(#"<meta name="viewport" content="width=\d+, height=\d+" />"#, html)
    guard viewport.count == 1 else { throw EditError.invalid("expected one viewport meta, found \(viewport.count)") }
    html = replacingFirst(viewport[0], in: html, with: "<meta name=\"viewport\" content=\"width=\(canvasW), height=\(canvasH)\" />")
    let stages = matches(#"<div id="eb-stage"[^>]*>"#, html)
    guard stages.count == 1, stages[0] == "<div id=\"eb-stage\">" else { throw EditError.invalid("expected exactly one bare <div id=\"eb-stage\"> (no attributes)") }
    html = replacingFirst("<div id=\"eb-stage\">", in: html,
      with: "<div id=\"eb-stage\" style=\"--eb-w:\(stageNumber(st.W))px;--eb-h:1080px;--eb-s:\(stageNumber(st.s))\">")
    let js = "{W:\(stageNumber(st.W)),H:\(stageNumber(st.H)),s:\(stageNumber(st.s)),canvasW:\(canvasW),canvasH:\(canvasH)}"
    guard let i = html.range(of: "<script") else { throw EditError.invalid("no <script> tag") }
    html.replaceSubrange(i.lowerBound..<i.lowerBound, with: "<script>window.__eb = \(js);</script>\n    ")
    return html
  }

  // MARK: MG-12 page policy, MG-04 safe-HTML scan

  /// MG-12 (2), verbatim: the first element of `<head>` in every rendered composition.
  public static let csp = "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'self' data: blob:; script-src 'self' 'unsafe-inline' 'unsafe-eval' blob:; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; media-src 'self' data: blob:; connect-src 'self'; worker-src 'self' blob:; frame-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none'\">"
  /// Inserts `csp` as the first element of `<head>`. A composition carrying its own policy element → `csp_override`.
  public static func insertCSP(_ html: String) throws -> String {
    if html.range(of: "http-equiv=[\"']?content-security-policy", options: [.regularExpression, .caseInsensitive]) != nil {
      throw EditError.invalid("csp_override")
    }
    guard let head = html.range(of: "<head[^>]*>", options: [.regularExpression, .caseInsensitive]) else { throw EditError.invalid("no <head> tag") }
    var out = html
    out.insert(contentsOf: csp, at: head.upperBound)
    return out
  }
  /// XML namespace names are identifiers, never fetched (the kit's inline SVG uses them).
  static let namespaces = ["http://www.w3.org/2000/svg", "http://www.w3.org/1999/xlink", "http://www.w3.org/1999/xhtml", "http://www.w3.org/XML/1998/namespace"]
  /// MG-04: a friendly early refusal only (the boundary is `ToolSandbox` + the page policy). Refuses `http:`, `https:`,
  /// `file:`, `ftp:`, `ws:`/`wss:`, protocol-relative `//host`, absolute paths and `..` in src/href/url()/import, and
  /// a composition's own page policy. Returns the first offending reference in the error.
  public static func safeHTMLScan(_ source: String) throws {
    var html = source
    for ns in namespaces { html = html.replacingOccurrences(of: ns, with: "") }
    if html.range(of: "http-equiv=[\"']?content-security-policy", options: [.regularExpression, .caseInsensitive]) != nil {
      throw EditError.invalid("csp_override")
    }
    let schemes = #"(?i)\b(https?|file|ftp|wss?):"#
    if let hit = firstMatch(schemes, html) { throw EditError.invalid("external_reference: \(hit)") }
    // attribute or CSS references that leave the folder: src=/href=/url(/@import/import ... from
    let refs = #"(?i)(?:\b(?:src|href|xlink:href|poster|data|action|srcset)\s*=\s*["']?|url\(\s*["']?|@import\s+["']|\bfrom\s+["']|\bimport\s*\(\s*["'])\s*([^"')\s>]*)"#
    let regex = try NSRegularExpression(pattern: refs)
    for m in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
      guard let r = Range(m.range(at: 1), in: html) else { continue }
      let ref = String(html[r])
      if ref.hasPrefix("/") || ref.hasPrefix("\\") || ref.contains("..") || ref.hasPrefix("~") {
        throw EditError.invalid("external_reference: \(ref)")
      }
    }
  }

  // MARK: variables + sidecar

  /// The composition's declared variables (`<html data-composition-variables='[…]'>`, HyperFrames' contract).
  public static func declaredVariables(html: String) throws -> [MotionVariable] {
    guard let tag = html.range(of: "<html[^>]*>", options: .regularExpression) else { return [] }
    let open = String(html[tag])
    let pattern = #"data-composition-variables\s*=\s*(?:'([^']*)'|"([^"]*)")"#
    let regex = try NSRegularExpression(pattern: pattern)
    guard let m = regex.firstMatch(in: open, range: NSRange(open.startIndex..., in: open)) else { return [] }
    var json = ""
    if let r = Range(m.range(at: 1), in: open) { json = String(open[r]) } else if let r = Range(m.range(at: 2), in: open) { json = String(open[r]) }
    json = json.replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&amp;", with: "&")
    do { return try JSONDecoder().decode([MotionVariable].self, from: Data(json.utf8)) }
    catch { throw EditError.invalid("bad_variable: data-composition-variables is not valid (\(error))") }
  }
  /// One extra field the inspector uses that `MotionVariable` (S0-C, frozen) doesn't carry: a number's `step`.
  public static func steps(html: String) -> [String: Double] {
    guard let tag = html.range(of: "<html[^>]*>", options: .regularExpression) else { return [:] }
    let open = String(html[tag])
    guard let r = open.range(of: #"data-composition-variables\s*=\s*'([^']*)'"#, options: .regularExpression) else { return [:] }
    let body = open[r].drop(while: { $0 != "'" }).dropFirst().dropLast()
    guard let list = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [[String: Any]] else { return [:] }
    var out: [String: Double] = [:]
    for v in list { if let id = v["id"] as? String, let step = (v["step"] as? NSNumber)?.doubleValue { out[id] = step } }
    return out
  }
  public struct Sidecar: Codable, Equatable, Sendable {
    public var purpose: GeneratedPurpose, lengthKnob: String?, lengthMode: String, minSeconds: Double, maxSeconds: Double, captionSafeKnob: String?
    public init(purpose: GeneratedPurpose, lengthKnob: String?, lengthMode: String, minSeconds: Double, maxSeconds: Double, captionSafeKnob: String?) {
      self.purpose = purpose; self.lengthKnob = lengthKnob; self.lengthMode = lengthMode; self.minSeconds = minSeconds; self.maxSeconds = maxSeconds; self.captionSafeKnob = captionSafeKnob
    }
  }
  public static func sidecar(folder: URL) -> Sidecar? {
    guard let data = try? Data(contentsOf: folder.appendingPathComponent("edit-better.json")) else { return nil }
    return try? JSONDecoder().decode(Sidecar.self, from: data)
  }

  /// Delta §3.2, the ONE function hand and Claude use: every declared variable at its declared default, then the
  /// template's saved values (My Titles saves), then `captionSafe = (project.captions?.enabled == true)` for a template
  /// whose sidecar names a caption knob, then the caller's explicit values (an explicit `captionSafe` wins). The
  /// template's own `captionSafe` default never decides.
  public static func defaultValues(for variables: [MotionVariable], sidecar: Sidecar?, saved: [String: VariableValue] = [:],
    project: Project, explicit: [String: VariableValue] = [:]) -> [String: VariableValue] {
    var values: [String: VariableValue] = [:]
    for v in variables { values[v.id] = v.defaultValue }
    for (k, v) in saved where values[k] != nil { values[k] = v }
    if let knob = sidecar?.captionSafeKnob, let decl = variables.first(where: { $0.id == knob }), decl.type == .boolean {
      values[knob] = .boolean(project.captions?.enabled == true)
    }
    for (k, v) in explicit { values[k] = v }
    return values
  }
  /// Explicit values from a command or the inspector, typed against the declarations (`bad_variable` otherwise).
  public static func typedValues(_ raw: [String: Any], variables: [MotionVariable]) throws -> [String: VariableValue] {
    var out: [String: VariableValue] = [:]
    for (key, value) in raw {
      // GLASS: the shape-pass switch is set only by Edit Better's own second render, never by a command or the inspector.
      if key == GlassTitles.maskKnob { throw EditError.invalid("bad_variable: \(key) is set by Edit Better itself") }
      guard let decl = variables.first(where: { $0.id == key }) else { throw EditError.invalid("bad_variable: \(key) is not one of this graphic's values") }
      switch decl.type {
      case .string, .enum:
        guard let s = value as? String else { throw EditError.invalid("bad_variable: \(key) must be text") }
        if decl.type == .enum, decl.options?.contains(where: { $0.value == s }) != true { throw EditError.invalid("bad_variable: \(key) must be one of \(decl.options?.map(\.value) ?? [])") }
        out[key] = .string(s)
      case .number:
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { throw EditError.invalid("bad_variable: \(key) must be a number") }
        let d = n.doubleValue
        if let lo = decl.min, d < lo { throw EditError.invalid("bad_variable: \(key) must be at least \(stageNumber(lo))") }
        if let hi = decl.max, d > hi { throw EditError.invalid("bad_variable: \(key) must be at most \(stageNumber(hi))") }
        out[key] = .number(d)
      case .boolean:
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw EditError.invalid("bad_variable: \(key) must be true or false") }
        out[key] = .boolean(n.boolValue)
      case .color:
        guard let s = value as? String, s.hasPrefix("#"), [3, 4, 6, 8].contains(s.count - 1), s.dropFirst().allSatisfy(\.isHexDigit) else {
          throw EditError.invalid("bad_variable: \(key) must be a colour like #fcbc04")
        }
        out[key] = .string(s.lowercased())
      }
    }
    return out
  }
  /// Values as JSON with sorted keys (the variables file, the render key, `saved-values.json`).
  public static func valuesJSON(_ values: [String: VariableValue]) throws -> Data {
    let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
    return try enc.encode(values)
  }

  /// L3d owns only its bound length jobs; unbound placement renders retain their Cancel button (F25).
  @MainActor private static var lengthJobs: Set<JobID> = []
  public static let cutPieceTrimStatus = "This piece was cut from a longer title, so it trims like a clip."
  /// Shared across hand and Claude: SHA-256 name UUID, first 16 bytes, RFC 4122 v5/variant bits.
  public static func retargetAssetID(item: UUID, currentAsset: UUID, outputPath: String) -> UUID {
    var bytes = Array(SHA256.hash(data: Data(("eb-retarget|" + item.uuidString + "|" + currentAsset.uuidString + "|" + outputPath).utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0f) | 0x50; bytes[8] = (bytes[8] & 0x3f) | 0x80
    return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
      bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
  }
  /// Count the WHOLE project, including unopened compounds, connected clips and storylines.
  public static func generatedReferenceCount(_ asset: UUID, in project: Project) -> Int {
    func count(_ item: TimelineItem) -> Int {
      var n = 0
      switch item.content {
      case .asset(let clip): n = clip.assetID == asset ? 1 : 0
      case .compound(let seq), .storyline(let seq): n = seq.items.reduce(0) { $0 + count($1) }
      default: break
      }
      return n + item.connected.reduce(0) { $0 + count($1.item) }
    }
    return project.root.items.reduce(0) { $0 + count($1) }
  }

  /// Pure length planning, shared by feedback and the render entry point below. Bounds are KNOB bounds.
  /// A nil result means the graphic has ordinary clip-trim behaviour.
  public static func retime(item id: UUID, to seconds: Double, project: Project, library: URL) throws
    -> (source: URL, values: [String: VariableValue], lower: Double, upper: Double, seconds: Double, refusal: String?)?
  {
    guard seconds.isFinite else { throw EditError.invalid("Length must be finite") }
    let sequence = try Editor.current(project)
    guard let item = TimelineAccess.item(id, in: sequence), case .asset(let clip) = item.content,
      let asset = project.assets.first(where: { $0.id == clip.assetID }), let generated = asset.generated
    else { return nil }
    guard clip.sourceIn == .zero else { return nil }
    let src = library.appendingPathComponent(generated.folder).appendingPathComponent("src")
    return try length(source: src, values: generated.values, authoredSeconds: generated.seconds, to: seconds, purpose: generated.purpose)
  }

  /// The same authored limits for proposal preflight and the actual length edit.
  public static func length(source src: URL, values original: [String: VariableValue], authoredSeconds: Double,
    to seconds: Double, purpose: GeneratedPurpose) throws
    -> (source: URL, values: [String: VariableValue], lower: Double, upper: Double, seconds: Double, refusal: String?)?
  {
    guard let side = sidecar(folder: src), let knob = side.lengthKnob, side.lengthMode != "fixed" else { return nil }
    guard side.minSeconds.isFinite, side.maxSeconds.isFinite, side.minSeconds <= side.maxSeconds else {
      throw EditError.invalid("This graphic's length limits are invalid")
    }
    var values = original
    let constant: Double
    var segments: [Double] = []
    switch side.lengthMode {
    case "add":
      guard case .number(let old) = values[knob], old.isFinite else { throw EditError.invalid("This graphic's length knob must be a number") }
      constant = authoredSeconds - old
    case "lastSegment":
      guard case .string(let text) = values[knob] else { throw EditError.invalid("This graphic's segments must be text") }
      // The template's parser accepts whitespace/comma/semicolon/pipe, drops nonpositive values, clamps each,
      // takes at most 60, and uses its default when none remain.
      segments = text.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;|")))
        .compactMap(Double.init).filter { $0.isFinite && $0 > 0 }.prefix(60).map { min(600, max(0.2, $0)) }
      if segments.isEmpty { segments = [2, 1.5, 1.8] }
      constant = segments.dropLast().reduce(0, +)
    default: throw EditError.invalid("This graphic's length mode is unsupported")
    }
    let lower = constant + side.minSeconds, upper = constant + side.maxSeconds
    guard lower.isFinite, upper.isFinite, upper > 0 else { throw EditError.invalid("This graphic's total length limits are invalid") }
    let clamped = min(upper, max(lower, seconds))
    if side.lengthMode == "add" { values[knob] = .number(min(side.maxSeconds, max(side.minSeconds, clamped - constant))) }
    else { segments[segments.count - 1] = min(side.maxSeconds, max(side.minSeconds, clamped - constant)); values[knob] = .string(segments.map(stageNumber).joined(separator: ", ")) }
    let noun = purpose == .transition ? "transition" : "graphic"
    let refusal: String?
    if seconds > upper + 1e-9 { refusal = "This \(noun) can't get longer than \(stageNumber(upper)) s" }
    else if seconds < lower - 1e-9 { refusal = "This \(noun) can't get shorter than \(stageNumber(lower)) s" }
    else { refusal = nil }
    return (src, values, lower, upper, clamped, refusal)
  }

  /// Marked media stretches its settled frame. This door precedes every render-only requirement.
  public static func markedRetime(item id: UUID, to requested: Time, project: Project,
    startEdge: Bool = false) throws -> (duration: Time, operation: EditOperation)?
  {
    let sequence = try Editor.current(project)
    guard let item = TimelineAccess.item(id, in: sequence), case .asset(let clip) = item.content,
      let asset = project.assets.first(where: { $0.id == clip.assetID }), let marks = asset.buildMarks
    else { return nil }
    guard requested <= (try Time(3600)) else { throw EditError.invalid("Titles can be at most 1 hour long.") }
    let rate = project.settings.frameRate
    let minimumTime = try marks.buildIn + asset.duration - marks.buildOut
    let floor = try rate.floor(minimumTime)
    let minimum = try floor < minimumTime ? floor + rate.frame : floor
    let layout = try TimelineLayout.make(project, zoom: 1, size: .zero)
    guard let rect = layout.clips.first(where: { $0.id == id }) else { throw EditError.invalid("Trim item missing") }
    // A short blade piece may shorten to one frame; it must never grow on a shortening edit.
    let lower = try item.duration < minimum ? rate.frame : minimum
    var duration = max(lower, try rate.floor(requested))
    if startEdge, rect.lane != 0 { duration = min(duration, try rect.start + item.duration) }
    let operation = try changeLengthOperation(item: id, oldDuration: item.duration, duration: duration,
      start: rect.start, lane: rect.lane, startEdge: startEdge)
    return (duration, operation)
  }

  /// One named batch for both marked duration edits and completed re-renders.
  private static func changeLengthOperation(item id: UUID, oldDuration: Time, duration: Time,
    start: Time, lane: Int, startEdge: Bool, replacement: EditOperation? = nil) throws -> EditOperation
  {
    let delta = try duration - oldDuration
    if delta == .zero, replacement == nil { return .batch([]) }
    let trim = EditOperation.trimEnd(id, by: delta)
    var operations: [EditOperation]
    if let replace = replacement { operations = delta < .zero ? [trim, replace] : [replace, trim] }
    else { operations = [trim] }
    if startEdge, lane != 0 { operations.append(.moveConnected(id, at: try start - delta, lane: lane)) }
    return .named("Change Length", .batch(operations))
  }

  /// THE length-edit entry point for hand drags, keyboard trims and motion_graphic_retime.
  /// Reuses MG-09's runner/queue and MG-13's atomic binding recheck. Nothing edits history until completion.
  @MainActor @discardableResult public static func retime(item id: UUID?, to seconds: Double, host: StepThreeHost,
    source: CommandSource = .external, startEdge: Bool = false, cancelPending: Bool = false) throws -> JobID?
  {
    if cancelPending {
      // JobCenter is owned by the document host; another window's jobs have no status here.
      let pending = lengthJobs.filter { job in
        guard let status = host.s3Jobs.status(job), status.kind == .render,
          [.queued, .running, .completed, .waiting].contains(status.state) else { return false }
        return status.binding?.documentGeneration == MotionGraphicActions.documentGeneration(host)
      }
      for job in pending { host.s3Jobs.cancel(job) }
      return pending.first
    }
    guard let id else { throw EditError.invalid("A graphic item is required") }
    let project = host.s3Project
    guard seconds.isFinite, abs(seconds) < Double(Int64.max) / 1_000_000 else {
      throw EditError.invalid("Length must be finite and representable")
    }
    let current = TimelineAccess.item(id, in: try Editor.current(project))
    let rate = project.settings.frameRate
    if seconds > 3600, let current, case .asset(let clip) = current.content,
      project.assets.first(where: { $0.id == clip.assetID })?.buildMarks != nil {
      throw EditError.invalid("Titles can be at most 1 hour long.")
    }
    let frames = seconds * Double(rate.numerator) / Double(rate.denominator)
    guard abs(frames) < Double(Int64.max) else { throw EditError.invalid("Length is too large") }
    let requested: Time
    if let current, abs(seconds - current.duration.cmTime.seconds) < 1e-9 { requested = current.duration }
    else { requested = try rate.time(Int64(floor(frames + 1e-9))) }
    if let marked = try markedRetime(item: id, to: requested, project: project, startEdge: startEdge) {
      try host.s3Apply(marked.operation, source: source)
      host.s3Status(marked.duration == current?.duration ? "Length unchanged." : "Changed length.")
      return nil
    }
    let (item, asset) = try MotionGraphicActions.generatedClip(id, project: project)
    guard let commitHost = host as? JobCommitHost else { throw EditError.invalid("No background jobs here") }
    let library = try MotionGraphicActions.library(host)
    guard let length = try retime(item: id, to: seconds, project: project, library: library) else {
      let message: String
      if case .asset(let clip) = item.content, clip.sourceIn != .zero { message = cutPieceTrimStatus }
      else { message = "This graphic trims like a clip. Ask Claude to make it longer." }
      host.s3Status(message)
      let rate = project.settings.frameRate
      guard seconds.isFinite, seconds > 0, seconds <= item.duration.cmTime.seconds else { throw EditError.invalid(message) }
      let duration = try rate.floor(Time(Int64((seconds * 1_000_000).rounded()), 1_000_000))
      let delta = try duration - item.duration
      if delta != .zero { try host.s3Apply(.trimEnd(id, by: delta), source: source); host.s3Status(message) }
      else { host.s3Status("Length unchanged.") }
      return nil
    }
    // A clip floored to project frames can sit just below the template's minimum render length.
    // Asking for its current length is still an exact identity, even at the minimum knob.
    if abs(seconds - item.duration.cmTime.seconds) < 1e-9 { host.s3Status("Length unchanged."); return nil }
    if let message = length.refusal { host.s3Status(message); throw EditError.invalid(message) }
    let layout = try TimelineLayout.make(project, zoom: 1, size: .zero)
    guard let rect = layout.clips.first(where: { $0.id == id }) else { throw EditError.invalid("Trim item missing") }
    if startEdge, rect.lane != 0, seconds > (try rect.start + item.duration).cmTime.seconds {
      throw EditError.invalid("This graphic can't start before the timeline")
    }
    var plan = try self.plan(source: length.source, project: project, purpose: asset.generated!.purpose, keepValues: length.values)
    let name = URL(fileURLWithPath: asset.path).deletingPathExtension().lastPathComponent
    plan.sourceDigest = sha256(Data((plan.sourceDigest + "\u{0}" + name).utf8))
    let binding = JobBinding(documentGeneration: commitHost.jobDocumentGeneration,
      source: source.panelSession.map { .panel($0) } ?? .hand, assetID: asset.id, identity: asset.identity, expected: .generated(asset.generated!))
    let job = try MotionGraphicActions.startRender(plan, name: name, host: host, binding: binding)
    lengthJobs.insert(job)
    MotionGraphicActions.latestJob[asset.id] = job
    host.s3Status("Rendering new length…")
    let jobs = host.s3Jobs
    Task { @MainActor [weak host] in
      defer { if jobs.status(job)?.state != .waiting { lengthJobs.remove(job) } }
      while let s = jobs.status(job), [.queued, .running].contains(s.state) { _ = try? await jobs.wait(job, seconds: 600) }
      guard let host, let status = jobs.status(job), status.state == .completed, let render = status.result?.asset else {
        if let host, let s = jobs.status(job), s.state == .failed { host.s3Status("The graphic didn't render: " + s.message) }
        return
      }
      do {
        // Compute against the still-current clip (a hand trim may have happened while rendering).
        let (currentItem, currentAsset) = try MotionGraphicActions.generatedClip(id, project: host.s3Project)
        let now = try TimelineLayout.make(host.s3Project, zoom: 1, size: .zero)
        guard let currentRect = now.clips.first(where: { $0.id == id }) else { jobs.cancel(job); return }
        let duration = try host.s3Project.settings.frameRate.floor(render.duration)
        let replace: EditOperation
        if generatedReferenceCount(currentAsset.id, in: host.s3Project) > 1 {
          var replacement = render
          replacement.id = retargetAssetID(item: id, currentAsset: currentAsset.id, outputPath: render.path)
          replace = .retargetGeneratedMedia(item: id, asset: replacement)
        } else {
          replace = .replaceGeneratedMedia(assetID: asset.id, path: render.path, identity: render.identity,
            duration: render.duration, generated: render.generated!, expected: currentAsset.generated!)
        }
        let operation = try changeLengthOperation(item: id, oldDuration: currentItem.duration, duration: duration,
          start: currentRect.start, lane: currentRect.lane, startEdge: startEdge, replacement: replace)
        let state = try jobs.commit(job, operation)
        if state == .committed { host.s3Status("Changed length.") }
      } catch { host.s3Status("The new graphic couldn't be swapped in: \(error)") }
    }
    return job
  }

  // MARK: folders and digests

  /// What a composition copy never takes along (eb-inject.py's ignore list + Edit Better's own job files).
  static func skipped(_ name: String) -> Bool {
    name == ".DS_Store" || name == "_home" || name == "_tmp" || name == "node_modules" || name == "renders" || name.hasPrefix("_backup")
      || name.hasSuffix(".mov") || name.hasSuffix(".log") || name == seedMarker || name == ".hyperframes" || name == ".cache"
  }
  /// Copies a composition folder (never following or copying symlinks: P7, HyperFrames would serve one).
  /// `skipping`: names left out at the top level only (fix 3: a save copies without the clip's poster/values instead of
  /// deleting them from the copy afterwards).
  public static func copyComposition(_ from: URL, to: URL, skipping: Set<String> = []) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: to, withIntermediateDirectories: true)
    for name in try fm.contentsOfDirectory(atPath: from.path).sorted() where !skipped(name) && !skipping.contains(name) {
      let src = from.appendingPathComponent(name), dst = to.appendingPathComponent(name)
      let values = try src.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
      if values.isSymbolicLink == true { throw EditError.invalid("external_reference: \(name) is a link") }
      if values.isDirectory == true { try copyComposition(src, to: dst) } else { try fm.copyItem(at: src, to: dst) }
    }
  }
  /// SHA-256 over every file's relative path and bytes, sorted (skipped names excluded).
  public static func folderDigest(_ folder: URL, excluding: Set<String> = []) throws -> String {
    let fm = FileManager.default
    var hasher = SHA256()
    func walk(_ dir: URL, _ rel: String) throws {
      for name in try fm.contentsOfDirectory(atPath: dir.path).sorted() where !skipped(name) && !excluding.contains(rel + name) {
        let url = dir.appendingPathComponent(name)
        let isDir = (try url.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true
        if isDir { try walk(url, rel + name + "/") }
        else {
          hasher.update(data: Data((rel + name + "\u{0}").utf8))
          let bytes = try Data(contentsOf: url)
          hasher.update(data: Data(String(bytes.count).utf8)); hasher.update(data: Data([0])); hasher.update(data: bytes)
        }
      }
    }
    try walk(folder, "")
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }
  /// Fix 1 (seeding): SHA-256 over EVERYTHING in a folder (every file incl. .mov, .log, `_backup*` folders, node_modules,
  /// any name), only the seeding marker and Finder's .DS_Store left out. A link is hashed by where it points, never
  /// followed. For a folder holding only composition files it equals `folderDigest` (the bundle's digest), so an
  /// untouched seeded title reads as unchanged. "Did Chris put anything in this title folder?" is answered with this, never with `folderDigest`, whose
  /// skip list is right for copying a composition but would call a folder with Chris's .mov in it "untouched".
  public static func contentDigest(_ folder: URL) throws -> String {
    let fm = FileManager.default
    var hasher = SHA256()
    func walk(_ dir: URL, _ rel: String) throws {
      for name in try fm.contentsOfDirectory(atPath: dir.path).sorted() where name != seedMarker && name != ".DS_Store" {
        let url = dir.appendingPathComponent(name)
        let v = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        if v.isSymbolicLink == true {
          hasher.update(data: Data((rel + name + "\u{0}link\u{0}" + ((try? fm.destinationOfSymbolicLink(atPath: url.path)) ?? "?")).utf8))
        } else if v.isDirectory == true {
          try walk(url, rel + name + "/")   // (an empty folder carries nothing to lose; same file list as folderDigest)
        } else {
          hasher.update(data: Data((rel + name + "\u{0}").utf8))
          let bytes = try Data(contentsOf: url)
          hasher.update(data: Data(String(bytes.count).utf8)); hasher.update(data: Data([0])); hasher.update(data: bytes)
        }
      }
    }
    try walk(folder, "")
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }
  public static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

  // MARK: one render's inputs

  /// Everything a render depends on. `key` names the job folder (content-addressed: identical inputs → same folder).
  public struct RenderPlan: Codable, Equatable, Sendable {
    public var source: URL, sourceDigest: String, values: [String: VariableValue], width: Int, height: Int, fps: Int
    public var purpose: GeneratedPurpose, seconds: Double?, toolVersion: String, variables: [MotionVariable]
    /// SHA-256 of the exact index.html HyperFrames will render (stage injection + page policy), so a change in how
    /// Edit Better prepares a composition can never reuse a render made the old way.
    public var stageDigest: String = ""
    public var key: String {
      var h = SHA256()
      let values = (try? MotionGraphics.valuesJSON(self.values)) ?? Data()
      for part in ["eb-motion-v1", sourceDigest, stageDigest, String(decoding: values, as: UTF8.self), "\(width)x\(height)@\(fps)", toolVersion, "workers=1",
                   seconds.map { MotionGraphics.stageNumber($0) } ?? "-"] {
        h.update(data: Data(part.utf8)); h.update(data: Data([0]))
      }
      return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
    public func jobFolder(library: URL) -> URL { library.appendingPathComponent(MotionGraphics.generatedFolder).appendingPathComponent(String(key.prefix(32))) }
    public func relativeFolder() -> String { MotionGraphics.generatedFolder + "/" + String(key.prefix(32)) }
  }
  /// Builds a plan from a composition folder (a My Title, a kit template, or a clip's `src/`).
  public static func plan(source: URL, project: Project, explicit: [String: Any] = [:], seconds: Double? = nil, purpose: GeneratedPurpose? = nil,
    keepValues: [String: VariableValue]? = nil) throws -> RenderPlan {
    let html = try String(contentsOf: source.appendingPathComponent("index.html"), encoding: .utf8)
    try safeHTMLScan(html)
    let variables = try declaredVariables(html: html)
    let side = sidecar(folder: source)
    let saved = (try? Data(contentsOf: source.appendingPathComponent(savedValuesFile))).flatMap { try? JSONDecoder().decode([String: VariableValue].self, from: $0) } ?? [:]
    let typed = try typedValues(explicit, variables: variables)
    let values: [String: VariableValue]
    if var keep = keepValues { for (k, v) in typed { keep[k] = v }; values = keep.filter { k, _ in variables.contains { $0.id == k } } }
    else { values = defaultValues(for: variables, sidecar: side, saved: saved, project: project, explicit: typed) }
    let s = project.settings
    var plan = RenderPlan(source: source, sourceDigest: try folderDigest(source, excluding: [posterFile, savedValuesFile]), values: values,
      width: s.width, height: s.height, fps: renderRate(for: s.frameRate), purpose: purpose ?? side?.purpose ?? .title, seconds: seconds,
      toolVersion: HyperFramesRunner.pinnedVersion, variables: variables)
    plan.stageDigest = sha256(Data(try renderedHTML(html, plan).utf8))
    return plan
  }
  /// The index.html HyperFrames renders for a plan: stage injection (or the root size for Claude's own HTML), then the
  /// page policy. `prepareFolder` writes exactly this.
  public static func renderedHTML(_ pristine: String, _ plan: RenderPlan) throws -> String {
    try safeHTMLScan(pristine)
    var html = pristine.contains("window.__eb") ? try stageInject(pristine, canvasW: plan.width, canvasH: plan.height)
      : try sizeRoot(pristine, width: plan.width, height: plan.height, seconds: plan.seconds)
    // MG-01: the asked length also applies to stage-ready HTML (the kit's titles never pass `seconds`: their knobs decide)
    if let seconds = plan.seconds, pristine.contains("window.__eb") { html = try setRootDuration(html, seconds) }
    return try insertCSP(html)
  }
  /// Writes `src/`, `stage/` (stage injection when the template reads `window.__eb`, else the root size and duration
  /// for Claude's own HTML; then the page policy) and `values.json` into the plan's job folder. Idempotent.
  @discardableResult public static func prepareFolder(_ plan: RenderPlan, library: URL) throws -> URL {
    let job = try prepareSource(plan, library: library)
    try prepareStage(plan, src: job.appendingPathComponent("src"), into: job)
    return job
  }
  /// The job folder with its pristine `src/` (copied once, never changed or removed afterwards, so it is safe to do
  /// while another render of the same folder runs). Returns the job folder.
  @discardableResult public static func prepareSource(_ plan: RenderPlan, library: URL) throws -> URL {
    let fm = FileManager.default
    let job = plan.jobFolder(library: library)
    try fm.createDirectory(at: job, withIntermediateDirectories: true)
    let src = job.appendingPathComponent("src")
    if !fm.fileExists(atPath: src.path) {
      let tmp = job.appendingPathComponent("src.partial-" + UUID().uuidString)
      defer { try? fm.removeItem(at: tmp) }
      try copyComposition(plan.source, to: tmp)
      do { try fm.moveItem(at: tmp, to: src) } catch { if !fm.fileExists(atPath: src.path) { throw error } }
    }
    return job
  }
  /// Fixes 2 + 8: ONE render attempt's own working folder `<job>/work-<uuid>/` (stage/, check/, values.json, tmp/ and
  /// the partial render all live in it). The app prepares it inside the render queue, renders in it, and removes it on
  /// every exit, so an identical request can never disrupt a render in progress and no working data is left behind.
  public static func prepareAttempt(_ plan: RenderPlan, library: URL) throws -> URL {
    let job = try prepareSource(plan, library: library)
    let work = job.appendingPathComponent("work-" + UUID().uuidString)
    // fix-2 item 3: the clean-up is in place before preparation can fail (a failed preparation leaves src/ only)
    var prepared = false
    defer { if !prepared { try? FileManager.default.removeItem(at: work) } }
    try prepareStage(plan, src: job.appendingPathComponent("src"), into: work)
    prepared = true
    return work
  }
  /// Writes `stage/`, `check/` (when needed) and `values.json` for `plan` into `work`, from the pristine `src`.
  static func prepareStage(_ plan: RenderPlan, src: URL, into work: URL) throws {
    try preparePreview(plan, src:src, into:work)
    let fm = FileManager.default
    let pristine = try String(contentsOf:src.appendingPathComponent("index.html"),encoding:.utf8)
    // `check` runs at the standard size of the canvas's orientation (1920 x 1080 / 1080 x 1920 / 1080 x 1080) when the
    // canvas isn't already one: HyperFrames clamps inspection to 4096 px, and its layout sweep misreads canvas-drawn
    // compositions at other aspects ("Timeline did not advance under seek": arrows fails at 1488 x 784, 2976 x 1568 and
    // 5952 x 3136, passes at 1920 x 1080; measured 10/7). Lint and runtime errors don't depend on the size; the render
    // itself is always at the full canvas (HyperFrames' own advice: verify the full size from the render).
    let checkDir = work.appendingPathComponent("check")
    if fm.fileExists(atPath: checkDir.path) { try fm.removeItem(at: checkDir) }
    if let (w, h) = inspectionSize(plan.width, plan.height) {
      try copyComposition(src, to: checkDir)
      var small = plan; small.width = w; small.height = h
      try Data(try renderedHTML(pristine, small).utf8).write(to: checkDir.appendingPathComponent("index.html"))
    }
  }
  /// Identical validated full-size input for the movie and app preview. Caller owns this attempt's lifetime.
  public static func preparePreview(_ plan: RenderPlan, src: URL, into work: URL) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    let stage = work.appendingPathComponent("stage")
    if fm.fileExists(atPath: stage.path) { try fm.removeItem(at: stage) }
    try copyComposition(src, to: stage)
    let index = stage.appendingPathComponent("index.html")
    let pristine = try String(contentsOf: index, encoding: .utf8)
    let html = try renderedHTML(pristine, plan)
    guard sha256(Data(html.utf8)) == plan.stageDigest else { throw EditError.invalid("the composition changed while it was being prepared") }
    try Data(html.utf8).write(to: index)
    try valuesJSON(plan.values).write(to: work.appendingPathComponent("values.json"))
  }
  /// nil when the canvas is already a standard inspection size; else the standard size of its orientation.
  public static func inspectionSize(_ w: Int, _ h: Int) -> (Int, Int)? {
    let standard = w > h ? (1920, 1080) : w < h ? (1080, 1920) : (1080, 1080)
    return (w, h) == standard ? nil : standard
  }
  static func setRootDuration(_ html: String, _ seconds: Double) throws -> String {
    guard let tag = matches(#"<[a-z]+[^>]*\bdata-composition-id="[^"]*"[^>]*>"#, html).first else { throw EditError.invalid("bad_html: no element with data-composition-id") }
    let value = "data-duration=\"\(stageNumber(seconds))\""
    let t = tag.range(of: #"data-duration="[^"]*""#, options: .regularExpression) != nil ? replacing(#"data-duration="[^"]*""#, in: tag, with: value) : String(tag.dropLast()) + " " + value + ">"
    return replacingFirst(tag, in: html, with: t)
  }
  /// Claude's own HTML (MG-01): the root's `data-width`/`data-height` = the canvas, `data-duration` = the seconds asked.
  static func sizeRoot(_ html: String, width: Int, height: Int, seconds: Double?) throws -> String {
    let roots = matches(#"<[a-z]+[^>]*\bdata-composition-id="[^"]*"[^>]*>"#, html)
    guard let tag = roots.first else { throw EditError.invalid("bad_html: no element with data-composition-id (see motion_guide composition-contract)") }
    var t = tag
    for (attr, value) in [("data-width", String(width)), ("data-height", String(height))] + (seconds.map { [("data-duration", stageNumber($0))] } ?? []) {
      if t.range(of: #"\#(attr)="[^"]*""#, options: .regularExpression) != nil { t = replacing(#"\#(attr)="[^"]*""#, in: t, with: "\(attr)=\"\(value)\"") }
      else { t = String(t.dropLast()) + " \(attr)=\"\(value)\">" }
    }
    return replacingFirst(tag, in: html, with: t)
  }

  /// MG-01: Claude's HTML becomes a composition folder: the bundled template's vendor + fonts + its index.html replaced.
  public static func compositionFromHTML(_ html: String, template: URL, fonts: URL?, into folder: URL) throws {
    guard html.utf8.count <= 512 * 1024 else { throw EditError.invalid("html_too_large: at most 512 KB") }
    try safeHTMLScan(html)
    _ = try insertCSP(html) // refuses a composition carrying its own page policy
    let fm = FileManager.default
    if fm.fileExists(atPath: folder.path) { try fm.removeItem(at: folder) }
    try copyComposition(template, to: folder)
    for extra in ["README.md", "package.json", "eb-hf-preload.mjs"] { try? fm.removeItem(at: folder.appendingPathComponent(extra)) }
    if let fonts {
      let dst = folder.appendingPathComponent("assets/fonts")
      try fm.createDirectory(at: dst, withIntermediateDirectories: true)
      for name in (try? fm.contentsOfDirectory(atPath: fonts.path)) ?? [] where name.hasSuffix(".ttf") || name.hasSuffix(".otf") {
        if !fm.fileExists(atPath: dst.appendingPathComponent(name).path) { try fm.copyItem(at: fonts.appendingPathComponent(name), to: dst.appendingPathComponent(name)) }
      }
    }
    try Data(html.utf8).write(to: folder.appendingPathComponent("index.html"))
  }

  // MARK: My Titles

  public struct MyTitle: Sendable, Equatable {
    public var name: String, folder: URL, purpose: GeneratedPurpose, variables: [MotionVariable], sidecar: Sidecar?, kit: String?
  }
  public static func myTitlesFolder(library: URL) -> URL { library.appendingPathComponent(libraryFolder) }
  /// Every folder in `<Library>/Motion Library/` with an index.html, sorted: the kit first in its order, then the rest by name.
  public static func myTitles(library: URL) -> [MyTitle] {
    let root = myTitlesFolder(library: library), fm = FileManager.default
    let names = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter { !$0.hasPrefix(".") && fm.fileExists(atPath: root.appendingPathComponent($0).appendingPathComponent("index.html").path) }
    let kitOrder = kitFolders.compactMap { displayNames[$0] }
    let sorted = names.sorted { a, b in
      let ia = kitOrder.firstIndex(of: a) ?? Int.max, ib = kitOrder.firstIndex(of: b) ?? Int.max
      return ia != ib ? ia < ib : a.localizedStandardCompare(b) == .orderedAscending
    }
    return sorted.compactMap { name in
      let folder = root.appendingPathComponent(name)
      guard let html = try? String(contentsOf: folder.appendingPathComponent("index.html"), encoding: .utf8) else { return nil }
      let side = sidecar(folder: folder)
      return MyTitle(name: name, folder: folder, purpose: side?.purpose ?? .title, variables: (try? declaredVariables(html: html)) ?? [], sidecar: side,
        kit: displayNames.first { $0.value == name }?.key)
    }
  }
  public static func myTitle(named name: String, library: URL) -> MyTitle? { myTitles(library: library).first { $0.name == name } }

  public struct SeedReport: Equatable, Sendable {
    public var seeded: [String] = [], updated: [String] = [], unchanged: [String] = [], keptEdited: [String] = []
    /// Kit titles this library was offered before and Chris deleted: left deleted (foreman 11/4).
    public var leftDeleted: [String] = []
  }
  /// Hidden record beside Motion Library (library root, so Motion Library holds only titles): the display names of every kit
  /// title this library has been offered. A kit title on it that is missing from My Titles was deleted by Chris, and seeding
  /// never brings it back (Chris deletes titles, 10/29).
  public static func offeredRecord(library: URL) -> URL { library.appendingPathComponent(".eb-offered-kit.json") }
  /// Kit titles this library has been offered. Libraries seeded before 11/4 have no record: every kit title in My Titles or in
  /// Retired Titles counts as offered, so only titles added by a newer build (Day Label, Confetti…) arrive, once.
  public static func offeredKitTitles(library: URL) -> Set<String> {
    if ProcessInfo.processInfo.environment["EB_TITLES_OFFERED_FAULT"] != nil { return [] }  // GFX2A-SEED fail-first only
    let root = myTitlesFolder(library: library), fm = FileManager.default
    if let data = try? Data(contentsOf: offeredRecord(library: library)), let names = try? JSONDecoder().decode([String].self, from: data) {
      return Set(names)
    }
    let present = Set((try? fm.contentsOfDirectory(atPath: root.path)) ?? [])
    let retired = (try? fm.contentsOfDirectory(atPath: retiredTitlesFolder(library: library).path)) ?? []
    return Set(bundledTitles.map(\.name).filter { name in present.contains(name) || retired.contains { $0.hasPrefix(name + " (") } })
  }
  /// Kit titles seeding would add now: missing from My Titles and never offered to this library.
  public static func unofferedKitTitles(library: URL) -> [String] {
    let root = myTitlesFolder(library: library), offered = offeredKitTitles(library: library)
    return bundledTitles.map(\.name).filter { !offered.contains($0) && !FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
  }
  struct SeedMarker: Codable { var kit: String, digest: String }
  /// Checks only (KT-C7 / KT-C8 / KT-C9): called at three moments of a refresh so a check can play Chris editing the
  /// title right then: `.copying` (the staging folder exists, the copy into it is about to start), `.staged` (the new
  /// copy is complete, nothing swapped yet) and `.swapped` (the folders were just swapped; the URL passed is where
  /// Chris's previous folder now sits). Never set by the app.
  public enum SeedStep: Sendable { case copying, staged, swapped }
  nonisolated(unsafe) public static var seedStepForChecks: ((SeedStep, String, URL) -> Void)?
  /// Delta §3.1 + fix 1 + fix 2 + fix 3: copies each of the TEN kit templates (by name, never the four excluded ones)
  /// from `bundle` (the app's Resources/PanelKit) into `<Library>/Motion Library/<Display Name>/` with its poster. The
  /// test "did Chris change it?" is `contentDigest` (EVERY file he could add: .mov, .log, backup folders, anything)
  /// against the digest of what Edit Better put there (the marker). Changed → left alone and logged. Unchanged and the
  /// bundle is newer → refreshed by `TitleRefresh` (stage beside it under a unique name, re-check, atomic swap, verify,
  /// swap back if he touched it). Missing → seeded.
  /// Fix 3 (foreman, 10/7): Edit Better NEVER deletes anything under Motion Library. Every folder it would once have
  /// removed (the previous version, a staged copy it no longer needs, a failed staging, a leftover from a crash) is
  /// MOVED to `<Library>/Retired Titles/` (`retire`), where Chris can see it and nothing empties it.
  public static func seedMyTitles(library: URL, bundle: URL) throws -> SeedReport {
    let fm = FileManager.default
    let root = myTitlesFolder(library: library)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    try recoverLeftovers(root: root)
    var report = SeedReport()
    let offered = offeredKitTitles(library: library)
    for kit in kitFolders {
      guard let display = displayNames[kit] else { continue }
      let src = bundle.appendingPathComponent(kit)
      guard fm.fileExists(atPath: src.appendingPathComponent("index.html").path) else { throw EditError.invalid("kit template \(kit) missing from the app") }
      let bundled = try folderDigest(src)   // = contentDigest of a fresh copy (the copy takes exactly the non-skipped files)
      let dst = root.appendingPathComponent(display)
      let refresh = TitleRefresh(kit: kit, display: display, src: src, root: root)
      func kept(_ why: String) {
        NSLog("Edit Better: My Titles \"%@\" was changed by hand (%@); the bundled %@ was not copied over it", display, why, kit)
        report.keptEdited.append(display)
      }
      guard fm.fileExists(atPath: dst.path) else {
        if offered.contains(display) { report.leftDeleted.append(display); continue }
        try refresh.stage()
        if renamex_np(refresh.staging.path, dst.path, UInt32(RENAME_EXCL)) == 0 { report.seeded.append(display) }
        else { let e = errno; try refresh.retireStaged("not needed"); if !fm.fileExists(atPath: dst.path) { throw EditError.invalid("My Titles \(display): could not be seeded (errno \(e))") } }
        continue
      }
      let current = try contentDigest(dst)
      if current == bundled { report.unchanged.append(display); continue }
      let marker = (try? Data(contentsOf: dst.appendingPathComponent(seedMarker))).flatMap { try? JSONDecoder().decode(SeedMarker.self, from: $0) }
      guard let marker, marker.digest == current else { kept("its files differ from what Edit Better put there"); continue }
      refresh.current = current
      try refresh.stage()
      seedStepForChecks?(.staged, display, dst)
      guard try refresh.recheck() else { try refresh.retireStaged("update not used"); kept("it changed while the update was prepared"); continue }
      try refresh.swap()
      seedStepForChecks?(.swapped, display, refresh.staging)
      guard try refresh.verify() else { kept(try refresh.rollback()); continue }
      try refresh.finish()
      report.updated.append(display)
    }
    // Every kit title has now been offered (seeded, present, or deleted by Chris): record it once.
    let all = bundledTitles.map(\.name).sorted()
    let record = offeredRecord(library: library)
    if (try? JSONDecoder().decode([String].self, from: Data(contentsOf: record)))?.sorted() != all {
      try JSONEncoder().encode(all).write(to: record, options: .atomic)
    }
    return report
  }

  /// Fix 2 + fix 3: ONE title's refresh as real, separate steps (the app runs them in order in `seedMyTitles`; KT-C8
  /// stops after each one to play a crash, then seeds again). `staging` = `.<Display>.staging-<uuid>` beside the title,
  /// unique to this attempt (never a fixed name that could already hold something). Nothing is ever deleted: a folder
  /// that is no longer needed is moved to Retired Titles (`retire`). The digests only decide whether the refresh goes
  /// ahead (recheck) and whether it stands (verify).
  public final class TitleRefresh {
    public let kit: String, display: String, src: URL, root: URL, dst: URL, staging: URL
    /// Digest of the title before the update (what Edit Better put there).
    public var current = ""
    public init(kit: String, display: String, src: URL, root: URL) {
      self.kit = kit; self.display = display; self.src = src; self.root = root
      dst = root.appendingPathComponent(display)
      staging = root.appendingPathComponent("." + display + ".staging-" + UUID().uuidString)
    }
    /// Step 1: the complete new copy beside the title (its marker records its own digest). A failed copy moves the
    /// staging folder to Retired Titles as it stands (anything written into it meanwhile is kept there).
    public func stage() throws {
      let fm = FileManager.default
      do {
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        seedStepForChecks?(.copying, display, staging)
        try copyComposition(src, to: staging)
        let staged = try contentDigest(staging)
        try JSONEncoder().encode(SeedMarker(kit: kit, digest: staged)).write(to: staging.appendingPathComponent(seedMarker))
      } catch { _ = try? retire(staging, display: display, reason: "failed staging", root: root); throw error }
    }
    /// Step 2: the title is still exactly what it was when the update was decided.
    public func recheck() throws -> Bool { try contentDigest(dst) == current }
    /// Step 3: one atomic rename: the new copy takes the name, `staging` now holds the previous folder.
    public func swap() throws {
      guard renamex_np(staging.path, dst.path, UInt32(RENAME_SWAP)) == 0 else {
        let e = errno; try retireStaged("update not used"); throw EditError.invalid("My Titles \(display): swap failed (errno \(e)); nothing changed")
      }
    }
    /// Step 4: the previous folder (now at `staging`) is still exactly what it was.
    public func verify() throws -> Bool { try contentDigest(staging) == current }
    /// Step 4b (the previous folder changed during the swap): swap back, so his previous folder with what he did is
    /// at its name again, and move the new copy (with anything he did in it) to Retired Titles. Returns the reason logged.
    public func rollback() throws -> String {
      try swapBack(); try retireStaged("update reversed")
      return "it changed during the swap; the swap was reversed and the new copy moved to Retired Titles"
    }
    /// Rollback, step a: swap back (his previous folder at its name again; the new copy at `staging`).
    public func swapBack() throws {
      guard renamex_np(staging.path, dst.path, UInt32(RENAME_SWAP)) == 0 else {
        throw EditError.invalid("My Titles \(display): changed during the swap and the swap back failed (errno \(errno)); your previous folder is kept at \(staging.path) and moves to Retired Titles the next time Edit Better starts")
      }
    }
    /// The folder at `staging` is no longer needed here: moved to Retired Titles.
    public func retireStaged(_ reason: String) throws { try retire(staging, display: display, reason: reason, root: root) }
    /// Step 5: the update landed; the previous folder (at `staging`) moves to Retired Titles.
    public func finish() throws { try retireStaged("replaced") }
  }
  public static let retiredFolder = "Retired Titles"
  /// `<Library>/Retired Titles/`: a sibling of Motion Library, never read by My Titles, never emptied by Edit Better.
  public static func retiredTitlesFolder(library: URL) -> URL { library.appendingPathComponent(retiredFolder) }
  /// Fix 3: the ONLY way a folder leaves Motion Library. One rename (same volume: the inode, its files and any open
  /// handle move with it) to `Retired Titles/<Display> (<reason> <yyyy-MM-dd HH.mm.ss>)`; a name already taken gets
  /// " 2", " 3"… (RENAME_EXCL: never an overwrite). A missing folder is fine. Returns where it went.
  @discardableResult static func retire(_ folder: URL, display: String, reason: String, root: URL) throws -> URL? {
    let fm = FileManager.default
    var st = stat()
    guard lstat(folder.path, &st) == 0 else { return nil }
    let retired = root.deletingLastPathComponent().appendingPathComponent(retiredFolder)
    try fm.createDirectory(at: retired, withIntermediateDirectories: true)
    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH.mm.ss"
    let base = "\(display) (\(reason) \(f.string(from: Date())))"
    var name = base, n = 2
    while true {
      let to = retired.appendingPathComponent(name)
      if renamex_np(folder.path, to.path, UInt32(RENAME_EXCL)) == 0 {
        NSLog("Edit Better: My Titles \"%@\": %@ moved to Retired Titles as \"%@\"", display, folder.lastPathComponent, name)
        return to
      }
      let e = errno
      guard e == EEXIST || e == ENOTEMPTY, n < 10_000 else { throw EditError.invalid("My Titles \(display): could not move \(folder.lastPathComponent) to Retired Titles (errno \(e)); nothing was deleted") }
      name = "\(base) \(n)"; n += 1
    }
  }
  /// The display name a leftover staging folder belongs to (`.<name>.partial`, `.<name>.staging-<id>`,
  /// `.<name>.discard-<id>`: today's and earlier rounds' names), or nil for anything else.
  static func leftoverOwner(_ entry: String) -> String? {
    guard entry.hasPrefix(".") else { return nil }
    let body = String(entry.dropFirst())
    if body.hasSuffix(".partial"), body.count > 8 { return String(body.dropLast(8)) }
    for tag in [".staging-", ".discard-"] { if let r = body.range(of: tag, options: .backwards), r.lowerBound > body.startIndex { return String(body[..<r.lowerBound]) } }
    return nil
  }
  /// Fix 3: every staging / partial / discard folder left in Motion Library by an earlier run (a crash, a failed swap
  /// back, an interrupted save) moves to Retired Titles as "recovered": never deleted, never merged into a title.
  static func recoverLeftovers(root: URL) throws {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    for name in names.sorted() { if let owner = leftoverOwner(name) { try retire(root.appendingPathComponent(name), display: owner, reason: "recovered", root: root) } }
  }
  /// MG-11: copies a clip's composition (its `src/`), its current values (as the saved starting values) and a poster
  /// into `<Library>/Motion Library/<name>/`. Never overwrites an existing title (`name_taken`). Fix 3: staged under a
  /// name unique to this save; a failed save moves its staging folder to Retired Titles (nothing is deleted).
  public static func saveToMyTitles(generated: GeneratedSource, library: URL, name rawName: String, poster: Data?) throws -> URL {
    let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name.count <= 80, !name.hasPrefix("."), !name.contains("/"), !name.contains(":"), !name.contains("\\") else { throw EditError.invalid("bad_name") }
    let fm = FileManager.default
    let root = myTitlesFolder(library: library)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let dst = root.appendingPathComponent(name)
    guard !fm.fileExists(atPath: dst.path) else { throw EditError.invalid("name_taken") }
    let src = library.appendingPathComponent(generated.folder).appendingPathComponent("src")
    guard fm.fileExists(atPath: src.appendingPathComponent("index.html").path) else { throw EditError.invalid("not_generated") }
    let staging = root.appendingPathComponent("." + name + ".staging-" + UUID().uuidString)
    do {
      try fm.createDirectory(at: staging, withIntermediateDirectories: false)
      try copyComposition(src, to: staging, skipping: [posterFile, savedValuesFile])
      try valuesJSON(generated.values).write(to: staging.appendingPathComponent(savedValuesFile))
      if let poster { try poster.write(to: staging.appendingPathComponent(posterFile)) }
      guard renamex_np(staging.path, dst.path, UInt32(RENAME_EXCL)) == 0 else {
        let e = errno; throw e == EEXIST || e == ENOTEMPTY ? EditError.invalid("name_taken") : EditError.invalid("save failed (errno \(e))")
      }
    } catch { _ = try? retire(staging, display: name, reason: "save failed", root: root); throw error }
    return dst
  }

  // MARK: placing (MG-05)

  /// The first free lane ABOVE the storyline (lane ≥ 1) where nothing connected overlaps [at, at + duration).
  public static func freeLane(in sequence: Sequence, at: Time, duration: Time) throws -> Int {
    var busy: [Int: [(Time, Time)]] = [:]
    var start = Time.zero
    for item in sequence.items {
      for c in item.connected where c.lane > 0 {
        let s = try start + c.anchor
        busy[c.lane, default: []].append((s, try s + c.item.duration))
      }
      start = try start + item.duration
    }
    let end = try at + duration
    var lane = 1
    while busy[lane]?.contains(where: { $0.0 < end && at < $0.1 }) == true { lane += 1 }
    return lane
  }
  /// MG-05: a transition graphic is centred on the cut (start = cut − seconds/2, frame-floored); a title starts at `at`.
  public static func placementStart(_ at: Time, duration: Time, purpose: GeneratedPurpose, rate: FrameRate) throws -> Time {
    guard purpose == .transition else { return try rate.floor(at) }
    let half = try duration.scaled(by: 1, over: 2)
    return try rate.floor(max(.zero, try at - half))
  }

  // MARK: text helpers

  static func matches(_ pattern: String, _ text: String) -> [String] {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
    return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
  }
  static func firstMatch(_ pattern: String, _ text: String) -> String? { matches(pattern, text).first }
  /// Python `re.sub` (all occurrences), literal replacement.
  static func replacing(_ pattern: String, in text: String, with replacement: String) -> String {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return text }
    return re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: NSRegularExpression.escapedTemplate(for: replacement))
  }
  /// Python `str.replace(old, new, 1)`.
  static func replacingFirst(_ old: String, in text: String, with new: String) -> String {
    guard let r = text.range(of: old) else { return text }
    var out = text; out.replaceSubrange(r, with: new); return out
  }
}
