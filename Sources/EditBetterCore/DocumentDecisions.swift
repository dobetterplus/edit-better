import Foundation

public enum DocumentDecisions {
  public static func commandAllowed(_ command: EditorCommand, replacementPending: Bool,
    readOnly: Bool, sheetActive: Bool = false, historyLocked: Bool = false) -> Bool {
    if historyLocked {
      switch command {
      case .openProject, .newProject, .saveCopy, .reloadProject, .back, .forward, .appearance1, .appearance2, .appearance3, .appearance4, .appearance5, .appearance6, .waveformLarger, .waveformSmaller: return false
      default: break
      }
    }
    if replacementPending { return command == .openProject }
    if sheetActive { return false }
    if !readOnly && !historyLocked { return true }
    switch command {
    case .append, .insert, .insertGap, .connect, .overwrite, .blade, .bladeAll, .delete, .deleteGap,
      .trimStart, .trimEnd, .nudgeLeft, .nudgeRight, .trimStartToPlayhead, .trimEndToPlayhead,
      .compound, .breakApart, .undo, .redo, .toggleEnabled, .detachAudio, .volumeUp, .volumeDown,
      .cut, .paste, .pasteConnected, .importMedia, .deleteGenerated, .duplicateProject, .snapshotProject, .openBackup,
      .toggleKeyframe, .punchIn, .pushIn, .snapZoom,
      .addTransition, .connectBasicTitle, .connectLowerThird, .crossfadeAudio,
      // WO-09 L4a (PL-L4-12): the face EDIT commands; Save as LUT writes a library LUT only, so it stays allowed.
      .whitenTeeth, .brightenEyes, .removeBlemish, .smoothSkin, .matchColor, .balance, .skinToLine:
      return false
    default: return true
    }
  }
  public static func autosaveAllowed(replacementPending: Bool, hasSession: Bool, readOnly: Bool) -> Bool {
    !replacementPending && hasSession && !readOnly
  }
  public static func quitNeedsCopyPrompt(readOnly: Bool, dirty: Bool) -> Bool { readOnly && dirty }
  public static func clipboardUsesNativeResponder(workspaceIsKey: Bool, textResponder: Bool) -> Bool {
    !workspaceIsKey || textResponder
  }
}
