import AppKit
import EditBetterCore

/// WO10-P2: the hand doors into retiming. Clip ▸ Retime, the keys (⇧N ⇧H ^⌥R ⌥⌘R), the bar's ▾ menu, Custom Speed and the
/// Hold end drag all build their edit with `RetimeCommands` (Core) and commit it through `Workspace.apply`, ONE undo step each.
/// No keyframe-style UI (Chris, 10/18): the bar, the menu, the keys, one popover and a draggable Hold end are the whole interface.
@MainActor enum RetimeUI {
  /// SELFTEST HOOK: WO10P2SelfTest. Replaces ONLY the modal pop-up display of a ▾ menu the timeline built (the test then fires
  /// an item with AppKit's own `performActionForItem`, the call a click makes); nil in production.
  static var menuDisplayForChecks: (@MainActor (NSMenu) -> Void)?
  /// The open Custom Speed popover (one at a time; released when it closes).
  static var popover: RetimePopoverController?
  /// The ▾ menus' item target (NSMenuItem.target is weak).
  static let target = RetimeMenuTarget()
}

@MainActor final class RetimeMenuTarget: NSObject {
  weak var workspace: Workspace?
  @objc func chooseRetime(_ item: NSMenuItem) {
    guard let w = workspace, let raw = item.representedObject as? String, let command = EditorCommand(rawValue: raw) else { return }
    w.command(command, origin: .menu)
  }
}

extension Workspace {
  /// The menu rule for one Retime item (no key-window test: the AppDelegate adds that). Sets Preserve Pitch's ✓.
  func retimeMenuState(_ item: NSMenuItem?, _ command: EditorCommand) -> Bool {
    if command == .togglePreservePitch {
      let items = (try? RetimeCommands.targets(project: project, selection: selection, at: editTime)) ?? []
      item?.state = !items.isEmpty && RetimeCommands.preservesPitch(items) ? .on : .off
    }
    return mutationsAllowed && RetimeCommands.enabled(command, project: project, selection: selection, at: editTime)
  }
  /// Workspace.command's ONE retime case: every Retime command, from the menu, a key or a ▾ menu.
  func retimeCommand(_ command: EditorCommand) {
    do {
      if command == .retimeCustom {
        guard let item = try RetimeCommands.targets(project: project, selection: selection, at: editTime).first else { return }
        openCustomSpeed(item.id)
        return
      }
      var context = editContext()
      if command == .retimeHold, RetimeCommands.fault("RC_HOLD_PLAYHEAD") { context.playhead = playhead }   // FAIL-FIRST (RC-C2)
      guard let operation = try context.operation(command) else { return }
      apply(operation)
    } catch { notice(error) }
  }
  /// A click on a retime bar segment: selects its clip and opens the segment's ▾ menu under it.
  func retimeBarClicked(_ id: UUID, segment: RetimeBar.Segment) {
    selection = [id]
    edge = .empty
    refreshSelection()
    let menu = retimeBarMenu(segment)
    if let display = RetimeUI.menuDisplayForChecks { display(menu); return }
    menu.popUp(positioning: nil, at: CGPoint(x: segment.rect.minX, y: segment.rect.maxY), in: root.timeline)
  }
  /// The bar's ▾ menu: Slow › / Fast › / Normal (100%) / Custom… (no Smooth Slo-Mo: LATER). A Hold's menu holds only its label
  /// (Chris's call 3: no typed Hold field; the end handle changes its length).
  func retimeBarMenu(_ segment: RetimeBar.Segment) -> NSMenu {
    RetimeUI.target.workspace = self
    let menu = NSMenu(title: segment.label)
    menu.autoenablesItems = false
    func entry(_ to: NSMenu, _ command: EditorCommand) {
      let item = to.addItem(withTitle: RetimeCommands.title(command), action: #selector(RetimeMenuTarget.chooseRetime(_:)), keyEquivalent: "")
      item.target = RetimeUI.target; item.representedObject = command.rawValue
    }
    if segment.rate.isHold {
      menu.addItem(withTitle: segment.label, action: nil, keyEquivalent: "").isEnabled = false
      return menu
    }
    for (title, commands) in [("Slow", RetimeCommands.slow), ("Fast", RetimeCommands.fast)] {
      let sub = NSMenu(title: title)
      menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = sub
      for command in commands { entry(sub, command) }
    }
    entry(menu, .retimeNormal)
    entry(menu, .retimeCustom)
    return menu
  }
  /// The Hold end drag's release: the Hold piece's new length in whole frames (≥ 1), ONE step, later clips ripple.
  func applyHoldLength(_ id: UUID, piece: Int, frames: Int64) {
    do { apply(RetimeCommands.holdLength(id, piece: piece, length: try project.settings.frameRate.time(max(1, frames)))) }
    catch { notice(error) }
  }
  /// Custom Speed, pointing at the clip; while it is open an unretimed clip shows its Normal (100%) bar.
  func openCustomSpeed(_ id: UUID) {
    RetimeUI.popover?.close()
    let controller = RetimePopoverController(workspace: self, item: id)
    RetimeUI.popover = controller
    controller.show()
  }
}
