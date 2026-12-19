import Foundation

public final class ColorPreviewStore: @unchecked Sendable {
  public static let shared = ColorPreviewStore()
  public struct Key: Hashable, Sendable {
    public let itemID: UUID, effectID: UUID
    public init(itemID: UUID, effectID: UUID) { self.itemID=itemID; self.effectID=effectID }
  }
  public struct Snapshot: Sendable {
    public let effects: [Key: Effect], compareConversion: EffectPayload?, generation: UInt64
  }
  private let lock = NSLock()
  private var effects: [Key: Effect] = [:]
  private var compare: EffectPayload?
  private var counter: UInt64 = 0
  public init() {}
  public var generation: UInt64 { lock.withLock { counter } }
  public var compareConversion: EffectPayload? {
    get { lock.withLock { compare } }
    set { lock.withLock { compare = newValue; counter &+= 1 } }
  }
  public func set(_ effect: Effect, itemID: UUID, effectID: UUID) {
    lock.withLock { effects[Key(itemID:itemID,effectID:effectID)] = effect; counter &+= 1 }
  }
  public func effect(itemID: UUID, effectID: UUID) -> Effect? { lock.withLock { effects[Key(itemID:itemID,effectID:effectID)] } }
  public func remove(itemID: UUID, effectID: UUID) { lock.withLock { effects.removeValue(forKey: Key(itemID:itemID,effectID:effectID)); counter &+= 1 } }
  public func clear() { lock.withLock { effects.removeAll(); compare = nil; counter &+= 1 } }
  public func snapshot() -> Snapshot {
    if self === Self.shared, let bound = PreviewFrameSnapshot.current { return bound.color }
    return lock.withLock { Snapshot(effects:effects,compareConversion:compare,generation:counter) }
  }
  /// One colour tick publishes all selected layers, or none of them.
  public func setAll(_ entries: [(Key, Effect)]) {
    lock.withLock {
      for (key, effect) in entries { effects[key] = effect }
      counter &+= 1
    }
  }
}
