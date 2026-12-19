@preconcurrency import AVFoundation
import CoreText
import Vision
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// WO-08 §7 (lane 1): what Claude can read. Every command here is read-only (RD-C5: no project bytes, undo depth or
/// `Editor.revision` change); source inspection shares its own keys with the catalog; other reads use CommandKeys.stepThree.
@MainActor public enum ReadCommandRouter: StepThreeRouter {
  nonisolated public static let sourceKeys: [String: Set<String>] = [
    "scan_asset": ["asset", "from_s", "to_s", "every_s", "max_samples"],
    "look_source": ["asset", "time_s", "crop"],
  ]
  public static let names: Set<String> = Set(sourceKeys.keys).union(["list_assets", "timeline", "look", "look_graphic", "find_faces", "transcript_search",
    "sound_word_overlaps"])
  public static let pageSize = 500
  public static func route(_ q: [String: Any], ctx: StepThreeContext) -> StepThreeRoute {
    do {
      switch q["cmd"] as? String ?? "" {
      case "list_assets":
        return .reply(["assets": ctx.project.assets.map { asset -> [String: Any] in
          let kind = asset.generated != nil ? "title" : asset.kind == .audioOnly ? "audio" : asset.kind == .stillImage ? "image" : "video"
          return ["asset": asset.id.uuidString, "name": URL(fileURLWithPath: asset.path).lastPathComponent,
            "kind": kind, "duration_s": seconds(asset.duration), "width": asset.width, "height": asset.height,
            "has_audio": !asset.audioTracks.isEmpty]
        }])
      case "timeline":
        // B10 (Chris 10/18: "I can move the playhead, but none of my tools can read where it is"): the read also says where the
        // playhead is and what is selected, straight from the context the dispatcher hands every router.
        var reply = try timeline(q, project: ctx.project, sequencePath: ctx.sequencePath)
        reply["playhead"] = ["seconds": seconds(ctx.playhead), "timecode": Timecode.format(ctx.playhead, rate: ctx.project.settings.frameRate)]
        reply["selection"] = selection(ctx)
        return .reply(reply)
      case "scan_asset", "look_source": return try source(q, ctx: ctx)
      case "look": return try look(q, ctx: ctx)
      case "look_graphic": return try lookGraphic(q, ctx: ctx)
      case "find_faces": return try findFaces(q, ctx: ctx)
      case "transcript_search": return .reply(try transcriptSearch(q, project: ctx.project, sequencePath: ctx.sequencePath))
      case "sound_word_overlaps":
        let which = q["sequence"] as? String ?? "current"
        guard ["current", "root"].contains(which) else { throw ColorCommandError("out_of_bounds", "sequence must be current or root") }
        return .reply(try SoundWordOverlap.reply(project: ctx.project, sequencePath: which == "root" ? [] : ctx.sequencePath))
      default: return .error(code: "bad_request", message: "Unknown read command")
      }
    } catch let e as ColorCommandError { return .error(code: e.code, message: e.message) }
    catch { return .error(code: "out_of_bounds", message: String(describing: error)) }
  }
  public static func state(_ ctx: StepThreeContext) -> [String: Any] { [:] }
  /// The selected items in timeline order (then any not placed in this sequence), each with the name the turn card uses.
  static func selection(_ ctx: StepThreeContext) -> [[String: Any]] {
    let placedIDs = ((try? TimelineAccess.sequence(ctx.project, path: ctx.sequencePath)).flatMap { try? placed($0) } ?? []).map(\.item.id)
    let ordered = placedIDs.filter(ctx.selection.contains) + ctx.selection.subtracting(placedIDs).sorted { $0.uuidString < $1.uuidString }
    return ordered.map { ["id": $0.uuidString, "name": ClaudeToolCatalog.clipName($0.uuidString, project: ctx.project)] }
  }

  // MARK: RD-01 timeline

  /// One placed item of a sequence, depth-first: a storyline item, then its connected items (and a connected
  /// storyline's own items, at that storyline's lane).
  public struct Placed: Sendable {
    public var item: TimelineItem, start: Time, lane: Int, parent: UUID?
  }
  public static func placed(_ sequence: Sequence) throws -> [Placed] {
    var out: [Placed] = []
    var start = Time.zero
    for item in sequence.items {
      out.append(Placed(item: item, start: start, lane: 0, parent: nil))
      for c in item.connected {
        let at = try start + c.anchor
        out.append(Placed(item: c.item, start: at, lane: c.lane, parent: item.id))
        if case .storyline(let inner) = c.item.content {
          var t = try at - c.item.sequenceIn
          for child in inner.items {
            let end = try t + child.duration
            if end > at, try t < at + c.item.duration { out.append(Placed(item: child, start: max(t, at), lane: c.lane, parent: c.item.id)) }
            t = end
          }
        }
      }
      start = try start + item.duration
    }
    return out
  }
  static func seconds(_ t: Time) -> Double { Double(t.value) / Double(t.timescale) }
  static func rateValue(_ r: FrameRate) -> Double { Double(r.numerator) / Double(r.denominator) }
  static func kind(_ item: TimelineItem, project: Project) -> String {
    switch item.content {
    case .gap: return "gap"
    case .compound: return "compound"
    case .storyline: return "storyline"
    case .title: return "title"
    case .asset(let clip):
      guard let asset = project.assets.first(where: { $0.id == clip.assetID }) else { return "clip" }
      if asset.generated != nil { return "motion graphic" }
      if asset.kind == .audioOnly || clip.components == .audioOnly { return "audio" }
      return asset.kind == .stillImage ? "still" : "clip"
    }
  }
  static func fades(_ pair: FadePair?) -> [String: Any]? {
    guard let pair, pair.fadeIn != nil || pair.fadeOut != nil else { return nil }
    var out: [String: Any] = [:]
    if let f = pair.fadeIn { out["in"] = seconds(f.length) }
    if let f = pair.fadeOut { out["out"] = seconds(f.length) }
    return out
  }
  static func row(_ p: Placed, project: Project, sequence: Sequence, full: Bool) throws -> [String: Any] {
    let rate = project.settings.frameRate, item = p.item
    let end = try p.start + item.duration
    var row: [String: Any] = [
      "id": item.id.uuidString, "name": item.name, "kind": kind(item, project: project), "lane": p.lane,
      "start": seconds(p.start), "end": seconds(end), "start_tc": Timecode.format(p.start, rate: rate), "end_tc": Timecode.format(end, rate: rate),
      "enabled": item.enabled,
    ]
    if let parent = p.parent { row["parent"] = parent.uuidString }
    if !item.effects.isEmpty {
      row["effects"] = item.effects.map { e -> [String: Any] in
        var out: [String: Any] = ["id": e.id.uuidString, "kind": e.payload.kind, "name": e.name]
        if !e.enabled { out["enabled"] = false }
        if full, let data = try? JSONEncoder().encode(e.payload), let params = try? JSONSerialization.jsonObject(with: data) { out["params"] = params }
        return out
      }
    }
    if !item.animation.isEmpty { row["animated"] = item.animation.filter { !$0.keys.isEmpty }.map(\.path.rawValue).sorted() }
    if let v = fades(item.videoFades) { row["video_fades"] = v }
    if let a = fades(item.audioFades) { row["audio_fades"] = a }
    let edges = sequence.transitions.compactMap { t -> [String: Any]? in
      let edge = t.incoming == item.id ? "start" : t.outgoing == item.id ? "end" : nil
      guard let edge else { return nil }
      return ["kind": t.motion == .whip ? "whip" : t.kind.rawValue, "edge": edge, "duration": seconds(t.duration)]
    }
    if !edges.isEmpty { row["transitions"] = edges }
    if let caption = item.captionSource { row["caption_source"] = caption }
    if case .title(let title) = item.content, let data = try? JSONEncoder().encode(title), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      row["title"] = object["lines"] ?? object
    }
    guard case .asset(let clip) = item.content, let asset = project.assets.first(where: { $0.id == clip.assetID }) else { return row }
    row["file"] = URL(fileURLWithPath: asset.path).lastPathComponent
    if asset.kind != .stillImage {
      row["source_in"] = seconds(try clip.sourceIn + RetimeMap.content(clip.retime, atLocal: .zero))
      row["source_out"] = seconds(try clip.sourceIn + RetimeMap.content(clip.retime, atLocal: item.duration))
    }
    if asset.kind != .stillImage && (asset.kind == .audioOnly || asset.kind == .videoAudio) && clip.components != .videoOnly {
      row["role"] = (clip.effectiveRole(in: project) ?? asset.role).rawValue
      row["audio_tracks"] = clip.enabledAudioTracks
      row["volume_db"] = clip.volumeDB
      if let keys = clip.volumeKeys, !keys.isEmpty { row["volume_keys"] = keys.count }
      let tracks = clip.enabledAudioTracks.sorted()
      if !tracks.isEmpty {
        if TranscriptMedia.current(asset: asset, tracks: tracks) != nil { row["transcript"] = "yes" }
        else { row["transcript"] = TranscriptMedia.status(asset: asset, tracks: tracks) == "transcribe this track selection" ? "no" : "file changed" }
      }
    }
    if asset.kind != .audioOnly { row["input_profile"] = item.effectiveInputProfile(in: project).rawValue }
    if asset.alpha != nil { row["alpha"] = asset.alpha!.rawValue }
    if let g = asset.generated {
      var values: [String: Any] = [:]
      for (k, v) in g.values {
        switch v {
        case .string(let s): values[k] = s
        case .number(let n): values[k] = n
        case .boolean(let b): values[k] = b
        case .color(let c): values[k] = c
        }
      }
      row["generated"] = ["purpose": g.purpose.rawValue, "values": values, "seconds": g.seconds]
    }
    return row
  }
  public static func timeline(_ q: [String: Any], project: Project, sequencePath: [UUID]) throws -> [String: Any] {
    let which = q["sequence"] as? String ?? "current"
    guard ["current", "root"].contains(which) else { throw ColorCommandError("out_of_bounds", "sequence must be current or root") }
    let path = which == "root" ? [] : sequencePath
    let sequence = try TimelineAccess.sequence(project, path: path)
    let detail = q["detail"] as? String ?? "summary"
    guard ["summary", "full"].contains(detail) else { throw ColorCommandError("out_of_bounds", "detail must be summary or full") }
    var all = try placed(sequence)
    if let range = q["range"] {
      guard let pair = range as? [NSNumber], pair.count == 2, pair[0].doubleValue.isFinite, pair[1].doubleValue.isFinite, pair[0].doubleValue <= pair[1].doubleValue else {
        throw ColorCommandError("out_of_bounds", "range must be [start, end] in seconds")
      }
      let a = pair[0].doubleValue, b = pair[1].doubleValue
      all = all.filter { p in let s = seconds(p.start), e = s + seconds(p.item.duration); return e > a && s < b || (s == a && e == a) }
    }
    let pages = max(1, (all.count + pageSize - 1) / pageSize)
    let page = try whole(q["page"], 1...pages, default: 1, "page must be 1 to \(pages)")
    let slice = all.dropFirst((page - 1) * pageSize).prefix(pageSize)
    let rate = project.settings.frameRate
    let duration = try sequence.duration
    return [
      "canvas": ["width": project.settings.width, "height": project.settings.height, "rate": rateValue(rate)],
      "sequence": which, "in_compound": !path.isEmpty, "duration": seconds(duration), "duration_tc": Timecode.format(duration, rate: rate),
      "page": page, "pages": pages, "count": all.count,
      "items": try slice.map { try row($0, project: project, sequence: sequence, full: detail == "full") },
    ]
  }

  // MARK: RD-02 look

  /// Sol 10/7 HIGH (ReadCommandRouter:180): every number a read row turns into an Int / Int64 / Time is checked
  /// BEFORE the conversion (a huge finite value like 1e100 trapped `Int64(…)` and crashed the app). A whole number in
  /// `range`, else `out_of_bounds`; NaN, ±inf, fractions, booleans and anything past Int64 are refused first.
  public static func whole(_ value: Any?, _ range: ClosedRange<Int>, default fallback: Int, _ message: String) throws -> Int {
    guard let value else { return fallback }
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { throw ColorCommandError("out_of_bounds", message) }
    let d = n.doubleValue
    guard d.isFinite, d == d.rounded(), d >= Double(range.lowerBound), d <= Double(range.upperBound) else { throw ColorCommandError("out_of_bounds", message) }
    return Int(d)
  }
  /// The longest time a read accepts, in seconds (~11.6 days; Chris's longest film is 30 min). Keeps `seconds × 10⁶`
  /// far inside Int64 (9.2 × 10¹⁸) and the frame arithmetic inside its own overflow checks.
  public static let maxSeconds = 1_000_000.0
  static func size(_ value: Any?) throws -> Int {
    if let name = value as? String, let edge = ["small": 640, "medium": 1280, "large": 1920][name] { return edge }
    return try whole(value, 640...1920, default: 1280, "size must be a whole number from 640 to 1920 (long edge)")
  }
  static func time(_ value: Any?, ctx: StepThreeContext) throws -> Time {
    if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
      let d = n.doubleValue
      guard d.isFinite, d >= 0, d <= maxSeconds else { throw ColorCommandError("out_of_bounds", "time must be 0 or more seconds, inside the timeline") }
      return try EditCommandRouter.frameTime(seconds: d, rate: ctx.project.settings.frameRate)
    }
    return try ColorCommandRouter.time(value, playhead: ctx.playhead, rate: ctx.project.settings.frameRate)
  }
  nonisolated public static func png(_ image: CGImage) throws -> Data {
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw ColorCommandError("internal_error", "PNG encoder unavailable") }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw ColorCommandError("internal_error", "PNG encode failed") }
    return data as Data
  }
  static func look(_ q: [String: Any], ctx: StepThreeContext) throws -> StepThreeRoute {
    let edge = try size(q["size"]), at = try time(q["time"], ctx: ctx)
    if let c = q["captions"], !(c is Bool) { throw ColorCommandError("bad_request", "captions must be true or false") }
    let captions = q["captions"] as? Bool ?? true
    let project = ctx.project, rate = project.settings.frameRate
    guard at < (try TimelineAccess.sequence(project, path: ctx.sequencePath).duration) else { throw ColorCommandError("out_of_bounds", "time is past the end of the timeline") }
    guard let host = ctx.host else { throw ColorCommandError("not_available", "No picture renderer here") }
    return .async { @MainActor in
      let image = try await host.s3Render(project: project, at: at, maxEdge: edge, captions: captions)
      return .reply(["png": try png(image).base64EncodedString(), "time": seconds(at), "tc": Timecode.format(at, rate: rate),
        "size": [image.width, image.height]])
    }
  }

  // Source inspection never builds a timeline or asks the renderer for a picture.
  static func source(_ q: [String: Any], ctx: StepThreeContext) throws -> StepThreeRoute {
    let scan = q["cmd"] as? String == "scan_asset"
    if let message = CommandKeys.refusal(q, accepted: sourceKeys[scan ? "scan_asset" : "look_source"]!) {
      throw ColorCommandError("bad_request", message)
    }
    guard let id = (q["asset"] as? String).flatMap(UUID.init(uuidString:)),
      var asset = ctx.project.assets.first(where: { $0.id == id }) else {
      throw ColorCommandError("not_found", "asset must be an imported asset ID from list_assets")
    }
    if let upright = MediaImporter.displaySize(of: asset) {
      asset.width = upright.width; asset.height = upright.height
    }
    guard asset.kind != .audioOnly, asset.generated == nil, asset.width > 0, asset.height > 0 else {
      throw ColorCommandError("not_video", "That asset has no source picture")
    }
    guard asset.status == .online else { throw ColorCommandError("not_available", "That source is offline") }
    func number(_ key: String, fallback: Double? = nil) throws -> Double {
      if q[key] == nil, let fallback { return fallback }
      guard let n = q[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
        n.doubleValue.isFinite, n.doubleValue >= 0, n.doubleValue <= maxSeconds else {
        throw ColorCommandError("out_of_bounds", "\(key) must be finite, nonnegative seconds")
      }
      return n.doubleValue
    }
    let duration = seconds(asset.duration)
    let from = try number(scan ? "from_s" : "time_s", fallback: scan ? 0 : nil)
    let to = try scan ? number("to_s", fallback: duration) : from
    let every = try scan ? number("every_s", fallback: 4) : 1
    let count = try whole(q["max_samples"], 1...120, default: 40, "max_samples must be a whole number from 1 to 120")
    guard every >= 1, from < duration, (!scan || (to > from && to <= duration)) else {
      throw ColorCommandError("out_of_bounds", "Use a source range inside the asset, with every_s at least 1")
    }
    var crop: CGRect?
    if let value = q["crop"] {
      guard let values = value as? [NSNumber], values.count == 4,
        values.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite }),
        values[0].doubleValue >= 0, values[1].doubleValue >= 0,
        values[2].doubleValue >= 1, values[3].doubleValue >= 1,
        values[0].doubleValue + values[2].doubleValue <= Double(asset.width),
        values[1].doubleValue + values[3].doubleValue <= Double(asset.height) else {
        throw ColorCommandError("out_of_bounds", "crop must be [x,y,width,height] inside the upright source pixels (top-left origin)")
      }
      crop = CGRect(x: values[0].doubleValue, y: values[1].doubleValue,
        width: values[2].doubleValue, height: values[3].doubleValue).integral
    }
    return .async {
      let reply = try await SourceInspection.read(asset, scan: scan, from: from, to: to, every: every, limit: count, crop: crop)
      return .reply(reply.value)
    }
  }

  // MARK: graphic inspection

  static func lookGraphic(_ q:[String:Any],ctx:StepThreeContext) throws -> StepThreeRoute {
    guard let text=q["item"] as? String,let id=UUID(uuidString:text) else { throw ColorCommandError("bad_request","item must be a graphic clip id") }
    let width=try whole(q["size"],640...1280,default:1280,"size must be a whole number from 640 to 1280 (sheet width)")
    guard let host=ctx.host,let capture=host as? any GraphicPreviewHost else { throw ColorCommandError("not_available","Graphic inspection needs the app's preview capture") }
    let (item,asset)=try MotionGraphicActions.generatedClip(id,project:ctx.project)
    let sequence=try TimelineAccess.sequence(ctx.project,path:ctx.sequencePath)
    guard item.enabled,let placement=try placed(sequence).first(where:{$0.item.id == id}) else {
      throw ColorCommandError("not_available","That graphic is not visible in this timeline")
    }
    let rate=ctx.project.settings.frameRate
    var times:[Time]=[]
    if let marks=asset.buildMarks {
      let entry=try placement.start + marks.buildIn
      let entryFrame=try rate.floor(entry)
      let first=try entryFrame < entry ? entryFrame + rate.frame : entryFrame
      let last=try rate.floor(min(placement.start + item.duration - rate.frame,placement.start + item.duration - asset.duration + marks.buildOut))
      guard first <= last else { throw ColorCommandError("not_available","This trim has no fully settled graphic frame; lengthen it before judging its edges") }
      let middle=try rate.floor(first + (last - first).scaled(by:1,over:2))
      times=[first,middle,last]
    }
    let (_,plan)=try MotionGraphicActions.changePlan(item:id,explicit:[:],host:host)
    let project=ctx.project,path=ctx.sequencePath
    let binding=(host as? MasterPlanHost)?.masterDocument
    return .async { @MainActor in
      @MainActor func current() throws {
        guard capture.graphicInspectionCurrent(project:project,binding:binding,asset:asset.id,values:plan.values) else { throw ColorCommandError("stale_look","The timeline changed while I looked; looking again is required.") }
      }
      let frames=try await capture.captureGraphic(project:project,item:id,plan:plan,times:times,maxEdge:width/3)
      try current()
      guard frames.count == 3 else { throw ColorCommandError("internal_error","Graphic inspection did not return all three pictures") }
      let renderPlan=try RenderPlan.make(project,sequencePath:path)
      let canvas=CGRect(x:0,y:0,width:project.settings.width,height:project.settings.height)
      let placements=try placed(sequence)
      var rows:[[String:Any]]=[]
      for (index,frame) in frames.enumerated() {
        let alpha=try graphicAlpha(frame.graphic,item:id,at:frame.time,plan:renderPlan)
        var faces:[[String:Any]]=[]
        for footage in placements where footage.item.enabled && footage.start <= frame.time {
          guard frame.time < (try footage.start + footage.item.duration) else { continue }
          guard case .asset(let clip)=footage.item.content,let camera=project.assets.first(where:{$0.id == clip.assetID}),camera.generated == nil,
            camera.kind == .videoAudio || camera.kind == .videoOnly || camera.kind == .stillImage,
            clip.components != .audioOnly else { continue }
          let (picture,local)=try footageProject(project,item:footage,at:frame.time)
          let original: CGImage
          do { original=try await host.s3Render(project:picture,at:local,maxEdge:1280,captions:false) }
          catch { throw EditError.invalid("Graphic face-frame capture failed at timeline \(frame.time.cmTime.seconds)s for footage \(footage.item.id): \(error)") }
          var found=try await FaceFinder.faces(in:original)
          try current()
          if ProcessInfo.processInfo.environment["EDITBETTER_PARITY_SELFTEST"] == "1",
            ProcessInfo.processInfo.environment["EB_GFX4_FAULT"] == "drop-faces" { found=[] }
          for face in found {
            let box=try displayedBox(face.box,item:footage.item.id,at:frame.time,plan:renderPlan)
            guard !box.isNull,!box.isEmpty else { continue }
            faces.append(["item":footage.item.id.uuidString,"box":FaceFinder.topLeft(CGRect(x:box.minX/canvas.width,y:box.minY/canvas.height,width:box.width/canvas.width,height:box.height/canvas.height)),
              "confidence":face.confidence,"graphic_overlap":try alphaTouches(alpha,box:box,canvas:canvas)])
          }
        }
        let captions=project.captions?.enabled == true
        let captionBox=CGRect(x:0,y:0,width:canvas.width,height:canvas.height/5)
        let captionOverlap=captions ? try alphaTouches(alpha,box:captionBox,canvas:canvas) : false
        rows.append(["phase":["in","middle","out"][index],"time":seconds(frame.time),"tc":Timecode.format(frame.time,rate:rate),
          "faces":faces,"face_overlap":faces.contains{$0["graphic_overlap"] as? Bool == true},
          "caption_overlap":captionOverlap])
      }
      try current()
      let w=frames[0].image.width,h=frames[0].image.height
      guard let sheet=CGContext(data:nil,width:w*3,height:h,bitsPerComponent:8,bytesPerRow:w*12,
        space:frames[0].image.colorSpace ?? CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ColorCommandError("internal_error","Contact sheet buffer unavailable") }
      for (index,frame) in frames.enumerated() { sheet.draw(frame.image,in:CGRect(x:index*w,y:0,width:w,height:h)) }
      guard let image=sheet.makeImage() else { throw ColorCommandError("internal_error","Contact sheet unavailable") }
      return .reply(["item":id.uuidString,"png":try png(image).base64EncodedString(),"size":[image.width,image.height],"frames":rows,
        "note":"Left to right: settled in, middle, out. Face boxes are displayed-frame fractions, top-left origin. Inspect clipping, readability and style in the pictures."])
    }
  }

  /// The same fitted picture and evaluated motion used by the compositor, including punch-ins.
  static func graphicNodePath(_ id:UUID,nodes:[RenderNode]) -> [RenderNode]? {
    for node in nodes {
      if node.itemID == id { return [node] }
      if let path=graphicNodePath(id,nodes:node.children) { return [node]+path }
    }
    return nil
  }
  static func inspectionGeometry(_ node:RenderNode,at:Time,plan:RenderPlan) throws -> (CGRect,Transform,CGAffineTransform) {
    let canvas=CGRect(x:0,y:0,width:plan.settings.width,height:plan.settings.height)
    let size=node.segmentOrder.flatMap { order in plan.segments.first(where:{$0.order == order}) }.map {
      let size=MediaImporter.displaySize(of:$0.asset) ?? (width:$0.asset.width,height:$0.asset.height)
      return MotionModel.fittedPicture(width:size.width,height:size.height,canvas:canvas.size)
    } ?? canvas.size
    let picture=CGRect(x:(canvas.width-size.width)/2,y:(canvas.height-size.height)/2,width:size.width,height:size.height)
    let t=try MetalFrameEngine.motionTransform(node,at:at,preview:nil,picture:picture.size)
    let matrix=CGAffineTransform(translationX:-canvas.midX,y:-canvas.midY)
      .concatenating(CGAffineTransform(scaleX:t.scaleX,y:t.scaleY))
      .concatenating(CGAffineTransform(rotationAngle:t.rotation * .pi/180))
      .concatenating(CGAffineTransform(translationX:canvas.midX+t.x,y:canvas.midY+t.y))
    return (picture,t,matrix)
  }
  static func displayedBox(_ box:[Double],item:UUID,at:Time,plan:RenderPlan) throws -> CGRect {
    guard box.count == 4,let path=graphicNodePath(item,nodes:plan.roots),let node=path.last else { return .null }
    let (picture,_,_)=try inspectionGeometry(node,at:at,plan:plan)
    var rect=CGRect(x:picture.minX+box[0]*picture.width,y:picture.minY+(1-box[1]-box[3])*picture.height,width:box[2]*picture.width,height:box[3]*picture.height)
    let canvas=CGRect(x:0,y:0,width:plan.settings.width,height:plan.settings.height)
    for node in path.reversed() {
      let (p,t,m)=try inspectionGeometry(node,at:at,plan:plan)
      guard t.opacity>0 else { return .null }
      rect=rect.intersection(CGRect(x:p.minX+t.cropLeft,y:p.minY+t.cropBottom,width:max(0,p.width-t.cropLeft-t.cropRight),height:max(0,p.height-t.cropTop-t.cropBottom))).applying(m).intersection(canvas)
    }
    return rect
  }
  static func graphicAlpha(_ image:CGImage,item:UUID,at:Time,plan:RenderPlan) throws -> CIImage {
    guard let path=graphicNodePath(item,nodes:plan.roots),let node=path.last else { throw ColorCommandError("not_found","Graphic picture is absent") }
    let canvas=CGRect(x:0,y:0,width:plan.settings.width,height:plan.settings.height)
    let (picture,_,_)=try inspectionGeometry(node,at:at,plan:plan)
    var alpha=CIImage(cgImage:image).transformed(by:CGAffineTransform(scaleX:picture.width/CGFloat(image.width),y:picture.height/CGFloat(image.height)))
      .transformed(by:CGAffineTransform(translationX:picture.minX,y:picture.minY))
    for node in path.reversed() {
      let (p,t,m)=try inspectionGeometry(node,at:at,plan:plan)
      if t.opacity<=0 { alpha=CIImage.empty();break }
      alpha=alpha.cropped(to:CGRect(x:p.minX+t.cropLeft,y:p.minY+t.cropBottom,width:max(0,p.width-t.cropLeft-t.cropRight),height:max(0,p.height-t.cropTop-t.cropBottom)))
        .transformed(by:m).cropped(to:canvas)
    }
    return alpha.cropped(to:canvas)
  }
  static func alphaTouches(_ mask:CIImage,box:CGRect,canvas:CGRect) throws -> Bool {
    let rect=box.intersection(canvas).integral
    guard !rect.isNull,!rect.isEmpty else { return false }
    guard let cropped=CIContext().createCGImage(mask,from:rect,format:.RGBA8,colorSpace:CGColorSpace(name:CGColorSpace.sRGB)!),
      let bytes=cropped.dataProvider?.data,let p=CFDataGetBytePtr(bytes) else { throw ColorCommandError("internal_error","Graphic overlap pixels unavailable") }
    for y in 0..<cropped.height { for x in 0..<cropped.width where p[y*cropped.bytesPerRow+x*4+3]>0 { return true } }
    return false
  }

  // MARK: RD-03 find_faces

  /// The footage picture for faces: that item's ORIGINAL media at that time, alone, upright, before fit and transform,
  /// no grade; a log clip goes through the exact conversion (`eb_exact_v1`, WO-04) so Vision sees a normal picture.
  public static func footageProject(_ project: Project, item p: Placed, at t: Time) throws -> (Project, Time) {
    guard case .asset(let clip) = p.item.content, let asset = project.assets.first(where: { $0.id == clip.assetID }),
      asset.kind == .videoAudio || asset.kind == .videoOnly || asset.kind == .stillImage, asset.width > 0, asset.height > 0 else {
      throw ColorCommandError("not_video", "That item has no picture")
    }
    guard t >= p.start, t < (try p.start + p.item.duration) else { throw ColorCommandError("time_outside_item", "That time isn't inside the clip") }
    let rate = project.settings.frameRate
    let sourceRate = asset.frameRate ?? rate
    var picture = Project(name: "faces")
    picture.settings = Settings(width: asset.width, height: asset.height, frameRate: sourceRate)
    picture.settings.colorSpace = project.settings.colorSpace
    var a = asset; a.generated = nil
    picture.assets = [a]
    let offset = try rate.floor(t - p.start)   // the frame showing at t (sources must sit on the project's frame grid)
    var item = TimelineItem(name: "footage", duration: try sourceRate.time(1), content: .asset(AssetClip(assetID: asset.id,
      sourceIn: asset.kind == .stillImage ? .zero : try sourceRate.floor(clip.sourceIn + RetimeMap.content(clip.retime, atLocal: offset)), components: .videoOnly)))
    if p.item.effectiveInputProfile(in: project).isLog { item.effects = [Effect(name: "Exact conversion", payload: .conversion(.ebExactV1))] }
    picture.root.items = [item]
    return (picture, .zero)
  }
  static func findFaces(_ q: [String: Any], ctx: StepThreeContext) throws -> StepThreeRoute {
    guard let text = q["item"] as? String, let id = UUID(uuidString: text) else { throw ColorCommandError("bad_request", "item must be a clip id") }
    let sequence = try TimelineAccess.sequence(ctx.project, path: ctx.sequencePath)
    guard let p = try placed(sequence).first(where: { $0.item.id == id }) else { throw ColorCommandError("not_found", "No clip with that id in this timeline") }
    let end = try p.start + p.item.duration
    let at = try q["time"] == nil ? (ctx.playhead >= p.start && ctx.playhead < end ? ctx.playhead : p.start) : time(q["time"], ctx: ctx)
    let (picture, local) = try footageProject(ctx.project, item: p, at: at)
    guard let host = ctx.host else { throw ColorCommandError("not_available", "No picture renderer here") }
    let rate = ctx.project.settings.frameRate
    return .async { @MainActor in
      let image = try await host.s3Render(project: picture, at: local, maxEdge: 1280, captions: false)
      let faces = try await FaceFinder.faces(in: image)
      return .reply(["item": id.uuidString, "time": seconds(at), "tc": Timecode.format(at, rate: rate),
        "faces": faces.map { ["box": $0.box, "confidence": $0.confidence] },
        "note": "Boxes are [x, y, width, height] as fractions of the clip's own picture, top-left origin, y down; ×100 for set_focus percent."])
    }
  }

  // MARK: RD-04 transcript_search

  /// One normalized token and the heard words it came from.
  public struct Token: Equatable, Sendable { public var text: String, words: ClosedRange<Int> }
  static let units: [String: Int] = ["zero": 0, "oh": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
    "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19]
  static let tens: [String: Int] = ["twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90]
  /// Lowercase; apostrophes and punctuation dropped; hyphens split words ("twenty-six" = "twenty six").
  public static func pieces(_ word: String) -> [String] {
    let lowered = word.lowercased().replacingOccurrences(of: "’", with: "").replacingOccurrences(of: "'", with: "")
    var out: [String] = [], current = ""
    for ch in lowered {
      if ch.isLetter || ch.isNumber { current.append(ch) }
      else if ch == "," && !current.isEmpty && current.allSatisfy(\.isNumber) { continue }   // 1,200 = 1200
      else if !current.isEmpty { out.append(current); current = "" }
    }
    if !current.isEmpty { out.append(current) }
    return out
  }
  /// Words → tokens, with spelled numbers 0…9,999 folded into digits ("twenty six" = "26", "one thousand two hundred" = "1200").
  public static func tokens(_ words: [String]) -> [Token] {
    var raw: [(String, Int)] = []
    for (i, w) in words.enumerated() { for p in pieces(w) { raw.append((p, i)) } }
    var out: [Token] = [], i = 0
    func isNumberWord(_ s: String) -> Bool { units[s] != nil || tens[s] != nil || s == "hundred" || s == "thousand" }
    while i < raw.count {
      let (s, w) = raw[i]
      guard units[s] != nil || tens[s] != nil else { out.append(Token(text: s, words: w...w)); i += 1; continue }
      var total = 0, current = 0, j = i, last = w
      while j < raw.count {
        let t = raw[j].0
        if let u = units[t] { if current % 10 != 0 || (current > 0 && current < 20) { break }; current += u }
        else if let d = tens[t] { if current % 100 != 0 { break }; current += d }
        else if t == "hundred" { guard current > 0, current < 10 else { break }; current *= 100 }
        else if t == "thousand" { guard current > 0, current < 10, total == 0 else { break }; total = current * 1000; current = 0 }
        else if t == "and", j + 1 < raw.count, isNumberWord(raw[j + 1].0), current >= 100 || total > 0 { j += 1; continue }
        else { break }
        last = raw[j].1; j += 1
      }
      out.append(Token(text: String(total + current), words: w...last)); i = max(j, i + 1)
    }
    return out
  }
  public struct Match: Sendable { public var first: Int, last: Int }
  /// Every place the query's tokens appear consecutively in the heard tokens.
  public static func matches(query: String, heard: [String]) -> [Match] {
    let q = tokens(query.split(whereSeparator: \.isWhitespace).map(String.init)).map(\.text)
    let h = tokens(heard)
    guard !q.isEmpty, h.count >= q.count else { return [] }
    var out: [Match] = []
    for start in 0...(h.count - q.count) where (0..<q.count).allSatisfy({ h[start + $0].text == q[$0] }) {
      out.append(Match(first: h[start].words.lowerBound, last: h[start + q.count - 1].words.upperBound))
    }
    return out
  }
  public static func transcriptSearch(_ q: [String: Any], project: Project, sequencePath: [UUID]) throws -> [String: Any] {
    guard let text = q["text"] as? String, !text.trimmingCharacters(in: .whitespaces).isEmpty else { throw ColorCommandError("bad_request", "text must be the words to find") }
    let which = q["sequence"] as? String ?? "current"
    guard ["current", "root"].contains(which) else { throw ColorCommandError("out_of_bounds", "sequence must be current or root") }
    var itemFilter: Set<UUID>?
    if let items = q["items"] {
      guard let list = items as? [String] else { throw ColorCommandError("bad_request", "items must be clip ids") }
      itemFilter = Set(try list.map { guard let id = UUID(uuidString: $0) else { throw ColorCommandError("bad_request", "items must be clip ids") }; return id })
    }
    let max = try whole(q["max"], 1...200, default: 20, "max must be 1 to 200")
    let path = which == "root" ? [] : sequencePath
    let heard = CaptionLayout.heardWords(project: project, sequencePath: path, items: itemFilter)
    guard !heard.isEmpty else {
      let sequence = try TimelineAccess.sequence(project, path: path)
      let clips = try placed(sequence).compactMap { p -> String? in
        guard case .asset(let c) = p.item.content, project.assets.first(where: { $0.id == c.assetID })?.kind != .stillImage else { return nil }
        return itemFilter == nil || itemFilter!.contains(p.item.id) ? p.item.id.uuidString : nil
      }
      throw ColorCommandError("not_transcribed", "No heard clip here has a transcript yet: " + clips.prefix(20).joined(separator: ", "))
    }
    let rate = project.settings.frameRate
    let found = matches(query: text, heard: heard.map(\.word.text)).prefix(max).map { m -> [String: Any] in
      let words = Array(heard[m.first...m.last])
      return ["start": seconds(words.first!.start), "end": seconds(words.last!.end), "start_tc": Timecode.format(words.first!.start, rate: rate),
        "item": words.first!.itemID.uuidString, "words": words.map(\.word.text).joined(separator: " "), "word_ids": words.map(\.word.id),
        "confidence": words.compactMap(\.word.confidence).min() as Any? ?? NSNull()]
    }
    return ["matches": found, "count": found.count]
  }
}

/// Request-local source reader: same AVFoundation upright image path as ThumbnailService, without its 240px cache
/// or any audio timing rewrite. Decode only the requested samples; keep OCR/encoding off the main actor.
private enum SourceInspection {
  struct Reply: @unchecked Sendable { let value: [String: Any] }
  struct Line {
    let text: String, box: [Double]
    var confidence: Float, start: Double, end: Double
    var json: [String: Any] { ["t": start, "to_s": end, "text": text, "box": box, "conf": confidence] }
  }
  static func resized(_ image: CGImage, edge: Int) throws -> CGImage {
    let scale = min(1, Double(edge) / Double(max(image.width, image.height)))
    if scale == 1 { return image }
    let w = max(1, Int((Double(image.width) * scale).rounded()))
    let h = max(1, Int((Double(image.height) * scale).rounded()))
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw RenderError.missingFrame }
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    guard let result = ctx.makeImage() else { throw RenderError.missingFrame }
    return result
  }
  static func ocr(_ image: CGImage, region: CGRect, at time: Double) throws -> [Line] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
    return (request.results ?? []).compactMap { observation in
      guard let text = observation.topCandidates(1).first else { return nil }
      let b = observation.boundingBox
      return Line(text: text.string,
        box: [region.minX + b.minX * region.width, region.minY + (1 - b.maxY) * region.height,
          b.width * region.width, b.height * region.height],
        confidence: text.confidence, start: time, end: time)
    }
  }
  static func sheet(_ images: [CGImage], labels: [String]) throws -> CGImage {
    let columns = min(6, images.count), cellW = 320, cellH = 204
    let w = columns * cellW, h = ((images.count + columns - 1) / columns) * cellH
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw RenderError.missingFrame }
    ctx.setFillColor(CGColor(gray: 0.06, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    for (i, image) in images.enumerated() {
      let x = (i % columns) * cellW, y = h - (i / columns + 1) * cellH
      let fit = min(Double(cellW - 4) / Double(image.width), 180.0 / Double(image.height))
      let iw = Double(image.width) * fit, ih = Double(image.height) * fit
      ctx.draw(image, in: CGRect(x: Double(x) + (Double(cellW) - iw) / 2, y: Double(y + 24) + (180 - ih) / 2, width: iw, height: ih))
      let label = NSAttributedString(string: labels[i], attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Menlo" as CFString, 14, nil),
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)])
      ctx.textPosition = CGPoint(x: x + 6, y: y + 7)
      CTLineDraw(CTLineCreateWithAttributedString(label), ctx)
    }
    guard let image = ctx.makeImage() else { throw RenderError.missingFrame }
    return image
  }
  static func read(_ asset: Asset, scan: Bool, from: Double, to: Double, every: Double, limit: Int, crop: CGRect?) async throws -> Reply {
    let started = ProcessInfo.processInfo.systemUptime
    let url = URL(fileURLWithPath: asset.path)
    let pin = MediaProtection.shared.pin([url]); defer { pin.release() }
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
    // Full resolution only for a cropped look, so a small named detail retains all its pixels before resizing.
    if crop == nil { generator.maximumSize = CGSize(width: 1920, height: 1920) }
    defer { generator.cancelAllCGImageGeneration() }
    var pictures: [CGImage] = [], labels: [String] = [], samples: [[String: Any]] = [], lines: [Line] = []
    var previous: [Int] = []
    let count = scan ? min(limit, max(1, Int(ceil((to - from) / every)))) : 1
    var lastImage: CGImage?
    for index in 0..<count {
      try Task.checkCancellation()
      let requested = from + Double(index) * every
      let image: CGImage, time: Double
      if asset.kind == .stillImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let upright = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: crop == nil ? 1920 : max(asset.width, asset.height)] as CFDictionary) else { throw RenderError.missingFrame }
        image = upright; time = requested
      } else {
        let result = try await generator.image(at: CMTime(seconds: requested, preferredTimescale: 1_000_000))
        image = result.image; time = result.actualTime.seconds
      }
      let region = crop ?? CGRect(x: 0, y: 0, width: asset.width, height: asset.height)
      let selected: CGImage
      if let crop {
        guard let cut = image.cropping(to: crop) else { throw RenderError.missingFrame }
        selected = try resized(cut, edge: 1920)
      } else { selected = try resized(image, edge: 1920) }
      let recognized = try ocr(selected, region: region, at: time)
      var current: [Int] = []
      for line in recognized {
        if let match = previous.first(where: { old in
          !current.contains(old) && lines[old].text == line.text && zip(lines[old].box, line.box).allSatisfy { abs($0 - $1) <= 12 }
        }) {
          lines[match].end = time; lines[match].confidence = min(lines[match].confidence, line.confidence)
          current.append(match)
        } else { current.append(lines.count); lines.append(line) }
      }
      previous = current
      let tc = Timecode.format(try Time(CMTime(seconds: time, preferredTimescale: 1_000_000)), rate: asset.frameRate ?? .ntsc)
      samples.append(["t": time, "tc": tc, "lines": current])
      if scan { pictures.append(try resized(selected, edge: 320)); labels.append(tc) }
      else { lastImage = selected }
    }
    let image = try scan ? sheet(pictures, labels: labels) : lastImage!
    var reply: [String: Any] = ["asset": asset.id.uuidString, "png": try ReadCommandRouter.png(image).base64EncodedString(),
      "size": [image.width, image.height], "source_size": [asset.width, asset.height], "samples": samples,
      "lines": lines.map(\.json), "box_origin": "top-left, upright source pixels", "sample_count": samples.count]
    if let crop { reply["crop"] = [crop.minX, crop.minY, crop.width, crop.height] }
    if !scan { reply["t"] = samples[0]["t"]; reply["tc"] = samples[0]["tc"] }
    let next = from + Double(count) * every
    if scan { reply["truncated"] = next < to; if next < to { reply["next_from_s"] = next } }
    reply["wall_s"] = ProcessInfo.processInfo.systemUptime - started
    return Reply(value: reply)
  }
}
