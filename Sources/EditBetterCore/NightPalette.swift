import CoreGraphics
import CoreText
import Foundation

/// DoBetter Night (Chris's pick, 11/9/2026): the ONE source of every interface color and the two font roles.
///
/// Interface only. Picture colors are separate and must never read from here:
/// `TitleTemplates.gold/navy/blue` (KitModel.swift) color the rendered titles and exports.
/// Functional status colors (waveform ink, masks, retime bar, offline red, keyed-value orange,
/// the official Claude orange) also keep their own tokens.
///
/// Core has no AppKit: colors are sRGB `CGColor`s. In the app use `NSColor(cgColor: Night.panel)!`
/// and `Night.brandFont(size:) as NSFont`.
public enum Night {
  public static func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(
      srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
      blue: CGFloat(hex & 255) / 255, alpha: alpha)
  }

  // Surfaces, darkest first.
  /// Viewer and scopes surround. Pure black so nothing tints the picture he is judging.
  public static let black = color(0x000000)
  /// Window and root background; text-entry wells.
  public static let ground = color(0x0A111C)
  /// Panes: browser, inspector, timeline background, lower-right pane.
  public static let panel = color(0x0E1726)
  /// Raised pieces: round buttons, chat bubbles, hovered rows.
  public static let raised = color(0x152238)

  // Lines.
  /// Pane edges and row separators (replaces boxed rows).
  public static let hairline = color(0x1D2C45)
  /// Control outlines and slider tracks.
  public static let hairlineStrong = color(0x2A3D5E)

  // Text and icons.
  /// Primary text: names, values, the word "Claude".
  public static let text = color(0xE9EEF6)
  /// Icon buttons and row labels.
  public static let textControl = color(0xC7D3E6)
  /// Section labels and secondary text.
  public static let textSecondary = color(0x93A4BD)
  /// Selected or emphasized text on a colored ground.
  public static let white = color(0xFFFFFF)

  // Blue family (interface accent).
  public static let blue = color(0x4C9DF0)
  public static let blueDeep = color(0x1666BA)
  public static let blueLight = color(0x8CC2FF)

  // Timeline clips.
  /// Clip body.
  public static let clip = color(0x0F2F57)
  /// Second clip body tone (alternate lane or role).
  public static let clipAlt = color(0x123A6B)
  /// Brighter clip body (the selected clip in the mockup).
  public static let clipBright = color(0x1B4F8F)
  /// Clip top stripe (2 pt); `blueLight` on the bright body.
  public static let clipStripe = blue
  /// Dimmed mark on a clip.
  public static let clipMuted = color(0x4C6A94)

  // Gold: the plus, the playhead, selection. One accent, used sparingly.
  public static let gold = color(0xFCBC04)
  /// Ink drawn on top of gold.
  public static let onGold = color(0x06101D)

  // Fonts. Two roles only: Sora for the name and section labels, the system font for everything else.
  /// The app name in the top bar (mockup: Sora 700, 17 pt, tracking -0.3).
  public static func brandFont(size: CGFloat) -> CTFont { sora("Sora-Bold", size) }
  /// Section labels (mockup: Sora 600, 10.5 pt, uppercase, tracking 1.2) and small Sora labels (12 pt).
  public static func labelFont(size: CGFloat) -> CTFont { sora("Sora-SemiBold", size) }
  public static let brandTracking: CGFloat = -0.3
  public static let labelTracking: CGFloat = 1.2
  public static let labelSize: CGFloat = 10.5

  /// The gold plus after the name, as drawn in the DoBetter logo (box 1093 x 1094, y down).
  public static let plusBox = CGSize(width: 1093, height: 1094)
  public static func plusPath(in rect: CGRect) -> CGPath {
    let sx = rect.width / plusBox.width, sy = rect.height / plusBox.height
    let points: [(CGFloat, CGFloat)] = [
      (373, 0), (721, 0), (721, 384), (1093, 384), (1093, 713), (721, 713),
      (721, 1094), (373, 1094), (373, 713), (0, 713), (0, 384), (373, 384),
    ]
    let path = CGMutablePath()
    for (index, point) in points.enumerated() {
      let p = CGPoint(x: rect.minX + point.0 * sx, y: rect.minY + point.1 * sy)
      if index == 0 { path.move(to: p) } else { path.addLine(to: p) }
    }
    path.closeSubpath()
    return path
  }

  /// Bundled Sora only (same folder the title renderer uses); falls back to the system font if the file is missing.
  private static func sora(_ name: String, _ size: CGFloat) -> CTFont {
    let url = BundledFonts.directory.appendingPathComponent(name + ".ttf")
    if let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
      let descriptor = descriptors.first
    {
      return CTFontCreateWithFontDescriptor(descriptor, size, nil)
    }
    return CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
  }
}
