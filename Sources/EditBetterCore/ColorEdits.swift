import Foundation

public enum ColorEdits {
  public static func resolvedIndex(_ placement: EffectPlacement, item: TimelineItem, project: Project) -> Int {
    switch placement { case .top: return 0; case .bottom: return item.effects.count; case .aboveConversion: return item.effects.indices.first { i in
      ColorDomains.boundary([item.effects[i]], profile:item.effectiveInputProfile(in:project), looks:project.looks) != nil
    } ?? item.effects.count; case .index(let i): return max(0,min(item.effects.count,i)) }
  }

  public static func defaultPlacement(for kind: String, effects: [Effect]) -> EffectPlacement {
    if kind == "keyer" || kind == "whiten_teeth" {
      if let i=effects.firstIndex(where: { switch $0.payload { case .customLUT, .conversion: return true; default: return false } }) { return .index(i+1) }
      return .bottom
    }
    // F86: retain second-LUT placement; a first LUT precedes the keyer/matte.
    if kind == "custom_lut" {
      if effects.contains(where: { switch $0.payload { case .customLUT, .conversion: return true; default: return false } }) { return .bottom }
      if let i = effects.firstIndex(where: { switch $0.payload { case .keyer, .matte: return true; default: return false } }) { return .index(i) } // F86-first-LUT
      return .bottom
    }
    guard ["color_wheels", "hue_sat_curves", "color_curves", "heal", "skin_smooth", "match_color"].contains(kind) else { return .bottom }
    if let i = effects.firstIndex(where: {
      switch $0.payload { case .customLUT, .conversion, .keyer, .matte: return true; default: return false } // F84-colour-boundary
    }) { return .index(i) }
    return .bottom
  }
  public static func defaultPayload(kind: String) throws -> EffectPayload {
    switch kind {
    case "keyer": return .keyer(KeyerParams())
    case "heal", "skin_smooth", "match_color", "whiten_teeth": throw EditError.invalid("needs a face; use FaceEdits")
    case "matte": throw EditError.invalid("needs a shape; use KeyerEdits.addMatte")
    case "color_wheels": return .colorWheels(WheelsParams())
    case "hue_sat_curves": return .hueSatCurves(HueSatParams())
    case "color_curves": return .colorCurves(CurvesParams())
    case "conversion": return .conversion(.ebExactV1)
    case "core_image": return .coreImage(filter: "", parameters: [:])
    default: throw EditError.invalid("A LUT or Look reference is required for \(kind)")
    }
  }
  public static func nextName(kind: String, in item: TimelineItem, firstMask: MaskShape? = nil) -> String {
    let title: String
    switch kind { case "whiten_teeth":title="Whiten Teeth";case "heal":title="Blemish Fix";case "skin_smooth":title="Skin Smoothing";case "match_color":title="Match Color";case "keyer": title="Keyer"; case "matte": title=firstMask.map(MaskEdits.title) ?? "Shape Mask"; case "color_wheels": title="Color Wheels"; case "hue_sat_curves": title="Hue/Saturation Curves"; case "color_curves": title="Color Curves"; case "custom_lut": title="Custom LUT"; case "conversion": title="Edit Better Conversion"; case "look": title="Look"; default: title="Effect" }
    var n = 1
    while item.effects.contains(where: { $0.name == "\(title) \(n)" }) { n += 1 }
    return "\(title) \(n)"
  }
  public static func add(kind: String, items: Set<UUID>, project: Project, at: EffectPlacement? = nil) throws -> (EditOperation, effectID: UUID) {
    try add(payload: defaultPayload(kind:kind), items:items, project:project, at:at)
  }
  public static func add(payload: EffectPayload, items: Set<UUID>, project: Project, at: EffectPlacement? = nil) throws -> (EditOperation, effectID: UUID) {
    switch payload { case .keyer, .matte: try KeyerValidation.requireEditableFormat(project); default: break }
    let sequence = try Editor.current(project)
    let id = UUID()
    var operations: [EditOperation] = []
    for itemID in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item = TimelineAccess.item(itemID, in: sequence), item.hasVideo(in: project) else { continue }
      let effect = Effect(id: id, name: nextName(kind: payload.kind, in: item), payload: payload)
      try effect.validate()
      operations.append(.addEffect([itemID], effect, at: at ?? defaultPlacement(for:payload.kind, effects:item.effects)))
    }
    return (.batch(operations), id)
  }
  public static func setParam(items: Set<UUID>, effectID: UUID, path: String, value: ParamValue) -> EditOperation { .setEffectParam(items, effectID:effectID, path:path, value:value) }
  public static func replaceLUT(items: Set<UUID>, effectID: UUID, reference: LUTReference, project: Project) throws -> EditOperation {
    try reference.validate()
    let sequence = try Editor.current(project)
    var operations: [EditOperation] = []
    for id in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard var effect = TimelineAccess.item(id, in: sequence)?.effects.first(where: { $0.id == effectID }) else { continue }
      guard case .customLUT = effect.payload else { throw EditError.invalid("LUT replacement requires a Custom LUT effect") }
      effect.payload = .customLUT(reference)
      operations.append(.setEffect([id], effectID: effectID, effect))
    }
    return operations.count == 1 ? operations[0] : .batch(operations)
  }
  /// Preflight before the Editor publishes any history/project changes.
  static func validateLUTInputs(_ operation: EditOperation, project: Project) throws {
    func visit(_ item: TimelineItem) throws {
      if item.hasVideo(in: project) {
        let changed: Effect?
        switch operation {
        case .addEffect(let ids, let effect, _): changed = ids.contains(item.id) ? effect : nil
        case .setEffect(let ids, let effectID, let effect):
          changed = ids.contains(item.id) && item.effects.contains(where: { $0.id == effectID }) ? effect : nil
        case .setEffectParam(let ids, let effectID, let path, let value):
          if ids.contains(item.id), let old = item.effects.first(where: { $0.id == effectID }) {
            changed = try EffectPath.set(old, path: path, value: value)
          } else { changed = nil }
        default: changed = nil
        }
        if let effect = changed, case .customLUT(let reference) = effect.payload {
          try reference.validate()
          guard !effect.enabled || !reference.enabled || reference.accepts(item.effectiveInputProfile(in: project)) else {
            throw EditError.invalid("Confirm the LUT input mismatch before applying")
          }
        }
      }
      switch item.content {
      case .compound(let sequence), .storyline(let sequence): for child in sequence.items { try visit(child) }
      default: break
      }
      for child in item.connected { try visit(child.item) }
    }
    for item in project.root.items { try visit(item) }
  }
  public static func move(items: Set<UUID>, effectID: UUID, toIndex: Int) -> EditOperation { .moveEffect(items, effectID:effectID, toIndex:toIndex) }
  public static func remove(items: Set<UUID>, effectID: UUID) -> EditOperation { .removeEffect(items, effectID:effectID) }
  public static func rename(items: Set<UUID>, effectID: UUID, name: String) -> EditOperation { setParam(items:items,effectID:effectID,path:"name",value:.string(name)) }
  public static func reset(items: Set<UUID>, effectID: UUID, project: Project) throws -> EditOperation {
    let seq = try Editor.current(project)
    var operations: [EditOperation] = []
    for id in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let effect = TimelineAccess.item(id,in:seq)?.effects.first(where: { $0.id == effectID }) else { continue }
      var reset = effect
      if case .customLUT(var ref) = effect.payload { ref.mix=100; ref.enabled=true; reset.payload = .customLUT(ref) }
      else if case .coreImage(let filter, _) = effect.payload { reset.payload = .coreImage(filter:filter, parameters:[:]) }
      else if case .keyer(let p) = effect.payload { var k = KeyerParams(); k.key=p.key; k.keyPicked=p.keyPicked; reset.payload = .keyer(k) }
      else if case .matte = effect.payload { reset.payload = .matte(MatteParams()) }
      else if case .heal(var p) = effect.payload { p.strength=100;p.mix=100;reset.payload = .heal(p) }
      else if case .whitenTeeth(var p) = effect.payload {p.mix=1;reset.payload = .whitenTeeth(p)}
      else if case .skinSmooth(var p) = effect.payload { p.amount=40;p.detail=0.8;p.edge=2;p.mix=100;reset.payload = .skinSmooth(p) }
      else if case .matchColor(var p) = effect.payload { p.light=100;p.color=100;p.mix=100;reset.payload = .matchColor(p) }
      else if case .look = effect.payload {} else { reset.payload = try defaultPayload(kind:effect.payload.kind) }
      reset.enabled=true
      operations.append(.setEffect([id],effectID:effectID,reset))
    }
    return .batch(operations)
  }
  static func apply(_ op: EditOperation, to project: inout Project) throws {
    if case .setInputProfileOverride(let ids, let profile) = op {
      for i in project.assets.indices where ids.contains(project.assets[i].id) { project.assets[i].inputProfileOverride=profile }
      return
    }
    if case .addLooks(let looks) = op {
      for look in looks {
        if let old = project.looks.first(where: { $0.id == look.id }) {
          guard old == look else { throw EditError.invalid("Look id collision") }
        } else { project.looks.append(look) }
      }
      return
    }
    let baseline = project
    func visit(_ item: inout TimelineItem) throws {
      let ids: Set<UUID>
      switch op {
      case .addEffect(let v, _, _), .setEffectParam(let v, _, _, _), .setEffect(let v, _, _), .moveEffect(let v, _, _), .removeEffect(let v, _): ids=v
      case .addMask(let v,_,_), .setMask(let v,_,_,_), .setMaskValue(let v,_,_,_,_,_), .setMaskPoints(let v,_,_,_,_),
        .setMaskKeyframe(let v,_,_,_,_,_,_), .removeMaskKeyframe(let v,_,_,_,_), .removeMask(let v,_,_), .moveMask(let v,_,_,_), .setMaskSide(let v,_,_): ids=v
      case .addHealSpot(let v,_,_),.setHealSpot(let v,_,_,_,_,_,_),.addSpotCorrection(let v,_,_,_),.removeSpotCorrection(let v,_,_,_),.removeHealSpot(let v,_,_),.addFaceSeed(let v,_,_,_),.setFaceTarget(let v,_,_,_),.setMatchColor(let v,_,_):ids=v
      default: return
      }
      if ids.contains(item.id), item.hasVideo(in:baseline) {
        let old = item.effects
        switch op {
        case .addEffect(_, let effect, let placement):
          guard !item.effects.contains(where: { $0.id == effect.id }) else { break }
          if case .matte = effect.payload, effect.masks?.masks.isEmpty ?? true { throw EditError.invalid("matte_needs_mask") }
          let index=resolvedIndex(placement,item:item,project:baseline)
          item.effects.insert(effect, at:index)
        case .setEffectParam(_, let id, let path, let value):
          if let i=item.effects.firstIndex(where: { $0.id == id }) { item.effects[i] = try EffectPath.set(item.effects[i],path:path,value:value) }
        case .setEffect(_, let id, var effect):
          if let i=item.effects.firstIndex(where: { $0.id == id }) { effect.id=id; item.effects[i]=effect }
        case .moveEffect(_, let id, let target):
          if let i=item.effects.firstIndex(where: { $0.id == id }) { let e=item.effects.remove(at:i); item.effects.insert(e,at:max(0,min(item.effects.count,target))) }
        case .removeEffect(_, let id): item.effects.removeAll { $0.id == id }
        case .addMask, .setMask, .setMaskValue, .setMaskPoints, .setMaskKeyframe, .removeMaskKeyframe, .removeMask, .moveMask, .setMaskSide: try MaskEdits.apply(op, item: &item, project: baseline)
        case .addHealSpot, .setHealSpot, .addSpotCorrection, .removeSpotCorrection, .removeHealSpot, .addFaceSeed, .setFaceTarget, .setMatchColor: try FaceEdits.apply(op,item:&item,project:baseline)
        default: break
        }
        if item.effects != old {
          let plane = KeyerEdits.plane(item: item, project: baseline)
          for i in item.effects.indices {
            let previous = old.first { $0.id == item.effects[i].id }
            guard previous != item.effects[i] else { continue }
            var changed = try FaceEdits.normalized(KeyerValidation.normalized(item.effects[i], plane: plane),plane:plane)
            // D3: unrelated list/parameter edits never rewrite an entry's existing masks.
            if previous?.masks == item.effects[i].masks { changed.masks = item.effects[i].masks }
            item.effects[i] = changed
          }
          item.legacyEffectOrder=nil
        }
      }
      switch item.content {
      case .compound(var s): try sequence(&s); item.content = .compound(s)
      case .storyline(var s): try sequence(&s); item.content = .storyline(s)
      default: break
      }
      for i in item.connected.indices { try visit(&item.connected[i].item) }
    }
    func sequence(_ s: inout Sequence) throws { for i in s.items.indices { try visit(&s.items[i]) } }
    try sequence(&project.root)
  }
}
extension EditOperation {
  public var affectsOnlyColor: Bool {
    switch self {
    case .named(_,let op): return op.affectsOnlyColor
    case .batch(let ops): return !ops.isEmpty && ops.allSatisfy(\.affectsOnlyColor)
    default: return isColorOperation
    }
  }
  var isColorOperation: Bool {
    switch self { case .addEffect, .setEffectParam, .setEffect, .moveEffect, .removeEffect, .setInputProfileOverride, .addLooks, .addMask, .setMask, .setMaskValue, .setMaskPoints, .setMaskKeyframe, .removeMaskKeyframe, .removeMask, .moveMask, .setMaskSide, .addHealSpot, .setHealSpot, .addSpotCorrection, .removeSpotCorrection, .removeHealSpot, .addFaceSeed, .setFaceTarget, .setMatchColor: return true; default: return false }
  }
}
