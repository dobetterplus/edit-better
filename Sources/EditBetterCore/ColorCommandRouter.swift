import Foundation
import CoreFoundation

public struct ColorCommandError: Error, CustomStringConvertible {
  public let code: String, message: String
  public init(_ code:String,_ message:String) { self.code=code; self.message=message }
  public var description:String { code + ": " + message }
}
public struct ColorCommandPlan {
  public let operation: EditOperation
  public let result: [String:String]
}
/// WO-07 S0-B: carries a synchronous batch plan onto the main actor the caller is already on (`MainActor.assumeIsolated`).
private struct SynchronousBatchCall: @unchecked Sendable {
  let request: [String:Any], project: Project, context: BatchContext, table: [any BatchChildRouting]
  @MainActor func run() throws -> EditOperation { try CommandBatchPlanner.planSynchronous(request,project:project,context:context,table:table) }
}
/// Pure command builder. The app commits the returned operation once; previews
/// and batch validation use a private Editor and never mutate the host.
public enum ColorCommandRouter {
  /// D3: pair the active conversion with an explicitly chosen Panasonic table.
  /// Selection must agree because the viewer preview store has one conversion override.
  public static func compareConversion(project:Project,selection:Set<UUID>,
    chosen:[ColorPreviewStore.Key:LUTReference] = [:]) throws -> EffectPayload {
    let seq=try Editor.current(project)
    guard !selection.isEmpty else { throw ColorCommandError("unknown_item","Select a camera-log clip to compare") }
    var result:EffectPayload?
    for id in selection.sorted(by:{ $0.uuidString < $1.uuidString }) {
      guard let item=TimelineAccess.item(id,in:seq) else { throw ColorCommandError("unknown_item",id.uuidString) }
      let profile=item.effectiveInputProfile(in:project)
      guard item.hasVideo(in:project),profile.isLog else { throw ColorCommandError("not_video","Compare requires a camera-log video clip") }
      let list=ColorDomains.expanded(item.effects,looks:project.looks)
      guard let b=ColorDomains.boundary(item.effects,profile:profile,looks:project.looks) else {
        throw ColorCommandError("unknown_effect","Choose a conversion before comparing")
      }
      let active=list[b],next:EffectPayload
      func panasonic(_ ref:LUTReference) -> Bool {
        let label=[ref.title,ref.fileName,ref.sourceHint ?? ""].joined(separator:" ").lowercased()
        return ref.inputDomain == .vLog && ref.outputDomain == .rec709 && ref.accepts(profile) && label.contains("panasonic")
      }
      switch active.payload {
      case .customLUT(let ref):
        guard panasonic(ref) else { throw ColorCommandError("lut_missing","Compare needs the Panasonic V-Log LUT you chose; no table is selected automatically") }
        next = .conversion(.ebExactV1)
      case .conversion:
        let remembered=chosen[.init(itemID:id,effectID:active.id)]
        let tables=list.compactMap { row -> LUTReference? in
          if case .customLUT(let ref)=row.payload,panasonic(ref) { return ref };return nil
        }
        let candidates=remembered.map { [$0] } ?? tables
        guard let ref=candidates.first,panasonic(ref),candidates.allSatisfy({ $0 == ref }) else {
          throw ColorCommandError("lut_missing","No unambiguous chosen Panasonic LUT remains for Compare; choose your Panasonic LUT first")
        }
        var enabled=ref;enabled.enabled=true;next = .customLUT(enabled)
      default:throw ColorCommandError("unknown_effect","This entry is not a conversion")
      }
      if let result,result != next { throw ColorCommandError("out_of_bounds","Compare requires selected clips with the same conversion pair") }
      result=next
    }
    return result!
  }
  /// Foundation's JSON parser returns long decimals (JSONSerialization itself writes 0.035
  /// as 0.035000000000000003) as NSDecimalNumber, whose doubleValue is not correctly
  /// rounded (0.03500000000000002), so a typed value differed from the hand control's
  /// (PARITY "chroma gate"). Every such number is re-read from its decimal text with
  /// Swift's correctly rounded parser; integers and booleans are untouched.
  public static func exactNumbers(_ value:Any) -> Any {
    if let decimal=value as? NSDecimalNumber { return NSNumber(value:Double(decimal.description(withLocale:nil)) ?? decimal.doubleValue) }
    if let array=value as? [Any] { return array.map(exactNumbers) }
    if let object=value as? [String:Any] { return object.mapValues(exactNumbers) }
    return value
  }
  public static func object(_ data:Data) throws -> [String:Any] {
    guard data.count <= 1_048_576 else { throw ColorCommandError("bad_request","Request exceeds 1 MB") }
    let decoded:Any
    do { decoded=exactNumbers(try JSONSerialization.jsonObject(with:data)) } catch { throw ColorCommandError("bad_request","Invalid JSON") }
    guard let o=decoded as? [String:Any], (o["v"] as? Int) == 1, o["id"] is String, o["cmd"] is String else { throw ColorCommandError("bad_request","Expected v=1, string id and cmd; maximum 1 MB") }
    return o
  }
  public static func targets(_ request:[String:Any],project:Project,selection:Set<UUID>) throws -> Set<UUID> {
    if let cmd=request["cmd"] as? String, let accepted=CommandKeys.color[cmd], let message=CommandKeys.refusal(request,accepted:accepted) { throw ColorCommandError("bad_request",message) }
    let ids:Set<UUID>
    if request["items"] == nil || request["items"] as? String == "selection" { ids=selection }
    else { ids=try uuids(request["items"]) }
    let sequence=try Editor.current(project)
    for id in ids { guard TimelineAccess.item(id,in:sequence) != nil else { throw ColorCommandError("unknown_item",id.uuidString) } }
    return ids
  }
  public static func uuids(_ value:Any?) throws -> Set<UUID> {
    guard let strings=value as? [String] else { throw ColorCommandError("bad_request","Expected UUID array") }
    return Set(try strings.map { guard let id=UUID(uuidString:$0) else { throw ColorCommandError("unknown_item",$0) }; return id })
  }
  /// `playhead` feeds WO-05's per-item `motion` block (MotionCommandRouter.state; lane 3 fills it).
  public static func state(_ request:[String:Any],project:Project,selection:Set<UUID>,playhead:Time = .zero) throws -> [String:Any] {
    let ids=try targets(request,project:project,selection:selection), seq=try Editor.current(project)
    let items=try ids.sorted { $0.uuidString < $1.uuidString }.map { id -> [String:Any] in
      let item=TimelineAccess.item(id,in:seq)!, profile=item.effectiveInputProfile(in:project)
      let asset:Asset?; if case .asset(let ref)=item.content { asset=project.assets.first{$0.id == ref.assetID} } else { asset=nil }
      let effects=try item.effects.enumerated().map { row,effect -> [String:Any] in
        var o=try JSONSerialization.jsonObject(with:JSONEncoder().encode(effect)) as! [String:Any]
        o["domain"]=ColorDomains.topLevelDomain(row:row,in:item.effects,profile:profile,looks:project.looks).rawValue
        return o
      }
      return ["id":id.uuidString,"name":item.name,"motion":MotionCommandRouter.state(item,project:project,at:playhead),"input_profile":["detected":asset?.inputProfile?.rawValue as Any? ?? NSNull(),"source":asset?.inputProfileSource as Any? ?? NSNull(),"override":asset?.inputProfileOverride?.rawValue as Any? ?? NSNull(),"effective":profile.rawValue],"effects":effects,"boundary":ColorDomains.boundary(item.effects,profile:profile,looks:project.looks) as Any? ?? NSNull()]
    }
    return ["items":items]
  }
  /// `external` (WO-05): plans a `batch` child this router does not know (motion commands), against
  /// the batch's running trial project; nil = not an external command. The batch stays one named step.
  public static func plan(_ request:[String:Any],project:Project,selection:Set<UUID>,lutLookup:(String)->LUTReference?,
    external:([String:Any],Project) throws -> EditOperation? = { _,_ in nil }) throws -> ColorCommandPlan {
    do { return try build(request,project:project,selection:selection,lutLookup:lutLookup,external:external) }
    catch let e as ColorCommandError { throw e }
    catch { throw mapPlanError(error) }
  }
  /// The reply code `plan` gives any non-`ColorCommandError` (WO-07 S0-B: the dispatcher's batch path uses the same table).
  public static func mapPlanError(_ error: Error) -> ColorCommandError {
    let s=String(describing:error); return ColorCommandError(s.contains("bad_path") || error is EffectPathError ? "bad_path" : s.contains("Confirm") ? "domain_mismatch_needs_confirmation" : "out_of_bounds",s)
  }
  private static func build(_ q:[String:Any],project:Project,selection:Set<UUID>,lutLookup:(String)->LUTReference?,
    external:([String:Any],Project) throws -> EditOperation? = { _,_ in nil }) throws -> ColorCommandPlan {
    guard let cmd=q["cmd"] as? String else { throw ColorCommandError("bad_request","Missing cmd") }
    if let accepted=CommandKeys.color[cmd], let message=CommandKeys.refusal(q,accepted:accepted) { throw ColorCommandError("bad_request",message) }
    if cmd == "batch" {
      // WO-07 S0-B (D-B2): the one shared planner, synchronously (a keyer child that needs sampling answers needs_sampling;
      // a matte child is built by KeyerEdits). A child's own error is rethrown unwrapped, so `plan` maps it as before.
      let context=BatchContext(selection:selection,playhead:.zero,editTarget:.zero,selectedEdge:.empty,sequencePath:project.timelineHistory,source:.external)
      let keyer=KeyerBatchChildRouting(document:DocumentBinding(generation:0,revision:0,sequencePath:project.timelineHistory))
      // Every caller of a batch plan is on the main actor (the dispatcher, ebcheck, app self-tests): the planner is @MainActor.
      // Fix round 1 (P2): `plan` stays nonisolated (making it @MainActor ripples into ~40 ebcheck callers), so the isolation
      // is asserted here, explicitly and cheaply: an off-main caller stops at THIS line, never inside the planner.
      dispatchPrecondition(condition:.onQueue(.main))
      do {
        let operation=try withoutActuallyEscaping(lutLookup) { lookup in
          try withoutActuallyEscaping(external) { external in
            let call=SynchronousBatchCall(request:q,project:project,context:context,
              table:[ClosureBatchChildRouting(external),keyer,ColorBatchChildRouting(lutLookup:lookup)])
            return try MainActor.assumeIsolated { try call.run() }
          }
        }
        return .init(operation:operation,result:[:])
      } catch let failure as BatchChildFailure { throw failure.inner ?? ColorCommandError(failure.code,failure.message) }
    }
    if cmd == "set_input_profile" {
      let profile:InputProfile?
      switch q["profile"] as? String { case "auto":profile=nil; case "vlog":profile = .vLog; case "applelog":profile = .appleLog; case "rec709":profile = .rec709; default:throw ColorCommandError("out_of_bounds","Unknown input profile") }
      let assets:Set<UUID>
      if let value=q["assets"] { assets=try uuids(value); for id in assets where !project.assets.contains(where:{$0.id == id}) { throw ColorCommandError("unknown_item",id.uuidString) } }
      else {
        let seq=try Editor.current(project)
        assets=Set(try targets(q,project:project,selection:selection).compactMap { id in
          if let item=TimelineAccess.item(id,in:seq), case .asset(let ref)=item.content { return ref.assetID }; return nil
        })
      }
      guard !assets.isEmpty else { throw ColorCommandError("not_video","No clip assets") }
      var ops:[EditOperation]=[.setInputProfileOverride(assets,profile)]
      var changed=project
      for i in changed.assets.indices where assets.contains(changed.assets[i].id) { changed.assets[i].inputProfileOverride=profile }
      func visit(_ item:TimelineItem) {
        for effect in item.effects where effect.enabled {
          if case .customLUT(let ref)=effect.payload, ref.enabled, !ref.accepts(item.effectiveInputProfile(in:changed)) { ops.append(ColorEdits.setParam(items:[item.id],effectID:effect.id,path:"enabled",value:.bool(false))) }
        }
        switch item.content { case .compound(let s),.storyline(let s):s.items.forEach(visit); default:break }
        item.connected.forEach { visit($0.item) }
      }
      project.root.items.forEach(visit)
      return .init(operation:.named("Set Camera Log",.batch(ops)),result:[:])
    }
    let ids=try targets(q,project:project,selection:selection), seq=try Editor.current(project)
    let video=ids.filter { TimelineAccess.item($0,in:seq)!.hasVideo(in:project) }
    guard !video.isEmpty else { throw ColorCommandError("not_video","No video items") }
    func reference(_ digest:String,profile:InputProfile) throws -> LUTReference {
      guard var ref=lutLookup(digest) else { throw ColorCommandError("lut_missing",digest) }
      if !ref.accepts(profile) {
        guard q["confirm"] as? Bool == true else { throw ColorCommandError("domain_mismatch_needs_confirmation","Pass confirm:true for this LUT input profile") }
        ref.confirmedInputProfile=profile
      }
      return ref
    }
    if cmd == "add_effect" {
      guard let kind=q["kind"] as? String else { throw ColorCommandError("bad_request","Missing kind") }
      let payload:EffectPayload
      if kind == "custom_lut" {
        guard let lut=q["lut"] as? [String:Any], let digest=lut["digest"] as? String else { throw ColorCommandError("lut_missing","A resolved LUT digest is required") }
        payload = .customLUT(try reference(digest,profile:TimelineAccess.item(video.first!,in:seq)!.effectiveInputProfile(in:project)))
      } else if kind == "look" {
        guard let string=q["look"] as? String,let id=UUID(uuidString:string),project.looks.contains(where:{$0.id == id}) else { throw ColorCommandError("unknown_effect","Unknown Look") }; payload = .look(id)
      } else if kind == "core_image" {
        guard let filter=q["filter"] as? String,!filter.isEmpty else { throw ColorCommandError("bad_request","core_image requires filter") }
        payload = .coreImage(filter:filter,parameters:q["parameters"] as? [String:Double] ?? [:])
      } else { payload=try ColorEdits.defaultPayload(kind:kind) }
      let placement:EffectPlacement?
      if let at=q["at"] as? Int { guard at >= 0 else { throw ColorCommandError("out_of_bounds","Negative position") }; placement = .index(at) }
      else { switch q["at"] as? String { case nil:placement=nil; case "top":placement = .top; case "bottom":placement = .bottom; case "above_conversion":placement = .aboveConversion; default:throw ColorCommandError("out_of_bounds","Unknown placement") } }
      var (op,id)=try ColorEdits.add(payload:payload,items:video,project:project,at:placement)
      if kind == "custom_lut",case .customLUT(let lut)=payload {
        var additions=[EditOperation]()
        for itemID in video {
          let item=TimelineAccess.item(itemID,in:seq)!, ref=try reference(lut.digest,profile:item.effectiveInputProfile(in:project))
          additions.append(.addEffect([itemID],Effect(id:id,name:ColorEdits.nextName(kind:kind,in:item),payload:.customLUT(ref)),at:placement ?? ColorEdits.defaultPlacement(for: "custom_lut", effects: item.effects)))
        }
        op = .batch(additions)
      }
      var trial=try Editor(project); try trial.apply(op)
      if let params=q["params"] {
        let next=try build(["cmd":"set_params","items":video.map(\.uuidString),"effect":id.uuidString,"params":params,"confirm":q["confirm"] as Any? ?? false],project:trial.project,selection:selection,lutLookup:lutLookup)
        op = .batch([op,next.operation])
      }
      // Confirm per target, including heterogeneous selections, before publishing.
      if kind == "custom_lut",case .customLUT(let lut)=payload {
        var perItem=[EditOperation]()
        for itemID in video {
          let item=TimelineAccess.item(itemID,in:seq)!, ref=try reference(lut.digest,profile:item.effectiveInputProfile(in:project))
          var effect=Effect(id:id,name:ColorEdits.nextName(kind:kind,in:item),payload:.customLUT(ref))
          if let params=q["params"] as? [String:Any] { for key in params.keys.sorted() { effect=try EffectPath.set(effect,path:key,value:param(params[key]!)) } }
          perItem.append(.addEffect([itemID],effect,at:placement ?? ColorEdits.defaultPlacement(for: "custom_lut", effects: item.effects)))
        }
        op = .batch(perItem)
      }
      return .init(operation:.named("Add Effect",op),result:["effect_id":id.uuidString])
    }
    var pairs=[(UUID,Effect)]()
    for id in video.sorted(by:{$0.uuidString < $1.uuidString}) {
      let item=TimelineAccess.item(id,in:seq)!, effect:Effect?
      if let string=q["effect"] as? String,let eid=UUID(uuidString:string) { effect=item.effects.first{$0.id == eid} }
      else if let spec=q["effect"] as? [String:Any],let kind=spec["kind"] as? String,let nth=spec["nth"] as? Int,nth >= 0 {
        let matches=item.effects.filter{$0.payload.kind == kind}; effect=matches.indices.contains(nth) ? matches[nth] : nil
      } else { throw ColorCommandError("unknown_effect","Expected effect UUID or {kind,nth}; nth is zero-based") }
      if let effect { pairs.append((id,effect)) }
    }
    guard !pairs.isEmpty else { throw ColorCommandError("unknown_effect","Effect not found") }
    var ops=[EditOperation]()
    for (itemID,effect) in pairs {
      let targets:Set<UUID>=[itemID]
      switch cmd {
      case "set_params":
        guard let params=(q["params"] as? [String:Any]).map(flattened),!params.isEmpty else { throw ColorCommandError("bad_request","Missing params") }
        var validated=effect
        for path in params.keys.sorted(by:{ a,b in a == "lut" ? true : b == "lut" ? false : a < b }) {
          if path == "lut" {
            guard case .customLUT = effect.payload else { throw ColorCommandError("bad_path","lut requires Custom LUT effect") }
            guard let digest=params[path] as? String else { throw ColorCommandError("bad_path","lut requires digest string") }
            let ref=try reference(digest,profile:TimelineAccess.item(itemID,in:seq)!.effectiveInputProfile(in:project))
            ops.append(try ColorEdits.replaceLUT(items:targets,effectID:effect.id,reference:ref,project:project)); validated.payload = .customLUT(ref)
          } else {
            let v=try param(params[path]!)
            if path == "enabled",v == .bool(true),case .customLUT(let oldRef)=validated.payload {
              let profile=TimelineAccess.item(itemID,in:seq)!.effectiveInputProfile(in:project)
              if !oldRef.accepts(profile) {
                guard q["confirm"] as? Bool == true else { throw ColorCommandError("domain_mismatch_needs_confirmation","Pass confirm:true for this LUT input profile") }
                var ref=oldRef; ref.confirmedInputProfile=profile
                ops.append(try ColorEdits.replaceLUT(items:targets,effectID:effect.id,reference:ref,project:project))
                validated.payload = .customLUT(ref)
              }
            }
            validated=try EffectPath.set(validated,path:path,value:v)
            ops.append(ColorEdits.setParam(items:targets,effectID:effect.id,path:path,value:v))
          }
        }
      case "move_effect":guard let to=q["to"] as? Int,to >= 0,to < TimelineAccess.item(itemID,in:seq)!.effects.count else { throw ColorCommandError("out_of_bounds","Invalid destination") }; ops.append(ColorEdits.move(items:targets,effectID:effect.id,toIndex:to))
      case "remove_effect":ops.append(ColorEdits.remove(items:targets,effectID:effect.id))
      case "set_enabled":
        guard let b=q["enabled"] as? Bool else { throw ColorCommandError("bad_path","Expected enabled bool") }
        if b,case .customLUT(let oldRef)=effect.payload,!oldRef.accepts(TimelineAccess.item(itemID,in:seq)!.effectiveInputProfile(in:project)) {
          let profile=TimelineAccess.item(itemID,in:seq)!.effectiveInputProfile(in:project)
          guard q["confirm"] as? Bool == true else { throw ColorCommandError("domain_mismatch_needs_confirmation","Pass confirm:true for this LUT input profile") }
          var ref=oldRef; ref.confirmedInputProfile=profile
          ops.append(try ColorEdits.replaceLUT(items:targets,effectID:effect.id,reference:ref,project:project))
        }
        ops.append(ColorEdits.setParam(items:targets,effectID:effect.id,path:"enabled",value:.bool(b)))
      case "rename_effect":guard let name=q["name"] as? String else { throw ColorCommandError("bad_path","Expected name") }; ops.append(ColorEdits.rename(items:targets,effectID:effect.id,name:name))
      case "reset_effect":ops.append(try ColorEdits.reset(items:targets,effectID:effect.id,project:project))
      default:throw ColorCommandError("bad_request","Command is not an edit: "+cmd)
      }
    }
    let operation=EditOperation.named(cmd.replacingOccurrences(of:"_",with:" "),.batch(ops))
    var trial=try Editor(project); try trial.apply(operation)
    return .init(operation:operation,result:[:])
  }
  /// Colon timecodes are non-drop; semicolon timecodes use the same drop-frame
  /// numbering as the application's Timecode.format. Seconds remain seconds.
  public static func time(_ value:Any?,playhead:Time,rate:FrameRate) throws -> Time {
    if value == nil || value as? String == "playhead" { return playhead }
    if let text=value as? String {
      if let seconds=Double(text.trimmingCharacters(in:.whitespacesAndNewlines)) {
        return try time(NSNumber(value:seconds),playhead:playhead,rate:rate)
      }
      let strings=text.replacingOccurrences(of:";",with:":").split(separator:":",omittingEmptySubsequences:false)
      let parts=strings.compactMap { Int64($0) }, fps=Timecode.nominal(rate)
      guard parts.count == 4,parts.allSatisfy({$0 >= 0}),parts[1] < 60,parts[2] < 60,parts[3] < fps,parts[0] < Int64.max/3600/fps else { throw ColorCommandError("out_of_bounds","Invalid HH:MM:SS:FF") }
      let seconds=parts[0]*3600+parts[1]*60+parts[2]
      var frames=seconds*fps+parts[3]
      if text.contains(";") {
        let drop=Timecode.dropped(rate),minutes=parts[0]*60+parts[1]
        guard drop > 0, !(minutes%10 != 0 && parts[2] == 0 && parts[3] < drop) else { throw ColorCommandError("out_of_bounds","Invalid drop-frame label") }
        frames -= drop*(minutes-minutes/10)
      }
      return try rate.time(frames)
    }
    guard let number=value as? NSNumber,CFGetTypeID(number) != CFBooleanGetTypeID() else { throw ColorCommandError("out_of_bounds","Invalid time") }
    let seconds=number.doubleValue
    guard seconds.isFinite,seconds >= 0,seconds < Double(Int64.max)/60000 else { throw ColorCommandError("out_of_bounds","Invalid time") }
    return try Time(Int64((seconds*60000).rounded()),60000)
  }
  /// `{"highlights":{"brightness":-0.08}}` means `{"highlights.brightness":-0.08}` (12/26: Claude sent the grouped form and
  /// was refused). A setting also written the dotted way keeps the dotted value.
  static func flattened(_ params:[String:Any]) -> [String:Any] {
    var out=params.filter { !($0.value is [String:Any]) }
    for (group,value) in params {
      for (key,inner) in value as? [String:Any] ?? [:] where out[group+"."+key] == nil { out[group+"."+key]=inner }
    }
    return out
  }
  public static func param(_ value:Any) throws -> ParamValue {
    if let n=value as? NSNumber { if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }; guard n.doubleValue.isFinite else { throw ColorCommandError("out_of_bounds","Nonfinite number") }; return .number(n.doubleValue) }
    if let s=value as? String { return .string(s) }
    if let points=value as? [[Double]] { return .points(points) }
    throw ColorCommandError("bad_path","Unsupported parameter value")
  }
}
