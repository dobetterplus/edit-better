import Foundation

public struct ClipboardConnection: Codable, Sendable {
  public var item: TimelineItem, offset: Time, lane: Int
}
public struct ClipClipboard: Codable, Sendable {
  public static let pasteboardType = "com.dobetter.editbetter.clips"
  public var revision = 1
  public var primary: [TimelineItem], connected: [ClipboardConnection], assets: [Asset]
  public var wordFixes: [WordFix] = []
  public var captionBreaks: [CaptionBreak] = []
  public var transitions: [Transition]?
  public var looks: [Look] = []
  public var bookmarks: [UUID: Data]?
  /// WO-02a LUT-P201: the copying package, registered as a LUT source before paste.
  public var sourcePackage: String?
  /// WO-05 R1-02: the copying project's canvas. Absent = an older clipboard (it carries no motion),
  /// so paste does not remap it.
  public var sourceSettings: Settings?
  public var summary: String { "\(primary.count + connected.count) Edit Better clips" }
  public init(primary: [TimelineItem], connected: [ClipboardConnection], assets: [Asset], looks: [Look], bookmarks: [UUID: Data]? = nil, sourcePackage: String? = nil, sourceSettings: Settings? = nil, transitions: [Transition]? = nil, wordFixes: [WordFix] = [], captionBreaks: [CaptionBreak] = []) {
    self.wordFixes = wordFixes; self.captionBreaks = captionBreaks
    self.transitions=transitions
    self.primary=primary; self.connected=connected; self.assets=assets; self.looks=looks; self.bookmarks=bookmarks; self.sourcePackage=sourcePackage; self.sourceSettings=sourceSettings
  }
  private enum CodingKeys: String, CodingKey { case revision,primary,connected,assets,looks,bookmarks,sourcePackage,sourceSettings,transitions,wordFixes,captionBreaks }
  public init(from decoder: Decoder) throws {
    let c=try decoder.container(keyedBy:CodingKeys.self)
    revision=try c.decodeIfPresent(Int.self,forKey:.revision) ?? 1
    primary=try c.decode([TimelineItem].self,forKey:.primary)
    connected=try c.decode([ClipboardConnection].self,forKey:.connected)
    assets=try c.decode([Asset].self,forKey:.assets)
    looks=try c.decodeIfPresent([Look].self,forKey:.looks) ?? []
    bookmarks=try c.decodeIfPresent([UUID:Data].self,forKey:.bookmarks)
    sourcePackage=try c.decodeIfPresent(String.self,forKey:.sourcePackage)
    sourceSettings=try c.decodeIfPresent(Settings.self,forKey:.sourceSettings)
    wordFixes = try c.decodeIfPresent([WordFix].self, forKey: .wordFixes) ?? []
    captionBreaks = try c.decodeIfPresent([CaptionBreak].self, forKey: .captionBreaks) ?? []
    transitions=try c.decodeIfPresent([Transition].self,forKey:.transitions)
  }
  public static func copy(project: Project, selection: Set<UUID>, package: URL? = nil) throws -> Self {
    let sequence = try Editor.current(project)
    let primary = sequence.items.filter { selection.contains($0.id) }
    var children: [ClipboardConnection] = [], times: [Time] = []
    for (i, item) in sequence.items.enumerated() {
      let start = try sequence.start(of: i)
      if selection.contains(item.id) { times.append(start) }
      else {
        for connection in item.connected where selection.contains(connection.id) {
          let at = try start + connection.anchor
          times.append(at)
          children.append(ClipboardConnection(item: connection.item, offset: at, lane: connection.lane))
        }
      }
    }
    guard !primary.isEmpty || !children.isEmpty else { throw EditError.invalid("Select a timeline clip first") }
    let first = times.min() ?? .zero
    for i in children.indices { children[i].offset = try children[i].offset - first }
    let used = ProxyUsage.assets(Sequence(items: primary + children.map(\.item)))
    var bookmarks: [UUID: Data] = [:]
    if let package {
      for id in used {
        let url = ProjectStore.bookmarkURL(id, package: package)
        if FileManager.default.fileExists(atPath: url.path) { bookmarks[id] = try Data(contentsOf: url) }
      }
    }
    let copied = primary + children.map(\.item)
    let referenced = Self.lookIDs(in: copied)
    let carried = TransitionRules.internalTransitions(sequence.transitions, items: primary)
    return Self(primary: primary, connected: children, assets: project.assets.filter { used.contains($0.id) }, looks: project.looks.filter { referenced.contains($0.id) }, bookmarks: bookmarks,
      sourcePackage: package?.path, sourceSettings: project.settings, transitions: carried.isEmpty ? nil : carried, wordFixes: project.wordFixes.filter { used.contains($0.assetID) }, captionBreaks: project.captionBreaks.filter { used.contains($0.assetID) })
  }
  private static func lookIDs(in items: [TimelineItem]) -> Set<UUID> {
    var ids = Set<UUID>()
    func visit(_ item: TimelineItem) {
      for effect in item.effects { if case .look(let id) = effect.payload { ids.insert(id) } }
      switch item.content { case .compound(let s), .storyline(let s): s.items.forEach(visit); default: break }
      item.connected.map(\.item).forEach(visit)
    }
    items.forEach(visit); return ids
  }
  private static func fresh(_ source: TimelineItem, assetMap: [UUID: UUID]) -> TimelineItem {
    remapAssets(IdentityRemap.fresh(source).0, assetMap: assetMap)
  }
  private static func remapAssets(_ source: TimelineItem, assetMap: [UUID: UUID]) -> TimelineItem {
    var item = source
    switch item.content {
    case .asset(var c): c.assetID = assetMap[c.assetID] ?? c.assetID; item.content = .asset(c)
    case .compound(var s): s.items = s.items.map { remapAssets($0,assetMap:assetMap) }; item.content = .compound(s)
    case .storyline(var s): s.items = s.items.map { remapAssets($0,assetMap:assetMap) }; item.content = .storyline(s)
    case .title: break
    case .gap: break
    }
    for i in item.connected.indices { item.connected[i].item = remapAssets(item.connected[i].item,assetMap:assetMap) }
    return item
  }
  public func paste(into project: Project, at time: Time, asConnected: Bool = false) throws -> EditOperation {
    try pasteReporting(into: project, at: time, asConnected: asConnected).operation
  }
  public func pasteReporting(into project: Project, at time: Time, asConnected: Bool = false) throws -> ClipboardPasteResult {
    var skipped = 0
    let operation = try pasteBuild(into: project, at: time, asConnected: asConnected, skipped: &skipped)
    return ClipboardPasteResult(operation: operation, skippedCorrections: skipped)
  }
  private func pasteBuild(into project: Project, at time: Time, asConnected: Bool, skipped: inout Int) throws -> EditOperation {
    guard revision == 1, !primary.isEmpty || !connected.isEmpty else { throw EditError.invalid("Unsupported or empty clipboard") }
    var added: [Asset] = [], mapping: [UUID: UUID] = [:], offlineUpdates: [EditOperation] = []
    for record in assets {
      if var existing = project.assets.first(where: { $0.id == record.id }), existing.identity == record.identity, existing.buildMarks == record.buildMarks {
        if !record.transcripts.isEmpty || !existing.transcripts.isEmpty {
          offlineUpdates.append(.verifyTranscriptMedia(assetID: existing.id, identity: existing.identity, keys: []))
        }
        if !FileManager.default.fileExists(atPath: existing.path), existing.status == .online {
          existing.status = .offline; offlineUpdates.append(.relinkAsset(existing))
        }
        continue
      }
      var asset = record
      asset.verifiedMedia = MediaVerification()
      if project.assets.contains(where: { $0.id == record.id }) { asset.id = UUID(); mapping[record.id] = asset.id }
      if !FileManager.default.fileExists(atPath: asset.path) { asset.status = .offline }
      added.append(asset)
    }
    var imported: [Look] = [], lookMap: [UUID: UUID] = [:]
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
    for source in looks {
      if let existing = project.looks.first(where: { $0.id == source.id }), try encoder.encode(existing) == encoder.encode(source) { continue }
      var look = source
      if project.looks.contains(where: { $0.id == source.id || $0.name == source.name }) || imported.contains(where: { $0.id == source.id || $0.name == source.name }) {
        look.id = UUID(); look.name += " (pasted)"; lookMap[source.id] = look.id
      }
      imported.append(look)
    }
    func remap(_ source: TimelineItem) -> TimelineItem {
      var item = source
      item.effects = item.effects.map { e in var e=e; if case .look(let id) = e.payload, let new=lookMap[id] { e.payload = .look(new) }; return e }
      switch item.content { case .compound(var s): s.items=s.items.map(remap); item.content = .compound(s); case .storyline(var s): s.items=s.items.map(remap); item.content = .storyline(s); default: break }
      for i in item.connected.indices { item.connected[i].item=remap(item.connected[i].item) }
      return item
    }
    var operations: [EditOperation] = (added.isEmpty ? [] : [.addAssets(added)]) + offlineUpdates + (imported.isEmpty ? [] : [.addLooks(imported)])
    for record in assets {
      let targetID = mapping[record.id] ?? record.id
      if let existing = project.assets.first(where: { $0.id == targetID && $0.identity == record.identity }) {
        for transcript in record.transcripts where !existing.transcripts.contains(where: { $0.key == transcript.key }) {
          operations.append(.transcript(assetID: targetID, transcript))
        }
      }
    }
    var merged = project.wordFixes
    var touched: [UUID: Set<[Int]>] = [:]
    for var fix in wordFixes {
      fix.assetID = mapping[fix.assetID] ?? fix.assetID
      if merged.contains(where: { $0.assetID == fix.assetID && $0.tracks == fix.tracks && $0.media == fix.media && $0.start < fix.end && fix.start < $0.end }) { skipped += 1; continue }
      merged.append(fix); touched[fix.assetID, default: []].insert(fix.tracks)
    }
    for (id, selections) in touched {
      for tracks in selections { operations.append(.wordFixes(assetID: id, tracks: tracks, merged.filter { $0.assetID == id && $0.tracks == tracks })) }
    }
    var breaks = project.captionBreaks
    for var value in captionBreaks {
      value.assetID = mapping[value.assetID] ?? value.assetID
      if breaks.contains(where: { $0.assetID == value.assetID && $0.tracks == value.tracks && $0.media == value.media && $0.at == value.at }) { skipped += 1; continue }
      breaks.append(value); operations.append(.captionBreak(value, value.mode))
    }
    // WO-05 MM-07b exactly once against the FINAL canvas (R2-01), with timing on the FINAL rate
    // (R3-01): (1) pick the adoption asset the insert path would pick: the first pasted item, in
    // paste order, that has one; (2) compute the final settings with `adopt` on a scratch copy of the
    // project as it stands just before the adoption; (3) remap every incoming item ONCE from
    // `sourceSettings` to them and align its ORIGINAL times to the final rate; (4) emit
    // `.adoptFormat` after `.addAssets` and before the first insert, so the later per-insert
    // adoption finds `.adopted` and does nothing. The whole paste stays one undo step.
    var staged = project
    if !operations.isEmpty { var stage = try Editor(project); try stage.apply(.batch(operations)); staged = stage.project }
    var landing: [TimelineItem] = []
    for source in primary {
      if asConnected { var bare = source; bare.connected = []; landing.append(bare); landing += source.connected.map(\.item) }
      else { landing.append(source) }
    }
    landing += connected.map(\.item)
    let adoption = landing.lazy.compactMap { ProjectFormat.videoAsset(in: Self.fresh($0, assetMap: mapping), project: staged) }.first
    let finalSettings = try adoption.map { try ProjectFormat.settings(afterAdopting: $0, in: staged) } ?? staged.settings
    if let adoption { operations.append(.adoptFormat(adoption)) }
    var identityMap: [UUID:UUID] = [:]
    func prepared(_ source: TimelineItem) throws -> TimelineItem {
      var item = remap(source)
      if let sourceSettings { MotionModel.remapSpatial(&item, from: sourceSettings, to: finalSettings, assets: assets) }
      let (fresh, map) = IdentityRemap.fresh(item)
      identityMap.merge(map) { _, new in new }
      return try ProjectFormat.align(Self.remapAssets(fresh, assetMap: mapping), to: finalSettings.frameRate)
    }
    let rate = finalSettings.frameRate
    var cursor = try rate.floor(time)
    for source in primary {
      var item = try prepared(source)
      let children = item.connected
      if asConnected { item.connected = [] }
      operations.append(asConnected ? .connect(item, at: cursor, lane: 1) : .insert(item, at: cursor))
      if asConnected {
        // Connections attach to the destination storyline, rather than illegally
        // nesting connected items inside a newly connected parent.
        for child in children {
          operations.append(.connect(child.item, at: try cursor + child.anchor, lane: child.lane))
        }
      }
      cursor = try cursor + item.duration
    }
    for child in connected {
      let item = try prepared(child.item)
      operations.append(.connect(item, at: try rate.floor(time + child.offset), lane: child.lane))
    }
    if asConnected, let transitions, !transitions.isEmpty { operations.append(.kitNotes(["Transition removed: connected clips cannot carry a main storyline transition."])) }
    if !asConnected, let transitions {
      let carried = try ProjectFormat.alignTransitions(IdentityRemap.transitions(transitions, through: identityMap), to: finalSettings.frameRate)
      if !carried.isEmpty { operations.append(.addTransitions(carried.map { TransitionPlacement(sequencePath: project.timelineHistory, transition: $0) })) }
    }
    let batch = EditOperation.batch(operations)
    var trial = try Editor(project); try trial.apply(batch)
    return batch
  }
  /// WO-02a LUT-P201 merge hook: every Custom LUT digest the copied items reference
  /// (compound/storyline children and connected items included).
  public var lutDigests: [String] {
    LUTUsage.digests(items: primary + connected.map(\.item), looks: looks)
  }
  /// Installs the referenced LUT bytes into the destination package BEFORE the single
  /// paste commit (source package, library Media/LUTs, then catalogue, by digest).
  /// Returns the digests that could not be found: those clips keep their reference and
  /// get the missing badge / export refusal, never silently dropped.
  @discardableResult public func installLUTs(into package: URL) -> [String] {
    if let sourcePackage { LUTStore.registerSourcePackage(URL(fileURLWithPath: sourcePackage)) }
    return lutDigests.filter { digest in
      do { return try !LUTStore.resolveAndInstall(digest: digest, into: package) } catch {
        print("Paste: Custom LUT \(digest) unavailable: \(error)")
        return true
      }
    }
  }
  /// Sidecars belong to the asset record, including offline assets. A future
  /// cross-document caller can supply these to the durable save path; ID
  /// collisions follow the same remapping as the paste operation.
  public func sidecars(afterPasteInto previous: Project, resulting: Project) -> [UUID: Data] {
    var result: [UUID: Data] = [:]
    var added = resulting.assets.filter { candidate in !previous.assets.contains { $0.id == candidate.id } }
    for asset in assets {
      guard let bytes = bookmarks?[asset.id] else { continue }
      if previous.assets.contains(where: { $0.id == asset.id && $0.identity == asset.identity && $0.buildMarks == asset.buildMarks }) { continue }
      if let index = added.firstIndex(where: { $0.identity == asset.identity && $0.path == asset.path && $0.buildMarks == asset.buildMarks }) {
        result[added.remove(at: index).id] = bytes
      }
    }
    return result
  }
}

public struct ClipboardPasteResult: Sendable {
  public let operation: EditOperation
  public let skippedCorrections: Int
}
