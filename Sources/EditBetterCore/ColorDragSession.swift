import Foundation
@MainActor public protocol ColorDragHost: AnyObject {
  var viewerContextGeneration: UInt64 { get }
  var mutationsAllowed: Bool { get }
  var project: Project { get }
  var colorDragCommittedProject: Project { get }
  func colorPreviewChanged()
  func colorDragCancelled(_ reason: String)
  func retainColorPreviewUntilDisplay(_ keys: [ColorPreviewStore.Key])
  func discardColorPreview(_ keys: [ColorPreviewStore.Key])
  func colorPreviewEnded()
  func colorDragApply(_ op: EditOperation) throws
  func colorDragNotice(_ error: Error)
  func colorDragWillFinish(commit: Bool)
  func colorDragEnded(committed: Bool)
}
@MainActor public final class ColorDragSession {
  public private(set) weak var host: (any ColorDragHost)?
  public let effect: Effect, items: [TimelineItem]
  public private(set) var context: UInt64
  public var previewKeys: [ColorPreviewStore.Key] { ColorInspectorActions.targets(effect: effect, items: items).map { ColorPreviewStore.Key(itemID: $0.0, effectID: $0.1) } }
  public func rebase(generation: UInt64) { context = generation }
  private var values: [String: ParamValue] = [:]
  private var finished = false
  public init(host: any ColorDragHost, effect: Effect, items: [TimelineItem]) {
    self.host = host; self.effect = effect; self.items = items
    context = host.viewerContextGeneration
  }
  public func preview(_ changed: [String: ParamValue]) {
    guard !finished else { return }
    guard let w=host else { cancel(); return }
    guard w.viewerContextGeneration == context, w.mutationsAllowed else {
      cancel(); w.colorDragCancelled("editing availability or the displayed context changed"); return
    }
    do {
      var next = values; next.merge(changed) { _, new in new }
      _ = try ColorInspectorActions.set(effect: effect, items: items, values: next, project:w.project)
      var entries: [(ColorPreviewStore.Key, Effect)] = []
      for (itemID, effectID) in ColorInspectorActions.targets(effect: effect, items: items) {
        guard var own = items.first(where: { $0.id == itemID })?.effects.first(where: { $0.id == effectID }) else { continue }
        for path in next.keys.sorted() { own = try EffectPath.set(own, path: path, value: next[path]!) }
        entries.append((.init(itemID:itemID,effectID:effectID), own))
      }
      ColorPreviewStore.shared.setAll(entries)
      values = next
      w.colorPreviewChanged()
    } catch { w.colorDragNotice(error) }
  }
  public func finish(commit: Bool) {
    guard !finished else { return }; finished = true
    guard let w = host else { return }
    w.colorDragWillFinish(commit:commit)
    var committed = false
    if commit, w.viewerContextGeneration == context, !values.isEmpty {
      do {
        let before = w.colorDragCommittedProject
        w.retainColorPreviewUntilDisplay(previewKeys)
        try w.colorDragApply(.named("Adjust " + effect.name,
          try ColorInspectorActions.set(effect: effect, items: items, values: values, project:w.project)))
        committed = before != w.colorDragCommittedProject
      } catch { w.colorDragNotice(error) }
    }
    if !committed { w.discardColorPreview(previewKeys); w.colorPreviewEnded() }
    // On commit the preview and settled surface stay until their replacement lands.
    w.colorDragEnded(committed:committed)
  }
  public func cancel() { finish(commit: false) }
}
