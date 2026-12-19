import CoreGraphics
import CoreMedia
import CoreText
import Foundation

public struct MediaPreview: @unchecked Sendable {
  public private(set) var revision = UUID()
  public private(set) var waveformRevision = UUID()
  public var thumbnailIDs: [UUID] = []
  public var preemptedTimes: Set<Time> = []
  public var thumbnails: [CGImage] {
    didSet {
      revision = UUID()
      if thumbnails.count != oldValue.count || !zip(thumbnails, oldValue).allSatisfy({ $0 === $1 })
      {
        thumbnailIDs = thumbnails.map { _ in UUID() }
      }
    }
  }
  public var thumbnailTimes: [Time] { didSet { revision = UUID() } }
  public var waveform: [Int: [Float]] {
    didSet {
      revision = UUID()
      waveformRevision = UUID()
    }
  }
  public var peakLevels: [Int: PeakPyramid] {
    didSet {
      revision = UUID()
      waveformRevision = UUID()
    }
  }
  public var duration: Time { didSet { revision = UUID() } }
  public init(
    thumbnails: [CGImage] = [], waveform: [Int: [Float]] = [:], duration: Time = .zero,
    thumbnailTimes: [Time] = [], peakLevels: [Int: PeakPyramid] = [:],
    waveformRevision: UUID? = nil, thumbnailIDs: [UUID] = [], preemptedTimes: Set<Time> = []
  ) {
    self.preemptedTimes = preemptedTimes
    self.thumbnails = thumbnails
    self.thumbnailIDs =
      thumbnailIDs.count == thumbnails.count ? thumbnailIDs : thumbnails.map { _ in UUID() }
    self.waveform = waveform
    self.duration = duration
    self.peakLevels = peakLevels
    self.thumbnailTimes =
      thumbnailTimes.isEmpty
      ? thumbnails.indices.compactMap {
        try? Time(
          CMTimeMultiplyByRatio(
            duration.cmTime, multiplier: Int32($0), divisor: Int32(max(1, thumbnails.count))))
      } : thumbnailTimes
    if self.peakLevels.isEmpty {
      let seconds = max(0.01, Double(duration.value) / Double(duration.timescale))
      self.peakLevels = waveform.mapValues {
        PeakPyramid(samples: $0, rate: Int32(max(1, Double($0.count) / seconds)))
      }
    }
    if let waveformRevision { self.waveformRevision = waveformRevision }
  }
  private func index(at time: Time) -> Int? {
    if preemptedTimes.contains(time) { return nil }
    guard !thumbnails.isEmpty else { return nil }
    guard thumbnailTimes.count == thumbnails.count else { return 0 }
    var lo = 0
    var hi = thumbnailTimes.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if thumbnailTimes[mid] < time { lo = mid + 1 } else { hi = mid }
    }
    var index = min(lo, thumbnails.count - 1)
    if index > 0, let a = try? time - thumbnailTimes[index - 1],
      let b = try? thumbnailTimes[index] - time, a >= .zero, b >= .zero, a < b
    {
      index -= 1
    }
    return index
  }
  public func image(at time: Time) -> CGImage? { index(at: time).map { thumbnails[$0] } }
  public func imageID(at time: Time) -> UUID? {
    index(at: time).flatMap { thumbnailIDs.indices.contains($0) ? thumbnailIDs[$0] : nil }
  }
}
/// What a kit drag shows before release (audio changes and transition edits are commit-only, KP-01): only the
/// drawing previews. The view fills this in; the painter never touches the project.
public struct KitTimelinePreview: Sendable {
  public var fadeItem: UUID?, fadeHead = true, fade: Fade?
  public var transitionID: UUID?, transitionRect: CGRect?
  /// AF-04: the volume keys of one clip as the drag would leave them (drawn, never applied until release).
  public var volumeItem: UUID?, volumeKeys: [Keyframe]?
  public init(fadeItem: UUID? = nil, fadeHead: Bool = true, fade: Fade? = nil, transitionID: UUID? = nil, transitionRect: CGRect? = nil,
              volumeItem: UUID? = nil, volumeKeys: [Keyframe]? = nil) {
    self.fadeItem = fadeItem; self.fadeHead = fadeHead; self.fade = fade; self.transitionID = transitionID; self.transitionRect = transitionRect
    self.volumeItem = volumeItem; self.volumeKeys = volumeKeys
  }
}
/// Core Graphics drawing is shared verbatim by the native view and the headless frame budget proof.
public final class TimelinePainter: @unchecked Sendable {
  private let font = CTFontCreateWithName("Helvetica" as CFString, 11, nil)
  private let lock = NSLock()
  private var labels: [String: CTLine] = [:]
  private var bodies: [String: CGImage] = [:], bodyOrder: [String] = []
  private var bodyBytes = 0
  public init() {}
  public static func roleColor(_ role: AudioRole?) -> CGColor {
    switch role {
    case .dialogue: return CGColor(red: 0.118, green: 0.208, blue: 0.337, alpha: 1)
    case .music: return CGColor(red: 0.17, green: 0.46, blue: 0.28, alpha: 1)
    case .effects: return CGColor(red: 0.44, green: 0.28, blue: 0.58, alpha: 1)
    default: return CGColor(gray: 0.25, alpha: 1)
    }
  }
  /// Legacy title swatch retained for callers; timeline bodies use Night.clipBright below.
  public static let titleColor = CGColor(red: 0.42, green: 0.25, blue: 0.62, alpha: 1)
  static func bodyColor(_ clip: TimelineClipRect) -> CGColor {
    if clip.kind == .title { return Night.clipBright }
    switch clip.role {
    case .music: return Night.clipAlt
    case .effects: return Night.clipBright
    default: return Night.clip
    }
  }
  /// WO10-P2: the retime bar's smaller label font.
  private let barFont = CTFontCreateWithName("Helvetica-Bold" as CFString, 9, nil)
  private func label(_ name: String, small: Bool = false, ink: CGColor = Night.text) -> CTLine {
    lock.withLock {
      let key = (small ? "\u{1}" : "") + (ink == Night.text ? "" : "\u{2}" + String(describing:ink.components)) + name
      if let cached = labels[key] { return cached }
      let line = CTLineCreateWithAttributedString(
        NSAttributedString(
          string: name,
          attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): small ? barFont : font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink,
          ]))
      if labels.count > 3000 { labels.removeAll(keepingCapacity: true) }
      labels[key] = line
      return line
    }
  }
  public func text(_ text: String, in rect: CGRect, context: CGContext, flipped: Bool? = nil, small: Bool = false, ink: CGColor = Night.text) {
    guard rect.width > 4 else { return }
    let matrix = context.textMatrix
    context.saveGState()
    context.clip(to: rect)
    let orientation = CGTextOrientation(context.ctm, logicalFlipped: flipped)
    context.translateBy(
      x: orientation.reverseX ? rect.maxX - 5 : rect.minX + 5,
      y: rect.minY + (orientation.reverseY ? min(15, rect.height - 2) : 3))
    // Native callers supply their logical flip (a layer CTM may omit it). Owned
    // bitmaps derive it from the CTM. Never inherit an ambient text matrix.
    context.textMatrix = orientation.glyphMatrix
    context.textPosition = .zero
    let line = label(text, small: small, ink: ink)
    let ellipsis = label("…", small: small, ink: ink)
    let fitted =
      CTLineCreateTruncatedLine(line, Double(max(1, rect.width - 10)), .end, ellipsis) ?? line
    CTLineDraw(fitted, context)
    context.restoreGState()
    context.textMatrix = matrix
  }
  /// Bounded, transparent drag picture. Only the visible portions are rastered;
  /// a multi-minute clip at maximum zoom never allocates its entire width.
  public func dragPicture(
    _ layout: TimelineLayout, selection: Set<UUID>, visible: CGRect,
    previews: [UUID: MediaPreview], scale: CGFloat = 1
  ) -> TimelineDragPicture? {
    let clips = layout.clips.filter { selection.contains($0.id) && $0.rect.intersects(visible) }
    let bounds = clips.reduce(CGRect.null) { $0.union($1.rect.intersection(visible)) }
    guard !bounds.isNull, bounds.width > 0, bounds.height > 0 else { return nil }
    let w = Int(ceil(bounds.width * scale))
    let h = Int(ceil(bounds.height * scale))
    guard w <= 32768, h <= 32768,
      let c = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8,
        bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    c.translateBy(x: 0, y: CGFloat(h))
    c.scaleBy(x: scale, y: -scale)
    c.translateBy(x: -bounds.minX, y: -bounds.minY)
    for clip in clips {
      drawBody(
        clip, in: c, visible: bounds, preview: clip.assetID.flatMap { previews[$0] },
        rate: layout.rate, zoom: layout.zoom, previews: previews)
      drawVolumeLine(clip, in: c, zoom: layout.zoom, rate: layout.rate)
    }
    var subset = layout
    subset.clips = clips
    drawClipNames(subset, in: c, visible: bounds)
    guard let image = c.makeImage() else { return nil }
    return TimelineDragPicture(image: image, bounds: bounds, sourceRects: clips.map(\.rect))
  }
  private func bodyImage(
    _ clip: TimelineClipRect, crop: CGRect, scale: CGFloat,
    preview: MediaPreview?, rate: FrameRate, zoom: CGFloat, previews: [UUID: MediaPreview] = [:]
  ) -> CGImage? {
    var local = clip
    local.rect.origin = .zero
    // B11: a compound's inner clips move with it into the raster's own coordinates.
    local.inner = clip.inner.map { var r = $0; r.rect.origin.x -= clip.rect.minX; r.rect.origin.y -= clip.rect.minY; return r }
    func keys(_ c: TimelineClipRect, _ p: MediaPreview?) -> [String] {
      guard let p, p.thumbnails.first != nil,
        let tiles = try? ThumbnailSampling.placements(c, visible: crop, aspect: c.sourceAspect, rate: rate, zoom: zoom)
      else { return [] }
      return tiles.compactMap { p.imageID(at: $0.time)?.uuidString }
    }
    var imageKeys = keys(local, preview)
    // B11: the cache key carries each inner clip's own body key (everything a plain clip's raster depends on: source, retime, role,
    // volume, audio tracks, thumbnails, waveform revision) plus where it sits in the compound, so any change inside the compound,
    // or its pictures arriving, redraws it (Sol read 10/19: a hand-built key missed volume and role).
    for c in local.inner {
      let p = c.assetID.flatMap { previews[$0] }
      imageKeys.append("inner \(c.rect.minX) " + Self.bodyKey(c, imageKeys: keys(c, p), crop: crop, scale: scale, preview: p, rate: rate, zoom: zoom))
    }
    let key = Self.bodyKey(clip, imageKeys: imageKeys, crop: crop, scale: scale, preview: preview, rate: rate, zoom: zoom)
    if let image = lock.withLock({ bodies[key] }) { return image }
    let width = max(1, Int(ceil(crop.width * scale)))
    let height = max(1, Int(ceil(crop.height * scale)))
    guard width <= 32768, height <= 32768,
      let c = CGContext(
        data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    c.translateBy(x: 0, y: CGFloat(height))
    c.scaleBy(x: scale, y: -scale)
    c.translateBy(x: -crop.minX, y: 0)
    drawBody(local, in: c, visible: crop, preview: preview, rate: rate, zoom: zoom, previews: previews)
    guard let image = c.makeImage() else { return nil }
    lock.withLock {
      if bodies[key] == nil {
        bodies[key] = image
        bodyOrder.append(key)
        bodyBytes += image.bytesPerRow * image.height
        while bodyBytes > 32 * 1024 * 1024, bodyOrder.count > 1 {
          let old = bodyOrder.removeFirst()
          if let removed = bodies.removeValue(forKey: old) {
            bodyBytes -= removed.bytesPerRow * removed.height
          }
        }
      }
    }
    return image
  }
  /// The clip body raster's cache key. WO10-P2: it carries the retime map, so a speed change that keeps the clip's length (41
  /// frames at 100 % and at 101 %) still redraws the remapped waveform and filmstrip (RC-C5a).
  public static func bodyKey(
    _ clip: TimelineClipRect, imageKeys: [String], crop: CGRect, scale: CGFloat, preview: MediaPreview?, rate: FrameRate, zoom: CGFloat
  ) -> String {
    let retime = RetimeCommands.fault("RC_CACHE_NO_RETIME") ? "" : clip.retime.map { String(describing: $0) } ?? "-"   // FAIL-FIRST (RC-C5a)
    return [
      clip.id.uuidString, clip.name, String(describing: clip.kind),
      "\(clip.sourceIn)/\(clip.duration)/\(clip.role)/\(clip.offline)/\(clip.enabled)",
      "\(clip.appearance)/\(clip.volumeDB)/\(clip.audioTracks)/\(clip.rect.width)/\(crop)/\(scale)/\(rate)/\(zoom)",
      "\(imageKeys)/\(clip.audioTracks.isEmpty ? "none" : (preview?.waveformRevision.uuidString ?? "none"))", retime,
    ].joined(separator: "|")
  }
  private func drawBody(
    _ clip: TimelineClipRect, in context: CGContext, visible: CGRect,
    preview: MediaPreview?, rate: FrameRate, zoom: CGFloat, previews: [UUID: MediaPreview] = [:]
  ) {
    let rect = clip.rect.insetBy(dx: 0.5, dy: 0.5)
    context.saveGState()
    context.clip(to: clip.rect)
    let regions = clip.appearance.regions(clip.rect)
    if !clip.enabled {
      context.setAlpha(0.35)
      context.beginTransparencyLayer(auxiliaryInfo: nil)
    }
    context.setFillColor(
      clip.offline
        ? CGColor(red: 0.64, green: 0.13, blue: 0.15, alpha: 1) : Self.bodyColor(clip))
    context.fill(rect)
    if clip.kind == .gap {
      context.setFillColor(Night.ground)
      context.fill(rect)
    }
    if !clip.inner.isEmpty {
      // B11: each inner clip draws exactly as it would on its own (its filmstrip and waveform, from its own cached preview),
      // clipped to the compound; the compound's label band is drawn over them below.
      for inner in clip.inner where inner.rect.intersects(visible) {
        context.saveGState()
        context.clip(to: rect)
        drawBody(inner, in: context, visible: visible.intersection(inner.rect), preview: inner.assetID.flatMap { previews[$0] },
          rate: rate, zoom: zoom, previews: previews)
        context.restoreGState()
      }
    } else if regions.filmstrip.height > 0, !clip.offline, rect.width >= 35, let preview,
      let first = preview.thumbnails.first
    {
      let aspect = clip.sourceAspect
      if let placements = try? ThumbnailSampling.placements(
        clip, visible: visible, aspect: aspect, rate: rate, zoom: zoom)
      {
        context.saveGState()
        context.clip(to: rect)
        for tile in placements {
          if let image = preview.image(at: tile.time) {
            context.saveGState()
            context.translateBy(x: tile.rect.minX, y: tile.rect.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(origin: .zero, size: tile.rect.size))
            context.restoreGState()
          }
        }
        context.restoreGState()
      }
    } else if regions.filmstrip.height > 0 && clip.kind != .gap && clip.kind != .title && rect.width >= 35 {
      context.setFillColor(CGColor(gray: 0.08, alpha: 0.35))
      context.fill(regions.filmstrip)
    }
    if clip.inner.isEmpty, regions.waveform.height > 0, rect.width >= 12, let preview, !clip.audioTracks.isEmpty {
      let baseline = VolumeGeometry(band: regions.waveform, waveformScale: clip.appearance.waveformScale).baseline
      context.saveGState()
      context.clip(to: regions.waveform)
      context.setFillColor(Self.roleColor(clip.role).copy(alpha: 0.60)!)
      context.fill(regions.waveform)
      let columns =
        (try? WaveformDrawing.columns(
          RetimeCommands.fault("RC_WAVE_UNMAPPED") ? clip.unmappedForFault : clip, visible: visible, scale: max(1, abs(context.ctm.a)),
          rate: rate, zoom: zoom, peaks: preview.peakLevels)) ?? []
      if let first = columns.first, let last = columns.last {
        let tint =
          clip.role == .music
          ? CGColor(red: 0.34, green: 0.56, blue: 0.43, alpha: 1)
          : clip.role == .effects
            ? CGColor(red: 0.58, green: 0.43, blue: 0.70, alpha: 1)
            : CGColor(red: 0.353, green: 0.498, blue: 0.690, alpha: 1)
        func silhouette(_ rms: Bool) {
          context.move(to: CGPoint(x: first.x, y: baseline))
          for column in columns {
            context.addLine(
              to: CGPoint(x: column.x, y: baseline - (rms ? column.rmsHeight : column.height)))
          }
          context.addLine(to: CGPoint(x: last.x + 1 / max(1, abs(context.ctm.a)), y: baseline))
          context.closePath()
          context.fillPath()
        }
        context.setFillColor(tint)
        silhouette(false)
        context.setFillColor(CGColor(red: 0.65, green: 0.76, blue: 0.87, alpha: 0.24))
        silhouette(true)
        context.setStrokeColor(tint)
        context.setLineWidth(1 / max(1, abs(context.ctm.a)))
        context.move(to: CGPoint(x: first.x, y: baseline - first.height))
        for column in columns {
          context.addLine(to: CGPoint(x: column.x, y: baseline - column.height))
        }
        context.strokePath()
        // 12/11: peak warnings colour the whole part of the wave above -6 dB (yellow -6..-3, orange -3..-0.5, red at 0),
        // never a one-pixel dot; faint guide lines at -6 and 0 dB show where the warnings start and where sound clips.
        let px = 1 / max(1, abs(context.ctm.a))
        let geometry = VolumeGeometry(band: regions.waveform, waveformScale: clip.appearance.waveformScale)
        let h6 = geometry.waveformHeight(Float(pow(10, -6.0 / 20)), volumeDB: 0)
        let h0 = geometry.waveformHeight(1, volumeDB: 0)
        for column in columns where column.peakDB > -6 {
          let color =
            column.peakDB > -0.5
            ? CGColor(red: 1, green: 0.25, blue: 0.15, alpha: 1)
            : column.peakDB > -3
              ? CGColor(red: 1, green: 0.55, blue: 0.12, alpha: 1)
              : CGColor(red: 0.95, green: 0.83, blue: 0.2, alpha: 1)
          context.setFillColor(color)
          let top = baseline - column.height, bottom = max(baseline - h6, top + max(px * 2, 2))
          context.fill(CGRect(x: column.x, y: top, width: px, height: bottom - top))
        }
        if regions.waveform.height >= 24 {
          context.setStrokeColor(CGColor(gray: 1, alpha: 0.10))
          context.setLineWidth(px)
          for h in [h6, h0] {
            context.move(to: CGPoint(x: regions.waveform.minX, y: baseline - h))
            context.addLine(to: CGPoint(x: regions.waveform.maxX, y: baseline - h))
          }
          context.strokePath()
        }
        context.setStrokeColor(tint.copy(alpha: 0.25)!)
        context.move(to: CGPoint(x: regions.waveform.minX, y: baseline))
        context.addLine(to: CGPoint(x: regions.waveform.maxX, y: baseline))
        context.strokePath()
      }
      context.restoreGState()
    }
    context.setFillColor(
      clip.offline
        ? CGColor(red: 0.64, green: 0.13, blue: 0.15, alpha: 1) : Self.bodyColor(clip))
    context.fill(regions.label)
    if !clip.offline && clip.kind != .gap {
      context.setFillColor(clip.kind == .title || clip.role == .effects ? Night.blueLight : Night.clipStripe)
      context.fill(CGRect(x:clip.rect.minX,y:clip.rect.minY,width:clip.rect.width,height:2))
    }
    if !clip.enabled { context.endTransparencyLayer() }
    context.restoreGState()
  }
  private func drawVolumeLine(_ clip: TimelineClipRect, in context: CGContext, zoom: CGFloat = 0, rate: FrameRate = .ntsc) {
    let regions = clip.appearance.regions(clip.rect)
    if !clip.audioTracks.isEmpty, clip.rect.width >= 24, regions.waveform.height > 0 {
      let geometry = VolumeGeometry(band: regions.waveform, waveformScale: clip.appearance.waveformScale)
      context.saveGState()
      context.clip(to: regions.waveform)
      let pixel = 1 / max(1, abs(context.ctm.a))
      context.setLineWidth(pixel)
      func line(_ y: CGFloat) {
        context.move(to: CGPoint(x: clip.rect.minX, y: y))
        context.addLine(to: CGPoint(x: clip.rect.maxX, y: y))
        context.strokePath()
      }
      // AF-04: a keyed clip draws the keyed curve, sampled from MotionEval (the drawing IS the gain).
      if let keys = clip.volumeKeys, !keys.isEmpty, zoom > 0 {
        let box = context.boundingBoxOfClipPath
        let points = geometry.keyedPolyline(keys: keys, clipRect: clip.rect, sourceIn: clip.sourceIn, retime: clip.retime, zoom: zoom, rate: rate, from: box.minX, to: box.maxX)
        if points.count >= 2 {
          func stroke(_ dy: CGFloat, _ color: CGColor) {
            context.setStrokeColor(color)
            context.beginPath()
            context.move(to: CGPoint(x: points[0].x, y: min(points[0].y + dy, geometry.band.maxY - pixel / 2)))
            for point in points.dropFirst() { context.addLine(to: CGPoint(x: point.x, y: min(point.y + dy, geometry.band.maxY - pixel / 2))) }
            context.strokePath()
          }
          stroke(pixel, CGColor(gray: 0.02, alpha: 0.9))
          stroke(0, CGColor(gray: 1, alpha: 0.85))
          context.restoreGState()
          return
        }
      }
      // Keep a full device pixel visible when the mathematical line pins to
      // the baseline. The half-pixel inset stays within the geometry pixel gate.
      let y = min(geometry.lineY(clip.volumeDB), geometry.band.maxY - pixel / 2)
      context.setStrokeColor(CGColor(gray: 0.02, alpha: 0.9))
      line(y + pixel)
      context.setStrokeColor(CGColor(gray: 1, alpha: 0.85))
      line(y)
      context.restoreGState()
    }
  }
  /// Input coordinates are y-down, as are TimelineLayout and the AppKit flipped view.
  public func draw(
    _ layout: TimelineLayout, in context: CGContext, visible: CGRect,
    previews: [UUID: MediaPreview] = [:], selection: Set<UUID> = [], edit: TimelineHit = .empty,
    playhead: Time = .zero, skimmer: Time? = nil, range: ClosedRange<Time>? = nil,
    marquee: CGRect? = nil, overlays: Bool = true
  ) {
    context.saveGState()
    defer { context.restoreGState() }
    context.clip(to: visible)
    context.setFillColor(Night.ground)
    context.fill(visible)
    context.setFillColor(Night.panel)
    context.fill(layout.band)
    context.setStrokeColor(Night.hairline)
    context.setLineWidth(1)
    for stem in layout.stems {
      context.move(to: stem.from)
      context.addLine(to: stem.to)
    }
    context.strokePath()
    for clip in layout.clips where clip.rect.intersects(visible) {
      if Task.isCancelled { break }
      let rect = clip.rect.insetBy(dx: 0.5, dy: 0.5)
      let preview = clip.assetID.flatMap { previews[$0] }
      let crop = CGRect(
        x: max(0, visible.minX - clip.rect.minX), y: 0,
        width: min(clip.rect.maxX, visible.maxX) - max(clip.rect.minX, visible.minX),
        height: clip.rect.height)
      let scale = max(1, abs(context.ctm.a))
      if let image = bodyImage(
        clip, crop: crop, scale: scale, preview: preview,
        rate: layout.rate, zoom: layout.zoom, previews: previews)
      {
        context.saveGState()
        context.translateBy(x: clip.rect.minX + crop.minX, y: clip.rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        context.restoreGState()
      }
      context.setStrokeColor(
        selection.contains(clip.id)
          ? Night.gold : Night.hairline)
      context.setLineWidth(selection.contains(clip.id) ? 1.5 : 1)
      context.stroke(rect)
      drawVolumeLine(clip, in: context, zoom: layout.zoom, rate: layout.rate)
      if clip.retime != nil { drawRetimeBar(clip, layout: layout, in: context) }
    }
    context.setStrokeColor(CGColor(red: 1, green: 0.80, blue: 0.25, alpha: 1))
    context.setLineWidth(3)
    switch edit {
    case .editPoint(let left, _):
      if let p = layout.edits.first(where: { $0.left == left }) {
        context.move(to: CGPoint(x: p.rect.midX, y: p.rect.minY))
        context.addLine(to: CGPoint(x: p.rect.midX, y: p.rect.maxY))
        context.strokePath()
      }
    case .leftEdge(let id), .rightEdge(let id):
      if let clip = layout.clips.first(where: { $0.id == id }) {
        let x: CGFloat
        if case .leftEdge = edit { x = clip.rect.minX } else { x = clip.rect.maxX }
        context.move(to: CGPoint(x: x, y: clip.rect.minY))
        context.addLine(to: CGPoint(x: x, y: clip.rect.maxY))
        context.strokePath()
      }
    default: break
    }
    if overlays {
      drawClipNames(layout, in: context, visible: visible)
      drawKit(layout, in: context, visible: visible, edit: edit)
      drawOverlays(
        layout, in: context, playhead: playhead, skimmer: skimmer, range: range, marquee: marquee)
    }
  }
  /// WO10-P2: the retime bar over a clip (REF §2a): one coloured segment per piece with its label and ▾, and a dark end
  /// handle on each Hold. `forced` draws a single Normal (100%) bar on an unretimed clip (while Custom Speed is open on it).
  public func drawRetimeBar(_ clip: TimelineClipRect, layout: TimelineLayout, in context: CGContext, forced: Bool = false) {
    let segments = RetimeBar.segments(clip, layout: layout, forced: forced)
    guard !segments.isEmpty else { return }
    context.saveGState()
    defer { context.restoreGState() }
    for segment in segments {
      context.setFillColor(RetimeBar.color(segment.rate))
      context.fill(segment.rect)
      context.setFillColor(CGColor(gray: 0, alpha: 0.35))
      context.fill(CGRect(x: segment.rect.minX, y: segment.rect.minY, width: min(1, segment.rect.width), height: segment.rect.height))
      text(segment.label + " ▾", in: segment.menu, context: context, small: true)
      if let handle = segment.handle {
        context.setFillColor(CGColor(gray: 0.08, alpha: 0.95))
        context.fill(handle)
      }
    }
  }
  /// WO-06 9.2 / AF-02: transition bands, fade curves and handles. Drawn live over the raster (never cached), so a
  /// selection change or a drag preview costs a few paths. y-down, like everything else here.
  public func drawKit(
    _ layout: TimelineLayout, in context: CGContext, visible: CGRect, edit: TimelineHit = .empty,
    preview: KitTimelinePreview? = nil
  ) {
    guard !layout.transitions.isEmpty || layout.clips.contains(where: { !$0.audioTracks.isEmpty }) else { return }
    context.saveGState()
    defer { context.restoreGState() }
    context.clip(to: visible)
    let pixel = 1 / max(1, abs(context.ctm.a))
    for clip in layout.clips where clip.rect.intersects(visible) && !clip.audioTracks.isEmpty && clip.rect.width >= 40 {
      var shown = clip
      if let p = preview, p.fadeItem == clip.id {
        var pair = shown.audioFades ?? FadePair()
        if p.fadeHead { pair.fadeIn = p.fade } else { pair.fadeOut = p.fade }
        shown.audioFades = pair.fadeIn == nil && pair.fadeOut == nil ? nil : pair
      }
      drawFades(shown, in: context, pixel: pixel)
      drawVolumeKeys(clip, in: context, layout: layout, edit: edit, preview: preview, pixel: pixel)
    }
    for t in layout.transitions where t.rect.intersects(visible) {
      var rect = t.rect
      if let p = preview, p.transitionID == t.id, let moved = p.transitionRect { rect = moved }
      let selected: Bool
      switch edit {
      case .transition(let id), .transitionEdge(let id, _): selected = id == t.id
      default: selected = false
      }
      drawTransition(t, rect: rect, selected: selected, in: context, pixel: pixel)
    }
  }
  /// AF-04: the diamonds on a keyed volume line (selected = yellow outline; a hold step is a square), and, while a drag
  /// runs, the curve as the release would leave it.
  private func drawVolumeKeys(_ clip: TimelineClipRect, in context: CGContext, layout: TimelineLayout, edit: TimelineHit,
                              preview: KitTimelinePreview?, pixel: CGFloat) {
    var shown = clip
    var dragging = false
    if let p = preview, p.volumeItem == clip.id, let keys = p.volumeKeys { shown.volumeKeys = keys; dragging = true }
    guard let keys = shown.volumeKeys, !keys.isEmpty else { return }
    let band = clip.appearance.regions(clip.rect).waveform
    guard band.height > 0 else { return }
    context.saveGState()
    defer { context.restoreGState() }
    if dragging {
      context.saveGState()
      context.clip(to: band.intersection(clip.rect))
      let geometry = VolumeGeometry(band: band, waveformScale: clip.appearance.waveformScale)
      let box = context.boundingBoxOfClipPath
      let points = geometry.keyedPolyline(keys: keys, clipRect: clip.rect, sourceIn: clip.sourceIn, retime: clip.retime, zoom: layout.zoom, rate: layout.rate, from: box.minX, to: box.maxX)
      if points.count >= 2 {
        context.beginPath()
        context.move(to: points[0])
        for point in points.dropFirst() { context.addLine(to: point) }
        context.setStrokeColor(CGColor(red: 1, green: 0.80, blue: 0.25, alpha: 1))
        context.setLineWidth(max(2, pixel * 2))
        context.strokePath()
      }
      context.restoreGState()
    }
    for marker in shown.volumeKeyMarkers(zoom: layout.zoom, rate: layout.rate) {
      let selected: Bool
      if case .volumeKey(let id, let index) = edit { selected = id == clip.id && index == marker.index } else { selected = false }
      let h = TimelineVolumeKey.size / 2, c = marker.center
      context.beginPath()
      if marker.interp == .hold {
        context.addRect(CGRect(x: c.x - h + 1, y: c.y - h + 1, width: h * 2 - 2, height: h * 2 - 2))
      } else {
        context.move(to: CGPoint(x: c.x, y: c.y - h)); context.addLine(to: CGPoint(x: c.x + h, y: c.y))
        context.addLine(to: CGPoint(x: c.x, y: c.y + h)); context.addLine(to: CGPoint(x: c.x - h, y: c.y))
        context.closePath()
      }
      context.setFillColor(selected ? CGColor(red: 1, green: 0.80, blue: 0.25, alpha: 1) : CGColor(gray: 0.96, alpha: 1))
      context.fillPath()
      context.beginPath()
      if marker.interp == .hold {
        context.addRect(CGRect(x: c.x - h + 1, y: c.y - h + 1, width: h * 2 - 2, height: h * 2 - 2))
      } else {
        context.move(to: CGPoint(x: c.x, y: c.y - h)); context.addLine(to: CGPoint(x: c.x + h, y: c.y))
        context.addLine(to: CGPoint(x: c.x, y: c.y + h)); context.addLine(to: CGPoint(x: c.x - h, y: c.y))
        context.closePath()
      }
      context.setStrokeColor(CGColor(gray: 0.04, alpha: 0.95)); context.setLineWidth(1); context.strokePath()
    }
  }
  private func drawTransition(_ t: TimelineTransitionRect, rect: CGRect, selected: Bool, in context: CGContext, pixel: CGFloat) {
    context.saveGState()
    defer { context.restoreGState() }
    context.setFillColor(Night.ground.copy(alpha:0.88)!)
    context.fill(rect)
    // Grips on the grabbable edges.
    context.setFillColor(CGColor(gray: 0.78, alpha: 0.9))
    let grip = max(pixel, 2)
    if !t.edgeOnly || t.freeEdgeLeading { context.fill(CGRect(x: rect.minX, y: rect.minY, width: grip, height: rect.height)) }
    if !t.edgeOnly || !t.freeEdgeLeading { context.fill(CGRect(x: rect.maxX - grip, y: rect.minY, width: grip, height: rect.height)) }
    let pad = min(4, rect.width / 6), top = rect.minY + 3, bottom = rect.maxY - 3, mid = rect.midY
    context.setFillColor(CGColor(gray: 0.88, alpha: 0.95))
    switch t.kind {
    case .crossDissolve:
      // Bow-tie: two triangles meeting at the centre.
      let x0 = rect.minX + pad + grip, x1 = rect.maxX - pad - grip, cx = rect.midX
      if x1 - x0 >= 6 {
        context.move(to: CGPoint(x: x0, y: top)); context.addLine(to: CGPoint(x: x0, y: bottom)); context.addLine(to: CGPoint(x: cx, y: mid))
        context.closePath()
        context.move(to: CGPoint(x: x1, y: top)); context.addLine(to: CGPoint(x: x1, y: bottom)); context.addLine(to: CGPoint(x: cx, y: mid))
        context.closePath()
        context.fillPath()
      }
    case .dipToColor:
      let c = t.color ?? [0, 0, 0]
      let side = min(rect.height - 6, rect.width - 8)
      if side >= 4 {
        let swatch = CGRect(x: rect.midX - side / 2, y: mid - side / 2, width: side, height: side)
        context.setFillColor(CGColor(red: c.count == 3 ? c[0] : 0, green: c.count == 3 ? c[1] : 0, blue: c.count == 3 ? c[2] : 0, alpha: 1))
        context.fill(swatch)
        context.setStrokeColor(CGColor(gray: 0.88, alpha: 0.95)); context.setLineWidth(1); context.stroke(swatch)
      }
    case .slide, .push:
      let size = min(rect.height - 6, rect.width - 8)
      if size >= 5 {
        let cx = rect.midX, h = size / 2
        let d = t.direction ?? .left
        let tip: CGPoint, a: CGPoint, b: CGPoint
        switch d {
        case .left: tip = CGPoint(x: cx - h, y: mid); a = CGPoint(x: cx + h, y: mid - h); b = CGPoint(x: cx + h, y: mid + h)
        case .right: tip = CGPoint(x: cx + h, y: mid); a = CGPoint(x: cx - h, y: mid - h); b = CGPoint(x: cx - h, y: mid + h)
        case .up: tip = CGPoint(x: cx, y: mid - h); a = CGPoint(x: cx - h, y: mid + h); b = CGPoint(x: cx + h, y: mid + h)
        case .down: tip = CGPoint(x: cx, y: mid + h); a = CGPoint(x: cx - h, y: mid - h); b = CGPoint(x: cx + h, y: mid - h)
        }
        context.move(to: tip); context.addLine(to: a); context.addLine(to: b); context.closePath(); context.fillPath()
      }
    case .zoomThrough:
      // FX-ZOOM: a frame inside a frame (the picture rushes toward you).
      let side = min(rect.height - 6, rect.width - 8)
      if side >= 5 {
        let outer = CGRect(x: rect.midX - side / 2, y: mid - side / 2, width: side, height: side)
        context.setStrokeColor(CGColor(gray: 0.88, alpha: 0.95)); context.setLineWidth(1); context.stroke(outer)
        context.fill(outer.insetBy(dx: side * 0.3, dy: side * 0.3))
      }
    }
    context.setStrokeColor(selected ? Night.gold : Night.hairlineStrong)
    context.setLineWidth(selected ? 2 : 1)
    context.stroke(rect.insetBy(dx: selected ? 1 : 0.5, dy: selected ? 1 : 0.5))
  }
  private func drawFades(_ clip: TimelineClipRect, in context: CGContext, pixel: CGFloat) {
    let band = clip.appearance.regions(clip.rect).waveform
    guard band.height > 0 else { return }
    let handles = clip.fadeHandles()
    context.saveGState()
    context.clip(to: band.intersection(clip.rect))
    for handle in handles where handle.hasFade && !handle.suspended {
      guard let fade = handle.head ? clip.audioFades?.fadeIn : clip.audioFades?.fadeOut else { continue }
      // KM-03: the part already used up before this edge (a blade slice) is not drawn; the rest is the same curve.
      let startU = FadeMath.ratio(fade.hidden, over: fade.length)
      let e = handle.extent, steps = max(8, min(48, Int(e / 3)))
      var curve: [CGPoint] = []
      for k in 0...steps {
        let f = Double(k) / Double(steps)
        let g = handle.head
          ? FadeMath.shape(fade.shape, startU + (1 - startU) * f)
          : FadeMath.shape(fade.shape, 1 - f * (1 - startU))
        let x = handle.head ? clip.rect.minX + e * CGFloat(f) : clip.rect.maxX - e + e * CGFloat(f)
        curve.append(CGPoint(x: x, y: band.maxY - band.height * CGFloat(g)))
      }
      guard let first = curve.first, let last = curve.last else { continue }
      context.beginPath()
      context.move(to: CGPoint(x: first.x, y: band.minY))
      for point in curve { context.addLine(to: point) }
      context.addLine(to: CGPoint(x: last.x, y: band.minY))
      context.closePath()
      context.setFillColor(CGColor(gray: 0, alpha: 0.34))
      context.fillPath()
      context.beginPath()
      context.move(to: first)
      for point in curve.dropFirst() { context.addLine(to: point) }
      context.setStrokeColor(CGColor(gray: 1, alpha: 0.92))
      context.setLineWidth(max(pixel, 1))
      context.strokePath()
    }
    context.restoreGState()
    for handle in handles where !handle.suspended {
      let r = CGRect(x: handle.center.x - TimelineFadeHandle.size / 2, y: handle.center.y - TimelineFadeHandle.size / 2,
                     width: TimelineFadeHandle.size, height: TimelineFadeHandle.size)
      context.setFillColor(handle.hasFade ? CGColor(red: 1, green: 0.80, blue: 0.25, alpha: 0.95) : CGColor(gray: 0.92, alpha: 0.85))
      context.fill(r)
      context.setStrokeColor(CGColor(gray: 0.05, alpha: 0.85)); context.setLineWidth(1); context.stroke(r)
    }
  }
  /// Foreground names use the true viewport, never the padded raster bounds.
  public func drawClipNames(
    _ layout: TimelineLayout, in context: CGContext, visible: CGRect, flipped: Bool? = nil,
    proxyProgress: [UUID: Double] = [:]
  ) {
    context.saveGState()
    defer { context.restoreGState() }
    context.clip(to: visible)
    for clip in layout.clips where clip.rect.intersects(visible) {
      let label = clip.appearance.regions(clip.rect.insetBy(dx: 0.5, dy: 0.5)).label
      context.saveGState()
      context.clip(to: clip.rect)
      context.setAlpha(clip.enabled ? 1 : 0.35)
      if label.intersects(visible) {
        let visibleLabel=ClipLabel.visible(label,viewport:visible)
        if clip.kind != .gap && clip.kind != .title {
          context.setFillColor(Self.roleColor(clip.role))
          context.fill(CGRect(x:visibleLabel.minX+1.5,y:label.minY+4,width:2,height:min(10,max(0,label.height-6))))
        }
        text(
          clip.name, in: ClipLabel.visible(label, viewport: visible), context: context,
          flipped: flipped)
      }
      if let id = clip.assetID, let progress = proxyProgress[id] {
        context.setFillColor(CGColor(gray: 0.85, alpha: 0.9))
        context.fill(
          CGRect(
            x: clip.rect.minX, y: clip.rect.minY,
            width: clip.rect.width * CGFloat(max(0, min(1, progress))), height: 2))
      }
      if clip.offline {
        let r = CGRect(
          x: clip.rect.minX, y: clip.rect.minY + 28, width: clip.rect.width, height: 21)
        if r.intersects(visible) {
          text(
            "Media offline", in: ClipLabel.visible(r, viewport: visible), context: context,
            flipped: flipped)
        }
      }
      if !clip.enabled {
        context.setAlpha(1)
        let r = CGRect(
          x: clip.rect.minX, y: clip.rect.maxY - 21, width: clip.rect.width, height: 20)
        if r.intersects(visible) {
          text(
            "Disabled", in: ClipLabel.visible(r, viewport: visible), context: context,
            flipped: flipped)
        }
      }
      context.restoreGState()
    }
  }
  /// Shared by native TimelineView.draw and the widened-raster regression.
  public func drawViewport(
    _ layout: TimelineLayout, in context: CGContext, visible: CGRect,
    raster: CGImage?, rasterRect: CGRect, playhead: Time, skimmer: Time? = nil,
    range: ClosedRange<Time>? = nil, dirty: CGRect? = nil, flipped: Bool? = nil,
    proxyProgress: [UUID: Double] = [:], flash: Bool = false,
    edit: TimelineHit = .empty, kit: KitTimelinePreview? = nil
  ) {
    context.saveGState()
    defer { context.restoreGState() }
    let dirty = dirty ?? visible
    context.clip(to: dirty)
    context.setFillColor(Night.ground)
    context.fill(dirty)
    if let raster {
      context.saveGState()
      context.translateBy(x: rasterRect.minX, y: rasterRect.maxY)
      context.scaleBy(x: 1, y: -1)
      context.draw(raster, in: CGRect(origin: .zero, size: rasterRect.size))
      context.restoreGState()
    }
    drawClipNames(
      layout, in: context, visible: visible, flipped: flipped, proxyProgress: proxyProgress)
    drawKit(layout, in: context, visible: visible, edit: edit, preview: kit)
    drawOverlays(
      layout, in: context, playhead: playhead, skimmer: skimmer, range: range, flash: flash)
  }
  public func drawRuler(
    _ layout: TimelineLayout, in context: CGContext, rect: CGRect, horizontalScroll: CGFloat,
    flipped: Bool? = nil
  ) {
    context.saveGState()
    defer { context.restoreGState() }
    context.clip(to: rect)
    context.setFillColor(Night.ground)
    context.fill(rect)
    let offset = horizontalScroll + layout.scroll.x
    let from = max(0, Int64((offset - TimelineLayout.inset) / layout.zoom))
    let to = max(from, Int64((offset + rect.width) / layout.zoom))
    context.setLineWidth(1)
    context.setStrokeColor(Night.hairlineStrong)
    for tick in Timecode.rulerTicks(rate: layout.rate, zoom: layout.zoom, from: from, to: to) {
      let x = rect.minX + TimelineLayout.inset + CGFloat(tick.frame) * layout.zoom - offset
      context.move(to: CGPoint(x: x, y: rect.minY + (tick.major ? 0 : rect.height - 8)))
      context.addLine(to: CGPoint(x: x, y: rect.maxY))
      context.strokePath()
      if let label = tick.label {
        text(
          label, in: CGRect(x: x + 1, y: rect.minY + 1, width: 100, height: 20), context: context,
          flipped: flipped, ink: Night.textSecondary)
      }
    }
  }
  public func drawRulerOverlays(
    _ layout: TimelineLayout, in context: CGContext, rect: CGRect,
    horizontalScroll: CGFloat, playhead: Time, skimmer: Time? = nil,
    range: ClosedRange<Time>? = nil, flash: Bool = false
  ) {
    context.saveGState()
    defer { context.restoreGState() }
    context.clip(to: rect)
    func x(_ t: Time) -> CGFloat { rect.minX + layout.x(t) - horizontalScroll }
    if let range {
      context.setFillColor(CGColor(red: 1, green: 0.77, blue: 0.2, alpha: 0.2))
      context.fill(
        CGRect(
          x: x(range.lowerBound), y: rect.minY, width: x(range.upperBound) - x(range.lowerBound),
          height: rect.height))
      context.setFillColor(CGColor(red: 1, green: 0.77, blue: 0.2, alpha: 1))
      context.fill(
        CGRect(
          x: x(range.lowerBound), y: rect.minY, width: x(range.upperBound) - x(range.lowerBound),
          height: 3))
    }
    for (time, color) in [
      (
        Optional(playhead),
        flash ? Night.blueLight : Night.gold
      ),
      (skimmer, CGColor(red: 1, green: 0.25, blue: 0.08, alpha: 1)),
    ] {
      guard let time else { continue }
      let px = x(time)
      context.setStrokeColor(color)
      context.setFillColor(color)
      context.setLineWidth(2)
      context.move(to: CGPoint(x: px, y: rect.minY))
      context.addLine(to: CGPoint(x: px, y: rect.maxY))
      context.strokePath()
      if time == playhead && color == (flash ? Night.blueLight : Night.gold) {
        context.addPath(Night.plusPath(in:CGRect(x:px-5.5,y:rect.minY+1,width:11,height:11)))
        context.fillPath()
      } else {
        context.fillEllipse(in:CGRect(x:px-3,y:rect.minY+1,width:6,height:6))
      }
    }
  }
  public func drawOverlays(
    _ layout: TimelineLayout, in context: CGContext, playhead: Time,
    skimmer: Time? = nil, range: ClosedRange<Time>? = nil, marquee: CGRect? = nil,
    flash: Bool = false
  ) {
    context.saveGState()
    defer { context.restoreGState() }
    if let range {
      context.setFillColor(CGColor(red: 1, green: 0.77, blue: 0.2, alpha: 0.12))
      context.fill(
        CGRect(
          x: layout.x(range.lowerBound), y: 0,
          width: layout.x(range.upperBound) - layout.x(range.lowerBound),
          height: layout.contentSize.height))
    }
    for (time, color) in [
      (
        playhead,
        flash ? Night.blueLight : Night.gold
      ),
      (skimmer, CGColor(red: 1, green: 0.25, blue: 0.08, alpha: 1)),
    ] {
      guard let time else { continue }
      let raw = layout.x(time)
      let device = context.convertToDeviceSpace(CGPoint(x: raw, y: 0))
      let x = context.convertToUserSpace(CGPoint(x: floor(device.x) + 0.5, y: device.y)).x
      context.setStrokeColor(color)
      context.setLineWidth(1 / max(1, abs(context.ctm.a)))
      context.move(to: CGPoint(x: x, y: 0))
      context.addLine(to: CGPoint(x: x, y: layout.contentSize.height))
      context.strokePath()
    }
    if let marquee {
      context.setFillColor(Night.blue.copy(alpha:0.16)!)
      context.fill(marquee)
      context.setStrokeColor(Night.blueLight)
      context.setLineWidth(1)
      context.stroke(marquee)
    }
  }
}

/// WO10-P2: the retime bar's geometry, ONE source for the painter, the timeline's clicks/drags and the checks (RC-C5a). The bar
/// sits in the 14-pt gap directly above the clip (ClipAppearance.pitch = height + 14), so no lane layout changes; each segment's
/// x-extent is its piece's local span at the zoom (`TimelineLayout.x` of the piece's timeline start and end).
public enum RetimeBar {
  public static let height: CGFloat = 12, gap: CGFloat = 1, handleWidth: CGFloat = 6
  public struct Segment: Sendable, Equatable {
    public var piece: Int, rate: RetimeRate, label: String
    /// The segment's bar; `menu` = where a click opens its ▾ menu (a Hold's minus its handle); `handle` = a Hold's end handle.
    public var rect: CGRect, menu: CGRect, handle: CGRect?
  }
  public static func segments(_ clip: TimelineClipRect, layout: TimelineLayout, forced: Bool = false) -> [Segment] {
    guard clip.kind == .asset else { return [] }
    let pieces = clip.retime?.pieces ?? (forced ? [RetimeMap.Piece(duration: clip.duration, rate: .normal)] : [])
    var result: [Segment] = [], local = Time.zero
    let y = clip.rect.minY - gap - height
    for (index, piece) in pieces.enumerated() {
      guard let start = try? clip.start + local, let next = try? local + piece.duration, let end = try? clip.start + next else { return result }
      let minX = layout.x(start), maxX = layout.x(end)
      let rect = CGRect(x: minX, y: y, width: maxX - minX, height: height)
      var menu = rect, handle: CGRect?
      if piece.rate.isHold {
        let h = CGRect(x: rect.maxX - min(handleWidth, rect.width), y: y, width: min(handleWidth, rect.width), height: height)
        handle = h
        menu.size.width = h.minX - rect.minX
      }
      result.append(Segment(piece: index, rate: piece.rate, label: RetimeCommands.label(piece.rate), rect: rect, menu: menu, handle: handle))
      local = next
    }
    return result
  }
  /// Green Normal, blue Fast, orange Slow (Edit Better's choice, PS-17), red Hold.
  public static func color(_ rate: RetimeRate) -> CGColor {
    if rate.isHold { return CGColor(red: 0.84, green: 0.27, blue: 0.22, alpha: 1) }
    if rate == .normal { return CGColor(red: 0.27, green: 0.60, blue: 0.29, alpha: 1) }
    return rate.numerator > rate.denominator
      ? CGColor(red: 0.23, green: 0.47, blue: 0.85, alpha: 1) : CGColor(red: 0.90, green: 0.55, blue: 0.16, alpha: 1)
  }
  /// The bar under a point: its clip, segment, and whether the point is on a Hold's end handle (the handle's hit area reaches
  /// 3 pt past each side of the drawn handle). `forced` = the unretimed clip whose Normal bar is showing (Custom Speed open).
  public static func hit(_ point: CGPoint, layout: TimelineLayout, forced: UUID? = nil) -> (clip: TimelineClipRect, segment: Segment, handle: Bool)? {
    for clip in layout.clips where clip.retime != nil || clip.id == forced {
      for segment in segments(clip, layout: layout, forced: clip.id == forced) {
        if let handle = segment.handle, handle.insetBy(dx: -3, dy: 0).contains(point) { return (clip, segment, true) }
        if segment.rect.contains(point) { return (clip, segment, false) }
      }
    }
    return nil
  }
}

private extension TimelineClipRect {
  /// FAIL-FIRST (RC-C5b) only: the same clip without its map, so the waveform is drawn as if it were unretimed.
  var unmappedForFault: TimelineClipRect {
    TimelineClipRect(
      id: id, parentID: parentID, rect: rect, start: start, duration: duration, lane: lane, name: name, kind: kind, assetID: assetID,
      sourceIn: sourceIn, retime: nil, role: role, offline: offline, enabled: enabled, volumeDB: volumeDB, audioTracks: audioTracks,
      sourceAspect: sourceAspect, sourceRate: sourceRate, appearance: appearance, audioFades: audioFades, suspendedEdges: suspendedEdges,
      volumeKeys: volumeKeys)
  }
}

/// WO10-P4: the "needs render" dots (REF ★): one row of small grey dots along the TOP edge of the timeline ruler over every
/// `.unrendered` span (`RenderStore.renderState`), nothing over `.plain` or `.rendered`. Each span's band runs exactly from
/// `TimelineLayout.x(start)` to `TimelineLayout.x(end)`; the dot pattern is drawn CLIPPED to the bands, so a gap's edges are
/// the span's edges. Dot size, pitch and grey are Edit Better's choice (not claimed Final Cut values).
public enum RenderDots {
  public static let size: CGFloat = 1.5, pitch: CGFloat = 4, gray: CGFloat = 0.55
  /// Distance of the dot row below the ruler's top edge (the row sits directly under the top line).
  public static let top: CGFloat = 1
  /// FAIL-FIRST seam (RR-C1): `EB_FAULT_RR_DOTS_ALL=1` dots every span (plain and rendered too). Unset in production.
  static var dotsAll: Bool { ProcessInfo.processInfo.environment["EB_FAULT_RR_DOTS_ALL"] == "1" }
  /// The bands (ruler coordinates, flipped: y grows down from the ruler's top edge at 0) the dots are clipped to, one per
  /// `.unrendered` span, clipped to `0…width`; spans outside the view are left out.
  public static func rects(layout: TimelineLayout, spans: [RenderSpan], horizontalScroll: CGFloat, width: CGFloat) -> [CGRect] {
    let all = dotsAll
    return spans.compactMap { span in
      guard span.state == .unrendered || all else { return nil }
      let x0 = max(0, layout.x(span.start) - horizontalScroll), x1 = min(width, layout.x(span.end) - horizontalScroll)
      guard x1 > x0 else { return nil }
      return CGRect(x: x0, y: top, width: x1 - x0, height: size)
    }
  }
}
extension TimelinePainter {
  /// Draws the render dots into the ruler (after `drawRuler`, before the note marks). Reads only `spans` (the workspace's
  /// cached render state); the dot grid is anchored to the timeline content, so the dots don't crawl while scrolling.
  public func drawRenderDots(
    _ layout: TimelineLayout, spans: [RenderSpan], in context: CGContext, rect: CGRect, horizontalScroll: CGFloat,
    flipped: Bool = true
  ) {
    let bands = RenderDots.rects(layout: layout, spans: spans, horizontalScroll: horizontalScroll, width: rect.width)
    guard !bands.isEmpty else { return }
    context.saveGState(); defer { context.restoreGState() }
    let placed = bands.map { b in
      CGRect(x: rect.minX + b.minX, y: flipped ? rect.minY + b.minY : rect.maxY - b.maxY, width: b.width, height: b.height)
    }
    context.clip(to: placed)
    context.setFillColor(CGColor(gray: RenderDots.gray, alpha: 1))
    let content = horizontalScroll + layout.scroll.x   // content x of the view's left edge
    for band in placed {
      var x = rect.minX + (((band.minX - rect.minX + content) / RenderDots.pitch).rounded(.down) * RenderDots.pitch) - content
      while x < band.maxX {
        context.fillEllipse(in: CGRect(x: x, y: band.minY, width: RenderDots.size, height: RenderDots.size))
        x += RenderDots.pitch
      }
    }
  }
}
