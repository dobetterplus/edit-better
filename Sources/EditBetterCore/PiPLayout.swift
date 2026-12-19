import Foundation
import CoreGraphics

public enum PiPCorner: String, CaseIterable, Sendable { case bottomRight = "br", bottomLeft = "bl", topRight = "tr", topLeft = "tl" }

/// Hook M8. Stored scale fractions enter here; menu and command conversions live at their boundary.
public enum PiPLayout {
  private struct Target { var item: TimelineItem; var start: Time; var end: Time; var lane: Int }
  private static func target(_ id: UUID, project: Project, path: [UUID]) throws -> Target {
    guard path == project.timelineHistory else { throw MotionEditError.invalid("The open sequence changed") }
    let seq = try Editor.current(project)
    var start = Time.zero
    for item in seq.items {
      if item.id == id { return try checked(item, start: start, lane: 0, project: project) }
      for c in item.connected where c.item.id == id {
        return try checked(c.item, start: start + c.anchor, lane: c.lane, project: project)
      }
      start = try start + item.duration
    }
    throw MotionEditError.invalid("Select a clip in the open storyline or a connected clip")
  }
  private static func checked(_ item: TimelineItem, start: Time, lane: Int, project: Project) throws -> Target {
    if case .title = item.content { throw MotionEditError.notVideo("Picture in Picture needs a video clip or compound") }
    guard MotionModel.isPicture(item, assets: MotionModel.lookup(project.assets)) else {
      throw MotionEditError.notVideo("Select a clip with a picture")
    }
    return Target(item: item, start: start, end: try start + item.duration, lane: lane)
  }
  private static func state(_ item: TimelineItem) -> MotionState {
    MotionModel.state(of: item)
  }
  private static let replaced: Set<MotionPath> = [.scaleX, .scaleY, .positionX, .positionY]
  /// Every nested item/sequence gets a fresh id; every nested audio component is disabled.
  private static func silentCopy(_ original: TimelineItem) -> TimelineItem {
    func silence(_ item: TimelineItem) -> TimelineItem {
      var item = item
      switch item.content {
      case .asset(var clip): clip.components = .videoOnly; clip.enabledAudioTracks = []; item.content = .asset(clip)
      case .compound(var s): s.items = s.items.map(silence); item.content = .compound(s)
      case .storyline(var s): s.items = s.items.map(silence); item.content = .storyline(s)
      case .title: break
      case .gap: break
      }
      for i in item.connected.indices { item.connected[i].item = silence(item.connected[i].item) }
      return item
    }
    return silence(IdentityRemap.fresh(original).0)
  }
  public static func pictureInPicture(_ id: UUID, corner: PiPCorner = .bottomRight, scale: Double, in project: Project, sequencePath: [UUID]) throws -> EditOperation {
    guard scale.isFinite, (0.01...10).contains(scale) else {
      throw MotionEditError.outOfBounds("Picture in Picture scale must be 1 % to 1000 %")
    }
    let donor = try target(id, project: project, path: sequencePath)
    if case .asset(let clip) = donor.item.content, project.assets.first(where: { $0.id == clip.assetID })?.kind == .stillImage {
      throw MotionEditError.notVideo("Picture in Picture needs a video clip or compound")
    }
    let canvas = CGSize(width: project.settings.width, height: project.settings.height)
    let picture = MotionModel.fittedPicture(donor.item, in: project)
    var background = silentCopy(donor.item)
    // Attached siblings of a primary are separate timeline objects, not part of its picture.
    background.connected = []
    var fit = 1.0
    if case .asset(let clip) = donor.item.content, let asset = project.assets.first(where: { $0.id == clip.assetID }) {
      let source = MotionModel.uprightSize(asset)
      fit = min(Double(canvas.width) / Double(source.width), Double(canvas.height) / Double(source.height))
    }
    // The list blur remains unclamped. Enlarge only this duplicate about the transform centre
    // until the cropped, rotated picture covers the canvas plus three visible blur radii.
    // Inverse-rotate the expanded canvas corners; all must lie inside the local picture.
    var enlargement = 1.0, largestScale = 0.0
    let frameCount = max(1, MotionTime.frames(in: donor.item.duration, rate: project.settings.frameRate))
    let contentStart = MotionTime.contentStart(of: donor.item)
    let motion = MoveRows.resolved(donor.item, project: project).0
    // Static donors need only one evaluation; animated donors must cover every evaluated frame.
    for frameIndex in 0..<(motion.animation.isEmpty ? 1 : frameCount) {
      let tau = try contentStart + RetimeMap.content(donor.item.retime, atLocal: project.settings.frameRate.time(frameIndex))
      let t = MotionEval.state(motion, at: tau, picture: picture), angle = t.rotation * .pi / 180
      largestScale = max(largestScale, t.scaleX, t.scaleY)
      let left = -picture.width / 2 + t.cropLeft, rightEdge = picture.width / 2 - t.cropRight
      let bottom = -picture.height / 2 + t.cropBottom, topEdge = picture.height / 2 - t.cropTop
      guard left < 0, rightEdge > 0, bottom < 0, topEdge > 0 else {
        throw MotionEditError.invalid("Picture in Picture needs picture on both sides of the clip centre throughout the clip")
      }
      for x in [-150.0, Double(canvas.width) + 150] {
        for y in [-150.0, Double(canvas.height) + 150] {
          let dx = x - canvas.width / 2 - t.x, dy = y - canvas.height / 2 - t.y
          let localX = (cos(angle) * dx + sin(angle) * dy) / t.scaleX
          let localY = (-sin(angle) * dx + cos(angle) * dy) / t.scaleY
          enlargement = max(enlargement, localX / (localX < 0 ? left : rightEdge),
            localY / (localY < 0 ? bottom : topEdge))
        }
      }
    }
    if enlargement > 1 {
      background.transform.scaleX *= enlargement; background.transform.scaleY *= enlargement
      for i in background.animation.indices where background.animation[i].path == .scaleX || background.animation[i].path == .scaleY {
        for j in background.animation[i].keys.indices {
          background.animation[i].keys[j].value *= enlargement
          background.animation[i].keys[j].inSlope = background.animation[i].keys[j].inSlope.map { $0 * enlargement }
          background.animation[i].keys[j].outSlope = background.animation[i].keys[j].outSlope.map { $0 * enlargement }
        }
      }
    }
    let radius = donor.item.legacyEffectOrder == true ? 50 : 50 / (fit * largestScale * enlargement)
    background.effects.append(Effect(name: "PiP Background Blur", payload: .coreImage(filter: "CIGaussianBlur", parameters: ["inputRadius": radius])))
    var inset = state(donor.item)
    inset.animation.removeAll { replaced.contains($0.path) }
    inset.transform.scaleX = scale; inset.transform.scaleY = scale
    var frame = PictureFrame(); frame.borderWidth = 12; frame.shadowOpacity = 0.4
    frame.shadowBlur = 40; frame.shadowDistance = 30; frame.shadowAngle = 315
    inset.frame = frame
    // The cropped picture's rotated bounds meet the corner margin, measured outside the border.
    let t = inset.transform, a = t.rotation * .pi / 180
    let width = (picture.width - t.cropLeft - t.cropRight) * scale + 24
    let height = (picture.height - t.cropTop - t.cropBottom) * scale + 24
    let halfW = (abs(cos(a)) * width + abs(sin(a)) * height) / 2
    let halfH = (abs(sin(a)) * width + abs(cos(a)) * height) / 2
    let cx = (t.cropLeft - t.cropRight) * scale / 2, cy = (t.cropBottom - t.cropTop) * scale / 2
    let margin = 0.04 * canvas.height
    let right = corner == .bottomRight || corner == .topRight
    let top = corner == .topRight || corner == .topLeft
    inset.transform.x = (right ? 1 : -1) * (canvas.width / 2 - margin - halfW) - (cos(a) * cx - sin(a) * cy)
    inset.transform.y = (top ? 1 : -1) * (canvas.height / 2 - margin - halfH) - (sin(a) * cx + cos(a) * cy)
    let lane = donor.lane == 0 ? -1 : (donor.lane == 1 ? -1 : donor.lane - 1)
    let op: EditOperation = .named("Picture in Picture", .batch([
      .connect(background, at: donor.start, lane: lane), .setMotion(id, inset)]))
    try MotionEdits.trial(op, project: project)
    // The connect operation may normalize an occupied lane outward. Inspect its FINAL placement,
    // not the requested lane, before returning anything the caller can commit.
    var trial = try Editor(project); try trial.apply(op)
    let finalBackground = try target(background.id, project: trial.project, path: sequencePath)
    let finalDonor = try target(id, project: trial.project, path: sequencePath)
    guard donor.lane != 1, finalBackground.lane < finalDonor.lane else {
      throw MotionEditError.invalid("Picture in Picture needs room below this clip")
    }
    return op
  }
  public static func split(me: UUID, screen: UUID, in project: Project, sequencePath: [UUID]) throws -> EditOperation {
    guard me != screen else { throw MotionEditError.invalid("Split Layout needs two different clips") }
    let left = try target(me, project: project, path: sequencePath)
    let right = try target(screen, project: project, path: sequencePath)
    guard left.lane < right.lane else { throw MotionEditError.invalid("The left clip must be on the lower lane") }
    guard max(left.start, right.start) < min(left.end, right.end) else {
      throw MotionEditError.invalid("Split Layout needs two clips that overlap in time")
    }
    let W = Double(project.settings.width), H = Double(project.settings.height), margin = H * 0.04
    let lp = MotionModel.fittedPicture(left.item, in: project), rp = MotionModel.fittedPicture(right.item, in: project)
    guard lp.width >= W / 2 else { throw MotionEditError.invalid("The left picture is narrower than a half-canvas column") }
    var l = state(left.item), r = state(right.item)
    l.animation.removeAll { replaced.contains($0.path) || $0.path == .rotation || $0.path.rawValue.hasPrefix("crop.") }
    r.animation.removeAll { replaced.contains($0.path) || $0.path == .rotation || $0.path.rawValue.hasPrefix("crop.") }
    // A focus too close to an edge stops at the nearest full column, without inventing picture.
    let centre = min(lp.width - W / 4, max(W / 4, (left.item.focus?.u ?? 0.5) * lp.width))
    l.transform = Transform(); l.transform.opacity = left.item.transform.opacity
    l.transform.cropLeft = centre - W / 4; l.transform.cropRight = lp.width - centre - W / 4
    l.transform.x = -W / 4 - (centre - lp.width / 2); l.frame = nil
    r.transform = Transform(); r.transform.opacity = right.item.transform.opacity
    let zoom = min((W / 2 - 1.5 * margin) / rp.width, (H - 2 * margin) / rp.height)
    r.transform.scaleX = zoom; r.transform.scaleY = zoom; r.transform.x = W / 4; r.frame = nil
    let op: EditOperation = .named("Split Layout", .batch([.setMotion(me, l), .setMotion(screen, r)]))
    try MotionEdits.trial(op, project: project)
    return op
  }
}
