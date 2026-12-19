import CoreGraphics
import Foundation
import Vision

/// WO-08 RD-03 (lane 1): faces in one picture, Apple Vision on-device (`VNDetectFaceRectanglesRequest`). Boxes are
/// normalized to the picture with a TOP-LEFT origin and y DOWN (WO-05's focus-point convention), `[x, y, w, h]`,
/// largest first. Vision reports bottom-left-origin boxes; the flip happens here, once.
public enum FaceFinder {
  public struct Face: Equatable, Sendable { public var box: [Double], confidence: Double }
  public static func faces(in image: CGImage) async throws -> [Face] {
    try await Task.detached(priority: .userInitiated) { try detect(image) }.value
  }
  /// Vision's bottom-left box → top-left, y down.
  public static func topLeft(_ r: CGRect) -> [Double] {
    [Double(r.minX), Double(1 - r.maxY), Double(r.width), Double(r.height)]
  }
  static func detect(_ image: CGImage) throws -> [Face] {
    try TeethPredictionLifetime.withFaceRead {
    TeethPredictionLifetime.beforeFaceReadForChecks?()
    let request = VNDetectFaceRectanglesRequest()
    try VNImageRequestHandler(cgImage: image, orientation: .up, options: [:]).perform([request])
    let found = (request.results ?? []).map { Face(box: topLeft($0.boundingBox), confidence: Double($0.confidence)) }
    return found.sorted { $0.box[2] * $0.box[3] > $1.box[2] * $1.box[3] }
    }
  }
}
