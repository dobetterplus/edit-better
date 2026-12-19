@preconcurrency import AVFoundation
import Foundation

/// Only for a wholly silent gap export: pad the AAC priming shortfall with a
/// standard EMPTY edit, not fabricated compressed samples or a shifted picture.
/// Chunk offsets/media bytes are untouched. The result is native-read verified.
enum MovieSilentAudioPadding {
  static func apply(to movie:URL,target:Time) async throws {
    func endpoint() async throws -> CMTime {
      let track = try await AVURLAsset(url:movie).loadTracks(withMediaType:.audio).first!
      return CMTimeRangeGetEnd(try await track.load(.timeRange))
    }
    let before = try await endpoint()
    if CMTimeCompare(before,target.cmTime)==0 { return }
    let missing = CMTimeSubtract(target.cmTime,before)
    guard CMTimeCompare(missing,.zero)>0 && CMTimeCompare(missing,CMTime(value:1,timescale:10))<=0 else {
      throw EditError.invalid("Unexpected silent AAC shortfall: target=\(target) endpoint=\(before)")
    }
    let total = UInt64(CMTimeConvertScale(target.cmTime,timescale:48000,method:.roundHalfAwayFromZero).value)
    let presented = UInt64(CMTimeConvertScale(before,timescale:48000,method:.roundHalfAwayFromZero).value)
    var changed = 0
    try MovieAperture.rewriteFile(movie) { try rewrite($0,total:total,presented:presented,changed:&changed) }
    guard changed == 1 else { throw EditError.invalid("Silent audio padding changed \(changed) tracks") }
    let after = try await endpoint()
    print("EXPORT SILENT AAC EDIT endpoint before=\(before) after=\(after) target=\(target), standard empty tail, source media unchanged")
    guard CMTimeCompare(after,target.cmTime)==0 else { throw EditError.invalid("Silent AAC empty edit did not reach target: \(after)") }
  }
  static func children(_ payload:Data) throws -> [MovieAperture.Atom] { try MovieAperture.atoms(payload,from:0) }
  static func isAudio(_ trak:Data) throws -> Bool {
    let root = try children(trak)[0], payload = Data(trak[root.header..<root.end])
    guard let mdia = try children(payload).first(where:{$0.type == "mdia"}) else { return false }
    let media = Data(payload[(mdia.start+mdia.header)..<mdia.end])
    guard let handler = try children(media).first(where:{$0.type == "hdlr"}) else { return false }
    let body = Data(media[(handler.start+handler.header)..<handler.end])
    return body.count >= 12 && String(data:body[8..<12],encoding:.ascii)=="soun"
  }
  static func rewrite(_ data:Data,total:UInt64,presented:UInt64,changed:inout Int) throws -> Data {
    let atom = try children(data)[0], body = Data(data[atom.header..<atom.end])
    if atom.type == "moov" {
      var updated = Data()
      for c in try children(body) {
        let part = Data(body[c.start..<c.end])
        if c.type == "trak", try isAudio(part) { updated += try padTrack(part,total:total,presented:presented,changed:&changed) }
        else { updated += part }
      }
      return try MovieAperture.box("moov",updated)
    }
    return data
  }
  static func padTrack(_ data:Data,total:UInt64,presented:UInt64,changed:inout Int) throws -> Data {
    let atom = try children(data)[0], body = Data(data[atom.header..<atom.end])
    var updated = Data(), hasEdit = false
    for c in try children(body) {
      let part = Data(body[c.start..<c.end])
      if c.type == "tkhd" {
        var header = Data(part[c.header..<part.count])
        guard !header.isEmpty else { throw EditError.invalid("Truncated audio tkhd") }
        let wide = header[0] == 1, offset = wide ? 28 : 20, bytes = wide ? 8 : 4
        guard header.count >= offset+bytes && (wide || total<=UInt32.max) else { throw EditError.invalid("Silent audio tkhd overflow") }
        header.replaceSubrange(offset..<offset+bytes,with:MovieAperture.put(total,bytes))
        updated += try MovieAperture.box("tkhd",header)
      } else if c.type == "edts" {
        let edit = Data(part[c.header..<part.count]); var edits = Data()
        for entry in try children(edit) {
          if entry.type != "elst" { edits += edit[entry.start..<entry.end]; continue }
          var table = Data(edit[(entry.start+entry.header)..<entry.end])
          guard table.count >= 8 else { throw EditError.invalid("Truncated audio edit list") }
          let wide = table[0] == 1, width = wide ? 8 : 4
          guard table.count == 8+width*2+4 && MovieAperture.integer(table,4,4)==1 else { throw EditError.invalid("Silent AAC edit list shape") }
          let active = MovieAperture.integer(table,8,width)
          print("SILENT AAC ELST declared=\(active) nativePresented=\(presented) target=\(total) mediaOffset=\(MovieAperture.integer(table,8+width,width))")
          guard total > presented && total-presented <= 4800 && active >= presented && active <= total+4800 else { throw EditError.invalid("Silent AAC edit list duration mismatch") }
          table.replaceSubrange(4..<8,with:MovieAperture.put(2,4))
          table.replaceSubrange(8..<8+width,with:MovieAperture.put(presented,width))
          table += MovieAperture.put(total-presented,width) + Data(repeating:255,count:width) + MovieAperture.put(0x00010000,4)
          edits += try MovieAperture.box("elst",table); hasEdit = true
        }
        updated += try MovieAperture.box("edts",edits)
      } else { updated += part }
    }
    guard hasEdit else { throw EditError.invalid("Silent AAC priming edit list missing") }
    changed += 1
    return try MovieAperture.box("trak",updated)
  }
}
