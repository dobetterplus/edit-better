import AppKit
import EditBetterCore

/// WO-09 L4b: the Match Color (`.matchColor`) editor (IN-03). Reference thumbnail + label, Choose Reference, the Region
/// popup (Whole frame / Faces only: re-measures THIS entry, never adds one), Light / Color / Mix, Re-match and the
/// "the grade changed" badge. Every request is one `ColorPlanIntent` through `FaceColorMenu.send`; nothing here builds an
/// edit. AppKit display-cycle overrides (`layout`, `isFlipped`) have NO side effects.
@MainActor final class MatchColorEditorView: NSView {
  weak var workspace: Workspace?
  weak var host: (any FaceColorHost)?
  private static var defaults: MatchColorParams {
    MatchColorParams(reference: MatchReference(), source: MatchStats(mean: [0, 0, 0], sd: [0, 0, 0], count: 1), target: MatchStats(mean: [0, 0, 0], sd: [0, 0, 0], count: 1), measuredAt: .zero, upstreamDigest: "")
  }
  let thumbnail = NSImageView(frame: .zero)
  let label = NSTextField(labelWithString: "")
  let chooseReference = NSButton(title: "Choose Reference", target: nil, action: nil)
  let region = NSPopUpButton(frame: .zero, pullsDown: false)
  private let regionLabel = NSTextField(labelWithString: "Region")
  let params = FaceParamPanel(rows: [
    .init(title: "Light", path: "light", range: FaceValidation.percentage, defaultValue: MatchColorEditorView.defaults.light),
    .init(title: "Color", path: "color", range: FaceValidation.percentage, defaultValue: MatchColorEditorView.defaults.color),
    .init(title: "Mix", path: "mix", range: FaceValidation.percentage, defaultValue: MatchColorEditorView.defaults.mix)])
  let rematch = NSButton(title: "Re-match", target: nil, action: nil)
  let badge = NSTextField(wrappingLabelWithString: "")
  static let tooltip = "Match Color sits above your LUT, like your other colour tools"
  private(set) var effect: Effect?
  private var items: [TimelineItem] = []
  private var shownRegion: MatchRegion = .frame
  var contentHeight: CGFloat { 52 + 26 + params.contentHeight + 26 + (badge.stringValue.isEmpty ? 0 : 30) }
  override var isFlipped: Bool { true }
  override init(frame: NSRect) {
    super.init(frame: frame)
    thumbnail.imageScaling = .scaleProportionallyUpOrDown
    InspectorStyle.label(label); InspectorStyle.label(regionLabel); InspectorStyle.label(badge); badge.textColor = .systemYellow
    region.addItems(withTitles: ["Whole frame", "Faces only"]); region.target = self; region.action = #selector(regionChosen)
    for b in [chooseReference, rematch] { b.bezelStyle = .inline; b.controlSize = .small }
    for button in [chooseReference,rematch,region] { styleInspectorAction(button) }
    chooseReference.target = self; chooseReference.action = #selector(chooseReferenceClicked)
    rematch.target = self; rematch.action = #selector(rematchClicked)
    toolTip = Self.tooltip
    for v in [thumbnail, label, chooseReference, regionLabel, region, params, rematch, badge] as [NSView] { addSubview(v) }
  }
  required init?(coder: NSCoder) { fatalError("Programmatic match editor") }
  private var stored: MatchColorParams? { if case .matchColor(let p)? = effect?.payload { return p }; return nil }
  /// The selected pieces carrying this entry (its shared id).
  private var targetIDs: Set<UUID> { Set(items.filter { item in item.effects.contains { $0.id == effect?.id } }.map(\.id)) }

  func refresh(effect: Effect, items: [TimelineItem]) {
    self.effect = effect; self.items = items
    params.workspace = workspace; params.refresh(effect: effect, items: items)
    let writable = workspace?.mutationsAllowed == true
    guard let p = stored, let project = host?.faceProject else { return }
    label.stringValue = Self.label(p.reference, project: project)
    thumbnail.image = Self.thumbnail(p.reference, project: project, previews: workspace?.previews ?? [:]).map { NSImage(cgImage: $0, size: .zero) }
    shownRegion = p.region; region.selectItem(at: p.region == .face ? 1 : 0)
    for c in [chooseReference, rematch] as [NSControl] { c.isEnabled = writable }
    region.isEnabled = writable
    badge.stringValue = items.first.flatMap { FaceColorMenu.staleBadge(effectID: effect.id, item: $0, project: project) } ?? ""
    needsLayout = true
  }
  /// PL-L4B-11: "<clip name> at M:SS" (TIMELINE time of the reference in the current sequence, floored to the second);
  /// a reference outside this sequence, or a still, reads "<name> (not in this timeline)".
  static func label(_ reference: MatchReference, project: Project) -> String {
    let fallback = !reference.label.isEmpty ? reference.label : reference.stillPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Reference"
    guard let id = reference.itemID, let sequence = try? Editor.current(project), let item = TimelineAccess.item(id, in: sequence),
      let placement = MotionTime.placement(of: id, in: sequence), let time = L4BFault.on("match-label-content") ? reference.time : placement.timeline(at: reference.time) else {
      return "\(fallback) (not in this timeline)"
    }
    let seconds = max(0, Int(MotionTime.seconds(time).rounded(.down)))
    return "\(item.name) at \(seconds / 60):\(String(format: "%02d", seconds % 60))"
  }
  /// The filmstrip thumbnail of the reference item's media at the reference's content time (nil = label only).
  static func thumbnail(_ reference: MatchReference, project: Project, previews: [UUID: MediaPreview]) -> CGImage? {
    guard let id = reference.itemID, let sequence = try? Editor.current(project), let item = TimelineAccess.item(id, in: sequence),
      case .asset(let clip) = item.content else { return nil }
    return previews[clip.assetID]?.image(at: reference.time)
  }
  /// The measuring requests' time: the playhead when it is inside every target piece, else nil (each piece's own time).
  private func requestedTime(_ host: any FaceColorHost) -> Time? {
    guard let sequence = try? Editor.current(host.faceProject) else { return nil }
    let inside = targetIDs.allSatisfy { MotionTime.placement(of: $0, in: sequence)?.contains(host.facePlayhead) == true }
    return inside ? host.facePlayhead : nil
  }
  @objc func regionChosen() {
    guard let host, let effect, let p = stored else { return }
    let chosen: MatchRegion = region.indexOfSelectedItem == 1 ? .face : .frame
    guard chosen != shownRegion else { return }   // unchanged selection = no request
    let intent = ColorPlanIntent(kind: .matchColor(p.reference, chosen), items: targetIDs, effectID: L4BFault.on("match-region-nil") ? nil : effect.id, requestedTime: requestedTime(host), undoName: "Match Color Region")
    region.selectItem(at: shownRegion == .face ? 1 : 0)   // the stored value shows until the outcome lands
    FaceColorMenu.send(intent, label: "Match Color Region", host: host, measuring: true)
  }
  @objc func rematchClicked() {
    guard let host, let effect else { return }
    let intent = ColorPlanIntent(kind: .rematch, items: targetIDs, effectID: effect.id, requestedTime: requestedTime(host), undoName: "Re-match Color")
    FaceColorMenu.send(intent, label: "Re-match Color", host: host, measuring: true)
  }
  @objc func chooseReferenceClicked() {
    guard let host, let effect else { return }
    let mode = FacePickMode.reference(items: targetIDs, effect: effect.id)
    FaceColorMenu.armPick(mode, host: host) { [weak self] in self?.workspace?.faceArmedPick == mode }
  }
  override func layout() {
    super.layout()
    let w = bounds.width
    thumbnail.frame = NSRect(x: 21, y: 2, width: 80, height: 45)
    label.frame = NSRect(x: 107, y: 4, width: max(20, w - 113), height: 18)
    chooseReference.frame = NSRect(x: 107, y: 26, width: 130, height: 20)
    regionLabel.frame = NSRect(x: 21, y: 57, width: 60, height: 18)
    region.frame = NSRect(x: 85, y: 54, width: min(160, max(80, w - 91)), height: 22)
    params.frame = NSRect(x: 0, y: 78, width: w, height: params.contentHeight)
    rematch.frame = NSRect(x: 21, y: 80 + params.contentHeight, width: 90, height: 20)
    badge.frame = NSRect(x: 21, y: 104 + params.contentHeight, width: max(20, w - 27), height: 28)
  }
  func cancelInteraction() { params.cancelInteraction() }
}
