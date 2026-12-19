import CoreGraphics
import Foundation

public struct MatteMeasureIntent: Equatable, Sendable {
  public let itemID: UUID
  public let effectID: UUID?
  public let at: Time
  public let regions: [String: CGRect]
  public init(itemID: UUID, effectID: UUID?, at: Time, regions: [String: CGRect]) {
    self.itemID=itemID;self.effectID=effectID;self.at=at;self.regions=regions
  }
}
public struct KeyViewIntent: Equatable, Sendable {
  public let itemID: UUID, effectID: UUID
  public let mode: KeyerView
  public init(itemID: UUID, effectID: UUID, mode: KeyerView) { self.itemID=itemID;self.effectID=effectID;self.mode=mode }
}
@MainActor public struct KeyerCommandContext {
  public var project: Project
  public var selection: Set<UUID>
  public var playhead: Time
  public var sequencePath: [UUID]
  public var source: CommandSource
  public var document: DocumentBinding
  public var faces: FaceResources
  public weak var host: (any StepThreeHost)?
  public init(project: Project, selection: Set<UUID>, playhead: Time, sequencePath: [UUID], source: CommandSource,
    document: DocumentBinding, host: (any StepThreeHost)? = nil, faces: FaceResources = .empty) {
    self.project=project;self.selection=selection;self.playhead=playhead;self.sequencePath=sequencePath;self.source=source;self.document=document;self.faces=faces;self.host=host
  }
}
public enum KeyerRoute {
  case apply(EditOperation, reply: [String: Any])
  case reply([String: Any])
  case sample(KeySampleIntent)
  case measure(MatteMeasureIntent)
  case view(KeyViewIntent)
  case error(code: String, message: String)
}
public enum KeyerCommandRouter {
  public static func decorateReply(_ reply: [String: Any],project: Project,items: Set<UUID>) -> [String: Any] {
    var out=reply;out["units"]=units
    guard let sequence=try? Editor.current(project) else { return out }
    var planes=[String:Any](),sizes=Set<[Double]>()
    for id in items {
      if let item=TimelineAccess.item(id,in:sequence) {
        let size=KeyerEdits.plane(item:item,project:project),plane=[Double(size.width),Double(size.height)]
        planes[id.uuidString]=plane;sizes.insert(plane)
      }
    }
    out["planes"]=planes
    if sizes.count == 1 { out["plane"]=sizes.first! }
    return out
  }
  public static let names: Set<String> = ["sample_key","set_key_view","add_mask","set_mask","set_mask_points","remove_mask","move_mask","set_mask_side","set_mask_keyframe","remove_mask_keyframe","mask_state","evaluate_mask","measure_matte"]
  public static let units: [String: String] = ["position": "plane px, top-left, y down", "rotation": "degrees counter-clockwise", "percent": "%"]
  // Lane 3 fills bodies only. Routing remains synchronous and side-effect-free.
  @MainActor public static func route(_ request: [String: Any], host: KeyerCommandContext) -> KeyerRoute {
    // WO-07 L3-A (KC-01..KC-03): every mutating command = ONE operation from S0-C2's builders (`KeyerEdits`, `MaskEdits`,
    // `ColorInspectorActions`, `KeyerMaskBuild`), built against `host.project` (the trial inside a batch); never a private
    // mutation. Sampling and measuring are returned as intents (the dispatcher runs them). Errors are typed (KC-03).
    let q = request, ctx = host
    func fail(_ code: String, _ message: String) -> KeyerRoute { .error(code: code, message: message) }
    struct Refusal: Error { let code: String, message: String }
    func typed(_ error: Error) -> Refusal {
      if let e = error as? Refusal { return e }
      if let e = error as? ColorCommandError { return Refusal(code: e.code, message: e.message) }
      if case EditError.invalid(let m) = error {
        let head = String(m.split(separator: ":", maxSplits: 1).first ?? "").trimmingCharacters(in: .whitespaces)
        let known: Set<String> = ["unknown_item", "unknown_effect", "unknown_mask", "bad_path", "out_of_bounds", "not_video", "not_a_keyer",
          "key_not_found", "key_too_neutral", "mask_on_conversion", "mask_on_look", "mask_points_animated", "param_is_animated",
          "playhead_outside_item", "time_outside_item", "media_offline", "bad_request"]
        let renamed: [String: String] = ["not_keyer": "not_a_keyer", "bad_value": "bad_request", "needs_points": "bad_request", "keyer_in_look": "mask_on_look"]
        if known.contains(head) { return Refusal(code: head, message: m) }
        if let to = renamed[head] { return Refusal(code: to, message: m) }
        if m == KeySampler.noGreenMessage { return Refusal(code: "key_not_found", message: m) }
        if m == KeySampler.neutralMessage { return Refusal(code: "key_too_neutral", message: m) }
      }
      let mapped = ColorCommandRouter.mapPlanError(error)
      return Refusal(code: mapped.code, message: mapped.message)
    }
    func number(_ value: Any?, _ name: String) throws -> Double {
      guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { throw Refusal(code: "out_of_bounds", message: "\(name) must be a finite number") }
      return n.doubleValue
    }
    func uuid(_ value: Any?, _ code: String, _ what: String) throws -> UUID {
      guard let s = value as? String else { throw Refusal(code: "bad_request", message: "Expected \(what) id") }
      guard let id = UUID(uuidString: s) else { throw Refusal(code: code, message: s) }
      return id
    }
    func sequence() throws -> Sequence { try Editor.current(ctx.project) }
    /// `items` ("selection", absent, or ids) → the target ids; unknown ids and items with no picture refuse.
    func targets(_ value: Any?) throws -> Set<UUID> {
      let ids: Set<UUID>
      if value == nil || value as? String == "selection" { ids = ctx.selection } else {
        guard let strings = value as? [String] else { throw Refusal(code: "bad_request", message: "Expected \"selection\" or an array of item ids") }
        ids = Set(try strings.map { try uuid($0, "unknown_item", "item") })
      }
      guard !ids.isEmpty else { throw Refusal(code: "unknown_item", message: "Select an item first") }
      let seq = try sequence()
      for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
        guard let item = TimelineAccess.item(id, in: seq) else { throw Refusal(code: "unknown_item", message: id.uuidString) }
        guard item.hasVideo(in: ctx.project) else { throw Refusal(code: "not_video", message: "\(id.uuidString) has no picture") }
      }
      return ids
    }
    func item(_ value: Any?) throws -> TimelineItem {
      let id = try uuid(value, "unknown_item", "item")
      guard let found = TimelineAccess.item(id, in: try sequence()) else { throw Refusal(code: "unknown_item", message: id.uuidString) }
      return found
    }
    /// The entry `effect` names on the FIRST target (the hand path's rule: `ColorInspectorActions.items(...).first`).
    func entry(_ value: Any?, on ids: Set<UUID>) throws -> Effect {
      let id = try uuid(value, "unknown_effect", "effect")
      let items = ColorInspectorActions.items(project: ctx.project, selection: ids)
      guard let effect = items.first?.effects.first(where: { $0.id == id }) else { throw Refusal(code: "unknown_effect", message: id.uuidString) }
      return effect
    }
    func time(_ value: Any?) throws -> Time { try ColorCommandRouter.time(value, playhead: ctx.playhead, rate: ctx.project.settings.frameRate) }
    func plane(_ item: TimelineItem) -> [Double] { let s = KeyerEdits.plane(item: item, project: ctx.project); return [Double(s.width), Double(s.height)] }
    /// `units` always; `plane` when every target shares one plane size, and `planes` per item.
    func decorate(_ reply: [String: Any], items ids: Set<UUID>) -> [String: Any] {
      Self.decorateReply(reply,project:ctx.project,items:ids)
    }
    func points(_ value: Any?) throws -> [BezierPoint] {
      guard let rows = value as? [[Any]] else { throw Refusal(code: "bad_request", message: "points must be [[x, y, in_x, in_y, out_x, out_y], …]") }
      return try rows.map { row in
        guard row.count == 2 || row.count == 6 else { throw Refusal(code: "bad_request", message: "each point is [x, y] or [x, y, in_x, in_y, out_x, out_y]") }
        let v = try row.map { try number($0, "point") }
        return v.count == 2 ? BezierPoint(x: v[0], y: v[1]) : BezierPoint(x: v[0], y: v[1], inX: v[2], inY: v[3], outX: v[4], outY: v[5])
      }
    }
    func rect(_ value: Any?) throws -> MaskRect {
      guard let o = value as? [String: Any] else { throw Refusal(code: "bad_request", message: "rect must be {cx, cy, half_width, half_height, rotation?}") }
      let allowed: Set<String> = ["cx", "cy", "half_width", "half_height", "rotation"]
      if let extra = Set(o.keys).subtracting(allowed).sorted().first { throw Refusal(code: "bad_path", message: "rect has no \(extra)") }
      return MaskRect(cx: try number(o["cx"], "cx"), cy: try number(o["cy"], "cy"), halfWidth: try number(o["half_width"], "half_width"),
        halfHeight: try number(o["half_height"], "half_height"), rotation: o["rotation"] == nil ? 0 : try number(o["rotation"], "rotation"))
    }
    /// The geometry a request names: rectangle/ellipse with a rect, or a path with points (nil = the KM-06 default).
    func shape(_ kind: String, rect r: Any?, points p: Any?) throws -> MaskShape? {
      switch kind {
      case "rectangle": return try r.map { .rectangle(try rect($0)) }
      case "ellipse": return try r.map { .ellipse(try rect($0)) }
      case "path":
        guard p != nil else { throw Refusal(code: "bad_request", message: "A path mask needs points") }
        return .path(try points(p))
      default: throw Refusal(code: "bad_request", message: "shape is rectangle, ellipse or path")
      }
    }
    struct Options { var feather: Double?, combine: MaskCombine?, invert: Bool? ; var none: Bool { feather == nil && combine == nil && invert == nil } }
    func options(_ o: [String: Any]) throws -> Options {
      var out = Options()
      if o["feather"] != nil { out.feather = try number(o["feather"], "feather") }
      if let raw = o["combine"] { guard let s = raw as? String, let c = MaskCombine(rawValue: s) else { throw Refusal(code: "bad_request", message: "combine is add, subtract or intersect") }; out.combine = c }
      if let raw = o["invert"] { guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw Refusal(code: "bad_request", message: "invert is true or false") }; out.invert = n.boolValue }
      return out
    }
    func applying(_ o: Options, to mask: EffectMask) -> EffectMask {
      var m = mask
      if let f = o.feather { m.feather = f }; if let c = o.combine { m.combine = c }; if let i = o.invert { m.invert = i }
      return m
    }
    /// The (effect, mask) ids an add operation creates (first occurrence).
    func added(_ op: EditOperation) -> (effect: UUID?, mask: UUID?) {
      switch op {
      case .named(_, let inner): return added(inner)
      case .batch(let ops): for o in ops { let a = added(o); if a.effect != nil || a.mask != nil { return a } }; return (nil, nil)
      case .addEffect(_, let e, _): return (e.id, e.masks?.masks.first?.id)
      case .addMask(_, _, let m): return (nil, m.id)
      default: return (nil, nil)
      }
    }
    /// Rewrites every new mask an add operation carries (feather / combine / invert), keeping ids and names.
    func rewrite(_ op: EditOperation, _ o: Options) -> EditOperation {
      switch op {
      case .named(let n, let inner): return .named(n, rewrite(inner, o))
      case .batch(let ops): return .batch(ops.map { rewrite($0, o) })
      case .addEffect(let ids, var e, let at):
        if var set = e.masks { set.masks = set.masks.map { applying(o, to: $0) }; e.masks = set }
        return .addEffect(ids, e, at: at)
      case .addMask(let ids, let effect, let m): return .addMask(ids, effectID: effect, applying(o, to: m))
      default: return op
      }
    }
    /// The trial project must take the operation (validation by the real `Editor`), never a private mutation.
    func checked(_ op: EditOperation) throws -> EditOperation { var trial = try Editor(ctx.project); try trial.apply(op); return op }
    func maskEntry(_ effect: Effect, _ maskValue: Any?) throws -> EffectMask {
      let id = try uuid(maskValue, "unknown_mask", "mask")
      guard let m = effect.masks?.masks.first(where: { $0.id == id }) else { throw Refusal(code: "unknown_mask", message: id.uuidString) }
      return m
    }
    func values(_ mask: EffectMask) -> [String: Any] {
      var o: [String: Any] = ["id": mask.id.uuidString, "name": mask.name, "enabled": mask.enabled, "feather": mask.feather,
        "combine": mask.combine.rawValue, "invert": mask.invert]
      switch mask.shape {
      case .rectangle(let r), .ellipse(let r):
        if case .rectangle = mask.shape { o["shape"] = "rectangle" } else { o["shape"] = "ellipse" }
        o["rect"] = ["cx": r.cx, "cy": r.cy, "half_width": r.halfWidth, "half_height": r.halfHeight, "rotation": r.rotation]
      case .path(let p): o["shape"] = "path"; o["points"] = p.map { [$0.x, $0.y, $0.inX, $0.inY, $0.outX, $0.outY] }
      case .face(let p):
        o["shape"]="face";o["region"]=p.region.rawValue
        o["target"]=try? JSONSerialization.jsonObject(with:JSONEncoder().encode(p.target))
        o["shrink_expand"]=p.shrinkExpand;o["erode"]=p.erode;o["blur"]=p.blur;o["color_test"]=p.colorTest
      case .color(let c): o["shape"] = "color"; o["qualifier"] = ["key": c.key, "tolerance": c.tolerance, "softness": c.softness]
      }
      return o
    }

    do {
      let cmd = q["cmd"] as? String ?? ""
      switch cmd {
      case "add_effect":
        let ids = try targets(q["items"])
        if q["kind"] as? String == "keyer" {
          var placement: EffectPlacement?
          if let at = q["at"] {
            if let n = at as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue == n.doubleValue.rounded(), n.doubleValue >= 0 { placement = .index(n.intValue) }
            else { switch at as? String { case "top": placement = .top; case "bottom": placement = .bottom; case "above_conversion": placement = .aboveConversion
              default: throw Refusal(code: "out_of_bounds", message: "Unknown placement") } }
          }
          var overrides: [String: ParamValue] = [:]
          if let raw = q["params"] {
            guard let params = raw as? [String: Any] else { throw Refusal(code: "bad_request", message: "params must be an object") }
            for (path, value) in params { overrides[path] = try ColorCommandRouter.param(value) }
          }
          let requested: Time? = q["time"] == nil ? nil : try time(q["time"])
          return .sample(KeySampleIntent(purpose: .add, items: ids, requestedTime: requested, placement: placement, overrides: overrides))
        }
        let spec = q["mask"] as? [String: Any] ?? [:]
        if q["mask"] != nil && q["mask"] as? [String: Any] == nil { throw Refusal(code: "bad_request", message: "mask must be an object") }
        let allowed: Set<String> = ["shape", "rect", "points", "feather", "invert"]
        if let extra = Set(spec.keys).subtracting(allowed).sorted().first { throw Refusal(code: "bad_request", message: "mask takes shape, rect, points, feather, invert; not \(extra)") }
        let kind = spec["shape"] as? String ?? "rectangle"
        let o = try options(spec)
        let geometry = try shape(kind, rect: spec["rect"], points: spec["points"])
        var op = try geometry.map { try KeyerEdits.addMatte(items: ids, project: ctx.project, shape: $0) } ?? KeyerEdits.addMatte(items: ids, project: ctx.project, shape: kind)
        if !o.none { op = try checked(rewrite(op, o)) }
        let ids2 = added(op)
        guard let effectID = ids2.effect else { throw Refusal(code: "not_video", message: "No picture to mask") }
        return .apply(op, reply: decorate(["effect_id": effectID.uuidString, "mask_id": ids2.mask?.uuidString as Any? ?? NSNull()], items: ids))

      case "sample_key":
        let ids = try targets(q["items"])
        let effect = try uuid(q["effect"], "unknown_effect", "effect")
        let requested: Time? = q["time"] == nil ? nil : try time(q["time"])
        if let raw = q["point"] {
          guard let p = raw as? [Any], p.count == 2 else { throw Refusal(code: "bad_request", message: "point is [x, y] in plane px") }
          let point = CGPoint(x: try number(p[0], "point x"), y: try number(p[1], "point y"))
          return .sample(KeySampleIntent(purpose: .pick(point: point), items: ids, effectID: effect, requestedTime: requested))
        }
        // 12/11: "box": [x, y, w, h] in plane px adds the greens inside it (the viewer's drag-a-box), keeping the main key.
        if let raw = q["box"] {
          guard let b = raw as? [Any], b.count == 4 else { throw Refusal(code: "bad_request", message: "box is [x, y, w, h] in plane px") }
          let rect = CGRect(x: try number(b[0], "box x"), y: try number(b[1], "box y"), width: try number(b[2], "box w"), height: try number(b[3], "box h"))
          return .sample(KeySampleIntent(purpose: .addSamples(rect: rect), items: ids, effectID: effect, requestedTime: requested))
        }
        return .sample(KeySampleIntent(purpose: .resample, items: ids, effectID: effect, requestedTime: requested))

      case "set_key_view":
        let it = try item(q["item"])
        let effectID = try uuid(q["effect"], "unknown_effect", "effect")
        guard let effect = it.effects.first(where: { $0.id == effectID }) else { throw Refusal(code: "unknown_effect", message: effectID.uuidString) }
        guard case .keyer = effect.payload else { throw Refusal(code: "not_a_keyer", message: "View applies to a keyer entry") }
        guard let raw = q["view"] as? String, let view = KeyerView(rawValue: raw) else { throw Refusal(code: "bad_request", message: "view is composite, matte or original") }
        return .view(KeyViewIntent(itemID: it.id, effectID: effect.id, mode: view))

      case "add_mask":
        let ids = try targets(q["items"])
        let effect = try entry(q["effect"], on: ids)
        guard let kind = q["shape"] as? String else { throw Refusal(code: "bad_request", message: "shape is rectangle, ellipse or path") }
        let o = try options(q)
        let geometry = try shape(kind, rect: q["rect"], points: q["points"])
        let items = ColorInspectorActions.items(project: ctx.project, selection: ids)
        let op: EditOperation
        switch (geometry, o.none) {
        case (nil, true): op = try KeyerMaskBuild.operation(.add(shape: kind), effect: effect.id, mask: nil, items: ids, project: ctx.project, playhead: ctx.playhead)
        case (let g?, true): op = try ColorInspectorActions.addMask(effect: effect, items: items, shape: g, project: ctx.project)
        case (let g, false):
          let base = try g.map { try ColorInspectorActions.addMask(effect: effect, items: items, shape: $0, project: ctx.project) }
            ?? KeyerMaskBuild.operation(.add(shape: kind), effect: effect.id, mask: nil, items: ids, project: ctx.project, playhead: ctx.playhead)
          op = try checked(rewrite(base, o))
        }
        guard let mask = added(op).mask else { throw Refusal(code: "not_video", message: "No picture to mask") }
        return .apply(op, reply: decorate(["mask_id": mask.uuidString], items: ids))

      case "set_mask":
        let ids = try targets(q["items"])
        let effect = try entry(q["effect"], on: ids)
        let mask = try maskEntry(effect, q["mask"])
        guard let params = q["params"] as? [String: Any], !params.isEmpty else { throw Refusal(code: "bad_request", message: "params must be a non-empty object") }
        let mode = q["mode"] as? String ?? "auto"
        guard q["mode"] == nil || ["auto", "static"].contains(q["mode"] as? String ?? "") else { throw Refusal(code: "bad_request", message: "mode is auto or static") }
        // WO-09 L5a (Q-L5a-1 / H-1): a face mask also takes its own paths (shrink_expand, erode, blur: `MaskEdits.paths`),
        // the inspector rows' twins; every other mask keeps exactly the fixed set.
        let numeric = Set(["cx", "cy", "half_width", "half_height", "rotation", "feather"]).union(MaskEdits.paths(mask))
        var numbers: [String: Double] = [:]
        var changes: [KeyerMaskChange] = []
        for key in params.keys.sorted() where !numeric.contains(key) && !["enabled", "combine", "invert", "shape"].contains(key) {
          throw Refusal(code: "bad_path", message: "set_mask has no parameter \(key)")
        }
        // L3-A fix round 1 (Sol read MED 2): static mode checks EVERY target's own copy of the mask (shared mask ids),
        // before any operation is built, so one animated target refuses the whole command atomically.
        let copies = ColorInspectorActions.items(project: ctx.project, selection: ids)
          .compactMap { $0.effects.first(where: { $0.id == effect.id })?.masks?.masks.first(where: { $0.id == mask.id }) }
        for key in params.keys.sorted() where numeric.contains(key) {
          guard MaskEdits.paths(mask).contains(key) else { throw Refusal(code: "bad_path", message: "\(key) does not apply to this mask") }
          if mode == "static", copies.contains(where: { $0.tracks.contains(where: { $0.path == key && !$0.keys.isEmpty }) }) {
            throw Refusal(code: "param_is_animated", message: "\(key) is animated; use mode auto or a keyframe command")
          }
          numbers[key] = try number(params[key], key)
        }
        if !numbers.isEmpty { changes.append(.setValues(numbers)) }
        if let raw = params["enabled"] { guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw Refusal(code: "bad_request", message: "enabled is true or false") }; changes.append(.setEnabled(n.boolValue)) }
        if let raw = params["combine"] { guard let s = raw as? String, MaskCombine(rawValue: s) != nil else { throw Refusal(code: "bad_request", message: "combine is add, subtract or intersect") }; changes.append(.setCombine(s)) }
        if let raw = params["invert"] { guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw Refusal(code: "bad_request", message: "invert is true or false") }; changes.append(.setInvert(n.boolValue)) }
        if let raw = params["shape"] { guard let s = raw as? String, ["rectangle", "ellipse"].contains(s) else { throw Refusal(code: "bad_request", message: "shape is rectangle or ellipse") }; changes.append(.setShape(s)) }
        let ops = try changes.map { try KeyerMaskBuild.operation($0, effect: effect.id, mask: mask.id, items: ids, project: ctx.project, playhead: ctx.playhead) }
        let op = ops.count == 1 ? ops[0] : try checked(.named("Change Mask", .batch(ops)))
        return .apply(op, reply: decorate(["mask_id": mask.id.uuidString], items: ids))

      case "set_mask_points":
        let ids = try targets(q["items"])
        let effect = try entry(q["effect"], on: ids)
        let mask = try maskEntry(effect, q["mask"])
        guard case .path = mask.shape else { throw Refusal(code: "bad_path", message: "points apply to a path mask") }
        let pts = try points(q["points"])
        let at = q["time"] == nil ? ctx.playhead : try time(q["time"])
        let op = try ColorInspectorActions.setMaskPoints(effect: effect, maskID: mask.id, items: ColorInspectorActions.items(project: ctx.project, selection: ids),
          points: pts, project: ctx.project, playhead: at)
        return .apply(op, reply: decorate(["mask_id": mask.id.uuidString], items: ids))

      case "remove_mask":
        let ids = try targets(q["items"])
        let effect = try entry(q["effect"], on: ids)
        let mask = try maskEntry(effect, q["mask"])
        let op = try KeyerMaskBuild.operation(.remove, effect: effect.id, mask: mask.id, items: ids, project: ctx.project, playhead: ctx.playhead)
        return .apply(op, reply: decorate(["mask_id": mask.id.uuidString], items: ids))

      case "move_mask":
        let ids = try targets(q["items"])
        let effect = try entry(q["effect"], on: ids)
        let mask = try maskEntry(effect, q["mask"])
        guard let n = q["to"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue == n.doubleValue.rounded(), n.doubleValue >= 0,
          n.intValue < (effect.masks?.masks.count ?? 0) else { throw Refusal(code: "out_of_bounds", message: "to is a mask position from 0") }
        let op = try ColorInspectorActions.moveMask(effect: effect, maskID: mask.id, items: ColorInspectorActions.items(project: ctx.project, selection: ids), toIndex: n.intValue, project: ctx.project)
        return .apply(op, reply: decorate(["mask_id": mask.id.uuidString, "to": n.intValue], items: ids))

      case "set_mask_side":
        let ids = try targets(q["items"])
        let effect = try entry(q["effect"], on: ids)
        guard let raw = q["side"] as? String, let side = MaskSide(rawValue: raw) else { throw Refusal(code: "bad_request", message: "side is inside or outside") }
        let op = try ColorInspectorActions.setMaskSide(effect: effect, items: ColorInspectorActions.items(project: ctx.project, selection: ids), side: side, project: ctx.project)
        return .apply(op, reply: decorate(["effect": effect.id.uuidString, "side": side.rawValue], items: ids))

      case "set_mask_keyframe", "remove_mask_keyframe":
        // WO-07 L3-B (KC-02, PL-7): the inspector diamond's keyframe edits as commands. Ops come ONLY from the frozen
        // builders (`ColorInspectorActions.setMaskKeyframe` / `.removeMaskKeyframe` / `.toggleMaskKeyframe`).
        let isSet = cmd == "set_mask_keyframe"
        let ids = try targets(q["items"])
        let effect = try entry(q["effect"], on: ids)
        let mask = try maskEntry(effect, q["mask"])
        guard q["time"] != nil else { throw Refusal(code: "bad_request", message: "Missing time (\"playhead\", seconds or HH:MM:SS:FF)") }
        let rate = ctx.project.settings.frameRate
        var at = try time(q["time"])
        if isSet {
          // Writes snap to the nearest project frame, an exact half going later (WO-05 `set_keyframe`); removes do not.
          // Numeric seconds snap from the NUMBER itself, before any 1/60000 s grid copy (MotionCommandRouter.time(snap:)'s
          // rule): rounding 1001/48000 s (the exact half of frame 0 at 23.976) onto that grid first lands below the half.
          let seconds = (q["time"] as? NSNumber)?.doubleValue ?? MotionTime.seconds(at)
          let frames = (seconds * Double(rate.numerator) / Double(rate.denominator) + 0.5 + 1e-9).rounded(.down)
          at = try rate.time(Int64(frames))
        }
        guard let path = q["path"] as? String else { throw Refusal(code: "bad_request", message: "path is a mask parameter or \"points\"") }
        let isPoints = path == "points"
        if isPoints { guard case .path = mask.shape else { throw Refusal(code: "bad_path", message: "points apply to a path mask") } }
        else if !MaskEdits.paths(mask).contains(path) { throw Refusal(code: "bad_path", message: "\(path) does not apply to this mask") }
        var value: Double?
        if let raw = q["value"] {
          guard isSet else { throw Refusal(code: "bad_request", message: "remove_mask_keyframe takes no value") }
          if isPoints { throw Refusal(code: "bad_request", message: "points keys take no value: the key holds the shape at that time") }
          value = try number(raw, "value")
        }
        var interp: KeyInterp?
        if let raw = q["interp"] {
          guard isSet else { throw Refusal(code: "bad_request", message: "remove_mask_keyframe takes no interp") }
          if isPoints { throw Refusal(code: "bad_request", message: "points keys take no interp") }
          guard let s = raw as? String, let i = KeyInterp(rawValue: s) else { throw Refusal(code: "bad_request", message: "interp is smooth, linear or hold") }
          interp = i
        }
        // Targets: one item is keyed inside its own range only; several → only those under `time` (WO-05's diamond rule).
        let seq = try sequence()
        let sorted = ids.sorted { $0.uuidString < $1.uuidString }
        let under = sorted.filter { MotionTime.contentTime(of: $0, at: at, in: seq) != nil }
        if under.isEmpty {
          if sorted.count == 1 { throw Refusal(code: "time_outside_item", message: "The time is outside the item") }
          throw Refusal(code: "playhead_outside_item", message: MotionEditError.playheadOutsideItem.description)
        }
        let skipped = sorted.filter { !under.contains($0) }
        /// Each target's own copy of the mask and its content time.
        func copies(_ list: [UUID]) -> [(id: UUID, mask: EffectMask, tau: Time)] {
          list.compactMap { id in
            guard let it = TimelineAccess.item(id, in: seq), let m = it.effects.first(where: { $0.id == effect.id })?.masks?.masks.first(where: { $0.id == mask.id }),
              let tau = MotionTime.contentTime(of: id, at: at, in: seq) else { return nil }
            return (id, m, tau)
          }
        }
        func keyed(_ c: (id: UUID, mask: EffectMask, tau: Time)) -> Bool {
          if isPoints { return MotionEdits.nearestKey(c.mask.shapeKeys.map { Keyframe(time: $0.time, value: 0) }, to: c.tau, rate: rate) != nil }
          return c.mask.tracks.first(where: { $0.path == path }).flatMap { MotionEdits.nearestKey($0.keys, to: c.tau, rate: rate) } != nil
        }
        let found = copies(under)
        guard found.count == under.count else { throw Refusal(code: "unknown_mask", message: "selection needs shared mask ids") }
        var timeInfo: [String: Any] = ["seconds": MotionTime.seconds(at), "timecode": Timecode.format(at, rate: rate)]
        var content: [String: Any] = [:]
        for c in found { content[c.id.uuidString] = MotionTime.seconds(c.tau) }
        timeInfo["content_seconds"] = content
        var reply: [String: Any] = ["effect": effect.id.uuidString, "mask": mask.id.uuidString, "path": path, "time": timeInfo]
        if !skipped.isEmpty { reply["skipped_outside_time"] = skipped.map(\.uuidString) }
        func items(_ list: [UUID]) -> [TimelineItem] { ColorInspectorActions.items(project: ctx.project, selection: Set(list)) }
        let op: EditOperation
        var applied = under
        if isSet {
          if isPoints {
            // Toggle adds a shape key only where none exists (keyed targets are left untouched); all keyed → no step.
            let keyless = found.filter { !keyed($0) }.map(\.id)
            guard !keyless.isEmpty else {
              reply["applied"] = [String](); reply["changed"] = false
              return .reply(decorate(reply, items: Set(under)))
            }
            applied = keyless
            op = try ColorInspectorActions.toggleMaskKeyframe(effect: effect, maskID: mask.id, items: items(keyless), path: "points", project: ctx.project, playhead: at)
          } else {
            op = try ColorInspectorActions.setMaskKeyframe(effect: effect, maskID: mask.id, items: items(under), path: path, value: value, interp: interp,
              project: ctx.project, playhead: at)
          }
        } else {
          // The builder silently does nothing where no key sits at `time`: every target must hold one (KC-03).
          if let missing = found.first(where: { !keyed($0) }) {
            throw Refusal(code: "no_key_at_time", message: "No \(path) keyframe at that time on \(missing.id.uuidString)")
          }
          op = isPoints
            ? try ColorInspectorActions.toggleMaskKeyframe(effect: effect, maskID: mask.id, items: items(under), path: "points", project: ctx.project, playhead: at)
            : try ColorInspectorActions.removeMaskKeyframe(effect: effect, maskID: mask.id, items: items(under), path: path, project: ctx.project, playhead: at)
        }
        reply["applied"] = applied.map(\.uuidString); reply["changed"] = true
        return .apply(op, reply: decorate(reply, items: Set(under)))

      case "mask_state":
        let ids = try targets(q["items"])
        let t = try time(q["time"])
        let seq = try sequence()
        var rows: [[String: Any]] = []
        for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
          guard let it = TimelineAccess.item(id, in: seq), let placement = MotionTime.placement(of: id, in: seq) else { continue }
          let tau = placement.contains(t) ? placement.content(at: t) : nil
          var effects: [[String: Any]] = []
          for effect in it.effects where effect.masks != nil {
            let set = effect.masks!
            let masks = set.masks.map { mask -> [String: Any] in
              var o = values(mask)
              o["tracks"] = mask.tracks.map { track in ["path": track.path, "keys": track.keys.map { k in
                ["content_seconds": MotionTime.seconds(k.time), "timeline_seconds": placement.timeline(at: k.time).map { MotionTime.seconds($0) } as Any? ?? NSNull(),
                 "value": k.value, "interp": k.interp.rawValue] }] }
              o["shape_keys"] = mask.shapeKeys.map { k in ["content_seconds": MotionTime.seconds(k.time),
                "timeline_seconds": placement.timeline(at: k.time).map { MotionTime.seconds($0) } as Any? ?? NSNull(),
                "points": k.points.map { [$0.x, $0.y, $0.inX, $0.inY, $0.outX, $0.outY] }, "interp": k.interp.rawValue] }
              o["evaluated"] = tau.map { values(MaskEval.mask(mask, at: $0)) } as Any? ?? NSNull()
              return o
            }
            effects.append(["effect": effect.id.uuidString, "name": effect.name, "kind": effect.payload.kind, "side": set.side.rawValue, "masks": masks])
          }
          rows.append(["item": id.uuidString, "plane": plane(it), "time_inside_item": tau != nil, "effects": effects])
        }
        return .reply(decorate(["items": rows, "time_seconds": MotionTime.seconds(t)], items: ids))

      case "evaluate_mask":
        let it = try item(q["item"])
        let effectID = try uuid(q["effect"], "unknown_effect", "effect")
        guard let effect = it.effects.first(where: { $0.id == effectID }) else { throw Refusal(code: "unknown_effect", message: effectID.uuidString) }
        guard let rows = q["points"] as? [Any], !rows.isEmpty else { throw Refusal(code: "bad_request", message: "points is [[x, y], …] in plane px") }
        let pts = try rows.map { row -> CGPoint in
          guard let p = row as? [Any], p.count == 2 else { throw Refusal(code: "bad_request", message: "each point is [x, y]") }
          return CGPoint(x: try number(p[0], "x"), y: try number(p[1], "y"))
        }
        let t = try time(q["time"])
        guard var tau = MotionTime.contentTime(of: it.id, at: t, in: try sequence()) else { throw Refusal(code: "time_outside_item", message: "The time is outside the item") }
        if WO07Fault.value("timeline_tau") != nil { tau = t }   // check-only fault (ebcheck with both flags): the wrong clock
        let raw = effect.masks ?? MaskSet()
        let evaluated = MaskSet(side: raw.side, masks: raw.masks.map { MaskEval.mask($0, at: tau) })
        func value(_ mask: EffectMask,_ point: CGPoint) throws -> Double {
          if case .face(let p)=mask.shape { return FaceRegions.shapeValue(p,lookup:ctx.faces.faceFrame(itemID:it.id,target:p.target,at:tau),at:point) }
          return try MaskMath.value(mask,at:point)
        }
        var entry=effect;entry.masks=evaluated
        let frameContext=FaceFrameContext(itemID:it.id,at:tau,resources:ctx.faces)
        let remaining=MaskCombine.effectiveMasks(entry,at:tau,faces:frameContext)
        let combined=try pts.map { point in
          if MaskCombine.provablyZero(entry,at:tau,faces:frameContext) { return 0.0 }
          return MaskMath.combine(try remaining.map { m in (value:try value(m,point),enabled:m.enabled,invert: { if case .face = m.shape { return m.invert };return false }(),combine:m.combine) },side:evaluated.side)
        }
        let each = try evaluated.masks.map { m -> [String: Any] in
          ["id": m.id.uuidString, "enabled": m.enabled, "m": try pts.map { try value(m,$0) }]
        }
        return .reply(decorate(["item": it.id.uuidString, "effect": effect.id.uuidString, "side": raw.side.rawValue, "M": combined, "masks": each,
          "content_seconds": MotionTime.seconds(tau)], items: [it.id]))

      case "measure_matte":
        let it = try item(q["item"])
        var effectID: UUID?
        if q["effect"] != nil {
          let id = try uuid(q["effect"], "unknown_effect", "effect")
          guard let effect = it.effects.first(where: { $0.id == id }) else { throw Refusal(code: "unknown_effect", message: id.uuidString) }
          guard ["keyer", "matte"].contains(effect.payload.kind) else { throw Refusal(code: "not_a_keyer", message: "measure_matte reads a keyer or matte entry") }
          effectID = id
        } else {
          guard it.effects.contains(where: { $0.enabled && ["keyer", "matte"].contains($0.payload.kind) }) else { throw Refusal(code: "not_a_keyer", message: "The item has no keyer or matte entry") }
        }
        let t = try time(q["time"])
        guard MotionTime.contentTime(of: it.id, at: t, in: try sequence()) != nil else { throw Refusal(code: "time_outside_item", message: "The time is outside the item") }
        var boxes: [String: CGRect] = [:]
        if let raw = q["regions"] {
          guard let named = raw as? [String: Any] else { throw Refusal(code: "bad_request", message: "regions is {name: [x0, y0, x1, y1]}") }
          for (name, value) in named {
            guard let v = value as? [Any], v.count == 4 else { throw Refusal(code: "bad_request", message: "region \(name) is [x0, y0, x1, y1]") }
            let c = try v.map { try number($0, "region \(name)") }
            guard c.allSatisfy({ $0 >= 0 && $0 <= 1 }), c[0] < c[2], c[1] < c[3] else { throw Refusal(code: "out_of_bounds", message: "region \(name) must lie in [0, 1] with x0 < x1 and y0 < y1") }
            boxes[name] = CGRect(x: c[0], y: c[1], width: c[2] - c[0], height: c[3] - c[1])
          }
        }
        return .measure(MatteMeasureIntent(itemID: it.id, effectID: effectID, at: t, regions: boxes))

      default:
        return fail("bad_request", "Not a keyer or mask command: \(cmd)")
      }
    } catch {
      let e = typed(error)
      return fail(e.code, e.message)
    }
  }
  /// The `state` reply's `keyer` block: per selected item, its keyer and matte entries (empty when none: the reply stays
  /// byte-identical for a clip without them).
  @MainActor public static func state(_ host: KeyerCommandContext) -> [String: Any] {
    guard let seq = try? Editor.current(host.project) else { return [:] }
    var rows: [[String: Any]] = []
    for id in host.selection.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item = TimelineAccess.item(id, in: seq) else { continue }
      let entries = item.effects.compactMap { effect -> [String: Any]? in
        switch effect.payload {
        case .keyer(let p):
          return ["id": effect.id.uuidString, "kind": "keyer", "name": effect.name, "key": p.key.map { ["u": $0[0], "v": $0[1]] as [String: Any] } as Any? ?? NSNull(),
            "key_picked": p.keyPicked, "view": KeyerViewStore.shared.view(itemID: id, effectID: effect.id).rawValue, "masks": effect.masks?.masks.count ?? 0]
        case .matte:
          return ["id": effect.id.uuidString, "kind": "matte", "name": effect.name, "masks": effect.masks?.masks.count ?? 0]
        default: return nil
        }
      }
      if !entries.isEmpty {
        let size = KeyerEdits.plane(item: item, project: host.project)
        rows.append(["item": id.uuidString, "plane": [Double(size.width), Double(size.height)], "entries": entries])
      }
    }
    return rows.isEmpty ? [:] : ["items": rows, "units": units]
  }
}
