import AppKit
import EditBetterCore

@MainActor protocol FaceColorHost: FaceColorCommandHost {
  var faceSelection: Set<UUID> { get }
  var facePlayhead: Time { get }
  var faceSequencePath: [UUID] { get }
  var facePreviewGateOpen: Bool { get }
  var faceViewerPictureRect: CGRect { get }
  func faceApply(_ op: EditOperation) throws
  func facePreviewChanged()
  func faceStatus(_ message: String)
  func facePlan(_ intent: ColorPlanIntent) async -> ColorPlanOutcome
  func faceSetMaskView(item: UUID,effect: UUID,_ on: Bool)
  @discardableResult func faceArmBlemish(item: UUID,effectID: UUID?,spotID: UUID?) -> Bool
  func faceArmPick(_ mode: FacePickMode)
}
