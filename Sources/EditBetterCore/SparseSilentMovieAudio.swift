@preconcurrency import AVFoundation
import Foundation

/// Wholly silent gap MOV only. Validate the writer-authored PCM24 format and
/// describe it as canonical QuickTime in24 (signed, packed, little-endian stereo);
/// append a sparse 64-bit mdat with 128-frame table packets and bounded-size
/// chunks, with native format, endpoint and PCM readback verification.
/// This is PCM, not compressed silence or AAC hidden in a MOV.
enum SparseSilentMovieAudio {
  static func readMoov(_ url:URL) throws -> Data {
    let file = try FileHandle(forReadingFrom:url); defer { try? file.close() }
    let end = try file.seekToEnd(); var at:UInt64 = 0
    while at < end {
      try file.seek(toOffset:at)
      guard let h = try file.read(upToCount:16), h.count>=8 else { throw EditError.invalid("Sparse MOV truncated header") }
      let n = MovieAperture.integer(h,0,4)
      let size = n == 1 ? MovieAperture.integer(h,8,8) : n == 0 ? end-at : n
      guard size>=8 && size<=end-at else { throw EditError.invalid("Sparse MOV atom size") }
      if String(data:h[4..<8],encoding:.ascii)=="moov" {
        guard size<=512*1024*1024 else { throw EditError.invalid("Sparse MOV oversized metadata") }
        try file.seek(toOffset:at)
        guard let data = try file.read(upToCount:Int(size)),data.count==size else { throw EditError.invalid("Sparse MOV metadata read") }
        return data
      }
      at += size
    }
    throw EditError.invalid("Sparse MOV moov missing")
  }
  static func append(to movie:URL,seed:URL,timing:ExportTiming) async throws {
    let source = AVURLAsset(url:seed)
    guard let audio = try await source.loadTracks(withMediaType:.audio).first,
      let format = try await audio.load(.formatDescriptions).first,
      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format) else { throw EditError.invalid("MOV seed missing PCM format") }
    let a = asbd.pointee
    guard a.mFormatID == kAudioFormatLinearPCM && a.mSampleRate == 48000 && a.mChannelsPerFrame == 2
      && a.mBitsPerChannel == 24 && a.mBytesPerFrame == 6 && a.mFormatFlags & kAudioFormatFlagIsBigEndian == 0 else { throw EditError.invalid("MOV seed is not stereo PCM24/48k: \(a)") }
    let moov = try readMoov(seed), root = try MovieAperture.atoms(moov,from:0)[0], body = Data(moov[root.header..<root.end])
    var template:Data?
    for track in try MovieAperture.atoms(body,from:0) where track.type == "trak" {
      let data = Data(body[track.start..<track.end])
      if try MovieSilentAudioPadding.isAudio(data) { template = data; break }
    }
    guard let template, timing.samples<=UInt32.max else { throw EditError.invalid("MOV PCM template/sample count unsupported") }
    let file = try FileHandle(forUpdating:movie); defer { try? file.close() }
    let end = try file.seekToEnd(), bytes = UInt64(timing.samples)*6, first = end+16
    try file.write(contentsOf:MovieAperture.put(1,4)+Data("mdat".utf8)+MovieAperture.put(bytes+16,8))
    if bytes>0 { try file.seek(toOffset:first+bytes-1); try file.write(contentsOf:Data([0])) }
    try file.synchronize()
    let audioTrack = try rewrite(template,samples:UInt64(timing.samples),offset:first)
    try MovieAperture.rewriteFile(movie) { moov in
      let atom = try MovieAperture.atoms(moov,from:0)[0]
      return try MovieAperture.box("moov",Data(moov[atom.header..<atom.end])+audioTrack)
    }
    let result = AVURLAsset(url:movie)
    print("SPARSE MOV NATIVE TRACKS \(try await result.load(.tracks).map { $0.trackID }) samples=\(timing.samples) dataOffset=\(first)")
    guard let track = try await result.loadTracks(withMediaType:.audio).first,
      let nativeFormat = try await track.load(.formatDescriptions).first,
      let native = CMAudioFormatDescriptionGetStreamBasicDescription(nativeFormat) else { throw EditError.invalid("Sparse MOV native PCM format missing: samples=\(timing.samples) seedFormat=\(a)") }
    let range = try await track.load(.timeRange)
    guard CMTimeCompare(CMTimeRangeGetEnd(range),timing.duration.cmTime)==0 && native.pointee.mBitsPerChannel == 24
      && native.pointee.mSampleRate == 48000 && native.pointee.mChannelsPerFrame == 2 else {
      throw EditError.invalid("Sparse MOV native format/endpoint mismatch: \(range) \(native.pointee)")
    }
    // Read the last sample from the actual sparse movie, not just its header.
    let reader = try AVAssetReader(asset:result), output = AVAssetReaderTrackOutput(track:track,outputSettings:nil)
    guard reader.canAdd(output) else { throw EditError.invalid("Sparse MOV PCM reader") }; reader.add(output)
    reader.timeRange = CMTimeRange(start:CMTime(value:timing.samples-1,timescale:48000),duration:CMTime(value:1,timescale:48000))
    guard reader.startReading() else { throw reader.error ?? RenderError.missingFrame }
    defer { reader.cancelReading() }
    var sample = output.copyNextSampleBuffer()
    while sample.map({CMSampleBufferGetNumSamples($0)==0}) == true { sample = output.copyNextSampleBuffer() }
    guard let sample,let buffer = CMSampleBufferGetDataBuffer(sample) else { throw EditError.invalid("Sparse MOV last PCM sample missing") }
    var values = Data(count:CMBlockBufferGetDataLength(buffer))
    let status = values.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(buffer,atOffset:0,dataLength:$0.count,destination:$0.baseAddress!) }
    guard status == noErr && values.allSatisfy({$0==0}) else { throw EditError.invalid("Sparse MOV PCM not silent") }
    print("EXPORT SILENT MOV PCM24 samples=\(timing.samples) bytes=\(bytes) lastSampleZero=true exactEndpoint=\(range) chunks<=65536 frames")
  }
  static func rewrite(_ data:Data,samples:UInt64,offset:UInt64) throws -> Data {
    let atom = try MovieAperture.atoms(data,from:0)[0], body = Data(data[atom.header..<atom.end])
    func box(_ name:String,_ body:Data) throws -> Data { try MovieAperture.box(name,body) }
    func u(_ n:UInt64,_ width:Int = 4) -> Data { MovieAperture.put(n,width) }
    if ["trak","mdia","minf","stbl"].contains(atom.type) {
      var result = Data()
      for child in try MovieAperture.atoms(body,from:0) {
        if child.type == "edts" { continue } // PCM has no priming; source starts at zero.
        if atom.type == "stbl" && !["stsd","stts","stsc","stsz","stco","co64"].contains(child.type) { continue }
        result += try rewrite(Data(body[child.start..<child.end]),samples:samples,offset:offset)
      }
      return try box(atom.type,result)
    }
    if atom.type == "tkhd" || atom.type == "mdhd" {
      var p = body
      guard !p.isEmpty else { throw EditError.invalid("Sparse MOV track header") }
      let wide = p[0] == 1, start = wide ? 28 : 20, width = wide ? 8 : 4
      guard p.count>=start+width else { throw EditError.invalid("Sparse MOV duration header") }
      // A 24-hour 48k duration exceeds signed 32-bit. Author version-1
      // headers even though ISO's v0 field is unsigned; native readers require
      // the wide representation for these long QuickTime PCM tracks.
      if !wide {
        var flags = Data(p[0..<4]); flags[0] = 1
        let dates = u(MovieAperture.integer(p,4,4),8)+u(MovieAperture.integer(p,8,4),8)
        if atom.type == "mdhd" {
          guard MovieAperture.integer(p,12,4)==48000 else { throw EditError.invalid("PCM media timebase is not 48k") }
          p = flags+dates+Data(p[12..<16])+u(samples,8)+Data(p[20..<p.count])
        } else { p = flags+dates+u(2)+Data(p[16..<20])+u(samples,8)+Data(p[24..<p.count]) }
      } else if atom.type == "mdhd" {
        guard MovieAperture.integer(p,20,4)==48000 else { throw EditError.invalid("PCM media timebase is not 48k") }
        p.replaceSubrange(24..<32,with:u(samples,8))
      } else {
        p.replaceSubrange(28..<36,with:u(samples,8));p.replaceSubrange(20..<24,with:u(2))
      }
      return try box(atom.type,p)
    }
    let framesPerPacket:UInt64 = 128, packets = samples/framesPerPacket
    guard samples%framesPerPacket == 0 else { throw EditError.invalid("PCM packet endpoint not integral") }
    let chunk:UInt64 = 65536, count = (samples+chunk-1)/chunk, tail = samples%chunk
    switch atom.type {
    case "stsd":
      // Canonical QuickTime in24 + little-endian wave declaration. Native
      // lpcm-v2 descriptions reject grouped tables; legacy PCM descriptions
      // support grouping without changing any 24-bit sample bytes.
      var entry = Data(repeating:0,count:6)+u(1,2)+u(1,2)+u(0,2)+u(0)
      entry += u(2,2)+u(16,2)+u(0,2)+u(0,2)+u(48000*65536)
      entry += u(1)+u(3)+u(6)+u(2)
      let wave = try box("wave",box("frma",Data("in24".utf8))+box("endi",u(1,2))+u(8)+Data(repeating:0,count:4))
      let channel = try box("chan",u(0)+u(0x00650002)+u(0)+u(0))
      entry += wave+channel
      return try box("stsd",u(0)+u(1)+box("in24",entry))
    case "stts": return try box("stts",u(0)+u(1)+u(packets)+u(framesPerPacket))
    case "stsz": return try box("stsz",u(0)+u(6*framesPerPacket)+u(packets))
    case "stsc":
      var table = u(0)+u(tail == 0 ? 1 : 2)+u(1)+u(min(samples,chunk)/framesPerPacket)+u(1)
      if tail != 0 && count>1 { table += u(count)+u(tail/framesPerPacket)+u(1) }
      else if count==1 { table = u(0)+u(1)+u(1)+u(packets)+u(1) }
      return try box("stsc",table)
    case "stco","co64":
      var table = u(0)+u(count)
      for n in 0..<count { table += u(offset+n*chunk*6,8) }
      return try box("co64",table)
    default: return data
    }
  }
}
