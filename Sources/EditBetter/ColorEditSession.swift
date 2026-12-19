import AppKit
import EditBetterCore

typealias ColorEditSession = ColorDragSession
extension Workspace: ColorDragHost {
  var colorDragCommittedProject: Project { editor.project }
  func colorDragApply(_ op: EditOperation) throws { try applyReporting(op) }
  func colorDragNotice(_ error: Error) { notice(error) }
  func colorDragWillFinish(commit: Bool) {
    // A detached session is being replaced. Its cleanup must not cancel the new gesture.
    guard colorSession != nil else { return }
    colorSession=nil
    if !commit { root.inspector.editors.cancelInteraction() }
  }
  func colorDragEnded(committed: Bool) { if !committed { root.inspector.refreshLUTSection() } }
}

extension Workspace {
  func beginColor(effect: Effect, items: [TimelineItem]) {
    // WO-05 ME-03b(1): one shared preview gate; a motion drag refuses a color drag.
    guard mutationsAllowed, window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
    if let reason=previewBlockedReason(excluding:.color) {
      switch reason {
      case "sampling": motionStatus("Finish or cancel the color sample before dragging (Esc cancels).")
      case "preview_drag": motionStatus("Finish the other drag before changing this control.")
      default: motionStatus(FaceColorMenu.plainText(reason))
      }
      return
    }
    guard previewStartAllowed(.color) else { return }
    let previous=colorSession
    colorSession=nil
    previous?.cancel()
    colorSession = ColorDragSession(host: self, effect: effect, items: items)
  }
  /// Exposed hand action for CH-C1, also used by numeric fields and reset controls.
  func setColor(effect: Effect, items: [TimelineItem], values: [String: ParamValue]) {
    do { try applyReporting(.named("Adjust " + effect.name, try ColorInspectorActions.set(effect: effect, items: items, values: values, project:project))) }
    catch { notice(error) }
  }
  func addColorWheels() { addColorCorrection(kind:"color_wheels") }
  func addColorCorrection(kind:String) {
    do {
      let (op,id)=try ColorEdits.add(kind:kind,items:selection,project:project)
      try applyReporting(.named("Add " + (kind == "hue_sat_curves" ? "Hue/Saturation Curves" : kind == "color_curves" ? "Color Curves" : kind == "conversion" ? "Edit Better Conversion" : "Color Wheels"),op))
      root.inspector.selectEffect(id)
    } catch { notice(error) }
  }
  func setCameraLog(_ profile: InputProfile?) {
    let plan = ColorInspectorActions.inputProfile(project: project, selection: selection, profile: profile)
    do {
      try applyReporting(plan.0)
      if plan.disabled > 0 { notice(EditError.invalid("Camera log changed: incompatible LUTs kept and disabled (\(plan.disabled)).")) }
    } catch { notice(error) }
  }
}

/// A rounded display can equal newly typed text while the stored value differs.
/// Only the field editor's real change notification authorizes a numeric commit.
@MainActor final class ColorNumberField: NSTextField, NSTextFieldDelegate {
  private var edited=false
  override init(frame:NSRect) { super.init(frame:frame);delegate=self }
  required init?(coder:NSCoder) { fatalError("Programmatic colour number") }
  func controlTextDidBeginEditing(_ notification:Notification) { edited=false }
  func controlTextDidChange(_ notification:Notification) {
    if notification.object as? NSTextField === self { edited=true }
  }
  func resetEditTracking() { edited=false }
  func consumeEdit() -> Bool { let result=edited;edited=false;return result }
}

/// Relative tracking owns the gesture. NSSlider's cell never snaps the stored value.
@MainActor final class ColorPreviewSlider: NSSlider {
  var began: (() -> Void)?, changed: ((Double) -> Void)?, ended: ((Bool) -> Void)?, reset: (() -> Void)?
  var actualValue: Double = 0
  private var gesture: ColorPointerGesture?, started = false, cancelled = false, resetOnRelease = false
  override func mouseDown(with event: NSEvent) {
    guard isEnabled else { return }
    cancelled=false; started=false; resetOnRelease=event.clickCount >= 2
    let point=convert(event.locationInWindow,from:nil)
    let travel=max(1,bounds.width-18)
    gesture=ColorPointerGesture(origin: point,
      kind: .scalar(initial:actualValue,unitsPerPoint:(maxValue-minValue)/Double(travel),range:minValue...maxValue),
      fine:event.modifierFlags.contains(.option))
    // No begin, cell tracking, mutation or reset happens on the press.
  }
  override func mouseDragged(with event: NSEvent) { update(convert(event.locationInWindow,from:nil)) }
  override func mouseUp(with event: NSEvent) {
    guard gesture != nil else { return }
    if resetOnRelease, !cancelled { gesture=nil; resetOnRelease=false; reset?(); return }
    update(convert(event.locationInWindow,from:nil))
    let commit = !cancelled && gesture?.changed == true
    gesture=nil
    if started { ended?(commit) }
    started=false
  }
  override func cancelOperation(_ sender: Any?) { cancelTracking() }
  func cancelTracking() {
    cancelled=true
    if started { started=false; ended?(false) }
    gesture=nil; resetOnRelease=false
  }
  private func update(_ point: CGPoint) {
    guard !cancelled, !resetOnRelease, var gesture,
      let next=gesture.update(point), let value=next["value"] else { return }
    self.gesture=gesture
    guard gesture.changed || started else { return }
    if !started { started=true; began?() }
    actualValue=value; doubleValue=value
    changed?(value)
  }
}
