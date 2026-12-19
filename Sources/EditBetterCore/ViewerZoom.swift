import CoreGraphics

// VZOOM (10/8): Final Cut's viewer Zoom pop-up, Fit, Command-Plus/Minus, Shift-Z and panning while zoomed.
// Source: Apple, Final Cut Pro User Guide, "Zoom in to the viewer in Final Cut Pro for Mac". The zoom level is view
// state only ("no effect on the output media file"): nothing here touches the project, the colour math or an export.
// Pure math (no AppKit): ViewerView, Workspace+ViewerZoom and ebcheck VZOOM are the only callers.
// Coordinates: viewer points, y up (an unflipped NSView), origin at the viewer's bottom-left.

/// D1 (foreman default; the guide does not list the percentages): the pop-up's levels, ascending, as a fraction of
/// full resolution (1 = 100% = one source pixel per backing pixel, D2).
public enum ViewerZoomLevel {
  public static let levels: [Double] = [0.125, 0.25, 0.5, 1, 2, 4]
  /// "12.5%", "25%", "100%", "400%".
  public static func title(_ level: Double) -> String {
    let percent = level * 100
    return percent == percent.rounded() ? "\(Int(percent))%" : "\(percent)%"
  }
}

public struct ViewerZoomState: Equatable, Sendable {
  public enum Mode: Equatable, Sendable {
    case fit
    case level(Double)
    public var isFit: Bool { self == .fit }
    public var title: String {
      switch self {
      case .fit: return "Fit"
      case .level(let z): return ViewerZoomLevel.title(z)
      }
    }
  }
  public var mode: Mode
  /// The picture centre minus the viewer centre, in points (y up). Always clamped (ViewerZoom.clampPan); 0 in Fit.
  public var pan: CGPoint
  public init(mode: Mode = .fit, pan: CGPoint = .zero) { self.mode = mode; self.pan = pan }
}

public enum ViewerZoom {
  /// The displayed scale in Fit: backing pixels per project pixel (the aspect fit of the project into the viewer).
  public static func fitScale(project: CGSize, viewerBacking: CGSize) -> Double {
    guard project.width > 0, project.height > 0 else { return 1 }
    return Double(min(viewerBacking.width / project.width, viewerBacking.height / project.height))
  }

  /// D1: Command-= goes to the next level above the CURRENT displayed scale, Command-- to the next below
  /// (from Fit, the first level strictly above / below the fit scale). At either end nothing changes.
  public static func step(_ mode: ViewerZoomState.Mode, fitScale: Double, up: Bool) -> ViewerZoomState.Mode {
    let current: Double
    switch mode {
    case .fit: current = fitScale
    case .level(let z): current = z
    }
    let levels = ViewerZoomLevel.levels
    if up, let next = levels.first(where: { $0 > current }) { return .level(next) }
    if !up, let next = levels.last(where: { $0 < current }) { return .level(next) }
    return mode
  }

  /// The backing size the viewer renders for: `viewerBacking` unchanged at EVERY zoom (fix round 1, P1-a, replaces
  /// D8's project × min(z, 1)). The player, skim, settle and live-preview renders are also the scopes' input, so a
  /// zoom-dependent render size changed the scope readings. Zoom is a layer operation only; at rest the settled
  /// original (full project size) supplies the 1:1 detail. The caller still applies ViewerConfiguration.renderSize.
  public static func renderBacking(project: CGSize, viewerBacking: CGSize, zoom: ViewerZoomState.Mode) -> CGSize {
    viewerBacking  // fix round 1 (P1-a): every zoom renders exactly as Fit, so the scopes' input never follows the zoom
  }

  /// The picture's size in points at a level (D2: 100% = one source pixel per backing pixel).
  public static func pictureSize(project: CGSize, backingScale: CGFloat, level z: Double) -> CGSize {
    let scale = max(backingScale, 0.0001)
    return CGSize(width: project.width * CGFloat(z) / scale, height: project.height * CGFloat(z) / scale)
  }

  /// D5: on an axis where the picture is larger than the viewer it always covers the viewer; on an axis where it is
  /// smaller (or equal) it is centred.
  public static func clampPan(_ pan: CGPoint, picture: CGSize, viewer: CGSize) -> CGPoint {
    func axis(_ p: CGFloat, _ picture: CGFloat, _ viewer: CGFloat) -> CGFloat {
      guard picture > viewer else { return 0 }
      let limit = (picture - viewer) / 2
      return min(max(p, -limit), limit)
    }
    return CGPoint(x: axis(pan.x, picture.width, viewer.width), y: axis(pan.y, picture.height, viewer.height))
  }

  /// The picture's rect in viewer points (y up). Fit = today's aspect-fit rect exactly (the Viewer.swift fallback
  /// formula: scale = min(w/pw, h/ph), centred). A level = pictureSize centred plus the clamped pan, its origin snapped
  /// to the screen's backing-pixel grid so 100% maps one source pixel onto one backing pixel with no resampling.
  /// `backingOrigin` = the viewer's own origin in window backing pixels (a viewer can sit at a fractional pixel; the grid
  /// is the window's, measured 10/8 in the live window: unsnapped, a 1-px checker at 100% showed 102/153 instead of 0/255).
  public static func pictureRect(project: CGSize, viewerPoints: CGSize, backingScale: CGFloat,
    zoom: ViewerZoomState.Mode, pan: CGPoint, backingOrigin: CGPoint = .zero) -> CGRect
  {
    guard project.width > 0, project.height > 0 else { return CGRect(origin: .zero, size: viewerPoints) }
    switch zoom {
    case .fit:
      let scale = min(viewerPoints.width / project.width, viewerPoints.height / project.height)
      return CGRect(
        x: (viewerPoints.width - project.width * scale) / 2, y: (viewerPoints.height - project.height * scale) / 2,
        width: project.width * scale, height: project.height * scale)
    case .level(let z):
      let size = pictureSize(project: project, backingScale: backingScale, level: z)
      let p = clampPan(pan, picture: size, viewer: viewerPoints)
      let scale = max(backingScale, 0.0001)
      func snap(_ v: CGFloat, _ o: CGFloat) -> CGFloat { ((v * scale + o).rounded() - o) / scale }
      return CGRect(
        x: snap((viewerPoints.width - size.width) / 2 + p.x, backingOrigin.x),
        y: snap((viewerPoints.height - size.height) / 2 + p.y, backingOrigin.y),
        width: size.width, height: size.height)
    }
  }

  /// D4 navigation box: the whole frame drawn `width` points wide at the project aspect; the red box is the visible
  /// part of the picture (picture ∩ viewer) mapped into it. Both rects are in the navigator's own coordinates (y up).
  public static func navigatorRects(project: CGSize, viewer: CGSize, picture: CGRect, width: CGFloat = 160)
    -> (navigator: CGRect, red: CGRect)
  {
    guard project.width > 0, project.height > 0, picture.width > 0, picture.height > 0 else { return (.zero, .zero) }
    let nav = CGRect(x: 0, y: 0, width: width, height: width * project.height / project.width)
    let visible = picture.intersection(CGRect(origin: .zero, size: viewer))
    guard !visible.isNull else { return (nav, .zero) }
    let sx = nav.width / picture.width, sy = nav.height / picture.height
    return (nav, CGRect(
      x: (visible.minX - picture.minX) * sx, y: (visible.minY - picture.minY) * sy,
      width: visible.width * sx, height: visible.height * sy))
  }

  /// Whether the navigator shows (D4): the picture is larger than the viewer on some axis.
  public static func needsNavigator(picture: CGSize, viewer: CGSize) -> Bool {
    picture.width > viewer.width + 0.001 || picture.height > viewer.height + 0.001
  }

  /// Dragging the red box by `d` navigator points moves the visible part by d × picture/navigator, so the picture
  /// itself (the pan) moves the opposite way.
  public static func panDelta(navigatorDrag d: CGPoint, picture: CGSize, navigator: CGSize) -> CGPoint {
    guard navigator.width > 0, navigator.height > 0 else { return .zero }
    return CGPoint(x: -d.x * picture.width / navigator.width, y: -d.y * picture.height / navigator.height)
  }

  /// Changing level keeps the image point under the viewer centre: the pan scales with the picture.
  public static func rescaledPan(_ pan: CGPoint, from old: ViewerZoomState.Mode, to new: ViewerZoomState.Mode) -> CGPoint {
    guard case .level(let a) = old, case .level(let b) = new, a > 0 else { return .zero }
    let k = CGFloat(b / a)
    return CGPoint(x: pan.x * k, y: pan.y * k)
  }
}
