import CoreGraphics
import Foundation

extension LumaWaveform {
  /// Same luma bins for the composed first-frame, paused/skimmer and snapshot paths.
  public static func image(_ image: CGImage, columns: Int = 128, rows: Int = 101) -> LumaWaveform {
    let height = 144
    var pixels = [UInt8](repeating: 0, count: columns * height * 4)
    pixels.withUnsafeMutableBytes {
      let context = CGContext(
        data: $0.baseAddress!, width: columns, height: height,
        bitsPerComponent: 8, bytesPerRow: columns * 4,
        space: try! CompositorDisplayImage.native709(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      context.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: height))
    }
    var bins = [UInt32](repeating: 0, count: columns * rows)
    for y in 0..<height {
      for x in 0..<columns {
        let p = (y * columns + x) * 4
        let luma =
          (0.2126 * Double(pixels[p]) + 0.7152 * Double(pixels[p + 1])
            + 0.0722 * Double(pixels[p + 2])) / 255
        let row = min(rows - 1, max(0, Int((luma * Double(rows - 1)).rounded())))
        bins[row * columns + x] += 1
      }
    }
    return LumaWaveform(columns: columns, rows: rows, bins: bins)
  }
}
public enum ProjectOpening {
  /// Live opens all use the same independent confirmation flow. Snapshot opens
  /// deliberately decline candidates without opening any dialogs.
  public static func resolve(
    _ opened: OpenProject, snapshot: Bool,
    decide: @Sendable (MediaConfirmation) async throws -> Bool
  ) async -> OpenProject {
    await ProjectStore.resolveConfirmations(opened) { confirmation in
      snapshot ? false : try await decide(confirmation)
    }
  }
}
