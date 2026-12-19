import CoreMedia
import Foundation
import JavaScriptCore

/// WO-08 LI: "Add a list" — a listicle as ONE CLIP PER BULLET (Chris, 10/7 ~17:35, yes). Each bullet is its own
/// three-piece title (`Resources/PanelKit/listicle-bullet`: IN = slab slide + spin + word open, a still HOLD, its own
/// OUT), the optional heading another (`listicle-heading`). All clips of a set share the set's layout knobs (`rows`,
/// `hasHeading`, `fitItems`, `side`), so together they draw exactly listicle-a's picture for the same items, and moving
/// a clip in time never moves anything on screen.
///
/// Placement (binding, seed §3; fix round 1: the heading leads like listicle-a's): bullet k lands at
/// `floor(start + lead + k × spacing)` (a project frame; lead = 0.75 s when the list has a heading, else 0), the heading
/// at `start`, each on the first free connected lane above the storyline (never over another clip). Every clip ENDS at
/// the set's end: the last bullet's landing + its measured Build In + `hold` (2 s) + its measured outro, so the whole
/// list leaves together, bottom first, heading last (listicle-a's exit order, carried by each render's own stagger).
/// Clip lengths come from the three-piece marks (TP): the HOLD stretches without a render. ONE undo step for the set.
/// Renders are ordinary background render jobs (`MotionGraphicActions.startRender`, one per clip; identical text and
/// style reuse a render), placed through `GeneratedEdits.place`.
@MainActor public enum ListicleSet {
  public static let bulletTemplate = "listicle-bullet", headingTemplate = "listicle-heading"
  nonisolated public static let maxItems = 7
  nonisolated public static let defaultSpacing = 1.2, minSpacing = 0.3, maxSpacing = 60.0
  /// Seconds the full list stays up after the last bullet has settled (seed: default 2 s).
  public static let defaultHold = 2.0
  /// listicle-a's heading lead: its first item lands 0.75 s after the heading (Chris approved listicle-a's previews).
  nonisolated public static let headingLead = 0.75
  nonisolated public static let styleKeys: Set<String> = ["side", "accent", "captionSafe", "exit"]
  public static let commandName = "motion_graphic_list"
  public static let commandKeys = ["heading", "items", "at", "spacing", "style"]

  /// One "add a list" request: the hand sheet and the command both build exactly this.
  public struct Request: Equatable {
    public var heading: String?
    public var items: [String]
    public var at: Time
    public var spacing: Double
    public var style: [String: VariableValue]
    public init(heading: String?, items: [String], at: Time, spacing: Double = ListicleSet.defaultSpacing, style: [String: VariableValue] = [:]) throws {
      let h = heading.map(ListicleSet.clean) ?? ""
      self.heading = h.isEmpty ? nil : h
      self.items = items.map(ListicleSet.clean).filter { !$0.isEmpty }
      guard !self.items.isEmpty, self.items.count <= ListicleSet.maxItems else {
        throw ColorCommandError("bad_request", "A list takes 1 to \(ListicleSet.maxItems) items (one per line)")
      }
      guard spacing.isFinite, spacing >= ListicleSet.minSpacing, spacing <= ListicleSet.maxSpacing else {
        throw ColorCommandError("out_of_bounds", "Spacing between bullets is 0.3 to 60 seconds")
      }
      guard at >= .zero else { throw ColorCommandError("out_of_bounds", "The list starts at 0 or later") }
      for key in style.keys where !ListicleSet.styleKeys.contains(key) {
        throw ColorCommandError("bad_request", "style takes side, accent, captionSafe and exit (not \(key))")
      }
      self.at = at; self.spacing = spacing; self.style = style
    }
  }

  /// listicle-a's own clean-up of an item (whitespace runs → one space, trimmed).
  nonisolated public static func clean(_ s: String) -> String {
    s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
  }

  // MARK: the knobs each clip renders with

  /// The bullet's knobs: its text and row, plus the SET's layout (rows, heading present, every item for the text size)
  /// and style. `fitItems` is a JSON array, which the template's parser reads as is (an item may contain "|").
  public static func bulletValues(_ r: Request, index k: Int, setID: String) throws -> [String: Any] {
    let fit = String(decoding: try JSONSerialization.data(withJSONObject: r.items), as: UTF8.self)
    var v: [String: Any] = ["setID": setID, "text": r.items[k], "row": k + 1, "rows": r.items.count, "hasHeading": r.heading != nil, "fitItems": fit]
    for (key, value) in r.style { v[key] = MotionGraphicActions.json(value) }
    return v
  }
  public static func headingValues(_ r: Request, setID: String) -> [String: Any] {
    var v: [String: Any] = ["setID": setID, "heading": r.heading ?? "", "rows": r.items.count]
    for (key, value) in r.style where key != "accent" { v[key] = MotionGraphicActions.json(value) }
    return v
  }
  static func template(_ name: String) throws -> URL {
    let folder = MotionGraphicActions.panelKit.appendingPathComponent(name)
    guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("index.html").path) else {
      throw ColorCommandError("no_title", "The list templates aren't in this copy of Edit Better (\(name))")
    }
    return folder
  }
  /// F46: the knobs Add a List writes to hold a set together (its id, each bullet's row, the set's row count, heading
  /// presence and every item for the shared text size). Edited by hand on one clip they unlink it from its list, so
  /// the inspector hides them on a list's clips; they stay in the project and in Claude's commands.
  nonisolated public static let setKnobs: Set<String> = ["setID", "row", "rows", "hasHeading", "fitItems"]
  /// The knobs the inspector shows for a generated clip: all of them, except a list clip's (non-empty `setID`) set knobs.
  /// GLASS: the reserved shape-pass switch (`ebGlassMask`) is Edit Better's own and never shown.
  nonisolated public static func handKnobs(_ g: GeneratedSource) -> [MotionVariable] {
    let shown = g.variables.filter { $0.id != GlassTitles.maskKnob }
    guard case .string(let id)? = g.values["setID"], !id.isEmpty else { return shown }
    return shown.filter { !setKnobs.contains($0.id) }
  }
  public static func bulletName(_ text: String) -> String { "List - " + text }
  public static func headingName(_ text: String) -> String { "List heading - " + text }

  /// The set's id, persisted in every clip of the set (the `setID` knob both templates declare): a short hash of the
  /// list's content (never its timing, so the renders stay timing-free), made unique within the project ("-2", "-3", …
  /// when the same list is already there), so two separate sets never share an id. Deterministic: the sheet and the
  /// command give the same id for the same list on the same project (PARITY).
  public static func setID(_ r: Request, project: Project) throws -> String {
    var content: [String: Any] = ["heading": r.heading ?? "", "items": r.items]
    for (key, value) in r.style { content[key] = MotionGraphicActions.json(value) }
    let digest = MotionGraphics.sha256(try JSONSerialization.data(withJSONObject: content, options: [.sortedKeys]))
    let base = "list-" + String(digest.prefix(8))
    let used = Set(project.assets.compactMap { a -> String? in if case .string(let id)? = a.generated?.values["setID"] { return id }; return nil })
    var id = base, n = 1
    while used.contains(id) { n += 1; id = base + "-\(n)" }
    return id
  }

  /// The bullet template's OWN fit rule for a list at a canvas size: the 0-based items that can't fit in the frame even
  /// on two lines at 16 px. Each bullet is planned exactly as Add a List plans it (same knobs, `captionSafe` as given)
  /// and judged by `fit(_:)`, so this can never disagree with what Add a List refuses or what the render draws.
  public static func tooLong(_ r: Request, captionSafe: Bool, canvasW: Int, canvasH: Int) throws -> [Int] {
    let bullet = try template(bulletTemplate), project = Project(settings: Settings(width: canvasW, height: canvasH))
    return try r.items.indices.filter { k in
      var values = try bulletValues(r, index: k, setID: ""); values["captionSafe"] = captionSafe
      return try fit(try MotionGraphics.plan(source: bullet, project: project, explicit: values))?.fits == false
    }
  }
  /// F53/F54: the fit rule is the template's own JavaScript, never a Swift copy. The `eb-list-fit` block of the clip's
  /// template (its `num`/`bool`/`clean`/`parseItems` helpers, the Sora widths and `listLayout`) runs as is in
  /// JavaScriptCore, and its `bulletFit(FW, V)` is called with V = the exact values the render reads (the plan's
  /// values over the declared defaults, encoded as the render's values.json) and FW = the render's stage width. The
  /// render itself draws from the same `bulletFit`. `row` is 0-based; `texts` = the set's texts the bullet sizes with
  /// (its `fit` list, own text last); `fits` is false when its own text is in `tooLong`. nil: the template has no fit
  /// block (not a list bullet).
  public static func fit(_ plan: MotionGraphics.RenderPlan) throws -> (row: Int, fits: Bool, texts: [String])? {
    let html = try String(contentsOf: plan.source.appendingPathComponent("index.html"), encoding: .utf8)
    guard let a = html.range(of: "/* eb-list-fit:begin") else { return nil }
    guard let b = html.range(of: "/* eb-list-fit:end */", range: a.upperBound..<html.endIndex), let js = JSContext() else {
      throw ColorCommandError("no_title", "The list template's fit rule is incomplete")
    }
    var values: [String: VariableValue] = [:]
    for v in plan.variables { values[v.id] = v.defaultValue }
    for (k, v) in plan.values { values[k] = v }
    let json = String(decoding: try MotionGraphics.valuesJSON(values), as: UTF8.self)
    js.evaluateScript(String(html[a.lowerBound..<b.lowerBound]))
    let knobs = js.objectForKeyedSubscript("JSON")?.invokeMethod("parse", withArguments: [json])
    let out = js.objectForKeyedSubscript("bulletFit")?.call(withArguments: [MotionGraphics.Stage(canvasW: plan.width, canvasH: plan.height).W, knobs as Any])
    guard js.exception == nil, let out, !out.isUndefined, let texts = out.objectForKeyedSubscript("fit")?.toArray() as? [String],
      let bad = out.objectForKeyedSubscript("Y")?.objectForKeyedSubscript("tooLong")?.toArray() as? [NSNumber],
      let row = out.objectForKeyedSubscript("row")?.toNumber()?.intValue else {
      throw ColorCommandError("no_title", "The list template's fit rule failed: \(js.exception?.toString() ?? "no answer")")
    }
    return (row, !bad.map(\.intValue).contains(texts.count - 1), texts)
  }
  /// F47: a bullet's text changed LATER (Claude's motion_graphic_set and the inspector's text box both go through
  /// `MotionGraphicActions.set`) obeys the same fit rule as Add a List (`fit(_:)` on the clip's new plan). Refuses with
  /// Add a List's wording before any render starts. A clip without the fit block is not a list bullet.
  public static func refuseTooLongText(_ plan: MotionGraphics.RenderPlan) throws {
    guard let f = try fit(plan), !f.fits else { return }
    throw ColorCommandError("edit_refused", tooLongMessage([f.row], vertical: plan.height > plan.width))
  }
  /// "Bullet 3 is too long for a vertical video: shorten it." (1-based, every offending bullet named).
  public static func tooLongMessage(_ bad: [Int], vertical: Bool) -> String {
    let names = bad.map { String($0 + 1) }
    let list = names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + " and " + names.last!
    return "Bullet\(names.count == 1 ? "" : "s") \(list) \(names.count == 1 ? "is" : "are") too long for \(vertical ? "a vertical video" : "this frame"): shorten \(names.count == 1 ? "it" : "them")."
  }

  /// The plans of a set, in placement order: heading (if any), then bullets top to bottom. Refuses (nothing rendered,
  /// nothing placed) a list whose bullet can't fit in the frame.
  public static func plans(_ r: Request, project: Project) throws -> [(name: String, plan: MotionGraphics.RenderPlan)] {
    var out: [(String, MotionGraphics.RenderPlan)] = []
    let id = try setID(r, project: project)
    func add(_ template: URL, _ name: String, _ values: [String: Any]) throws {
      var plan = try MotionGraphics.plan(source: template, project: project, explicit: values)
      plan.sourceDigest = MotionGraphics.sha256(Data((plan.sourceDigest + "\u{0}" + name).utf8))   // = fromSaved's naming
      out.append((name, plan))
    }
    if let h = r.heading { try add(try template(headingTemplate), headingName(h), headingValues(r, setID: id)) }
    let bullet = try template(bulletTemplate)
    for k in r.items.indices { try add(bullet, bulletName(r.items[k]), try bulletValues(r, index: k, setID: id)) }
    // each bullet judged by its template's own fit rule on the exact values it renders with (captionSafe may come
    // from the project's captions)
    let bad = try out.compactMap { p in try fit(p.1).flatMap { $0.fits ? nil : $0.row } }
    guard bad.isEmpty else { throw ColorCommandError("too_long", tooLongMessage(bad, vertical: project.settings.height > project.settings.width)) }
    return out
  }

  // MARK: start the renders, then place them as ONE step

  public struct Started {
    public var request: Request
    public var heading: JobID?
    public var bullets: [JobID]
    public var all: [JobID] { (heading.map { [$0] } ?? []) + bullets }
  }
  /// One background render job per clip (JobCenter runs them one at a time; identical inputs reuse the render).
  public static func start(_ r: Request, host: StepThreeHost) throws -> Started {
    let plans = try plans(r, project: host.s3Project)
    var ids: [JobID] = []
    do {
      for p in plans { ids.append(try MotionGraphicActions.startRender(p.plan, name: p.name, host: host)) }
    } catch { for id in ids { host.s3Jobs.cancel(id) }; throw error }
    let heading = r.heading != nil ? ids.first : nil
    return Started(request: r, heading: heading, bullets: Array(ids.dropFirst(heading == nil ? 0 : 1)))
  }
  /// Waits for every render, then builds the set's ONE operation, only if the same document is still open (fix 6's
  /// rule, `MotionGraphicActions.placeWhenRendered`). A failed or cancelled render cancels the rest; nothing is placed.
  public static func placeWhenRendered(_ s: Started, host: StepThreeHost, generation: UInt64?, session: UUID?) async throws -> (EditOperation, [String: Any]) {
    var assets: [JobID: Asset] = [:]
    do {
      for id in s.all {
        let result = try await MotionGraphicActions.finish(id, host: host, session: session)
        guard let asset = result.asset else { throw ColorCommandError("render_failed", "A bullet's render produced no clip") }
        assets[id] = asset
      }
    } catch { for id in s.all { host.s3Jobs.cancel(id) }; throw error }
    guard generation == MotionGraphicActions.documentGeneration(host) else {
      throw ColorCommandError("stale_job", "The project changed while the list rendered, so it wasn't added")
    }
    let placed = try operation(heading: s.heading.flatMap { assets[$0] }, bullets: s.bullets.map { assets[$0]! }, request: s.request, project: host.s3Project)
    return (placed.op, placed.reply)
  }

  // MARK: the placement (pure: assets in, one operation out)

  public struct Placement: Equatable {
    public var start: Time, duration: Time, lane: Int
  }
  /// Bullet k's landing: `floor(at + lead + k × spacing)` to a project frame. Lead and spacing are exact in 1/600000 s.
  public static func landing(_ k: Int, at: Time, spacing: Double, lead: Double = 0, rate: FrameRate) throws -> Time {
    let step = try Time(Int64((spacing * 600_000).rounded()), 600_000)
    let ahead = try Time(Int64((lead * 600_000).rounded()), 600_000)
    return try rate.floor(at + ahead + step * Int64(k))
  }
  /// The set's end: the LAST bullet's landing + its Build In + `hold` + its outro (media − Build Out), floored to a
  /// project frame. A clip without marks (a render with no still middle) keeps its own length.
  public static func end(lastLanding: Time, last: Asset, hold: Double, rate: FrameRate) throws -> Time {
    guard let marks = last.buildMarks else { return try rate.floor(lastLanding + last.duration) }
    let held = try Time(Int64((hold * 600_000).rounded()), 600_000)
    return try rate.floor(lastLanding + marks.buildIn + held + (last.duration - marks.buildOut))
  }
  public static func operation(heading: Asset?, bullets: [Asset], request r: Request, hold: Double = defaultHold, project: Project) throws
    -> (op: EditOperation, placements: [Placement], reply: [String: Any])
  {
    guard bullets.count == r.items.count, !bullets.isEmpty else { throw EditError.invalid("bullet count") }
    let rate = project.settings.frameRate
    let start = try rate.floor(r.at)
    let lead = heading == nil ? 0 : headingLead
    let landings = try bullets.indices.map { try landing($0, at: start, spacing: r.spacing, lead: lead, rate: rate) }
    let setEnd = try end(lastLanding: landings.last!, last: bullets.last!, hold: hold, rate: rate)
    let clips: [(Asset, Time)] = (heading.map { [($0, start)] } ?? []) + zip(bullets, landings).map { ($0, $1) }
    var scratch = try Editor(project)
    var ops: [EditOperation] = [], placements: [Placement] = [], items: [UUID] = []
    for (asset, landed) in clips {
      // three-piece clip: any length (the HOLD stretches); without marks a clip can't outlast its own render
      var length = try setEnd - landed
      if asset.buildMarks == nil { length = min(length, try rate.floor(asset.duration)) }
      guard try length >= rate.frame else { throw ColorCommandError("out_of_bounds", "The list is too short to show every bullet") }
      let lane = try MotionGraphics.freeLane(in: try Editor.current(scratch.project), at: landed, duration: length)
      let placed = try GeneratedEdits.place(asset, at: landed, lane: lane, project: scratch.project)
      guard case .named(_, .batch(let inner)) = placed else { throw EditError.invalid("unexpected placement shape") }
      let sized = try inner.map { op -> EditOperation in
        guard case .connect(var item, let at, let l) = op else { return op }
        item.duration = length
        items.append(item.id)
        return .connect(item, at: at, lane: l)
      }
      try scratch.apply(.named("Place Graphic", .batch(sized)))
      ops += sized
      placements.append(Placement(start: landed, duration: length, lane: lane))
    }
    let op = EditOperation.named("Add List", .batch(ops))
    var check = try Editor(project)
    try check.apply(op)   // the whole set applies as one step, or nothing is offered
    var reply: [String: Any] = ["items": items.map(\.uuidString), "starts": placements.map { $0.start.cmTime.seconds },
      "lanes": placements.map(\.lane), "end": setEnd.cmTime.seconds]
    if case .string(let id)? = bullets[0].generated?.values["setID"] { reply["setID"] = id }
    if heading != nil { reply["heading"] = items.first?.uuidString ?? NSNull(); reply["bullets"] = Array(items.dropFirst()).map(\.uuidString) }
    else { reply["bullets"] = items.map(\.uuidString) }
    return (op, placements, reply)
  }

  // MARK: the command (`motion_graphic_list {heading?, items[], at?, spacing?, style?}`)

  /// The command's request: same fields as the sheet. `at` = seconds, "playhead" (default) or {edit: [a, b]}.
  public static func request(_ q: [String: Any], ctx: StepThreeContext) throws -> Request {
    guard let raw = q["items"] as? [Any], raw.allSatisfy({ $0 is String }) else {
      throw ColorCommandError("bad_request", "items is a list of the bullets' texts")
    }
    let heading: String?
    switch q["heading"] {
    case nil, is NSNull: heading = nil
    case let s as String: heading = s
    default: throw ColorCommandError("bad_request", "heading is text")
    }
    let at = try MotionGraphicActions.atTime(q["at"] ?? "playhead", ctx: ctx)
    var spacing = defaultSpacing
    if let s = q["spacing"], !(s is NSNull) {
      guard let n = s as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { throw ColorCommandError("bad_request", "spacing is seconds") }
      spacing = n.doubleValue
    }
    var style: [String: VariableValue] = [:]
    if let s = q["style"], !(s is NSNull) {
      guard let dict = s as? [String: Any] else { throw ColorCommandError("bad_request", "style is {side, accent, captionSafe, exit}") }
      for key in dict.keys where !styleKeys.contains(key) { throw ColorCommandError("bad_request", "style takes side, accent, captionSafe and exit (not \(key))") }
      let html = try String(contentsOf: try template(bulletTemplate).appendingPathComponent("index.html"), encoding: .utf8)
      style = try MotionGraphics.typedValues(dict, variables: try MotionGraphics.declaredVariables(html: html))
    }
    return try Request(heading: heading, items: raw.map { $0 as! String }, at: at, spacing: spacing, style: style)
  }
  /// The handler the router calls (hook: one line in MediaCommandRouter). Same functions as the sheet (PARITY).
  public static func route(_ q: [String: Any], ctx: StepThreeContext) -> StepThreeRoute {
    guard let host = ctx.host else { return .error(code: "not_available", message: "Graphics need the Edit Better window") }
    do {
      let r = try request(q, ctx: ctx)
      let generation = MotionGraphicActions.documentGeneration(host)
      let started = try start(r, host: host)
      let session = ctx.source.panelSession
      return .async {
        var (op, reply) = try await placeWhenRendered(started, host: host, generation: generation, session: session)
        reply["jobs"] = started.all.map(\.uuidString)
        return .apply(op, reply: reply)
      }
    } catch let e as ColorCommandError { return .error(code: e.code, message: e.message) }
    catch { return MotionGraphicActions.typed(error) }
  }
}
