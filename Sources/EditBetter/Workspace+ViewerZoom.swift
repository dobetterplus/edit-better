import AppKit
import EditBetterCore

// VZOOM (10/8): Final Cut's viewer zoom keys. D6: focus decides, like Final Cut. With the viewer active,
// Command-= / Command-- / Shift-Z zoom the viewer; anywhere else they keep the timeline's zoom and fit exactly as before.
extension Workspace {
  private var viewerHasZoomFocus: Bool { focus == .viewer && !root.viewer.snapshotMode }
  func zoomInFocused() {
    if viewerHasZoomFocus { root.viewer.stepZoom(up: true) } else { changeZoom(min(40, zoom * 1.35)) }
  }
  func zoomOutFocused() {
    if viewerHasZoomFocus { root.viewer.stepZoom(up: false) } else { changeZoom(max(0.01, zoom / 1.35)) }
  }
  func fitFocused() {
    if viewerHasZoomFocus { root.viewer.setZoom(.fit) } else { fit() }
  }
  /// D9 (foreman ruling 10/8): zoom never switches media. When the player's composition is on quick-play copies,
  /// the largest copy's pixel size (so the viewer can say "Quick-play copy" when a zoom asks for more pixels than the
  /// copy has); nil when the player shows originals.
  func zoomQuickPlayCopy() -> CGSize? {
    guard motionMedia == .proxy else { return nil }
    let copies = project.assets.compactMap { a -> CGSize? in
      let shown = ProxyPolicy.displayAsset(a, mode: .proxy)
      return shown.path == a.path ? nil : CGSize(width: shown.width, height: shown.height)
    }
    return copies.max { $0.width * $0.height < $1.width * $1.height }
  }
  /// D5: plain H while the viewer is active arms the viewer hand (consumed); plain A disarms it and still falls
  /// through to the Select tool binding. Returns true when the key was consumed.
  func viewerHandKey(_ key: String, modifiers: KeyModifiers, down: Bool) -> Bool {
    guard modifiers.isEmpty else { return false }
    if key == "h", focus == .viewer {
      if down { root.viewer.armHand() }
      return true
    }
    if key == "a", down { root.viewer.disarmHand() }
    return false
  }
}
