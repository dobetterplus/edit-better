@preconcurrency import AVFoundation
import AudioToolbox
import CoreGraphics
import Foundation
import ImageIO
import MediaToolbox

public struct RenderSegment: Sendable {
  public var itemID: UUID
  public var asset: Asset
  public var start: Time
  public var duration: Time
  public var sourceIn: Time
  /// Absolute lane metadata for scheduling. Video stacking uses the tree's local lanes.
  public var lane: Int
  public var plane: String
  public var order: Int
  public var transforms: [Transform]
  public var audioTracks: [Int]
  public var volumeDB: Double
  public var components: MediaComponents
  public var retime: RetimeMap? = nil
  public var isHold: Bool { retime?.pieces.first?.rate.isHold == true }
  var usesMappedFrames: Bool {
    guard let retime else { return false }
    return retime.phase != .zero || retime.pieces.contains { $0.rate != .normal }
  }
  public var sourceDuration: Time { retime?.sourceSpan ?? duration }
  public var sourceStart: Time { try! sourceIn + RetimeMap.content(retime, atLocal: .zero) }
  public func timelineTime(ofContent content: Time) throws -> Time? {
    let offset = try content - sourceIn
    // Endpoints are needed for half-open ranges; the map's inverse itself excludes the end.
    if offset == RetimeMap.content(retime, atLocal: duration), sourceDuration > .zero { return try end }
    guard let local = RetimeMap.local(retime, ofContent: offset) else { return nil }
    return try start + local
  }
  public var envelope: AudioEnvelope = .unity
  /// Full generator clock, retained even when a compound clips this segment.
  public var fullClipStart: Time? = nil
  public var fullClipDuration: Time? = nil
  public func mediaTime(at time: Time) throws -> Time {
    if let marks = asset.buildMarks {
      return try marks.mediaTime(local: time - (fullClipStart ?? start),
        clipDuration: fullClipDuration ?? duration, mediaDuration: asset.duration, rate: asset.frameRate)
    }
    return try sourceIn + RetimeMap.content(retime, atLocal: time - start)
  }
  /// Pick only here: exact source position -> source frame -> its centre.
  func frameTime(at time: Time) throws -> Time {
    guard let rate = asset.frameRate ?? retime?.frameRate else { throw EditError.invalid("retime_source_rate_unavailable") }
    return try rate.floor(mediaTime(at: time)) + rate.frame.scaled(by: 1, over: 2)
  }
  public var end: Time { get throws { try start + duration } }
}
/// Inert step-0 payload. Lane 1 creates the group nodes and draws them.
public struct RenderTransition: Equatable, Sendable {
  public var kind: TransitionKind
  public var color: [Double]?
  public var direction: TransitionDirection?
  public var motion: TransitionMotion
  public var whipBlur: Double
  /// FX-ZOOM: the zoom at the cut (zoom-through only; TransitionZoom.defaultAmount for every other kind).
  public var amount: Double
  public var start: Time, duration: Time
  public var outgoingID: UUID? = nil, incomingID: UUID? = nil
  public init(kind: TransitionKind, color: [Double]? = nil, direction: TransitionDirection? = nil,
              motion: TransitionMotion = .smooth, whipBlur: Double = 1, amount: Double = TransitionZoom.defaultAmount, start: Time, duration: Time) {
    self.kind = kind; self.color = color; self.direction = direction; self.motion = motion
    self.whipBlur = whipBlur; self.amount = amount; self.start = start; self.duration = duration
  }
}
public struct RenderNode: Sendable {
  public var itemID: UUID
  public var start: Time
  public var duration: Time
  public var lane: Int
  public var transform: Transform
  public var effects: [Effect]
  public var segmentOrder: Int?
  public var children: [RenderNode]
  public var moves: (rows: [MoveRow], context: MoveRows.Context)? = nil
  public var legacyEffectOrder: Bool? = nil
  public var inputProfile: InputProfile = .unknown
  public var inputProfileSource: String? = nil
  /// WO-05 MR-02: animation time at `start` (plain clip: sourceIn + window offset;
  /// generator: clip-local window offset; compound: sequenceIn + offset).
  /// Generator picture decoding has its separate nonlinear media clock.
  public var contentStart: Time = .zero
  public var retime: RetimeMap? = nil
  public func contentTime(at time: Time) throws -> Time {
    try contentStart + (RetimeMap.content(retime, atLocal: time - start) - RetimeMap.content(retime, atLocal: .zero))
  }
  public func timelineTime(ofContent content: Time) throws -> Time? {
    let offset = try content - contentStart + RetimeMap.content(retime, atLocal: .zero)
    if offset == RetimeMap.content(retime, atLocal: duration), retime?.pieces.first?.rate.isHold != true { return try end }
    guard let local = RetimeMap.local(retime, ofContent: offset) else { return nil }
    return try start + local
  }
  public var animation: [KeyTrack] = []
  public var frame: PictureFrame? = nil
  public var itemStart: Time = .zero
  public var itemEnd: Time = .zero
  public var videoFades: FadePair? = nil
  public var suspendedEdges: FadeEdgeSet = []
  public var title: TitleContent? = nil
  public var transition: RenderTransition? = nil
  /// Full-canvas source-over black at this sequence's local lane; no media/audio.
  public var opaqueBlack: Bool = false
  public var end: Time { get throws { try start + duration } }
}
public struct RenderPlan: Sendable {
  public var settings: Settings
  public var roots: [RenderNode]
  /// Decode/audio schedule only; compounds are never flattened for video compositing.
  public var segments: [RenderSegment]
  public var duration: Time
  public var editPoints: [Time]
  /// `duckSpeech`: speech worked out on the ORIGINAL project, for a caller (export stems) that filtered roles first.
  public static func make(_ project: Project, sequencePath: [UUID] = [], duckSpeech: DuckSpeech? = nil) throws -> RenderPlan {
    try project.validate()
    let sequence = try TimelineAccess.sequence(project, path: sequencePath)
    var primarySequence = true
    // An opened compound inherits every enclosing context, just as recursion does:
    // a connected owner or storyline keeps gaps transparent through nested compounds.
    for depth in sequencePath.indices {
      let parent = try TimelineAccess.sequence(project, path: Array(sequencePath.prefix(depth)))
      let id = sequencePath[depth]
      if !parent.items.contains(where: { $0.id == id }) { primarySequence = false }
      if let owner = TimelineAccess.item(id, in: parent), case .storyline = owner.content {
        primarySequence = false
      }
    }
    var segments: [RenderSegment] = []
    // All windows use the enclosing sequence's basis. The shift into global timeline
    // time is applied once, including to every ancestor fade and transition ramp.
    func piece(_ node: RenderNode, from a: Time, to b: Time) throws -> RenderNode? {
      let start = max(node.start, a), end = min(try node.end, b)
      guard end > start else { return nil }
      var result = node
      result.contentStart = try node.contentTime(at: start)
      result.start = start; result.duration = try end - start
      result.children = try node.children.compactMap { try piece($0, from: start, to: end) }
      return result
    }
    func content(
      _ item: TimelineItem, at start: Time, renderStart: Time, renderEnd: Time,
      windowStart: Time, windowEnd: Time, base: Time, lane: Int, absoluteLane: Int,
      path: String, ramps: [TransitionRamp], suspended: FadeEdgeSet, ancestors: [AncestorTerm], opaqueGap: Bool
    ) throws -> [RenderNode] {
      let a = max(renderStart, windowStart), b = min(renderEnd, windowEnd)
      guard b > a, item.enabled else { return [] }
      let offset = try a - start, at = try base + a - windowStart, duration = try b - a
      let visibleStart = try base + start - windowStart, visibleEnd = try visibleStart + item.duration
      var motion = MoveRows.resolved(item, project: project).0
      if W3Fault.on("EB_FAULT_W3_NOROWS") || (W3Fault.exporting && W3Fault.on("EB_FAULT_W3_EXPORT_NOROWS")) { motion = MotionModel.state(of: item) }
      if item.moves.isEmpty && W3Fault.on("EB_FAULT_W3_NODE_BASE") { motion.animation = [] }
      // Segment metadata and the picture node must describe the same resolved Transform.
      var item = item; item.transform = motion.transform
      var node = RenderNode(
        itemID: item.id, start: at, duration: duration, lane: lane,
        transform: motion.transform, effects: ColorDomains.expanded(item.effects, looks: project.looks), segmentOrder: nil, children: [])
      node.legacyEffectOrder = item.legacyEffectOrder
      node.animation = motion.animation; node.frame = motion.frame
      if !item.moves.isEmpty { node.moves = (item.moves, MoveRows.Context(item, project: project)) }
      node.itemStart = visibleStart; node.itemEnd = visibleEnd
      node.videoFades = item.videoFades; node.suspendedEdges = suspended
      node.inputProfile = item.effectiveInputProfile(in: project)
      if case .asset(let clip) = item.content { node.inputProfileSource = project.assets.first { $0.id == clip.assetID }?.inputProfileSource }
      switch item.content {
      case .asset(let clip):
        guard let asset = project.assets.first(where: { $0.id == clip.assetID }) else { throw EditError.invalid("Render asset missing") }
        if var map = clip.retime {
          if RetimeFault.on("EB_FAULT_RETIME_ROUND"), map.pieces.contains(where: { !$0.rate.isHold && $0.rate != .normal }) {
            map.phase = try map.phase + map.frameRate.frame.scaled(by: 1, over: 2)
          }
          var local = Time.zero, children: [RenderNode] = []
          for (index, p) in map.pieces.enumerated() {
            let next = try local + p.duration
            let first = max(offset, index == 0 ? offset : local)
            let localEnd = try offset + duration
            let last = min(localEnd, index == map.pieces.count - 1 ? localEnd : next)
            if last > first {
              let window = try map.window(from: first, duration: last - first)
              let order = segments.count, pieceStart = try at + first - offset
              var child = node
              child.start = pieceStart; child.duration = try last - first
              child.contentStart = try clip.sourceIn + map.content(atLocal: first)
              child.retime = window.map
              child.segmentOrder = order
              let envelope = AudioEnvelope.make(item: item, itemStart: visibleStart, itemEnd: visibleEnd,
                contentStart: clip.sourceIn, ramps: ramps, suspendedEdges: suspended, ancestors: ancestors, project: project)
              segments.append(RenderSegment(itemID: item.id, asset: asset, start: pieceStart, duration: child.duration,
                sourceIn: try clip.sourceIn + window.sourceAdvance, lane: absoluteLane, plane: "\(path)/\(lane)", order: order,
                transforms: [item.transform], audioTracks: clip.enabledAudioTracks, volumeDB: clip.volumeDB,
                components: clip.components, retime: window.map, envelope: envelope,
                fullClipStart: visibleStart, fullClipDuration: item.duration))
              children.append(child)
            }
            local = next
          }
          return children
        }
        let order = segments.count
        let sourceTime = try asset.buildMarks.map { try $0.mediaTime(local: offset,
          clipDuration: item.duration, mediaDuration: asset.duration, rate: asset.frameRate) } ?? (clip.sourceIn + RetimeMap.content(nil, atLocal: offset))
        node.contentStart = asset.buildMarks == nil ? sourceTime : offset
        let envelope = AudioEnvelope.make(item: item, itemStart: visibleStart, itemEnd: visibleEnd,
          contentStart: clip.sourceIn, ramps: ramps, suspendedEdges: suspended, ancestors: ancestors, project: project)
        segments.append(RenderSegment(itemID: item.id, asset: asset, start: at, duration: duration,
          sourceIn: sourceTime, lane: absoluteLane, plane: "\(path)/\(lane)", order: order,
          transforms: [item.transform], audioTracks: clip.enabledAudioTracks, volumeDB: clip.volumeDB,
          components: clip.components, envelope: envelope,
          fullClipStart: visibleStart, fullClipDuration: item.duration))
        node.segmentOrder = order
      case .compound(let seq), .storyline(let seq):
        let input = try item.sequenceIn + offset
        node.contentStart = input
        // Keep the no-kit static Float gain path exactly as before; inert ancestors
        // cannot make an otherwise constant envelope take the Double product path.
        var terms = ancestors
        if item.audioFades != nil || !ramps.isEmpty {
          terms.append(AncestorTerm(start: visibleStart, end: visibleEnd,
            audioFades: item.audioFades, suspendedEdges: suspended, ramps: ramps))
        }
        let primary: Bool
        if case .compound = item.content { primary = opaqueGap } else { primary = false }
        node.children = try walk(seq, windowStart: input, windowEnd: input + duration,
          base: at, absoluteLane: absoluteLane, path: "\(path)/\(item.id)", ancestors: terms, opaqueGaps: primary)
      case .title(let title):
        node.title = title; node.contentStart = try item.sequenceIn + offset
      case .gap:
        guard opaqueGap else { return [] }
        node.opaqueBlack = true
      }
      return [node]
    }
    func walk(
      _ seq: Sequence, windowStart: Time, windowEnd: Time, base: Time,
      absoluteLane: Int, path: String, ancestors: [AncestorTerm], opaqueGaps: Bool
    ) throws -> [RenderNode] {
      var starts: [Time] = [], cursor = Time.zero
      for item in seq.items { starts.append(cursor); cursor = try cursor + item.duration }
      var spans: [(Transition, TransitionGeometry.Span)] = []
      var heads: [UUID: Time] = [:], tails: [UUID: Time] = [:]
      var normalHeads: [UUID: Time] = [:], normalTails: [UUID: Time] = [:]
      var ramps: [UUID: [TransitionRamp]] = [:], suspended: [UUID: FadeEdgeSet] = [:]
      for transition in seq.transitions {
        let span = try TransitionGeometry.span(transition, in: seq, rate: project.settings.frameRate)
        spans.append((transition, span))
        let globalStart = try base + span.start - windowStart, edit = try base + span.edit - windowStart
        if let id = transition.outgoing {
          tails[id] = span.end; normalTails[id] = span.start; suspended[id, default: []].insert(.tail)
          ramps[id, default: []].append(TransitionRamp(start: globalStart, duration: try span.duration,
            edit: edit, incoming: false, audioCrossfade: transition.audioCrossfade, shape: transition.fadeOutType))
        }
        if let id = transition.incoming {
          heads[id] = span.start; normalHeads[id] = span.end; suspended[id, default: []].insert(.head)
          ramps[id, default: []].append(TransitionRamp(start: globalStart, duration: try span.duration,
            edit: edit, incoming: true, audioCrossfade: transition.audioCrossfade, shape: transition.fadeInType))
        }
      }
      var endpoints: [UUID: [RenderNode]] = [:], nodes: [RenderNode] = []
      for i in seq.items.indices {
        let item = seq.items[i], start = starts[i], end = try start + item.duration
        let emitted = try content(item, at: start, renderStart: min(start, heads[item.id] ?? start),
          renderEnd: max(end, tails[item.id] ?? end), windowStart: windowStart, windowEnd: windowEnd,
          base: base, lane: 0, absoluteLane: absoluteLane, path: path,
          ramps: ramps[item.id] ?? [], suspended: suspended[item.id] ?? [], ancestors: ancestors, opaqueGap: opaqueGaps)
        endpoints[item.id] = emitted
        for node in emitted {
          let normalStart = try base + max(start, normalHeads[item.id] ?? start) - windowStart
          let normalEnd = try base + min(end, normalTails[item.id] ?? end) - windowStart
          if let normal = try piece(node, from: normalStart, to: normalEnd) { nodes.append(normal) }
        }
        // Connections retain their existing independent timing and local stacking.
        for c in item.connected {
          let (sum, overflow) = absoluteLane.addingReportingOverflow(c.lane)
          guard !overflow else { throw EditError.invalid("Render lane overflow") }
          let connectedStart = try start + c.anchor
          let emitted = try content(c.item, at: connectedStart, renderStart: connectedStart,
            renderEnd: connectedStart + c.item.duration, windowStart: windowStart, windowEnd: windowEnd,
            base: base, lane: c.lane, absoluteLane: sum, path: path, ramps: [], suspended: [], ancestors: ancestors, opaqueGap: false)
          nodes.append(contentsOf: emitted)
        }
      }
      for (transition, span) in spans {
        let a = max(span.start, windowStart), b = min(span.end, windowEnd)
        guard b > a else { continue }
        let start = try base + a - windowStart, end = try base + b - windowStart
        var payload = RenderTransition(kind: transition.kind, color: transition.color, direction: transition.direction,
          motion: transition.motion, whipBlur: transition.whipBlur, amount: transition.amount, start: try base + span.start - windowStart,
          duration: try span.duration)
        payload.outgoingID = transition.outgoing; payload.incomingID = transition.incoming
        var children: [RenderNode] = []
        for id in [transition.outgoing, transition.incoming].compactMap({ $0 }) {
          for node in endpoints[id] ?? [] {
            if let child = try piece(node, from: start, to: end) { children.append(child) }
          }
        }
        var group = RenderNode(itemID: transition.id, start: start, duration: try end - start,
          lane: 0, transform: Transform(), effects: [], segmentOrder: nil, children: children)
        group.transition = payload
        nodes.append(group)
      }
      return nodes.enumerated().sorted {
        $0.element.lane == $1.element.lane ? $0.offset < $1.offset : $0.element.lane < $1.element.lane
      }.map(\.element)
    }
    var extent = try sequence.duration
    for i in sequence.items.indices {
      for c in sequence.items[i].connected {
        extent = max(extent, try sequence.start(of: i) + c.anchor + c.item.duration)
      }
    }
    let roots = try walk(
      sequence, windowStart: .zero, windowEnd: extent, base: .zero,
      absoluteLane: 0, path: "root", ancestors: [], opaqueGaps: primarySequence)
    var points = [Time.zero]
    for i in sequence.items.indices {
      points.append(try sequence.start(of: i) + sequence.items[i].duration)
    }
    // Chris 11/30: a clip's sound started or stopped dead at its edge, so music cut mid-beat popped "like a plug pulled out of
    // an amp". Every sound piece now eases over 5 ms wherever its sound really starts or stops (playback and export alike).
    segments = DeclickEdges.apply(segments)
    var plan = RenderPlan(
      settings: project.settings, roots: roots,
      segments: segments.sorted { $0.lane == $1.lane ? $0.order < $1.order : $0.lane < $1.lane },
      duration: extent, editPoints: Array(Set(points)).sorted())
    // FX-DUCK: music marked "duck under voice" gets its dip from this plan's own heard words (derived, never stored).
    try MusicDuckingPlan.attach(&plan, project: project, sequence: sequence, sequencePath: sequencePath, given: duckSpeech)
    return plan
  }
}

/// Final Cut-style de-click (Chris 11/30): a 5 ms S-curve at each edge where a piece's sound starts or stops, too short to
/// hear as a fade but enough to stop the speaker from jumping in one sample. An edge that runs straight on into the same
/// recording (a blade cut left in place, or the pieces of one speed-changed clip) is left alone, so nothing dips there.
public enum DeclickEdges {
  public static let length = try! Time(1, 200)
  static func continuous(_ a: RenderSegment, into b: RenderSegment) -> Bool {
    guard a.asset.id == b.asset.id, a.audioTracks == b.audioTracks, a.lane == b.lane, (try? a.end) == b.start else { return false }
    if a.itemID == b.itemID { return true }
    guard a.retime == nil, b.retime == nil, a.volumeDB == b.volumeDB else { return false }
    return (try? a.sourceIn + a.duration) == b.sourceIn
  }
  /// The envelope without its edge ease, and the ease itself (export uses the plain gain away from the 5 ms edges).
  public static func split(_ envelope: AudioEnvelope, start: Time, end: Time) -> (base: AudioEnvelope, edge: AncestorTerm?) {
    guard let last = envelope.ancestors.last, last.start == start, last.end == end, last.ramps.isEmpty, last.suspendedEdges.isEmpty,
      let fades = last.audioFades, (fades.fadeIn?.length ?? length) == length, (fades.fadeOut?.length ?? length) == length
    else { return (envelope, nil) }
    var base = envelope; base.ancestors.removeLast(); return (base, last)
  }
  public static func apply(_ segments: [RenderSegment]) -> [RenderSegment] {
    if ProcessInfo.processInfo.environment["EDITBETTER_TEST_NODECLICK"] == "1" { return segments }  // hidden A/B test only
    var out = segments
    for i in segments.indices {
      let s = segments[i]
      guard !s.isHold, !s.audioTracks.isEmpty, s.components != .videoOnly, let end = try? s.end else { continue }
      let head = !segments.contains { continuous($0, into: s) }, tail = !segments.contains { continuous(s, into: $0) }
      guard head || tail else { continue }
      out[i].envelope.ancestors.append(AncestorTerm(start: s.start, end: end, audioFades: FadePair(
        fadeIn: head ? Fade(length: length) : nil, fadeOut: tail ? Fade(length: length) : nil)))
    }
    return out
  }
}

/// The app and its benchmarks share this exact backing-pixel sizing rule.
public enum ViewerConfiguration {
  public static func renderSize(project: CGSize, backing: CGSize) -> CGSize {
    let w = max(1, backing.width)
    let h = max(1, backing.height)
    let scale = min(1, w / project.width, h / project.height)
    return CGSize(
      width: min(project.width, floor(w), max(1, (project.width * scale).rounded())),
      height: min(project.height, floor(h), max(1, (project.height * scale).rounded())))
  }
}
public struct CompositionDiagnostic: Sendable, Equatable, CustomStringConvertible {
  public var itemID: UUID
  public var message: String
  public var description: String { "Clip \(itemID): \(message)" }
}
public struct CompositionPackage: @unchecked Sendable {
  public var resolvedProfileAssets:[Asset] {
    let assetByOrder=Dictionary(uniqueKeysWithValues:plan.segments.map{($0.order,$0.asset.id)})
    var found:[UUID:(InputProfile,String?)]=[:]
    func visit(_ nodes:[RenderNode]) {
      for node in nodes { if let order=node.segmentOrder,let id=assetByOrder[order] { found[id]=(node.inputProfile,node.inputProfileSource) };visit(node.children) }
    }
    visit(plan.roots)
    return sourceProject.assets.compactMap { original in
      guard original.inputProfile == nil,original.inputProfileOverride == nil,let detection=found[original.id],detection.0 != .unknown else { return nil }
      var asset=original;asset.inputProfile=detection.0;asset.inputProfileSource=detection.1;return asset
    }
  }
  public let mediaProtection: MediaProtectionLease
  public let sourceProject: Project
  public let sequencePath: [UUID]
  public let usesProxies: Bool
  public let composition: AVMutableComposition
  public let videoComposition: AVMutableVideoComposition
  public let playbackVideoComposition: AVMutableVideoComposition?
  public let audioMix: AVMutableAudioMix
  public let plan: RenderPlan
  public let audioTrackCount: Int
  public let videoTracks: [AVAssetTrack]
  public let diagnostics: [CompositionDiagnostic]
  public func withVideoComposition(_ video:AVMutableVideoComposition) -> CompositionPackage {
    CompositionPackage(mediaProtection:mediaProtection,sourceProject:sourceProject,sequencePath:sequencePath,usesProxies:usesProxies,
      composition:composition,videoComposition:video,playbackVideoComposition:playbackVideoComposition,audioMix:audioMix,plan:plan,audioTrackCount:audioTrackCount,videoTracks:videoTracks,diagnostics:diagnostics)
  }
  /// A diagnostic copy for negative controls; never mutates the viewer's package.
  public func forcingMatrix(_ matrix: String) -> CompositionPackage {
    let video = videoComposition.mutableCopy() as! AVMutableVideoComposition
    video.instructions = video.instructions.map { ($0 as! FrameInstruction).forcingMatrix(matrix) }
    return CompositionPackage(
      mediaProtection: mediaProtection, sourceProject: sourceProject, sequencePath: sequencePath, usesProxies: usesProxies,
      composition: composition, videoComposition: video, playbackVideoComposition: playbackVideoComposition, audioMix: audioMix,
      plan: plan, audioTrackCount: audioTrackCount, videoTracks: videoTracks,
      diagnostics: diagnostics)
  }
  @MainActor public func playerItem(frameDelivery: CompositorFrameDelivery? = nil) -> AVPlayerItem {
    let item = AVPlayerItem(asset: composition)
    if let frameDelivery {
      let video = (playbackVideoComposition ?? videoComposition).mutableCopy() as! AVMutableVideoComposition
      video.instructions = video.instructions.map { ($0 as! FrameInstruction).delivering(to: frameDelivery) }
      item.videoComposition = video
    } else {
      item.videoComposition = playbackVideoComposition ?? videoComposition
    }
    item.audioMix = audioMix
    item.audioTimePitchAlgorithm = .timeDomain
    item.seekingWaitsForVideoCompositionRendering = true
    return item
  }
  public func delivering(to delivery: CompositorFrameDelivery) -> AVMutableVideoComposition {
    let video = videoComposition.mutableCopy() as! AVMutableVideoComposition
    video.instructions = video.instructions.map { ($0 as! FrameInstruction).delivering(to: delivery) }
    return video
  }
}

public actor CompositionBuilder {
  private struct Loaded {
    // AVAssetTrack needs its owning asset alive while time ranges are inserted.
    var asset: AVURLAsset
    var stamp: SourceFileStamp?
    var video: [AVAssetTrack]
    var audio: [AVAssetTrack]
    var preferred: CGAffineTransform
    var color: VideoColorMetadata
  }
  private struct Slot {
    var track: AVMutableCompositionTrack
    var end: Time
    var gains: [GainRegion] = []
    var envelopes: [GainEnvelopeRegion] = []
  }
  private var cache: [String: Loaded] = [:]
  private var legacyProfiles: [String:CameraDetection] = [:]
  /// Video and audio reuse the same stamped source cache, even when proxy video is selected.
  private func loadedSource(_ source: Asset) async throws -> Loaded {
    let key =
      "\(source.path)|\(source.identity.fileSize)|\(source.identity.modificationDate.timeIntervalSinceReferenceDate)|\(source.identity.volumeUUIDString ?? "")|\(source.identity.fileIdentifier ?? 0)"
    let stamp = try? SourceFileStamp.read(URL(fileURLWithPath: source.path))
    if let old = cache[key], stamp == nil || old.stamp != stamp { cache.removeValue(forKey: key) }
    if let old = cache[key] {
      return old
    } else {
      let asset = try SourceAsset.open(path: source.path, identity: source.identity)
      let videos = (try? await asset.loadTracks(withMediaType: .video)) ?? []
      let audios = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
      let preferred = (try? await videos.first?.load(.preferredTransform)) ?? .identity
      let formats = (try? await videos.first?.load(.formatDescriptions)) ?? []
      let color =
        formats.first.map(VideoColorMetadata.init)
        ?? VideoColorMetadata(width: source.width, height: source.height)
      let entry = Loaded(
        asset: asset, stamp: stamp, video: videos, audio: audios, preferred: preferred, color: color)
      cache[key] = entry
      return entry
    }
  }
  public init() {}
  public func build(
    _ project: Project, viewerSize: CGSize? = nil, sequencePath: [UUID] = [],
    media: ViewerMedia = .original, resources: RenderResources = .empty, previewPolicy: PreviewPolicy = .committedOnly, captions: CaptionFrameTable? = nil, renders: RenderStore? = nil
  )
    async throws
    -> CompositionPackage
  {
    let captionTable = captions ?? (project.captions?.enabled == true ? CaptionLayout.layout(project: project, sequencePath: sequencePath).table : nil)
    // N2-I1-01: every rebuild (edit, Undo, settle, export, measure) grants each
    // first-strike color failure one retry; a second consecutive failure stays off.
    ColorKernelDiagnostics.shared.retryTransientFailures()
    let mediaProtection = MediaProtection.shared.pin(project.assets.map { URL(fileURLWithPath:$0.path) })
    let originalPlaneSizes = Dictionary(uniqueKeysWithValues: project.assets.map { asset in
      let size = MotionModel.uprightSize(asset)
      return (asset.id, CGSize(width: size.width, height: size.height))
    })
    let originals = Dictionary(uniqueKeysWithValues: project.assets.map { ($0.id, $0) })
    var renderingProject = project
    renderingProject.assets = project.assets.map { ProxyPolicy.displayAsset($0, mode: media) }
    let used = zip(project.assets, renderingProject.assets).contains { $0.path != $1.path }
    var plan = try W3Fault.$exporting.withValue(resources.receipts != nil && W3Fault.on("EB_FAULT_W3_EXPORT_NOROWS")) {
      try RenderPlan.make(renderingProject, sequencePath: sequencePath)
    }
    // Version-2 packages from before Custom LUT have no persisted profile. Resolve
    // from the ORIGINAL, before proxy substitution, so PNG/headless/export also
    // show untreated log flat. Workspace persists this resolution on normal open.
    var resolved: [UUID:CameraDetection] = [:]
    for asset in project.assets where asset.inputProfile == nil && asset.inputProfileOverride == nil && (asset.kind == .videoAudio || asset.kind == .videoOnly) {
      let url=URL(fileURLWithPath:asset.path)
      if let stamp=try? SourceFileStamp.read(url) {
        let key="\(url.path)|\(stamp)"
        if let cached=legacyProfiles[key] { resolved[asset.id]=cached }
        else {
          let profile=(try? await MediaImporter.cameraDetection(at:url)) ?? CameraDetection(profile:.unknown,evidence:"Camera metadata inspection unavailable")
          resolved[asset.id]=profile
          if legacyProfiles.count >= 256 { legacyProfiles.removeAll() }
          legacyProfiles[key]=profile
        }
      }
    }
    let assetsByOrder=Dictionary(uniqueKeysWithValues:plan.segments.map{($0.order,$0.asset.id)})
    func profiles(_ nodes:inout [RenderNode]) {
      for i in nodes.indices {
        if let order=nodes[i].segmentOrder, let assetID=assetsByOrder[order],
          let profile=resolved[assetID] {
          nodes[i].inputProfile=profile.profile
          nodes[i].inputProfileSource=profile.evidence
        }
        profiles(&nodes[i].children)
      }
    }
    if !resolved.isEmpty { var roots=plan.roots; profiles(&roots); plan.roots=roots }
    let composition = AVMutableComposition()
    let video = AVMutableVideoComposition()
    let mix = AVMutableAudioMix()
    let size = CGSize(width: plan.settings.width, height: plan.settings.height)
    video.customVideoCompositorClass = FrameCompositor.self
    video.renderSize =
      viewerSize.map { ViewerConfiguration.renderSize(project: size, backing: $0) } ?? size
    video.frameDuration = try plan.settings.frameRate.frame.cmTime
    video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
    video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
    video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
    var pools: [String: [Slot]] = [:]
    var layers: [Int: CompositorLayer] = [:]
    var diagnostics: [CompositionDiagnostic] = resources.issues.map { CompositionDiagnostic(itemID:$0.itemID,message:$0.reason) }
    func lutDiagnostics(_ nodes:[RenderNode]) {
      for node in nodes {
        if let title = node.title {
          diagnostics.append(contentsOf: TitleRenderer.diagnostics(title, canvas: size).map { CompositionDiagnostic(itemID: node.itemID, message: $0) })
        }
        for effect in node.effects where effect.enabled {
          if case .customLUT(let ref)=effect.payload,ref.enabled,!ColorPipeline.accepts(ref,profile:node.inputProfile),!diagnostics.contains(where:{$0.itemID == node.itemID && $0.message.hasPrefix("LUT ")}) {
            diagnostics.append(CompositionDiagnostic(itemID:node.itemID,message:"LUT input profile changed — choose again"))
          }
        }
        lutDiagnostics(node.children)
      }
    }
    lutDiagnostics(plan.roots)
    func report(_ segment: RenderSegment, _ message: String) {
      diagnostics.append(CompositionDiagnostic(itemID: segment.itemID, message: message))
    }
    func insert(
      _ source: AVAssetTrack, segment: RenderSegment, type: AVMediaType, key: String,
      overlap: TrackOverlap, frame: CMTime = .invalid
    )
      throws -> CMPersistentTrackID
    {
      let range = overlap.sourceRange
      guard let first = try segment.timelineTime(ofContent: Time(range.start)),
        let lastTime = try segment.timelineTime(ofContent: Time(CMTimeRangeGetEnd(range)))
      else { throw EditError.invalid("retime_overlap_outside_piece") }
      let destination = first.cmTime
      var slots = pools[key] ?? []
      let index = slots.firstIndex { $0.end <= segment.start } ?? slots.count
      if index == slots.count {
        guard
          let track = composition.addMutableTrack(
            withMediaType: type,
            preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw EditError.invalid("Cannot create composition track") }
        slots.append(Slot(track: track, end: .zero))
      }
      try slots[index].track.insertTimeRange(range, of: source, at: destination)
      let insertedDuration = try lastTime - first
      if range.duration != insertedDuration.cmTime {
        slots[index].track.scaleTimeRange(CMTimeRange(start: destination, duration: range.duration), toDuration: insertedDuration.cmTime)
      }
      if type == .video, overlap.tail > .zero {
        let frameDuration =
          frame.isNumeric && frame > .zero
          ? CMTimeMinimum(frame, range.duration)
          : CMTimeMinimum(video.frameDuration, range.duration)
        let tailStart = CMTimeAdd(destination, insertedDuration.cmTime)
        let last = CMTimeRange(
          start: CMTimeSubtract(CMTimeRangeGetEnd(range), frameDuration), duration: frameDuration)
        try slots[index].track.insertTimeRange(last, of: source, at: tailStart)
        slots[index].track.scaleTimeRange(
          CMTimeRange(start: tailStart, duration: frameDuration), toDuration: try (segment.end - lastTime).cmTime)
      }
      slots[index].end = try segment.end
      if type == .audio {
        slots[index].envelopes.append(GainEnvelopeRegion(
          range: CMTimeRange(start: segment.start.cmTime, duration: segment.duration.cmTime), envelope: segment.envelope))
        slots[index].gains.append(
          GainRegion(
            range: CMTimeRange(
              start: segment.start.cmTime,
              duration: segment.duration.cmTime), gain: Float(pow(10, segment.volumeDB / 20))))
      }
      let id = slots[index].track.trackID
      pools[key] = slots
      return id
    }
    for segment in plan.segments.sorted(by: {
      $0.start == $1.start ? $0.order < $1.order : $0.start < $1.start
    }) {
      var mediaUnavailable =
        segment.asset.status != .online
        || !FileManager.default.fileExists(atPath: segment.asset.path)
      var pictureOffline = mediaUnavailable
      var coverageStart = segment.start
      if !mediaUnavailable && segment.asset.kind == .stillImage {
        let url = URL(fileURLWithPath: segment.asset.path)
        let image = CGImageSourceCreateWithURL(url as CFURL, nil)
        let valid = image.map { CGImageSourceGetCount($0) > 0 } ?? false
        if !valid {
          pictureOffline = true
          report(segment, "Still-image format unavailable; picture offline")
        }
      }
      var loaded: Loaded?
      if !mediaUnavailable && segment.asset.kind != .stillImage {
        loaded = try await loadedSource(segment.asset)
        if loaded?.video.isEmpty == true && loaded?.audio.isEmpty == true {
          mediaUnavailable = true
          pictureOffline = true
          report(segment, "No readable media tracks")
        }
      }
      if segment.components != .audioOnly && segment.asset.kind != .audioOnly {
        var id = kCMPersistentTrackID_Invalid
        if !mediaUnavailable && segment.asset.kind != .stillImage {
          do {
            guard let source = loaded?.video.first,
              !(try await source.load(.formatDescriptions)).isEmpty
            else {
              throw EditError.invalid("Video track/format unavailable")
            }
            let available = try await source.load(.timeRange)
            if let marks = segment.asset.buildMarks, let rate = segment.asset.frameRate {
              // A single settled source frame is scaled over the hold. Ranges are
              // cut on the FULL clip clock before any compound window is applied.
              let local = try segment.start - (segment.fullClipStart ?? segment.start)
              let pieces = try marks.ranges(localStart: local, duration: segment.duration,
                clipDuration: segment.fullClipDuration ?? segment.duration,
                mediaDuration: segment.asset.duration, rate: rate)
              guard let track = composition.addMutableTrack(withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid) else { throw RenderError.missingFrame }
              for piece in pieces {
                let destination = try segment.start + piece.offset
                let wanted = CMTimeRange(start: piece.sourceStart.cmTime, duration: piece.sourceDuration.cmTime)
                let overlap = try TrackOverlap.make(request: wanted, available: available)
                let range = overlap.sourceRange, at = try destination + overlap.offset
                try track.insertTimeRange(range, of: source, at: at.cmTime)
                if piece.sourceDuration != piece.duration {
                  guard overlap.offset == .zero else { throw EditError.invalid("Settled source frame unavailable") }
                  track.scaleTimeRange(CMTimeRange(start: at.cmTime, duration: range.duration),
                    toDuration: piece.duration.cmTime)
                } else if overlap.tail > .zero {
                  // A muted audio track can make movie duration slightly longer
                  // than video. Retain today's last-picture padding, rather than
                  // turning an otherwise valid marked movie into offline media.
                  let end = try Time(CMTimeRangeGetEnd(range))
                  let finalFrame = try rate.isAligned(end) ? end - rate.frame : rate.floor(end)
                  let last = CMTimeRange(start: max(range.start, finalFrame.cmTime), end: end.cmTime)
                  let tail = CMTimeAdd(at.cmTime, range.duration)
                  try track.insertTimeRange(last, of: source, at: tail)
                  track.scaleTimeRange(CMTimeRange(start: tail, duration: last.duration), toDuration: overlap.tail.cmTime)
                }
                if piece.offset == .zero { coverageStart = at }
              }
              id = track.trackID
              pools["video/generator/\(segment.order)"] = [Slot(track: track, end: try segment.end)]
            } else if segment.isHold {
              let rate = segment.asset.frameRate ?? plan.settings.frameRate
              let held = try rate.floor(segment.sourceStart)
              let frame = CMTimeRange(start: held.cmTime, duration: try rate.frame.cmTime)
              guard CMTimeRangeContainsTimeRange(available, otherRange: frame),
                let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
              else { throw EditError.invalid("hold_frame_unavailable") }
              try track.insertTimeRange(frame, of: source, at: segment.start.cmTime)
              track.scaleTimeRange(CMTimeRange(start: segment.start.cmTime, duration: frame.duration), toDuration: segment.duration.cmTime)
              id = track.trackID
              pools["video/hold/\(segment.order)"] = [Slot(track: track, end: try segment.end)]
            } else {
              let wanted = CMTimeRange(start: segment.sourceStart.cmTime, duration: segment.sourceDuration.cmTime)
              let overlap = try TrackOverlap.make(request: wanted, available: available)
              guard let coverage = try segment.timelineTime(ofContent: Time(overlap.sourceRange.start)) else { throw EditError.invalid("retime_overlap_outside_piece") }
              coverageStart = coverage
              id = try insert(source, segment: segment, type: .video, key: "video/\(segment.lane)",
                overlap: overlap, frame: await source.load(.minFrameDuration))
            }
          } catch {
            pictureOffline = true
            report(segment, "Picture offline: \(error)")
          }
        }
        layers[segment.order] = CompositorLayer(
          segment: segment, trackID: id,
          preferred: loaded?.preferred ?? .identity, offline: pictureOffline, blank: false,
          coverageStart: coverageStart,
          color: loaded?.color
            ?? VideoColorMetadata(width: segment.asset.width, height: segment.asset.height),
          originalPlaneSize: originalPlaneSizes[segment.asset.id],
          sourceStamp: loaded?.stamp ?? (try? SourceFileStamp.read(URL(fileURLWithPath: segment.asset.path))))
      }
      if !mediaUnavailable, !segment.isHold, segment.components != .videoOnly, let loaded {
        for index in segment.audioTracks {
          do {
            let original = originals[segment.asset.id] ?? segment.asset
            // Existing proxies contain uncorrected AAC. Keep their video, but read sound
            // from the same corrected original used by export; no proxy regeneration.
            let audio = original.path != segment.asset.path && ProcessInfo.processInfo.environment["EB_FAULT_REBUILD_PROXY_AUDIO"] != "1"
              ? try await loadedSource(original).audio : loaded.audio
            guard audio.indices.contains(index - 1),
              let format = try await audio[index - 1].load(.formatDescriptions).first
            else {
              throw EditError.invalid("Audio track \(index)/format unavailable")
            }
            let source = audio[index - 1]
            let available = try await source.load(.timeRange)
            let wanted = CMTimeRange(
              start: segment.sourceStart.cmTime, duration: segment.sourceDuration.cmTime)
            let overlap = try TrackOverlap.make(request: wanted, available: available)
            // B14: one composition track never changes channel layout or rate. A clip-volume tap on a track that
            // went stereo (iPhone) → mono (Lumix) stalled the audio clock, so playback froze after that point.
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
            // Chris 11/30: nor its sound TYPE. An MP4's AAC followed by a 6K camera clip's PCM on one track re-prepared the
            // tap, which was never pulled again: sound died at the cut and the next playhead move froze playback.
            // Chris 11/30 (later): nor its sample layout. His 16-bit outro after the 24-bit 6K clips (both 'lpcm') still shared
            // a track; once playback reached the outro, that track's tap went silent for good and the 6K dialogue with it.
            // Any difference in the stream description now gets its own track.
            let layout = "\(asbd?.mChannelsPerFrame ?? 0)ch@\(Int(asbd?.mSampleRate ?? 0))/\(asbd?.mFormatID ?? 0)"
              + "/\(asbd?.mFormatFlags ?? 0)/\(asbd?.mBitsPerChannel ?? 0)/\(asbd?.mBytesPerFrame ?? 0)/\(asbd?.mFramesPerPacket ?? 0)"
            _ = try insert(
              source, segment: segment, type: .audio, key: "audio/\(segment.lane)/\(index)/\(layout)" + (segment.retime.map { $0.preservePitch ? "/pitch" : "/vari" } ?? ""),
              overlap: overlap)
          } catch { report(segment, "Skipped audio: \(error)") }
        }
      }
    }
    var parameters: [AVMutableAudioMixInputParameters] = []
    var videoTracks: [AVAssetTrack] = []
    for key in pools.keys.sorted() {
      for slot in pools[key]! {
        if key.hasPrefix("video/") {
          videoTracks.append(slot.track)
        } else {
          let p = AVMutableAudioMixInputParameters(track: slot.track)
          if key.hasSuffix("/vari") { p.audioTimePitchAlgorithm = .varispeed }
          else if key.hasSuffix("/pitch"), !RetimeFault.on("EB_FAULT_PITCH_DEFAULT") { p.audioTimePitchAlgorithm = .timeDomain }
          if slot.envelopes.contains(where: { !$0.envelope.isUnity }) || TapLog.all {
            p.audioTapProcessor = try makeGainTap(slot.gains, envelopes: slot.envelopes, label: "\(key)#\(slot.track.trackID)")
          }
          parameters.append(p)
        }
      }
    }
    guard
      let clock = composition.addMutableTrack(
        withMediaType: .video,
        preferredTrackID: kCMPersistentTrackID_Invalid)
    else { throw EditError.invalid("Cannot create timing track") }
    videoTracks.append(clock)
    let clockDuration = try max(plan.settings.frameRate.frame, plan.duration)
    let timingSource = try await CompositionClock.shared.video(
      rate: plan.settings.frameRate, duration: clockDuration)
    try clock.insertTimeRange(
      CMTimeRange(start: .zero, duration: try plan.settings.frameRate.frame.cmTime), of: timingSource, at: .zero)
    clock.scaleTimeRange(CMTimeRange(start: .zero, duration: try plan.settings.frameRate.frame.cmTime),
      toDuration: clockDuration.cmTime)
    var boundaries = try plan.unitBoundaries()
    boundaries.append(clockDuration)
    boundaries.append(contentsOf: layers.values.map(\.coverageStart))
    boundaries = Array(Set(boundaries)).sorted()
    let builtLayers = layers
    @Sendable func active(_ nodes: [RenderNode], at time: Time) throws -> [CompositorNode] {
      try nodes.compactMap { node in
        guard node.start <= time, try node.end > time else { return nil }
        var layer = node.segmentOrder.flatMap { builtLayers[$0] }
        if let start = layer?.coverageStart, time < start { layer?.blank = true }
        return CompositorNode(
          node: node, layer: layer,
          children: try active(node.children, at: time))
      }
    }
    video.instructions = try (0..<max(0, boundaries.count - 1)).map { i in
      FrameInstruction(
        range: CMTimeRange(
          start: boundaries[i].cmTime,
          duration: try (boundaries[i + 1] - boundaries[i]).cmTime),
        roots: try active(plan.roots, at: boundaries[i]), projectSize: size,
        clockTrackID: clock.trackID, resources:resources, previewPolicy:previewPolicy, captions: captionTable)
    }
    var playbackVideo: AVMutableVideoComposition?
    if let renders, sequencePath.isEmpty, !RenderFault.on("EB_FAULT_RENDER_IGNORE_FILES") {
      let generation = RenderInputs.generation
      let map: RenderMap?
      do { map = try RenderMap.make(project, resources: resources) }
      catch {
        if RenderFault.on("EB_FAULT_RENDER_MAP_UNCAUGHT") { throw error }
        FileHandle.standardError.write(Data("Render unavailable; playing live: the render map could not be planned: \(error)\n".utf8))
        map = nil
      }
      var rendered: [(RenderChunk, RenderedLayer)] = []
      var renderTrack: AVMutableCompositionTrack?
      for chunk in map?.chunks ?? [] {
        guard chunk.blocked == nil, let key = chunk.key, renders.exists(key, project: project.id) else { continue }
        let url = renders.url(key, project: project.id)
        do {
          let asset = AVURLAsset(url: url)
          guard try await asset.load(.isReadable), let source = try await asset.loadTracks(withMediaType: .video).first,
            try await asset.load(.duration) >= chunk.duration.cmTime else { throw RenderError.missingFrame }
          if renderTrack == nil {
            renderTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            if let renderTrack { videoTracks.insert(renderTrack, at: 0) } // clock stays last for export windows
          }
          guard let renderTrack else { throw RenderError.missingFrame }
          try renderTrack.insertTimeRange(CMTimeRange(start: .zero, duration: chunk.duration.cmTime), of: source, at: chunk.start.cmTime)
          rendered.append((chunk, RenderedLayer(trackID: renderTrack.trackID, key: key, chunkStart: chunk.start, generation: generation)))
        } catch {
          FileHandle.standardError.write(Data("Render unavailable; playing live: \(url.lastPathComponent): \(error)\n".utf8))
        }
      }
      if !rendered.isEmpty {
        let playback = video.mutableCopy() as! AVMutableVideoComposition
        var playbackBoundaries = boundaries
        for (chunk, _) in rendered { playbackBoundaries += [chunk.start, try chunk.start + chunk.duration] }
        playbackBoundaries = Array(Set(playbackBoundaries)).sorted()
        playback.instructions = try zip(playbackBoundaries, playbackBoundaries.dropFirst()).map { a, b in
          let layer = rendered.first { pair in pair.0.start <= a && ((try? pair.0.start + pair.0.duration) ?? .zero) > a }?.1
          return FrameInstruction(range: CMTimeRange(start: a.cmTime, duration: try (b - a).cmTime),
            roots: try active(plan.roots, at: a), projectSize: size, clockTrackID: clock.trackID,
            resources: resources, previewPolicy: previewPolicy, captions: captionTable, rendered: layer)
        }
        playbackVideo = playback
      }
    }
    mix.inputParameters = parameters
    return CompositionPackage(
      mediaProtection: mediaProtection, sourceProject: project, sequencePath: sequencePath, usesProxies: used,
      composition: composition, videoComposition: video, playbackVideoComposition: playbackVideo, audioMix: mix,
      plan: plan, audioTrackCount: parameters.count, videoTracks: videoTracks,
      diagnostics: diagnostics)
  }
}

private final class GainState {
  let intervals: [GainRegion]
  let envelopes: [GainEnvelopeRegion]
  var table: AudioGain.SlicedTable?
  var format = AudioStreamBasicDescription()
  var sampleRate: Int32 = 48000
  var storage: UnsafeMutableBufferPointer<GainBoundary> = .allocate(capacity: 0)
  var covered: UnsafeMutableBufferPointer<Range<Int64>> = .allocate(capacity: 0)
  var coveredList: [Range<Int64>] = []
  let label: String
  var logSum = 0.0, logFrames = 0, logStart: Int64 = 0
  init(_ intervals: [GainRegion], envelopes: [GainEnvelopeRegion], label: String) { self.intervals = intervals; self.envelopes = envelopes; self.label = label }
  deinit { storage.deallocate(); covered.deallocate() }
  func prepare(_ format: AudioStreamBasicDescription) {
    self.format = format
    sampleRate = Int32(max(1, min(Double(Int32.max), format.mSampleRate)))
    if envelopes.contains(where: { !$0.envelope.isConstant }) {
      table = AudioGain.prepareSlices(envelopes, sampleRate: sampleRate)
    } else { table = nil }
    let boundaries = AudioGain.boundaries(intervals, sampleRate: sampleRate)
    storage.deallocate()
    storage = .allocate(capacity: boundaries.count)
    for i in boundaries.indices { storage[i] = boundaries[i] }
    coveredList = AudioGain.coveredRanges(envelopes.map(\.range), sampleRate: sampleRate)
    covered.deallocate()
    covered = .allocate(capacity: coveredList.count)
    for i in coveredList.indices { covered[i] = coveredList[i] }
  }
}
/// Lean test hook (11/30, hidden test runs only): EDITBETTER_TEST_TAPLOG=1 prints what each tapped sound track delivers while
/// playing ("TAPLOG", every ~0.25 s); EDITBETTER_TEST_TAPALL=1 also taps unity tracks so every track is visible.
enum TapLog {
  static let on = ProcessInfo.processInfo.environment["EDITBETTER_TEST_TAPLOG"] == "1"
  static let all = ProcessInfo.processInfo.environment["EDITBETTER_TEST_TAPALL"] == "1"
  static let noGate = ProcessInfo.processInfo.environment["EDITBETTER_TEST_NOGATE"] == "1"
  fileprivate static func outsidePeak(_ state: GainState, _ list: UnsafeMutablePointer<AudioBufferList>, frames: Int, start: Int64) -> (count: Int, peak: Float)? {
    let open = AudioGain.uncovered(state.coveredList, startSample: start, frames: frames)
    var peak: Float = 0
    for b in UnsafeMutableAudioBufferListPointer(list) {
      guard let d = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
      let ch = max(1, Int(b.mNumberChannels))
      for n in open where (n + 1) * ch <= Int(b.mDataByteSize) / 4 { for c in 0..<ch { peak = max(peak, abs(d[n * ch + c])) } }
    }
    return (open.count, peak)
  }
  fileprivate static func note(_ state: GainState, _ list: UnsafeMutablePointer<AudioBufferList>, frames: Int, start: Int64, flags: MTAudioProcessingTapFlags) {
    if state.logFrames == 0 { state.logStart = start }
    for b in UnsafeMutableAudioBufferListPointer(list) {
      guard let d = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
      for i in 0..<Int(b.mDataByteSize) / 4 { state.logSum += Double(d[i] * d[i]) }
    }
    state.logFrames += frames
    if state.logFrames >= Int(state.sampleRate) / 4 {
      let rms = (state.logSum / Double(max(1, state.logFrames))).squareRoot()
      let line = String(format: "TAPLOG %@ t=%.3f dB=%.1f flags=%u\n", state.label, Double(state.logStart) / Double(state.sampleRate),
        20 * log10(rms + 1e-9), flags)
      FileHandle.standardOutput.write(Data(line.utf8))
      state.logSum = 0; state.logFrames = 0
    }
  }
}
private func makeGainTap(_ intervals: [GainRegion], envelopes: [GainEnvelopeRegion], label: String) throws -> MTAudioProcessingTap {
  let state = GainState(intervals, envelopes: envelopes, label: label)
  let pointer = Unmanaged.passRetained(state).toOpaque()
  var callbacks = MTAudioProcessingTapCallbacks(
    version: kMTAudioProcessingTapCallbacksVersion_0, clientInfo: pointer,
    init: { _, info, storage in storage.pointee = info },
    finalize: { tap in
      Unmanaged<GainState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
    },
    prepare: { tap, _, format in
      Unmanaged<GainState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
        .prepare(format.pointee)
    }, unprepare: nil,
    process: { tap, frames, _, list, outFrames, outFlags in
      var range = CMTimeRange.invalid
      guard
        MTAudioProcessingTapGetSourceAudio(tap, frames, list, outFlags, &range, outFrames) == noErr
      else {
        if TapLog.on { FileHandle.standardOutput.write(Data("TAPLOG \(Unmanaged<GainState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().label) SOURCE-ERROR\n".utf8)) }
        outFrames.pointee = 0
        return
      }
      let state = Unmanaged<GainState>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
        .takeUnretainedValue()
      guard outFrames.pointee > 0, range.start.isNumeric,
        state.format.mFormatFlags & kAudioFormatFlagIsFloat != 0
      else {
        if TapLog.on {
          var peak: Float = 0
          for b in UnsafeMutableAudioBufferListPointer(list) { if let d = b.mData?.assumingMemoryBound(to: Float.self) { for i in 0..<Int(b.mDataByteSize) / 4 { peak = max(peak, abs(d[i])) } } }
          FileHandle.standardOutput.write(Data("TAPLOG \(state.label) SKIP frames=\(outFrames.pointee) numeric=\(range.start.isNumeric) start=\(range.start.seconds) dur=\(range.duration.seconds) peak=\(peak) flags=\(state.format.mFormatFlags)\n".utf8))
        }
        return
      }
      let sample = CMTimeConvertScale(
        range.start, timescale: state.sampleRate, method: .roundTowardZero
      ).value
      if let table = state.table {
        AudioGain.process(table: table, buffers: list, frames: Int(outFrames.pointee), startSample: sample,
          bits: state.format.mBitsPerChannel)
      } else { AudioGain.process(
        boundaries: UnsafeBufferPointer(state.storage), buffers: list,
        frames: Int(outFrames.pointee), startSample: sample, bits: state.format.mBitsPerChannel) }
      let leak = TapLog.on ? TapLog.outsidePeak(state, list, frames: Int(outFrames.pointee), start: sample) : nil
      if !TapLog.noGate {
        AudioGain.silenceOutside(UnsafeBufferPointer(state.covered), buffers: list, frames: Int(outFrames.pointee), startSample: sample,
          bits: state.format.mBitsPerChannel)
      }
      if TapLog.on {
        TapLog.note(state, list, frames: Int(outFrames.pointee), start: sample, flags: outFlags.pointee)
        if let leak, leak.peak > 0.0005 {
          let after = TapLog.outsidePeak(state, list, frames: Int(outFrames.pointee), start: sample)?.peak ?? 0
          FileHandle.standardOutput.write(Data(String(format: "TAPLOG %@ PAST-CLIP t=%.4f frames=%d outside=%d peak=%.4f played=%.4f\n", state.label,
            Double(sample) / Double(state.sampleRate), Int(outFrames.pointee), leak.count, leak.peak, after).utf8))
        }
      }
    })
  var tap: MTAudioProcessingTap?
  let status = MTAudioProcessingTapCreate(
    kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
  guard status == noErr, let tap else {
    Unmanaged<GainState>.fromOpaque(pointer).release()
    throw EditError.invalid("Cannot create clip-volume processing tap")
  }
  return tap
}
