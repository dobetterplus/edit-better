import CoreGraphics
import Foundation

public enum Timecode {
  public static func nominal(_ rate: FrameRate) -> Int64 {
    (Int64(rate.numerator) + Int64(rate.denominator) / 2) / Int64(rate.denominator)
  }
  public static func dropped(_ rate: FrameRate) -> Int64 {
    if Int64(rate.numerator) * 1001 == 30000 * Int64(rate.denominator) { return 2 }
    if Int64(rate.numerator) * 1001 == 60000 * Int64(rate.denominator) { return 4 }
    return 0
  }
  public static func format(_ time: Time, rate: FrameRate) -> String {
    format(frame: TimelineAccess.frames(time, rate: rate), rate: rate)
  }
  public static func format(frame: Int64, rate: FrameRate) -> String {
    let fps = max(1, nominal(rate))
    let drop = dropped(rate)
    let n = max(0, frame)
    var number = n
    if drop > 0 {
      let ten = fps * 600 - drop * 9
      let minute = fps * 60 - drop
      let remainder = n % ten
      number += drop * 9 * (n / ten)
      if remainder >= drop { number += drop * ((remainder - drop) / minute) }
    }
    let seconds = number / fps
    return String(
      format: "%02lld:%02lld:%02lld%@%02lld", seconds / 3600, seconds / 60 % 60, seconds % 60,
      drop > 0 ? ";" : ":", number % fps)
  }
  public static func frame(atCodeSecond second: Int64, rate: FrameRate) -> Int64 {
    let fps = nominal(rate)
    let drop = dropped(rate)
    let minutes = second / 60
    let skipped = drop * (minutes - minutes / 10)
    return second * fps - skipped + ((drop > 0 && second % 60 == 0 && minutes % 10 != 0) ? drop : 0)
  }
  public struct Tick: Sendable {
    public var frame: Int64
    public var label: String
  }
  public static func ticks(rate: FrameRate, zoom: CGFloat, from: Int64, to: Int64) -> [Tick] {
    let frames: [Int64] = [1, 2, 5, 10]
    let seconds: [Int64] = [1, 2, 5, 10, 30, 60, 120, 300, 600, 1800, 3600]
    if let step = frames.first(where: { CGFloat($0) * zoom >= 100 }) {
      return stride(from: max(0, from / step * step), through: to, by: Int(step)).map {
        Tick(frame: $0, label: format(frame: $0, rate: rate))
      }
    }
    let step =
      seconds.first(where: { CGFloat(frame(atCodeSecond: $0, rate: rate)) * zoom >= 100 }) ?? 3600
    let base = max(0, (from / max(1, nominal(rate))) / step * step)
    var result: [Tick] = []
    var second = base
    while result.count < 10000 {
      let n = frame(atCodeSecond: second, rate: rate)
      if n > to { break }
      result.append(Tick(frame: n, label: format(frame: n, rate: rate)))
      second += step
    }
    return result
  }
  public struct RulerTick: Sendable {
    public var frame: Int64, major: Bool, label: String?
  }
  public static func rulerTicks(rate: FrameRate, zoom: CGFloat, from: Int64, to: Int64)
    -> [RulerTick]
  {
    let majors = ticks(rate: rate, zoom: zoom, from: from, to: to)
    let majorSet = Set(majors.map(\.frame))
    let candidates: [Int64] = [
      1, 2, 5, 10, Int64(nominal(rate)), Int64(nominal(rate)) * 2, Int64(nominal(rate)) * 5,
      Int64(nominal(rate)) * 10, Int64(nominal(rate)) * 30, Int64(nominal(rate)) * 60,
      Int64(nominal(rate)) * 300,
    ]
    let step = candidates.first { CGFloat($0) * zoom >= 8 } ?? candidates.last!
    var result = majors.map { RulerTick(frame: $0.frame, major: true, label: $0.label) }
    if (to - from) / step < 10000 {
      for frame in stride(from: max(0, from / step * step), through: to, by: Int(step))
      where !majorSet.contains(frame) {
        result.append(RulerTick(frame: frame, major: false, label: nil))
      }
    }
    return result.sorted { $0.frame < $1.frame }
  }

}
