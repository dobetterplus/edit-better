import AppKit
import EditBetterCore

// WO-05 hook M3: Workspace's MotionHost conformance (the protocol lives in Core,
// `EditBetterCore/MotionPreview.swift`, so ebcheck can drive a fake host). STEP 0, then FROZEN:
// lane 2 owns the rest of Workspace but never edits this file. Each member is a thin call to
// existing Workspace code. `motionPreviewChanged()` (M4, lane 2 fills) and `motionStatus(_:)` live
// in Workspace.swift because they need its private notice state.

extension Workspace: MotionHost {
  var motionProject: Project { editor.project }
  var motionSelection: Set<UUID> { selection }
  var motionPlayhead: Time { playhead }
  var motionSequencePath: [UUID] { editor.project.timelineHistory }
  /// The canvas inside the viewer in ViewerView coordinates (y up). Reuses the region overlay's
  /// picture rect (videoLayer.videoRect, or the last frame's fitted rect before the layer is ready),
  /// which that overlay reports y-down.
  var viewerPictureRect: CGRect {
    let viewer = root.viewer, down = viewer.regionOverlay.pictureRect()
    return CGRect(x: down.minX, y: viewer.bounds.height - down.maxY, width: down.width, height: down.height)
  }
  var timelineLayout: TimelineLayout? { root.timeline.layoutSnapshot }
  var motionPreviewGateOpen: Bool { mutationsAllowed && commandBusyReason == nil && NSApp.modalWindow == nil && previewStartRefusal(.motion) == nil }
  var editRevision: UInt64 { editor.revision }
  func beginMotionSession(_ s: MotionEditSession) -> Bool {
    guard motionPreviewGateOpen else { return false }
    motionSession = s
    return true
  }
  func endMotionSession(_ s: MotionEditSession) {
    if motionSession === s { motionSession = nil }
    MotionPreviewStore.shared.clear()
  }
  func motionApply(_ op: EditOperation) throws { try applyReporting(op) }
  func motionSeek(_ t: Time) { setPlayhead(t) }
}
