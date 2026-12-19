@preconcurrency import AVFoundation
import Foundation
import CoreGraphics

/// Set the container clap box explicitly. Codec conformance windows (especially
/// 4:2:0 HEVC) cannot represent every odd clean width/height. No media is recoded,
/// and chunk offsets stay unchanged when the rewritten moov is at EOF.
public enum MovieAperture {
  struct Atom { let start:Int, end:Int, header:Int, type:String }
  static func integer(_ data:Data,_ at:Int,_ bytes:Int) -> UInt64 {
    (0..<bytes).reduce(0) { ($0 << 8) | UInt64(data[at+$1]) }
  }
  static func put(_ value:UInt64,_ bytes:Int) -> Data {
    Data((0..<bytes).reversed().map { UInt8((value >> ($0*8)) & 255) })
  }
  static func atoms(_ data:Data,from:Int,context:String = "root") throws -> [Atom] {
    var at = from, result:[Atom] = []
    while at < data.count {
      // QuickTime description extensions can end in a four-byte null word.
      // It is a terminator, not a truncated eight-byte ISO box header.
      if at+4 == data.count && integer(data,at,4) == 0 {
        result.append(Atom(start:at,end:data.count,header:4,type:"terminator")); break
      }
      guard at+8 <= data.count else { throw EditError.invalid("Truncated movie metadata atom at \(context) offset \(at)/\(data.count), tail=\(data[at..<data.count].map{String(format:"%02x",$0)}.joined())") }
      let size = integer(data,at,4), extended = size == 1
      guard !extended || at+16 <= data.count else { throw EditError.invalid("Truncated movie extended atom") }
      let length = size == 0 ? UInt64(data.count-at) : extended ? integer(data,at+8,8) : size
      guard length >= (extended ? 16 : 8), length <= UInt64(data.count-at) else { throw EditError.invalid("Invalid movie metadata atom size") }
      result.append(Atom(start:at,end:at+Int(length),header:extended ? 16 : 8,
        type:String(data:data[(at+4)..<(at+8)],encoding:.ascii) ?? ""))
      at += Int(length)
    }
    return result
  }
  static func box(_ type:String,_ body:Data) throws -> Data {
    guard body.count <= Int(UInt32.max)-8 else { throw EditError.invalid("Movie metadata box too large") }
    return put(UInt64(body.count+8),4)+Data(type.utf8)+body
  }
  public static func clap(_ options:ExportOptions) -> Data {
    var values = put(UInt64(options.width),4)+put(1,4)+put(UInt64(options.height),4)+put(1,4)
    for odd in [options.width%2,options.height%2] {
      values += put(UInt64(UInt32(bitPattern:Int32(-odd))),4)+put(odd == 0 ? 1 : 2,4)
    }
    return values
  }
  static func rewrite(_ data:Data,options:ExportOptions,changes:inout Int,context:String = "") throws -> Data {
    let root = try atoms(data,from:0)
    guard root.count == 1 else { throw EditError.invalid("Movie metadata root count") }
    let atom = root[0], payload = Data(data[atom.header..<atom.end])
    let path = context+"/"+atom.type
    if ["moov","trak","mdia","minf","stbl"].contains(atom.type) {
      var body = Data()
      for child in try atoms(payload,from:0,context:path) {
        body += try rewrite(Data(payload[child.start..<child.end]),options:options,changes:&changes,context:path)
      }
      return try box(atom.type,body)
    }
    if atom.type == "stsd" {
      guard payload.count >= 8 else { throw EditError.invalid("Truncated sample description") }
      let count = integer(payload,4,4)
      var body = Data(payload[0..<8]), offset = 8
      for _ in 0..<count {
        guard offset+8 <= payload.count else { throw EditError.invalid("Truncated counted stsd entry at \(path)") }
        let size = integer(payload,offset,4)
        let header = size == 1 ? 16 : 8
        guard offset+header <= payload.count else { throw EditError.invalid("Truncated stsd size") }
        let length = size == 1 ? integer(payload,offset+8,8) : size
        guard length >= header && length <= payload.count-offset else { throw EditError.invalid("Invalid counted stsd entry") }
        body += try rewrite(Data(payload[offset..<offset+Int(length)]),options:options,changes:&changes,context:path)
        offset += Int(length)
      }
      // Retain any table suffix, rather than parsing it as another entry.
      body += payload[offset..<payload.count]
      return try box(atom.type,body)
    }
    if ["avc1","hvc1","hev1","apcs","jpeg"].contains(atom.type) {
      guard payload.count >= 78 else { throw EditError.invalid("Truncated visual sample entry") }
      let width = integer(payload,24,2), height = integer(payload,26,2)
      guard width == options.encodedWidth && height == options.encodedHeight else {
        throw EditError.invalid("Encoded sample entry \(width)x\(height) differs from padded canvas \(options.encodedWidth)x\(options.encodedHeight)")
      }
      let extensions = try atoms(payload,from:78,context:path)
      var body = Data(payload[0..<78])
      for child in extensions where child.type != "clap" && child.type != "colr" { body += payload[child.start..<child.end] }
      // Insert before a trailing QuickTime description terminator.
      let terminator = body.suffix(4) == Data(repeating:0,count:4)
        && extensions.last?.type == "terminator"
      if terminator { body.removeLast(4) }
      // Author container colour explicitly as well as codec VUI/settings.
      // nclc (MOV) and nclx (MP4): 1/1/1 = Rec.709, YCbCr video range.
      let color = try box("colr",Data((options.container == .mov ? "nclc" : "nclx").utf8)
        + put(1,2)+put(1,2)+put(1,2)+(options.container == .mp4 ? Data([0]) : Data()))
      print("  COLR WRITE entry=\(atom.type) bytes=\(color.map{String(format:"%02x",$0)}.joined()) Rec709 1/1/1 video range")
      body += color
      let encodedClap = try box("clap",clap(options))
      try? FileHandle.standardError.write(contentsOf:Data("CLAP WRITE path=\(path) entry=\(atom.type) coded=\(width)x\(height) bytes=\(encodedClap.map{String(format:"%02x",$0)}.joined()) size=\(encodedClap.count) clean=\(options.width)x\(options.height)\n".utf8))
      body += encodedClap
      if terminator { body += Data(repeating:0,count:4) }
      changes += 1
      return try box(atom.type,body)
    }
    return data
  }
  public static func applyingToMetadata(_ data:Data,options:ExportOptions) throws -> Data {
    var changes = 0
    let updated = try rewrite(data,options:options,changes:&changes)
    guard changes > 0 else { throw EditError.invalid("No supported video sample entry for clean aperture") }
    return updated
  }
  public static func apply(to movie:URL,options:ExportOptions) throws {
    
    try rewriteFile(movie) { try applyingToMetadata($0,options:options) }
  }
  static func rewriteFile(_ movie:URL,transform:(Data) throws -> Data) throws {
    let file = try FileHandle(forUpdating:movie); defer { try? file.close() }
    let total = try file.seekToEnd()
    var offset:UInt64 = 0, moov:(UInt64,UInt64)?
    while offset < total {
      try file.seek(toOffset:offset)
      guard let header = try file.read(upToCount:16),header.count >= 8 else { throw EditError.invalid("Truncated export file") }
      let first = integer(header,0,4)
      let size = first == 0 ? total-offset : first == 1 && header.count >= 16 ? integer(header,8,8) : first
      guard size >= 8, size <= total-offset else { throw EditError.invalid("Invalid export atom") }
      if String(data:header[4..<8],encoding:.ascii) == "moov" { moov = (offset,size) }
      offset += size
    }
    guard let (start,size) = moov,size <= 512*1024*1024 else { throw EditError.invalid("Missing/oversized export moov") }
    try file.seek(toOffset:start)
    guard let original = try file.read(upToCount:Int(size)),original.count == size else { throw EditError.invalid("Read export metadata") }
    let updated = try transform(original)
    if start+size == total {
      try file.seek(toOffset:start); try file.write(contentsOf:updated); try file.truncate(atOffset:start+UInt64(updated.count))
    } else {
      // Relocate moov; retaining its old bytes as free leaves every stco/co64
      // media offset intact, including files authored for fast start.
      try file.seek(toOffset:total); try file.write(contentsOf:updated); try file.synchronize()
      try file.seek(toOffset:start+4); try file.write(contentsOf:Data("free".utf8))
    }
    try file.synchronize()
  }
  public static func verify(_ movie:URL,options:ExportOptions) async throws {
    
    let asset = AVURLAsset(url:movie)
    guard let track = try await asset.loadTracks(withMediaType:.video).first,
      let format = try await track.load(.formatDescriptions).first else { throw EditError.invalid("Written movie has no video format") }
    let metadata = VideoColorMetadata(format)
    print("  EXPORT COLOUR NATIVE \(metadata)")
    guard metadata.primaries == kCVImageBufferColorPrimaries_ITU_R_709_2 as String,
      metadata.transfer == kCVImageBufferTransferFunction_ITU_R_709_2 as String,
      metadata.matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String else { throw EditError.invalid("Written movie Rec709 tags missing: \(metadata)") }
    let coded = CMVideoFormatDescriptionGetDimensions(format)
    let parsed = CMVideoFormatDescriptionGetCleanAperture(format,originIsAtTopLeft:true)
    print("  CLAP PARSED AVFoundation coded=\(coded) rect=\(parsed) extensions=\(String(describing:CMFormatDescriptionGetExtensions(format)))")
    guard coded.width == options.encodedWidth && coded.height == options.encodedHeight
      && parsed == CGRect(x:0,y:0,width:options.width,height:options.height) else {
      throw EditError.invalid("Written clap failed native round-trip: \(parsed), coded \(coded); expected \(describe(options))")
    }
  }
  public static func describe(_ options:ExportOptions) -> String {
    "coded=\(options.encodedWidth)x\(options.encodedHeight) clean=\(options.width)x\(options.height) origin(top-left)=0,0 padding=right:\(options.width%2),bottom:\(options.height%2)"
  }
}
