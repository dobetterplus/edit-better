import AppKit
import EditBetterCore
import UniformTypeIdentifiers

// File ▸ Save Frame as PNG… (Chris 12/26, for thumbnails): the frame under the playhead at the project's full size, drawn
// from the original footage by the same renderer Share uses, with color, captions and titles.
extension Workspace {
  /// The frame to save: the playhead's, or the last frame when the playhead sits at the very end. Nil on an empty timeline.
  var stillFrameTime: Time? {
    guard let duration = try? TimelineAccess.sequence(project, path: project.timelineHistory).duration, duration > .zero else { return nil }
    let rate = project.settings.frameRate
    guard playhead >= duration else { return max(.zero, playhead) }
    guard let frame = try? rate.time(1), let last = try? duration - frame else { return nil }
    return max(.zero, (try? rate.floor(last)) ?? last)
  }
  func saveFrame() {
    guard let at = stillFrameTime else { motionStatus("Add a clip to the timeline first."); return }
    let document = documentGeneration
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.png]
    panel.directoryURL = LibraryLocator.shared.exportDirectory()
    let stamp = Timecode.format(at, rate: project.settings.frameRate).replacingOccurrences(of: ":", with: ".").replacingOccurrences(of: ";", with: ".")
    panel.nameFieldStringValue = "\(project.name) \(stamp).png"
    panel.message = "Saves the frame under the playhead at \(project.settings.width) × \(project.settings.height)."
    panel.beginSheetModal(for: window) { [weak self] response in
      guard response == .OK, let self, self.documentGeneration == document, let url = panel.url else { return }
      Task { await self.writeFrame(at: at, to: url) }
    }
  }
  @discardableResult func writeFrame(at time: Time, to url: URL) async -> Bool {
    let document = documentGeneration
    motionStatus("Saving frame…")
    guard await finishGraphicsBeforeExport("Save Frame"), document == documentGeneration else { return false }
    do {
      let picture = project
      let built = try await CompositionBuilder().build(picture, sequencePath: picture.timelineHistory, media: .original,
        resources: RenderResources.capture(picture, package: package), previewPolicy: .committedOnly)
      try await HeadlessFrameRenderer(built).png(at: time, to: url)
      motionStatus("Saved \(url.lastPathComponent)")
      return true
    } catch {
      var text = String(describing: error)
      if case EditError.invalid(let message) = error { text = FaceColorMenu.plainText(message) }
      motionStatus("Couldn't save the frame. " + text)
      return false
    }
  }
}
