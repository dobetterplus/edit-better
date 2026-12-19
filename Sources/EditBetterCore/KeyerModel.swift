import CoreGraphics
import Foundation

public struct KeyerParams: Codable, Equatable, Sendable {
  public var key: [Double]? = nil
  public var keyPicked = false
  public var tolerance = 10.0
  public var softness = 70.0
  public var chromaSmoothing = 1.0
  public var spillLevel = 100.0
  public var fillHoles = 0.0
  public var edgeDistance = 3.0
  public var shrinkExpand = 0.0
  public var soften = 0.0
  public var invert = false
  public var mix = 100.0
  public var lumaFloor = 0.01
  /// 12/11 (Chris): extra greens added by dragging a box over a shadow. A pixel keys out when it is close to the main
  /// key OR any of these. Nil (not written) until the first box, so older projects read and save exactly as before.
  public var extraKeys: [[Double]]? = nil
  public static let extraKeyLimit = 24
  public init() {}
  enum CodingKeys: String, CodingKey {
    case key, keyPicked = "key_picked", tolerance, softness, chromaSmoothing = "chroma_smoothing",
      spillLevel = "spill_level", fillHoles = "fill_holes", edgeDistance = "edge_distance",
      shrinkExpand = "shrink_expand", soften, invert, mix, lumaFloor = "luma_floor", extraKeys = "extra_keys"
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encodeIfPresent(key, forKey: .key)
    try c.encode(keyPicked, forKey: .keyPicked)
    try c.encode(tolerance, forKey: .tolerance)
    try c.encode(softness, forKey: .softness)
    try c.encode(chromaSmoothing, forKey: .chromaSmoothing)
    try c.encode(spillLevel, forKey: .spillLevel)
    try c.encode(fillHoles, forKey: .fillHoles)
    try c.encode(edgeDistance, forKey: .edgeDistance)
    try c.encode(shrinkExpand, forKey: .shrinkExpand)
    try c.encode(soften, forKey: .soften)
    try c.encode(invert, forKey: .invert)
    try c.encode(mix, forKey: .mix)
    try c.encode(lumaFloor, forKey: .lumaFloor)
    if let extraKeys, !extraKeys.isEmpty { try c.encode(extraKeys, forKey: .extraKeys) }
  }
  /// The main key plus every added green (the order the matte combines them in).
  public var allKeys: [[Double]] { (key.map { [$0] } ?? []) + (extraKeys ?? []) }

}
public struct MatteParams: Codable, Equatable, Sendable {
  public var mix = 100.0
  public init(mix: Double = 100.0) { self.mix = mix }
}
public enum KeyerView: String, Codable, Sendable { case composite, matte, original }
public final class KeyerViewStore: @unchecked Sendable {
  public static let shared = KeyerViewStore()
  public struct Key: Hashable, Sendable {
    public let itemID: UUID, effectID: UUID
    public init(itemID: UUID, effectID: UUID) { self.itemID = itemID; self.effectID = effectID }
  }
  public struct Snapshot: Sendable { public let views: [Key: KeyerView], generation: UInt64 }
  private let lock = NSLock()
  private var views: [Key: KeyerView] = [:]
  private var counter: UInt64 = 0
  public init() {}
  public var generation: UInt64 { lock.withLock { counter } }
  public func set(_ view: KeyerView, itemID: UUID, effectID: UUID) {
    lock.withLock { views[Key(itemID: itemID, effectID: effectID)] = view; counter &+= 1 }
  }
  public func view(itemID: UUID, effectID: UUID) -> KeyerView {
    lock.withLock { views[Key(itemID: itemID, effectID: effectID)] ?? .composite }
  }
  public func remove(itemID: UUID, effectID: UUID) {
    lock.withLock { _ = views.removeValue(forKey: Key(itemID: itemID, effectID: effectID)); counter &+= 1 }
  }
  public func clear() { lock.withLock { views.removeAll(); counter &+= 1 } }
  public func snapshot() -> Snapshot { lock.withLock { Snapshot(views: views, generation: counter) } }
}
public struct KeySampleIntent: Equatable, Sendable {
  public enum Purpose: Equatable, Sendable { case add, resample, pick(point: CGPoint), addSamples(rect: CGRect) }
  public var purpose: Purpose
  public var items: Set<UUID>
  public var effectID: UUID?
  public var requestedTime: Time?
  public var placement: EffectPlacement?
  public var overrides: [String: ParamValue]
  public var undoName: String?
  public init(purpose: Purpose, items: Set<UUID>, effectID: UUID? = nil, requestedTime: Time? = nil,
    placement: EffectPlacement? = nil, overrides: [String: ParamValue] = [:], undoName: String? = nil) {
    self.purpose = purpose; self.items = items; self.effectID = effectID; self.requestedTime = requestedTime
    self.placement = placement; self.overrides = overrides; self.undoName = undoName
  }
}
public enum KeyerModel {
  public static let keyerFormat = 7
  public static let needsUpgradeMessage = "Keys and masks need the newer project format, and this project is still in the older one because its safety backup before the upgrade could not be saved. Make sure the project's drive has free space and can be written to, then reopen the project."
}
/// Check-only switches are inert unless ebcheck explicitly enables them.
public enum WO07Fault {
  private static let names: Set<String> = ["matte_offset", "fastpath_offset", "leak_64m", "leak_64k",
    "alloc_over", "export_delay", "pool_fallback", "display_blend", "swallow_compile", "slow_frame",
    "swap_delay", "drag_delay", "timeline_tau", "measure_preview", "pick3x3"]
  public static func value(_ name: String) -> String? {
    guard names.contains(name) else { return nil }
    let env = ProcessInfo.processInfo.environment
    guard env["EDITBETTER_CHECK_FAULTS"] == "1",
      URL(fileURLWithPath: CommandLine.arguments.first ?? "").lastPathComponent == "ebcheck",
      let flag = env["EDITBETTER_WO07_FAULT"] else { return nil }
    let parts = flag.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts.first.map(String.init) == name else { return nil }
    return parts.count == 2 ? String(parts[1]) : ""
  }
}
