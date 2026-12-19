import Foundation

public enum CaptionBreakMode: String, Codable, Sendable { case `break`, join, auto }
public struct CaptionBreak: Codable, Equatable, Sendable {
  public var assetID: UUID, tracks: [Int], media: MediaStamp, at: Time, mode: CaptionBreakMode
  public init(assetID: UUID, tracks: [Int], media: MediaStamp, at: Time, mode: CaptionBreakMode = .break) {
    self.assetID = assetID; self.tracks = tracks; self.media = media; self.at = at; self.mode = mode
  }
}
public struct CaptionStyle: Codable, Equatable, Sendable {
  public var font = "Sora-Bold"
  public var sizeOfShortSide = 0.075
  public var textColor: [Double] = [1, 1, 1, 1], outlineColor: [Double] = [0, 0, 0, 0.75]
  public var outlineWidth = 0.05
  public var highlightColor: [Double] = [252.0/255, 188.0/255, 4.0/255, 1]
  public var highlightTextColor: [Double] = [8.0/255, 72.0/255, 143.0/255, 1]
  public var blockPadX = 0.12, blockPadY = 0.06, blockRadius = 0.10
  public var maxWords: Int?, maxWidth: Double?, baselineY: Double?
  public var pauseBreak = 0.50, hold = 0.30
  public var uppercase = false, hidePunctuation = false
  public var highlightOutlineColor: [Double]?
  public var blockClearRim: Double?, blockClearRimEdge: Double?
  public var blockGlow: [Double]?, blockGlowWidth: Double?
  public var blockRim: [Double]?, blockRimWidth: Double?
  /// Moving looks (12/12/2026). nil = the still look: the lit word swaps with no motion, exactly as before.
  public var look: String?
  /// How big the spoken word gets in the pop and glass looks (1 = no jump). nil = 1.18.
  public var popScale: Double?
  public var motion: CaptionLook? { look.flatMap(CaptionLook.init(rawValue:)) }

  /// Glass is blended in display-encoded Rec.709, matching the approved shorts look.
  public var usesDisplayBlend: Bool { blockClearRim != nil || blockGlow != nil || blockRim != nil }

  // Missing optional keys stay nil under synthesized Codable: old tracks keep their exact picture.
  private init(classic: ()) {}
  public static let classicGold = CaptionStyle(classic: ())
  public static let glass: CaptionStyle = {
    var s = classicGold
    s.highlightColor = [0.918, 0.965, 1, 0.25]
    s.highlightOutlineColor = [0.918, 0.965, 1, 1]
    s.blockRadius = 0.22
    s.blockClearRim = 0.10; s.blockClearRimEdge = 0.30
    s.blockGlow = [0.561, 0.827, 1, 0.50]; s.blockGlowWidth = 0.10
    s.blockRim = [0.910, 0.969, 1, 0.95]; s.blockRimWidth = 0.035
    return s
  }()
  public init() { self = .glass }

  /// Changes only the highlight treatment; typography, placement and padding remain the user's.
  public mutating func applyHighlightPreset(_ preset: CaptionStyle) {
    highlightColor = preset.highlightColor; highlightTextColor = preset.highlightTextColor
    highlightOutlineColor = preset.highlightOutlineColor; blockRadius = preset.blockRadius
    blockClearRim = preset.blockClearRim; blockClearRimEdge = preset.blockClearRimEdge
    blockGlow = preset.blockGlow; blockGlowWidth = preset.blockGlowWidth
    blockRim = preset.blockRim; blockRimWidth = preset.blockRimWidth
  }
  /// One click sets the whole look: its motion and its colors. Font, size, place, page length and timing stay the user's.
  public mutating func apply(look: CaptionLook) {
    let gold: [Double] = [252.0/255, 188.0/255, 4.0/255, 1], navy: [Double] = [8.0/255, 72.0/255, 143.0/255, 1]
    self.look = look.rawValue; uppercase = false
    textColor = [1, 1, 1, 1]; outlineColor = [0, 0, 0, 0.75]
    applyHighlightPreset(.classicGold)
    switch look {
    case .glass: applyHighlightPreset(.glass)
    case .goldBox, .marker: highlightColor = gold; highlightTextColor = navy; highlightOutlineColor = [0, 0, 0, 0]
    case .oneWord: highlightTextColor = gold; uppercase = true
    case .pop, .build, .fill, .hop: highlightTextColor = gold
    }
  }
  /// The box behind the spoken word in one color. Glass keeps its see-through build and takes the color as its tint.
  public mutating func setBoxColor(_ c: [Double]) {
    func mix(_ t: Double, _ alpha: Double) -> [Double] { [c[0] + (1 - c[0]) * t, c[1] + (1 - c[1]) * t, c[2] + (1 - c[2]) * t, alpha].map { ($0 * 1000).rounded() / 1000 } }
    guard usesDisplayBlend else { highlightColor = [c[0], c[1], c[2], 1]; return }
    highlightColor = mix(0.6, 0.25); highlightOutlineColor = mix(0.7, 1)
    blockGlow = mix(0.15, 0.5); blockRim = mix(0.7, 0.95)
    keepSpokenReadable()
  }
  /// The spoken word's color, as a solid color.
  public mutating func setSpokenColor(_ c: [Double]) {
    highlightTextColor = [c[0], c[1], c[2], 1]
    keepSpokenReadable()
  }
  /// Where the spoken word carries its own outline (the glass look), a light word gets a dark outline and a dark word
  /// a light one, so the word never melts into its outline.
  private mutating func keepSpokenReadable() {
    guard let o = highlightOutlineColor, o.count == 4, o[3] > 0, highlightTextColor.count >= 3 else { return }
    func light(_ v: [Double]) -> Double { 0.2126 * v[0] + 0.7152 * v[1] + 0.0722 * v[2] }
    let word = light(highlightTextColor)
    if abs(word - light(o)) < 0.35 { highlightOutlineColor = word > 0.5 ? [0.031, 0.2, 0.42, 1] : [1, 1, 1, 1] }
  }
  public func resolved(width: Int, height: Int) -> CaptionStyle {
    var s = self
    let aspect = Double(width) / Double(max(1, height))
    s.maxWords = maxWords ?? (aspect <= 0.8 ? 3 : 4)
    s.maxWidth = maxWidth ?? (aspect >= 1.2 ? 0.80 : aspect <= 0.8 ? 0.86 : 0.84)
    s.baselineY = baselineY ?? (aspect >= 1.2 ? 0.80 : aspect <= 0.8 ? 0.70 : 0.78)
    return s
  }
}
public enum CaptionLook: String, CaseIterable, Sendable {
  case pop, glass, goldBox, build, oneWord, fill, hop, marker
  public var title: String {
    switch self {
    case .pop: return "Pop"; case .glass: return "Glass"; case .goldBox: return "Gold box"; case .build: return "Build"
    case .oneWord: return "One word"; case .fill: return "Fill"; case .hop: return "Hop"; case .marker: return "Marker"
    }
  }
  /// Looks that draw a box or stroke behind the spoken word.
  public var hasBox: Bool { self == .glass || self == .goldBox || self == .marker }
  /// Looks where the Jump amount does something.
  public var jumps: Bool { self == .pop || self == .glass }
}
public struct CaptionTrack: Codable, Equatable, Sendable {
  public var enabled: Bool, style: CaptionStyle
  public init(enabled: Bool = true, style: CaptionStyle = .glass) { self.enabled = enabled; self.style = style }
}
public struct CaptionHeardWord: Equatable, Sendable {
  public var assetID: UUID, itemID: UUID, key: TranscriptKey, word: TranscriptWord
  public var start: Time, end: Time
  public init(assetID: UUID, itemID: UUID, key: TranscriptKey, word: TranscriptWord, start: Time, end: Time) {
    self.assetID = assetID; self.itemID = itemID; self.key = key; self.word = word; self.start = start; self.end = end
  }
}
public struct CaptionPage: Equatable, Sendable {
  public var index: Int, start: Time, end: Time, words: [CaptionHeardWord]
  public init(index: Int, start: Time, end: Time, words: [CaptionHeardWord]) { self.index = index; self.start = start; self.end = end; self.words = words }
}
public struct CaptionFrame: Equatable, Sendable {
  public var frame: Int64, pageIndex: Int, litWord: Int?
  public init(frame: Int64, pageIndex: Int, litWord: Int?) { self.frame = frame; self.pageIndex = pageIndex; self.litWord = litWord }
}
public struct CaptionFrameTable: Equatable, Sendable {
  public var pages: [CaptionPage], style: CaptionStyle
  public var frameRate: FrameRate, frames: [CaptionFrame]
  public init(pages: [CaptionPage] = [], style: CaptionStyle = .glass, frameRate: FrameRate = .ntsc, frames: [CaptionFrame] = []) { self.pages = pages; self.style = style; self.frameRate = frameRate; self.frames = frames }
}
public struct CaptionLayoutResult: Equatable, Sendable {
  public var table: CaptionFrameTable, notices: [String]
  public var pages: [CaptionPage] { table.pages }
  public init(table: CaptionFrameTable = CaptionFrameTable(), notices: [String] = []) { self.table = table; self.notices = notices }
}
