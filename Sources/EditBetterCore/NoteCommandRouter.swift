import CoreGraphics
import Foundation

// WO-08 lane 4 (L4): notes on the picture. NT-01..05.
// Hand (NoteOverlay, NotesListView) and Claude (this router) build every note with `NoteCommandRouter.makeNote` and
// commit it through step 0's `NoteEdits` builders, so both produce the same operation (PARITY by construction, 13.4).
// Anchors are step 0's: reconcile runs inside `Editor.apply`; this lane only READS them through `NoteAnchors.resolve`.
// Notes never render, export or go into FCPXML (NT-05): nothing in this file is reachable from a render or export path.

@MainActor public enum NoteCommandRouter: StepThreeRouter {
  public static let names: Set<String> = ["add_note", "edit_note", "note_done", "remove_note", "notes_list"]

  public static func route(_ q: [String: Any], ctx: StepThreeContext) -> StepThreeRoute {
    do {
      let p = ctx.project
      switch q["cmd"] as? String ?? "" {
      case "notes_list":
        let openOnly = try flag(q["open_only"], default: false, "open_only must be true or false")
        let rows = NotePins.ordered(p).filter { !openOnly || !$0.done }.map { row($0, project: p) }
        return .reply(["notes": rows, "count": rows.count])
      case "add_note":
        let at = try ReadCommandRouter.time(q["time"], ctx: ctx)
        let note = try makeNote(project: p, time: at, point: try point(q["point"]), text: try text(q["text"]))
        return .apply(NoteEdits.add(note), reply: ["note": row(note, project: p)])
      case "edit_note":
        var note = try find(q["note"], in: p)
        let new = try text(q["text"])
        guard new != note.text else { return .reply(["note": row(note, project: p), "changed": false]) }
        note.text = new
        return .apply(NoteEdits.edit(note), reply: ["note": row(note, project: p), "changed": true])
      case "note_done":
        let note = try find(q["note"], in: p)
        let done = try flag(q["done"], default: true, "done must be true or false")
        guard done != note.done else { return .reply(["note": row(note, project: p), "changed": false]) }
        var after = note; after.done = done
        return .apply(NoteEdits.done(note, done), reply: ["note": row(after, project: p), "changed": true])
      case "remove_note":
        let note = try find(q["note"], in: p)
        return .apply(NoteEdits.remove(note.id), reply: ["removed": note.id.uuidString])
      default: return .error(code: "bad_request", message: "Unknown note command")
      }
    } catch let e as ColorCommandError { return .error(code: e.code, message: e.message) }
    catch { return .error(code: "out_of_bounds", message: String(describing: error)) }
  }

  /// The `state` reply's "notes" block; empty (no block) when the project has no notes, so old replies stay unchanged.
  public static func state(_ ctx: StepThreeContext) -> [String: Any] {
    let notes = ctx.project.notes
    guard !notes.isEmpty else { return [:] }
    return ["count": notes.count, "open": notes.filter { !$0.done }.count]
  }

  // MARK: the shared builder (hand and Claude)

  /// NT-02: what a note keeps. `time` is in the CURRENT timeline (the opened compound, if any); `point` is [u, v] on
  /// the picture, top-left origin, v down, each in 0...1. The anchor is the top visible video layer under the click;
  /// an anchor that would not resolve back to exactly `time` is dropped (the note then keeps only its time).
  public static func makeNote(project: Project, time: Time, point: [Double], text: String,
    created: Double = Date.timeIntervalSinceReferenceDate) throws -> ViewerNote {
    guard point.count == 2, point.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
      throw ColorCommandError("out_of_bounds", "point must be [u, v], each from 0 to 1 (top-left is [0, 0])")
    }
    let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !body.isEmpty else { throw ColorCommandError("out_of_bounds", "A note needs some text") }
    let current = try Editor.current(project)
    guard time >= .zero, time <= (try current.duration) else { throw ColorCommandError("out_of_bounds", "time must be inside the timeline") }
    var note = ViewerNote(sequenceID: current.id, time: time, point: point, text: body, heard: heard(project, at: time), created: created)
    if let a = anchor(project, at: time, point: point) {
      note.anchorItem = a.item; note.anchorAsset = a.asset; note.anchorContentTime = a.tau
      if NoteAnchors.resolve(note, project: project) != time { note.anchorItem = nil; note.anchorAsset = nil; note.anchorContentTime = nil }
    }
    return note
  }

  /// NT-02 heard words: everything `CaptionLayout.heardWords` (lane 2's ONE time mapping) reports overlapping
  /// [time − 2 s, time + 2 s] in the current timeline; "(not transcribed)" when no asset has a transcript.
  public static let heardSpan = Time(canonicalSeconds: 2)
  public static func heard(_ project: Project, at time: Time) -> String {
    guard project.assets.contains(where: { !$0.transcripts.isEmpty }) else { return "(not transcribed)" }
    guard let lo = try? max(.zero, time - heardSpan), let hi = try? time + heardSpan else { return "" }
    return CaptionLayout.heardWords(project: project, sequencePath: project.timelineHistory, range: lo...hi).map(\.word.text).joined(separator: " ")
  }

  /// The anchor: the top VISIBLE video layer UNDER THE CLICK at `time` in the current timeline (draw order =
  /// RenderPlan's, last drawn is on top; compounds are entered so the anchor is the clip itself). "Under the click"
  /// is the transform tool's own hit test (`MotionControlGeometry.contains`: the fitted picture through the
  /// Transform the renderer draws with, `MetalFrameEngine.motionTransform`, crop included); a layer at zero opacity is
  /// skipped (disabled items never reach the plan). No layer under the click → the primary storyline's picture.
  /// `point` is [u, v], top-left origin, v down (NT-02).
  public static func anchor(_ project: Project, at time: Time, point: [Double], strict: Bool = false) -> (item: UUID, asset: UUID, tau: Time)? {
    guard let plan = try? RenderPlan.make(project, sequencePath: project.timelineHistory) else { return nil }
    var byOrder: [Int: RenderSegment] = [:]
    for s in plan.segments where byOrder[s.order] == nil { byOrder[s.order] = s }
    let canvas = MotionModel.canvas(project.settings)
    func active(_ node: RenderNode) -> Bool { node.start <= time && ((try? node.end).map { $0 > time } ?? false) }
    func video(_ node: RenderNode) -> (UUID, UUID, Time)? {
      guard let order = node.segmentOrder, let seg = byOrder[order], seg.components != .audioOnly, seg.asset.kind != .audioOnly,
        let tau = try? node.contentTime(at: time) else { return nil }
      return (node.itemID, seg.asset.id, tau)
    }
    /// The node's drawn picture in canvas space (y-up), as the transform tool hit-tests it; nil = not drawn here.
    func geometry(_ node: RenderNode) -> MotionControlGeometry? {
      let picture: CGSize
      if node.children.isEmpty {
        guard let order = node.segmentOrder, let seg = byOrder[order] else { return nil }
        let size = MotionModel.uprightSize(seg.asset)
        picture = MotionModel.fittedPicture(width: size.width, height: size.height, canvas: canvas)
      } else { picture = canvas }
      guard let t = try? MetalFrameEngine.motionTransform(node, at: time, preview: nil, picture: picture), t.opacity > 0 else { return nil }
      return MotionControlGeometry(canvas: canvas, picture: picture, rect: CGRect(origin: .zero, size: canvas), transform: t)
    }
    // top-first hit test; `p` is in the node's parent canvas (y-up)
    func hit(_ nodes: [RenderNode], _ p: CGPoint) -> (UUID, UUID, Time)? {
      for node in nodes.reversed() where active(node) {
        guard let g = geometry(node), g.contains(p) else { continue }
        if !node.children.isEmpty {
          guard let inner = MotionViewerGeometry.untransformed(p, by: g.transform, canvas: canvas), let a = hit(node.children, inner) else { continue }
          return a
        }
        if let a = video(node) { return a }
      }
      return nil
    }
    // the primary storyline (lane 0) at `time`: its top-drawn video, compounds entered (no hit test)
    func primary(_ nodes: [RenderNode]) -> (UUID, UUID, Time)? {
      for node in nodes.reversed() where active(node) {
        if let inner = primary(node.children) { return inner }
        if let a = video(node) { return a }
      }
      return nil
    }
    if point.count == 2, let a = hit(plan.roots, CGPoint(x: point[0] * canvas.width, y: (1 - point[1]) * canvas.height)) {
      return (item: a.0, asset: a.1, tau: a.2)
    }
    if strict { return nil }
    return primary(plan.roots.filter { $0.lane == 0 }).map { (item: $0.0, asset: $0.1, tau: $0.2) }
  }

  // MARK: replies

  public static func row(_ note: ViewerNote, project: Project) -> [String: Any] {
    let rate = project.settings.frameRate
    let at = NotePins.timelineTime(note, project: project)
    let shown = at ?? note.time
    var anchor: [String: Any] = ["state": note.anchorItem == nil && note.anchorState == .ok ? "none" : note.anchorState.rawValue]
    if let item = note.anchorItem { anchor["item"] = item.uuidString }
    if let asset = note.anchorAsset { anchor["asset"] = asset.uuidString }
    if let tau = note.anchorContentTime { anchor["content_time"] = ReadCommandRouter.seconds(tau) }
    return ["id": note.id.uuidString, "time": ReadCommandRouter.seconds(shown), "tc": Timecode.format(shown, rate: rate),
      "in_current_timeline": at != nil, "anchor": anchor, "point": note.point, "heard": note.heard, "text": note.text, "done": note.done]
  }

  // MARK: arguments

  static func point(_ value: Any?) throws -> [Double] {
    guard let a = value as? [Any], a.count == 2 else { throw ColorCommandError("out_of_bounds", "point must be [u, v], each from 0 to 1 (top-left is [0, 0])") }
    return try a.map { v in
      guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { throw ColorCommandError("out_of_bounds", "point must be two numbers") }
      return n.doubleValue
    }
  }
  static func text(_ value: Any?) throws -> String {
    guard let s = value as? String else { throw ColorCommandError("out_of_bounds", "text must be a string") }
    let body = s.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !body.isEmpty else { throw ColorCommandError("out_of_bounds", "A note needs some text") }
    return body
  }
  static func flag(_ value: Any?, default fallback: Bool, _ message: String) throws -> Bool {
    guard let value else { return fallback }
    guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw ColorCommandError("out_of_bounds", message) }
    return n.boolValue
  }
  static func find(_ value: Any?, in project: Project) throws -> ViewerNote {
    guard let s = value as? String, let id = UUID(uuidString: s) else { throw ColorCommandError("out_of_bounds", "note must be a note id from notes_list") }
    guard let note = project.notes.first(where: { $0.id == id }) else { throw ColorCommandError("unknown_note", "No note with that id") }
    return note
  }
}

/// Where notes show (NT-03), pure so the checks and the app share it. Pins: within ±0.5 s of the playhead.
public enum NotePins {
  /// NT-03: the order's window (a pin shows while |playhead − note time| ≤ 0.5 s).
  public static let window = Time(canonicalSeconds: 1, over: 2)

  /// Where the note sits in the CURRENT timeline, or nil (another timeline, or its moment is trimmed away).
  /// Anchored: `NoteAnchors.resolve` (step 0). Unanchored or "clip removed": its stored time, if it belongs here.
  public static func timelineTime(_ note: ViewerNote, project: Project) -> Time? {
    if note.anchorState == .trimmed_away { return nil }
    if note.anchorItem != nil, let t = NoteAnchors.resolve(note, project: project) { return t }
    guard let current = try? Editor.current(project), current.id == note.sequenceID else { return nil }
    return note.time
  }
  /// The notes whose pins show at `playhead`, in drawing order (done first, so open gold pins draw on top).
  /// A "clip removed" note has no pin in the viewer (Chris 10/8, reversing 10/7): its clip is gone, so there is no
  /// picture to point at. It stays in the Notes list and keeps its ruler mark (both read `timelineTime`, which still
  /// returns its last time); undoing the delete brings the clip back and, with it, the pin.
  public static func visible(_ project: Project, playhead: Time) -> [ViewerNote] {
    project.notes.filter { note in
      guard note.anchorState != .clip_removed else { return false }
      guard let t = timelineTime(note, project: project), let d = try? (t > playhead ? t - playhead : playhead - t) else { return false }
      return d <= window
    }.sorted { ($0.done ? 0 : 1) < ($1.done ? 0 : 1) }
  }
  /// The notes list order: notes in this timeline by time, then the rest by their stored time.
  public static func ordered(_ project: Project) -> [ViewerNote] {
    project.notes.map { ($0, timelineTime($0, project: project)) }
      .sorted { a, b in
        switch (a.1, b.1) {
        case let (x?, y?): return x == y ? a.0.created < b.0.created : x < y
        case (_?, nil): return true
        case (nil, _?): return false
        default: return a.0.time == b.0.time ? a.0.created < b.0.created : a.0.time < b.0.time
        }
      }.map(\.0)
  }
  /// View point → [u, v] (top-left origin, v down) inside `picture` (a top-left-origin rect, as the viewer's region
  /// overlay reports it); nil outside the picture. Clamped so the far edge stays inside [0, 1].
  public static func normalized(_ p: CGPoint, picture: CGRect) -> [Double]? {
    guard picture.width > 0, picture.height > 0, picture.contains(p) else { return nil }
    let u = Double((p.x - picture.minX) / picture.width), v = Double((p.y - picture.minY) / picture.height)
    return [min(max(u, 0), 1), min(max(v, 0), 1)]
  }
  /// [u, v] → view point in a top-left-origin `picture` rect (the inverse of `normalized`).
  public static func viewPoint(_ point: [Double], picture: CGRect) -> CGPoint {
    CGPoint(x: picture.minX + CGFloat(point[0]) * picture.width, y: picture.minY + CGFloat(point[1]) * picture.height)
  }
}

extension Time {
  /// Exact whole/rational seconds for constants (no throwing at the call site).
  init(canonicalSeconds n: Int64, over d: Int32 = 1) { self = (try? Time(n, d)) ?? .zero }
}
