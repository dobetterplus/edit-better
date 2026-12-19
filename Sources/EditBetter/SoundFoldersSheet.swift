import AppKit
import EditBetterCore

// WO-08 lane 3c (SF-01, foreman notes 10/7): Edit Better › Sound Folders… (step 0's menu item, H10). The LUT Folders
// pattern: the list, each folder's sound count or "not connected", Add / Remove / Close. The folders it saves are what
// `SoundCatalogue.folders` and `PathPolicy(.readSound)` read. Read only: nothing in a sound folder is ever changed.
@MainActor enum SoundFoldersSheet {
  static var available: Bool { SoundCatalogue.warm(); return true }   // first menu open warms the shared scan
  static let footer = "\n\nSounds are used where they are: nothing is copied or changed in these folders."
  /// Fix round 1 (Sol HIGH): the sheet never scans on the main thread. It opens at once with the last scan (or
  /// "Scanning…") and fills in when the ONE shared background scan returns (`SoundCatalogue.sheetText`).
  static func show(workspace: Workspace) {
    let folders = SoundCatalogue.folders
    let alert = NSAlert();alert.window.appearance=NSAppearance(named:.darkAqua);alert.window.backgroundColor=NSColor(cgColor:Night.panel)!
    alert.messageText = "Sound Folders"
    alert.informativeText = SoundCatalogue.sheetText { [weak alert] text in
      guard let alert else { return }
      alert.informativeText = text + footer
      alert.layout()
    } + footer
    alert.addButton(withTitle: "Add Sound Folder…")
    alert.addButton(withTitle: "Close")
    let remove = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 420, height: 26), pullsDown: true)
    remove.addItem(withTitle: "Remove a folder…")
    for folder in folders { remove.addItem(withTitle: folder) }
    remove.contentTintColor=NSColor(cgColor:Night.text)!
    remove.isEnabled = !folders.isEmpty
    alert.accessoryView = remove
    var removed: String?
    let target = RemoveTarget { removed = $0; NSApp.stopModal(withCode: .alertThirdButtonReturn) }
    remove.target = target; remove.action = #selector(RemoveTarget.pick(_:))
    let answer = alert.runModal()
    if answer == .alertFirstButtonReturn {
      let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
      panel.prompt = "Add"
      if panel.runModal() == .OK, let url = panel.url, !folders.contains(url.path) {
        SoundCatalogue.folders = folders + [url.path]
        changed(workspace)
      }
    } else if let folder = removed {
      withExtendedLifetime(target) {}
      SoundCatalogue.folders = folders.filter { $0 != folder }
      changed(workspace)
    }
  }
  /// Sound Folders changed: rescan once in the background, then say what's there in plain words.
  static func changed(_ workspace: Workspace) {
    Task { @MainActor in
      let scan = await SoundCatalogue.currentAsync()
      workspace.s3Status("Sound folders: \(scan.entries.count) sounds" + (scan.status.map { ". " + $0 } ?? ""))
    }
  }
  @MainActor private final class RemoveTarget: NSObject {
    let picked: (String) -> Void
    init(_ picked: @escaping (String) -> Void) { self.picked = picked }
    @objc func pick(_ sender: NSPopUpButton) {
      guard sender.indexOfSelectedItem > 0, let title = sender.titleOfSelectedItem else { return }
      picked(title)
    }
  }
}
