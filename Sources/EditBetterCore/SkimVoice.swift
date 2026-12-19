import Foundation

/// The sound you hear while skimming (Chris 12/11: crackle while skimming speech; Astra measured 210 short drop-outs in
/// 7 s against Final Cut's 8). The old route stopped the playing grain, dropped the volume to zero and started the next
/// grain from silence on every pointer move, so the voice broke up every frame. This voice never cuts: a new grain
/// fades in while the one playing fades out (10 ms, gains never summing past 1), and a stop fades out over 5 ms. It also reports where
/// in the timeline it is playing, so the skimmer only fetches a new grain when the pointer has really moved away or the
/// current one is about to run out, instead of restarting the sound on every move.
public final class SkimVoice: @unchecked Sendable {
  public static let sampleRate = 48000.0
  public static let crossfadeFrames = 480
  public static let stopFadeFrames = 240
  private struct Grain {
    var samples: [Float]          // interleaved stereo, already in play order (reversed for backward skims)
    var position = 0              // next frame to play
    var start: Double             // timeline seconds at the first played frame
    var reverse: Bool
    var level: Float = 1          // gain now
    var from: Float = 1, to: Float = 1, fadeFrame = 0, fadeLength = 0
    var frames: Int { samples.count / 2 }
    mutating func fade(to target: Float, over length: Int) { from = level; to = target; fadeFrame = 0; fadeLength = length }
    /// Raised-cosine step from `from` to `to`; returns the gain for this frame.
    mutating func nextGain() -> Float {
      if fadeFrame < fadeLength {
        let k = Float(fadeFrame) / Float(fadeLength)
        level = from + (to - from) * (0.5 - 0.5 * cos(k * .pi))
        fadeFrame += 1
      } else { level = to }
      return level
    }
    var silent: Bool { position >= frames || (to == 0 && fadeFrame >= fadeLength) }
  }
  private let lock = NSLock()
  private var current: Grain?
  private var leaving: [Grain] = []
  public init() {}

  /// Starts a grain. `start` is the timeline time of its first sample in play order.
  public func play(_ samples: [Float], start: Double, reverse: Bool) {
    guard samples.count >= 4 else { return }
    lock.withLock {
      var incoming = Grain(samples: samples, start: start, reverse: reverse)
      if var old = current, old.position < old.frames {
        old.fade(to: 0, over: Self.crossfadeFrames)   // from wherever its level is now: never a jump
        leaving.append(old)
        if leaving.count > 4 { leaving.removeFirst(leaving.count - 4) }
        incoming.level = 0
        incoming.fade(to: 1, over: Self.crossfadeFrames)
      }
      current = incoming
    }
  }
  /// Fades the sound out quickly (5 ms) instead of cutting it.
  public func stop() {
    lock.withLock {
      guard var old = current else { return }
      old.fade(to: 0, over: Self.stopFadeFrames)
      leaving.append(old)
      current = nil
    }
  }
  /// Cuts everything at once (project changed); only used when nothing is audible anyway.
  public func reset() { lock.withLock { current = nil; leaving = [] } }

  /// Where the playing grain is now: timeline seconds, frames left, direction. Nil when silent.
  public var state: (time: Double, remaining: Int, reverse: Bool)? {
    lock.withLock {
      guard let g = current, g.position < g.frames else { return nil }
      let moved = Double(g.position) / Self.sampleRate
      return (g.reverse ? g.start - moved : g.start + moved, g.frames - g.position, g.reverse)
    }
  }

  /// Real-time render: fills `frames` frames of the two output channels. When grains overlap, their gains are scaled
  /// so they never add up past 1, so a blend of two nearly identical pieces is never louder than either.
  public func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
    lock.withLock {
      for n in 0..<frames {
        var l: Float = 0, r: Float = 0, total: Float = 0
        if current != nil {
          if current!.position < current!.frames {
            let g = current!.nextGain(), i = current!.position * 2
            l += current!.samples[i] * g; r += current!.samples[i + 1] * g; total += g
            current!.position += 1
          }
          if current!.silent { current = nil }
        }
        var k = 0
        while k < leaving.count {
          if leaving[k].silent { leaving.remove(at: k); continue }
          let g = leaving[k].nextGain(), i = leaving[k].position * 2
          l += leaving[k].samples[i] * g; r += leaving[k].samples[i + 1] * g; total += g
          leaving[k].position += 1
          k += 1
        }
        let scale: Float = total > 1 ? 1 / total : 1
        left[n] = l * scale; right[n] = r * scale
      }
    }
  }

  /// Whether a pointer at `time` moving in `reverse` needs a new grain, given what is playing now.
  /// New grain when: nothing plays, direction flipped, the grain is nearly done (30 ms left), the pointer ran ahead of
  /// the sound by more than 30 ms, or fell more than 120 ms behind it.
  public func wantsGrain(at time: Double, reverse: Bool) -> Bool {
    guard let s = state else { return true }
    if s.reverse != reverse { return true }
    if s.remaining < 1440 { return true }
    let ahead = reverse ? s.time - time : time - s.time
    return ahead > 0.03 || ahead < -0.12
  }
}
