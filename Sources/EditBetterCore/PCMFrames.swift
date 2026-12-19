@preconcurrency import AVFoundation
import AudioToolbox
import Foundation

public enum PCMFrames {
  /// Each mData pointer is bounded by that buffer's own mDataByteSize. Core Media
  /// supplies retained backing for fragmented blocks and planar audio; total
  /// CMBlockBuffer length is never treated as one pointer's readable length.
  public static func read(_ sample: CMSampleBuffer, _ body: (Float, Int, Int) -> Void) throws {
    let samples = CMSampleBufferGetNumSamples(sample)
    if samples == 0 { return }
    guard let description = CMSampleBufferGetFormatDescription(sample),
      let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
      pcm.mFormatID == kAudioFormatLinearPCM
    else { throw EditError.invalid("Waveform requires PCM") }
    let width = Int(pcm.mBitsPerChannel / 8)
    guard [2, 3, 4, 8].contains(width) else { throw EditError.invalid("Unsupported PCM width") }
    var size = 0
    var retained: CMBlockBuffer?
    _ = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
      sample, bufferListSizeNeededOut: &size, bufferListOut: nil, bufferListSize: 0,
      blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
    guard size > 0 else { throw EditError.invalid("PCM buffer list unavailable") }
    let storage = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
    defer { storage.deallocate() }
    let list = storage.bindMemory(to: AudioBufferList.self, capacity: 1)
    guard
      CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        sample, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: size,
        blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
        flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
        blockBufferOut: &retained) == noErr
    else { throw EditError.invalid("PCM extraction failed") }
    let big = pcm.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
    let floating = pcm.mFormatFlags & kAudioFormatFlagIsFloat != 0
    let integerScale = Float(pow(2, Double(width * 8 - 1)))
    var channelBase = 0
    for buffer in UnsafeMutableAudioBufferListPointer(list) {
      guard let data = buffer.mData else { continue }
      let channels = max(1, Int(buffer.mNumberChannels))
      let bytes = UnsafeRawPointer(data).assumingMemoryBound(to: UInt8.self)
      let frameBytes = width * channels
      let frames = min(samples, Int(buffer.mDataByteSize) / frameBytes)
      for frame in 0..<frames {
        for channel in 0..<channels {
          let offset = frame * frameBytes + channel * width
          var bits: UInt64 = 0
          for byte in 0..<width {
            bits |= UInt64(bytes[offset + byte]) << (8 * (big ? width - 1 - byte : byte))
          }
          let value: Float
          if floating && width == 4 {
            value = Float(bitPattern: UInt32(bits))
          } else if floating && width == 8 {
            value = Float(Double(bitPattern: bits))
          } else {
            let shift = 64 - width * 8
            value =
              Float(Int64(bitPattern: bits << shift) >> shift)
              / integerScale
          }
          body(value, frame, channelBase + channel)
        }
      }
      channelBase += channels
    }
    _ = retained  // lifetime extends through every sample read
  }
}
