@preconcurrency import AVFoundation
import AudioToolbox
import Foundation

/// The movie's internal mix can be RF64. Read our packed PCM directly so export
/// never depends on a platform RF64 demuxer's 32-bit RIFF length behavior.
public final class PCM24SampleSource {
  public let format:CMAudioFormatDescription, frames:Int64, channels:Int
  private let file:FileHandle
  private var at:Int64 = 0
  private let blockFrames:Int64
  public init(url:URL, channels:Int, frames:Int64, blockFrames:Int = 4096) throws {
    self.frames = frames; self.channels = channels; self.blockFrames = Int64(max(1,min(65536,blockFrames)))
    file = try FileHandle(forReadingFrom:url)
    let header = PCM24WaveWriter.header(channels:channels,frames:frames)
    guard try file.read(upToCount:header.count) == header else { throw EditError.invalid("Internal export mix header changed") }
    var asbd = AudioStreamBasicDescription(mSampleRate:48000,mFormatID:kAudioFormatLinearPCM,
      mFormatFlags:kAudioFormatFlagIsSignedInteger|kAudioFormatFlagIsPacked,mBytesPerPacket:UInt32(channels*3),
      mFramesPerPacket:1,mBytesPerFrame:UInt32(channels*3),mChannelsPerFrame:UInt32(channels),mBitsPerChannel:24,mReserved:0)
    var description:CMAudioFormatDescription?
    let status = CMAudioFormatDescriptionCreate(allocator:kCFAllocatorDefault,asbd:&asbd,layoutSize:0,layout:nil,
      magicCookieSize:0,magicCookie:nil,extensions:nil,formatDescriptionOut:&description)
    guard status == noErr,let description else { throw EditError.invalid("Internal mix PCM format: \(status)") }
    format = description
  }
  deinit { try? file.close() }
  public func seek(toSample sample:Int64) throws {
    guard sample >= 0 && sample <= frames else { throw EditError.invalid("Mix seek outside sample range") }
    try file.seek(toOffset:UInt64(PCM24WaveWriter.header(channels:channels,frames:frames).count)+UInt64(sample)*UInt64(channels)*3)
    at = sample
  }
  public var isExhausted:Bool { at >= frames }
  public func next() throws -> CMSampleBuffer? {
    guard at < frames else { return nil }
    let count = Int(min(blockFrames,frames-at)), bytes = count*channels*3
    var data = Data()
    while data.count < bytes {
      guard let chunk = try file.read(upToCount:bytes-data.count),!chunk.isEmpty else { throw EditError.invalid("Internal mix ended early") }
      data.append(chunk)
    }
    var block:CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator:kCFAllocatorDefault,memoryBlock:nil,blockLength:bytes,
      blockAllocator:kCFAllocatorDefault,customBlockSource:nil,offsetToData:0,dataLength:bytes,flags:0,blockBufferOut:&block) == noErr,
      let block else { throw EditError.invalid("Export audio block") }
    try data.withUnsafeBytes { buffer in
      guard CMBlockBufferReplaceDataBytes(with:buffer.baseAddress!,blockBuffer:block,offsetIntoDestination:0,dataLength:bytes) == noErr
      else { throw EditError.invalid("Export audio bytes") }
    }
    var timing = CMSampleTimingInfo(duration:CMTime(value:1,timescale:48000),presentationTimeStamp:CMTime(value:at,timescale:48000),decodeTimeStamp:.invalid)
    var size = channels*3, sample:CMSampleBuffer?
    let status = CMSampleBufferCreateReady(allocator:kCFAllocatorDefault,dataBuffer:block,formatDescription:format,
      sampleCount:count,sampleTimingEntryCount:1,sampleTimingArray:&timing,sampleSizeEntryCount:1,sampleSizeArray:&size,sampleBufferOut:&sample)
    guard status == noErr,let sample else { throw EditError.invalid("Export audio samples: \(status)") }
    at += Int64(count); return sample
  }
}
