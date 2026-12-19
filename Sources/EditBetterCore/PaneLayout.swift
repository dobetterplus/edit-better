import CoreGraphics
import Foundation

public struct EditorPaneLayout: Sendable {
  public var top: CGRect, browser: CGRect, middle: CGRect, scope: CGRect, viewer: CGRect,
    inspector: CGRect, timeline: CGRect, ruler: CGRect
  /// The lower-right pane (Effects, Transitions or Claude); `.zero` while closed (LP-02).
  public var lowerPane: CGRect = .zero
  /// Window-content points, y down: the viewer row starts under the 44 pt title row; `topFraction`
  /// is a share of the height minus 108 pt of fixed chrome; the viewer row never drops below 180 pt
  /// and always leaves 145 pt for the control row, ruler, timeline and status line.
  public static let rowTop: CGFloat = 44, splitChrome: CGFloat = 108, minimumTop: CGFloat = 180,
    minimumBelow: CGFloat = 145
  /// Top of the timeline control row (4 pt under the viewer row).
  public var controlsY: CGFloat { top.maxY + 4 }
  /// The grab strip on the viewer/timeline line.
  public var divider: CGRect { EditorDivider.strip(boundary: top.maxY, width: top.width) }
  public static func make(
    size: CGSize, scopesVisible: Bool, topFraction: CGFloat = 0.60,
    browserWidth: CGFloat = 320, inspectorWidth: CGFloat = 228, scopeWidth: CGFloat = 220,
    lowerPane: LowerPane? = nil, lowerPaneWidth: CGFloat = LowerPaneGeometry.defaultWidth
  ) throws -> EditorPaneLayout {
    guard size.width >= 1000, size.height >= 650 else {
      throw EditError.invalid("Editor requires at least 1000×650")
    }
    let h = max(
      minimumTop,
      min(size.height - rowTop - minimumBelow, (size.height - splitChrome) * topFraction))
    let divider: CGFloat = 1
    let minimumMiddle: CGFloat = scopesVisible ? 541 : 320
    let iw = max(200, min(inspectorWidth, size.width - 200 - minimumMiddle - 2 * divider))
    let bw = max(200, min(browserWidth, size.width - iw - minimumMiddle - 2 * divider))
    let mw = size.width - bw - iw - 2 * divider
    let sw = scopesVisible ? max(220, min(scopeWidth, mw - 321)) : 0
    // LP-02/LP-03: the pane takes width from the ruler + timeline column only; the control row and the viewer row never move.
    let pane = lowerPane == nil ? 0 : LowerPaneGeometry.clampWidth(lowerPaneWidth, windowWidth: size.width)
    let lowerWidth = lowerPane == nil ? size.width : size.width - pane - divider
    let lowerTop = 48 + h + 35
    let lowerBottom = size.height - 32
    var plan = EditorPaneLayout(
      top: CGRect(x: 0, y: rowTop, width: size.width, height: h),
      browser: CGRect(x: 0, y: 0, width: bw, height: h),
      middle: CGRect(x: bw + divider, y: 0, width: mw, height: h),
      scope: CGRect(x: 0, y: 0, width: sw, height: h),
      viewer: CGRect(
        x: sw + (scopesVisible ? divider : 0), y: 0, width: mw - sw - (scopesVisible ? divider : 0),
        height: h),
      inspector: CGRect(x: size.width - iw, y: 0, width: iw, height: h),
      timeline: CGRect(
        x: 0, y: lowerTop + TimelineLayout.ruler, width: lowerWidth,
        height: size.height - lowerTop - 32 - TimelineLayout.ruler),
      ruler: CGRect(x: 0, y: lowerTop, width: lowerWidth, height: TimelineLayout.ruler))
    if lowerPane != nil {
      plan.lowerPane = CGRect(x: lowerWidth + divider, y: lowerTop, width: pane, height: lowerBottom - lowerTop)
    }
    return plan
  }
  /// `lowerPaneOpen` (LP-04): with the pane open the ruler and timeline need only 560 pt, and a "lowerPane" rect
  /// must be >= 300 x 80, start 1 pt right of the timeline, share the ruler's top and end at `lowerRegionBottom`
  /// (the Video Animation strip's bottom while it shows, else the timeline's). `captionStrip` (LP-10, WO-08): a
  /// strip of that height between ruler and timeline; 0 = today's "ruler sits directly above the timeline".
  public static func validate(
    _ panes: [String: CGRect], scopesVisible: Bool, lowerPaneOpen: Bool = false,
    lowerRegionBottom: CGFloat? = nil, captionStrip: CGFloat = 0
  ) throws {
    let wide: CGFloat = lowerPaneOpen ? LowerPaneGeometry.minimumTimelineWidth : 800
    let minimum: [String: CGSize] = [
      "browser": CGSize(width: 200, height: 180), "scope": CGSize(width: 220, height: 180),
      "viewer": CGSize(width: 320, height: 180), "inspector": CGSize(width: 200, height: 180),
      "timeline": CGSize(width: wide, height: 80), "ruler": CGSize(width: wide, height: 20),
    ]
    for name in minimum.keys.sorted() where name != "scope" || scopesVisible {
      guard let r = panes[name], r.width.isFinite, r.height.isFinite,
        r.width >= minimum[name]!.width - 0.5, r.height >= minimum[name]!.height - 0.5
      else {
        throw EditError.invalid(
          "Pane \(name) collapsed/below minimum: \(String(describing:panes[name]))")
      }
    }
    guard captionStrip.isFinite, captionStrip >= 0 else { throw EditError.invalid("Caption strip height must be finite and not negative") }
    guard let ruler = panes["ruler"], let timeline = panes["timeline"],
      abs(ruler.maxY + captionStrip - timeline.minY) < 0.5
    else {
      throw EditError.invalid(captionStrip == 0 ? "Ruler must sit directly above timeline" : "Ruler, caption strip and timeline must sit one above the other")
    }
    if lowerPaneOpen {
      guard let pane = panes["lowerPane"], pane.minX.isFinite, pane.minY.isFinite, pane.width.isFinite, pane.height.isFinite,
        pane.width >= LowerPaneGeometry.minimumWidth - 0.5, pane.height >= 80 - 0.5
      else { throw EditError.invalid("Lower pane collapsed/below minimum: \(String(describing: panes["lowerPane"]))") }
      guard abs(pane.minX - (timeline.maxX + 1)) < 0.5 else { throw EditError.invalid("Lower pane must start 1 pt right of the timeline") }
      guard abs(pane.minY - ruler.minY) < 0.5 else { throw EditError.invalid("Lower pane must share the ruler's top") }
      let bottom = lowerRegionBottom ?? timeline.maxY
      guard abs(pane.maxY - bottom) < 0.5 else { throw EditError.invalid("Lower pane must end at the bottom of the lower region") }
    }
  }
  public var panes: [String: CGRect] {
    var all = [
      "browser": browser, "scope": scope, "viewer": viewer, "inspector": inspector,
      "timeline": timeline, "ruler": ruler,
    ]
    if lowerPane != .zero { all["lowerPane"] = lowerPane }
    return all
  }
}

/// Which pane is open in the lower right, beside the timeline (WO-06 amendment). nil = none.
public enum LowerPane: String, Codable, Sendable, CaseIterable {
  case effects, transitions, claude
  /// Pressing the open pane's icon closes it; pressing another opens that one (LP-01).
  public static func toggle(current: LowerPane?, pressed: LowerPane) -> LowerPane? { current == pressed ? nil : pressed }
  /// LP-09: Command-5 = Effects, Control-Command-5 = Transitions, Control-Option-C = Claude. Nothing else.
  public static func key(for key: EditorKey) -> LowerPane? {
    switch (key.key, key.modifiers) {
    case ("5", [.command]): return .effects
    case ("5", [.control, .command]): return .transitions
    case ("c", [.control, .option]): return .claude
    default: return nil
    }
  }
  public var title: String { self == .effects ? "Effects" : self == .transitions ? "Transitions" : "Claude" }
}

/// Widths for the lower-right pane (LP-03).
public enum LowerPaneGeometry {
  public static let defaultWidth: CGFloat = 400, minimumWidth: CGFloat = 300, minimumTimelineWidth: CGFloat = 560
  /// Pane width limits at a window width: 300 up to min(window - 560 - 1, half the window). The window is at least 1000 wide.
  public static func limits(windowWidth: CGFloat) -> ClosedRange<CGFloat> {
    guard windowWidth.isFinite else { return minimumWidth...minimumWidth }
    let top = max(minimumWidth, min(windowWidth - minimumTimelineWidth - 1, windowWidth * 0.5))
    return minimumWidth...top
  }
  /// A requested width fitted to the window. Non-finite requests fall back to the default width.
  public static func clampWidth(_ requested: CGFloat, windowWidth: CGFloat) -> CGFloat {
    let range = limits(windowWidth: windowWidth)
    let value = requested.isFinite ? requested : defaultWidth
    return min(range.upperBound, max(range.lowerBound, value))
  }
  /// The vertical grab strip on the timeline/pane line: 10 pt wide centred on the 1 pt divider.
  public static let stripWidth: CGFloat = 10
  public static func strip(pane: CGRect) -> CGRect {
    CGRect(x: pane.minX - 0.5 - stripWidth / 2, y: pane.minY, width: stripWidth, height: pane.height)
  }
  /// Pane width for a pointer x (window-content points); `grabOffset` = pointer x minus the pane's left edge at mouse-down.
  public static func width(pointerX: CGFloat, grabOffset: CGFloat, windowWidth: CGFloat) -> CGFloat {
    clampWidth(windowWidth - (pointerX - grabOffset), windowWidth: windowWidth)
  }
}

/// Which lower pane is open and how wide: remembered across launches in its own defaults key (LP-06).
public struct LowerPaneMemory: Equatable, Sendable {
  public var open: LowerPane?, width: CGFloat
  public init(open: LowerPane?, width: CGFloat) { self.open = open; self.width = width }
  public static let standard = LowerPaneMemory(open: nil, width: LowerPaneGeometry.defaultWidth)
  public static let key = "EditBetterLowerPane"
  /// Same gate as the pane sizes: tests, self-tests, --snapshot and --live-capture never touch Chris's pane.
  public static func store(environment: [String: String], arguments: [String]) -> UserDefaults? {
    EditorLayoutMemory.store(environment: environment, arguments: arguments)
  }
  /// The saved pane, or `standard` when none is saved, the version is wrong or a value is unreadable (never fails a launch).
  public static func load(from defaults: UserDefaults) -> LowerPaneMemory {
    guard let saved = defaults.dictionary(forKey: key), (saved["version"] as? NSNumber)?.intValue == 1 else { return standard }
    var open: LowerPane?
    if let raw = saved["open"] as? String {
      if raw == "none" { open = nil } else if let pane = LowerPane(rawValue: raw) { open = pane } else { return standard }
    } else { return standard }
    var width = LowerPaneGeometry.defaultWidth
    if let number = saved["width"] as? NSNumber, number.doubleValue.isFinite {
      width = CGFloat(min(5000, max(LowerPaneGeometry.minimumWidth, number.doubleValue)))
    }
    return LowerPaneMemory(open: open, width: width)
  }
  public func save(to defaults: UserDefaults) {
    defaults.set(["version": 1, "open": open?.rawValue ?? "none", "width": Double(width.isFinite ? width : LowerPaneGeometry.defaultWidth)], forKey: Self.key)
  }
}

/// The viewer/timeline line (Chris 10/4): a full-width grab strip centred on the bottom edge of
/// the viewer row. Dragging moves the line 1:1 with the pointer; double-click puts it back at 60 %.
public enum EditorDivider {
  /// Tall enough that boundary ±4 pt is strictly inside (AppKit excludes one edge when hit-testing);
  /// boundary ±6 pt stays with the viewer row above and the control row below.
  public static let stripHeight: CGFloat = 10
  public static let defaultFraction: CGFloat = 0.60
  public static let fractionLimits: ClosedRange<CGFloat> = 0.28...0.78
  public static func strip(boundary: CGFloat, width: CGFloat) -> CGRect {
    CGRect(x: 0, y: boundary - stripHeight / 2, width: width, height: stripHeight)
  }
  /// 28–78 %, narrowed to what the pane minimums actually allow at this window height, so the
  /// stored fraction is always where the line really is (no dead zone, no jump on the way back).
  public static func clamp(_ fraction: CGFloat, height: CGFloat) -> CGFloat {
    let limits = fractionLimits
    guard fraction.isFinite else { return defaultFraction }
    let usable = height - EditorPaneLayout.splitChrome
    guard usable > 0, height.isFinite else {
      return min(limits.upperBound, max(limits.lowerBound, fraction))
    }
    let lo = max(limits.lowerBound, EditorPaneLayout.minimumTop / usable)
    let hi = min(
      limits.upperBound,
      (height - EditorPaneLayout.rowTop - EditorPaneLayout.minimumBelow) / usable)
    guard lo <= hi else { return min(limits.upperBound, max(limits.lowerBound, fraction)) }
    return min(hi, max(lo, fraction))
  }
  /// The fraction that puts the line at `boundary` (window-content y, y down), clamped.
  public static func fraction(boundary: CGFloat, height: CGFloat) -> CGFloat {
    let usable = height - EditorPaneLayout.splitChrome
    guard usable > 0 else { return defaultFraction }
    return clamp((boundary - EditorPaneLayout.rowTop) / usable, height: height)
  }
  /// What a press on the strip does: the second click of a double-click resets, otherwise a drag
  /// starts that keeps the pointer's offset from the line.
  public static func press(clickCount: Int, pointerY: CGFloat, boundary: CGFloat) -> EditorDividerPress {
    clickCount >= 2
      ? .reset(defaultFraction) : .drag(EditorDividerDrag(pressY: pointerY, boundary: boundary))
  }
}
public enum EditorDividerPress: Equatable, Sendable {
  case drag(EditorDividerDrag), reset(CGFloat)
}
public struct EditorDividerDrag: Equatable, Sendable {
  /// Pointer y minus line y at mouse-down; kept for the whole drag so the line never jumps.
  public let grabOffset: CGFloat
  public init(pressY: CGFloat, boundary: CGFloat) { grabOffset = pressY - boundary }
  public func fraction(pointerY: CGFloat, height: CGFloat) -> CGFloat {
    EditorDivider.fraction(boundary: pointerY - grabOffset, height: height)
  }
}

/// The pane sizes Edit Better remembers between launches: one global layout, not per project.
public struct EditorLayoutMemory: Equatable, Sendable {
  public var topFraction: CGFloat, browserWidth: CGFloat, inspectorWidth: CGFloat, scopeWidth: CGFloat
  public init(topFraction: CGFloat, browserWidth: CGFloat, inspectorWidth: CGFloat, scopeWidth: CGFloat) {
    self.topFraction = topFraction
    self.browserWidth = browserWidth
    self.inspectorWidth = inspectorWidth
    self.scopeWidth = scopeWidth
  }
  public static let standard = EditorLayoutMemory(
    topFraction: EditorDivider.defaultFraction, browserWidth: 320, inspectorWidth: 330, scopeWidth: 220)
  public static let key = "EditBetterPaneLayout"
  /// Optional: a named defaults suite to remember the layout in instead of the app's own
  /// (lets a hand-driven test prove remembering without touching Chris's layout).
  public static let suiteVariable = "EDITBETTER_LAYOUT_SUITE"
  /// Tests must never read or change Chris's layout: no remembering under a test library, any
  /// EDITBETTER_*_SELFTEST, or an offscreen/live-capture launch. Those runs use the defaults.
  public static func persistenceAllowed(environment: [String: String], arguments: [String]) -> Bool {
    if environment["EDITBETTER_LIBRARY"] != nil { return false }
    if environment.keys.contains(where: { $0.hasPrefix("EDITBETTER_") && $0.hasSuffix("_SELFTEST") }) {
      return false
    }
    return !arguments.contains { argument in
      ["--snapshot", "--live-capture"].contains { argument == $0 || argument.hasPrefix($0 + "=") }
    }
  }
  /// Where to remember the layout, or nil when this launch must not read or write it.
  public static func store(environment: [String: String], arguments: [String]) -> UserDefaults? {
    // A named suite is test-only by construction, so it is honoured even under a test library
    // (hand drives always set EDITBETTER_LIBRARY); it can never be the app's own defaults.
    if let suite = environment[suiteVariable], !suite.isEmpty {
      guard suite != appDomain else { return nil }
      return UserDefaults(suiteName: suite)
    }
    guard persistenceAllowed(environment: environment, arguments: arguments) else { return nil }
    return .standard
  }
  static let appDomain = "com.chriscordon.editbetter"
  /// The saved layout, or nil when none is saved or it is unreadable.
  public static func load(from defaults: UserDefaults) -> EditorLayoutMemory? {
    guard let saved = defaults.dictionary(forKey: key),
      (saved["version"] as? NSNumber)?.intValue == 1
    else { return nil }
    func value(_ name: String, _ range: ClosedRange<Double>) -> CGFloat? {
      guard let number = saved[name] as? NSNumber else { return nil }
      let v = number.doubleValue
      return v.isFinite && range.contains(v) ? CGFloat(v) : nil
    }
    guard let fraction = value("topFraction", 0...1),
      let browser = value("browserWidth", 1...100_000),
      let inspector = value("inspectorWidth", 1...100_000),
      let scope = value("scopeWidth", 1...100_000)
    else { return nil }
    return EditorLayoutMemory(
      topFraction: fraction, browserWidth: browser, inspectorWidth: inspector, scopeWidth: scope)
  }
  public func save(to defaults: UserDefaults) {
    defaults.set(
      [
        "version": 1, "topFraction": Double(topFraction), "browserWidth": Double(browserWidth),
        "inspectorWidth": Double(inspectorWidth), "scopeWidth": Double(scopeWidth),
      ], forKey: Self.key)
  }
  /// Fitted to the window it is restored into: the line inside its clamp and the pane widths
  /// exactly what `EditorPaneLayout.make` shows at this size.
  public func clamped(to size: CGSize, scopesVisible: Bool) -> EditorLayoutMemory {
    var fitted = self
    fitted.topFraction = EditorDivider.clamp(topFraction, height: size.height)
    guard
      let plan = try? EditorPaneLayout.make(
        size: size, scopesVisible: scopesVisible, topFraction: fitted.topFraction,
        browserWidth: browserWidth, inspectorWidth: inspectorWidth, scopeWidth: scopeWidth)
    else { return fitted }
    fitted.browserWidth = plan.browser.width
    fitted.inspectorWidth = plan.inspector.width
    if scopesVisible { fitted.scopeWidth = plan.scope.width }
    return fitted
  }
}
public struct WorkspaceEventDecision: Sendable {
  public var focus: EditorFocus?, position: Time?, timelineChange: TimelineChange?
}
/// App callbacks consume these decisions and retain the receipts for snapshots
/// and headless event-path checks, rather than querying disconnected constants.
public struct WorkspaceEvents: Sendable {
  public private(set) var focusRequests = 0, focusSuccesses = 0, playbackTicks = 0
  public init() {}
  public mutating func requestFocus() -> WorkspaceEventDecision {
    focusRequests += 1
    return WorkspaceEventDecision(focus: .timeline, position: nil, timelineChange: nil)
  }
  public mutating func focusResult(_ success: Bool) { if success { focusSuccesses += 1 } }
  public mutating func playback(_ position: Time) -> WorkspaceEventDecision {
    playbackTicks += 1
    return WorkspaceEventDecision(focus: nil, position: position, timelineChange: .transport)
  }
}
