import AppKit
import EditBetterCore

// Remove from Project (Chris 12/12): the Media list's right-click item and its Delete key.
// The file on disk is never touched; one Undo brings the media (and any clips that went with it) back.
extension Workspace {
  /// `confirmed` skips the "it's on the timeline" question (the sheet's own Remove button, and hidden test runs).
  func removeMedia(_ id: UUID, confirmed: Bool = false) {
    guard let index = project.assets.firstIndex(where: { $0.id == id }) else { return }
    let name = URL(fileURLWithPath: project.assets[index].path).lastPathComponent
    do {
      let plan = try MediaRemoval.plan(id, in: project)
      if plan.elsewhere > 0 {
        let message = "\(name) is also used inside a compound clip or a connected storyline. Delete it there first, then remove it here."
        if snapshotMode || window.attachedSheet != nil { motionStatus(message); return }
        let alert = NSAlert(); alert.messageText = "Can't remove this yet"; alert.informativeText = message
        alert.addButton(withTitle: "OK"); alert.beginSheetModal(for: window)
        return
      }
      if !plan.clips.isEmpty, !confirmed {
        guard !snapshotMode, window.attachedSheet == nil else { motionStatus("\(name) is on the timeline. Nothing was removed."); return }
        let count = plan.clips.count
        let alert = NSAlert()
        alert.messageText = "Remove \u{201C}\(name)\u{201D} from the project?"
        alert.informativeText = "It's on the timeline \(count == 1 ? "once" : "\(count) times"). \(count == 1 ? "That clip" : "Those clips") will be deleted too, the same as pressing Delete on \(count == 1 ? "it" : "them"). The file stays on your disk, and Undo brings everything back."
        alert.addButton(withTitle: "Remove"); alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
          guard response == .alertFirstButtonReturn else { return }
          self?.removeMedia(id, confirmed: true)
        }
        return
      }
      // The source viewer can't keep showing media that is leaving the project.
      if activeSource == id { showTimeline() }
      try applyReporting(plan.operation)
      guard !project.assets.contains(where: { $0.id == id }) else { return }
      sourceRanges[id] = nil
      // Keep the highlight where it was, so a run of leftovers can be cleared one after another.
      browserSelection = project.assets.indices.contains(index) ? project.assets[index].id : project.assets.last?.id
      root.browser.refresh()
      refreshSelection()
      motionStatus("Removed \(name) from the project. The file is still on your disk. Undo brings it back.")
    } catch EditError.invalid(let message) where message == "busy" || message == "read_only" { updateStatus() }
    catch EditError.invalid(let message) where message == "claude_turn" { motionStatus(ClaudeTurnState.workingStatus) }
    catch { notice(error) }
  }
}
