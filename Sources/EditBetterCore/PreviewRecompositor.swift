@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import Darwin
import Foundation

public struct PreviewSources: @unchecked Sendable {
  public let instruction: FrameInstruction, time: Time
  public let sources: [CMPersistentTrackID: CVPixelBuffer]
  public init(instruction: FrameInstruction, time: Time, sources: [CMPersistentTrackID: CVPixelBuffer]) {
    self.instruction = instruction; self.time = time; self.sources = sources
  }
  public func validate() throws {
    guard instruction.delivery == nil else { throw RenderError.invalidInstruction }
    for layer in instruction.layers where !layer.offline && !layer.blank && layer.trackID != kCMPersistentTrackID_Invalid {
      guard sources[layer.trackID] != nil else { throw RenderError.missingFrame }
    }
  }
}
public struct PreviewGenerations: Sendable, Equatable {
  public let motion: UInt64, color: UInt64, kit: UInt64, graphic: UInt64
  public init(motion: UInt64, color: UInt64, kit: UInt64 = 0, graphic: UInt64 = 0) { self.motion = motion; self.color = color; self.kit = kit; self.graphic = graphic }
  public func isNewer(than other: Self) -> Bool {
    motion >= other.motion && color >= other.color && kit >= other.kit && graphic >= other.graphic && self != other
  }
}
/// The engine's synchronous store reads share this immutable value on its GCD
/// rendering thread. Core Image kernels only consume the resulting arguments.
public struct PreviewFrameSnapshot: Sendable {
  public let motion: MotionPreviewStore.Snapshot, color: ColorPreviewStore.Snapshot
  public let kit: KitPreviewStore.Snapshot
  public let graphic: GraphicPreviewStore.Snapshot
  public var generations: PreviewGenerations { .init(motion:motion.generation,color:color.generation,kit:kit.generation,graphic:graphic.generation) }
  private final class Box { let value: PreviewFrameSnapshot; init(_ value: PreviewFrameSnapshot) { self.value = value } }
  public struct Token { fileprivate let previous: UnsafeMutableRawPointer? }
  private static let key: pthread_key_t = {
    var key = pthread_key_t()
    precondition(pthread_key_create(&key, { pointer in
      Unmanaged<Box>.fromOpaque(pointer).release()
    }) == 0)
    return key
  }()
  private static let lock = NSLock()
  nonisolated(unsafe) private static var captures: UInt64 = 0
  public static var captureCount: UInt64 { lock.withLock { captures } }
  public static func capture() -> Self {
    let value = Self(motion:MotionPreviewStore.shared.snapshot(),color:ColorPreviewStore.shared.snapshot(),kit:KitPreviewStore.shared.snapshot(),graphic:GraphicPreviewStore.shared.snapshot())
    lock.withLock { captures &+= 1 }
    return value
  }
  public static var current: Self? {
    pthread_getspecific(key).map { Unmanaged<Box>.fromOpaque($0).takeUnretainedValue().value }
  }
  public static func bind(_ value: Self) -> Token {
    let previous = pthread_getspecific(key)
    precondition(pthread_setspecific(key, Unmanaged.passRetained(Box(value)).toOpaque()) == 0)
    return Token(previous:previous)
  }
  /// LIFO, on the same thread as bind. The previous slot retains its ownership
  /// while nested; replacing the slot never releases that previous binding.
  public static func unbind(_ token: Token) {
    let current = pthread_getspecific(key)
    precondition(pthread_setspecific(key,token.previous) == 0)
    if let current { Unmanaged<Box>.fromOpaque(current).release() }
  }
}
public final class PreviewRecompositor: @unchecked Sendable {
  public let kept: PreviewSources, outputSize: CGSize
  private let pool: CVPixelBufferPool
  public init(_ kept: PreviewSources, outputSize: CGSize) throws {
    try kept.validate()
    guard outputSize.width.isFinite, outputSize.height.isFinite,
      outputSize.width >= 1, outputSize.height >= 1 else { throw RenderError.missingFrame }
    self.kept = kept; self.outputSize = outputSize
    var pool: CVPixelBufferPool?
    guard CVPixelBufferPoolCreate(kCFAllocatorDefault,nil,
      [kCVPixelBufferWidthKey:Int(outputSize.width),kCVPixelBufferHeightKey:Int(outputSize.height),
        kCVPixelBufferPixelFormatTypeKey:kCVPixelFormatType_64RGBAHalf,
        kCVPixelBufferMetalCompatibilityKey:true,kCVPixelBufferIOSurfacePropertiesKey:[:]] as CFDictionary,
      &pool) == kCVReturnSuccess, let pool else { throw RenderError.missingFrame }
    self.pool = pool
  }
  public func render() throws -> ComposedViewerFrame {
    precondition(!Thread.isMainThread, "Preview recompositing must run off main")
    var buffer: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,pool,&buffer) == kCVReturnSuccess,
      let buffer else { throw RenderError.missingFrame }
    let engine = try MetalFrameEngine.shared(), snap = PreviewFrameSnapshot.capture()
    let bound = PreviewFrameSnapshot.bind(snap)
    defer { PreviewFrameSnapshot.unbind(bound) }
    var status: FaceFrameStatus?
    let scope = try engine.render(kept.instruction,at:kept.time,source:{ kept.sources[$0] },to:buffer,captureScope:true,faceStatus:{ status=$0 })
    let tap = scope ?? buffer
    let image = try CompositorDisplayImage.make(tap,engine:engine,deferred:false)
    var frame = ComposedViewerFrame(time:kept.time,image:image,buffer:tap)
    frame.previewGenerations = snap.generations
    frame.faceStatus = status
    return frame
  }
}
