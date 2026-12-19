import Foundation

// Night B CROSS-SEED CONTRACT r2, F-1 (X1): the View Masks tint store, FROZEN for lanes L2-B and L3-B.
// Writers: L2-B `Workspace.keyerSetViewMasks` and the two resets in Workspace+Keyer.swift (selection change, document
// replaced). Readers: L3-B `MaskOverlay` and L2-B's View Masks checkbox. Precedents: `KeyerViewStore` (NSLock +
// generation) and `.editBetterScopeRegionChanged` (posted outside any lock, object nil).
extension Notification.Name { public static let editBetterMaskTintChanged = Notification.Name("editBetterMaskTintChanged") }
/// View Masks (VO-06): viewer-only state. Never in the project, never an undo step, never dirties the document, never saved.
/// EXCLUSIVE: at most ONE effect id is tinted at a time.
public final class MaskTintStore: @unchecked Sendable {
  public static let shared = MaskTintStore()
  public struct Snapshot: Equatable, Sendable { public let effectID: UUID?; public let items: Set<UUID>; public let generation: UInt64 }
  private let lock = NSLock()
  private var effectID: UUID?
  private var items: Set<UUID> = []
  private var counter: UInt64 = 0
  public init() {}
  /// on (non-empty items): state becomes exactly (effectID, items); any other effect is switched off (exclusivity).
  /// off (or empty items): clears only when `effectID` is the one shown; otherwise no change.
  public func set(_ on: Bool, effectID: UUID, items: Set<UUID>) {
    let changed: Bool = lock.withLock {
      if on && !items.isEmpty {
        guard self.effectID != effectID || self.items != items else { return false }
        self.effectID = effectID; self.items = items
      } else {
        guard self.effectID == effectID else { return false }
        self.effectID = nil; self.items = []
      }
      counter &+= 1
      return true
    }
    if changed { Self.post() }
  }
  /// effectID == the shown effect && items.contains(itemID)
  public func isOn(itemID: UUID, effectID: UUID) -> Bool {
    lock.withLock { self.effectID == effectID && items.contains(itemID) }
  }
  public func snapshot() -> Snapshot {
    lock.withLock { Snapshot(effectID: effectID, items: items, generation: counter) }
  }
  public func clear() {
    let changed: Bool = lock.withLock {
      guard effectID != nil || !items.isEmpty else { return false }
      effectID = nil; items = []
      counter &+= 1
      return true
    }
    if changed { Self.post() }
  }
  /// On the calling thread, outside the lock (writers are main-actor app code, so observers run on main).
  private static func post() { NotificationCenter.default.post(name: .editBetterMaskTintChanged, object: nil) }
}
