import CoreGraphics
import Foundation

public enum ClipAppearanceMode: Int, Codable, CaseIterable, Sendable {
  case waveforms = 1
  case waveformsAndSmallFilmstrips, equal, filmstripsAndSmallWaveforms, filmstrips, labels
  public var title: String {
    switch self {
    case .waveforms: return "Large waveforms only"
    case .waveformsAndSmallFilmstrips: return "Large waveforms + small filmstrips"
    case .equal: return "Equal filmstrips and waveforms"
    case .filmstripsAndSmallWaveforms: return "Large filmstrips + small waveforms"
    case .filmstrips: return "Large filmstrips only"
    case .labels: return "Clip labels only"
    }
  }
}
public struct ClipAppearance: Codable, Equatable, Sendable {
  public var height: Double = 64
  public var mode: ClipAppearanceMode = .filmstripsAndSmallWaveforms
  public var waveformScale: Double = 1
  public init(height: Double = 64, mode: ClipAppearanceMode = .filmstripsAndSmallWaveforms, waveformScale: Double = 1) {
    self.height = height
    self.mode = mode
    self.waveformScale = waveformScale
  }
  public func validate() throws {
    guard height.isFinite, (32...240).contains(height), waveformScale.isFinite,
      (0.25...4).contains(waveformScale)
    else {
      throw EditError.invalid("Invalid clip appearance")
    }
  }
  public var pitch: CGFloat { CGFloat(height) + 14 }
  public func regions(_ rect: CGRect) -> (label: CGRect, filmstrip: CGRect, waveform: CGRect) {
    let label = CGRect(x: rect.minX, y: rect.minY, width: rect.width,
      height: mode == .labels ? rect.height : max(14, rect.height * 0.20))
    let content = max(0, rect.height - label.height)
    let fraction: CGFloat
    switch mode {
    case .waveforms: fraction = 1
    case .waveformsAndSmallFilmstrips: fraction = 0.75
    case .equal: fraction = 0.5
    case .filmstripsAndSmallWaveforms: fraction = 0.40
    case .filmstrips, .labels: fraction = 0
    }
    let waveHeight = content * fraction
    let filmHeight = mode == .labels ? 0 : content - waveHeight
    return (
      label, CGRect(x: rect.minX, y: label.maxY, width: rect.width, height: filmHeight),
      CGRect(x: rect.minX, y: rect.maxY - waveHeight, width: rect.width, height: waveHeight)
    )
  }
  public func applying(_ command: EditorCommand) -> ClipAppearance? {
    var copy = self
    switch command {
    case .appearance1: copy.mode = .waveforms
    case .appearance2: copy.mode = .waveformsAndSmallFilmstrips
    case .appearance3: copy.mode = .equal
    case .appearance4: copy.mode = .filmstripsAndSmallWaveforms
    case .appearance5: copy.mode = .filmstrips
    case .appearance6: copy.mode = .labels
    case .waveformLarger: copy.mode = ClipAppearanceMode(rawValue: max(1, mode.rawValue - 1))!
    case .waveformSmaller: copy.mode = ClipAppearanceMode(rawValue: min(6, mode.rawValue + 1))!
    default: return nil
    }
    return copy
  }
}
