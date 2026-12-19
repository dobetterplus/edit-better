import Foundation
@preconcurrency import VideoToolbox

/// The Share sheet and the host native-size case ask the actual encoder, rather
/// than assuming that canApply's dictionary validation proves size support.
public enum ExportCodecCapability {
  public struct Result: Sendable { public let supported: Bool, reason: String }
  public static func h264(width: Int, height: Int) -> Result {
    guard width > 0, height > 0, width <= Int(Int32.max) - 1, height <= Int(Int32.max) - 1 else {
      return Result(supported: false, reason: "Invalid canvas")
    }
    let w = width + (width % 2)
    let h = height + (height % 2)
    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(
      allocator: kCFAllocatorDefault, width: Int32(w), height: Int32(h),
      codecType: kCMVideoCodecType_H264,
      encoderSpecification: [
        kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
      ] as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil,
      outputCallback: nil, refcon: nil, compressionSessionOut: &session)
    guard status == noErr, let session else {
      return Result(
        supported: false,
        reason: "H.264 encoder refuses \(w)×\(h) (VideoToolbox \(status)); choose HEVC")
    }
    defer { VTCompressionSessionInvalidate(session) }
    let prepared = VTCompressionSessionPrepareToEncodeFrames(session)
    return Result(
      supported: prepared == noErr,
      reason: prepared == noErr
        ? "H.264 encoder supports \(w)×\(h)"
        : "H.264 encoder refuses \(w)×\(h) (prepare \(prepared)); choose HEVC")
  }
}
