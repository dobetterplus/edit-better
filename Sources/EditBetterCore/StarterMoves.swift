import Foundation

// WO-08 step 3, lane M (§3.6): Chris's four measured camera moves, pre-seeded into My Moves.
// Source of truth: "Camera Moves/Chris's Camera Moves.md" ("For the Edit Better builder") and its
// Measurements/*.csv. Every curve is encoded as ONE LINEAR key per project frame, sampled from the
// published model (the bezier or the fit formula), never as a bezier: the CSVs are the outside truth
// the checks compare against, never the keys themselves. The names are placeholders Chris may rename.
//
// Units (MM-02): position is project px, +X right, +Y UP (the renderer's Core Image space), applied after
// scale about the canvas centre; scale is a factor. The donor is a 1920 x 1080 canvas and picture, so a
// target of any other size remaps position by k = min(pw'/pw, ph'/ph) exactly as every saved move does.
public enum StarterMoves {
  public static let markerName = ".starters-seeded"
  public static let donorWidth = 1920.0, donorHeight = 1080.0
  public static let names = ["Hotel punch-in", "NFIB push-in", "Cross-pan", "Slow zoom"]

  // MARK: published models (shared by the builders and by the checks)

  /// CSS cubic-bezier(x1, y1, x2, y2): the y for a given x in 0...1 (bisection on the x polynomial).
  public static func cubicBezier(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, at x: Double) -> Double {
    if x <= 0 { return 0 }
    if x >= 1 { return 1 }
    func poly(_ a: Double, _ b: Double, _ s: Double) -> Double {
      let u = 1 - s
      return 3 * u * u * s * a + 3 * u * s * s * b + s * s * s
    }
    var lo = 0.0, hi = 1.0
    for _ in 0..<80 {
      let mid = (lo + hi) / 2
      if poly(x1, x2, mid) < x { lo = mid } else { hi = mid }
    }
    return poly(y1, y2, (lo + hi) / 2)
  }
  public static let hotelDuration = 0.4, hotelAimX = 0.495, hotelAimTopY = 0.378
  /// Progress q of the Hotel punch-in at t seconds (cubic-bezier(0.168, 0.092, 0.0, 0.964) over 0.4 s).
  public static func hotelProgress(_ t: Double) -> Double {
    cubicBezier(0.168, 0.092, 0.0, 0.964, at: t / hotelDuration)
  }
  /// Hotel: scale factor and offset as a FRACTION of frame width (+right) and height (+DOWN), from the
  /// doc's model: S = 1 + q, F = C + q(A - C), out = S(src - F) + F, i.e. P = -q^2 (S_end - 1)(A - C).
  public static func hotel(at t: Double) -> (scale: Double, offsetX: Double, offsetDown: Double) {
    let q = hotelProgress(t)
    return (1 + q, -q * q * (hotelAimX - 0.5), -q * q * (hotelAimTopY - 0.5))
  }
  public static let nfibDuration = 1.2
  /// NFIB: scale factor at t seconds from the move's first moving frame (cubic-bezier(0.411, 0.183, 0.796, 1.0), 100 -> 180 %).
  public static func nfibScale(_ t: Double) -> Double {
    1 + 0.8 * cubicBezier(0.411, 0.183, 0.796, 1.0, at: t / nfibDuration)
  }
  public static let crossPanDuration = 7.41, crossPanScale = 1.4
  /// Cross-pan drift (the measured fit, % of frame W and H, image moving right and down).
  public static func crossPanDrift(_ t: Double) -> (x: Double, y: Double) {
    (6.47 * t - 0.199 * t * t, 3.41 * t - 0.206 * t * t)
  }
  /// The CENTRED travel (review #1): drift(t) - drift(7.41)/2, % of frame W / H, image moving right / DOWN.
  public static func crossPanOffset(_ t: Double) -> (x: Double, y: Double) {
    let d = crossPanDrift(t), end = crossPanDrift(crossPanDuration)
    return (d.x - end.x / 2, d.y - end.y / 2)
  }
  public static let slowZoomRate = 0.0323, slowZoomLength = 15.0
  public static func slowZoomScale(_ t: Double) -> Double { 1 + slowZoomRate * t }

  // MARK: builders

  private static func seconds(_ frame: Int64, _ rate: FrameRate) -> Double {
    Double(frame) * Double(rate.denominator) / Double(rate.numerator)
  }
  private static func frames(_ duration: Double, _ rate: FrameRate, round mode: FloatingPointRoundingRule) -> Int64 {
    Int64((duration * Double(rate.numerator) / Double(rate.denominator) + (mode == .up ? -1e-9 : 1e-9)).rounded(mode))
  }
  /// One linear key per project frame, frames 0...last; the final key has nothing after it (held).
  private static func track(_ path: MotionPath, lastFrame: Int64, rate: FrameRate, _ f: (Double) -> Double) throws -> KeyTrack {
    var keys: [Keyframe] = []
    for n in 0...lastFrame {
      keys.append(Keyframe(time: try rate.time(n), value: f(seconds(n, rate)), interp: .linear))
    }
    return KeyTrack(path: path, keys: keys)
  }
  private static func move(_ name: String, values: SavedMoveValues = SavedMoveValues(), tracks: [KeyTrack]) -> SavedMove {
    SavedMove(name: name, donorCanvas: [Int(donorWidth), Int(donorHeight)], donorPicture: [donorWidth, donorHeight],
      values: values, tracks: tracks)
  }

  public static func hotelPunchIn(rate: FrameRate) throws -> SavedMove {
    let last = frames(hotelDuration, rate, round: .up)
    func s(_ t: Double) -> Double { hotel(at: t).scale }
    return move("Hotel punch-in", tracks: [
      try track(.positionX, lastFrame: last, rate: rate) { hotel(at: $0).offsetX * donorWidth },
      try track(.positionY, lastFrame: last, rate: rate) { -hotel(at: $0).offsetDown * donorHeight },
      try track(.scaleX, lastFrame: last, rate: rate, s), try track(.scaleY, lastFrame: last, rate: rate, s),
    ])
  }
  public static func nfibPushIn(rate: FrameRate) throws -> SavedMove {
    let last = frames(nfibDuration, rate, round: .up)
    return move("NFIB push-in", tracks: [
      try track(.scaleX, lastFrame: last, rate: rate, nfibScale), try track(.scaleY, lastFrame: last, rate: rate, nfibScale),
    ])
  }
  public static func crossPan(rate: FrameRate) throws -> SavedMove {
    let last = frames(crossPanDuration, rate, round: .down)
    let constant = KeyTrack(path: .scaleX, keys: [Keyframe(time: .zero, value: crossPanScale, interp: .linear)])
    return move("Cross-pan", values: SavedMoveValues(scaleX: crossPanScale, scaleY: crossPanScale), tracks: [
      try track(.positionX, lastFrame: last, rate: rate) { crossPanOffset($0).x / 100 * donorWidth },
      try track(.positionY, lastFrame: last, rate: rate) { -crossPanOffset($0).y / 100 * donorHeight },
      constant, KeyTrack(path: .scaleY, keys: constant.keys),
    ])
  }
  public static func slowZoom() throws -> SavedMove {
    let end = try Time(Int64(slowZoomLength))
    func keys() -> [Keyframe] {
      [Keyframe(time: .zero, value: 1, interp: .linear), Keyframe(time: end, value: slowZoomScale(slowZoomLength), interp: .linear)]
    }
    return move("Slow zoom", tracks: [KeyTrack(path: .scaleX, keys: keys()), KeyTrack(path: .scaleY, keys: keys())])
  }
  /// The four starters, sampled at the project frame rate (30 fps by default: Chris's projects).
  public static func all(rate: FrameRate = FrameRate(30)) throws -> [SavedMove] {
    [try hotelPunchIn(rate: rate), try nfibPushIn(rate: rate), try crossPan(rate: rate), try slowZoom()]
  }

  // MARK: seeding

  public static func markerURL(_ store: SavedMoveStore) -> URL { store.folder.appendingPathComponent(markerName) }
  public static let markerHeader = "starters-seeded v1"
  public enum SeedError: Error, Equatable { case unreadableMarker(String) }
  /// Names already offered (lower-cased), from `<moves folder>/.starters-seeded` (a header line, then one name per
  /// line). A MISSING file is "never seeded" (empty set). A file that exists but cannot be read, is not UTF-8, or has
  /// no header throws: an unreadable marker must never be taken for "never seeded" (that would bring back every
  /// starter Chris deleted).
  public static func offered(in store: SavedMoveStore) throws -> Set<String> {
    let data: Data
    do { data = try Data(contentsOf: markerURL(store)) }
    catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return [] }
    catch { throw SeedError.unreadableMarker("\(error)") }
    guard let text = String(data: data, encoding: .utf8) else { throw SeedError.unreadableMarker("not UTF-8") }
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    guard lines.first == markerHeader else { throw SeedError.unreadableMarker("missing header") }
    return Set(lines.dropFirst().map { $0.lowercased() }.filter { !$0.isEmpty })
  }
  /// Saves each starter that has never been offered and whose name is free. Never overwrites a move (a move
  /// of Chris's with a starter's name is untouched and counts as offered); never re-adds one he deleted (the
  /// marker file remembers every name offered). The offer is recorded durably (atomic write) BEFORE the move is
  /// saved, so an interruption can lose a starter but never bring a deleted one back. An unreadable marker or
  /// library throws before anything is written. `afterRecord` is a test seam that runs between the record and the
  /// save (a throw there models a crash). Returns the names it added.
  @discardableResult
  public static func seedIfNeeded(store: SavedMoveStore, rate: FrameRate = FrameRate(30),
    afterRecord: ((String) throws -> Void)? = nil) throws -> [String] {
    var done = try offered(in: store)
    let existing = Set(try store.load().map { $0.name.lowercased() })
    var added: [String] = []
    for starter in try all(rate: rate) {
      let key = starter.name.lowercased()
      if done.contains(key) { continue }
      let before = done
      done.insert(key)
      try writeMarker(done, store: store)
      if !existing.contains(key) {
        try afterRecord?(starter.name)
        do { try store.save(starter); added.append(starter.name) }
        catch SavedMoveStoreError.duplicateName { /* appeared meanwhile: his, untouched */ }
        catch {   // a real save failure (not an interruption): un-record, so the starter is offered again next launch
          done = before
          try? writeMarker(done, store: store)
          throw error
        }
      }
    }
    return added
  }
  private static func writeMarker(_ names: Set<String>, store: SavedMoveStore) throws {
    try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
    let body = markerHeader + "\n" + names.sorted().joined(separator: "\n") + "\n"
    try body.write(to: markerURL(store), atomically: true, encoding: .utf8)
  }
}
