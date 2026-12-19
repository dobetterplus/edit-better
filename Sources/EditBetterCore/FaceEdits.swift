import Foundation
import CoreGraphics

public enum FaceEdits {
  public static func needsFace(_ payload: EffectPayload) -> Bool {
    switch payload { case .heal,.skinSmooth,.whitenTeeth:return true;default:return false }
  }
  public static func isFaceKind(_ payload: EffectPayload) -> Bool {
    switch payload { case .heal,.skinSmooth,.matchColor,.whitenTeeth:return true;default:return false }
  }
  public static func requireFootage(_ item: TimelineItem,project: Project) throws -> Asset {
    guard item.hasVideo(in:project),case .asset(let clip)=item.content,let asset=project.assets.first(where: { $0.id == clip.assetID }),(asset.kind == .videoAudio || asset.kind == .videoOnly) else { throw EditError.invalid("face_needs_footage") }
    return asset
  }
  private static func resolved(_ target: FaceTarget?,item: TimelineItem,project: Project) throws -> FaceTarget {
    let asset=try requireFootage(item,project:project)
    guard let target else { throw EditError.invalid("no_face_at_time") }
    try FaceValidation.target(target)
    guard target.media == .of(asset) else { throw EditError.invalid("other_media") }
    return target
  }
  private static func checked(_ op: EditOperation,project: Project) throws -> EditOperation {
    var trial=try Editor(project);try trial.apply(op);return op
  }
  public static func normalized(_ effect: Effect,plane: CGSize) throws -> Effect {
    var e=effect
    let p=max(Double(plane.width),Double(plane.height)),limit=8*p,w=Double(plane.width),h=Double(plane.height)
    func anchor(_ a: SpotAnchor) throws -> SpotAnchor {
      var a=a
      a.x=w/2 + (try KeyerValidation.snap(a.x-w/2,-limit...limit))
      a.y=h/2 + (try KeyerValidation.snap(a.y-h/2,-limit...limit))
      return a
    }
    try FaceValidation.payload(e.payload)
    switch e.payload {
    case .heal(var heal):
      heal.target=try FaceValidation.normalized(heal.target,plane:plane)
      for i in heal.spots.indices {
        heal.spots[i].reference=try anchor(heal.spots[i].reference)
        heal.spots[i].corrections=try heal.spots[i].corrections.map(anchor)
        heal.spots[i].radius=try KeyerValidation.snap(heal.spots[i].radius,0...p/4)
        heal.spots[i].feather=try KeyerValidation.snap(heal.spots[i].feather,0...p/4)
      };e.payload = .heal(heal)
    case .whitenTeeth(var p):p.target=try FaceValidation.normalized(p.target,plane:plane);e.payload = .whitenTeeth(p)
    case .skinSmooth(var skin):skin.target=try FaceValidation.normalized(skin.target,plane:plane);e.payload = .skinSmooth(skin)
    case .matchColor(var match):
      if let target=match.sourceTarget { match.sourceTarget=try FaceValidation.normalized(target,plane:plane) }
      // The reference's coordinates belong to the reference item, not this item's plane.
      e.payload = .matchColor(match)
    default:break
    }
    return e
  }
  private static func sourceRate(item: TimelineItem,project: Project) -> FrameRate {
    if case .asset(let clip)=item.content { return project.assets.first(where: { $0.id == clip.assetID })?.frameRate ?? project.settings.frameRate }
    return project.settings.frameRate
  }
  public static func target(item: TimelineItem,effectID: UUID,maskID: UUID?) throws -> FaceTarget {
    guard let effect=item.effects.first(where: { $0.id == effectID }) else { throw EditError.invalid("unknown_effect") }
    if let maskID {
      guard let mask=effect.masks?.masks.first(where: { $0.id == maskID }),case .face(let p)=mask.shape else { throw EditError.invalid("unknown_mask") };return p.target
    }
    switch effect.payload { case .heal(let p):return p.target;case .skinSmooth(let p):return p.target;case .whitenTeeth(let p):return p.target;case .matchColor(let p):if let t=p.sourceTarget { return t };throw EditError.invalid("no_face_at_time");default:throw EditError.invalid("bad_path: no face target") }
  }
  public static func validate(item: TimelineItem,project: Project) throws {
    let faceMasks=item.effects.flatMap { $0.masks?.masks ?? [] }.contains { if case .face = $0.shape { return true };return false }
    if faceMasks || item.effects.contains(where: { needsFace($0.payload) }) { _ = try requireFootage(item,project:project) }
    let plane=KeyerEdits.plane(item:item,project:project)
    for effect in item.effects {
      _ = try normalized(effect,plane:plane)
      if case .heal(let heal)=effect.payload {
        for spot in heal.spots {
          let reference=try sourceRate(item:item,project:project).floor(spot.reference.time)
          for correction in spot.corrections { guard try sourceRate(item:item,project:project).floor(correction.time) != reference else { throw EditError.invalid("correction_on_reference") } }
          let frames=try spot.corrections.map { try sourceRate(item:item,project:project).floor($0.time) }
          guard Set(frames).count == frames.count else { throw EditError.invalid("out_of_bounds: duplicate correction frame") }
        }
      }
    }
  }
  public static let keyerFaceMaskText="face masks on a keyer aren't supported yet"
  public static func addFaceMask(region: FaceRegionKind,items: Set<UUID>,effectID: UUID,project: Project,target: FaceTarget?,settings: FaceMaskParams?=nil) throws -> EditOperation {
    let seq=try Editor.current(project);let id=UUID()
    var ops=[EditOperation]()
    for itemID in items.sorted(by:{ $0.uuidString < $1.uuidString }) {
      guard let item=TimelineAccess.item(itemID,in:seq),let effect=item.effects.first(where: { $0.id == effectID }) else { throw EditError.invalid("unknown_effect") }
      // PERSON-MATTE fix1 F1: the keyer can't take a face mask (its render refuses it), so the ONE add-face-mask function refuses
      // it here, before any operation exists: the row menu, the panel's add_mask and batches all get these plain words.
      if effect.payload.kind == "keyer",!PMatteFault.on("keyer-accept") { throw ColorCommandError("not_built",keyerFaceMaskText) }
      let target=try resolved(target,item:item,project:project)
      var params=settings ?? .init(region:region,target:target);params.region=region;params.target=target
      let p=try FaceValidation.normalized(params,plane:KeyerEdits.plane(item:item,project:project))
      // PERSON-MATTE S6: on a matte that still holds only its untouched default shape, the face mask REPLACES that shape in
      // this same step (else the shape keeps covering the background and hides a title behind him). Any other matte appends.
      // fix1 F2: the replacing mask takes its region's own name ("Person"), never the replaced shape's "Shape Mask 1".
      var name=MaskEdits.nextMaskName(shape:.face(p),in:effect)
      if !PMatteFault.on("append"),let old=effect.masks?.masks.first,KeyerEdits.isUntouchedDefaultMatte(effect,item:item,project:project) {
        ops.append(.removeMask([itemID],effectID:effectID,maskID:old.id));name=region.title
      }
      let mask=EffectMask(id:id,name:name,shape:.face(p))
      ops.append(.addMask([itemID],effectID:effectID,mask))
    }
    return try checked(.named("Add Face Mask",.batch(ops)),project:project)
  }
  public static func whitenTeeth(look: TeethLookK,target: FaceTarget,item: TimelineItem,project: Project,faceHeight: Double?=nil) throws -> EditOperation {
    let target=try resolved(target,item:item,project:project)
    // Named fail-first for the installed-menu check: the retired two-row shape.
    if ProcessInfo.processInfo.environment["EB_FAULT_WT_TWO_ROWS"] == "1" {
      return try whitenTeeth(wheels:WheelsParams(),hueSat:HueSatParams(),target:target,item:item,project:project)
    }
    let effect=Effect(name:ColorEdits.nextName(kind:"whiten_teeth",in:item),payload:.whitenTeeth(.init(target:target,look:look,faceHeight:faceHeight)))
    try effect.validate()
    return try checked(.named("Whiten Teeth",.addEffect([item.id],effect,at:ColorEdits.defaultPlacement(for:"whiten_teeth",effects:item.effects))),project:project)
  }
  /// E+ structure only. L3a owns measurement and every look number.
  public static func whitenTeeth(wheels: WheelsParams,hueSat: HueSatParams,target: FaceTarget,item: TimelineItem,project: Project) throws -> EditOperation {
    let target=try resolved(target,item:item,project:project)
    let mask=FaceMaskParams(region:.teeth,target:target)
    var w=Effect(name:ColorEdits.nextName(kind:"color_wheels",in:item),payload:.colorWheels(wheels))
    var h=Effect(name:ColorEdits.nextName(kind:"hue_sat_curves",in:item),payload:.hueSatCurves(hueSat))
    w.masks=MaskSet(masks:[EffectMask(name:"Teeth",shape:.face(mask))])
    h.masks=MaskSet(masks:[EffectMask(name:"Teeth",shape:.face(mask))])
    try w.validate();try h.validate()
    // Inserting Hue/Sat first at zero makes the final list Wheels, Hue/Sat, existing entries.
    return try checked(.named("Whiten Teeth",.batch([.addEffect([item.id],h,at:.index(0)),.addEffect([item.id],w,at:.index(0))])),project:project)
  }
  public static func brightenEyes(items: Set<UUID>,project: Project,target: FaceTarget?) throws -> EditOperation {
    let seq=try Editor.current(project),effectID=UUID(),maskID=UUID();var ops=[EditOperation]()
    var p=WheelsParams();p.global.saturation=1.20;p.global.angle=300;p.global.amount=0.008;p.midtones.brightness=0.01
    for id in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item=TimelineAccess.item(id,in:seq) else { throw EditError.invalid("unknown_item") }
      let target=try resolved(target,item:item,project:project)
      var e=Effect(id:effectID,name:ColorEdits.nextName(kind:"color_wheels",in:item),payload:.colorWheels(p))
      e.masks=MaskSet(masks:[EffectMask(id:maskID,name:"Eyes",shape:.face(.init(region:.eyes,target:target)))])
      ops.append(.addEffect([id],e,at:.top))
    }
    return try checked(.named("Brighten Eyes",.batch(ops)),project:project)
  }
  public static func addSkinSmoothing(items: Set<UUID>,project: Project,target: FaceTarget?) throws -> EditOperation {
    let seq=try Editor.current(project),id=UUID();var ops=[EditOperation]()
    for itemID in items.sorted(by: { $0.uuidString < $1.uuidString }) {
      guard let item=TimelineAccess.item(itemID,in:seq) else { throw EditError.invalid("unknown_item") }
      let target=try resolved(target,item:item,project:project)
      let e=Effect(id:id,name:nextName(kind:"skin_smooth",in:item),payload:.skinSmooth(.init(target:target)))
      ops.append(.addEffect([itemID],e,at:ColorEdits.defaultPlacement(for:"skin_smooth",effects:item.effects)))
    }
    return try checked(.named("Smooth Skin",.batch(ops)),project:project)
  }
  public static func addBlemish(item: TimelineItem,project: Project,reference: SpotAnchor,radius: Double,target: FaceTarget?,effectID: UUID?=nil) throws -> EditOperation {
    let target=try resolved(target,item:item,project:project)
    let spot=HealSpot(reference:reference,radius:radius,method:"color")
    if let effectID {
      guard let e=item.effects.first(where: { $0.id == effectID }),case .heal(let p)=e.payload,p.target == target else { throw EditError.invalid("unknown_effect") }
      return try checked(.named("Remove Blemish",.addHealSpot([item.id],effectID:effectID,spot)),project:project)
    }
    let e=Effect(name:nextName(kind:"heal",in:item),payload:.heal(.init(target:target,spots:[spot])))
    return try checked(.named("Remove Blemish",.addEffect([item.id],e,at:ColorEdits.defaultPlacement(for:"heal",effects:item.effects))),project:project)
  }
  public static func correctSpot(items: Set<UUID>,effectID: UUID,spotID: UUID,anchor: SpotAnchor,project: Project) throws -> EditOperation {
    try checked(.named("Correct Blemish",.addSpotCorrection(items,effectID:effectID,spotID:spotID,anchor)),project:project)
  }
  private static func checkedChange(_ op: EditOperation,project: Project) throws -> EditOperation {
    let operation=try checked(op,project:project)
    var trial=try Editor(project);try trial.apply(operation)
    guard trial.project != project else { throw ColorCommandError("bad_request","Nothing to change.") }
    return operation
  }
  public static func setSpot(items: Set<UUID>,effectID: UUID,spotID: UUID,radius: Double?=nil,feather: Double?=nil,enabled: Bool?=nil,project: Project) throws -> EditOperation {
    try checkedChange(.named("Adjust Blemish",.setHealSpot(items,effectID:effectID,spotID:spotID,radius:radius,feather:feather,sourceOffset:nil,enabled:enabled)),project:project)
  }
  public static func removeSpot(items: Set<UUID>,effectID: UUID,spotID: UUID,project: Project) throws -> EditOperation {
    try checkedChange(.named("Delete Spot",.removeHealSpot(items,effectID:effectID,spotID:spotID)),project:project)
  }
  public static func removeSpotCorrection(items: Set<UUID>,effectID: UUID,spotID: UUID,at: Time,project: Project) throws -> EditOperation {
    try checkedChange(.named("Remove Correction",.removeSpotCorrection(items,effectID:effectID,spotID:spotID,at:at)),project:project)
  }
  public static func continueFace(items: Set<UUID>,effectID: UUID,maskID: UUID?,seed: FaceSeed,project: Project) throws -> EditOperation {
    try checked(.named("Continue Face",.addFaceSeed(items,effectID:effectID,maskID:maskID,seed)),project:project)
  }
  public static func matchColor(items: Set<UUID>,project: Project,params: MatchColorParams) throws -> EditOperation {
    let (op,_)=try ColorEdits.add(payload:.matchColor(params),items:items,project:project)
    return try checked(.named("Match Color",op),project:project)
  }
  public static func nextName(kind: String,in item: TimelineItem) -> String { ColorEdits.nextName(kind:kind,in:item) }
  static func apply(_ op: EditOperation,item: inout TimelineItem,project: Project) throws {
    let effectID: UUID
    switch op {
    case .addHealSpot(_,let id,_),.setHealSpot(_,let id,_,_,_,_,_),.addSpotCorrection(_,let id,_,_),.removeSpotCorrection(_,let id,_,_),.removeHealSpot(_,let id,_),.addFaceSeed(_,let id,_,_),.setFaceTarget(_,let id,_,_),.setMatchColor(_,let id,_):effectID=id
    default:return
    }
    guard let index=item.effects.firstIndex(where: { $0.id == effectID }) else { throw EditError.invalid("unknown_effect") }
    var effect=item.effects[index]
    func target(_ mutate: (inout FaceTarget) throws -> Void,maskID: UUID?) throws {
      if let maskID {
        guard var masks=effect.masks,let i=masks.masks.firstIndex(where: { $0.id == maskID }),case .face(var p)=masks.masks[i].shape else { throw EditError.invalid("unknown_mask") }
        try mutate(&p.target);masks.masks[i].shape = .face(p);effect.masks=masks
      } else {
        switch effect.payload {
        case .heal(var p):try mutate(&p.target);effect.payload = .heal(p)
        case .skinSmooth(var p):try mutate(&p.target);effect.payload = .skinSmooth(p)
        case .whitenTeeth(var p):try mutate(&p.target);effect.payload = .whitenTeeth(p)
        case .matchColor(var p):guard var t=p.sourceTarget else { throw EditError.invalid("no_face_at_time") };try mutate(&t);p.sourceTarget=t;effect.payload = .matchColor(p)
        default:throw EditError.invalid("bad_path: no face target")
        }
      }
    }
    switch op {
    case .setMatchColor(_,_,let params):guard case .matchColor = effect.payload else { throw EditError.invalid("bad_path") };effect.payload = .matchColor(params)
    case .setFaceTarget(_,_,let maskID,let value):try target({ $0=value },maskID:maskID)
    case .addFaceSeed(_,_,let maskID,let seed):
      try target({ t in t.seeds.removeAll { $0.time == seed.time };t.seeds.append(seed);t.seeds.sort { $0.time < $1.time } },maskID:maskID)
    default:
      guard case .heal(var heal)=effect.payload else { throw EditError.invalid("bad_path: not a blemish fix") }
      switch op {
      case .addHealSpot(_,_,let spot):
        guard !heal.spots.contains(where: { $0.id == spot.id }) else { return };heal.spots.append(spot)
      case .removeHealSpot(_,_,let id):heal.spots.removeAll { $0.id == id }
      case .setHealSpot(_,_,let id,let radius,let feather,let offset,let enabled):
        guard let i=heal.spots.firstIndex(where: { $0.id == id }) else { throw EditError.invalid("unknown_spot") }
        if let radius { heal.spots[i].radius=radius };if let feather { heal.spots[i].feather=feather };if let offset { heal.spots[i].sourceOffset=offset };if let enabled { heal.spots[i].enabled=enabled }
      case .addSpotCorrection(_,_,let id,let anchor):
        guard let i=heal.spots.firstIndex(where: { $0.id == id }) else { throw EditError.invalid("unknown_spot") }
        let time=try sourceRate(item:item,project:project).floor(anchor.time)
        guard try sourceRate(item:item,project:project).floor(heal.spots[i].reference.time) != time else { throw EditError.invalid("correction_on_reference") }
        heal.spots[i].corrections.removeAll { (try? sourceRate(item:item,project:project).floor($0.time)) == time };heal.spots[i].corrections.append(anchor);heal.spots[i].corrections.sort { $0.time < $1.time }
      case .removeSpotCorrection(_,_,let id,let time):
        guard let i=heal.spots.firstIndex(where: { $0.id == id }) else { throw EditError.invalid("unknown_spot") }
        let frame=try sourceRate(item:item,project:project).floor(time)
        heal.spots[i].corrections.removeAll { (try? sourceRate(item:item,project:project).floor($0.time)) == frame }
      default:break
      }
      effect.payload = .heal(heal)
    }
    try effect.validate();item.effects[index]=try normalized(effect,plane:KeyerEdits.plane(item:item,project:project))
  }
}
