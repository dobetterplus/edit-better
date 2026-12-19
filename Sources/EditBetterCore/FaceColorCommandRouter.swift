import Foundation
import CoreGraphics

@MainActor public struct FaceColorCommandContext {
  public var project: Project
  public var selection: Set<UUID>
  public var playhead: Time
  public var sequencePath: [UUID]
  public var document: DocumentBinding
  public var source: CommandSource
  public var faces: FaceResources
  public var displayedStatus: FaceFrameStatus?
  public init(project: Project,selection: Set<UUID>,playhead: Time,sequencePath: [UUID],document: DocumentBinding,source: CommandSource = .external,faces: FaceResources = .empty,displayedStatus: FaceFrameStatus?=nil) {
    self.project=project;self.selection=selection;self.playhead=playhead;self.sequencePath=sequencePath;self.document=document;self.source=source;self.faces=faces;self.displayedStatus=displayedStatus
  }
}
public enum FaceColorRoute {
  case apply(EditOperation,reply: [String:Any]),reply([String:Any]),plan(ColorPlanIntent),service(ColorServiceIntent),error(code: String,message: String)
}
public enum FaceColorCommandRouter {
  public static let names: Set<String> = ["add_face_fix","pick_face","continue_face","analyze_faces","face_state","add_blemish","correct_blemish","remove_blemish_correction","remove_blemish","set_blemish","blemish_state","match_color","rematch","balance","skin_to_line","pick_white","pick_hue","save_lut","fit_lut","service_state","cancel_service"]
  /// WO-09 L5a (PL-L5-8): the plain answer for every name this version does not build (L5b routes the nine Night-B
  /// names; the deferred names stay refused). Each answer is the `not_built` code with this exact text.
  static let notBuiltText: [String:String] = [
    "skin_to_line":"Skin to Line isn't in this version.",
    "pick_white":"Picking a white point isn't in this version.",
    "pick_hue":"Picking a hue isn't in this version.",
    "fit_lut":"Make LUT from Pair isn't in this version.",
  ]
  static let colorMaskText="Color Mask isn't in this version."
  /// Plane px (top-left, y down), content seconds of the named item, percent (KC-01).
  public static let units: [String:String] = KeyerCommandRouter.units.merging(["time":"content seconds of the item"]) { a,_ in a }
  /// Synchronous and side-effect free (H12): parse, validate, return ONE route. Night A never returns `.apply`: every face
  /// edit needs its target resolved inside `ColorPlanning.plan`, so edits leave here as `.plan` intents.
  @MainActor public static func route(_ request: [String:Any],host: FaceColorCommandContext) -> FaceColorRoute {
    do { return try FaceRequestRouting(q:request,ctx:host).route() }
    catch { let e=FaceRequestRouting.typed(error);return .error(code:e.code,message:e.message) }
  }
  /// The dispatcher's `state` "face" block: per selected item that carries a face fix, its face entries and masks.
  /// Empty for a selection with none, so the `state` reply stays byte-identical for clips without face fixes.
  @MainActor public static func state(_ host: FaceColorCommandContext) -> [String:Any] {
    guard let sequence=try? Editor.current(host.project) else { return [:] }
    var rows=[[String:Any]]()
    for id in host.selection.sorted(by:{ $0.uuidString < $1.uuidString }) {
      guard let item=TimelineAccess.item(id,in:sequence) else { continue }
      let targets=FaceRequestRouting.targets(item)
      guard !targets.isEmpty else { continue }
      rows.append(["item":id.uuidString,"plane":FaceRequestRouting.plane(item,host.project),"targets":targets.map { t in
        var row:[String:Any]=["effect":t.effect.uuidString,"kind":t.kind,"seeds":t.target.seeds.count]
        if let mask=t.mask { row["mask"]=mask.uuidString };if let region=t.region { row["region"]=region.rawValue }
        return row
      }])
    }
    return rows.isEmpty ? [:] : ["items":rows,"units":units]
  }
}

/// One request's parsing and validation (KC-03: typed refusals, the project untouched).
@MainActor struct FaceRequestRouting {
  struct Refusal: Error { let code: String,message: String }
  let q: [String:Any],ctx: FaceColorCommandContext
  static let knownCodes: Set<String> = ["bad_request","unknown_item","unknown_effect","unknown_mask","face_needs_footage","time_outside_item","out_of_bounds","unknown_service","not_built","bad_path","other_media","no_face_at_time","unknown_spot","correction_on_reference"]
  static func typed(_ error: Error) -> Refusal {
    if let e=error as? Refusal { return e }
    if let e=error as? ColorCommandError { return .init(code:e.code,message:e.message) }
    if case EditError.invalid(let m)=error {
      let head=String(m.split(separator:":",maxSplits:1).first ?? "").trimmingCharacters(in:.whitespaces)
      if knownCodes.contains(head) { return .init(code:head,message:m) }
    }
    let mapped=ColorCommandRouter.mapPlanError(error)
    return .init(code:mapped.code,message:mapped.message)
  }
  func fail(_ code: String,_ message: String) -> Refusal { .init(code:code,message:message) }

  func route() throws -> FaceColorRoute {
    guard let cmd=q["cmd"] as? String else { throw fail("bad_request","Missing cmd") }
    if cmd == "add_mask" {
      switch q["shape"] as? String {
      case "face":return try addFaceMask()
      case "color":return .error(code:"not_built",message:FaceColorCommandRouter.colorMaskText)
      default:throw fail("bad_request","shape is face or color here")
      }
    }
    if L5BFault.on("rt-stub-balance") && cmd == "balance" { return .error(code:"not_built",message:"Balance Color arrives in the next build.") }   // own fail-first: one Night-B stub restored
    if let text=FaceColorCommandRouter.notBuiltText[cmd] { return .error(code:"not_built",message:text) }
    switch cmd {
    case "add_face_fix":return try addFaceFix()
    case "pick_face","continue_face":return try pick(continuing:cmd == "continue_face")
    case "analyze_faces":
      let items=try footage(q["items"])
      let from: Time?=q["from"] == nil ? nil : try seconds(q["from"],"from")
      return .service(.analyzeFaces(items:Set(items.map(\.id)),from:from))
    case "save_lut":
      let it=try item(q["item"])
      guard q["name"] == nil || q["name"] is String else { throw fail("bad_request","name is text") }
      let size: Int
      if let raw=q["size"] {
        guard let n=raw as? NSNumber,CFGetTypeID(n) != CFBooleanGetTypeID(),[33.0,65.0].contains(n.doubleValue) else { throw fail("out_of_bounds","size is 33 or 65") }
        size=n.intValue
      } else { size=33 }
      let copy: URL?
      if let raw=q["copy_to"] { guard let path=raw as? String,!path.isEmpty else { throw fail("bad_request","copy_to is a file path") };copy=URL(fileURLWithPath:path) } else { copy=nil }
      return .service(.saveLUT(item:it.id,name:q["name"] as? String ?? "",size:size,copyTo:copy,overwrite:try flag("overwrite",false)))
    case "service_state","cancel_service":
      let raw=q["service"]
      guard let text=raw as? String,let id=UUID(uuidString:text) else { throw fail("unknown_service",String(describing:raw ?? "missing service")) }
      return .service(cmd == "service_state" ? .serviceState(id) : .cancelService(id))
    case "face_state":return try faceState()
    // WO-09 L5b (Night B): the blemish tool's and Match Color / Balance's doors. Spot edits that need no measuring are
    // `.apply` with the named FaceEdits builder; clicks and measuring requests are `.plan` intents.
    case "add_blemish":return try addBlemish()
    case "correct_blemish":return try correctBlemish()
    case "remove_blemish_correction":return try removeBlemishCorrection()
    case "remove_blemish":return try removeBlemish()
    case "set_blemish":return try setBlemish()
    case "blemish_state":return try blemishState()
    case "match_color":return try matchColor()
    case "rematch":return try rematch()
    case "balance":return try balance()
    default:throw fail("bad_request","Not a face command: \(cmd)")
    }
  }

  // MARK: parsing
  func sequence() throws -> Sequence { try Editor.current(ctx.project) }
  func uuid(_ value: Any?,_ code: String,_ what: String) throws -> UUID {
    guard let s=value as? String else { throw fail("bad_request","Expected \(what) id") }
    guard let id=UUID(uuidString:s) else { throw fail(code,s) }
    return id
  }
  func number(_ value: Any?,_ name: String) throws -> Double {
    guard let n=value as? NSNumber,CFGetTypeID(n) != CFBooleanGetTypeID(),n.doubleValue.isFinite else { throw fail("out_of_bounds","\(name) must be a finite number") }
    return n.doubleValue
  }
  func flag(_ key: String,_ fallback: Bool) throws -> Bool {
    guard let raw=q[key] else { return fallback }
    guard let n=raw as? NSNumber,CFGetTypeID(n) == CFBooleanGetTypeID() else { throw fail("bad_request","\(key) is true or false") }
    return n.boolValue
  }
  /// A content time in seconds of the named item (PL-L5-23); numbers only, so it never reads as a timeline timecode.
  func seconds(_ value: Any?,_ name: String) throws -> Time {
    guard value is NSNumber else { throw fail("bad_request","\(name) is content seconds of the item") }
    return try ColorCommandRouter.time(value,playhead:ctx.playhead,rate:ctx.project.settings.frameRate)
  }
  /// `items` ("selection", absent, or ids) in request order; unknown ids refuse.
  func items(_ value: Any?) throws -> [TimelineItem] {
    let ids: [UUID]
    if value == nil || value as? String == "selection" { ids=ctx.selection.sorted { $0.uuidString < $1.uuidString } }
    else {
      guard let strings=value as? [String] else { throw fail("bad_request","Expected \"selection\" or an array of item ids") }
      ids=try strings.map { try uuid($0,"unknown_item","item") }
    }
    guard !ids.isEmpty else { throw fail("unknown_item","Select an item first") }
    let seq=try sequence()
    return try ids.map { id in guard let it=TimelineAccess.item(id,in:seq) else { throw fail("unknown_item",id.uuidString) };return it }
  }
  func item(_ value: Any?) throws -> TimelineItem {
    let id=try uuid(value,"unknown_item","item")
    guard let found=TimelineAccess.item(id,in:try sequence()) else { throw fail("unknown_item",id.uuidString) }
    return found
  }
  /// Face fixes need an asset clip with a picture (titles, compounds and audio-only clips refuse).
  func footage(_ value: Any?) throws -> [TimelineItem] {
    let list=try items(value)
    for it in list { _=try FaceEdits.requireFootage(it,project:ctx.project) }
    return list
  }
  func effect(_ value: Any?,on list: [TimelineItem]) throws -> Effect {
    let id=try uuid(value,"unknown_effect","effect")
    var found: Effect?
    for it in list { guard let e=it.effects.first(where:{ $0.id == id }) else { throw fail("unknown_effect",id.uuidString) };found=found ?? e }
    return found!
  }
  func mask(_ value: Any?,on effect: Effect) throws -> UUID? {
    guard let value else { return nil }
    let id=try uuid(value,"unknown_mask","mask")
    guard let m=effect.masks?.masks.first(where:{ $0.id == id }),case .face=m.shape else { throw fail("unknown_mask",id.uuidString) }
    return id
  }
  func placement(_ it: TimelineItem) throws -> MotionTime.Placement {
    guard let p=MotionTime.placement(of:it.id,in:try sequence()) else { throw fail("unknown_item",it.id.uuidString) }
    return p
  }
  /// Content seconds → the timeline time inside the item's visible range (`time_outside_item` otherwise).
  func timeline(content: Time,of it: TimelineItem) throws -> Time {
    let p=try placement(it)
    guard let t=p.timeline(at:content),p.contains(t) else { throw fail("time_outside_item","\(MotionTime.seconds(content)) s is outside the item's visible content") }
    return t
  }
  static func plane(_ it: TimelineItem,_ project: Project) -> [Double] { let s=KeyerEdits.plane(item:it,project:project);return [Double(s.width),Double(s.height)] }
  func point(_ x: Any?,_ y: Any?,in it: TimelineItem) throws -> CGPoint {
    let p=CGPoint(x:try number(x,"x"),y:try number(y,"y")),size=KeyerEdits.plane(item:it,project:ctx.project)
    guard CGRect(origin:.zero,size:size).contains(p) else { throw fail("out_of_bounds","point (\(p.x), \(p.y)) is outside the item's \(Int(size.width)) × \(Int(size.height)) picture") }
    return p
  }
  func point(_ value: Any?,in it: TimelineItem) throws -> CGPoint {
    guard let a=value as? [Any],a.count == 2 else { throw fail("bad_request","point is [x, y] in plane px") }
    return try point(a[0],a[1],in:it)
  }
  /// `pick: {time, x, y}`: content seconds of the FIRST item and a plane point there; the intent carries timeline time.
  /// The time a pick-less fix is measured at: the playhead when it is inside EVERY named item (the menu's rule, PL-L4-25),
  /// else nil, so each piece uses its own visible start (S0a's planner applies one requested time to all items; bladed
  /// pieces never share one, which would refuse `time_outside_item` for every piece but one).
  func requested(_ list: [TimelineItem]) throws -> Time? {
    try list.allSatisfy { try placement($0).contains(ctx.playhead) } ? ctx.playhead : nil
  }
  func facePick(_ first: TimelineItem) throws -> FacePick? {
    guard let raw=q["pick"] else { return nil }
    guard let o=raw as? [String:Any],Set(o.keys).isSubset(of:["time","x","y"]),o["time"] != nil else { throw fail("bad_request","pick is {time, x, y}: content seconds and plane px") }
    let t=try timeline(content:try seconds(o["time"],"pick.time"),of:first)
    return FacePick(time:t,point:try point(o["x"],o["y"],in:first))
  }

  // MARK: routes
  func addFaceFix() throws -> FaceColorRoute {
    let list=try footage(q["items"])
    let pick=try facePick(list[0])
    let kind: ColorPlanIntent.Kind,undo: String
    switch q["fix"] as? String {
    case "whiten_teeth":kind = .whitenTeeth(pick);undo="Whiten Teeth"
    case "brighten_eyes":kind = .brightenEyes(pick);undo="Brighten Eyes"
    case "smooth_skin":kind = .smoothSkin(pick);undo="Smooth Skin"
    default:throw fail("bad_request","fix is whiten_teeth, brighten_eyes or smooth_skin")
    }
    return .plan(.init(kind:kind,items:Set(list.map(\.id)),requestedTime:try pick?.time ?? requested(list),undoName:undo))
  }
  func addFaceMask() throws -> FaceColorRoute {
    let list=try footage(q["items"])
    let entry=try effect(q["effect"],on:list)
    guard let name=q["region"] as? String,let region=FaceRegionKind(rawValue:name) else { throw fail("bad_request","region is one of "+FaceRegionKind.allCases.map(\.rawValue).joined(separator:", ")) }
    let combine: MaskCombine
    if let raw=q["combine"] { guard let s=raw as? String,let c=MaskCombine(rawValue:s) else { throw fail("bad_request","combine is add, subtract or intersect") };combine=c } else { combine = .add }
    let settings=FaceMaskSettings(shrinkExpand:q["shrink_expand"] == nil ? 0 : try number(q["shrink_expand"],"shrink_expand"),erode:q["erode"] == nil ? 0 : try number(q["erode"],"erode"),
      blur:q["blur"] == nil ? 0 : try number(q["blur"],"blur"),colorTest:try flag("color_test",true),invert:try flag("invert",false),combine:combine)
    // FM-02 bounds through FaceModel's own function (never a copied number): the plane decides the limits.
    for it in list {
      let asset=try FaceEdits.requireFootage(it,project:ctx.project)
      let probe=FaceMaskParams(region:region,target:FaceTarget(media:.of(asset),seeds:[FaceSeed(time:.zero,box:[0,0,1,1])]),shrinkExpand:settings.shrinkExpand,erode:settings.erode,blur:settings.blur,colorTest:settings.colorTest)
      do { _=try FaceValidation.normalized(probe,plane:KeyerEdits.plane(item:it,project:ctx.project)) }
      catch { throw fail("out_of_bounds","shrink_expand, erode or blur is outside this picture's range") }
    }
    let pick=try facePick(list[0])
    return .plan(.init(kind:.addFaceMask(region,settings,pick),items:Set(list.map(\.id)),effectID:entry.id,requestedTime:try pick?.time ?? requested(list)))
  }
  func pick(continuing: Bool) throws -> FaceColorRoute {
    let it=try item(q["item"])
    _=try FaceEdits.requireFootage(it,project:ctx.project)
    let entry=try effect(q["effect"],on:[it])
    let maskID=try mask(q["mask"],on:entry)
    guard q["time"] != nil else { throw fail("bad_request","time is content seconds of the item") }
    let t=try timeline(content:try seconds(q["time"],"time"),of:it)
    let p=try point(q["point"],in:it)
    return .plan(.init(kind:continuing ? .continueFace(p) : .pickFace(p),items:[it.id],effectID:entry.id,maskID:maskID,requestedTime:t,undoName:continuing ? "Continue Face" : "Pick Face"))
  }

  // MARK: face_state
  struct TargetUse { let effect: UUID; let mask: UUID?; let region: FaceRegionKind?; let kind: String; let target: FaceTarget }
  /// Every face target an item uses: entry-level targets (heal, skin smoothing, face Match Color) and face masks.
  static func targets(_ it: TimelineItem) -> [TargetUse] {
    var out=[TargetUse]()
    for e in it.effects {
      switch e.payload {
      case .heal(let p):out.append(.init(effect:e.id,mask:nil,region:nil,kind:"heal",target:p.target))
      case .whitenTeeth(let p):out.append(.init(effect:e.id,mask:nil,region:.teeth,kind:"whiten_teeth",target:p.target))
      case .skinSmooth(let p):out.append(.init(effect:e.id,mask:nil,region:nil,kind:"skin_smooth",target:p.target))
      case .matchColor(let p):if p.region == .face,let t=p.sourceTarget { out.append(.init(effect:e.id,mask:nil,region:nil,kind:"match_color",target:t)) }
      default:break
      }
      for m in e.masks?.masks ?? [] { if case .face(let p)=m.shape { out.append(.init(effect:e.id,mask:m.id,region:p.region,kind:"face_mask",target:p.target)) } }
    }
    return out
  }
  static func secs(_ t: Time) -> Double { MotionTime.seconds(t) }
  static func status(_ s: FaceAnalysisStatus) -> [String:Any] {
    switch s {
    case .queued:return ["status":"queued"]
    case .running(let p):return ["status":"running","progress":p]
    case .skimming:return ["status":"skimming"]
    case .noneFound:return ["status":"none_found"]
    case .done:return ["status":"done"]
    case .failed(let m):return ["status":"failed","message":m]
    }
  }
  static func keyKind(_ k: FaceAnalysisKey) -> String { switch k { case .frames:"frames";case .target:"target";case .hands:"hands";case .spot:"spot";case .teeth:"teeth" } }
  static func polygons(_ list: [FacePolygon]) -> [[String:Any]] {
    func pts(_ p: [FacePoint]) -> [[Double]] { p.map { [$0.x,$0.y] } }
    return list.map { ["outer":pts($0.outer),"holes":$0.holes.map(pts),"gate":$0.gate] }
  }
  func faceState() throws -> FaceColorRoute {
    let it=try item(q["item"])
    let asset=try FaceEdits.requireFootage(it,project:ctx.project)
    let place=try placement(it)
    let time: Time,timelineTime: Time
    if q["time"] != nil { time=try seconds(q["time"],"time");timelineTime=try timeline(content:time,of:it) }
    else { timelineTime=ctx.playhead;guard let c=place.content(at:ctx.playhead) else { throw fail("time_outside_item","playhead") };time=c }
    var uses=Self.targets(it)
    if let raw=q["target"] {
      guard let o=raw as? [String:Any],Set(o.keys).isSubset(of:["effect","mask"]) else { throw fail("bad_request","target is {effect, mask?}") }
      let e=try uuid(o["effect"],"unknown_effect","effect")
      guard it.effects.contains(where:{ $0.id == e }) else { throw fail("unknown_effect",e.uuidString) }
      let m: UUID?=o["mask"] == nil ? nil : try uuid(o["mask"],"unknown_mask","mask")
      uses=uses.filter { $0.effect == e && $0.mask == m }
      guard !uses.isEmpty else { throw m == nil ? fail("bad_path","that entry has no face target of its own; name its face mask") : fail("unknown_mask",m!.uuidString) }
    }
    let rate=asset.frameRate ?? ctx.project.settings.frameRate,frame=Double(rate.denominator)/Double(rate.numerator)
    let visible=FaceRange(start:place.visibleContentStart,end:place.content(at:place.visibleEnd) ?? place.visibleContentStart)
    let gaps=ctx.faces.incomplete(project:ctx.project).filter { $0.itemID == it.id }
    let media=FaceMediaKey.of(asset)
    let base=FacePrerequisites.frameKey(item:it,project:ctx.project)
    var rows=[[String:Any]]()
    for use in uses {
      var row:[String:Any]=["effect":use.effect.uuidString,"kind":use.kind,"media_matches":use.target.media == media,
        "seeds":use.target.seeds.map { ["time":Self.secs($0.time),"box":$0.box] as [String:Any] }]
      if let m=use.mask { row["mask"]=m.uuidString };if let r=use.region { row["region"]=r.rawValue }
      switch ctx.faces.faceFrame(itemID:it.id,target:use.target,at:time) {
      case .found(let f):
        row["lookup"]="found";row["box"]=f.box;row["source"]=f.provisional ? "provisional" : "background"
        var pose:[String:Any]=["roll":f.roll,"yaw":f.yaw];if let p=f.pitch { pose["pitch"]=p };row["pose"]=pose
        row["gates"]=["confidence":f.confidence,"face":f.faceGate,"mouth":f.mouthGate,"left_eye":f.leftEyeGate,"right_eye":f.rightEyeGate]
        row["regions"]=Dictionary(uniqueKeysWithValues:FaceRegionKind.allCases.map { ($0.rawValue,Self.polygons(FaceRegions.polygons($0,frame:f))) })
      case .missing(let reason):row["lookup"]="missing";row["reason"]=reason
      case .uncovered:row["lookup"]="uncovered"
      }
      row["missing_moments"]=ctx.faces.missingMoments(itemID:it.id,target:use.target,range:visible,frameDuration:frame).map { ["start":Self.secs($0.range.start),"end":Self.secs($0.range.end),"reason":$0.reason] as [String:Any] }
      // An empty list must never read as "no missing moments" while part of the range is unread (PL-L5-6).
      let key=base.map { FaceAnalysisKey.target(FaceTargetKey(frames:$0,target:use.target)) }
      row["missing_moments_complete"] = !gaps.contains { $0.key == key && $0.range.end > visible.start && $0.range.start < visible.end }
      rows.append(row)
    }
    let analysis=FacePrerequisites.ranges(for:it,project:ctx.project).map { d -> [String:Any] in
      var s=Self.status(FaceAnalysisQueue.shared.status(key:d.key));s["kind"]=Self.keyKind(d.key);return s
    }
    var reply:[String:Any]=["item":it.id.uuidString,"time":Self.secs(time),"timeline_time":Self.secs(timelineTime),"targets":rows,"analysis":analysis,
      "incomplete":gaps.map { ["start":Self.secs($0.range.start),"end":Self.secs($0.range.end),"reason":$0.reason] as [String:Any] }]
    if let shown=ctx.displayedStatus?.items.first(where:{ $0.itemID == it.id }) { reply["on_screen"]=Self.stateText(shown.state) }
    reply=KeyerCommandRouter.decorateReply(reply,project:ctx.project,items:[it.id])
    reply["units"]=FaceColorCommandRouter.units
    return .reply(reply)
  }
  static func stateText(_ s: FaceItemFrameState) -> String {
    switch s { case .applied:"applied";case .provisional:"provisional";case .pending(let r):"pending: "+r;case .missing(let r):"missing: "+r;case .notNeeded:"not_needed" }
  }
}

// MARK: WO-09 L5b Night B (blemish tool, Match Color, Balance)

/// SELFTEST HOOK (own fail-firsts, qualify-check `env:EB_L5B_FAULT=<name>`): named mutants of this lane's router and viewer
/// overlay; the variable is never set in production (L4BFault's shape).
public enum L5BFault {
  private static let names = Set((ProcessInfo.processInfo.environment["EB_L5B_FAULT"] ?? "").split(separator: ",").map(String.init))
  public static func on(_ name: String) -> Bool { names.contains(name) }
}

extension FaceColorCommandRouter {
  /// The Match Color reference label for a timeline item: "<item name> at M:SS" (TIMELINE time, whole seconds floored;
  /// H:MM:SS from an hour). One source for the router and the viewer's reference click.
  public static func referenceLabel(_ item: TimelineItem,timeline: Time) -> String {
    let s=max(0,Int(MotionTime.seconds(timeline).rounded(.down)))
    let clock=s >= 3600 ? String(format:"%d:%02d:%02d",s/3600,(s/60)%60,s%60) : String(format:"%d:%02d",s/60,s%60)
    return "\(item.name) at \(clock)"
  }
}
extension FaceRequestRouting {
  /// The item's Blemish Fix entry `value` (or, for `blemish_state` with no `effect`, its first one).
  func heal(_ value: Any?,on it: TimelineItem,optional: Bool=false) throws -> (entry: Effect,params: HealParams) {
    if value == nil && optional {
      for e in it.effects { if case .heal(let p)=e.payload { return (e,p) } }
      throw fail("unknown_effect","This clip has no Blemish Fix")
    }
    let id=try uuid(value,"unknown_effect","effect")
    guard let e=it.effects.first(where:{ $0.id == id }),case .heal(let p)=e.payload else { throw fail("unknown_effect",id.uuidString) }
    return (e,p)
  }
  func spot(_ value: Any?,in p: HealParams) throws -> HealSpot {
    let id=try uuid(value,"unknown_spot","spot")
    guard let s=p.spots.first(where:{ $0.id == id }) else { throw fail("unknown_spot",id.uuidString) }
    return s
  }
  /// The source frame rate of the item's media (spot anchors are content times of that media).
  func sourceRate(_ it: TimelineItem) -> FrameRate {
    if case .asset(let c)=it.content,let a=ctx.project.assets.first(where:{ $0.id == c.assetID }),let r=a.frameRate { return r }
    return ctx.project.settings.frameRate
  }
  func required(_ key: String) throws -> Any {
    guard let v=q[key] else { throw fail("bad_request","\(key) is required") }
    return v
  }
  /// FM-02 radius / feather bounds through FaceModel's own normalizer (never a copied number): a probe Blemish Fix with the
  /// spot as it would be, normalized against this item's plane.
  func checkSpot(_ spot: HealSpot,target: FaceTarget,in it: TimelineItem) throws {
    let probe=Effect(name:"probe",payload:.heal(HealParams(target:target,spots:[spot])))
    do { _=try FaceEdits.normalized(probe,plane:KeyerEdits.plane(item:it,project:ctx.project)) }
    catch { throw fail("out_of_bounds","radius or feather is outside this picture's range") }
  }
  func number(_ key: String) throws -> Double? { q[key] == nil ? nil : try number(q[key],key) }
  /// A successful spot edit's reply: the entry and spot, with `units` (face units: time = content seconds) and the plane.
  func spotReply(_ it: TimelineItem,effect: UUID,spot: UUID) -> [String:Any] {
    var reply=KeyerCommandRouter.decorateReply(["effect":effect.uuidString,"spot":spot.uuidString],project:ctx.project,items:[it.id])
    reply["units"]=FaceColorCommandRouter.units
    return reply
  }

  func addBlemish() throws -> FaceColorRoute {
    let it=L5BFault.on("rt-selection-item") ? try items("selection")[0] : try item(q["item"])
    let asset=try FaceEdits.requireFootage(it,project:ctx.project)
    let entry: (entry: Effect,params: HealParams)?=q["effect"] == nil ? nil : try heal(q["effect"],on:it)
    let t=try timeline(content:try seconds(try required("time"),"time"),of:it)
    let p=try point(q["point"],in:it)
    let radius=try number("radius")
    if let radius {
      // Any positive radius goes through FM-02's bound; 0 (or none) asks the planner for its automatic size.
      try checkSpot(HealSpot(reference:.init(time:.zero,x:p.x,y:p.y),radius:radius),target:entry?.params.target ?? FaceTarget(media:.of(asset),seeds:[FaceSeed(time:.zero,box:[0,0,1,1])]),in:it)
    }
    return .plan(.init(kind:.addBlemish(p,radius ?? 0),items:[it.id],effectID:entry?.entry.id,requestedTime:L5BFault.on("rt-time") ? try seconds(q["time"],"time") : t,undoName:"Remove Blemish"))
  }
  func correctBlemish() throws -> FaceColorRoute {
    let it=try item(q["item"])
    _=try FaceEdits.requireFootage(it,project:ctx.project)
    let (entry,params)=try heal(q["effect"],on:it)
    let s=L5BFault.on("kc3-no-spot-check") ? HealSpot(id:(try? uuid(q["spot"],"unknown_spot","spot")) ?? UUID(),reference:.init(time:.zero,x:0,y:0),radius:1) : try spot(q["spot"],in:params)
    let content=try seconds(try required("time"),"time")
    let t=try timeline(content:content,of:it)
    let p=try point(q["point"],in:it)
    let rate=sourceRate(it)
    guard try rate.floor(content) != rate.floor(s.reference.time) else { throw fail("correction_on_reference","That frame is where the spot was first marked; correct it on another frame") }
    return .plan(.init(kind:.correctBlemish(s.id,p),items:[it.id],effectID:entry.id,requestedTime:t,undoName:"Correct Blemish"))
  }
  func removeBlemishCorrection() throws -> FaceColorRoute {
    let it=try item(q["item"])
    _=try FaceEdits.requireFootage(it,project:ctx.project)
    let (entry,params)=try heal(q["effect"],on:it)
    let s=try spot(q["spot"],in:params)
    let content=try seconds(try required("time"),"time")
    _=try timeline(content:content,of:it)
    let rate=sourceRate(it),frame=try rate.floor(content)
    // The router's own text (pure read of the entry); FaceEdits' "Nothing to change." stays the backstop.
    guard try s.corrections.contains(where:{ try rate.floor($0.time) == frame }) else { throw fail("bad_request","No correction on that frame.") }
    return .apply(try FaceEdits.removeSpotCorrection(items:[it.id],effectID:entry.id,spotID:s.id,at:content,project:ctx.project),reply:spotReply(it,effect:entry.id,spot:s.id))
  }
  func removeBlemish() throws -> FaceColorRoute {
    let it=try item(q["item"])
    _=try FaceEdits.requireFootage(it,project:ctx.project)
    let (entry,params)=try heal(q["effect"],on:it)
    let s=try spot(q["spot"],in:params)
    if L5BFault.on("kc2-swallow") { return .reply(["ok":true]) }
    return .apply(try FaceEdits.removeSpot(items:[it.id],effectID:entry.id,spotID:s.id,project:ctx.project),reply:spotReply(it,effect:entry.id,spot:s.id))
  }
  func setBlemish() throws -> FaceColorRoute {
    let it=try item(q["item"])
    _=try FaceEdits.requireFootage(it,project:ctx.project)
    let (entry,params)=try heal(q["effect"],on:it)
    var s=L5BFault.on("rt-first-spot") ? params.spots[0] : try spot(q["spot"],in:params)
    let radius=try number("radius"),feather=try number("feather")
    let enabled: Bool?=q["enabled"] == nil ? nil : try flag("enabled",true)
    guard radius != nil || feather != nil || enabled != nil else { throw fail("bad_request","Give radius, feather or enabled") }
    if let radius { s.radius=radius };if let feather { s.feather=feather }
    try checkSpot(s,target:params.target,in:it)
    return .apply(try FaceEdits.setSpot(items:[it.id],effectID:entry.id,spotID:s.id,radius:radius,feather:feather,enabled:enabled,project:ctx.project),reply:spotReply(it,effect:entry.id,spot:s.id))
  }

  /// PL-L5B-13: per spot ONE `spotTrack` over the item's visible content range and ONE `BlemishReport.make` on that track.
  func blemishState() throws -> FaceColorRoute {
    let it=try item(q["item"])
    _=try FaceEdits.requireFootage(it,project:ctx.project)
    let (entry,params)=try heal(q["effect"],on:it,optional:true)
    let place=try placement(it)
    let start=place.visibleContentStart,end=place.content(at: place.visibleEnd) ?? start,range=start..<end
    let step=try sourceRate(it).frame,half=MotionTime.seconds(step)/2
    func timeline(_ t: Time) -> Double { place.timeline(at:t).map(Self.secs) ?? Self.secs(t) }
    func anchor(_ a: SpotAnchor) -> [String:Any] { ["time":Self.secs(a.time),"x":a.x,"y":a.y] }
    func moments(_ list: [SpotMoment]) -> [[String:Any]] {
      list.map { ["start":L5BFault.on("st-timeline-start") ? timeline($0.range.lowerBound) : Self.secs($0.range.lowerBound),"end":Self.secs($0.range.upperBound),"timeline_start":timeline($0.range.lowerBound),"timeline_end":timeline($0.range.upperBound),"reason":$0.reason] }
    }
    var rows=[[String:Any]]()
    for s in params.spots {
      var track=L5BFault.on("st2-per-sample") ? Self.perSampleTrack(ctx.faces,item:it.id,effect:entry.id,spot:s.id,range:range,step:step) : ctx.faces.spotTrack(itemID:it.id,effectID:entry.id,spotID:s.id,range:range,frameDuration:step)
      if L5BFault.on("st-drop-missing") { track.frames.removeAll { $0.state == .hidden && $0.hiddenReason == .missing } }
      let report=BlemishReport.make(track:track,range:range,frameDuration:step)
      // One entry per sampled frame, BlemishReport's sampling rule (nearest frame within half a frame): no frame = uncovered.
      var entries=[[String:Any]](),cursor=0,t=start
      let frames=track.frames.sorted { $0.time < $1.time }
      entries.reserveCapacity(report.count)
      while t < end {
        while cursor+1 < frames.count && frames[cursor+1].time <= t { cursor+=1 }
        let options=[cursor,cursor+1].filter { frames.indices.contains($0) }
        let near=options.map { frames[$0] }.min { abs(MotionTime.seconds($0.time)-MotionTime.seconds(t)) < abs(MotionTime.seconds($1.time)-MotionTime.seconds(t)) }
        if let f=near,abs(MotionTime.seconds(f.time)-MotionTime.seconds(t)) <= half {
          var e:[String:Any]=["time":Self.secs(t),"x":f.x,"y":f.y,"r":f.radius,"gate":f.gate,"state":f.state.rawValue]
          if let r=f.hiddenReason { e["reason"]=r.rawValue }
          entries.append(e)
        } else { entries.append(["time":Self.secs(t),"state":"uncovered"]) }
        t=try t+step
      }
      rows.append(["id":s.id.uuidString,"reference":anchor(s.reference),"corrections":s.corrections.map(anchor),"radius":s.radius,"feather":s.feather,"enabled":s.enabled,
        "counts":["tracked":report.tracked,"forced":report.forced,"predicted":report.predicted,"held":report.held,"hidden":report.hidden,"uncovered":report.uncovered],
        "weak_moments":moments(report.weak),"hidden_moments":moments(report.hiddenMoments),"track":entries])
    }
    var reply=KeyerCommandRouter.decorateReply(["item":it.id.uuidString,"effect":entry.id.uuidString,"spots":rows],project:ctx.project,items:[it.id])
    reply["units"]=FaceColorCommandRouter.units
    return .reply(reply)
  }

  /// Fault st2-per-sample only: the old per-time lookup (one key resolution per sample).
  static func perSampleTrack(_ faces: FaceResources,item: UUID,effect: UUID,spot: UUID,range: Range<Time>,step: Time) -> SpotTrack {
    var frames=[SpotTrackFrame](),t=range.lowerBound
    while t < range.upperBound {
      if case .found(let f,_)=faces.spotFrame(itemID:item,effectID:effect,spotID:spot,at:t) { frames.append(f) }
      guard let next=try? t+step else { break };t=next
    }
    return SpotTrack(frames:frames)
  }
  /// `effect` (optional): a Match Color entry on EVERY item.
  func matchEntry(_ value: Any?,on list: [TimelineItem]) throws -> Effect? {
    guard value != nil else { return nil }
    let e=try effect(value,on:list)
    for it in list { guard case .matchColor=it.effects.first(where:{ $0.id == e.id })?.payload else { throw fail("unknown_effect","\(e.id.uuidString) is not a Match Color entry") } }
    return e
  }
  func matchColor() throws -> FaceColorRoute {
    let list=try footage(q["items"])
    let entry=try matchEntry(q["effect"],on:list)
    let region: MatchRegion
    if let raw=q["region"] { guard let s=raw as? String,let r=MatchRegion(rawValue:s) else { throw fail("bad_request","region is frame or face") };region=r }
    else if let entry,case .matchColor(let p)=entry.payload { region=p.region } else { region = .frame }
    guard let o=q["reference"] as? [String:Any] else { throw fail("bad_request","reference is {item, time} or {still}") }
    let reference: MatchReference
    if let still=o["still"] {
      guard Set(o.keys) == ["still"],let path=still as? String,path.hasPrefix("/"),FileManager.default.fileExists(atPath:path) else { throw fail("bad_path","still is an absolute path to an existing picture") }
      reference=MatchReference(stillPath:path,time:.zero,label:URL(fileURLWithPath:path).lastPathComponent)
    } else {
      guard Set(o.keys).isSubset(of:["item","time"]),o["time"] != nil else { throw fail("bad_request","reference is {item, time} or {still}") }
      let ref=try item(o["item"])
      _=try FaceEdits.requireFootage(ref,project:ctx.project)
      let content=try seconds(o["time"],"reference.time")
      let t=try timeline(content:content,of:ref)
      // CONTENT time of the reference item (L3b PL-3b-13); the label shows timeline time.
      reference=MatchReference(itemID:ref.id,time:L5BFault.on("rt-ref-timeline") ? t : content,label:FaceColorCommandRouter.referenceLabel(ref,timeline:t))
    }
    return .plan(.init(kind:.matchColor(reference,region),items:Set(list.map(\.id)),effectID:entry?.id,requestedTime:try requested(list),undoName:entry == nil ? "Match Color" : "Change Match Reference"))
  }
  func rematch() throws -> FaceColorRoute {
    let list=try footage(q["items"])
    guard let entry=try matchEntry(try required("effect"),on:list) else { throw fail("unknown_effect","effect") }
    return .plan(.init(kind:.rematch,items:Set(list.map(\.id)),effectID:entry.id,requestedTime:try requested(list),undoName:"Re-match Color"))
  }
  func balance() throws -> FaceColorRoute {
    let list=try footage(q["items"])
    let t: Time?=q["time"] == nil ? try requested(list) : try timeline(content:try seconds(q["time"],"time"),of:list[0])
    return .plan(.init(kind:.balance(try flag("whole_clip",false)),items:Set(list.map(\.id)),requestedTime:t,undoName:"Balance"))
  }
}
