import Foundation

/// A blade with no intervening edit. Shared by the command, operation and timeline drawing.
public enum ThroughEdit {
  static let fault = ProcessInfo.processInfo.environment["EB_JTE_FAULT"]
  static func outerFades(_ left: FadePair?, _ right: FadePair?) -> FadePair? {
    guard left != nil || right != nil else { return nil }
    return FadePair(fadeIn: left?.fadeIn, fadeOut: right?.fadeOut)
  }

  public static func isThroughEdit(in sequence: Sequence, left id: UUID) -> Bool {
    guard let i = sequence.items.firstIndex(where: { $0.id == id }) else { return false }
    return isThroughEdit(in: sequence, at: i)
  }

  public static func isThroughEdit(in sequence: Sequence, at i: Int) -> Bool {
    guard sequence.items.indices.contains(i), i + 1 < sequence.items.count else { return false }
    let left = sequence.items[i], right = sequence.items[i + 1]
    // Qualification mutants: exercised only by the TEST-library host checks.
    if fault == "accept-non-through" { return true }
    guard case .asset(let a) = left.content, case .asset(var b) = right.content,
      a.retime == nil, b.retime == nil,
      (try? a.sourceIn + left.duration) == b.sourceIn,
      !sequence.transitions.contains(where: { $0.outgoing == left.id && $0.incoming == right.id }) else { return false }
    b.sourceIn = a.sourceIn
    guard a == b,
      left.enabled == right.enabled, left.effects == right.effects,
      left.transform == right.transform, left.animation == right.animation,
      left.moves == right.moves, left.focus == right.focus, left.frame == right.frame,
      left.captionSource == right.captionSource, left.customLUT == right.customLUT,
      left.legacyEffectOrder == right.legacyEffectOrder else { return false }
    guard let duration = try? left.duration + right.duration else { return false }
    func compatible(_ l: FadePair?, _ r: FadePair?) -> Bool {
      guard let pair = try? FadeMath.sliced(outerFades(l, r), duration: duration, cut: left.duration) else { return false }
      return pair.0 == l && pair.1 == r
    }
    return compatible(left.audioFades, right.audioFades) && compatible(left.videoFades, right.videoFades)
  }
}

public indirect enum EditOperation: Sendable, Equatable {
  case setSpeed(Set<UUID>, rate: RetimeRate)
  case hold(UUID, at: Time)
  case setHoldLength(UUID, piece: Int, length: Time)
  case resetSpeed(Set<UUID>)
  case setPreservePitch(Set<UUID>, Bool)
  case transcript(assetID: UUID, Transcript)
  case removeTranscript(assetID: UUID, tracks: [Int])
  case verifyTranscriptMedia(assetID: UUID, identity: MediaIdentity, keys: [TranscriptKey], check: TranscriptCheckState? = nil, migrations: [TranscriptKey: Time] = [:])
  case wordFixes(assetID: UUID, tracks: [Int], [WordFix])
  case captions(CaptionTrack?)
  case captionBreak(CaptionBreak, CaptionBreakMode)
  case transferCorrections(assetID: UUID, tracks: [Int], from: MediaStamp)
  case captionSource(Set<UUID>, Bool?)
  case addNote(ViewerNote), updateNote(ViewerNote), removeNote(UUID)
  case retargetGeneratedMedia(item: UUID, asset: Asset)
  case replaceGeneratedMedia(assetID: UUID, path: String, identity: MediaIdentity, duration: Time, generated: GeneratedSource, expected: GeneratedSource)
  /// Transient K10 notes carried by a paste batch; no project data or undo step on their own.
  case kitNotes([String])
  case addTransitions([TransitionPlacement])
  case setTransition(UUID, Transition)
  case removeTransitions(Set<UUID>)
  case setFade(Set<UUID>, media: FadeMedia, edge: FadeEdge, Fade?)
  case setVolumeValue(Set<UUID>, db: Double, at: Time)
  case setVolumeKey(Set<UUID>, at: Time, db: Double?, interp: KeyInterp?)
  case removeVolumeKey(Set<UUID>, at: Time)
  case moveVolumeKey(UUID, from: Time, to: Time, db: Double?)
  case clearVolumeKeys(Set<UUID>)
  /// FX-DUCK: the music clips' "duck under voice" setting (nil = off and forgotten).
  case setDucking(Set<UUID>, MusicDucking?)
  case setTitle(UUID, TitleContent)
  case addEffect(Set<UUID>, Effect, at: EffectPlacement)
  case setEffectParam(Set<UUID>, effectID: UUID, path: String, value: ParamValue)
  case setEffect(Set<UUID>, effectID: UUID, Effect)
  case moveEffect(Set<UUID>, effectID: UUID, toIndex: Int)
  case removeEffect(Set<UUID>, effectID: UUID)
  case setInputProfileOverride(Set<UUID>, InputProfile?)
  case addLooks([Look])
  case named(String, EditOperation)
  case inputProfiles([Asset])
  case proxy(UUID, ProxyReference)
  case proxyCancelled(UUID, Bool)
  case proxyFailure(UUID, String?)
  case viewerMedia(ViewerMedia)
  case proxySize(ProxySize)
  case appearance(ClipAppearance)
  case addAssets([Asset])
  /// Remove from Project (Chris 12/12): takes media out of the project's list. The file on disk is never touched.
  /// Refused by `validate` while any clip, in any timeline, still plays it.
  case removeAssets(Set<UUID>)
  case relinkAsset(Asset)
  case position(UUID, at: Time)
  case moveSelection(Set<UUID>, toIndex: Int)
  case batch([EditOperation])
  case append(TimelineItem)
  case insert(TimelineItem, at: Time)
  case connect(TimelineItem, at: Time, lane: Int)
  case overwrite(TimelineItem, at: Time)
  case blade(at: Time, selection: Set<UUID> = [], all: Bool = false)
  case joinThroughEdit(left: UUID)
  case delete(Set<UUID>, leaveGap: Bool = false)
  case trimStart(UUID, by: Time)
  case trimEnd(UUID, by: Time)
  case trimStartToPlayhead(UUID, Time)
  case trimEndToPlayhead(UUID, Time)
  case roll(left: UUID, by: Time)
  case move(UUID, toIndex: Int)
  case moveConnected(UUID, at: Time, lane: Int)
  case compound(Set<UUID>, name: String)
  case setCustomLUT(Set<UUID>, LUTReference?)
  case breakApartDiscardLUT(UUID)
  case breakApart(UUID)
  case openCompound(UUID)
  case back, forward
  case toggleEnabled(Set<UUID>)
  case detachAudio(UUID)
  case volume(Set<UUID>, byDB: Double)
  case assignRole(Set<UUID>, AudioRole)
  case audioTracks(Set<UUID>, enabled: [Int])
  case assetRole(UUID, AudioRole)
  // WO-05 ME-01 (stored units; each ONE undo step; a no-op adds none; targets without picture are skipped).
  /// MM-06; `at` = playhead in the current sequence.
  case setMotionValue(Set<UUID>, path: MotionPath, value: Double, at: Time)
  /// value nil = the evaluated value for a new key (an existing key keeps its value); slopes: .some(nil) = automatic.
  case setKeyframe(Set<UUID>, path: MotionPath, at: Time, value: Double?, interp: KeyInterp?, inSlope: Double??, outSlope: Double??)
  /// The key within half a frame of τ(at).
  case removeKeyframe(Set<UUID>, path: MotionPath, at: Time)
  /// Timeline times in the current sequence; refused if it would pass a neighbour.
  case moveKeyframe(UUID, path: MotionPath, from: Time, to: Time, value: Double?)
  /// Wholesale: moves, saved moves, PiP, reset, clear.
  case setMotion(UUID, MotionState)
  case setFocus(Set<UUID>, FocusPoint?)
  /// R2-01: paste only, after `.addAssets` and before its inserts (MM-07b). A no-op when not applicable.
  case adoptFormat(Asset)
  // WO-07 KM-04: optional masks belong to the colour list and carry through history unchanged.
  case addMask(Set<UUID>, effectID: UUID, EffectMask)
  case setMask(Set<UUID>, effectID: UUID, maskID: UUID, EffectMask)
  case setMaskValue(Set<UUID>, effectID: UUID, maskID: UUID, path: String, value: Double, at: Time)
  case setMaskPoints(Set<UUID>, effectID: UUID, maskID: UUID, points: [BezierPoint], at: Time)
  case setMaskKeyframe(Set<UUID>, effectID: UUID, maskID: UUID, path: String, at: Time, value: Double?, interp: KeyInterp?)
  case removeMaskKeyframe(Set<UUID>, effectID: UUID, maskID: UUID, path: String, at: Time)
  case removeMask(Set<UUID>, effectID: UUID, maskID: UUID)
  case moveMask(Set<UUID>, effectID: UUID, maskID: UUID, toIndex: Int)
  case setMaskSide(Set<UUID>, effectID: UUID, MaskSide)
  // FM-04: seeds, anchors and corrections use content time.
  case addHealSpot(Set<UUID>, effectID: UUID, HealSpot)
  case setHealSpot(Set<UUID>, effectID: UUID, spotID: UUID, radius: Double?, feather: Double?, sourceOffset: [Double]??, enabled: Bool?)
  case addSpotCorrection(Set<UUID>, effectID: UUID, spotID: UUID, SpotAnchor)
  case removeSpotCorrection(Set<UUID>, effectID: UUID, spotID: UUID, at: Time)
  case removeHealSpot(Set<UUID>, effectID: UUID, spotID: UUID)
  case addFaceSeed(Set<UUID>, effectID: UUID, maskID: UUID?, FaceSeed)
  case setFaceTarget(Set<UUID>, effectID: UUID, maskID: UUID?, FaceTarget)
  case setMatchColor(Set<UUID>, effectID: UUID, MatchColorParams)
}

/// Snapshot history intentionally includes navigation and all model fields; one successful command = one step.
/// One resolution boundary for all relative volume operations. A selected container
/// includes its descendants and connected audio; selecting both never doubles gain.
public enum AudioVolume {
  public static func clamp(_ db: Double) -> Double { db.isFinite ? max(-96, min(12, db)) : 0 }
  public static func targets(in sequence: Sequence, selection: Set<UUID>) -> [(UUID, Double)] {
    var result: [(UUID, Double)] = [], seen = Set<UUID>()
    func visit(_ item: TimelineItem, inherited: Bool) {
      let selected = inherited || selection.contains(item.id)
      var container = false
      switch item.content {
      case .asset(let c):
        if selected && c.components != .videoOnly && !c.enabledAudioTracks.isEmpty && seen.insert(item.id).inserted {
          result.append((item.id, c.volumeDB))
        }
      case .compound(let s), .storyline(let s):
        container = true
        for child in s.items { visit(child, inherited: selected) }
      case .title: break
      case .gap: break
      }
      for child in item.connected { visit(child.item, inherited: inherited || (container && selected)) }
    }
    for item in sequence.items { visit(item, inherited: false) }
    return result
  }
}

public struct HistoryOwner: Hashable, Sendable {
  public let turnID: UUID
  public let token: UUID
  public init(turnID: UUID, token: UUID = UUID()) { self.turnID = turnID; self.token = token }
}
public enum HistorySource: Hashable, Sendable { case hand, turn(HistoryOwner) }
public enum TurnOutcome: Equatable, Sendable { case step(String), none }

public struct Editor: Sendable {
  public private(set) var project: Project
  public private(set) var lastNotes: [String] = []
  private var past: [Project] = [], future: [Project] = []
  private var pastTitles: [String?] = [], futureTitles: [String?] = []
  private var pastOwners: [UUID?] = [], futureOwners: [UUID?] = []
  public private(set) var historyOwner: HistoryOwner?
  public private(set) var historyMutations: UInt64 = 0
  public private(set) var lastRefusal: String?
  public private(set) var takeBack: (conversation: UUID, eligible: Bool)?
  public var takeBackEligible: Bool { takeBack?.eligible == true }
  public var topTurnOwner: UUID? { pastOwners.last ?? nil }
  private var eligibilityAtLock: (conversation: UUID, eligible: Bool)?
  private var turnBaseline: Project?
  private var baselineDepth = 0
  private var baselineMutations: UInt64 = 0
  private var ownedMutations: UInt64 = 0
  private var turnRedoDepth = 0
  private var lastLineage = IdentityLineage()
  public func permits(_ source: HistorySource) -> Bool {
    historyOwner == nil || source == historyOwner.map(HistorySource.turn)
  }
  public mutating func lockHistory(owner: HistoryOwner) throws {
    guard historyOwner == nil else { throw EditError.invalid("claude_turn") }
    eligibilityAtLock = takeBack
    historyOwner = owner; turnBaseline = project; baselineDepth = past.count
    baselineMutations = historyMutations; ownedMutations = 0; turnRedoDepth = 0
    lastRefusal = nil
  }
  private mutating func historyMoved() {
    historyMutations &+= 1
    if historyOwner != nil { ownedMutations &+= 1 }
    takeBack = nil
  }
  @discardableResult public mutating func closeTurn(owner: HistoryOwner, title: String, conversation: UUID? = nil) throws -> TurnOutcome {
    guard historyOwner == owner, let baseline = turnBaseline else { throw EditError.invalid("outside_turn") }
    guard historyMutations == baselineMutations &+ ownedMutations else {
      lastRefusal = "history_interference"
      NSLog("HIGH: Claude turn history interference; lock retained")
      throw EditError.invalid("history_interference")
    }
    let priorEligibility = eligibilityAtLock
    let differs = project != Self.restoring(baseline, navigation: project, preserveNavigation: false)
    var outcome = TurnOutcome.none
    if past.count > baselineDepth {
      past.removeSubrange((baselineDepth + 1)..<past.count)
      pastTitles.removeSubrange((baselineDepth + 1)..<pastTitles.count)
      pastOwners.removeSubrange((baselineDepth + 1)..<pastOwners.count)
      if differs {
        past[baselineDepth] = baseline
        pastTitles[baselineDepth] = title; pastOwners[baselineDepth] = conversation ?? owner.turnID
        outcome = .step(title)
      } else { past.removeLast(); pastTitles.removeLast(); pastOwners.removeLast() }
    }
    future = []; futureTitles = []; futureOwners = []
    historyMutations &+= 1
    historyOwner = nil; turnBaseline = nil; ownedMutations = 0; turnRedoDepth = 0
    if case .step = outcome { takeBack = (conversation ?? owner.turnID, true) }
    else { takeBack = priorEligibility }
    lastRefusal = nil
    return outcome
  }
  @discardableResult public mutating func takeBack(conversation: UUID) throws -> Project {
    guard historyOwner == nil, takeBack?.conversation == conversation,
      takeBack?.eligible == true, topTurnOwner == conversation else { throw EditError.invalid("cant_take_back") }
    _ = undo()
    takeBack = (conversation, topTurnOwner == conversation)
    return project
  }
  public var undoTitle: String? { pastTitles.last ?? nil }
  public var redoTitle: String? { futureTitles.last ?? nil }
  public var undoDepth: Int { past.count }
  public var redoDepth: Int { future.count }
  /// WO-05 R1-01: monotonic; bumped by every apply that adds an undo step and by every undo and redo
  /// that moves history; never restored by undo. Bookkeeping applies (proxy, input profile, viewer
  /// media, appearance, navigation) and no-ops do not bump it (navigation is bound separately by the
  /// sequence path), so a proxy finishing mid-drag never rejects the drag.
  public private(set) var revision: UInt64 = 0
  public init(_ project: Project) throws {
    try project.validate()
    self.project = project
  }
  public var protectedMediaURLs: [URL] {
    Set(([project] + (past + future)).flatMap { $0.assets.map(\.path) }).sorted().map {
      URL(fileURLWithPath: $0)
    }
  }
  /// A document name is identity, never an undoable edit.
  public mutating func renameDocument(_ name: String, source: HistorySource = .hand) {
    guard permits(source) else { lastRefusal = "claude_turn"; return }
    if turnBaseline != nil { turnBaseline?.name = name }
    project.name=name
    for i in past.indices { past[i].name=name }
    for i in future.indices { future[i].name=name }
  }
  public var canUndo: Bool { !past.isEmpty }
  public var canRedo: Bool { !future.isEmpty }
  @discardableResult public mutating func undo(source: HistorySource = .hand) -> Project {
    guard permits(source) else { lastRefusal = "claude_turn"; return project }
    if historyOwner != nil, past.count <= baselineDepth { lastRefusal = "outside_turn"; return project }
    lastRefusal = nil
    let turnOwned = (pastOwners.last ?? nil) != nil
    guard let old = past.popLast() else { return project }
    revision &+= 1
    historyMoved()
    if historyOwner != nil { turnRedoDepth += 1 }
    futureOwners.append(pastOwners.removeLast())
    future.append(project)
    futureTitles.append(pastTitles.removeLast())
    project = Self.restoring(old, navigation: project, preserveNavigation: !turnOwned)
    return project
  }
  @discardableResult public mutating func redo(source: HistorySource = .hand) -> Project {
    guard permits(source) else { lastRefusal = "claude_turn"; return project }
    if historyOwner != nil, turnRedoDepth == 0 { lastRefusal = "outside_turn"; return project }
    lastRefusal = nil
    let turnOwned = (futureOwners.last ?? nil) != nil
    guard let next = future.popLast() else { return project }
    revision &+= 1
    historyMoved()
    if historyOwner != nil { turnRedoDepth -= 1 }
    pastOwners.append(futureOwners.removeLast())
    past.append(project)
    pastTitles.append(futureTitles.removeLast())
    project = Self.restoring(next, navigation: project, preserveNavigation: !turnOwned)
    return project
  }
  /// A knob edit commits now. Its movie is a cache, never another undo step.
  public mutating func acceptGraphicChange(asset: UUID, plan: MotionGraphics.RenderPlan, title: String) throws {
    guard permits(.hand) else { throw EditError.invalid("claude_turn") }
    guard let i = project.assets.firstIndex(where: { $0.id == asset }),
      var generated = project.assets[i].generated else { throw EditError.invalid("not_generated") }
    guard generated.pendingPlan?.key != plan.key,
      generated.pendingPlan != nil || generated.folder != plan.relativeFolder() else { return }
    generated.values = plan.values; generated.variables = plan.variables; generated.pendingPlan = plan
    var next = project
    next.assets[i].generated = generated
    try next.validate()
    _ = push(next, title: title)
  }

  @discardableResult public mutating func apply(_ operation: EditOperation, source: HistorySource = .hand) throws -> Project {
    guard operation.historyless || permits(source) else { lastRefusal = "claude_turn"; throw EditError.invalid("claude_turn") }
    lastRefusal = nil
    lastLineage = IdentityLineage()
    var lineage = IdentityLineage()
    lastNotes = []
    var succeeded = false
    defer { if !succeeded { lastNotes = [] } }
    var next = project
    var operation = operation
    var title: String?
    while case .named(let name, let inner) = operation { title = name; operation = inner }
    // Cache completion patches only snapshots of this exact accepted value, preserving Redo.
    if case .replaceGeneratedMedia(let id, _, _, _, let generated, _) = operation,
      let plan = project.assets.first(where: { $0.id == id })?.generated?.pendingPlan,
      generated.folder == plan.relativeFolder() {
      try StepThreeEdits.apply(operation, to: &next)
      try next.validate()
      let rendered = next.assets.first { $0.id == id }!
      func land(_ value: inout Project) {
        guard let index = value.assets.firstIndex(where: { $0.id == id }),
          value.assets[index].generated?.pendingPlan?.key == plan.key else { return }
        var asset = value.assets[index]
        asset.path = rendered.path; asset.identity = rendered.identity; asset.duration = rendered.duration
        asset.generated = rendered.generated; asset.width = rendered.width; asset.height = rendered.height; asset.alpha = rendered.alpha
        asset.proxy = rendered.proxy
        asset.status = rendered.status
        asset.verifiedMedia = rendered.verifiedMedia; asset.buildMarks = rendered.buildMarks
        value.assets[index] = asset
      }
      for i in past.indices { land(&past[i]) }
      for i in future.indices { land(&future[i]) }
      if var baseline = turnBaseline { land(&baseline); turnBaseline = baseline }
      project = next; succeeded = true; return project
    }
    if case .batch(let children) = operation, children.allSatisfy(\.historyless) {
      var worker = try Editor(project)
      for child in children { try worker.apply(child); lastNotes += worker.lastNotes }
      project = worker.project; succeeded = true; return project
    }
    if case .setCustomLUT(let ids, let ref) = operation, let ref {
      try ref.validate()
      let seq = try Self.current(project)
      for id in ids {
        guard let item = TimelineAccess.item(id, in:seq), item.hasVideo(in:project) else { throw EditError.invalid("Custom LUT selection must have video") }
        guard !ref.enabled || ref.accepts(item.effectiveInputProfile(in:project)) else { throw EditError.invalid("Confirm the LUT input mismatch before applying") }
      }
    }
    if let ids = operation.retimeIDs {
      let sequence = try Self.current(project)
      for id in ids {
        guard let item = TimelineAccess.item(id, in: sequence), case .asset(let clip) = item.content,
          let asset = project.assets.first(where: { $0.id == clip.assetID }),
          asset.buildMarks == nil, asset.generated == nil, asset.kind != .stillImage
        else { throw EditError.invalid("retime_unsupported") }
      }
    }
    try ColorEdits.validateLUTInputs(operation, project: project)
    switch operation {
    case .transcript, .removeTranscript, .verifyTranscriptMedia:
      try StepThreeEdits.apply(operation, to: &next)
      try next.validate()
      project = next; return project
    case .inputProfiles(let assets):
      for asset in assets {
        if let i=next.assets.firstIndex(where:{$0.id == asset.id && $0.identity == asset.identity && $0.path == asset.path && $0.inputProfile == nil}) { next.assets[i].inputProfile=asset.inputProfile; next.assets[i].inputProfileSource=asset.inputProfileSource }
      }
      project=next;return project
    case .proxy(let id, let ref):
      if let i = next.assets.firstIndex(where: { $0.id == id }) {
        next.assets[i].proxy = ref
        next.assets[i].proxyFailure = nil
        if next.assets[i].proxyRequestedSize == ref.size { next.assets[i].proxyRequestedSize = nil }
      }
      project = next
      return project
    case .proxyCancelled(let id, let cancelled):
      if let i = next.assets.firstIndex(where: { $0.id == id }) {
        next.assets[i].proxyCancelled = cancelled
      }
      project = next
      return project
    case .proxyFailure(let id, let message):
      if let i = next.assets.firstIndex(where: { $0.id == id }) {
        next.assets[i].proxyFailure = message
      }
      project = next
      return project
    case .viewerMedia(let mode):
      next.viewerMedia = mode
      project = next
      return project
    case .proxySize(let size):
      next.proxySize = size
      for i in next.assets.indices
      where next.assets[i].kind == .videoAudio
        || next.assets[i].kind == .videoOnly
      {
        next.assets[i].proxyRequestedSize = size
        next.assets[i].proxyFailure = nil
      }
      project = next
      return project
    default: break
    }
    if case .appearance(let appearance) = operation {
      try appearance.validate()
      next.clipAppearance = appearance
      try next.validate()
      if historyOwner != nil { return push(next, title: title) }
      project = next
      return project
    }
    if case .batch(let ops) = operation,
      ops.allSatisfy({ op in
        switch op {
        case .openCompound, .back, .forward, .appearance: return true
        default: return false
        }
      }), !ops.isEmpty
    {
      for op in ops {
        if case .appearance(let a) = op {
          try a.validate()
          next.clipAppearance = a
        } else {
          try Self.navigate(op, project: &next)
        }
      }
      try next.validate()
      if historyOwner != nil { return push(next, title: title) }
      project = next
      return project
    }
    switch operation {
    case .openCompound, .back, .forward:
      try Self.navigate(operation, project: &next)
      try next.validate()
      if historyOwner != nil { return push(next, title: title) }
      project = next
      return project
    default: break
    }
    // Adopt before the first insertion so all source/range times are aligned
    // against the new rate. Import-to-library uses the same policy.
    switch operation {
    case .addAssets(let assets):
      if next.root.items.isEmpty {
        for asset in assets {
          if try ProjectFormat.adopt(asset, in: &next, locking: false) { break }
        }
      }
    case .append(let item), .insert(let item, _), .connect(let item, _, _), .overwrite(let item, _):
      if let asset = ProjectFormat.videoAsset(in: item, project: next),
        try ProjectFormat.adopt(asset, in: &next)
      {
        let aligned = try ProjectFormat.align(item, to: next.settings.frameRate)
        switch operation {
        case .append: operation = .append(aligned)
        case .insert(_, let at):
          operation = .insert(aligned, at: try next.settings.frameRate.floor(at))
        case .connect(_, let at, let lane):
          operation = .connect(aligned, at: try next.settings.frameRate.floor(at), lane: lane)
        case .overwrite(_, let at):
          operation = .overwrite(aligned, at: try next.settings.frameRate.floor(at))
        default: break
        }
      }
    default: break
    }
    switch operation {
    case .addEffect, .setEffectParam, .setEffect, .moveEffect, .removeEffect, .setInputProfileOverride, .addLooks, .addMask, .setMask, .setMaskValue, .setMaskPoints, .setMaskKeyframe, .removeMaskKeyframe, .removeMask, .moveMask, .setMaskSide, .addHealSpot, .setHealSpot, .addSpotCorrection, .removeSpotCorrection, .removeHealSpot, .addFaceSeed, .setFaceTarget, .setMatchColor:
      try ColorEdits.apply(operation, to:&next)
    case .transcript, .removeTranscript, .verifyTranscriptMedia, .wordFixes, .captions, .captionBreak,
      .transferCorrections, .captionSource, .addNote, .updateNote, .removeNote, .replaceGeneratedMedia:
      try StepThreeEdits.apply(operation, to: &next)
    case .named: break
    case .inputProfiles, .proxy, .proxyCancelled, .proxyFailure, .viewerMedia, .proxySize: break
    case .appearance(let appearance):
      try appearance.validate()
      next.clipAppearance = appearance
    case .kitNotes(let notes): lastNotes += notes
    case .retargetGeneratedMedia(let id, let asset):
      guard let generated = asset.generated else { throw EditError.invalid("not_generated: new asset is not generated") }
      try StepThreeEdits.validate(generated: generated)
      var found = false
      let previousAssets = next.assets
      try Self.mutateSelected(&next.root.items, selection: [id]) { item in
        guard case .asset(var clip) = item.content,
          previousAssets.first(where: { $0.id == clip.assetID })?.generated != nil else {
          throw EditError.invalid("not_generated: target is not a generated clip")
        }
        guard clip.assetID != asset.id else { throw EditError.invalid("reused_asset_id: retarget needs a different asset id") }
        guard try clip.sourceIn + RetimeMap.content(clip.retime, atLocal: item.duration) <= asset.duration else { throw EditError.invalid("retarget_source_range: clip exceeds new media") }
        clip.assetID = asset.id
        item.content = .asset(clip)
        found = true
      }
      guard found else { throw EditError.invalid("unknown_item: retarget target is missing") }
      if let existing = next.assets.first(where: { $0.id == asset.id }) {
        // Reuse identical MEDIA while retaining existing library metadata (roles, proxies, transcripts).
        guard existing.path == asset.path, existing.identity == asset.identity, existing.duration == asset.duration,
          existing.kind == asset.kind, existing.generated == asset.generated, existing.width == asset.width,
          existing.height == asset.height, existing.frameRate == asset.frameRate, existing.codec == asset.codec,
          existing.alpha == asset.alpha, existing.audioTracks == asset.audioTracks else {
          throw EditError.invalid("reused_asset_id: different media already has this id")
        }
      } else { next.assets.append(asset) }
    case .addAssets(let assets): next.assets.append(contentsOf: assets)
    case .removeAssets(let ids):
      guard ids.allSatisfy({ id in next.assets.contains { $0.id == id } }) else { throw EditError.invalid("Media to remove is not in this project") }
      next.assets.removeAll { ids.contains($0.id) }
    case .relinkAsset(let asset):
      guard let i = next.assets.firstIndex(where: { $0.id == asset.id }) else {
        throw EditError.invalid("Relink asset missing")
      }
      var replacement = asset
      replacement.transcripts = next.assets[i].transcripts
      replacement.generated = next.assets[i].generated
      replacement.verifiedMedia = replacement.path == next.assets[i].path && replacement.identity == next.assets[i].identity ? next.assets[i].verifiedMedia : MediaVerification()
      next.assets[i] = replacement
    case .batch(let operations):
      var worker = try Editor(next)
      for op in operations { try worker.apply(op); lastNotes += worker.lastNotes; lineage.merge(worker.lastLineage) }
      next = worker.project
    case .assetRole(let id, let role):
      guard let index = next.assets.firstIndex(where: { $0.id == id }) else {
        throw EditError.invalid("Asset not found")
      }
      next.assets[index].role = role
    case .addTransitions(let placements):
      for placement in placements {
        try Self.modify(&next.root, path: placement.sequencePath[...], frame: next.settings.frameRate.frame, operation: .addTransitions([placement]), notes: &lastNotes, lineage: &lineage)
      }
    case .setMotionValue, .setKeyframe, .removeKeyframe, .moveKeyframe, .setMotion, .setFocus:
      try MotionEdits.perform(operation, in: &next)
    case .adoptFormat(let asset):
      // Same rule as the insert path's adoption (locking), remapping existing items (MM-07b).
      try ProjectFormat.adopt(asset, in: &next, locking: true)
    case .breakApartDiscardLUT(let id):
      let parent = try Self.current(next)
      if let item = TimelineAccess.item(id, in: parent) {
        let lost = BreakApartPolicy.treatment(of: item, in: parent)
        if !lost.isEmpty { lastNotes.append("Discarded " + lost.joined(separator: ", ")) }
      }
      try Self.modify(&next.root, path: next.timelineHistory[...], frame: next.settings.frameRate.frame, operation: operation, notes: &lastNotes, lineage: &lineage)
      Self.pruneNavigation(&next)
    case .openCompound, .back, .forward: break
    default:
      try Self.modify(
        &next.root, path: next.timelineHistory[...], frame: next.settings.frameRate.frame,
        operation: operation, notes: &lastNotes, lineage: &lineage)
      Self.pruneNavigation(&next)
    }
    if next.formatSource == .automatic
      && !ProjectFormat.containsVideo(project.root, project: project)
      && ProjectFormat.containsVideo(next.root, project: next)
    {
      next.formatSource = .timelineLocked
    }
    if case .delete = operation {
      // An unrendered placement has no library movie to keep after its last clip is deleted.
      // The deletion's existing history snapshot still owns it for Undo.
      let unused = Set(next.assets.filter { $0.identity.fileSize == 0 && $0.generated?.pendingPlan != nil &&
        MotionGraphics.generatedReferenceCount($0.id, in: next) == 0 }.map(\.id))
      next.assets.removeAll { unused.contains($0.id) }
    }
    try ConnectedLanes.normalize(&next.root, previous: project.root)
    try NoteAnchors.reconcile(&next, previous: project, lineage: lineage)
    lastLineage = lineage
    try KitValidation.requireFormat(next)
    lastNotes += TransitionRules.reconcile(&next)
    do { try next.validate() } catch { lastNotes = []; throw error }
    succeeded = true
    return push(next, title: title)
  }
  private mutating func push(_ next: Project, title: String?) -> Project {
    guard next != project else { return project }
    revision &+= 1
    historyMoved(); turnRedoDepth = 0
    pastOwners.append(historyOwner?.turnID)
    past.append(project); pastTitles.append(title)
    futureTitles = []; futureOwners = []; future = []
    project = next; return project
  }
  private static func navigate(_ op: EditOperation, project: inout Project) throws {
    switch op {
    case .openCompound(let id):
      guard compound(id, in: try current(project)) != nil else {
        throw EditError.invalid("Compound not found")
      }
      project.timelineHistory.append(id)
      project.timelineForward = []
    case .back:
      guard let id = project.timelineHistory.popLast() else {
        throw EditError.invalid("Already at root")
      }
      project.timelineForward.append(id)
    case .forward:
      guard let id = project.timelineForward.popLast() else {
        throw EditError.invalid("No forward history")
      }
      project.timelineHistory.append(id)
    default: break
    }
  }
  private static func restoring(_ snapshot: Project, navigation current: Project, preserveNavigation: Bool = true) -> Project {
    var restored = snapshot
    if preserveNavigation {
    restored.timelineHistory = current.timelineHistory
    restored.timelineForward = current.timelineForward
    restored.clipAppearance = current.clipAppearance
    }
    restored.viewerMedia = current.viewerMedia
    restored.proxySize = current.proxySize
    for i in restored.assets.indices {
      if let now = current.assets.first(where: {
        $0.id == restored.assets[i].id
          && $0.identity == restored.assets[i].identity
      }) {
        restored.assets[i].inputProfile = now.inputProfile
        restored.assets[i].proxy = now.proxy
        restored.assets[i].proxyRequestedSize = now.proxyRequestedSize
        restored.assets[i].proxyFailure = now.proxyFailure
        if !preserveNavigation {
          restored.assets[i].proxyCancelled = now.proxyCancelled
          restored.assets[i].inputProfileSource = now.inputProfileSource
        }
        restored.assets[i].transcripts = now.transcripts
        let authorized = restored.assets[i].verifiedMedia.authorizedTransfers
        restored.assets[i].verifiedMedia = now.verifiedMedia
        restored.assets[i].verifiedMedia.authorizedTransfers = authorized
      }
    }
    pruneNavigation(&restored)
    return restored
  }
  private static func pruneNavigation(_ project: inout Project) {
    var cursor = project.root
    var history: [UUID] = []
    var forward: [UUID] = []
    for id in project.timelineHistory {
      guard let child = compound(id, in: cursor) else { break }
      history.append(id)
      cursor = child
    }
    // A broken current path also invalidates its forward branch.
    if history.count == project.timelineHistory.count {
      for id in project.timelineForward.reversed() {
        guard let child = compound(id, in: cursor) else { break }
        forward.append(id)
        cursor = child
      }
    }
    project.timelineHistory = history
    project.timelineForward = Array(forward.reversed())
  }
  public static func current(_ p: Project) throws -> Sequence {
    var s = p.root
    for id in p.timelineHistory {
      guard let child = compound(id, in: s) else { throw EditError.invalid("Invalid history") }
      s = child
    }
    return s
  }
  private static func compound(_ id: UUID, in s: Sequence) -> Sequence? {
    let items = s.items + s.items.flatMap { $0.connected.map(\.item) }
    guard let item = items.first(where: { $0.id == id }) else { return nil }
    switch item.content {
    case .compound(let child), .storyline(let child): return child
    default: return nil
    }
  }
  private struct Splice {
    var start: Time
    var removed: Time
    var inserted: Time
    func map(_ point: Time) throws -> Time {
      if point < start { return point }
      if try point < start + removed { return try start + inserted }
      return try point + inserted - removed
    }
  }
  private static func splices(_ op: EditOperation, in s: Sequence, rate: FrameRate) throws -> [Splice] {
    func primary(_ id: UUID) -> Int? { s.items.firstIndex { $0.id == id } }
    func trimChange(_ id: UUID, _ delta: Time, _ start: Bool) throws -> [Splice] {
      guard let i = primary(id) else { return [] }
      let boundary = try s.start(of: i) + (start ? .zero : s.items[i].duration)
      return [
        Splice(
          start: try start ? boundary : min(boundary, boundary + delta),
          removed: try start ? max(.zero, delta) : max(.zero, .zero - delta),
          inserted: try start ? max(.zero, .zero - delta) : max(.zero, delta))
      ]
    }
    switch op {
    case .setSpeed, .hold, .setHoldLength, .resetSpeed, .setPreservePitch:
      var changed = s, notes: [String] = [], lineage = IdentityLineage()
      try perform(op, sequence: &changed, rate: rate, notes: &notes, lineage: &lineage)
      return try s.items.indices.reversed().compactMap { i in
        guard changed.items[i].duration != s.items[i].duration else { return nil }
        return try Splice(start: s.start(of: i), removed: s.items[i].duration, inserted: changed.items[i].duration)
      }
    case .delete(let ids, let gap) where !gap:
      return try s.items.indices.filter { ids.contains(s.items[$0].id) }.reversed().map {
        try Splice(start: s.start(of: $0), removed: s.items[$0].duration, inserted: .zero)
      }
    case .append(let item):
      return try [Splice(start: s.duration, removed: .zero, inserted: item.duration)]
    case .insert(let item, let time):
      return [Splice(start: time, removed: .zero, inserted: item.duration)]
    case .trimStart(let id, let delta): return try trimChange(id, delta, true)
    case .trimEnd(let id, let delta): return try trimChange(id, delta, false)
    case .trimStartToPlayhead(let id, let time):
      guard let i = primary(id) else { return [] }
      return try trimChange(id, time - s.start(of: i), true)
    case .trimEndToPlayhead(let id, let time):
      guard let i = primary(id) else { return [] }
      return try trimChange(id, time - s.start(of: i) - s.items[i].duration, false)
    default: return []
    }
  }
  @discardableResult private static func modify(
    _ s: inout Sequence, path: ArraySlice<UUID>, frame: Time, operation: EditOperation, notes: inout [String], lineage: inout IdentityLineage
  ) throws -> [Splice] {
    guard let id = path.first else {
      let changes = try splices(operation, in: s, rate: FrameRate(frame.timescale, Int32(frame.value)))
      try perform(operation, sequence: &s, rate: FrameRate(frame.timescale, Int32(frame.value)), notes: &notes, lineage: &lineage)
      return changes
    }
    for index in s.items.indices {
      if s.items[index].id == id, case .compound(var child) = s.items[index].content {
        let oldChildDuration = try child.duration
        let old = s.items[index]
        let oldStart = try s.start(of: index)
        let changes = try modify(&child, path: path.dropFirst(), frame: frame, operation: operation, notes: &notes, lineage: &lineage)
        if child.items.isEmpty {
          s.items.remove(at: index)
          return [Splice(start: oldStart, removed: old.duration, inserted: .zero)]
        }
        let window = try window(
          old, child: child, changes: changes, frame: frame, oldChildDuration: oldChildDuration)
        s.items[index].content = .compound(child)
        s.items[index].sequenceIn = window.start
        // Rebase surviving outer anchors with the visible source window.
        s.items[index].connected = try old.connected.map { c in
          var rebased = c
          var source = try old.sequenceIn + c.anchor
          for change in changes { source = try change.map(source) }
          rebased.anchor = try source - window.start
          return rebased
        }
        try repairWindow(&s, index: index, duration: window.duration, frame: frame)
        return try projectSplices(
          changes, through: old, at: oldStart,
          fullWindow: old.sequenceIn == .zero && old.duration == oldChildDuration)

      }
      for c in s.items[index].connected.indices where s.items[index].connected[c].id == id {
        var child: Sequence
        let content = s.items[index].connected[c].item.content
        switch content {
        case .compound(let value), .storyline(let value): child = value
        default: throw EditError.invalid("Not an editable sequence")
        }
        let oldChildDuration = try child.duration
        let old = s.items[index].connected[c].item
        let changes = try modify(&child, path: path.dropFirst(), frame: frame, operation: operation, notes: &notes, lineage: &lineage)
        if child.items.isEmpty {
          s.items[index].connected.remove(at: c)
          return []
        }
        let visible = try window(
          old, child: child, changes: changes, frame: frame, oldChildDuration: oldChildDuration)
        if case .storyline = content {
          s.items[index].connected[c].item.content = .storyline(child)
        } else {
          s.items[index].connected[c].item.content = .compound(child)
        }
        s.items[index].connected[c].item.sequenceIn = visible.start
        s.items[index].connected[c].item.duration = visible.duration
        return []
      }
    }
    throw EditError.invalid("Compound not found")
  }
  /// Keep actual edit locations when carrying an inner change through a trimmed ancestor.
  private static func projectSplices(
    _ changes: [Splice], through old: TimelineItem, at start: Time, fullWindow: Bool
  ) throws -> [Splice] {
    var visibleStart = old.sequenceIn
    var visibleEnd = try old.sequenceIn + old.duration
    var result: [Splice] = []
    for change in changes {
      let removedEnd = try change.start + change.removed
      let cutStart = max(visibleStart, change.start)
      let cutEnd = min(visibleEnd, removedEnd)
      let removed = try max(.zero, cutEnd - cutStart)
      // Insertion at the in point moves the window with its old picture; it does not enter that window.
      let inserted =
        (change.start > visibleStart || (fullWindow && change.start == visibleStart))
          && change.start <= visibleEnd ? change.inserted : .zero
      if removed > .zero || inserted > .zero {
        result.append(
          try Splice(
            start: start + max(.zero, change.start - visibleStart), removed: removed,
            inserted: inserted))
      }
      visibleStart = try change.map(visibleStart)
      visibleEnd = try change.map(visibleEnd)
    }
    return result
  }
  private static func window(
    _ old: TimelineItem, child: Sequence, changes: [Splice], frame: Time, oldChildDuration: Time
  ) throws
    -> (start: Time, duration: Time)
  {
    if old.sequenceIn == .zero && old.duration == oldChildDuration {
      return try (.zero, child.duration)
    }
    var start = old.sequenceIn
    var end = try old.sequenceIn + old.duration
    for change in changes {
      start = try change.map(start)
      end = try change.map(end)
    }
    start = try min(max(.zero, start), child.duration - frame)
    let requested = try end > start ? end - start : old.duration
    return try (start, min(max(frame, requested), child.duration - start))
  }
  private static func repairWindow(_ s: inout Sequence, index: Int, duration: Time, frame: Time)
    throws
  {
    s.items[index].duration = duration
    let connections = s.items[index].connected
    s.items[index].connected = []
    for var c in connections {
      if c.anchor >= .zero && c.anchor < duration {
        s.items[index].connected.append(c)
        continue
      }
      let start = c.anchor < .zero
      let preferred = start ? index - 1 : index + 1
      let fallback = start ? index + 1 : index - 1
      let dest =
        s.items.indices.contains(preferred)
        ? preferred : (s.items.indices.contains(fallback) ? fallback : index)
      c.parentID = s.items[dest].id
      c.anchor =
        try dest == index
        ? (start ? .zero : duration - frame)
        : (dest < index ? s.items[dest].duration - frame : .zero)
      s.items[dest].connected.append(c)
    }
  }
  private static func freshIDs(_ item: inout TimelineItem, lineage: inout IdentityLineage) {
    let (fresh, map) = IdentityRemap.fresh(item)
    for (old, new) in map { lineage.record(old, new) }
    item = fresh
  }
  private static func advance(_ item: inout TimelineItem, by delta: Time) throws {
    if case .asset(var clip) = item.content {
      if let map = clip.retime {
        let window = try map.window(from: delta, duration: item.duration - delta)
        clip.sourceIn = try clip.sourceIn + window.sourceAdvance
        clip.retime = window.map
        if RetimeFault.on("EB_FAULT_DROP_PHASE") { clip.retime?.phase = .zero }
      } else {
        clip.sourceIn = try clip.sourceIn + RetimeMap.content(nil, atLocal: delta)
      }
      item.content = .asset(clip)
    } else if case .gap = item.content {
      return
    } else {
      item.sequenceIn = try item.sequenceIn + delta
    }
  }
  @discardableResult private static func split(_ s: inout Sequence, at time: Time, notes: inout [String], lineage: inout IdentityLineage) throws -> Int {
    if try time == s.duration { return s.items.count }
    guard let loc = try s.location(at: time) else {
      throw EditError.invalid("Time outside storyline")
    }
    if loc.offset == .zero { return loc.index }
    let original = s.items[loc.index]
    if case .storyline(var contents) = original.content {
      let a = try split(&contents, at: original.sequenceIn, notes: &notes, lineage: &lineage)
      let b = try split(&contents, at: original.sequenceIn + original.duration, notes: &notes, lineage: &lineage)
      contents.items = Array(contents.items[a..<b])
      let visible = TransitionRules.internalTransitions(contents.transitions,items:contents.items)
      if visible.count < contents.transitions.count { notes.append("Transition removed: it crosses the connected storyline window.") }
      contents.transitions = visible
      let boundary = try split(&contents, at: loc.offset, notes: &notes, lineage: &lineage)
      var left = original
      var right = original
      right.id = UUID()
      lineage.record(original.id, right.id)
      left.sequenceIn = .zero
      right.sequenceIn = .zero
      left.duration = loc.offset
      right.duration = try original.duration - loc.offset
      let leftItems = Array(contents.items[..<boundary]), rightItems = Array(contents.items[boundary...])
      left.content = .storyline(Sequence(items: leftItems, transitions: TransitionRules.internalTransitions(contents.transitions, items: leftItems)))
      right.content = .storyline(Sequence(items: rightItems, transitions: TransitionRules.internalTransitions(contents.transitions, items: rightItems)))
      let retained = TransitionRules.internalTransitions(contents.transitions,items:leftItems) + TransitionRules.internalTransitions(contents.transitions,items:rightItems)
      if retained.count < contents.transitions.count { notes.append("Transition removed: the connected storyline split separates its clips.") }
      try FadeMath.slice(original, left: &left, right: &right, cut: loc.offset)
      TransitionRules.rekeyOutgoing(&s, from: original.id, to: right.id)
      s.items.replaceSubrange(loc.index...loc.index, with: [left, right])
      return loc.index + 1
    }
    var left = original
    var right = original
    right.connected = []
    freshIDs(&right, lineage: &lineage)
    try advance(&right, by: loc.offset)
    left.duration = loc.offset
    if case .asset(var clip) = left.content, let map = clip.retime {
      clip.retime = try map.split(atLocal: loc.offset).0; left.content = .asset(clip)
    }
    right.duration = try original.duration - loc.offset
    left.connected = []
    for var c in original.connected {
      if c.anchor < loc.offset {
        left.connected.append(c)
      } else {
        c.parentID = right.id
        c.anchor = try c.anchor - loc.offset
        right.connected.append(c)
      }
    }
    try FadeMath.slice(original, left: &left, right: &right, cut: loc.offset)
    TransitionRules.rekeyOutgoing(&s, from: original.id, to: right.id)
    s.items.replaceSubrange(loc.index...loc.index, with: [left, right])
    return loc.index + 1
  }
  private static func mutateSelected(
    _ items: inout [TimelineItem], selection: Set<UUID>, body: (inout TimelineItem) throws -> Void
  ) rethrows {
    for i in items.indices {
      if selection.contains(items[i].id) { try body(&items[i]) }
      switch items[i].content {
      case .compound(var sequence):
        try mutateSelected(&sequence.items, selection: selection, body: body)
        items[i].content = .compound(sequence)
      case .storyline(var sequence):
        try mutateSelected(&sequence.items, selection: selection, body: body)
        items[i].content = .storyline(sequence)
      default: break
      }
      for j in items[i].connected.indices {
        var connected = [items[i].connected[j].item]
        try mutateSelected(&connected, selection: selection, body: body)
        items[i].connected[j].item = connected[0]
      }
    }
  }
  private static func trim(_ s: inout Sequence, id: UUID, delta: Time, start: Bool, frame: Time)
    throws
  {
    guard let i = s.items.firstIndex(where: { $0.id == id }) else {
      for p in s.items.indices {
        if let index = s.items[p].connected.firstIndex(where: { $0.id == id }) {
          var c = s.items[p].connected[index]
          var local = Sequence(items: [c.item])
          try trim(&local, id: id, delta: delta, start: start, frame: frame)
          let time = try s.start(of: p) + c.anchor + (start ? delta : .zero)
          guard let destination = try s.location(at: time) else {
            throw EditError.invalid("Connected trim start must remain over the storyline")
          }
          c.item = local.items[0]
          c.parentID = s.items[destination.index].id
          c.anchor = destination.offset
          s.items[p].connected.remove(at: index)
          s.items[destination.index].connected.append(c)
          return
        }
      }
      throw EditError.invalid("Trim item not found")
    }
    let old = s.items[i].duration
    let new = try start ? old - delta : old + delta
    guard new >= frame else { throw EditError.invalid("Trim must keep at least one frame") }
    if start { try advance(&s.items[i], by: delta) }
    else if case .asset(var clip) = s.items[i].content, let map = clip.retime {
      clip.retime = try map.window(from: .zero, duration: new).map
      s.items[i].content = .asset(clip)
    }
    s.items[i].duration = new
    let connections = s.items[i].connected
    s.items[i].connected = []
    for var c in connections {
      let removed = start ? c.anchor < delta : c.anchor >= new
      if !removed {
        if start { c.anchor = try c.anchor - delta }
        s.items[i].connected.append(c)
        continue
      }
      let preferred = start ? i - 1 : i + 1
      let fallback = start ? i + 1 : i - 1
      let destination =
        s.items.indices.contains(preferred)
        ? preferred : (s.items.indices.contains(fallback) ? fallback : i)
      c.parentID = s.items[destination].id
      if destination == i {
        c.anchor = try start ? .zero : new - frame
      } else {
        c.anchor = try destination < i ? s.items[destination].duration - frame : .zero
      }
      s.items[destination].connected.append(c)
    }
  }
  private static func parent(_ s: inout Sequence, at time: Time, duration: Time, frame: Time) throws
    -> (index: Int, offset: Time)
  {
    guard time >= .zero else { throw EditError.invalid("Negative connected start") }
    if try time >= s.duration { try s.items.append(.gap(max(frame, time + duration - s.duration))) }
    guard let loc = try s.location(at: time) else {
      throw EditError.invalid("No parent at connected start")
    }
    return loc
  }
  /// R8: a connected item keeps its clip-local clock, clamped like a tail trim.
  private static func retimedAnchor(oldMap: RetimeMap, newMap: RetimeMap, anchor: Time) throws -> Time {
    try min(max(.zero, anchor), newMap.duration - newMap.frameRate.frame)
  }
  private static func perform(_ op: EditOperation, sequence s: inout Sequence, rate: FrameRate, notes: inout [String], lineage: inout IdentityLineage)
    throws
  {
    let frame = try rate.frame
    func aligned(_ t: Time) throws {
      guard rate.isAligned(t) else {
        throw EditError.invalid("Edit time must land on a project frame")
      }
    }
    switch op {
    case .setSpeed, .hold, .setHoldLength, .resetSpeed, .setPreservePitch:
      let ids = op.retimeIDs!
      let placements = Dictionary(uniqueKeysWithValues: ids.compactMap { id in MotionTime.placement(of: id, in: s).map { (id, $0) } })
      try mutateSelected(&s.items, selection: ids) { item in
        guard case .asset(var clip) = item.content else { throw EditError.invalid("retime_unsupported") }
        var map = try clip.retime ?? RetimeMap(pieces: [.init(duration: item.duration, rate: .normal)], frameRate: rate)
        let oldMap = map
        switch op {
        case .setSpeed(_, let speed):
          guard !speed.isHold else { throw EditError.invalid("speed_out_of_range") }
          for i in map.pieces.indices where !map.pieces[i].rate.isHold {
            let old = map.pieces[i]
            let span = try old.duration.scaled(by: old.rate.numerator, over: old.rate.denominator)
            let length = try span.scaled(by: speed.denominator, over: speed.numerator)
            map.pieces[i] = .init(duration: try rate.time(max(1, RetimeMap.roundedFrames(length, at: rate))), rate: speed)
          }
        case .hold(_, let at):
          guard let placement = placements[item.id] else { throw EditError.invalid("retime_unsupported") }
          let local = try rate.floor(at - placement.fullStart)
          guard local >= .zero, local < item.duration else { throw EditError.invalid("hold_outside_clip") }
          let position = map.piece(atLocal: local)
          var pieces = Array(map.pieces[..<position.index])
          let before = try local - position.localStart, old = map.pieces[position.index]
          if before > .zero { pieces.append(.init(duration: before, rate: old.rate)) }
          pieces.append(.init(duration: try rate.time(RetimeFault.value("EB_FAULT_HOLD_FRAMES") == "61" ? 61 : 60), rate: .hold))
          if before < old.duration { pieces.append(.init(duration: try old.duration - before, rate: old.rate)) }
          pieces.append(contentsOf: map.pieces[(position.index + 1)...]); map.pieces = pieces
        case .setHoldLength(_, let index, let length):
          guard map.pieces.indices.contains(index), map.pieces[index].rate.isHold else { throw EditError.invalid("not_a_hold") }
          map.pieces[index].duration = try max(frame, rate.floor(length))
        case .resetSpeed:
          let count = RetimeFault.on("EB_FAULT_RETIME_RESET_ROUND") ? RetimeMap.roundedFrames(map.sourceSpan, at: rate) : map.consumedFrames
          map = try RetimeMap(pieces: [.init(duration: rate.time(max(1, count)), rate: .normal)], frameRate: rate)
        case .setPreservePitch(_, let preserve): map.preservePitch = preserve
        default: break
        }
        map = try RetimeMap(pieces: map.pieces, frameRate: rate, preservePitch: map.preservePitch, phase: map.phase)
        if !RetimeFault.on("EB_FAULT_RETIME_NO_REANCHOR") {
          for i in item.connected.indices {
            item.connected[i].anchor = try retimedAnchor(oldMap: oldMap, newMap: map, anchor: item.connected[i].anchor)
          }
        }
        item.duration = map.duration
        clip.retime = map.pieces.allSatisfy { $0.rate == .normal } && map.preservePitch && map.phase == .zero ? nil : map
        item.content = .asset(clip)
      }
    case .transcript, .removeTranscript, .verifyTranscriptMedia, .wordFixes, .captions, .captionBreak, .transferCorrections, .captionSource, .addNote, .updateNote, .removeNote, .replaceGeneratedMedia, .retargetGeneratedMedia: throw EditError.invalid("Project-level operation reached sequence editor")
    case .addTransitions(let placements):
      for p in placements {
        try KitValidation.validate(p.transition, rate: rate)
        if let i = s.transitions.firstIndex(where: { $0.id == p.transition.id }) { s.transitions[i] = p.transition }
        else { s.transitions.append(p.transition) }
      }
    case .setTransition(let id, var t):
      guard let i = s.transitions.firstIndex(where: { $0.id == id }) else { throw EditError.invalid("Unknown transition") }
      try KitValidation.validate(t, rate: rate); t.id = id; s.transitions[i] = t
    case .removeTransitions(let ids): s.transitions.removeAll { ids.contains($0.id) }
    case .setFade(let ids, let media, let edge, let fade):
      if let fade { try KitValidation.validate(fade, rate: rate) }
      try mutateSelected(&s.items, selection: ids) { item in
        var pair = (media == .audio ? item.audioFades : item.videoFades) ?? FadePair()
        if let fade, fade.hidden == .zero, fade.length > item.duration {
          let old = edge == .in ? pair.fadeIn : pair.fadeOut
          guard let old, old.hidden == .zero, old.length > item.duration, fade.length <= old.length else {
            throw EditError.invalid("New fade exceeds the clip")
          }
        }
        if edge == .in { pair.fadeIn = fade } else { pair.fadeOut = fade }
        let value: FadePair? = pair.fadeIn == nil && pair.fadeOut == nil ? nil : pair
        if media == .audio { item.audioFades = value } else { item.videoFades = value }
      }
    case .setTitle(let id, let title):
      try KitValidation.validate(title)
      try mutateSelected(&s.items, selection: [id]) {
        guard case .title = $0.content else { throw EditError.invalid("Not a title") }; $0.content = .title(title)
      }
    case .setVolumeValue, .setVolumeKey, .removeVolumeKey, .moveVolumeKey, .clearVolumeKeys, .setDucking:
      try KitVolumeOperations.perform(op, in: &s, rate: rate)
    case .inputProfiles, .proxy, .proxyCancelled, .proxyFailure, .viewerMedia, .proxySize, .appearance,
      .relinkAsset:
      break
    case .append(let item): s.items.append(item)
    case .insert(let item, let time):
      try aligned(time)
      let index = try split(&s, at: time, notes: &notes, lineage: &lineage)
      s.items.insert(item, at: index)
    case .connect(let item, let time, let lane):
      try aligned(time)
      let resolvedLane = lane
      let loc = try parent(&s, at: time, duration: item.duration, frame: frame)
      s.items[loc.index].connected.append(
        ConnectedItem(
          parentID: s.items[loc.index].id, anchor: loc.offset, lane: resolvedLane, item: item))
    case .overwrite(var item, let time):
      try aligned(time)
      guard time >= .zero, try time <= s.duration else {
        throw EditError.invalid("Overwrite outside timeline")
      }
      let end = try min(time + item.duration, s.duration)
      var carried: [(Time, ConnectedItem)] = []
      for i in s.items.indices {
        let start = try s.start(of: i)
        try s.items[i].connected.removeAll { c in
          let t = try start + c.anchor
          if t >= time && t < end {
            carried.append((t, c))
            return true
          }
          return false
        }
      }
      let a = try split(&s, at: time, notes: &notes, lineage: &lineage)
      let b = try split(&s, at: end, notes: &notes, lineage: &lineage)
      for (t, var c) in carried {
        c.parentID = item.id
        c.anchor = try t - time
        item.connected.append(c)
      }
      s.items.replaceSubrange(a..<b, with: [item])
    case .blade(let time, let selection, let all):
      try aligned(time)
      let cutPrimary = try TransitionRules.bladeAllowed(in:s,at:time,rate:rate,selection:selection,all:all)
      if !cutPrimary { notes.append("Main storyline cut skipped: a transition already owns this edit.") }
      if all || !selection.isEmpty {
        var attachments: [(Time, Int, TimelineItem)] = []
        for i in s.items.indices {
          let start = try s.start(of: i)
          for c in s.items[i].connected {
            let absolute = try start + c.anchor
            let offset = try time - absolute
            if all || selection.contains(c.id), offset > .zero, offset < c.item.duration {
              if case .storyline(let child) = c.item.content,
                 try !TransitionRules.bladeAllowed(in:child,at:c.item.sequenceIn+offset,rate:rate,all:true) {
                notes.append("Connected storyline cut skipped: a transition already owns this edit.")
                attachments.append((absolute,c.lane,c.item)); continue
              }
              var run = Sequence(items: [c.item])
              _ = try split(&run, at: offset, notes: &notes, lineage: &lineage)
              attachments.append((absolute, c.lane, run.items[0]))
              attachments.append((time, c.lane, run.items[1]))
            } else {
              attachments.append((absolute, c.lane, c.item))
            }
          }
          s.items[i].connected = []
        }
        for (time, lane, item) in attachments {
          let loc = try parent(&s, at: time, duration: item.duration, frame: frame)
          s.items[loc.index].connected.append(
            ConnectedItem(
              parentID: s.items[loc.index].id, anchor: loc.offset, lane: lane, item: item))
        }
      }
      if cutPrimary, let loc = try s.location(at: time),
        all || selection.isEmpty || selection.contains(s.items[loc.index].id)
      {
        _ = try split(&s, at: time, notes: &notes, lineage: &lineage)
      }
    case .joinThroughEdit(let id):
      guard let i = s.items.firstIndex(where: { $0.id == id }),
        ThroughEdit.isThroughEdit(in: s, left: id) else {
        notes.append("These clips cannot be joined: this is not a through edit.")
        return
      }
      var joined = s.items[i]
      let right = s.items[i + 1], cut = joined.duration
      joined.duration = try cut + right.duration
      joined.audioFades = ThroughEdit.outerFades(joined.audioFades, right.audioFades)
      joined.videoFades = ThroughEdit.outerFades(joined.videoFades, right.videoFades)
      for var connected in right.connected where ProcessInfo.processInfo.environment["EB_JTE_FAULT"] != "drop-connected" {
        connected.parentID = joined.id
        connected.anchor = try connected.anchor + cut
        joined.connected.append(connected)
      }
      TransitionRules.rekeyOutgoing(&s, from: right.id, to: joined.id)
      lineage.record(right.id, joined.id)
      s.items.replaceSubrange(i...i + 1, with: [joined])
    case .delete(let ids, let leaveGap):
      for i in s.items.indices { s.items[i].connected.removeAll { ids.contains($0.id) } }
      if leaveGap {
        for i in s.items.indices where ids.contains(s.items[i].id) {
          var gap = TimelineItem.gap(s.items[i].duration)
          gap.connected = s.items[i].connected.map {
            var c = $0
            c.parentID = gap.id
            return c
          }
          s.items[i] = gap
        }
      } else {
        s.items.removeAll { ids.contains($0.id) }
      }
    case .trimStart(let id, let delta):
      try aligned(delta)
      try trim(&s, id: id, delta: delta, start: true, frame: frame)
    case .trimEnd(let id, let delta):
      try aligned(delta)
      try trim(&s, id: id, delta: delta, start: false, frame: frame)
    case .trimStartToPlayhead(let id, let time), .trimEndToPlayhead(let id, let time):
      try aligned(time)
      let target: (Time, Time)?
      if let i = s.items.firstIndex(where: { $0.id == id }) {
        target = try (s.start(of: i), s.items[i].duration)
      } else {
        var found: (Time, Time)?
        for i in s.items.indices {
          if let c = s.items[i].connected.first(where: { $0.id == id }) {
            found = try (s.start(of: i) + c.anchor, c.item.duration)
          }
        }
        target = found
      }
      guard let (start, duration) = target else { throw EditError.invalid("Trim target missing") }
      guard time > start, try time < start + duration else {
        throw EditError.invalid("Playhead must be strictly inside the trim target; no edit")
      }
      if case .trimStartToPlayhead = op {
        try trim(&s, id: id, delta: time - start, start: true, frame: frame)
      } else {
        try trim(&s, id: id, delta: time - start - duration, start: false, frame: frame)
      }
    case .roll(let id, let delta):
      try aligned(delta)
      guard let i = s.items.firstIndex(where: { $0.id == id }), i + 1 < s.items.count else {
        throw EditError.invalid("Roll needs two items")
      }
      let right = s.items[i + 1].id
      // Extend the receiving side first, so transferred connections are not trimmed a second time.
      if delta < .zero {
        try trim(&s, id: right, delta: delta, start: true, frame: frame)
        try trim(&s, id: id, delta: delta, start: false, frame: frame)
      } else {
        try trim(&s, id: id, delta: delta, start: false, frame: frame)
        try trim(&s, id: right, delta: delta, start: true, frame: frame)
      }
    case .position(let id, let time):
      try aligned(time)
      guard let old = s.items.firstIndex(where: { $0.id == id }) else {
        throw EditError.invalid("Position tool requires a storyline item")
      }
      let item = s.items[old]
      s.items[old] = .gap(item.duration)
      if try time > s.duration { s.items.append(.gap(try time - s.duration)) }
      try perform(.overwrite(item, at: time), sequence: &s, rate: rate, notes: &notes, lineage: &lineage)
    case .moveSelection(let ids, let index):
      let moving = s.items.filter { ids.contains($0.id) }
      let rest = s.items.filter { !ids.contains($0.id) }
      guard !moving.isEmpty, index >= 0, index <= rest.count else {
        throw EditError.invalid("Move selection destination invalid")
      }
      s.items = Array(rest.prefix(index)) + moving + Array(rest.dropFirst(index))
    case .move(let id, let index):
      guard let old = s.items.firstIndex(where: { $0.id == id }), index >= 0, index < s.items.count
      else { throw EditError.invalid("Move index invalid") }
      let item = s.items.remove(at: old)
      s.items.insert(item, at: index)
    case .moveConnected(let id, let time, let lane):
      try aligned(time)
      for i in s.items.indices {
        if let old = s.items[i].connected.first(where: { $0.id == id }),
          try s.start(of: i) + old.anchor == time, old.lane == lane
        {
          return
        }
      }
      var found: ConnectedItem?
      for i in s.items.indices {
        if let c = s.items[i].connected.firstIndex(where: { $0.id == id }) {
          found = s.items[i].connected.remove(at: c)
          break
        }
      }
      guard var c = found else { throw EditError.invalid("Connected clip missing") }
      let loc = try parent(&s, at: time, duration: c.item.duration, frame: frame)
      c.parentID = s.items[loc.index].id
      c.anchor = loc.offset
      c.lane = lane
      s.items[loc.index].connected.append(c)
    case .compound(let ids, let name):
      guard !ids.isEmpty else { throw EditError.invalid("Empty compound selection") }
      var selected: [(Time, Int, TimelineItem)] = []
      var primarySelected = false
      var found = Set<UUID>()
      for i in s.items.indices {
        let start = try s.start(of: i)
        if ids.contains(s.items[i].id) {
          selected.append((start, 0, s.items[i]))
          primarySelected = true
          found.insert(s.items[i].id)
        }
        for c in s.items[i].connected where ids.contains(c.id) {
          selected.append((try start + c.anchor, c.lane, c.item))
          found.insert(c.id)
        }
      }
      guard found == ids else { throw EditError.invalid("Selection contains unknown items") }
      selected.sort { $0.0 < $1.0 }
      let begin = selected[0].0
      let end = try selected.map { try $0.0 + $0.2.duration }.max()!
      let span = try end - begin
      if !primarySelected {
        let lane = selected[0].1
        var bed = TimelineItem.gap(span)
        for (time, originalLane, item) in selected {
          let (localLane, overflow) = originalLane.subtractingReportingOverflow(lane)
          guard !overflow else { throw EditError.invalid("Lane overflow") }
          bed.connected.append(
            ConnectedItem(parentID: bed.id, anchor: try time - begin, lane: localLane, item: item))
        }
        let child = Sequence(items: [bed])
        let wrapper = TimelineItem(name: name, duration: span, content: .compound(child))
        for i in s.items.indices { s.items[i].connected.removeAll { ids.contains($0.id) } }
        let loc = try parent(&s, at: begin, duration: span, frame: frame)
        s.items[loc.index].connected.append(
          ConnectedItem(
            parentID: s.items[loc.index].id, anchor: loc.offset, lane: lane, item: wrapper))
      } else {
        if try end > s.duration { s.items.append(.gap(try end - s.duration)) }
        let first = try split(&s, at: begin, notes: &notes, lineage: &lineage)
        let last = try split(&s, at: end, notes: &notes, lineage: &lineage)
        var child = Sequence(items: Array(s.items[first..<last]))
        child.transitions = TransitionRules.internalTransitions(s.transitions, items: child.items)
        let carried = Set(child.transitions.map(\.id))
        s.transitions.removeAll { carried.contains($0.id) }
        // Boundary splits bring anchor-bearing parent fragments into the continuous swallowed span.
        for i in s.items.indices where i < first || i >= last {
          let start = try s.start(of: i)
          var external: [ConnectedItem] = []
          s.items[i].connected.removeAll { c in
            if ids.contains(c.id) {
              external.append(c)
              return true
            }
            return false
          }
          for var c in external {
            let time = try start + c.anchor - begin
            guard let loc = try child.location(at: time) else {
              throw EditError.invalid("Selected connection is outside the compound span")
            }
            c.parentID = child.items[loc.index].id
            c.anchor = loc.offset
            child.items[loc.index].connected.append(c)
          }
        }
        s.items.replaceSubrange(
          first..<last, with: [TimelineItem(name: name, duration: span, content: .compound(child))])
      }
    case .setCustomLUT(let ids, let reference):
      mutateSelected(&s.items, selection: ids) { item in
        let old = item.effects; item.customLUT = reference
        if item.effects != old { item.legacyEffectOrder = nil }
      }
    case .breakApartDiscardLUT(let id):
      // WO-05 ME-05: discards the whole treatment (effects, Transform, keyframes, focus, frame) in one step.
      let isConnectedDiscard = s.items.contains { $0.connected.contains { $0.id == id } }
      mutateSelected(&s.items, selection: [id]) {
        $0.effects = []; $0.legacyEffectOrder = nil
        $0.transform = Transform(); $0.animation = []; $0.moves = []; $0.focus = nil; $0.frame = nil
        $0.audioFades = nil; $0.videoFades = nil
        if isConnectedDiscard, case .compound(var child) = $0.content {
          child.transitions = []; $0.content = .compound(child)
        }
      }
      s.transitions.removeAll { $0.outgoing == id || $0.incoming == id }
      try perform(.breakApart(id), sequence: &s, rate: rate, notes: &notes, lineage: &lineage)
    case .breakApart(let id):
      if let item = TimelineAccess.item(id, in:s) {
        let treatment = BreakApartPolicy.treatment(of: item, in: s)
        if treatment.contains(where: { $0.contains("fades") || $0.contains("transitions") }) {
          throw EditError.invalid("This compound has " + BreakApartPolicy.plainTreatment(of:item,in:s).joined(separator: ", ") + ". Breaking it apart would remove them. Use Break Apart and Discard Treatment.")
        }
        if treatment.contains("effects") {
          throw EditError.invalid("Compound has effects. Use Break Apart and Discard Treatment.")
        }
        // WO-05 ME-05: a scale, opacity or move on the compound would otherwise be lost silently.
        if !treatment.isEmpty {
          throw EditError.invalid("Compound has a Transform, crop, opacity, camera moves or keyframes. Use Break Apart and Discard Treatment.")
        }
      }
      guard let index = s.items.firstIndex(where: { $0.id == id }),
        case .compound(var child) = s.items[index].content
      else {
        for p in s.items.indices {
          if let c = s.items[p].connected.firstIndex(where: { $0.id == id }),
            case .compound(var child) = s.items[p].connected[c].item.content
          {
            let wrapper = s.items[p].connected[c]
            let a = try split(&child, at: wrapper.item.sequenceIn, notes: &notes, lineage: &lineage)
            let b = try split(&child, at: wrapper.item.sequenceIn + wrapper.item.duration, notes: &notes, lineage: &lineage)
            child.items = Array(child.items[a..<b])
            let start = try s.start(of: p) + wrapper.anchor
            s.items[p].connected.remove(at: c)
            var release: [(Time, Int, TimelineItem)] = []
            for i in child.items.indices {
              var item = child.items[i]
              let absolute = try start + child.start(of: i)
              for nested in item.connected {
                let (sum, overflow) = wrapper.lane.addingReportingOverflow(nested.lane)
                guard !overflow, sum != Int.min else { throw EditError.invalid("Lane overflow") }
                // Preserve the absolute visual lane; cancellation uses the wrapper side.
                let lane = sum == 0 ? (wrapper.lane < 0 ? -1 : 1) : sum
                try release.append((absolute + nested.anchor, lane, nested.item))
              }
              item.connected = []
              if case .gap = item.content {} else { release.append((absolute, wrapper.lane, item)) }
            }
            for (time, lane, item) in release {
              let loc = try parent(&s, at: time, duration: item.duration, frame: frame)
              s.items[loc.index].connected.append(
                ConnectedItem(
                  parentID: s.items[loc.index].id, anchor: loc.offset, lane: lane, item: item))
            }
            return
          }
        }
        throw EditError.invalid("Not a compound")
      }
      let compound = s.items[index]
      let a = try split(&child, at: compound.sequenceIn, notes: &notes, lineage: &lineage)
      let b = try split(&child, at: compound.sequenceIn + compound.duration, notes: &notes, lineage: &lineage)
      child.items = Array(child.items[a..<b])
      for var c in compound.connected {
        guard let loc = try child.location(at: c.anchor) else {
          throw EditError.invalid("Compound anchor outside released items")
        }
        c.parentID = child.items[loc.index].id
        c.anchor = loc.offset
        child.items[loc.index].connected.append(c)
      }
      s.transitions += child.transitions
      s.items.replaceSubrange(index...index, with: child.items)
    case .toggleEnabled(let ids): mutateSelected(&s.items, selection: ids) { $0.enabled.toggle() }
    case .volume(let ids, let db):
      guard db.isFinite else { throw EditError.invalid("Volume delta must be finite") }
      let targets = Set(AudioVolume.targets(in: s, selection: ids).map { $0.0 })
      mutateSelected(&s.items, selection: targets) {
        if case .asset(var clip) = $0.content {
          clip.volumeDB = AudioVolume.clamp(clip.volumeDB + db)
          if var keys = clip.volumeKeys {
            for i in keys.indices { keys[i].value = AudioVolume.clamp(keys[i].value + db) }
            clip.volumeKeys = keys
          }
          $0.content = .asset(clip)
        }
      }
    case .assignRole(let ids, let role):
      mutateSelected(&s.items, selection: ids) {
        if case .asset(var clip) = $0.content {
          clip.roleOverride = role
          $0.content = .asset(clip)
        }
      }
    case .audioTracks(let ids, let tracks):
      mutateSelected(&s.items, selection: ids) {
        if case .asset(var clip) = $0.content {
          clip.enabledAudioTracks = tracks
          $0.content = .asset(clip)
        }
      }
    case .detachAudio(let id):
      guard let i = s.items.firstIndex(where: { $0.id == id }),
        case .asset(var clip) = s.items[i].content, clip.components == .videoAndAudio,
        !clip.enabledAudioTracks.isEmpty
      else {
        for p in s.items.indices {
          if let index = s.items[p].connected.firstIndex(where: { $0.id == id }),
            case .asset(var video) = s.items[p].connected[index].item.content,
            video.components == .videoAndAudio, !video.enabledAudioTracks.isEmpty
          {
            var audio = s.items[p].connected[index].item
            audio.id = UUID()
            audio.connected = []
            // WO-05 MM-07: the audio-only copy carries no picture treatment.
            audio.transform = Transform(); audio.animation = []; audio.moves = []; audio.focus = nil; audio.frame = nil
            audio.videoFades = nil
            s.items[p].connected[index].item.audioFades = nil
            var sound = video
            sound.components = .audioOnly
            audio.content = .asset(sound)
            video.components = .videoOnly
            video.enabledAudioTracks = []
            video.volumeKeys = nil
            s.items[p].connected[index].item.content = .asset(video)
            let anchor = s.items[p].connected[index].anchor
            let lane = min(-1, (s.items[p].connected.map(\.lane).min() ?? 0) - 1)
            s.items[p].connected.append(
              ConnectedItem(parentID: s.items[p].id, anchor: anchor, lane: lane, item: audio))
            return
          }
        }
        throw EditError.invalid("No attached audio")
      }
      var audio = s.items[i]
      audio.id = UUID()
      audio.connected = []
      audio.transform = Transform(); audio.animation = []; audio.moves = []; audio.focus = nil; audio.frame = nil
      audio.videoFades = nil
      s.items[i].audioFades = nil
      var audioClip = clip
      audioClip.components = .audioOnly
      audio.content = .asset(audioClip)
      clip.enabledAudioTracks = []
      clip.components = .videoOnly
      clip.volumeKeys = nil
      s.items[i].content = .asset(clip)
      let lane = min(-1, (s.items[i].connected.map(\.lane).min() ?? 0) - 1)
      s.items[i].connected.append(
        ConnectedItem(parentID: id, anchor: .zero, lane: lane, item: audio))
    case .kitNotes, .openCompound, .back, .forward, .assetRole, .addAssets, .removeAssets, .batch, .addEffect, .setEffectParam, .setEffect, .moveEffect, .removeEffect, .setInputProfileOverride, .addLooks, .addMask, .setMask, .setMaskValue, .setMaskPoints, .setMaskKeyframe, .removeMaskKeyframe, .removeMask, .moveMask, .setMaskSide, .addHealSpot, .setHealSpot, .addSpotCorrection, .removeSpotCorrection, .removeHealSpot, .addFaceSeed, .setFaceTarget, .setMatchColor, .named: break
    case .setMotionValue, .setKeyframe, .removeKeyframe, .moveKeyframe, .setMotion, .setFocus, .adoptFormat: break
    }
  }
}

extension EditOperation {
  public var unwrappedForInspection: EditOperation {
    if case .named(_, let operation) = self { return operation.unwrappedForInspection }
    return self
  }
  public var containsVolume: Bool {
    switch self {
    case .volume: return true
    case .batch(let operations): return operations.contains { $0.containsVolume }
    case .named(_, let op): return op.containsVolume
    default: return false
    }
  }
}

/// A gesture owns a frozen starting project. Repeated previews never modify
/// the real Editor or its undo/redo history; apply operation once on release.
public struct VolumeEditPreview: Sendable {
  public let baseline: Project, selection: Set<UUID>
  public private(set) var operation: EditOperation
  public init(project: Project, selection: Set<UUID>) {
    baseline = project
    self.selection = selection
    operation = .volume(selection, byDB: 0)
  }
  public mutating func preview(delta: Double) throws -> Project {
    operation = .volume(selection, byDB: delta)
    return try render()
  }
  public mutating func preview(value: Double) throws -> Project {
    guard value.isFinite else { throw EditError.invalid("Volume must be finite") }
    let seq = try Editor.current(baseline)
    operation = .batch(AudioVolume.targets(in: seq, selection: selection).map {
      .volume([$0.0], byDB: AudioVolume.clamp(value) - $0.1)
    })
    return try render()
  }
  private func render() throws -> Project {
    var editor = try Editor(baseline)
    try editor.apply(operation)
    return editor.project
  }
}

// Decision 11a: audio-affecting kit operations also refresh skim audio on commit.
// Volume receipts continue using the existing containsVolume predicate.
extension EditOperation {
  public var affectsAudio: Bool {
    switch self {
    case .named(_, let op): return op.affectsAudio
    case .batch(let ops): return ops.contains { $0.affectsAudio }
    case .setFade(_, let media, _, _): return media == .audio
    case .setSpeed, .hold, .setHoldLength, .resetSpeed, .setPreservePitch, .addTransitions, .setTransition, .removeTransitions, .setVolumeValue, .setVolumeKey,
      .removeVolumeKey, .moveVolumeKey, .clearVolumeKeys, .setDucking, .volume, .audioTracks, .detachAudio: return true
    default: return false
    }
  }
}

public extension EditOperation {
  var historyless: Bool {
    switch self {
    case .named(_, let op): return op.historyless
    case .batch(let ops): return ops.allSatisfy(\.historyless)
    case .transcript, .removeTranscript, .verifyTranscriptMedia, .inputProfiles, .proxy,
      .proxyCancelled, .proxyFailure, .viewerMedia, .proxySize, .kitNotes: return true
    default: return false
    }
  }
}

private extension EditOperation {
  var retimeIDs: Set<UUID>? {
    switch self {
    case .setSpeed(let ids, _), .resetSpeed(let ids), .setPreservePitch(let ids, _): return ids
    case .hold(let id, _), .setHoldLength(let id, _, _): return [id]
    default: return nil
    }
  }
}
