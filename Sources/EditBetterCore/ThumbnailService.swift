@preconcurrency import AVFoundation
import Foundation
import ImageIO

public struct CachedThumbnail: @unchecked Sendable {
  public let image: CGImage, id: UUID
  public init(_ image: CGImage) {
    self.image = image
    id = UUID()
  }
}
public struct ThumbnailLRU: @unchecked Sendable {
  public let budget: Int
  public private(set) var bytes = 0
  private var entries: [String: CachedThumbnail] = [:], order: [String] = []
  public init(budget: Int = 16 * 1024 * 1024) { self.budget = budget }
  public mutating func get(_ key: String) -> CachedThumbnail? {
    guard let value = entries[key] else { return nil }
    order.removeAll { $0 == key }
    order.append(key)
    return value
  }
  public mutating func insert(_ value: CachedThumbnail, key: String) {
    if let old = entries.removeValue(forKey: key) {
      bytes -= old.image.bytesPerRow * old.image.height
    }
    order.removeAll { $0 == key }
    entries[key] = value
    order.append(key)
    bytes += value.image.bytesPerRow * value.image.height
    while bytes > budget, !order.isEmpty {
      let first = order.removeFirst()
      if let old = entries.removeValue(forKey: first) {
        bytes -= old.image.bytesPerRow * old.image.height
      }
    }
  }
}
/// Exact picture seeks preempt optional filmstrip work. This does not alter the
/// viewer's frame tolerance, output size, or requested target.
public final class ThumbnailBudget: @unchecked Sendable {
  public static let shared = ThumbnailBudget()
  private let lock = NSLock()
  private var generation: UInt64 = 0
  private var interactive: Set<UUID> = [], warm: (UUID, @Sendable () -> Void)?
  public init() {}
  public var preemptionGeneration: UInt64 { lock.withLock { generation } }
  public var isInteractive: Bool { lock.withLock { !interactive.isEmpty } }
  public func beginInteractive() -> UUID {
    let token = UUID()
    let cancel = lock.withLock {
      generation &+= 1
      interactive.insert(token)
      return warm?.1
    }
    cancel?()
    return token
  }
  public func endInteractive(_ token: UUID) { _ = lock.withLock { interactive.remove(token) } }
  public func beginWarm(cancel: @escaping @Sendable () -> Void) -> UUID? {
    lock.withLock {
      guard interactive.isEmpty, warm == nil else { return nil }
      let token = UUID()
      warm = (token, cancel)
      return token
    }
  }
  public func endWarm(_ token: UUID) { lock.withLock { if warm?.0 == token { warm = nil } } }
}
private final class ThumbnailDecoder: @unchecked Sendable {
  let generator: AVAssetImageGenerator
  init(_ path: String) {
    generator = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: path)))
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 240, height: 160)
  }
}
/// One serial optional decode at a time; one reused generator for each active
/// source identity. Cancellation reaches AVFoundation, not just a UI revision.
public enum ThumbnailResult: @unchecked Sendable {
  case image(CachedThumbnail)
  case preempted, failed, cancelled
}
public actor ThumbnailService {
  public init() {}
  private var memory = ThumbnailLRU(), decoders: [String: ThumbnailDecoder] = [:],
    decoderOrder: [String] = []
  public private(set) var generatorStarts = 0, decodeStarts = 0, cancelled = 0
  public var memoryBytes: Int { memory.bytes }
  public func image(_ asset: Asset, at time: Time, tolerance: Time, path: URL, identity: String)
    async -> CachedThumbnail?
  {
    if case .image(let image) = await result(
      asset, at: time, tolerance: tolerance, path: path, identity: identity)
    {
      return image
    }
    return nil
  }
  public func result(
    _ asset: Asset, at time: Time, tolerance: Time, path: URL, identity: String,
    storageTicket: LibraryTicket? = nil
  )
    async -> ThumbnailResult
  {
    let storageTicket = storageTicket ?? (try? LibraryAvailability.shared.ticket())
    let storageRoot = LibraryLocator.shared.location
    let pathOwned = storageRoot.map { LibraryLocator.contains(path, in: $0) } ?? false
    let readingMedia = MediaProtection.shared.pin([URL(fileURLWithPath: asset.path)])
    defer { readingMedia.release() }
    let key = path.path
    if let cached = memory.get(key) { return .image(cached) }
    if Task.isCancelled {
      cancelled += 1
      return .cancelled
    }
    let identity = identity + "|" + asset.path
    let decoder: ThumbnailDecoder?
    if asset.kind == .stillImage {
      decoder = nil
    } else if let existing = decoders[identity] {
      decoder = existing
    } else {
      let value = ThumbnailDecoder(asset.path)
      decoders[identity] = value
      decoderOrder.append(identity)
      generatorStarts += 1
      decoder = value
      while decoderOrder.count > 8 { decoders[decoderOrder.removeFirst()] = nil }
    }
    var token: UUID?
    while token == nil {
      if Task.isCancelled {
        cancelled += 1
        return .cancelled
      }
      token = ThumbnailBudget.shared.beginWarm { decoder?.generator.cancelAllCGImageGeneration() }
      if token == nil {
        do { try await Task.sleep(for: .milliseconds(5)) } catch {
          cancelled += 1
          return .cancelled
        }
      }
    }
    let generation = ThumbnailBudget.shared.preemptionGeneration
    defer { ThumbnailBudget.shared.endWarm(token!) }
    // Reentrant callers may have completed this same bucket while we waited.
    if let cached = memory.get(key) { return .image(cached) }
    var result: CGImage?
    if let source = CGImageSourceCreateWithURL(path as CFURL, nil) {
      result = CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
    if result == nil {
      decodeStarts += 1
      if asset.kind == .stillImage,
        let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: asset.path) as CFURL, nil)
      {
        result = CGImageSourceCreateThumbnailAtIndex(
          source, 0,
          [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 240,
            kCGImageSourceCreateThumbnailWithTransform: true,
          ] as CFDictionary)
      } else if let decoder {
        decoder.generator.requestedTimeToleranceBefore = tolerance.cmTime
        decoder.generator.requestedTimeToleranceAfter = tolerance.cmTime
        result = await withTaskCancellationHandler {
          try? await decoder.generator.image(at: time.cmTime).image
        } onCancel: {
          decoder.generator.cancelAllCGImageGeneration()
        }
      }
      if Task.isCancelled {
        cancelled += 1
        return .cancelled
      }
      if generation != ThumbnailBudget.shared.preemptionGeneration { return .preempted }
      if let result, pathOwned, let storageTicket {
        do {
          try LibraryAvailability.shared.install(storageTicket) {
            let temporary = path.deletingLastPathComponent().appendingPathComponent(
              ".\(UUID()).png")
            defer { try? FileManager.default.removeItem(at: temporary) }
            if let dest = CGImageDestinationCreateWithURL(
              temporary as CFURL, "public.png" as CFString, 1, nil)
            {
              CGImageDestinationAddImage(dest, result, nil)
              if CGImageDestinationFinalize(dest), let data = try? Data(contentsOf: temporary) {
                try data.write(to: path, options: .atomic)
              }
            }
          }
        } catch { return .cancelled }
      }
    }
    guard let result else { return .failed }
    let cached = CachedThumbnail(result)
    memory.insert(cached, key: key)
    return .image(cached)
  }
}
