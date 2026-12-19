import AppKit
import EditBetterCore

/// Thin clipboard bridge: same pasteboard, ClipClipboard payload and paste side effects as the keyboard path.
extension Workspace: ClipCommandHost {
  func clipCommandRead() throws -> ClipClipboard {
    guard let data = clipboard.data(forType: NSPasteboard.PasteboardType(ClipClipboard.pasteboardType)) else {
      throw EditError.invalid("The clipboard has no Edit Better clips")
    }
    return try JSONDecoder().decode(ClipClipboard.self, from: data)
  }
  func clipCommandWrite(_ clips: ClipClipboard) throws {
    let data = try JSONEncoder().encode(clips)
    let board = clipboard; board.clearContents()
    guard board.setData(data, forType: NSPasteboard.PasteboardType(ClipClipboard.pasteboardType)) else {
      throw EditError.invalid("The timeline clipboard could not be written")
    }
    board.setString(clips.summary, forType: .string)
  }
  func clipCommandPreparePaste(_ clips: ClipClipboard) throws {
    if package == nil, !clips.lutDigests.isEmpty {
      throw EditError.invalid("Save this project before pasting clips that use a Custom LUT")
    }
    if let package { _ = clips.installLUTs(into: package) }
  }
  func clipCommandDidPaste(_ clips: ClipClipboard, before: Project, skippedCorrections: Int) {
    pendingClipboardBookmarks.merge(clips.sidecars(afterPasteInto: before, resulting: project)) { _, new in new }
    let changedAssets = project.assets.filter { !before.assets.contains($0) }.map(\.id)
    if !changedAssets.isEmpty { TranscriptionService.mediaChanged(changedAssets, host: self) }
    if skippedCorrections > 0, project != before {
      motionStatus("Pasted. \(skippedCorrections) word fixes skipped: this project already has its own there.")
    }
  }
}
