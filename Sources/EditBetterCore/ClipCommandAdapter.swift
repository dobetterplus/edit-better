import Foundation

/// The timeline commands share the window's clipboard; Core never owns a second clipboard.
@MainActor public protocol ClipCommandHost: StepThreeHost {
  func clipCommandRead() throws -> ClipClipboard
  func clipCommandWrite(_ clips: ClipClipboard) throws
  func clipCommandPreparePaste(_ clips: ClipClipboard) throws
  func clipCommandDidPaste(_ clips: ClipClipboard, before: Project, skippedCorrections: Int)
}

@MainActor public enum ClipCommandAdapter {
  public static func execute(_ q: [String: Any], ctx: StepThreeContext,
    apply: (EditOperation) throws -> Void) throws -> [String: Any] {
    guard let host = ctx.host as? ClipCommandHost else { throw ColorCommandError("not_available", "This window has no timeline clipboard") }
    let h = try EditCommandRouter.here(ctx), command = q["cmd"] as? String ?? ""
    if command == "copy" || command == "cut" {
      let ids = try EditCommandRouter.uuids(q["clips"], "clips")
      for id in ids { _ = try EditCommandRouter.clip(id, h) }
      let clips = try ClipClipboard.copy(project: h.project, selection: Set(ids), package: host.s3Package)
      if command == "cut" {
        if let session = ctx.source.panelSession, host.s3TurnSession != session {
          throw ColorCommandError("outside_turn", "Cut needs the open Claude turn; the clipboard and project were left unchanged")
        }
        let operation = EditOperation.named("Cut", .delete(Set(ids)))
        _ = try EditCommandRouter.trial(operation, h)
        // Write can fail (e.g. an unavailable pasteboard); leave the project untouched in that case.
        try host.clipCommandWrite(clips)
        try apply(operation)
      } else { try host.clipCommandWrite(clips) }
      var reply = EditCommandRouter.idsReply(ids)
      reply["changed"] = command == "cut"
      return reply
    }
    let clips = try host.clipCommandRead()
    let at = try EditCommandRouter.placementTime(q["at_s"], "at_s", h, default: ctx.playhead)
    let connected = try EditCommandRouter.flag(q, "connected")
    let pasted = try clips.pasteReporting(into: h.project, at: at, asConnected: connected)
    let operation = EditOperation.named(connected ? "Paste as Connected" : "Paste", pasted.operation)
    _ = try EditCommandRouter.trial(operation, h)
    try host.clipCommandPreparePaste(clips)
    try apply(operation)
    let after = host.s3Project
    host.clipCommandDidPaste(clips, before: h.project, skippedCorrections: pasted.skippedCorrections)
    let inserted = insertedIDs(pasted.operation)
    let ids = try ReadCommandRouter.placed(Editor.current(after)).filter { inserted.contains($0.item.id) }.map { $0.item.id }
    var reply = EditCommandRouter.idsReply(ids)
    reply["changed"] = after != h.project
    return reply
  }
  /// Paste can split an existing clip. Return the inserted payload IDs, not the incidental split fragments.
  private static func insertedIDs(_ operation: EditOperation) -> Set<UUID> {
    switch operation {
    case .named(_, let child): return insertedIDs(child)
    case .batch(let children): return children.reduce(into: Set<UUID>()) { $0.formUnion(insertedIDs($1)) }
    case .insert(let item, _), .append(let item), .connect(let item, _, _), .overwrite(let item, _):
      var ids = Set<UUID>()
      EditCommandRouter.everywhere(Sequence(items: [item]), into: &ids)
      return ids
    default: return []
    }
  }

}
