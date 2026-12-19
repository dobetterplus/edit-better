import Foundation

@MainActor public protocol CommandHost: AnyObject {
  var commandProject: Project { get }
  var commandSelection: Set<UUID> { get }
  var commandPlayhead: Time { get }
  var commandPackage: URL? { get }
  var commandViewerMedia: ViewerMedia { get }
  var commandUndoTitle: String? { get }
  var commandRedoTitle: String? { get }
  var commandUndoDepth: Int { get }
  var commandCanUndo: Bool { get }
  var commandCanRedo: Bool { get }
  var commandIsMoving: Bool { get }
  var commandBusyReason: String? { get }
  var commandViewerTap: DisplayedFrameReceipt? { get }
  func commandApply(_ operation: EditOperation) throws
  func commandLUTReference(digest: String) -> LUTReference?
  @discardableResult func commandUndo() -> String?
  @discardableResult func commandRedo() -> String?
  func commandSelect(_ items: Set<UUID>)
  func commandSeek(_ time: Time)
  func commandSetCompare(_ conversion: EffectPayload?)
  var commandEditTarget: Time { get }
  var commandSelectedEdge: TimelineHit { get }
  /// TIDY T-B: the app's "a sheet is attached to the window" read (was `window.attachedSheet` inside
  /// Workspace.commandBusyReason), so this protocol and the dispatcher need no AppKit.
  var commandSheetAttached: Bool { get }
}
extension CommandHost {
  /// Hosts with no window (check probes) never have a sheet attached.
  public var commandSheetAttached: Bool { false }
}
