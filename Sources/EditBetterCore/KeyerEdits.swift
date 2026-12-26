import CoreGraphics
import Foundation

public struct KeyerValidationBounds: Equatable, Sendable {
  public let positionX: ClosedRange<Double>, positionY: ClosedRange<Double>
  public let sizeLimit: Double, keyerLimit: Double
  public init(positionX: ClosedRange<Double>, positionY: ClosedRange<Double>, sizeLimit: Double, keyerLimit: Double) {
    self.positionX=positionX;self.positionY=positionY;self.sizeLimit=sizeLimit;self.keyerLimit=keyerLimit
  }
}

public enum KeyerValidation {
  public static func requireEditableFormat(_ project: Project) throws {
    guard project.version >= KeyerModel.keyerFormat else { throw EditError.invalid(KeyerModel.needsUpgradeMessage) }
  }
  public static func holdsKeysOrMasks(_ effect: Effect) -> Bool {
    switch effect.payload { case .keyer, .matte: return true; default: return effect.masks != nil }
  }
  public static func requireFormat(_ project: Project) throws {
    guard project.version < KeyerModel.keyerFormat else { return }
    func visit(_ item: TimelineItem) throws {
      if item.effects.contains(where: holdsKeysOrMasks) { throw EditError.invalid(KeyerModel.needsUpgradeMessage) }
      switch item.content { case .compound(let s), .storyline(let s): for child in s.items { try visit(child) }; default: break }
      for child in item.connected { try visit(child.item) }
    }
    if project.looks.contains(where: { $0.effects.contains(where: holdsKeysOrMasks) }) { throw EditError.invalid(KeyerModel.needsUpgradeMessage) }
    for item in project.root.items { try visit(item) }
  }
  static func bound(_ v: Double, _ range: ClosedRange<Double>) throws {
    guard v.isFinite, range.contains(v) else { throw EditError.invalid("out_of_bounds") }
  }
  static func key(_ key: [Double]?) throws {
    guard let key else { return }
    guard key.count == 2, key.allSatisfy(\.isFinite) else { throw EditError.invalid("out_of_bounds") }
    guard hypot(key[0], key[1]) >= 0.05 else { throw EditError.invalid("key_too_neutral") }
  }
  public static func validate(_ p: KeyerParams) throws {
    try key(p.key)
    if let extra = p.extraKeys {
      guard extra.count <= KeyerParams.extraKeyLimit else { throw EditError.invalid("Too many added greens (\(KeyerParams.extraKeyLimit) at most)") }
      for k in extra { try key(k) }
    }
    try bound(p.tolerance, 0...100); try bound(p.softness, 0.01...200)
    try bound(p.spillLevel, 0...100); try bound(p.mix, 0...100); try bound(p.lumaFloor, 1e-4...0.1)
    for v in [p.chromaSmoothing, p.soften, p.fillHoles, p.edgeDistance] { try bound(v, 0...Double.greatestFiniteMagnitude) }
    guard p.shrinkExpand.isFinite else { throw EditError.invalid("out_of_bounds") }
  }
  static func points(_ p: [BezierPoint]) throws {
    guard (3...64).contains(p.count) else { throw EditError.invalid("out_of_bounds: path point count") }
    for i in p.indices {
      let a = p[i], b = p[(i+1) % p.count]
      guard [a.x,a.y,a.inX,a.inY,a.outX,a.outY].allSatisfy(\.isFinite), a.x != b.x || a.y != b.y else {
        throw EditError.invalid("out_of_bounds: path points")
      }
    }
  }
  static func times(_ keys: [Keyframe]) throws {
    guard (1...10000).contains(keys.count) else { throw EditError.invalid("out_of_bounds: key count") }
    for i in keys.indices {
      let k = keys[i]
      guard abs(MotionTime.seconds(k.time, minus: .zero)) <= 86400, k.value.isFinite,
        k.inSlope.map(\.isFinite) ?? true, k.outSlope.map(\.isFinite) ?? true,
        i == 0 || keys[i-1].time < k.time else { throw EditError.invalid("out_of_bounds: mask keys") }
    }
  }
  public static func validate(_ set: MaskSet?, payload: EffectPayload) throws {
    guard let set else { return }
    if case .look = payload { throw EditError.invalid("mask_on_look") }
    guard set.masks.count <= 16, Set(set.masks.map(\.id)).count == set.masks.count else { throw EditError.invalid("out_of_bounds: mask count or duplicate id") }
    for mask in set.masks {
      try bound(mask.feather, 0...Double.greatestFiniteMagnitude)
      switch mask.shape {
      case .rectangle(let r), .ellipse(let r):
        guard [r.cx,r.cy,r.halfWidth,r.halfHeight,r.rotation].allSatisfy(\.isFinite), r.halfWidth > 0, r.halfHeight > 0 else { throw EditError.invalid("out_of_bounds") }
        try bound(r.rotation, -3600...3600)
        guard mask.shapeKeys.isEmpty else { throw EditError.invalid("bad_path: shape keys require a path") }
      case .path(let p):
        try points(p)
        guard mask.shapeKeys.count <= 10000 else { throw EditError.invalid("out_of_bounds: shape key count") }
        for i in mask.shapeKeys.indices {
          let k = mask.shapeKeys[i]
          guard k.points.count == p.count, abs(MotionTime.seconds(k.time, minus: .zero)) <= 86400,
            i == 0 || mask.shapeKeys[i-1].time < k.time else { throw EditError.invalid("out_of_bounds: shape keys") }
          try points(k.points)
        }
      case .face(let p):
        try FaceValidation.mask(p)
        guard mask.tracks.isEmpty,mask.shapeKeys.isEmpty else { throw EditError.invalid("face_mask_not_animated") }
      case .color(let p):
        try key(p.key); try bound(p.tolerance, 0...100); try bound(p.softness, 0.01...200)
        guard mask.tracks.isEmpty, mask.shapeKeys.isEmpty else { throw EditError.invalid("bad_path: color mask tracks") }
      }
      guard Set(mask.tracks.map(\.path)).count == mask.tracks.count else { throw EditError.invalid("bad_path: duplicate mask track") }
      for track in mask.tracks {
        guard MaskEdits.paths(mask).contains(track.path) else { throw EditError.invalid("bad_path: mask track") }
        try times(track.keys)
        for k in track.keys {
          if track.path == "rotation" { try bound(k.value, -3600...3600) }
          if ["half_width", "half_height"].contains(track.path), k.value <= 0 { throw EditError.invalid("out_of_bounds") }
          if track.path == "feather", k.value < 0 { throw EditError.invalid("out_of_bounds") }
        }
      }
    }
  }
  /// Only a relative rounding excess of <= 1e-9 is snapped. Position callers pass the OFFSET.
  static func snap(_ v: Double, _ r: ClosedRange<Double>) throws -> Double {
    guard v.isFinite else { throw EditError.invalid("out_of_bounds") }
    if r.contains(v) { return v }
    let end = v < r.lowerBound ? r.lowerBound : r.upperBound
    guard end != 0, abs(v-end) / abs(end) <= 1e-9 else { throw EditError.invalid("out_of_bounds") }
    return end
  }
  public static func normalized(_ effect: Effect, plane: CGSize, bounds: KeyerValidationBounds? = nil) throws -> Effect {
    var effect = effect
    // When source bounds are supplied the fitted/render plane is never read.
    let w = bounds == nil ? Double(plane.width) : 0, h = bounds == nil ? Double(plane.height) : 0
    let p = bounds?.keyerLimit ?? max(w,h), limit = bounds?.sizeLimit ?? 8*p
    func position(_ v: Double, _ center: Double, axis: String) throws -> Double {
      if let bounds { return try snap(v,axis == "x" ? bounds.positionX : bounds.positionY) }
      return center + (try snap(v-center, -limit...limit))
    }
    func point(_ a: BezierPoint) throws -> BezierPoint {
      try BezierPoint(x: position(a.x,w/2,axis:"x"), y: position(a.y,h/2,axis:"y"), inX: snap(a.inX,-limit...limit),
        inY: snap(a.inY,-limit...limit), outX: snap(a.outX,-limit...limit), outY: snap(a.outY,-limit...limit))
    }
    func rect(_ a: MaskRect) throws -> MaskRect {
      guard a.halfWidth > 0, a.halfHeight > 0 else { throw EditError.invalid("out_of_bounds") }
      return try MaskRect(cx: position(a.cx,w/2,axis:"x"), cy: position(a.cy,h/2,axis:"y"),
        halfWidth: snap(a.halfWidth,0...limit), halfHeight: snap(a.halfHeight,0...limit), rotation: a.rotation)
    }
    if case .keyer(var k) = effect.payload {
      k.chromaSmoothing = try snap(k.chromaSmoothing,0...p); k.soften = try snap(k.soften,0...p)
      k.fillHoles = try snap(k.fillHoles,0...p); k.edgeDistance = try snap(k.edgeDistance,0...p)
      k.shrinkExpand = try snap(k.shrinkExpand,-p...p); effect.payload = .keyer(k)
    }
    if var set = effect.masks {
      for i in set.masks.indices {
        var m = set.masks[i]
        m.feather = try snap(m.feather,0...limit)
        switch m.shape {
        case .rectangle(let r): m.shape = .rectangle(try rect(r))
        case .ellipse(let r): m.shape = .ellipse(try rect(r))
        case .path(let points): m.shape = .path(try points.map(point))
        case .face(let p): m.shape = .face(try FaceValidation.normalized(p,plane:plane,bounds:bounds))
        case .color: break
        }
        for t in m.tracks.indices {
          for k in m.tracks[t].keys.indices {
            let path = m.tracks[t].path, v = m.tracks[t].keys[k].value
            switch path {
            case "cx": m.tracks[t].keys[k].value = try position(v,w/2,axis:"x")
            case "cy": m.tracks[t].keys[k].value = try position(v,h/2,axis:"y")
            case "half_width", "half_height", "feather": m.tracks[t].keys[k].value = try snap(v,0...limit)
            default: break
            }
          }
        }
        for k in m.shapeKeys.indices { m.shapeKeys[k].points = try m.shapeKeys[k].points.map(point) }
        m.tracks.sort { $0.path < $1.path }; set.masks[i] = m
      }
      effect.masks = set
    }
    try effect.validate()
    return effect
  }
  static func normalizeDecoded(_ project: inout Project) throws {
    let baseline = project
    func visit(_ item: inout TimelineItem) throws {
      if item.effects.contains(where: holdsKeysOrMasks) {
        let bounds = KeyerEdits.validationBounds(item: item, project: baseline)
        item.effects = try item.effects.map { try normalized($0, plane: .zero, bounds: bounds) }
      }
      switch item.content {
      case .compound(var s): for i in s.items.indices { try visit(&s.items[i]) }; item.content = .compound(s)
      case .storyline(var s): for i in s.items.indices { try visit(&s.items[i]) }; item.content = .storyline(s)
      default: break
      }
      for i in item.connected.indices { try visit(&item.connected[i].item) }
    }
    for i in project.root.items.indices { try visit(&project.root.items[i]) }
  }
}

public enum KeyerEdits {
  nonisolated(unsafe) public static var headerReadsForChecks = 0
  public static func validationBounds(item: TimelineItem, project: Project) -> KeyerValidationBounds {
    headerReadsForChecks += 1
    if case .asset(let clip)=item.content,let asset=project.assets.first(where: { $0.id == clip.assetID }) {
      let w=Double(asset.width),h=Double(asset.height),p=max(w,h),limit=8*p
      // Still dimensions are stored before EXIF orientation; video dimensions are upright.
      if asset.kind == .stillImage {
        let position=(min(w,h)/2-limit)...(max(w,h)/2+limit)
        return KeyerValidationBounds(positionX:position,positionY:position,sizeLimit:limit,keyerLimit:p)
      }
      return KeyerValidationBounds(positionX:(w/2-limit)...(w/2+limit),positionY:(h/2-limit)...(h/2+limit),sizeLimit:limit,keyerLimit:p)
    }
    let size=MotionModel.canvas(project.settings),w=Double(size.width),h=Double(size.height),p=max(w,h),limit=8*p
    return KeyerValidationBounds(positionX:(w/2-limit)...(w/2+limit),positionY:(h/2-limit)...(h/2+limit),sizeLimit:limit,keyerLimit:p)
  }
  public static func plane(item: TimelineItem, project: Project) -> CGSize {
    let canvas = MotionModel.canvas(project.settings)
    guard case .asset(let clip) = item.content, let asset = project.assets.first(where: { $0.id == clip.assetID }) else { return canvas }
    if asset.kind == .stillImage, MediaImporter.displaySize(of: asset) == nil {
      return MotionModel.boundsPicture(item, canvas: canvas, assets: MotionModel.lookup(project.assets))
    }
    let size = MotionModel.uprightSize(asset)
    return CGSize(width: size.width, height: size.height)
  }
  public static func validate(item: TimelineItem, project: Project) throws {
    for effect in item.effects {
      if KeyerValidation.holdsKeysOrMasks(effect) {
        try KeyerValidation.requireEditableFormat(project)
        _ = try KeyerValidation.normalized(effect, plane: .zero, bounds: validationBounds(item:item,project:project))
      }
    }
  }
  public static func validateLooks(_ project: Project) throws {
    for look in project.looks {
      for effect in look.effects {
        if KeyerValidation.holdsKeysOrMasks(effect) { try KeyerValidation.requireEditableFormat(project) }
        switch effect.payload { case .keyer, .matte: throw EditError.invalid("keyer_in_look"); default: break }
      }
    }
  }
  public static func addKeyer(intent: KeySampleIntent, project: Project, keys: [UUID: [Double]?]) throws -> EditOperation {
    try KeyerValidation.requireEditableFormat(project)
    guard intent.purpose == .add, intent.effectID == nil else { throw EditError.invalid("bad_intent") }
    let seq = try Editor.current(project), effectID = UUID()
    var operations: [EditOperation] = []
    for id in intent.items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item = TimelineAccess.item(id, in: seq) else { throw EditError.invalid("unknown_item") }
      guard item.hasVideo(in: project) else { continue }
      var p = KeyerParams(); p.key = keys[id] ?? nil
      var effect = Effect(id: effectID, name: ColorEdits.nextName(kind: "keyer", in: item), payload: .keyer(p))
      for path in intent.overrides.keys.sorted() { effect = try EffectPath.set(effect, path: path, value: intent.overrides[path]!) }
      effect = try KeyerValidation.normalized(effect, plane: plane(item: item, project: project))
      operations.append(.addEffect([id], effect, at: intent.placement ?? ColorEdits.defaultPlacement(for: "keyer", effects: item.effects)))
    }
    return .named(intent.undoName ?? "Add Keyer", .batch(operations))
  }
  public static func setKey(items: Set<UUID>, effectID: UUID, project: Project, keys: [UUID: [Double]?], picked: Bool, undoName: String? = nil) throws -> EditOperation {
    try KeyerValidation.requireEditableFormat(project)
    let seq = try Editor.current(project)
    var operations: [EditOperation] = []
    for id in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item = TimelineAccess.item(id,in:seq), var effect = item.effects.first(where: { $0.id == effectID }), case .keyer(var p) = effect.payload else { throw EditError.invalid("not_keyer") }
      p.key = keys[id] ?? nil; p.keyPicked = picked; effect.payload = .keyer(p)
      let masks = effect.masks
      effect = try KeyerValidation.normalized(effect, plane: plane(item: item, project: project))
      effect.masks = masks
      operations.append(.setEffect([id], effectID: effectID, effect))
    }
    return .named(undoName ?? "Sample Keyer", .batch(operations))
  }
  /// 12/11: adds the greens learned from one dragged box to a keyer (one undo step), keeping the main key and every
  /// earlier box.
  public static func addSamples(items: Set<UUID>, effectID: UUID, project: Project, keys: [UUID: [[Double]]], undoName: String? = nil) throws -> EditOperation {
    try KeyerValidation.requireEditableFormat(project)
    let seq = try Editor.current(project)
    var operations: [EditOperation] = []
    for id in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item = TimelineAccess.item(id,in:seq), var effect = item.effects.first(where: { $0.id == effectID }), case .keyer(var p) = effect.payload else { throw EditError.invalid("not_keyer") }
      guard p.key != nil else { throw ColorCommandError("no_key","Pick the main green first, then drag over the darker greens") }
      let added = keys[id] ?? []
      guard !added.isEmpty else { continue }
      let all = (p.extraKeys ?? []) + added
      guard all.count <= KeyerParams.extraKeyLimit else { throw ColorCommandError("too_many","That's the most greens one keyer can hold. Undo a box or raise Tolerance instead.") }
      p.extraKeys = all; effect.payload = .keyer(p)
      let masks = effect.masks
      effect = try KeyerValidation.normalized(effect, plane: plane(item: item, project: project))
      effect.masks = masks
      operations.append(.setEffect([id], effectID: effectID, effect))
    }
    guard !operations.isEmpty else { throw ColorCommandError("no_green","No green inside that box") }
    return .named(undoName ?? "Add Green Sample", .batch(operations))
  }
  public static func defaultShape(kind: String, item: TimelineItem, project: Project) throws -> MaskShape {
    let size = plane(item: item, project: project)
    let rect = MaskRect(cx: size.width/2, cy: size.height/2, halfWidth: 0.30*size.width, halfHeight: 0.45*size.height)
    switch kind { case "rectangle": return .rectangle(rect); case "ellipse": return .ellipse(rect); default: throw EditError.invalid("needs_points") }
  }
  /// A new matte shape's feather: 1 % of this item's plane height.
  static func defaultFeather(item: TimelineItem, project: Project) -> Double { (plane(item: item, project: project).height/100).rounded() }
  /// PERSON-MATTE S6: a matte whose ONLY mask is still exactly `addMatte`'s default rectangle or ellipse (default geometry and
  /// feather, enabled, Add, no Invert, no keys, Inside). Adding a face mask REPLACES that shape; any other matte keeps it.
  public static func isUntouchedDefaultMatte(_ effect: Effect, item: TimelineItem, project: Project) -> Bool {
    guard case .matte = effect.payload, let set = effect.masks, set.side == .inside, set.masks.count == 1, let mask = set.masks.first else { return false }
    return ["rectangle", "ellipse"].contains { kind in
      guard let shape = try? defaultShape(kind: kind, item: item, project: project) else { return false }
      var fresh = Effect(id: effect.id, name: effect.name, payload: effect.payload)
      fresh.masks = MaskSet(masks: [EffectMask(id: mask.id, name: mask.name, shape: shape, feather: defaultFeather(item: item, project: project))])
      return (try? KeyerValidation.normalized(fresh, plane: plane(item: item, project: project)))?.masks?.masks.first == mask
    }
  }
  public static func addMatte(items: Set<UUID>, project: Project, shape: MaskShape) throws -> EditOperation {
    try MaskMediaValidation.requireOnline(items:items,project:project)
    return try addMatte(items: items, project: project, shapeForItem: { _, _ in shape })
  }
  /// Rectangle/ellipse defaults are resolved in EACH target's own plane.
  public static func addMatte(items: Set<UUID>, project: Project, shape: String) throws -> EditOperation {
    try MaskMediaValidation.requireOnline(items:items,project:project)
    return try addMatte(items: items, project: project, shapeForItem: { item, project in
      try defaultShape(kind: shape, item: item, project: project)
    })
  }
  /// One of the model's whole-frame masks (Person, Foreground, Background, Clothes, All Skin) as a new cut-out. These need
  /// no detected face; the seed records the playhead's frame, or the clip's first one when the playhead is elsewhere.
  public static func addRegionMatte(items: Set<UUID>, project: Project, region: FaceRegionKind, playhead: Time) throws -> EditOperation {
    guard region.modelOnly else { throw EditError.invalid("bad_path") }
    let seq = try Editor.current(project)
    let op = try addMatte(items: items, project: project, name: region.title + " Mask", feather: 0, shapeForItem: { item, project in
      let footage = try FaceEdits.requireFootage(item, project: project)
      guard let placement = MotionTime.placement(of: item.id, in: seq),
        let time = placement.content(at: placement.contains(playhead) ? playhead : placement.visibleStart) else { throw EditError.invalid("unknown_item") }
      let target = FaceTarget(media: .of(footage), seeds: [.init(time: time, box: [0, 0, Double(footage.width), Double(footage.height)])])
      try FaceValidation.target(target)
      return .face(try FaceValidation.normalized(FaceMaskParams(region: region, target: target), plane: plane(item: item, project: project)))
    })
    var trial = try Editor(project); try trial.apply(op)
    return op
  }
  private static func addMatte(items: Set<UUID>, project: Project, name: String? = nil, feather: Double? = nil, shapeForItem: (TimelineItem, Project) throws -> MaskShape) throws -> EditOperation {
    try MaskMediaValidation.requireOnline(items:items,project:project)
    try KeyerValidation.requireEditableFormat(project)
    let seq = try Editor.current(project), effectID = UUID(), maskID = UUID()
    var operations: [EditOperation] = []
    for id in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item = TimelineAccess.item(id,in:seq), item.hasVideo(in:project) else { continue }
      let shape = try shapeForItem(item, project)
      let title = name ?? MaskEdits.title(shape)
      var n = 1
      while item.effects.contains(where: { $0.name == "\(title) \(n)" }) { n += 1 }
      let mask = EffectMask(id: maskID, name: "\(title) 1", shape: shape, feather: feather ?? defaultFeather(item: item, project: project))
      var effect = Effect(id: effectID, name: "\(title) \(n)", payload: .matte(MatteParams()))
      effect.masks = MaskSet(masks: [mask])
      effect = try KeyerValidation.normalized(effect, plane: plane(item: item, project: project))
      operations.append(.addEffect([id],effect,at:.bottom))
    }
    return .named("Add Mask", .batch(operations))
  }
}

public enum MaskEdits {
  public static func title(_ shape: MaskShape) -> String { if case .path = shape { return "Draw Mask" }; return "Shape Mask" }
  public static func paths(_ mask: EffectMask) -> [String] {
    switch mask.shape { case .rectangle, .ellipse: return ["cx","cy","half_width","half_height","rotation","feather"]; case .path: return ["feather"]; case .face: return ["shrink_expand","erode","blur"]; case .color: return [] }
  }
  public static func get(_ mask: EffectMask, path: String) throws -> Double {
    if case .face(let p)=mask.shape { switch path { case "shrink_expand":return p.shrinkExpand;case "erode":return p.erode;case "blur":return p.blur;default:throw EditError.invalid("bad_path") } }
    if path == "feather", paths(mask).contains(path) { return mask.feather }
    guard case .rectangle(let r) = mask.shape else {
      if case .ellipse(let r) = mask.shape { return try getRect(r,path:path) }
      throw EditError.invalid("bad_path")
    }
    return try getRect(r,path:path)
  }
  private static func getRect(_ r: MaskRect, path: String) throws -> Double {
    switch path { case "cx": return r.cx; case "cy": return r.cy; case "half_width": return r.halfWidth; case "half_height": return r.halfHeight; case "rotation": return r.rotation; default: throw EditError.invalid("bad_path") }
  }
  public static func setStatic(_ mask: inout EffectMask, path: String, value: Double) throws {
    guard paths(mask).contains(path) else { throw EditError.invalid("bad_path") }
    if path == "feather" { mask.feather = value; return }
    func set(_ r: inout MaskRect) {
      switch path { case "cx": r.cx=value; case "cy": r.cy=value; case "half_width": r.halfWidth=value; case "half_height": r.halfHeight=value; case "rotation": r.rotation=value; default: break }
    }
    switch mask.shape { case .rectangle(var r): set(&r); mask.shape = .rectangle(r); case .ellipse(var r): set(&r); mask.shape = .ellipse(r);
    case .face(var p):switch path { case "shrink_expand":p.shrinkExpand=value;case "erode":p.erode=value;case "blur":p.blur=value;default:throw EditError.invalid("bad_path") };mask.shape = .face(p)
    default: break }
  }
  public static func nextMaskName(shape: MaskShape, in effect: Effect) -> String {
    let title = title(shape)
    var n = 1
    while effect.masks?.masks.contains(where: { $0.name == "\(title) \(n)" }) == true { n += 1 }
    return "\(title) \(n)"
  }
  public static func add(items: Set<UUID>, effectID: UUID, mask: EffectMask, project: Project) throws -> EditOperation {
    if case .face = mask.shape { throw EditError.invalid("use add_mask {shape: face}") }
    try MaskMediaValidation.requireOnline(items:items,project:project)
    try KeyerValidation.requireEditableFormat(project)
    let seq = try Editor.current(project)
    for id in items {
      guard let item = TimelineAccess.item(id,in:seq), item.hasVideo(in: project), let row = item.effects.firstIndex(where: { $0.id == effectID }) else { continue }
      if item.effects[row].masks?.masks.contains(where: { $0.id == mask.id }) == true { continue }
      if ColorDomains.topLevelDomain(row: row,in:item.effects,profile:item.effectiveInputProfile(in:project),looks:project.looks) == .conversion { throw EditError.invalid("mask_on_conversion") }
      var effect = item.effects[row], set = effect.masks ?? MaskSet()
      if !set.masks.contains(where: { $0.id == mask.id }) { set.masks.append(mask) }
      effect.masks=set; _ = try KeyerValidation.normalized(effect,plane:KeyerEdits.plane(item:item,project:project))
    }
    return .named("Add Mask", .addMask(items,effectID:effectID,mask))
  }
  public static func addMask(items: Set<UUID>, effectID: UUID, shape: MaskShape, project: Project) throws -> EditOperation {
    if case .face = shape { throw EditError.invalid("use add_mask {shape: face}") }
    try MaskMediaValidation.requireOnline(items:items,project:project)
    try KeyerValidation.requireEditableFormat(project)
    let seq = try Editor.current(project)
    guard let item = items.sorted(by: { $0.uuidString < $1.uuidString }).compactMap({ TimelineAccess.item($0,in:seq) }).first,
      let effect = item.effects.first(where: { $0.id == effectID }) else { throw EditError.invalid("unknown_effect") }
    let mask = EffectMask(name: nextMaskName(shape: shape,in:effect),shape:shape,feather:(KeyerEdits.plane(item:item,project:project).height/100).rounded())
    return try add(items:items,effectID:effectID,mask:mask,project:project)
  }
  public static func addMask(items: Set<UUID>, effectID: UUID, shape: String, project: Project) throws -> EditOperation {
    if shape == "face" { throw EditError.invalid("use add_mask {shape: face}") }
    try MaskMediaValidation.requireOnline(items:items,project:project)
    try KeyerValidation.requireEditableFormat(project)
    let seq = try Editor.current(project), maskID = UUID()
    var operations: [EditOperation] = []
    for id in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item = TimelineAccess.item(id, in: seq), item.hasVideo(in: project),
        let effect = item.effects.first(where: { $0.id == effectID }) else { continue }
      let geometry = try KeyerEdits.defaultShape(kind: shape, item: item, project: project)
      let mask = EffectMask(id: maskID, name: nextMaskName(shape: geometry, in: effect), shape: geometry,
        feather: (KeyerEdits.plane(item: item, project: project).height/100).rounded())
      operations.append(try add(items: [id], effectID: effectID, mask: mask, project: project))
    }
    return .named("Add Mask", .batch(operations))
  }
  private static func checked(_ operation: EditOperation, project: Project) throws -> EditOperation {
    var trial = try Editor(project)
    try trial.apply(operation)
    return operation
  }
  public static func setValue(path: String, value: Double, items: Set<UUID>, effectID: UUID, maskID: UUID, project: Project, playhead: Time) throws -> EditOperation {
    try MaskMediaValidation.requireOnline(items:items,project:project)
    try KeyerValidation.requireEditableFormat(project)
    return try checked(.named("Change Mask", .setMaskValue(items,effectID:effectID,maskID:maskID,path:path,value:value,at:playhead)), project: project)
  }
  public static func toggleKeyframe(path: String, items: Set<UUID>, effectID: UUID, maskID: UUID, project: Project, playhead: Time) throws -> EditOperation {
    try MaskMediaValidation.requireOnline(items:items,project:project)
    try KeyerValidation.requireEditableFormat(project)
    let seq = try Editor.current(project)
    var operations: [EditOperation] = []
    for id in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item = TimelineAccess.item(id,in:seq), item.hasVideo(in: project), let mask = item.effects.first(where: { $0.id == effectID })?.masks?.masks.first(where: { $0.id == maskID }) else { continue }
      guard let tau = MotionTime.contentTime(of:id,at:playhead,in:seq) else { throw EditError.invalid("time_outside_item") }
      if path == "points" {
        guard case .path = mask.shape else { throw EditError.invalid("bad_path") }
        var changed = mask
        let keys = mask.shapeKeys.map { Keyframe(time: $0.time, value: 0) }
        if let i = MotionEdits.nearestKey(keys, to: tau, rate: project.settings.frameRate) {
          let removed = changed.shapeKeys.remove(at: i)
          if changed.shapeKeys.isEmpty { changed.shape = .path(removed.points) }
        } else {
          guard case .path(let points) = MaskEval.mask(mask, at: tau).shape else { throw EditError.invalid("bad_path") }
          changed.shapeKeys.append(ShapeKey(time: tau, points: points))
          changed.shapeKeys.sort { $0.time < $1.time }
        }
        operations.append(.setMask([id], effectID: effectID, maskID: maskID, changed))
        continue
      }
      let exists = mask.tracks.first(where: { $0.path == path }).flatMap { MotionEdits.nearestKey($0.keys,to:tau,rate:project.settings.frameRate) } != nil
      operations.append(exists ? .removeMaskKeyframe([id],effectID:effectID,maskID:maskID,path:path,at:playhead)
        : .setMaskKeyframe([id],effectID:effectID,maskID:maskID,path:path,at:playhead,value:nil,interp:nil))
    }
    return try checked(.named("Toggle Mask Keyframe", .batch(operations)), project: project)
  }
  public static func previousKey(_ mask: EffectMask, at tau: Time) -> Time? {
    (mask.tracks.flatMap { $0.keys.map(\.time) } + mask.shapeKeys.map(\.time)).filter { $0 < tau }.max()
  }
  public static func nextKey(_ mask: EffectMask, at tau: Time) -> Time? {
    (mask.tracks.flatMap { $0.keys.map(\.time) } + mask.shapeKeys.map(\.time)).filter { $0 > tau }.min()
  }
  public static func clearAnimation(items: Set<UUID>, effectID: UUID, maskID: UUID, project: Project, playhead: Time) throws -> EditOperation {
    try MaskMediaValidation.requireOnline(items:items,project:project)
    try KeyerValidation.requireEditableFormat(project)
    let seq = try Editor.current(project)
    var operations: [EditOperation] = []
    for id in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item = TimelineAccess.item(id,in:seq), item.hasVideo(in: project), let input = item.effects.first(where: { $0.id == effectID })?.masks?.masks.first(where: { $0.id == maskID }) else { continue }
      guard !input.tracks.isEmpty || !input.shapeKeys.isEmpty else { continue }
      guard let tau = MotionTime.contentTime(of:id,at:playhead,in:seq) else { throw EditError.invalid("time_outside_item") }
      var mask = MaskEval.mask(input,at:tau); mask.tracks=[]; mask.shapeKeys=[]
      operations.append(.setMask([id],effectID:effectID,maskID:maskID,mask))
    }
    return try checked(.named("Clear Mask Animation", .batch(operations)), project: project)
  }
  /// KM-04 operation bodies. The caller owns one immutable project snapshot for boundary/time decisions.
  static func apply(_ operation: EditOperation, item: inout TimelineItem, project: Project) throws {
    try KeyerValidation.requireEditableFormat(project)
    let effectID: UUID
    switch operation {
    case .addMask(_,let id,_), .setMask(_,let id,_,_), .setMaskValue(_,let id,_,_,_,_),
      .setMaskPoints(_,let id,_,_,_), .setMaskKeyframe(_,let id,_,_,_,_,_), .removeMaskKeyframe(_,let id,_,_,_),
      .removeMask(_,let id,_), .moveMask(_,let id,_,_), .setMaskSide(_,let id,_): effectID=id
    default: return
    }
    guard let e = item.effects.firstIndex(where: { $0.id == effectID }) else { return }
    var set = item.effects[e].masks ?? MaskSet()
    let seq = try Editor.current(project), rate = project.settings.frameRate
    func tau(_ at: Time) throws -> Time {
      guard let tau = MotionTime.contentTime(of:item.id,at:at,in:seq) else { throw EditError.invalid("time_outside_item") }
      return tau
    }
    func index(_ id: UUID) -> Int? { set.masks.firstIndex { $0.id == id } }
    func upsert(_ keys: inout [Keyframe], at tau: Time, value: Double?, interp: KeyInterp?, evaluated: Double) {
      if let i = MotionEdits.nearestKey(keys,to:tau,rate:rate) {
        if let value { keys[i].value=value }; if let interp { keys[i].interp=interp }
      } else { keys.append(Keyframe(time:tau,value:value ?? evaluated,interp:interp ?? .smooth)); keys.sort { $0.time < $1.time } }
    }
    switch operation {
    case .addMask(_,_,let mask):
      guard index(mask.id) == nil else { return }
      // D3: this guard is only for NEW attachments; later boundary changes retain masks.
      if ColorDomains.topLevelDomain(row:e,in:item.effects,profile:item.effectiveInputProfile(in:project),looks:project.looks) == .conversion { throw EditError.invalid("mask_on_conversion") }
      if index(mask.id) == nil { set.masks.append(mask) }
    case .setMask(_,_,let id,var mask): if let i=index(id) {
      if !set.masks[i].shapeKeys.isEmpty, case .path(let old) = set.masks[i].shape,
        case .path(let new) = mask.shape, old.count != new.count { throw EditError.invalid("mask_points_animated") }
      mask.id=id; set.masks[i]=mask
    }
    case .removeMask(_,_,let id): set.masks.removeAll { $0.id == id }
    case .moveMask(_,_,let id,let target): if let i=index(id) { let mask=set.masks.remove(at:i); set.masks.insert(mask,at:max(0,min(target,set.masks.count))) }
    case .setMaskSide(_,_,let side): set.side=side
    case .setMaskValue(_,_,let id,let path,let value,let at):
      if let i=index(id) {
        guard paths(set.masks[i]).contains(path) else { throw EditError.invalid("bad_path") }
        if let t=set.masks[i].tracks.firstIndex(where: { $0.path == path }) {
          let time=try tau(at)
          upsert(&set.masks[i].tracks[t].keys,at:time,value:value,interp:nil,evaluated:value)
        } else { try setStatic(&set.masks[i],path:path,value:value) }
      }
    case .setMaskKeyframe(_,_,let id,let path,let at,let value,let interp):
      if let i=index(id) {
        guard paths(set.masks[i]).contains(path) else { throw EditError.invalid("bad_path") }
        let time=try tau(at), evaluated=try get(MaskEval.mask(set.masks[i],at:time),path:path)
        var track=set.masks[i].tracks.first(where: { $0.path == path }) ?? MaskKeyTrack(path:path,keys:[])
        upsert(&track.keys,at:time,value:value,interp:interp,evaluated:evaluated)
        set.masks[i].tracks.removeAll { $0.path == path }; set.masks[i].tracks.append(track)
      }
    case .removeMaskKeyframe(_,_,let id,let path,let at):
      if let i=index(id), let t=set.masks[i].tracks.firstIndex(where: { $0.path == path }) {
        let time=try tau(at)
        if let k=MotionEdits.nearestKey(set.masks[i].tracks[t].keys,to:time,rate:rate) {
          let old=set.masks[i].tracks[t].keys.remove(at:k)
          if set.masks[i].tracks[t].keys.isEmpty { set.masks[i].tracks.remove(at:t); try setStatic(&set.masks[i],path:path,value:old.value) }
        }
      }
    case .setMaskPoints(_,_,let id,let points,let at):
      if let i=index(id) {
        guard case .path(let old)=set.masks[i].shape else { throw EditError.invalid("bad_path") }
        if set.masks[i].shapeKeys.isEmpty { set.masks[i].shape = .path(points) }
        else {
          guard old.count == points.count else { throw EditError.invalid("mask_points_animated") }
          let time=try tau(at)
          let keys=set.masks[i].shapeKeys.map { Keyframe(time:$0.time,value:0) }
          if let k=MotionEdits.nearestKey(keys,to:time,rate:rate) { set.masks[i].shapeKeys[k].points=points }
          else { set.masks[i].shapeKeys.append(ShapeKey(time:time,points:points)); set.masks[i].shapeKeys.sort { $0.time < $1.time } }
        }
      }
    default: break
    }
    for i in set.masks.indices { set.masks[i].tracks.sort { $0.path < $1.path } }
    item.effects[e].masks = set.masks.isEmpty ? nil : set
  }
}
