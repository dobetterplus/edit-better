import AppKit
import EditBetterCore

@MainActor final class AppearanceView: NSViewController {
  weak var workspace: Workspace?
  let height = NSSlider(value: 64, minValue: 32, maxValue: 240, target: nil, action: nil)
  let amplitude = NSSlider(value: 1, minValue: 0.25, maxValue: 4, target: nil, action: nil)
  let info = NSTextField(labelWithString: "Clip Height")
  init(_ workspace: Workspace) {
    self.workspace = workspace
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError("Programmatic appearance") }
  override func loadView() {
    view = NSView(frame: CGRect(x: 0, y: 0, width: 480, height: 330))
    view.wantsLayer=true;view.layer?.backgroundColor=Night.panel
    info.textColor=NSColor(cgColor:Night.text)!
    let longest =
      ClipAppearanceMode.allCases.map {
        NSString(string: "\($0.title)   ⌃⌥\($0.rawValue)").size(withAttributes: [
          .font: NSFont.systemFont(ofSize: NSFont.systemFontSize)
        ]).width
      }.max() ?? 400
    view.setFrameSize(NSSize(width: max(480, longest + 32), height: 330))
    preferredContentSize = view.frame.size
    let contentWidth = view.frame.width - 32
    info.frame = CGRect(x: 16, y: 247, width: contentWidth, height: 20)
    view.addSubview(info)
    height.frame = CGRect(x: 16, y: 216, width: contentWidth, height: 24)
    height.target = self
    height.action = #selector(heightChanged)
    height.isContinuous = false
    height.doubleValue = workspace?.project.clipAppearance.height ?? 64
    view.addSubview(height)
    for (n, mode) in ClipAppearanceMode.allCases.enumerated() {
      let button = NSButton(
        radioButtonWithTitle: "\(mode.title)   ⌃⌥\(mode.rawValue)", target: self,
        action: #selector(modeChanged(_:)))
      button.frame = CGRect(x: 16, y: 183 - CGFloat(n) * 27, width: contentWidth, height: 24)
      button.tag = mode.rawValue
      button.state = workspace?.project.clipAppearance.mode == mode ? .on : .off
      view.addSubview(button)
    }
    let gainLabel = NSTextField(labelWithString: "Amplitude zoom (display only)")
    gainLabel.textColor=NSColor(cgColor:Night.text)!
    gainLabel.frame = CGRect(x: 16, y: 298, width: contentWidth, height: 20)
    view.addSubview(gainLabel)
    amplitude.frame = CGRect(x: 16, y: 270, width: contentWidth, height: 24)
    amplitude.isContinuous = false
    amplitude.target = self
    amplitude.action = #selector(amplitudeChanged)
    view.addSubview(amplitude)
    let hint = NSTextField(labelWithString: "⌃⌥↑ / ↓: more waveform / more filmstrip")
    hint.textColor=NSColor(cgColor:Night.textSecondary)!
    hint.font = .systemFont(ofSize: 11)
    hint.frame = CGRect(x: 16, y: 9, width: contentWidth, height: 20)
    view.addSubview(hint)
    refresh()
  }
  func refresh() {
    guard isViewLoaded, let a = workspace?.project.clipAppearance else { return }
    height.doubleValue = a.height
    amplitude.doubleValue = a.waveformScale
    info.stringValue = "Clip Height  \(Int(a.height))"
    for button in view.subviews.compactMap({ $0 as? NSButton }) {
      button.state = button.tag == a.mode.rawValue ? .on : .off
    }
  }
  @objc func amplitudeChanged() {
    guard let w = workspace else { return }
    var a = w.project.clipAppearance
    a.waveformScale = amplitude.doubleValue
    w.apply(.appearance(a))
  }
  @objc func heightChanged() {
    guard let w = workspace else { return }
    var a = w.project.clipAppearance
    a.height = height.doubleValue.rounded()
    info.stringValue = "Clip Height  \(Int(a.height))"
    w.apply(.appearance(a))
  }
  @objc func modeChanged(_ sender: NSButton) {
    guard let w = workspace, let mode = ClipAppearanceMode(rawValue: sender.tag) else { return }
    var a = w.project.clipAppearance
    a.mode = mode
    w.apply(.appearance(a))
    for button in view.subviews.compactMap({ $0 as? NSButton }) {
      button.state = button.tag == sender.tag ? .on : .off
    }
  }
}
