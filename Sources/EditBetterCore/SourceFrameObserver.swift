@preconcurrency import AVFoundation
import Foundation
import Synchronization

/// Temporary request-scoped evidence for headless checks. No buffers are retained.
public final class SourceFrameObserver: @unchecked Sendable {
  public static let shared = SourceFrameObserver()
  private static let active = Atomic<Bool>(false)
  public static var isActive: Bool { active.load(ordering: .acquiring) }
  public enum State: String, Sendable { case pending, rendered, failed }
  public struct Receipt: Sendable {
    public let scopeToken: UUID, requestSerial: UInt64, time: Time
    public let trackID: CMPersistentTrackID, itemIDs: [UUID]
    public let pixelFormat: OSType, width: Int, height: Int, planeCount: Int
    public let plane1Width: Int, plane1Height: Int
    public let lumaCodes: Set<UInt16>?, redValues: Set<UInt8>?
    /// Decoded-source evidence stamped by the alpha side reader on the surface it returned
    /// (the copied sample's own presentation time, file and track); nil for AVFoundation frames.
    public let sourcePTS: CMTime?, sourcePath: String?, sourceTrackID: CMPersistentTrackID?
    public var state: State
  }
  private struct Scope {
    let itemID: UUID, time: Time, rows: Range<Int>?
    var receipts: [Receipt] = []
  }
  private let lock = NSLock()
  private var scopes: [UUID: Scope] = [:]
  private var serial: UInt64 = 0
  private init() {}
  public func begin(itemID: UUID, at time: Time, lumaRows: Range<Int>? = nil) -> UUID {
    lock.withLock {
      let token = UUID()
      scopes[token] = Scope(itemID: itemID, time: time, rows: lumaRows)
      Self.active.store(true, ordering: .releasing)
      return token
    }
  }
  public func end(_ token: UUID) -> [Receipt] {
    lock.withLock {
      let result = scopes.removeValue(forKey: token)?.receipts ?? []
      Self.active.store(!scopes.isEmpty, ordering: .releasing)
      return result
    }
  }
  static let evidenceKey = "EditBetterSourceEvidence" as CFString
  static func stamp(_ buffer: CVPixelBuffer, pts: CMTime, path: String, track: CMPersistentTrackID) {
    let evidence: NSDictionary = ["value": NSNumber(value: pts.value), "timescale": NSNumber(value: pts.timescale),
      "path": path, "track": NSNumber(value: track)]
    CVBufferSetAttachment(buffer, evidenceKey, evidence, .shouldNotPropagate)
  }
  func beginRequest() -> UInt64 {
    lock.withLock { serial += 1; return serial }
  }
  func record(_ buffer: CVPixelBuffer, request: UInt64, instruction: FrameInstruction,
    at time: Time, trackID: CMPersistentTrackID) {
    let items = Array(Set(instruction.roots.flatMap(\.layers)
      .filter { $0.trackID == trackID }.map { $0.segment.itemID })).sorted { $0.uuidString < $1.uuidString }
    lock.withLock {
      let matches = scopes.filter { $0.value.time == time && items.contains($0.value.itemID) }
      guard !matches.isEmpty else { return }
      let format = CVPixelBufferGetPixelFormatType(buffer)
      let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
      let planes = CVPixelBufferGetPlaneCount(buffer)
      let evidence = CVBufferCopyAttachment(buffer, Self.evidenceKey, nil) as? NSDictionary
      let pts = (evidence?["value"] as? NSNumber).flatMap { v in (evidence?["timescale"] as? NSNumber)
        .map { CMTime(value: v.int64Value, timescale: $0.int32Value) } }
      let ten = [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarFullRange].contains(format)
      let eight = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange].contains(format)
      CVPixelBufferLockBaseAddress(buffer, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
      // Several matching scopes can select different row bands.
      for (token, scope) in matches {
        let selected = scope.rows ?? 0..<h
        let rows = max(0, min(h, selected.lowerBound))..<max(0, min(h, selected.upperBound))
        var codes: Set<UInt16>? = ten || eight ? [] : nil
        var reds: Set<UInt8>? = format == kCVPixelFormatType_32BGRA ? [] : nil
        for y in rows {
          if let base = (ten || eight) ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : nil {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0))
            for x in 0..<w {
              codes!.insert(ten ? row.assumingMemoryBound(to: UInt16.self)[x] >> 6
                : UInt16(row.assumingMemoryBound(to: UInt8.self)[x]))
            }
          } else if reds != nil, let base = CVPixelBufferGetBaseAddress(buffer) {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w { reds!.insert(row[x * 4 + 2]) }
          }
        }
        scopes[token]?.receipts.append(Receipt(scopeToken: token, requestSerial: request,
          time: time, trackID: trackID, itemIDs: items, pixelFormat: format,
          width: w, height: h, planeCount: planes,
          plane1Width: planes > 1 ? CVPixelBufferGetWidthOfPlane(buffer, 1) : 0,
          plane1Height: planes > 1 ? CVPixelBufferGetHeightOfPlane(buffer, 1) : 0,
          lumaCodes: codes, redValues: reds, sourcePTS: pts, sourcePath: evidence?["path"] as? String,
          sourceTrackID: (evidence?["track"] as? NSNumber)?.int32Value, state: .pending))
      }
    }
  }
  func finishRequest(_ request: UInt64, state: State) {
    lock.withLock {
      for token in Array(scopes.keys) {
        for i in scopes[token]!.receipts.indices where scopes[token]!.receipts[i].requestSerial == request {
          scopes[token]!.receipts[i].state = state
        }
      }
    }
  }
}
