import Foundation

public struct FCPXMLExport: Sendable {
  public let data: Data, notCarried: [String]
  public var notes: [String] = []
  public var report: String {
    "Original media is referenced by absolute path. Mount the same drive (including the WD drive) before importing into Final Cut or Resolve.\n"
      + (notCarried.isEmpty ? "Not carried: none." : "Not carried: " + notCarried.joined(separator: "; "))
      + (notes.isEmpty ? "" : "\n" + notes.joined(separator: "\n"))
  }
}
public struct XMLTimingRow: Equatable, Sendable {
  public var container: String, name: String, kind: String, offset: Time, start: Time, duration: Time,
    lane: Int, enabled: Bool, components: String?, volumeDB: Double?, role: String?, channels: [XMLAudioChannel]
}
public struct XMLAudioChannel: Equatable, Sendable {
  public var source: String, enabled: Bool, role: String
}
public enum FCPXML {
  public static var dtd: URL {
    URL(fileURLWithPath: ProcessInfo.processInfo.environment["EDITBETTER_FCPXML_DTD"]
      ?? "/Applications/Final Cut Pro Creator Studio.app/Contents/Frameworks/Interchange.framework/Versions/A/Resources/FCPXMLv1_14.dtd")
  }
  public static func seconds(_ time: Time) -> String { "\(time.value)/\(time.timescale)s" }
  public static func time(_ raw: String) throws -> Time {
    guard raw.hasSuffix("s") else { throw EditError.invalid("Invalid FCPXML time: \(raw)") }
    let parts = raw.dropLast().split(separator: "/")
    guard let n = parts.first.flatMap({ Int64($0) }), parts.count <= 2,
      let d = parts.count == 2 ? Int32(parts[1]) : 1 else { throw EditError.invalid("Invalid FCPXML rational: \(raw)") }
    return try Time(n, d)
  }
  private static func element(_ name: String, _ attributes: [String: String] = [:]) -> XMLElement {
    let node = XMLElement(name: name)
    for key in attributes.keys.sorted() { node.addAttribute(XMLNode.attribute(withName: key, stringValue: attributes[key]!) as! XMLNode) }
    return node
  }
  private static func assetID(_ id: UUID) -> String { "a" + id.uuidString.replacingOccurrences(of: "-", with: "") }
  private static func mediaID(_ id: UUID) -> String { "m" + id.uuidString.replacingOccurrences(of: "-", with: "") }
  private static func component(_ clip: AssetClip) -> String {
    switch clip.components { case .videoOnly: return "video"; case .audioOnly: return "audio"; case .videoAndAudio: return "all" }
  }
  private static func channels(_ clip: AssetClip, asset: Asset, project: Project) -> [XMLAudioChannel] {
    var channel = 1
    return asset.audioTracks.sorted { $0.index < $1.index }.map { track in
      let numbers = (channel..<(channel + track.channelCount)).map(String.init).joined(separator: ",")
      channel += track.channelCount
      return XMLAudioChannel(source: numbers, enabled: clip.enabledAudioTracks.contains(track.index),
        role: (clip.effectiveRole(in: project) ?? asset.role).rawValue)
    }
  }
  public static func export(_ project: Project) throws -> FCPXMLExport {
    try project.validate()
    let root = element("fcpxml", ["version": "1.14"]), resources = element("resources")
    root.addChild(resources)
    resources.addChild(element("format", ["id": "f1", "frameDuration": seconds(try project.settings.frameRate.frame),
      "width": String(project.settings.width), "height": String(project.settings.height), "fieldOrder": "progressive",
      "paspH": "1", "paspV": "1", "colorSpace": "1-1-1 (Rec. 709)"]))
    var notes: [String] = []
    var formats: [String: String] = [:], assetFormats: [UUID: String] = [:]
    let used = ProxyUsage.assets(project.root)
    for asset in project.assets where used.contains(asset.id) {
      let video = asset.kind != .audioOnly
      var attrs = ["id": assetID(asset.id), "name": URL(fileURLWithPath: asset.path).lastPathComponent,
        "start": seconds(try asset.startTimecode?.time ?? .zero), "duration": seconds(asset.duration), "hasVideo": video ? "1" : "0",
        "hasAudio": asset.audioTracks.isEmpty ? "0" : "1"]
      if video {
        let rate = asset.frameRate ?? project.settings.frameRate
        let width = asset.width > 0 ? asset.width : project.settings.width
        let height = asset.height > 0 ? asset.height : project.settings.height
        let key = "\(width)/\(height)/\(rate.numerator)/\(rate.denominator)"
        let id: String
        if let existing = formats[key] { id = existing }
        else {
          id = "f\(formats.count + 2)"; formats[key] = id
          resources.addChild(element("format", ["id": id, "frameDuration": seconds(try rate.frame),
            "width": String(width), "height": String(height), "fieldOrder": "progressive", "paspH": "1", "paspV": "1", "colorSpace": "1-1-1 (Rec. 709)"]))
        }
        attrs["format"] = id; attrs["videoSources"] = "1"; assetFormats[asset.id] = id
        if asset.kind != .stillImage && asset.frameRate == nil { notes.append("Source format rate unknown for \(asset.path); project rate used. Reinspect when online.") }
      }
      if asset.kind != .stillImage, asset.timecodeInspected != true, asset.startTimecode == nil {
        notes.append("Timecode origin not inspected for \(asset.path); zero used. Reinspect when online.")
      }
      if !asset.audioTracks.isEmpty {
        attrs["audioSources"] = String(asset.audioTracks.count)
        let widths = Set(asset.audioTracks.map(\.channelCount))
        if widths.count == 1, let width = widths.first { attrs["audioChannels"] = String(width) }
        else {
          // Apple defines this scalar PER source. There is no truthful scalar
          // for mixed widths; the original supplies its native source layout.
          notes.append("Mixed source channel widths for \(URL(fileURLWithPath: asset.path).lastPathComponent) are read from its original media; keep that media online.")
        }
        let rates = Set(asset.audioTracks.map(\.sampleRate))
        if rates.count == 1, let rate = rates.first, rate > 0, rate.isFinite {
          attrs["audioRate"] = String(Int(rate.rounded()))
        }
      }
      let resource = element("asset", attrs)
      resource.addChild(element("media-rep", ["kind": "original-media", "src": URL(fileURLWithPath: asset.path).absoluteString]))
      resources.addChild(resource)
    }
    var notCarried = Set<String>(), emitted = Set<UUID>()
    if project.captions != nil { notCarried.insert("captions") }
    if !project.notes.isEmpty { notCarried.insert("notes") }
    func sequence(_ source: Sequence, name: String? = nil) throws -> XMLElement {
      if !source.transitions.isEmpty { notCarried.insert("transitions in \(name ?? project.name)") }
      let node = element("sequence", ["format": "f1", "duration": seconds(try source.duration),
        "tcStart": "0/1s", "tcFormat": "NDF", "audioLayout": "stereo", "audioRate": "48k"])
      let spine = element("spine"); node.addChild(spine)
      var offset = Time.zero
      for item in source.items { spine.addChild(try clip(item, offset: offset, lane: 0)); offset = try offset + item.duration }
      return node
    }
    func clip(_ item: TimelineItem, offset: Time, lane: Int) throws -> XMLElement {
      if item.retime != nil, !notes.contains("speed not carried to Final Cut XML") { notes.append("speed not carried to Final Cut XML") }
      if item.audioFades != nil || item.videoFades != nil { notCarried.insert("fades on \(item.name)") }
      if case .asset(let c) = item.content, c.volumeKeys != nil { notCarried.insert("volume keys on \(item.name)") }
      if !item.effects.isEmpty { notCarried.insert("effects, keyers and masks on \(item.name)") }
      if item.effects.contains(where: { FaceEdits.isFaceKind($0.payload) || ($0.masks?.masks.contains { if case .face = $0.shape { return true };return false } ?? false) }) { notCarried.insert("face fixes, blemish fixes, skin smoothing and Match Color on \(item.name)") }
      if item.transform != Transform() { notCarried.insert("transform/crop/opacity on \(item.name)") }
      if !item.moves.isEmpty { notCarried.insert("move rows on \(item.name)") }
      if !item.animation.isEmpty { notCarried.insert("transform/crop/opacity keyframes on \(item.name)") }
      if item.frame != nil { notCarried.insert("picture frame (border/shadow) on \(item.name)") }
      var attrs = ["name": item.name, "offset": seconds(offset), "duration": seconds(item.duration),
        "enabled": item.enabled ? "1" : "0"]
      if lane != 0 { attrs["lane"] = String(lane) }
      let node: XMLElement, localStart: Time
      switch item.content {
      case .asset(let content):
        guard let asset = project.assets.first(where: { $0.id == content.assetID }) else { throw EditError.invalid("Missing XML asset") }
        if asset.buildMarks != nil {
          let warning = "\(item.name) (\(item.id)): these overlays will play as plain clips in Final Cut."
          if !notes.contains(warning) { notes.append(warning) }
          if item.duration > asset.duration {
            // A full-span wrapper preserves lane and downstream offsets. Each
            // anchor stays on the piece containing its original timeline time.
            let cut = try project.settings.frameRate.floor(asset.duration)
            let lost = try item.duration - cut
            notes.append("Clamped \(item.name) (\(item.id)): lost \(seconds(lost)) (\(lost.cmTime.seconds) seconds) of plain movie; replaced with a gap.")
            attrs["start"] = "0/1s"
            let wrapper = element("clip", attrs), spine = element("spine")
            var plain = item
            plain.duration = cut
            plain.connected = item.connected.filter { $0.anchor < cut }
            spine.addChild(try clip(plain, offset: .zero, lane: 0))
            let gap = element("gap", ["name": item.name + " — clamped remainder",
              "offset": seconds(cut), "start": "0/1s", "duration": seconds(lost),
              "enabled": item.enabled ? "1" : "0"])
            for child in item.connected where child.anchor >= cut {
              gap.addChild(try clip(child.item, offset: child.anchor - cut, lane: child.lane))
            }
            spine.addChild(gap); wrapper.addChild(spine)
            return wrapper
          }
        }
        localStart = try (asset.startTimecode?.time ?? .zero) + (asset.buildMarks == nil ? content.sourceIn : .zero)
        attrs["start"] = seconds(localStart); attrs["ref"] = assetID(asset.id)
        if let sourceFormat = assetFormats[asset.id] { attrs["format"] = sourceFormat }
        attrs["srcEnable"] = component(content); attrs["audioRole"] = (content.effectiveRole(in: project) ?? asset.role).rawValue
        node = element("asset-clip", attrs)
        if content.volumeDB != 0 { node.addChild(element("adjust-volume", ["amount": "\(content.volumeDB)dB"])) }
        for child in item.connected { node.addChild(try clip(child.item, offset: try localStart + child.anchor, lane: child.lane)) }
        // All SOURCE tracks are explicit, including every muted track. Component
        // selection never changes in response to track muting.
        for channel in channels(content, asset: asset, project: project) {
          node.addChild(element("audio-channel-source", ["srcCh": channel.source, "role": channel.role, "enabled": channel.enabled ? "1" : "0"]))
        }
      case .compound(let source), .storyline(let source):
        localStart = item.sequenceIn
        let id = mediaID(item.id)
        if emitted.insert(item.id).inserted {
          let media = element("media", ["id": id, "name": item.name])
          media.addChild(try sequence(source, name: item.name)); resources.addChild(media)
        }
        attrs["start"] = seconds(localStart); attrs["ref"] = id
        node = element("ref-clip", attrs)
        for child in item.connected { node.addChild(try clip(child.item, offset: try localStart + child.anchor, lane: child.lane)) }
      case .title:
        notCarried.insert("title \(item.name)")
        localStart = .zero; attrs["start"] = "0/1s"
        if lane == 0 { node = element("gap", attrs) }
        else { node = element("clip", attrs); node.addChild(element("gap", ["name":item.name,"start":"0/1s","duration":seconds(item.duration)])) }
        for child in item.connected { node.addChild(try clip(child.item, offset: child.anchor, lane: child.lane)) }
      case .gap:
        localStart = .zero; attrs["start"] = "0/1s"
        if lane == 0 { node = element("gap", attrs) }
        else {
          // gap is not an anchor_item in the DTD; an anchored clip containing
          // a gap represents the same transparent, silent connected duration.
          node = element("clip", attrs)
          node.addChild(element("gap", ["name": item.name, "start": "0/1s", "duration": seconds(item.duration)]))
        }
        for child in item.connected { node.addChild(try clip(child.item, offset: child.anchor, lane: child.lane)) }
      }
      return node
    }
    let library = element("library", ["colorProcessing": "standard"]), event = element("event", ["name": "Edit Better"])
    let projectNode = element("project", ["name": project.name, "uid": project.id.uuidString])
    projectNode.addChild(try sequence(project.root)); event.addChild(projectNode); library.addChild(event); root.addChild(library)
    let document = XMLDocument(rootElement: root); document.version = "1.0"; document.characterEncoding = "UTF-8"
    return FCPXMLExport(data: document.xmlData(options: [.nodePrettyPrint]), notCarried: notCarried.sorted(), notes: notes)
  }
  public static func writeInspectingSources(_ project: Project, to url: URL) async throws -> FCPXMLExport {
    let (inspected, notes) = await SourceTimecodeReader.hydrate(project)
    var result = try write(inspected, to: url)
    result.notes += notes
    return result
  }
  public static func write(_ project: Project, to url: URL) throws -> FCPXMLExport {
    let lease = MediaProtection.shared.pin(project.assets.map { URL(fileURLWithPath: $0.path) }); defer { lease.release() }
    let output = try export(project)
    try MediaProtection.shared.withExclusion {
      try MediaProtection.shared.validate([url])
      try output.data.write(to: url, options: .atomic)
    }
    return output
  }
  public static func validate(_ data: Data, in folder: URL) throws -> String? {
    guard FileManager.default.fileExists(atPath: dtd.path) else { return "FCPXML DTD absent: \(dtd.path)" }
    let file = folder.appendingPathComponent("validation-\(UUID()).fcpxml")
    try data.write(to: file); defer { try? FileManager.default.removeItem(at: file) }
    let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/xmllint")
    process.arguments = ["--noout", "--nonet", "--dtdvalid", dtd.absoluteString, file.path]
    let pipe = Pipe(); process.standardError = pipe; process.standardOutput = pipe
    try process.run()
    let result = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw EditError.invalid("FCPXML DTD rejected output: " + String(decoding: result, as: UTF8.self)) }
    return nil
  }
  public static func parseTiming(_ data: Data) throws -> [XMLTimingRow] {
    let doc = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
    var origins: [String: Time] = [:]
    for node in try doc.nodes(forXPath: "/fcpxml/resources/asset") {
      if let asset = node as? XMLElement, let id = asset.attribute(forName: "id")?.stringValue {
        origins[id] = try time(asset.attribute(forName: "start")?.stringValue ?? "0s")
      }
    }
    var rows: [XMLTimingRow] = []
    func walk(_ node: XMLElement, container: String, parentOrigin: Time = .zero) throws {
      let kind = node.name ?? ""
      func attr(_ key: String, _ fallback: String = "") -> String { node.attribute(forName: key)?.stringValue ?? fallback }
      var next = container
      var nextOrigin = parentOrigin
      if kind == "media" { next = attr("id") }
      if ["asset-clip", "ref-clip", "gap", "clip"].contains(kind) {
        let channelNodes = node.elements(forName: "audio-channel-source")
        let volume = node.elements(forName: "adjust-volume").first?.attribute(forName: "amount")?.stringValue
        let origin = kind == "asset-clip" ? (origins[attr("ref")] ?? .zero) : .zero
        rows.append(try XMLTimingRow(container: container, name: attr("name"), kind: kind,
          offset: time(attr("offset", "0s")) - parentOrigin, start: time(attr("start", "0s")) - origin, duration: time(attr("duration")),
          lane: Int(attr("lane", "0")) ?? 0, enabled: attr("enabled", "1") == "1",
          components: node.attribute(forName: "srcEnable")?.stringValue,
          volumeDB: volume.flatMap { Double($0.replacingOccurrences(of: "dB", with: "")) },
          role: node.attribute(forName: "audioRole")?.stringValue,
          channels: channelNodes.map { XMLAudioChannel(source: $0.attribute(forName: "srcCh")!.stringValue!,
            enabled: $0.attribute(forName: "enabled")?.stringValue != "0", role: $0.attribute(forName: "role")!.stringValue!) }))
        next = container + "/" + attr("name"); nextOrigin = origin
      }
      for child in node.children ?? [] { if let element = child as? XMLElement { try walk(element, container: next, parentOrigin: nextOrigin) } }
    }
    if let root = doc.rootElement() { try walk(root, container: "project") }
    return rows
  }
}
