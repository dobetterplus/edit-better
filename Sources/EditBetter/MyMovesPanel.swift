import AppKit
import EditBetterCore

// WO-05 lane 2 (section 8 UI): "Save as My Move…" and "Manage My Moves…". Saved moves are app-wide
// (D11) and live in `SavedMoveStore.shared` only (through `Workspace.movesStore`, which only the
// motion self-test points at its own temporary folder). Library actions (save, rename, delete) are not
// project edits and are not undoable (SM-01); delete asks first. Every store refusal (unreadable,
// newer format, a duplicate name, the lock) is shown as its plain message with nothing changed:
// never swallowed, never replaced by an empty list.

@MainActor enum MyMovesPanel {
  /// Save as My Move… : the one selected picture clip, a name, then the store. A name already in the
  /// library asks before replacing it.
  static func save(workspace w: Workspace) {
    guard w.motionTargets.count == 1 else { w.motionRefused(MotionEditError.invalid("Select one video clip to save its move")); return }
    let alert = NSAlert()
    alert.messageText = "Save as My Move"
    alert.informativeText = "Saves this clip's position, scale and rotation (and their keyframes and focus point) so you can put the same move on any clip, in any project."
    let field = NSTextField(string: "")
    field.placeholderString = "Name, e.g. Fast punch-in"
    field.textColor=NSColor(cgColor:Night.text)!;field.backgroundColor=NSColor(cgColor:Night.ground)!
    alert.window.appearance=NSAppearance(named:.darkAqua);alert.window.backgroundColor=NSColor(cgColor:Night.panel)!
    field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
    alert.accessoryView = field
    alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    let name = field.stringValue
    do { try w.saveMyMove(name: name, replacing: false) }
    catch SavedMoveStoreError.duplicateName(let existing) {
      let ask = NSAlert()
      ask.messageText = "Replace “\(existing)”?"
      ask.informativeText = "You already have a saved move with this name. Replacing it can't be undone."
      ask.addButton(withTitle: "Replace"); ask.addButton(withTitle: "Cancel")
      guard ask.runModal() == .alertFirstButtonReturn else { return }
      do { try w.saveMyMove(name: name, replacing: true) } catch { w.motionRefused(error) }
    } catch { w.motionRefused(error) }
  }

  /// Manage My Moves… : rename and delete. The list is read from the store when the panel opens and
  /// after every change; if the library can't be read the panel says why and offers no actions.
  static func manage(workspace w: Workspace) {
    let controller = ManageMovesController(workspace: w)
    controller.run()
  }
}

@MainActor final class ManageMovesController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
  weak var workspace: Workspace?
  private(set) var moves: [SavedMove] = []
  private(set) var refusal: String?
  let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 320), styleMask: [.titled, .closable], backing: .buffered, defer: false)
  private let table = NSTableView(), scroll = NSScrollView()
  private let message = NSTextField(wrappingLabelWithString: "")
  private let rename = NSButton(title: "Rename…", target: nil, action: nil), delete = NSButton(title: "Delete…", target: nil, action: nil)
  private let done = NSButton(title: "Done", target: nil, action: nil)
  init(workspace: Workspace) {
    self.workspace = workspace
    super.init()
    panel.title = "My Moves"; panel.delegate = self; panel.isReleasedWhenClosed = false
    let content = NSView(frame: panel.contentRect(forFrameRect: panel.frame))
    panel.backgroundColor=NSColor(cgColor:Night.panel)!
    content.wantsLayer=true;content.layer?.backgroundColor=Night.panel
    panel.contentView = content
    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")); column.title = "Saved move"; column.width = 380
    table.addTableColumn(column); table.dataSource = self; table.delegate = self; table.usesAlternatingRowBackgroundColors = false;table.backgroundColor=NSColor(cgColor:Night.panel)!;table.gridColor=NSColor(cgColor:Night.hairline)!
    scroll.backgroundColor=NSColor(cgColor:Night.panel)!
    scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
    scroll.frame = NSRect(x: 16, y: 92, width: 388, height: 212)
    message.frame = NSRect(x: 16, y: 50, width: 388, height: 36); message.font = .systemFont(ofSize: 11); message.textColor = NSColor(cgColor:Night.textSecondary)!
    rename.frame = NSRect(x: 16, y: 12, width: 100, height: 30); delete.frame = NSRect(x: 122, y: 12, width: 100, height: 30)
    done.frame = NSRect(x: 304, y: 12, width: 100, height: 30); done.keyEquivalent = "\r"
    rename.target = self; rename.action = #selector(renameChosen); delete.target = self; delete.action = #selector(deleteChosen)
    done.target = self; done.action = #selector(close)
    for v in [scroll, message, rename, delete, done] as [NSView] { content.addSubview(v) }
  }
  func run() {
    reload()
    panel.center()
    NSApp.runModal(for: panel)
    panel.orderOut(nil)
  }
  @objc private func close() { NSApp.stopModal(); panel.orderOut(nil) }
  /// The title-bar close button ends the modal session too (never leaves the app stuck in it).
  func windowWillClose(_ notification: Notification) { if NSApp.modalWindow === panel { NSApp.stopModal() } }
  /// Reads the library; a refusal is shown in the panel and nothing can be changed.
  func reload() {
    do {
      guard let store = workspace?.movesStore else { throw MotionEditError.invalid("Saved moves aren't available here") }
      show(try store.load(), refusal: nil)
    }
    catch { show([], refusal: String(describing: error)) }
    workspace?.takeMovesNotice()
  }
  private func show(_ list: [SavedMove], refusal: String?) {
    moves = list; self.refusal = refusal
    table.reloadData()
    message.stringValue = refusal ?? (list.isEmpty ? "No saved moves yet. Select a clip and choose Save as My Move…" : "Saved moves are in every project. Renaming and deleting can't be undone.")
    message.textColor = refusal == nil ? NSColor(cgColor:Night.textSecondary)! : .systemRed
    rename.isEnabled = refusal == nil && !list.isEmpty
    delete.isEnabled = refusal == nil && !list.isEmpty
    if !list.isEmpty && table.selectedRow < 0 { table.selectRowIndexes([0], byExtendingSelection: false) }
  }
  private var chosen: SavedMove? { moves.indices.contains(table.selectedRow) ? moves[table.selectedRow] : nil }
  @objc private func renameChosen() {
    guard let move = chosen else { return }
    let alert = NSAlert(); alert.messageText = "Rename “\(move.name)”"
    let field = NSTextField(string: move.name); field.frame = NSRect(x: 0, y: 0, width: 260, height: 24); alert.accessoryView = field
    alert.addButton(withTitle: "Rename"); alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    perform { try self.workspace?.renameMyMove(move.id, to: field.stringValue) }
  }
  @objc private func deleteChosen() {
    guard let move = chosen else { return }
    let alert = NSAlert(); alert.messageText = "Delete “\(move.name)”?"
    alert.informativeText = "It disappears from My Moves in every project. Clips that already use it keep their move. This can't be undone."
    alert.addButton(withTitle: "Delete"); alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    perform { try self.workspace?.deleteMyMove(move.id) }
  }
  private func perform(_ change: () throws -> Void) {
    do { try change(); reload() }
    catch {
      reload()
      // Keep the store's reason on screen even when the reload itself succeeded.
      message.stringValue = String(describing: error); message.textColor = .systemRed
      workspace?.motionRefused(error)
    }
  }
  func numberOfRows(in tableView: NSTableView) -> Int { moves.count }
  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    let cell = NSTextField(labelWithString: moves[row].name); cell.textColor=NSColor(cgColor:Night.text)!; cell.font = .systemFont(ofSize: 12)
    return cell
  }
}
