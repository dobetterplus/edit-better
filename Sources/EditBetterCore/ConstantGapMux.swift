@preconcurrency import AVFoundation
import AudioToolbox
import Foundation

/// A long, wholly silent black scene has identical media at every frame. Encode
/// one closed GOP through the normal compositor, then mux copies of that GOP and
/// a zero AAC packet. Never applies to a scene containing any asset/effect media.
public enum ConstantGapMux {
  public static func eligible(plan:RenderPlan,options:ExportOptions,timing:ExportTiming) -> Bool {
    plan.segments.isEmpty && plan.roots.isEmpty && options.codec != .proResLT
      && timing.frames >= 150 && timing.samples%1024 == 0
  }
  private static func packets(_ asset:AVAsset, type:AVMediaType) async throws -> [CMSampleBuffer] {
    guard let track = try await asset.loadTracks(withMediaType:type).first else { throw RenderError.missingFrame }
    let reader = try AVAssetReader(asset:asset), output = AVAssetReaderTrackOutput(track:track,outputSettings:nil)
    guard reader.canAdd(output) else { throw RenderError.missingFrame }; reader.add(output)
    guard reader.startReading() else { throw reader.error ?? RenderError.missingFrame }
    defer { reader.cancelReading() }
    var result:[CMSampleBuffer] = []
    while let sample = output.copyNextSampleBuffer() {
      if CMSampleBufferGetNumSamples(sample)>0 && CMSampleBufferGetDataBuffer(sample) != nil { result.append(sample) }
    }
    guard reader.status == .completed else { throw reader.error ?? RenderError.missingFrame }
    return result
  }
  public static func write(seed:URL,to movie:URL,rate:FrameRate,timing:ExportTiming,
    watchdog:ExportWatchdog,revisions:ExportSourceRevisions? = nil,
    container:ExportContainer = .mp4, progress:@Sendable (Double) -> Void = {_ in}) async throws {
    let lease = MediaProtection.shared.pin([seed]); defer { lease.release() }
    try MediaProtection.shared.validate([movie])
    watchdog.touch("constant gap packet seed")
    let asset = AVURLAsset(url:seed), pictures = try await packets(asset,type:.video), audio = try await packets(asset,type:.audio)
    guard pictures.count >= 15, let first = pictures.first,
      let videoFormat = CMSampleBufferGetFormatDescription(first),
      let audioFormat = audio.first.flatMap({CMSampleBufferGetFormatDescription($0)}) else {
      throw EditError.invalid("Constant gap seed missing media: videoPackets=\(pictures.count) audioBuffers=\(audio.count)")
    }
    print("GAP SEED videoPackets=\(pictures.count) audioBuffers=\(audio.count) firstAudioNumSamples=\(audio.first.map(CMSampleBufferGetNumSamples) ?? 0) audioFormat=\(String(describing:CMAudioFormatDescriptionGetStreamBasicDescription(audioFormat)?.pointee))")
    let sound = container == .mp4 ? try aacPacket(audio) : nil
    let outputAudioFormat = sound.flatMap(CMSampleBufferGetFormatDescription)
    let gop = Array(pictures.prefix(15))
    for (n,packet) in gop.enumerated() {
      let attrs = CMSampleBufferGetSampleAttachmentsArray(packet,createIfNecessary:false) as? [[CFString:Any]]
      let sync = !(attrs?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
      guard sync == (n == 0) else { throw EditError.invalid("Gap seed GOP not closed/exact at \(n): sync=\(sync)") }
    }
    let (writer,video,sounds) = try AVWriterGuard.configuration {
      let writer = try AVAssetWriter(outputURL:movie,fileType:container == .mov ? .mov : .mp4); writer.movieTimeScale = timing.movieTimescale
      let video = AVAssetWriterInput(mediaType:.video,outputSettings:nil,sourceFormatHint:videoFormat)
      video.mediaTimeScale = timing.videoTimescale
      let sounds = outputAudioFormat.map { AVAssetWriterInput(mediaType:.audio,outputSettings:nil,sourceFormatHint:$0) }
      guard writer.canAdd(video) && (sounds.map(writer.canAdd) ?? true) else { throw EditError.invalid("Gap passthrough inputs unavailable") }
      writer.add(video); if let sounds { writer.add(sounds) }
      guard writer.startWriting() else { throw writer.error ?? RenderError.missingFrame }; writer.startSession(atSourceTime:.zero)
      return (writer,video,sounds)
    }
    watchdog.setInterrupt { if writer.status == .writing { writer.cancelWriting() } }
    defer { watchdog.setInterrupt(nil); if writer.status == .writing { writer.cancelWriting() } }
    let block = sound.flatMap(CMSampleBufferGetDataBuffer), packetSize = block.map(CMBlockBufferGetDataLength) ?? 0
    var packet = Data(count:packetSize)
    if let block { try packet.withUnsafeMutableBytes { data in
      guard CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:packetSize,destination:data.baseAddress!)==noErr else { throw RenderError.missingFrame }
    }
    }
    // The codec may author an AAC priming edit; a standard empty tail edit
    // restores that silent interval to the exact presentation endpoint.
    let packetCount = container == .mp4 ? timing.samples/1024 : 0
    var frame:Int64 = 0, audioAt:Int64 = 0, videoDone = false, audioDone = container == .mov, iterations = 0
    while !videoDone || !audioDone {
      try watchdog.check(); try revisions?.verifyMetadata()
      var advanced = false
      if !videoDone && frame == timing.frames { try AVWriterGuard.configuration { video.markAsFinished() }; videoDone = true; advanced = true }
      if !audioDone && audioAt == packetCount { try AVWriterGuard.configuration { sounds!.markAsFinished() }; audioDone = true; advanced = true }
      if !videoDone && video.isReadyForMoreMediaData {
        if frame == timing.frames { video.markAsFinished(); videoDone = true }
        else {
          let count = Int(min(15,timing.frames-frame))
          let sample = try repeatedVideo(gop,format:videoFormat,count:count,start:frame,rate:rate,timing:timing)
          guard try AVWriterGuard.configuration({video.append(sample)}) else { throw writer.error ?? RenderError.missingFrame }
          frame += Int64(count); advanced = true
        }
      }
      if !audioDone && (sounds?.isReadyForMoreMediaData ?? false) {
        if audioAt == packetCount { sounds!.markAsFinished(); audioDone = true }
        else {
          let count = Int(min(512,packetCount-audioAt)), sample = try repeatedAudio(packet,format:outputAudioFormat!,count:count,at:audioAt*1024)
          guard try AVWriterGuard.configuration({sounds!.append(sample)}) else { throw writer.error ?? RenderError.missingFrame }
          audioAt += Int64(count); advanced = true
        }
      }
      if writer.status == .failed { throw writer.error ?? RenderError.missingFrame }
      let detail = "video=\(frame)/\(timing.frames) audioPackets=\(audioAt)/\(packetCount) videoReady=\(video.isReadyForMoreMediaData) audioReady=\((sounds?.isReadyForMoreMediaData ?? false))"
      if advanced { watchdog.touch("constant gap mux",detail) } else { watchdog.context(detail); try await Task.sleep(for:.milliseconds(1)) }
      iterations += 1
      if iterations%256 == 0 { progress(min(Double(frame)/Double(timing.frames),(packetCount == 0 ? 1 : Double(audioAt)/Double(packetCount)))); await Task.yield() }
    }
    watchdog.touch("constant gap finish"); try revisions?.verifyMetadata()
    try AVWriterGuard.configuration { writer.endSession(atSourceTime:timing.duration.cmTime) }
    try AVWriterGuard.configuration { writer.finishWriting {} }
    while writer.status == .writing { try watchdog.check(); try await Task.sleep(for:.milliseconds(1)) }
    try watchdog.check()
    guard writer.status == .completed else { throw writer.error ?? RenderError.missingFrame }
    if container == .mp4 { try await MovieSilentAudioPadding.apply(to:movie,target:timing.duration) }
    else { try await SparseSilentMovieAudio.append(to:movie,seed:seed,timing:timing) }
    print("EXPORT CONSTANT GAP COMPLETE video=\(frame) audioSamples=\(audioAt*1024) closedGOP=15, native passthrough (no repeated encodes)")
  }
  /// Native readers may coalesce many AAC packets in one buffer. Select an
  /// individual packet using CoreMedia's sample table, never buffer count == 1.
  public static func aacPacket(_ buffers:[CMSampleBuffer]) throws -> CMSampleBuffer {
    for buffer in buffers {
      guard let format = CMSampleBufferGetFormatDescription(buffer), let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format),
        asbd.pointee.mFormatID == kAudioFormatMPEG4AAC && asbd.pointee.mFramesPerPacket == 1024
        && asbd.pointee.mSampleRate == 48000 && asbd.pointee.mChannelsPerFrame == 2 else { continue }
      for index in 0..<CMSampleBufferGetNumSamples(buffer) {
        var packet:CMSampleBuffer?
        let status = CMSampleBufferCopySampleBufferForRange(allocator:kCFAllocatorDefault,sampleBuffer:buffer,
          sampleRange:CFRange(location:index,length:1),sampleBufferOut:&packet)
        guard status == noErr, let packet, let block = CMSampleBufferGetDataBuffer(packet), CMBlockBufferGetDataLength(block)>0 else { continue }
        if CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(packet),CMTime(value:1,timescale:2)) > 0 {
          print("GAP AAC PACKET sourceBufferSamples=\(CMSampleBufferGetNumSamples(buffer)) index=\(index) selectedSamples=\(CMSampleBufferGetNumSamples(packet)) size=\(CMBlockBufferGetDataLength(block)) PTS=\(CMSampleBufferGetPresentationTimeStamp(packet))")
          return packet
        }
      }
    }
    throw EditError.invalid("Constant gap AAC seed rejected: \(buffers.map { "samples=\(CMSampleBufferGetNumSamples($0)) PTS=\(CMSampleBufferGetPresentationTimeStamp($0)) format=\(String(describing:CMSampleBufferGetFormatDescription($0).flatMap(CMAudioFormatDescriptionGetStreamBasicDescription)?.pointee))" }.prefix(4))")
  }
  static func repeatedVideo(_ gop:[CMSampleBuffer],format:CMVideoFormatDescription,count:Int,start:Int64,
    rate:FrameRate,timing:ExportTiming) throws -> CMSampleBuffer {
    var bytes = Data(), sizes:[Int] = [], times:[CMSampleTimingInfo] = []
    for n in 0..<count {
      let block = CMSampleBufferGetDataBuffer(gop[n])!, size = CMBlockBufferGetDataLength(block)
      var data = Data(count:size)
      let status = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:size,destination:$0.baseAddress!) }
      guard status == noErr else { throw RenderError.missingFrame }
      bytes.append(data); sizes.append(size)
      times.append(CMSampleTimingInfo(duration:try timing.frameDuration(start+Int64(n),rate:rate),
        presentationTimeStamp:try rate.time(start+Int64(n)).cmTime,decodeTimeStamp:try rate.time(start+Int64(n)).cmTime))
    }
    var block:CMBlockBuffer?, sample:CMSampleBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator:kCFAllocatorDefault,memoryBlock:nil,blockLength:bytes.count,
      blockAllocator:kCFAllocatorDefault,customBlockSource:nil,offsetToData:0,dataLength:bytes.count,flags:0,blockBufferOut:&block)==noErr,let block else { throw RenderError.missingFrame }
    let status = bytes.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with:$0.baseAddress!,blockBuffer:block,offsetIntoDestination:0,dataLength:$0.count) }
    guard status == noErr else { throw RenderError.missingFrame }
    guard CMSampleBufferCreateReady(allocator:kCFAllocatorDefault,dataBuffer:block,formatDescription:format,sampleCount:count,
      sampleTimingEntryCount:count,sampleTimingArray:&times,sampleSizeEntryCount:count,sampleSizeArray:&sizes,sampleBufferOut:&sample)==noErr,let sample else { throw RenderError.missingFrame }
    let attributes = CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:true)! as NSArray
    for n in 0..<count {
      let source = CMSampleBufferGetSampleAttachmentsArray(gop[n],createIfNecessary:false) as? [[CFString:Any]]
      let destination = attributes[n] as! NSMutableDictionary
      for (key,value) in source?.first ?? [:] { destination[key] = value }
    }
    return sample
  }
  static func repeatedAudio(_ packet:Data,format:CMAudioFormatDescription,count:Int,at:Int64) throws -> CMSampleBuffer {
    var bytes = Data(); bytes.reserveCapacity(packet.count*count)
    for _ in 0..<count { bytes.append(packet) }
    var block:CMBlockBuffer?, sample:CMSampleBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator:kCFAllocatorDefault,memoryBlock:nil,blockLength:bytes.count,
      blockAllocator:kCFAllocatorDefault,customBlockSource:nil,offsetToData:0,dataLength:bytes.count,flags:0,blockBufferOut:&block)==noErr, let block else { throw RenderError.missingFrame }
    let status = bytes.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with:$0.baseAddress!,blockBuffer:block,offsetIntoDestination:0,dataLength:$0.count) }
    guard status == noErr else { throw RenderError.missingFrame }
    var sizes = [Int](repeating:packet.count,count:count)
    var timing = CMSampleTimingInfo(duration:CMTime(value:1024,timescale:48000),presentationTimeStamp:CMTime(value:at,timescale:48000),decodeTimeStamp:.invalid)
    guard CMSampleBufferCreateReady(allocator:kCFAllocatorDefault,dataBuffer:block,formatDescription:format,sampleCount:count,
      sampleTimingEntryCount:1,sampleTimingArray:&timing,sampleSizeEntryCount:count,sampleSizeArray:&sizes,sampleBufferOut:&sample)==noErr, let sample else { throw RenderError.missingFrame }
    return sample
  }
}
