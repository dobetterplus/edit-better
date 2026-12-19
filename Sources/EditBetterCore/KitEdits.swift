import Foundation

/// An edit in one sequence, independent of pointer geometry. A nil side is an edge fade.
public struct EditRef: Equatable, Sendable {
  public var sequencePath: [UUID]
  public var outgoing: UUID?, incoming: UUID?
  public init(sequencePath: [UUID] = [], outgoing: UUID? = nil, incoming: UUID? = nil) {
    self.sequencePath = sequencePath; self.outgoing = outgoing; self.incoming = incoming
  }
}
public struct TransitionPlan: Sendable {
  public enum Choice: String, Sendable { case no, trim, shorter }
  public struct Request: Sendable {
    public let edit: EditRef, transition: Transition
    public let available: Time
    public let headShortfallFrames: Int64, tailShortfallFrames: Int64
    public let overlapPossible: Bool
    public var fits: Bool { available >= transition.duration }
    public var impossible: Bool {
      edit.outgoing != nil && edit.incoming != nil && !overlapPossible && (headShortfallFrames > 0 || tailShortfallFrames > 0)
    }
  }
  public let requests: [Request]
  public let project: Project
  public var short: [Request] { requests.filter { !$0.fits } }
  public var shortening: Time {
    (try? project.settings.frameRate.time(short.reduce(Int64(0)) { $0 + $1.headShortfallFrames + $1.tailShortfallFrames })) ?? .zero
  }
  /// Re-evaluate against a trial project as trims change clip room. All edits are emitted atomically.
  public func operation(_ choice: Choice = .no) throws -> EditOperation? {
    guard choice != .no || short.isEmpty else { throw EditError.invalid("insufficient_handles: Not enough extra footage") }
    var trial = try Editor(project), operations: [EditOperation] = []
    var placements: [TransitionPlacement] = []
    for request in requests {
      if choice != .no && request.impossible { continue }
      var candidateTrial = trial, candidateOperations: [EditOperation] = []
      if choice == .trim, !request.fits {
        guard request.overlapPossible else { continue }
        let rate = project.settings.frameRate
        var trims: [EditOperation] = []
        if request.tailShortfallFrames > 0, let id = request.edit.outgoing {
          trims.append(.trimEnd(id, by: try .zero - rate.time(request.tailShortfallFrames)))
        }
        if request.headShortfallFrames > 0, let id = request.edit.incoming {
          trims.append(.trimStart(id, by: try rate.time(request.headShortfallFrames)))
        }
        // The existing trim operation uses the current sequence basis.
        guard request.edit.sequencePath == project.timelineHistory else { throw EditError.invalid("Transition overlap needs the current sequence") }
        for trim in trims { try candidateTrial.apply(trim); candidateOperations.append(trim) }
      }
      let seq = try TimelineAccess.sequence(candidateTrial.project, path: request.edit.sequencePath)
      var transition = request.transition
      let accepted = seq.transitions.filter { $0.id != transition.id } + placements.filter { $0.sequencePath == request.edit.sequencePath }.map(\.transition)
      let fitted = try KitEdits.available(transition, in: seq, project: candidateTrial.project, accepted: accepted)
      if fitted < transition.duration {
        if choice == .no { throw EditError.invalid("insufficient_handles: Not enough room") }
        if choice == .trim { continue } // A side cannot keep its visible frame and the span.
        guard fitted >= (try project.settings.frameRate.time(2)) else { continue }
        transition.duration = fitted
      }
      trial = candidateTrial; operations += candidateOperations
      placements.append(.init(sequencePath: request.edit.sequencePath, transition: transition))
    }
    if !placements.isEmpty { operations.append(.addTransitions(placements)) }
    guard !operations.isEmpty else { return nil }
    let body: EditOperation = operations.count == 1 ? operations[0] : .batch(operations)
    let name: String
    switch placements.first?.transition.kind {
    case .crossDissolve: name = "Add Cross Dissolve"
    case .dipToColor: name = "Add Dip to Color"
    case .slide: name = "Add Slide"
    case .push: name = placements.first?.transition.motion == .whip ? "Add Whip" : "Add Push"
    case .zoomThrough: name = "Add Zoom Through"
    case nil: name = "Add Transition"
    }
    return try KitEdits.checked(.named(name, body), project: project)
  }
}

/// K2: hand controls and the command router use these same builders. No builder changes history.
public enum KitEdits {
  public static let defaultTransitionSecondsKey = "EditBetterDefaultTransitionSeconds"
  public static let defaultFadeShapeKey = "EditBetterDefaultFadeShape"
  public static let connectedMessage = "Transitions on connected clips come later. Use the fade handles."

  public static func transitionTargets(context: EditContext) throws -> [EditRef] {
    let project = context.project, seq = try Editor.current(project), path = project.timelineHistory
    func picture(_ item: TimelineItem) -> Bool { if case .gap = item.content { return false }; return true }
    func head(_ index: Int) -> EditRef {
      EditRef(sequencePath: path, outgoing: index > 0 && picture(seq.items[index-1]) ? seq.items[index-1].id : nil, incoming: seq.items[index].id)
    }
    func tail(_ index: Int) -> EditRef {
      EditRef(sequencePath: path, outgoing: seq.items[index].id, incoming: index+1 < seq.items.count && picture(seq.items[index+1]) ? seq.items[index+1].id : nil)
    }
    func valid(_ ref: EditRef) throws -> EditRef {
      _ = try TransitionGeometry.endpoints(Transition(outgoing: ref.outgoing, incoming: ref.incoming, duration: project.settings.frameRate.time(2)), in: seq)
      return ref
    }
    if case .editPoint(let outgoing, let incoming) = context.edge {
      return [try valid(EditRef(sequencePath: path, outgoing: outgoing, incoming: incoming))]
    }
    var targets: [EditRef] = []
    for index in seq.items.indices where context.selection.contains(seq.items[index].id) && picture(seq.items[index]) {
      for ref in [head(index), tail(index)] where !targets.contains(ref) { targets.append(ref) }
    }
    if !context.selection.isEmpty {
      if targets.isEmpty, context.selection.contains(where: { id in seq.items.contains { $0.connected.contains { $0.item.id == id } } }) {
        throw EditError.invalid("connected_not_supported: " + connectedMessage)
      }
      return targets
    }
    for index in seq.items.indices where picture(seq.items[index]) {
      for ref in [head(index),tail(index)] where !targets.contains(ref) { targets.append(ref) }
    }
    guard !targets.isEmpty else { throw EditError.invalid("no_edit_point: No edit point") }
    // Time-ordered ties choose the earlier edit; the caller supplies skimmer or playhead time.
    let sorted = try targets.map { ref -> (EditRef, Time) in
      let t = Transition(outgoing: ref.outgoing, incoming: ref.incoming, duration: try project.settings.frameRate.time(2))
      return (ref, try TransitionGeometry.span(t,in:seq,rate:project.settings.frameRate).edit)
    }.sorted { $0.1 < $1.1 }
    let distances = try sorted.map { ref, time -> (EditRef, Time) in
      (ref, try time >= context.playhead ? time-context.playhead : context.playhead-time)
    }
    return [distances.min { $0.1 < $1.1 }!.0]
  }
  /// Canonical smooth blur must be one before comparing or emitting the frozen omission codec.
  private static func preset(_ transition: Transition, rate: FrameRate) throws -> Transition {
    guard transition.whipBlur.isFinite else { throw EditError.invalid("out_of_bounds: Whip blur must be finite") }
    guard transition.amount.isFinite else { throw EditError.invalid("out_of_bounds: Zoom amount must be finite") }
    var result = transition
    if result.kind == .zoomThrough {
      // FX-ZOOM: the zoom keeps its own blur strength (0-2) and amount (1.2x-4x).
      result.whipBlur = min(TransitionZoom.blurRange.upperBound,max(0,result.whipBlur))
      result.amount = min(TransitionZoom.amountRange.upperBound,max(TransitionZoom.amountRange.lowerBound,result.amount))
    } else {
      result.whipBlur = result.motion == .smooth ? 1 : min(1,max(0,result.whipBlur))
      result.amount = TransitionZoom.defaultAmount
    }
    try KitValidation.validate(result,rate:rate)
    return result
  }
  private static func samePreset(_ a: Transition, _ b: Transition) -> Bool {
    a.kind == b.kind && a.direction == b.direction && a.motion == b.motion && a.whipBlur == b.whipBlur && a.color == b.color && a.amount == b.amount
  }
  static func available(_ transition: Transition, in seq: Sequence, project: Project, accepted: [Transition]) throws -> Time {
    _ = try TransitionGeometry.endpoints(transition,in:seq)
    let rate = project.settings.frameRate
    var lo: Int64 = 2, hi = TransitionGeometry.frames(transition.duration,rate:rate), best: Int64 = 0
    while lo <= hi {
      let mid = lo+(hi-lo)/2; var candidate = transition; candidate.duration = try rate.time(mid)
      if try TransitionGeometry.fits(candidate,in:seq,project:project,accepted:accepted) { best = mid; lo = mid+1 }
      else { hi = mid-1 }
    }
    return try rate.time(best)
  }
  public static func addTransitions(_ targets: [EditRef], kind: TransitionKind = .crossDissolve, duration: Time? = nil,
                                    color: [Double]? = nil, direction: TransitionDirection? = nil,
                                    motion: TransitionMotion = .smooth, whipBlur: Double = 1, amount: Double = TransitionZoom.defaultAmount,
                                    project: Project) throws -> TransitionPlan {
    let rate = project.settings.frameRate
    let desired = try duration ?? ProjectFormat.nearestKitTime(Time(1),to:rate,minimumFrames:2)
    // Even an empty/no-op request rejects non-finite preset input.
    _ = try preset(Transition(outgoing:UUID(),incoming:UUID(),duration:desired,kind:kind,color:color,direction:direction,motion:motion,whipBlur:whipBlur,amount:amount),rate:rate)
    // FX-ZOOM M2: a zoom-through needs a picture on both sides. A selected clip's open end (timeline start/end) is skipped;
    // when nothing two-sided is left the request is refused in plain words.
    var targets = targets
    if kind == .zoomThrough {
      targets = targets.filter { $0.outgoing != nil && $0.incoming != nil }
      guard !targets.isEmpty else { throw EditError.invalid(TransitionZoom.oneSidedMessage) }
    }
    var requests: [TransitionPlan.Request] = [], seen: [EditRef] = []
    for edit in targets where !seen.contains(edit) {
      seen.append(edit)
      let seq = try TimelineAccess.sequence(project,path:edit.sequencePath)
      var candidate = try preset(Transition(outgoing:edit.outgoing,incoming:edit.incoming,duration:desired,kind:kind,color:color,direction:direction,motion:motion,whipBlur:whipBlur,amount:amount),rate:rate)
      let endpoints = try TransitionGeometry.endpoints(candidate,in:seq)
      if let old = seq.transitions.first(where: { $0.outgoing == edit.outgoing && $0.incoming == edit.incoming }) {
        let canonicalOld = try preset(old,rate:rate)
        if samePreset(canonicalOld,candidate) { continue }
        // Preserve duration, identity and audio settings while replacing the complete visual preset.
        candidate.id = old.id; candidate.duration = old.duration
        candidate.audioCrossfade = old.audioCrossfade; candidate.fadeInType = old.fadeInType; candidate.fadeOutType = old.fadeOutType
      }
      let accepted = seq.transitions.filter { $0.id != candidate.id } + requests.filter { $0.edit.sequencePath == edit.sequencePath }.map(\.transition)
      let fitted = try available(candidate,in:seq,project:project,accepted:accepted)
      var head: Int64 = 0, tail: Int64 = 0, possible = false
      if let a = endpoints.0, let b = endpoints.1 {
        let span = try TransitionGeometry.span(candidate,in:seq,rate:rate)
        head = max(0,TransitionGeometry.frames(span.before,rate:rate)-TransitionGeometry.frames(try TransitionGeometry.handles(seq.items[b],project:project).head,rate:rate))
        tail = max(0,TransitionGeometry.frames(span.after,rate:rate)-TransitionGeometry.frames(try TransitionGeometry.handles(seq.items[a],project:project).tail,rate:rate))
        possible = try seq.items[a].duration-rate.time(tail) >= span.before+rate.frame && seq.items[b].duration-rate.time(head) >= span.after+rate.frame
      }
      requests.append(.init(edit:edit,transition:candidate,available:fitted,headShortfallFrames:head,tailShortfallFrames:tail,overlapPossible:possible))
    }
    return TransitionPlan(requests:requests,project:project)
  }
  public static func setTransition(_ id: UUID, transition: Transition, project: Project) throws -> EditOperation? {
    let seq = try Editor.current(project)
    guard let old = seq.transitions.first(where: { $0.id == id }) else { throw EditError.invalid("unknown_transition") }
    var value = transition; value.id = id; value.outgoing = old.outgoing; value.incoming = old.incoming
    value = try preset(value,rate:project.settings.frameRate)
    guard try TransitionGeometry.fits(value,in:seq,project:project,accepted:seq.transitions.filter { $0.id != id }) else { throw EditError.invalid("insufficient_handles") }
    return try checked(.named("Adjust Transition",.setTransition(id,value)),project:project)
  }
  public static func removeTransitions(_ ids: Set<UUID>, project: Project) throws -> EditOperation? {
    let seq = try Editor.current(project)
    guard ids.allSatisfy({ id in seq.transitions.contains { $0.id == id } }) else { throw EditError.invalid("unknown_transition") }
    return try checked(.named("Remove Transition",.removeTransitions(ids)),project:project)
  }
  public static func setFade(_ ids: Set<UUID>, media: FadeMedia, edge: FadeEdge, fade: Fade?, project: Project) throws -> EditOperation? {
    let seq = try Editor.current(project)
    for id in ids {
      guard let item = MotionModel.find(id,in:seq) else { throw EditError.invalid("unknown_item") }
      guard media == .audio ? hasAudio(item) : MotionModel.isPicture(item,in:project) else { throw EditError.invalid(media == .audio ? "not_audio" : "not_video") }
      if let fade {
        try KitValidation.validate(fade,rate:project.settings.frameRate)
        let pair = media == .audio ? item.audioFades : item.videoFades
        let old = edge == .in ? pair?.fadeIn : pair?.fadeOut
        let shrinkingInherited = old.map { $0.length > item.duration && fade.hidden == $0.hidden && fade.length <= $0.length } ?? false
        guard try fade.length-fade.hidden <= item.duration || shrinkingInherited else { throw EditError.invalid("New fade exceeds the clip") }
      }
    }
    return try checked(.named("Adjust Fade",.setFade(ids,media:media,edge:edge,fade)),project:project)
  }
  public static func crossfade(items ids: Set<UUID>, shape: FadeShape = .sCurve, project: Project) throws -> EditOperation? {
    guard ids.count == 2 else { throw EditError.invalid("Crossfade needs exactly two audio clips") }
    let seq = try Editor.current(project)
    let items = try ids.map { id -> (TimelineItem, MotionTime.Placement) in
      guard let item = MotionModel.find(id,in:seq), let place = MotionTime.placement(of:id,in:seq) else { throw EditError.invalid("unknown_item") }
      guard hasAudio(item) else { throw EditError.invalid("not_audio") }; return (item,place)
    }.sorted { $0.1.visibleStart < $1.1.visibleStart }
    let a = items[0], b = items[1], endA = a.1.visibleEnd, endB = b.1.visibleEnd
    guard a.1.visibleStart < b.1.visibleStart && b.1.visibleStart < endA && endA <= endB else { throw EditError.invalid("overlap_not_tail_to_head") }
    guard !TransitionGeometry.suspendedEdges(a.0.id,in:seq).contains(.tail), !TransitionGeometry.suspendedEdges(b.0.id,in:seq).contains(.head) else { throw EditError.invalid("This edge has a transition; set the crossfade in the transition.") }
    let fade = Fade(length:try endA-b.1.visibleStart,shape:shape)
    return try checked(.named("Crossfade",.batch([.setFade([a.0.id],media:.audio,edge:.out,fade),.setFade([b.0.id],media:.audio,edge:.in,fade)])),project:project)
  }
  public static func hasAudio(_ item: TimelineItem) -> Bool {
    switch item.content {
    case .asset(let c): return c.components != .videoOnly && !c.enabledAudioTracks.isEmpty
    case .compound(let s), .storyline(let s): return s.items.contains { hasAudio($0) || $0.connected.contains { hasAudio($0.item) } }
    case .gap, .title: return false
    }
  }
  public static func setVolume(_ ids: Set<UUID>, db: Double, at: Time, mode: MotionSetMode = .auto, project: Project) throws -> EditOperation? {
    guard db.isFinite, KitValidation.volumeRange.contains(db) else { throw EditError.invalid("out_of_bounds: Volume must be -96 to +12 dB") }
    var ops: [EditOperation] = []
    if mode == .static { ops.append(.clearVolumeKeys(ids)) }
    ops.append(.setVolumeValue(ids,db:db,at:at))
    return try checked(.named("Adjust Volume",.batch(ops)),project:project)
  }
  public static func setVolumeKey(_ ids: Set<UUID>, at: Time, db: Double? = nil, interp: KeyInterp? = nil, project: Project) throws -> EditOperation? {
    try checked(.named("Set Volume Keyframe",.setVolumeKey(ids,at:at,db:db,interp:interp)),project:project)
  }
  public static func removeVolumeKey(_ ids: Set<UUID>, at: Time, project: Project) throws -> EditOperation? {
    try checked(.named("Remove Volume Keyframe",.removeVolumeKey(ids,at:at)),project:project)
  }
  /// `exact` keeps `to` as given (a value-only move of an off-grid key must not snap its time).
  public static func moveVolumeKey(_ id: UUID, from: Time, to: Time, db: Double? = nil, exact: Bool = false, project: Project) throws -> EditOperation? {
    let snapped = exact ? to : try project.settings.frameRate.floor(to)
    return try checked(.named("Move Volume Keyframe",.moveVolumeKey(id,from:from,to:snapped,db:db)),project:project)
  }
  public static func clearVolumeKeys(_ ids: Set<UUID>, project: Project) throws -> EditOperation? {
    try checked(.named("Clear Volume Keyframes",.clearVolumeKeys(ids)),project:project)
  }
  /// FX-DUCK: "Duck under voice" on music clips (nil = off). One undo step; the inspector box and the panel tool share it.
  public static func setDucking(_ ids: Set<UUID>, _ setting: MusicDucking?, project: Project) throws -> EditOperation? {
    try setting?.validate()
    let seq = try Editor.current(project)
    for id in ids {
      guard let item = MotionModel.find(id, in: seq), hasAudio(item), case .asset(let clip) = item.content else { throw EditError.invalid("not_audio") }
      if setting?.on == true, clip.effectiveRole(in: project) == .dialogue || item.captionSource == true {
        throw EditError.invalid("is_dialogue: \(item.name) is a dialogue clip; ducking is for music (set its role to Music first)")
      }
    }
    return try checked(.named(setting?.on == true ? "Duck Music Under Voice" : "Stop Ducking Music", .setDucking(ids, setting)), project: project)
  }
  /// The setting a toggle writes: the clips' own numbers (first clip that has some) switched on/off, else the defaults.
  /// Off keeps the numbers, so turning it back on restores them; a clip that never ducked stays nil when turned off.
  public static func duckingToggle(_ ids: [UUID], on: Bool, project: Project) -> MusicDucking? {
    let seq = try? Editor.current(project)
    let old = ids.lazy.compactMap { id -> MusicDucking? in
      guard let it = seq.flatMap({ MotionModel.find(id, in: $0) }), case .asset(let c) = it.content else { return nil }; return c.ducking
    }.first
    guard var s = old ?? (on ? MusicDucking.defaults : nil) else { return nil }
    s.on = on; return s
  }
  public static func setTitle(_ id: UUID, content: TitleContent, project: Project) throws -> EditOperation? {
    try KitValidation.validate(content)
    guard let item = MotionModel.find(id,in:try Editor.current(project)), case .title = item.content else { throw EditError.invalid("not_title") }
    return try checked(.named("Adjust Title",.setTitle(id,content)),project:project)
  }
  public static func addTitle(template: TitleTemplate, at: Time, lane: Int? = nil, duration: Time? = nil,
                              content: TitleContent? = nil, project: Project) throws -> (EditOperation, UUID) {
    let rate = project.settings.frameRate, start = try rate.floor(at), length = try duration ?? ProjectFormat.nearestKitTime(Time(4),to:rate,minimumFrames:1)
    guard start >= .zero, length >= (try rate.frame), rate.isAligned(length) else { throw EditError.invalid("out_of_bounds: Title range") }
    let title = content ?? TitleTemplates.make(template); try KitValidation.validate(title)
    let seq = try Editor.current(project)
    guard start < (try seq.duration) else { throw EditError.invalid("playhead_outside_item") }
    let chosen = try lane ?? freeTitleLane(at:start,duration:length,sequence:seq)
    guard chosen > 0 else { throw EditError.invalid("Titles connect above the storyline") }
    let item = TimelineItem(name:title.lines[0].text,duration:length,content:.title(title))
    let op = EditOperation.named("Connect Title",.connect(item,at:start,lane:chosen))
    _ = try checked(op,project:project)
    return (op,item.id)
  }
  public static func freeTitleLane(at: Time, duration: Time, sequence: Sequence) throws -> Int {
    let end = try at+duration
    var occupied = Set<Int>()
    for i in sequence.items.indices {
      let base = try sequence.start(of:i)
      for child in sequence.items[i].connected where child.lane > 0 {
        let start = try base+child.anchor, stop = try start+child.item.duration
        if start < end && at < stop { occupied.insert(child.lane) }
      }
    }
    var lane = 1; while occupied.contains(lane) { lane += 1 }; return lane
  }
  /// Validate with the real Editor, including the format gate/reconcile, and suppress no-op history.
  static func checked(_ operation: EditOperation, project: Project) throws -> EditOperation? {
    var trial = try Editor(project); try trial.apply(operation)
    return trial.project == project ? nil : operation
  }
}
