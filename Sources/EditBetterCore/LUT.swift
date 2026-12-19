import CoreImage
import CryptoKit
import Foundation
import Metal

public enum InputProfile: String, Codable, Sendable, CaseIterable {
  case unknown, rec709, vLog, appleLog
  public var isLog: Bool { self == .vLog || self == .appleLog }
  public var title: String {
    switch self {
    case .unknown: return "Unknown"
    case .rec709: return "Rec.709"
    case .vLog: return "V-Log / V-Gamut"
    case .appleLog: return "Apple Log"
    }
  }
  public static func knownCameraKey(_ identifier: String) -> Bool {
    let key = identifier.lowercased().replacingOccurrences(of: "mdta/", with: "")
    return [
      "com.panasonic.semi-pro.metadata.xml", "com.panasonic.gamma", "com.panasonic.colorprofile",
      "com.apple.quicktime.camera.gamma", "com.apple.quicktime.camera.colorprofile",
      "com.apple.quicktime.logprofile", "com.blackmagic-design.camera.gamma",
      "com.blackmagic-design.camera.colorprofile",
    ].contains(key)
  }
  public static func detect(transfer: String?, cameraMetadata: [String: String] = [:])
    -> InputProfile
  {
    CameraMetadata.detect(transfer: transfer, cameraMetadata: cameraMetadata).profile
  }
}
public enum LUTDomain: String, Codable, CaseIterable, Sendable {
  case rec709, vLog, appleLog, unsupported
  public var profile: InputProfile {
    switch self {
    case .rec709: return .rec709
    case .vLog: return .vLog
    case .appleLog: return .appleLog
    case .unsupported: return .unknown
    }
  }
  public var title: String {
    switch self {
    case .rec709: return "Rec.709"
    case .vLog: return "V-Log / V-Gamut"
    case .appleLog: return "Apple Log"
    case .unsupported: return "Unsupported output"
    }
  }
}
public struct LUTReference: Codable, Equatable, Sendable {
  public var digest: String, fileName: String, title: String, inputDomain: LUTDomain,
    outputDomain: LUTDomain
  public var mix: Double = 100, enabled: Bool = true
  /// A mismatch is approved for THIS effective source profile only, never relabels the header.
  public var confirmedInputProfile: InputProfile?
  public var sourceHint: String?
  public var path: String { "luts/\(digest).cube" }
  public init(
    digest: String, fileName: String, title: String, inputDomain: LUTDomain,
    outputDomain: LUTDomain, mix: Double = 100, enabled: Bool = true
  ) {
    self.digest = digest
    self.fileName = fileName
    self.title = title
    self.inputDomain = inputDomain
    self.outputDomain = outputDomain
    self.mix = mix
    self.enabled = enabled
  }
  public func validate() throws {
    guard digest.count == 64,
      digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }), mix.isFinite,
      (0...100).contains(mix), outputDomain == .rec709, inputDomain != .unsupported
    else {
      throw EditError.invalid("Custom LUT requires SHA-256, Mix 0…100 and Rec.709 output")
    }
  }
  public func accepts(_ profile: InputProfile) -> Bool {
    profile == inputDomain.profile || confirmedInputProfile == profile
  }
}
public enum LUTInterpolation: Sendable { case tetrahedral, trilinear }
public final class CubeLUT: @unchecked Sendable {
  private var floatTables: [UInt64: MTLBuffer] = [:]
  private var renderCaches: [LUTInterpolation: (CIImage, CIKernel, Int)] = [:]
  public let bytes: Data, digest: String, size: Int, title: String, is1D: Bool
  public let inputDomain: LUTDomain?, outputDomain: LUTDomain?
  public let minimum: SIMD3<Double>, maximum: SIMD3<Double>, table: [SIMD3<Float>]
  public static let maximumBytes = 1024 * 1024 * 1024
  private var clampCount: UInt64 = 0
  public var clampedPixels: UInt64 { lock.withLock { clampCount } }
  func recordClampedPixels(_ count: UInt32) { lock.withLock { clampCount &+= UInt64(count) } }
  private let lock = NSLock()
  private var gpuAtlas: MTLTexture?
  private var texture: CIImage?
  private var compiled: CIKernel?
  public init(bytes: Data) throws {
    guard bytes.count <= Self.maximumBytes, let text = String(data: bytes, encoding: .utf8) else {
      throw EditError.invalid("Invalid UTF-8 or oversized cube (limit 1 GiB)")
    }
    self.bytes = bytes
    digest = Self.digest(bytes)
    var dimension = 0
    var oneD = false
    var rows: [SIMD3<Float>] = []
    var title = ""
    var headers: [String] = []
    var lo = SIMD3<Double>(repeating: 0)
    var hi = SIMD3<Double>(repeating: 1)
    // Enumerate lines without building an array of every line of a 256-cube.
    var lineCount = 0
    try text.enumerateLinesThrowing { raw in
      lineCount += 1
      if lineCount % 4096 == 0 { try Task.checkCancellation() }
      let line = raw.trimmingCharacters(in: .whitespaces)
      guard !line.isEmpty else { return }
      if line.hasPrefix("#") {
        headers.append(line)
        return
      }
      let dataPart = line.components(separatedBy: "#")[0]
      let parts = dataPart.split(whereSeparator: \.isWhitespace)
      guard let first = parts.first else { return }
      switch first {
      case "TITLE":
        title = String(dataPart.dropFirst(5)).trimmingCharacters(
          in: CharacterSet(charactersIn: "\" "))
        headers.insert(title, at: 0)
      case "LUT_3D_SIZE", "LUT_1D_SIZE":
        guard dimension == 0, parts.count == 2, let n = Int(parts[1]), n >= 2,
          n <= (first == "LUT_1D_SIZE" ? 65536 : 256)
        else { throw EditError.invalid("Cube requires one 1D table (2…65536) or 3D table (2…256)") }
        dimension = n
        oneD = first == "LUT_1D_SIZE"
        rows.reserveCapacity(oneD ? n : n * n * n)
      case "DOMAIN_MIN", "DOMAIN_MAX":
        guard parts.count == 4, let a = Double(parts[1]), let b = Double(parts[2]),
          let c = Double(parts[3]), [a, b, c].allSatisfy(\.isFinite)
        else { throw EditError.invalid("Invalid DOMAIN_MIN/MAX") }
        if first == "DOMAIN_MIN" { lo = SIMD3(a, b, c) } else { hi = SIMD3(a, b, c) }
      default:
        let count = oneD ? dimension : dimension * dimension * dimension
        guard dimension > 0, rows.count < count, parts.count == 3,
          let a = Float(parts[0]), let b = Float(parts[1]), let c = Float(parts[2]),
          [a, b, c].allSatisfy(\.isFinite)
        else { throw EditError.invalid("Malformed cube table row") }
        rows.append(SIMD3(a, b, c))
      }
    }
    guard dimension > 0, rows.count == (oneD ? dimension : dimension * dimension * dimension),
      (0..<3).allSatisfy({ hi[$0] > lo[$0] })
    else { throw EditError.invalid("Incomplete cube table or empty domain") }
    self.size = dimension
    self.is1D = oneD
    self.title = title
    table = rows
    minimum = lo
    maximum = hi
    let parsed = Self.headerDomains(headers)
    inputDomain = parsed.0
    outputDomain = parsed.1
  }
  public static func headerDomains(_ lines: [String]) -> (LUTDomain?, LUTDomain?) {
    let word =
      "(?:V[- _]?Log(?:\\s*/\\s*V[- _]?Gamut)?|Apple[- _]?Log|(?:Rec|BT)[. _-]?709|(?:Rec|BT)[. _-]?2020|DaVinci Wide Gamut|DWG|ACES(?:cg)?|HLG|PQ|S[- _]?Log[23]?|LogC[34]?|Cineon)"
    let boundary = "(?<![A-Za-z0-9])"
    let tail = "(?![A-Za-z0-9])"
    let pair = try! NSRegularExpression(
      pattern: boundary + "(" + word + ")" + tail + "\\s*(?:to|→|->)\\s*" + boundary + "(" + word
        + ")" + tail, options: .caseInsensitive)
    let explicit = try! NSRegularExpression(
      pattern: "(?:^|#)\\s*(input|output)\\s*:\\s*" + boundary + "(" + word + ")" + tail,
      options: .caseInsensitive)
    func domain(_ value: String) -> LUTDomain {
      let n = value.lowercased().filter { $0.isLetter || $0.isNumber }
      if n.hasPrefix("vlog") { return .vLog }
      if n == "applelog" { return .appleLog }
      if n == "rec709" || n == "bt709" { return .rec709 }
      return .unsupported
    }
    var ins = Set<LUTDomain>()
    var outs = Set<LUTDomain>()
    for line in lines {
      let range = NSRange(line.startIndex..., in: line)
      let matches = pair.matches(in: line, range: range)
      if matches.count == 1, let a = Range(matches[0].range(at: 1), in: line),
        let b = Range(matches[0].range(at: 2), in: line)
      {
        ins.insert(domain(String(line[a])))
        outs.insert(domain(String(line[b])))
      } else if matches.count > 1 {
        return (nil, nil)
      }
      for m in explicit.matches(in: line, range: range) {
        guard let role = Range(m.range(at: 1), in: line),
          let value = Range(m.range(at: 2), in: line)
        else { continue }
        if line[role].lowercased() == "input" {
          ins.insert(domain(String(line[value])))
        } else {
          outs.insert(domain(String(line[value])))
        }
      }
    }
    return (ins.count == 1 ? ins.first : nil, outs.count == 1 ? outs.first : nil)
  }

  public static func digest(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }
  public func reference(fileName: String, input: LUTDomain? = nil, output: LUTDomain? = nil) throws
    -> LUTReference
  {
    guard let i = inputDomain ?? input, let o = outputDomain ?? output else {
      throw EditError.invalid("Choose both undeclared LUT domains")
    }
    let r = LUTReference(
      digest: digest, fileName: fileName, title: title, inputDomain: i, outputDomain: o)
    try r.validate()
    return r
  }
  public func sample(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
    let p = (rgb - minimum) / (maximum - minimum) * Double(size - 1)
    var base = SIMD3<Int>()
    var fraction = SIMD3<Double>()
    for i in 0..<3 {
      let v = min(Double(size - 1), max(0, p[i]))
      base[i] = min(size - 2, Int(floor(v)))
      fraction[i] = v - Double(base[i])
    }
    if is1D {
      return SIMD3(
        (0..<3).map { i in
          Double(table[base[i]][i]) * (1 - fraction[i]) + Double(table[base[i] + 1][i])
            * fraction[i]
        })
    }
    let order = (0..<3).sorted { fraction[$0] > fraction[$1] }
    func at(_ offset: SIMD3<Int>) -> SIMD3<Double> {
      let v=base &+ offset
      return SIMD3<Double>(table[(v.z*size+v.y)*size+v.x])
    }
    var first=SIMD3<Int>(repeating:0);first[order[0]]=1
    var second=first;second[order[1]]=1
    let c0=at(.zero),c1=at(first),c2=at(second),c3=at(.init(repeating:1))
    return c0+(c1-c0)*fraction[order[0]]+(c2-c1)*fraction[order[1]]+(c3-c2)*fraction[order[2]]
  }
  /// Persistent per-cube GPU tables; no per-frame LUT-sized allocation.
  func floatTable(device: MTLDevice) throws -> MTLBuffer {
    try lock.withLock {
      if let cached=floatTables[device.registryID] { return cached }
      guard let buffer=device.makeBuffer(length:table.count*16,options:.storageModeShared) else { throw EditError.invalid("LUT table allocation failed") }
      let out=buffer.contents().assumingMemoryBound(to:SIMD4<Float>.self)
      for (i,v) in table.enumerated() { out[i]=SIMD4(v.x,v.y,v.z,1) }
      floatTables[device.registryID]=buffer;return buffer
    }
  }
  func applyColor(to image: CIImage,mix: Double,state: ColorKernelRenderState) throws -> CIImage {
    try FloatCubeKernel.image(image,cube:self,mix:mix,state:state)
  }
  /// Float32 tetrahedral mapping (1D stays linear); historical trilinear atlas
  /// is explicit for migrated effects. Mix is percent; no color space attached.
  public func apply(to image: CIImage, interpolation: LUTInterpolation = .tetrahedral, mix: Double = 100) throws -> CIImage {
    if interpolation == .tetrahedral { return try FloatCubeKernel.image(image,cube:self,mix:mix) }
    let (atlas, kernel, columns) = try lock.withLock { () throws -> (CIImage, CIKernel, Int) in
      let columns = is1D ? min(size, 4096) : Int(ceil(sqrt(Double(size))))
      if let cached = renderCaches[interpolation] { return cached }
      let width = is1D ? columns : columns * size
      let height = is1D ? (size + columns - 1) / columns : ((size + columns - 1) / columns) * size
      var pixels = [Float](repeating: 0, count: width * height * 4)
      for (i, v) in table.enumerated() {
        let x: Int
        let y: Int
        if is1D {
          x = i % columns
          y = i / columns
        } else {
          let b = i / (size * size)
          let g = (i / size) % size
          let r = i % size
          x = (b % columns) * size + r
          y = (b / columns) * size + g
        }
        let j = (y * width + x) * 4
        pixels[j] = v.x
        pixels[j + 1] = v.y
        pixels[j + 2] = v.z
        pixels[j + 3] = 1
      }
      guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.noMetal }
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba32Float, width: width, height: height, mipmapped: false)
      descriptor.storageMode = .shared
      descriptor.usage = .shaderRead
      guard let gpu = device.makeTexture(descriptor: descriptor) else {
        throw EditError.invalid("Cannot allocate LUT atlas")
      }
      pixels.withUnsafeBytes {
        gpu.replace(
          region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!,
          bytesPerRow: width * 16)
      }
      guard let atlas = CIImage(mtlTexture: gpu, options: [.colorSpace: NSNull()]) else {
        throw EditError.invalid("Cannot create unmanaged LUT atlas")
      }
      gpuAtlas = gpu
      let body: String
      if is1D {
        func read(_ channel: String, _ offset: Int) -> String {
          let n = "i.\(channel)+\(Double(offset))"
          return
            "sample(table,samplerTransform(table,vec2(mod(\(n),cols)+0.5,floor((\(n))/cols)+0.5))).\(channel)"
        }
        body =
          "vec3 a=vec3(\(read("r",0)),\(read("g",0)),\(read("b",0))); vec3 b=vec3(\(read("r",1)),\(read("g",1)),\(read("b",1))); vec3 result=mix(a,b,f);"
      } else {
        var terms: [String] = []
        for b in 0...1 {
          for g in 0...1 {
            for r in 0...1 {
              let z = "(i.b+\(Double(b)))"
              let coord =
                "vec2(mod(\(z),cols)*dim+i.r+\(Double(r))+0.5,floor(\(z)/cols)*dim+i.g+\(Double(g))+0.5)"
              let w =
                "\(r == 0 ? "(1.0-f.r)":"f.r")*\(g == 0 ? "(1.0-f.g)":"f.g")*\(b == 0 ? "(1.0-f.b)":"f.b")"
              terms.append("sample(table,samplerTransform(table,\(coord))).rgb*(\(w))")
            }
          }
        }
        body = "vec3 result=\(terms.joined(separator:"+"));"
      }

      let source =
        "kernel vec4 lut(sampler image,sampler table,float dim,float cols,vec3 lo,vec3 hi) { vec4 s=sample(image,samplerCoord(image)); vec3 p=clamp((unpremultiply(s).rgb-lo)/(hi-lo),0.0,1.0)*(dim-1.0); vec3 i=min(floor(p),vec3(dim-2.0));vec3 f=p-i;\(body) return premultiply(vec4(result,s.a)); }"
      guard let k = CIKernel(source: source) else {
        throw EditError.invalid("Custom LUT kernel compilation failed")
      }
      texture = atlas
      compiled = k
      renderCaches[interpolation] = (atlas,k,columns)
      return (atlas, k, columns)
    }
    guard
      let result = kernel.apply(
        extent: image.extent, roiCallback: { index, rect in index == 0 ? rect : atlas.extent },
        arguments: [
          image, atlas, Double(size), Double(columns),
          CIVector(x: minimum.x, y: minimum.y, z: minimum.z),
          CIVector(x: maximum.x, y: maximum.y, z: maximum.z),
        ])
    else { throw EditError.invalid("Custom LUT kernel failed") }
    if mix != 100 { return image.applyingFilter("CIDissolveTransition",parameters:["inputTargetImage":result,"inputTime":mix/100]) }
    return result
  }
}
extension String {
  fileprivate func enumerateLinesThrowing(_ body: @escaping (String) throws -> Void) throws {
    var error: Error?
    enumerateLines { line, stop in
      do { try body(line) } catch let caught {
        error = caught
        stop = true
      }
    }
    if let error { throw error }
  }
}
public enum LUTStore {
  public static func snapshot(_ url: URL) throws -> CubeLUT {
    let before = try SourceFileStamp.read(url)
    guard before.size >= 0, before.size <= CubeLUT.maximumBytes else {
      throw EditError.invalid("Oversized LUT")
    }
    if let cube = CubeCache.shared.file(url, stamp: before) { return cube }
    let bytes = try Data(contentsOf: url)
    guard try SourceFileStamp.read(url) == before else {
      throw EditError.invalid("LUT changed during selection; choose again")
    }
    let cube = try CubeCache.shared.load(bytes)
    CubeCache.shared.remember(url, stamp: before, cube: cube)
    return cube
  }
  /// Pure file recipe shared by installation and the service's protected atomic writer.
  public static func files(for cube: CubeLUT, reference: LUTReference? = nil) throws -> [(name: String,data: Data)] {
    var files=[(name:cube.digest+".cube",data:cube.bytes)]
    if let reference { files.append((name:cube.digest+".json",data:try JSONEncoder().encode(reference))) }
    return files
  }
  public static func install(_ cube: CubeLUT, into folder: URL, reference: LUTReference? = nil)
    throws
  {
    let files = try files(for: cube, reference: reference)
    let target = folder.appendingPathComponent(files[0].name)
    try MediaProtection.shared.withExclusion {
      try MediaProtection.shared.validate([folder, target])
      guard
        target.resolvingSymlinksInPath().deletingLastPathComponent().path
          == folder.resolvingSymlinksInPath().path
      else { throw EditError.invalid("Unsafe LUT destination") }
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      if FileManager.default.fileExists(atPath: target.path) {
        let size = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
        guard size <= CubeLUT.maximumBytes else {
          throw EditError.invalid("Stored LUT exceeds the resource limit")
        }
        let existing = try Data(contentsOf: target)
        if existing != cube.bytes {
          guard CubeLUT.digest(existing) != cube.digest else {
            throw EditError.invalid("Immutable LUT digest collision")
          }
          // Choosing again preserves damaged bytes before restoring the verified revision.
          let recovery = folder.appendingPathComponent("Damaged", isDirectory: true)
          let backup = recovery.appendingPathComponent(
            cube.digest + "-" + UUID().uuidString + ".corrupt")
          try MediaProtection.shared.validate([recovery, backup])
          guard
            recovery.resolvingSymlinksInPath().deletingLastPathComponent().path
              == folder.resolvingSymlinksInPath().path
          else { throw EditError.invalid("Unsafe LUT recovery path") }
          try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true)
          try existing.write(to: backup, options: .atomic)
          try files[0].data.write(to: target, options: .atomic)
        }
      } else {
        try files[0].data.write(to: target, options: .atomic)
      }
      guard try CubeLUT.digest(Data(contentsOf: target)) == cube.digest else {
        throw EditError.invalid("Installed LUT revision differs from parsed bytes")
      }
      if let file = files.dropFirst().first {
        let sidecar = folder.appendingPathComponent(file.name)
        try MediaProtection.shared.validate([sidecar])
        if !FileManager.default.fileExists(atPath: sidecar.path) {
          try file.data.write(to: sidecar, options: .atomic)
        }
      }
    }
  }
  public static func install(_ cube: CubeLUT, package: URL, reference: LUTReference? = nil) throws {
    try install(cube, into: package.appendingPathComponent("luts"), reference: reference)
  }
  public static func libraryFolder() throws -> URL {
    try LibraryLocator.shared.resolve("Media/LUTs")
  }
  /// Read-only digest lookup. Rebuilds the complete chooser reference from verified
  /// bytes and their stored/catalogue domain metadata; never guesses missing domains.
  public static func reference(digest: String, project: Project, package: URL?) -> LUTReference? {
    guard digest.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
    let known = LUTUsage.references(items: project.root.items, looks: project.looks).map(\.1).first { $0.digest == digest }
    func read(_ url: URL, library: Bool = false) -> LUTReference? {
      guard let cube = try? snapshot(url), cube.digest == digest else { return nil }
      let entry = LUTCatalogue.entry(url, library: library)
      return try? LUTCatalogue.reference(cube, entry: entry, url: url,
        input: entry.inputDomain ?? known?.inputDomain, output: entry.outputDomain ?? known?.outputDomain)
    }
    if let package, let reference = read(package.appendingPathComponent("luts/\(digest).cube")) { return reference }
    if let library = try? libraryFolder(), let reference = read(library.appendingPathComponent(digest + ".cube"), library: true) { return reference }
    for url in CubeCache.shared.locations(digest) { if let reference = read(url) { return reference } }
    for folder in LUTCatalogue.folders {
      for url in LUTCatalogue.files(URL(fileURLWithPath: folder)) { if let reference = read(url) { return reference } }
    }
    return nil
  }
  /// `keepExisting`: merge mode for installDurable; a file already staged wins, without
  /// the immutable-conflict refusal, so a live damaged slot can never block a save.
  public static func copyAll(from source: URL, to destination: URL, keepExisting: Bool = false) throws {
    let folder = source.appendingPathComponent("luts")
    let targetFolder = destination.appendingPathComponent("luts")
    guard FileManager.default.fileExists(atPath: folder.path) else { return }
    // Copy the ENTIRE durable store, including history revisions and sidecars.
    // Corrupt/missing references remain diagnosable; Save As never silently repairs
    // or drops a hand-edited LUT resource. Existing digest collisions are refused.
    func copy(_ original: URL, _ target: URL, depth: Int) throws {
      guard depth <= 8 else { throw EditError.invalid("LUT resource tree exceeds supported depth") }
      let values = try original.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
      try MediaProtection.shared.withExclusion {
        try MediaProtection.shared.validate([target])
        let base = targetFolder.resolvingSymlinksInPath().path
        guard
          target.resolvingSymlinksInPath().path == base
            || target.resolvingSymlinksInPath().path.hasPrefix(base + "/")
        else { throw EditError.invalid("LUT copy escapes destination") }
        if values.isDirectory == true {
          try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        } else {
          if keepExisting && FileManager.default.fileExists(atPath: target.path) { return }
          guard (values.fileSize ?? Int.max) <= CubeLUT.maximumBytes else {
            throw EditError.invalid("Oversized durable LUT resource")
          }
          let stamp = try SourceFileStamp.read(original)
          let bytes = try Data(contentsOf: original)
          guard try SourceFileStamp.read(original) == stamp else {
            throw EditError.invalid("LUT resource changed during Save As")
          }
          if FileManager.default.fileExists(atPath: target.path) {
            guard
              try original.pathExtension.lowercased() != "cube" || Data(contentsOf: target) == bytes
            else {
              throw EditError.invalid("Conflicting immutable LUT resource at destination")
            }
          } else {
            try bytes.write(to: target, options: .atomic)
          }
        }
      }
      if values.isDirectory == true {
        for child in try FileManager.default.contentsOfDirectory(
          at: original, includingPropertiesForKeys: nil)
        {
          try copy(child, target.appendingPathComponent(child.lastPathComponent), depth: depth + 1)
        }
      }
    }
    try copy(folder, targetFolder, depth: 0)
  }
  /// Clipboard merge hook: register its source package via registerSourcePackage before
  /// calling this. Absence returns false, so paste can keep the reference AND missing badge.
  @discardableResult public static func resolveAndInstall(digest: String, into package: URL) throws
    -> Bool
  {
    guard digest.count == 64,
      digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { throw EditError.invalid("Invalid LUT digest") }
    let existing = package.appendingPathComponent("luts/\(digest).cube")
    if let cube = try? snapshot(existing), cube.digest == digest { return true }
    var hints = CubeCache.shared.locations(digest)
    if let library = try? libraryFolder() {
      hints.append(library.appendingPathComponent(digest + ".cube"))
    }
    hints += CubeCache.shared.sourcePackages().map {
      $0.appendingPathComponent("luts/\(digest).cube")
    }
    for url in hints {
      if let c = try? snapshot(url), c.digest == digest {
        let metadata = url.deletingPathExtension().appendingPathExtension("json")
        let ref = (try? Data(contentsOf: metadata)).flatMap {
          try? JSONDecoder().decode(LUTReference.self, from: $0)
        }
        try install(c, package: package, reference: ref?.digest == digest ? ref : nil)
        return true
      }
    }
    // Last resort: configured catalogue folders, bounded recursion and digest comparison.
    for folder in LUTCatalogue.folders {
      for url in LUTCatalogue.files(URL(fileURLWithPath: folder)) {
        if let c = try? snapshot(url), c.digest == digest {
          try install(c, package: package)
          return true
        }
      }
    }
    return false
  }
  /// Read-only lookup by digest in the places resolveAndInstall searches (no install, no catalogue scan).
  /// Used by the Whiten Teeth read-ahead to rebuild the picture above the row.
  public static func cube(digest: String) -> CubeLUT? {
    var hints = CubeCache.shared.locations(digest)
    if let library = try? libraryFolder() { hints.append(library.appendingPathComponent(digest + ".cube")) }
    hints += CubeCache.shared.sourcePackages().map { $0.appendingPathComponent("luts/\(digest).cube") }
    for url in hints { if let c = try? snapshot(url), c.digest == digest { return c } }
    return nil
  }
  public static func registerSourcePackage(_ package: URL) {
    CubeCache.shared.registerSource(package)
  }
  public static func unregisterSourcePackage(_ package: URL) { CubeCache.shared.unregisterSource(package) }
  /// Counts registered source packages only, excluding the bounded file/cube caches.
  public static var sourcePackageCountForChecks: Int { CubeCache.shared.sourcePackageCount }
}
private final class CubeCache: @unchecked Sendable {
  static let shared = CubeCache()
  private let lock = NSLock()
  private final class FileEntry {
    let stamp: SourceFileStamp
    weak var cube: CubeLUT?
    init(_ stamp: SourceFileStamp, _ cube: CubeLUT) {
      self.stamp = stamp
      self.cube = cube
    }
  }
  private var files: [String: FileEntry] = [:]
  func file(_ url: URL, stamp: SourceFileStamp) -> CubeLUT? {
    lock.withLock {
      guard let item = files[url.path], item.stamp == stamp else { return nil }
      return item.cube
    }
  }
  func remember(_ url: URL, stamp: SourceFileStamp, cube: CubeLUT) {
    lock.withLock {
      if files.count >= 64 { files.removeAll() }
      files[url.path] = FileEntry(stamp, cube)
    }
  }
  private var entries: [String: CubeLUT] = [:], order: [String] = [], hints: [String: [URL]] = [:],
    packages: [URL] = []
  func load(_ bytes: Data) throws -> CubeLUT {
    let digest = CubeLUT.digest(bytes)
    if let c = lock.withLock({ entries[digest] }) { return c }
    let c = try CubeLUT(bytes: bytes)
    return lock.withLock {
      if let old = entries[digest] { return old }
      let budget = 512 * 1024 * 1024
      func resident() -> Int {
        entries.values.reduce(0) { $0 + $1.bytes.count + $1.table.count * 32 }
      }
      while resident() + bytes.count + c.table.count * 32 > budget, let key = order.first {
        entries.removeValue(forKey: key)
        order.removeFirst()
      }
      entries[digest] = c
      order.append(digest)
      return c
    }
  }
  func hint(_ entry: LUTCatalogueEntry) {
    lock.withLock {
      if hints[entry.digest]?.contains(entry.url) != true {
        hints[entry.digest, default: []].append(entry.url)
      }
    }
  }
  func locations(_ digest: String) -> [URL] { lock.withLock { hints[digest] ?? [] } }
  func registerSource(_ url: URL) {
    lock.withLock { if !packages.contains(url) { packages.append(url) } }
  }
  func unregisterSource(_ url: URL) { lock.withLock { packages.removeAll { $0 == url } } }
  var sourcePackageCount: Int { lock.withLock { packages.count } }
  func sourcePackages() -> [URL] { lock.withLock { packages } }
}
public struct LUTIssue: Equatable, Sendable {
  public var itemID: UUID, name: String, reason: String
  public var badge: String {
    if reason == "LUT missing" { return "LUT missing" }
    if reason.contains("domains differ") { return "LUT domain mismatch" }
    if reason.contains("input profile") { return "LUT input changed" }
    return "LUT unavailable"
  }
  public init(itemID: UUID, name: String, reason: String) {
    self.itemID = itemID
    self.name = name
    self.reason = reason
  }
}
private final class LiveFaceResources: @unchecked Sendable {
  private let lock=NSLock()
  private var latest: FaceResources
  private var storeID: ObjectIdentifier?
  init(_ faces: FaceResources) { latest=faces }
  func read(_ store: any FaceStore) -> FaceResources {
    lock.withLock {
      let identity=ObjectIdentifier(store)
      latest=latest.refreshing(from:store,force:storeID != identity)
      storeID=identity
      return latest
    }
  }
}
public struct RenderResources: Sendable {
  public let packageRoot: URL?, cubes: [String: CubeLUT], issues: [LUTIssue]
  /// N2-F1-R05: set only on an export's own composition, so its color passes report their
  /// GPU receipts to that export (nil everywhere else).
  public let receipts: ColorReceiptGroup?
  public let faces: FaceResources
  private let liveFaceResources: LiveFaceResources?
  public static let empty = RenderResources(packageRoot: nil, cubes: [:], issues: [])
  public init(packageRoot: URL?, cubes: [String: CubeLUT], issues: [LUTIssue] = [], receipts: ColorReceiptGroup? = nil, faces: FaceResources = .empty, faceProject: Project? = nil) {
    self.packageRoot = packageRoot
    self.cubes = cubes
    self.issues = issues
    self.receipts = receipts
    self.faces = faces
    self.liveFaceResources = faceProject == nil || faces.keys.isEmpty ? nil : LiveFaceResources(faces)
  }
  private init(packageRoot: URL?,cubes: [String:CubeLUT],issues: [LUTIssue],receipts: ColorReceiptGroup?,
    faces: FaceResources,liveFaceResources: LiveFaceResources?) {
    self.packageRoot=packageRoot;self.cubes=cubes;self.issues=issues;self.receipts=receipts
    self.faces=faces;self.liveFaceResources=liveFaceResources
  }
  /// The same resources, with every color pass rendered from them reporting to `group`.
  public func tracking(_ group: ColorReceiptGroup) -> RenderResources {
    RenderResources(packageRoot: packageRoot, cubes: cubes, issues: issues, receipts: group, faces: faces, liveFaceResources: liveFaceResources)
  }
  public func replacing(cubes: [String: CubeLUT]) -> RenderResources {
    RenderResources(packageRoot: packageRoot, cubes: cubes, issues: issues, receipts: receipts, faces: faces, liveFaceResources: liveFaceResources)
  }
  public func replacing(faces: FaceResources, project: Project? = nil) -> RenderResources {
    // Source-compatible project argument; only the supplied keys are retained.
    // A LUT cache can predate the first face edit. New keys still need a live
    // holder; committed instructions select the immutable `faces` snapshot.
    let holder=faces.keys.isEmpty ? nil : LiveFaceResources(faces)
    return RenderResources(packageRoot: packageRoot, cubes: cubes, issues: issues, receipts: receipts, faces: faces, liveFaceResources: holder)
  }
  /// Preview packages read one fresh snapshot per frame. Committed callers keep `faces`.
  public func liveFaces() -> FaceResources {
    guard let liveFaceResources,let store=FaceStoreRegistry.current else { return faces }
    return liveFaceResources.read(store)
  }
  public static func capture(_ project: Project, package: URL?) -> RenderResources {
    var cubes: [String: CubeLUT] = [:]
    var issues: [LUTIssue] = []
    var failed = Set<String>()
    if let package { LUTStore.registerSourcePackage(package) }
    for entry in LUTUsage.entries(items: project.root.items, looks: project.looks) where entry.effect.enabled {
      let item = entry.item
      guard case .customLUT(let ref) = entry.effect.payload, ref.enabled else { continue }
      guard ColorPipeline.accepts(ref, profile: item.effectiveInputProfile(in: project)) else {
        issues.append(LUTIssue(itemID: item.id, name: item.name, reason: "LUT input profile changed — choose again"))
        continue
      }
      if cubes[ref.digest] == nil && !failed.contains(ref.digest) {
        if let package, let cube = try? LUTStore.snapshot(package.appendingPathComponent(ref.path)), cube.digest == ref.digest {
          cubes[ref.digest] = cube
        } else { failed.insert(ref.digest) }
      }
      if failed.contains(ref.digest) {
        issues.append(LUTIssue(itemID: item.id, name: item.name, reason: "LUT missing"))
      } else if let cube = cubes[ref.digest],
        (cube.inputDomain != nil && cube.inputDomain != ref.inputDomain)
          || (cube.outputDomain != nil && cube.outputDomain != ref.outputDomain) {
        issues.append(LUTIssue(itemID: item.id, name: item.name, reason: "LUT domains differ from its declared header — choose again"))
      }
    }
    return RenderResources(packageRoot: package, cubes: cubes, issues: issues, faces: FaceResources.capture(project, store: FaceStoreRegistry.current), faceProject: FacePrerequisites.demands(project).isEmpty ? nil : project)
  }
}
extension TimelineItem {
  public func effectiveInputProfile(in project: Project) -> InputProfile {
    if case .asset(let c) = content {
      let asset = project.assets.first { $0.id == c.assetID }
      return asset?.inputProfileOverride ?? asset?.inputProfile ?? .unknown
    }
    return .rec709  // Containers enter the LUT as their ONE composed Rec.709 picture.
  }
  public func hasVideo(in project: Project) -> Bool {
    switch content {
    case .asset(let c):
      return c.components != .audioOnly
        && project.assets.first { $0.id == c.assetID }?.kind != .audioOnly
    case .compound, .storyline: return true
    case .title: return true
    case .gap: return false
    }
  }
}
public struct LUTCatalogueEntry: Sendable, Equatable {
  public var url: URL, digest: String, fileName: String, title: String, inputDomain: LUTDomain?,
    outputDomain: LUTDomain?, error: String?
  public var sourceHint: String?
  public var group: String?
  public init(
    url: URL, digest: String, fileName: String, title: String, inputDomain: LUTDomain?,
    outputDomain: LUTDomain?, error: String?, group: String? = nil, sourceHint: String? = nil
  ) {
    self.url = url
    self.digest = digest
    self.fileName = fileName
    self.title = title
    self.inputDomain = inputDomain
    self.outputDomain = outputDomain
    self.error = error
    self.group = group
    self.sourceHint = sourceHint
  }
  public var folder: String { group ?? url.deletingLastPathComponent().path }
  public var name: String {
    fileName.isEmpty
      ? url.deletingPathExtension().lastPathComponent : (fileName as NSString).deletingPathExtension
  }
  public var reason: String? {
    if let error { return error }
    if outputDomain == .unsupported, (title + fileName).lowercased().contains("dwg") {
      return "DaVinci Wide Gamut output is not supported; requires Rec.709"
    }
    if let outputDomain, outputDomain != .rec709 {
      return "Output is \(outputDomain.title); requires Rec.709"
    }
    return inputDomain == .unsupported ? "Unsupported input domain" : nil
  }
  public var domainLabel: String {
    inputDomain == nil || outputDomain == nil
      ? "domain: ask" : "\(inputDomain!.title) → \(outputDomain!.title)"
  }
}
public enum LUTCatalogue {
  /// The folders listed before the person adds any (LUT Folders…): only the place Final Cut Pro keeps a person's own
  /// LUTs, when it exists. It sits under ~/Library, which the Spotlight sweep skips. Imported LUTs live in the library either way.
  public static var seeds: [String] {
    let finalCut=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/ProApps/Custom LUTs",isDirectory:true).path
    return FileManager.default.fileExists(atPath:finalCut) ? [finalCut] : []
  }
  private static let checkFoldersLock=NSLock()
  nonisolated(unsafe) private static var checkFolders:[String]?
  public static func setFoldersForChecks(_ folders:[String]?) {
    guard ProcessInfo.processInfo.environment["EDITBETTER_WO05H1_SELFTEST"] == "1" else { return }
    checkFoldersLock.withLock { checkFolders=folders }
  }
  public static var folders: [String] {
    get {
      if let folders=checkFoldersLock.withLock({ checkFolders }) { return folders }
      if let folders = UserDefaults.standard.stringArray(forKey: "LUTFolders") { return folders }
      UserDefaults.standard.set(seeds, forKey: "LUTFolders")
      return seeds
    }
    set { UserDefaults.standard.set(newValue, forKey: "LUTFolders") }
  }
  public static func merge(_ entries: [LUTCatalogueEntry]) -> [LUTCatalogueEntry] {
    var seen = Set<String>()
    // Library metadata wins the digest tie, so its durable display name is retained.
    return entries.sorted { a, b in
      a.group == "Library" && b.group != "Library"
        ? true : b.group == "Library" && a.group != "Library" ? false : a.url.path < b.url.path
    }
    .filter { seen.insert($0.digest.isEmpty ? $0.url.path : $0.digest).inserted }
  }
  public static func allowsSpotlight(
    _ url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser
  ) -> Bool {
    let resolved = url.resolvingSymlinksInPath()
    let path = resolved.path
    func under(_ root: String) -> Bool { path == root || path.hasPrefix(root + "/") }
    if ["/System", "/Library", "/Applications"].contains(where: under) { return false }
    let support = home.appendingPathComponent("Library/Application Support/Edit Better/LUTs").path
    if under(home.appendingPathComponent("Library").path) && !under(support) { return false }
    var ancestor = resolved.deletingLastPathComponent()
    while ancestor.path != "/" {
      if [
        "app", "bundle", "fcpbundle", "editbetter", "photoslibrary", "plugin", "framework", "motn",
        "moef", "moti", "motr",
      ].contains(ancestor.pathExtension.lowercased())
        || (try? ancestor.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
      {
        return false
      }
      ancestor.deleteLastPathComponent()
    }
    return true
  }
  public static func reference(
    _ cube: CubeLUT, entry: LUTCatalogueEntry?, url: URL, input: LUTDomain? = nil,
    output: LUTDomain? = nil
  ) throws -> LUTReference {
    var ref = try cube.reference(
      fileName: entry?.fileName ?? url.lastPathComponent, input: input ?? entry?.inputDomain,
      output: output ?? entry?.outputDomain)
    if let entry {
      ref.title = entry.title
      ref.sourceHint = entry.sourceHint ?? url.path
    } else {
      ref.sourceHint = url.path
    }
    return ref
  }
  public static func entry(_ url: URL, library: Bool = false) -> LUTCatalogueEntry {
    do {
      let c = try LUTStore.snapshot(url)
      let sidecar = url.deletingPathExtension().appendingPathExtension("json")
      let stored = (try? Data(contentsOf: sidecar)).flatMap {
        try? JSONDecoder().decode(LUTReference.self, from: $0)
      }
      let valid = stored?.digest == c.digest ? stored : nil
      let e = LUTCatalogueEntry(
        url: url, digest: c.digest, fileName: valid?.fileName ?? url.lastPathComponent,
        title: valid?.title ?? c.title, inputDomain: c.inputDomain ?? valid?.inputDomain,
        outputDomain: c.outputDomain ?? valid?.outputDomain, error: nil,
        group: library ? "Library" : nil, sourceHint: valid?.sourceHint)
      CubeCache.shared.hint(e)
      return e
    } catch {
      return LUTCatalogueEntry(
        url: url, digest: "", fileName: url.lastPathComponent, title: "", inputDomain: nil,
        outputDomain: nil, error: String(describing: error), group: library ? "Library" : nil)
    }
  }
  private struct CubeListing {
    let digest: String, title: String, sizeLine: String?
    let inputDomain: LUTDomain?, outputDomain: LUTDomain?, error: String?
  }
  private static let listingLock = NSLock()
  nonisolated(unsafe) private static var cubeListings: [String:(SourceFileStamp?,CubeListing)] = [:]
  nonisolated(unsafe) private static var sidecarListings: [String:(SourceFileStamp?,LUTReference?)] = [:]
  nonisolated(unsafe) private static var readCount: UInt64 = 0
  public static var listingReads: UInt64 { listingLock.withLock { readCount } }
  private static func readListing(_ url: URL, stamp: SourceFileStamp?) -> CubeListing {
    do {
      if let stamp, stamp.size > CubeLUT.maximumBytes { throw EditError.invalid("Oversized LUT") }
      listingLock.withLock { readCount &+= 1 }
      let bytes = try Data(contentsOf:url)
      guard bytes.count <= CubeLUT.maximumBytes else { throw EditError.invalid("Oversized LUT") }
      var title="", headers=[String](), sizeLine:String?, numericRows=0
      // memchr skips the table in C. Swift only decodes recognised header lines,
      // never allocates strings or Floats for the millions of numeric rows.
      try bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        guard let base=raw.baseAddress else { return }
        let delimiter: Int32 = memchr(base,10,raw.count) == nil ? 13 : 10
        var offset=0
        while offset < raw.count {
          let start=offset
          let newline=memchr(base.advanced(by:start),delimiter,raw.count-start).map { base.distance(to:$0) } ?? raw.count
          let end=memchr(base.advanced(by:start),13,newline-start).map { base.distance(to:$0) } ?? newline
          offset=end+1
          if end < raw.count, raw[end] == 13, offset < raw.count, raw[offset] == 10 { offset += 1 }
          var first=start
          while first < end {
            if raw[first] == 32 || raw[first] == 9 { first += 1; continue }
            // Foundation's whitespace trimming also recognises Unicode spaces.
            if first+1 < end, raw[first] == 0xc2, raw[first+1] == 0xa0 { first += 2; continue }
            if first+2 < end, raw[first] == 0xe2,
              (raw[first+1] == 0x80 && ((0x80...0x8a).contains(raw[first+2]) || raw[first+2] == 0xaf)
                || raw[first+1] == 0x81 && raw[first+2] == 0x9f) { first += 3; continue }
            if first+2 < end, raw[first] == 0xe3, raw[first+1] == 0x80, raw[first+2] == 0x80 { first += 3; continue }
            break
          }
          guard first < end else { continue }
          let isComment=raw[first] == 35
          func begins(_ word: StaticString) -> Bool {
            word.withUTF8Buffer { key in
              guard end-first >= key.count else { return false }
              for i in 0..<key.count where raw[first+i] != key[i] { return false }
              return end-first == key.count || [UInt8(32),9,13,35].contains(raw[first+key.count]) || raw[first+key.count] >= 128
            }
          }
          guard isComment || begins("TITLE") || begins("LUT_1D_SIZE") || begins("LUT_3D_SIZE")
            || begins("DOMAIN_MIN") || begins("DOMAIN_MAX") else { numericRows += 1; continue }
          guard let decoded=String(bytes:raw[first..<end],encoding:.utf8) else {
            throw EditError.invalid("Invalid UTF-8 or oversized cube (limit 1 GiB)")
          }
          let line=decoded.trimmingCharacters(in:.whitespaces)
          if isComment { headers.append(line); continue }
          let dataPart=line.components(separatedBy:"#")[0]
          let key=dataPart.split(whereSeparator: \.isWhitespace).first
          if key == "TITLE" {
            title=String(dataPart.dropFirst(5)).trimmingCharacters(in:CharacterSet(charactersIn:"\" "))
            headers.insert(title,at:0)
          } else if key == "LUT_1D_SIZE" || key == "LUT_3D_SIZE" { sizeLine=dataPart }
        }
      }
      _ = numericRows // table validation belongs to the pick-time parser
      guard sizeLine != nil else {
        throw EditError.invalid("Cube requires one 1D table (2…65536) or 3D table (2…256)")
      }
      let domains=CubeLUT.headerDomains(headers)
      return CubeListing(digest:CubeLUT.digest(bytes),title:title,sizeLine:sizeLine,
        inputDomain:domains.0,outputDomain:domains.1,error:nil)
    } catch {
      return CubeListing(digest:"",title:"",sizeLine:nil,inputDomain:nil,outputDomain:nil,error:String(describing:error))
    }
  }
  /// Header-only catalogue metadata. Cube and sidecar have independent stamps;
  /// the entry (including the caller's Library group) is always assembled afresh.
  public static func listingEntry(_ url: URL, library: Bool = false) -> LUTCatalogueEntry {
    let cubeStamp=try? SourceFileStamp.read(url)
    let sidecar=url.deletingPathExtension().appendingPathExtension("json")
    let sidecarStamp=try? SourceFileStamp.read(sidecar)
    let (cachedCube,cachedSidecar)=listingLock.withLock {
      (cubeListings[url.path],sidecarListings[sidecar.path])
    }
    // Disk reads, hashing and header parsing must not hold the process-wide
    // cache lock. Concurrent misses may read twice; hits and counters stay brief.
    let cube: CubeListing
    if let cachedCube, cachedCube.0 == cubeStamp { cube=cachedCube.1 }
    else {
      cube=readListing(url,stamp:cubeStamp)
      listingLock.withLock { cubeListings[url.path]=(cubeStamp,cube) }
    }
    let stored: LUTReference?
    if let cachedSidecar, cachedSidecar.0 == sidecarStamp { stored=cachedSidecar.1 }
    else {
      stored=sidecarStamp.flatMap { _ in (try? Data(contentsOf:sidecar)).flatMap { try? JSONDecoder().decode(LUTReference.self,from:$0) } }
      listingLock.withLock { sidecarListings[sidecar.path]=(sidecarStamp,stored) }
    }
    let valid=cube.error == nil && stored?.digest == cube.digest ? stored : nil
    let entry=LUTCatalogueEntry(url:url,digest:cube.digest,fileName:valid?.fileName ?? url.lastPathComponent,
      title:valid?.title ?? cube.title,inputDomain:cube.inputDomain ?? valid?.inputDomain,
      outputDomain:cube.outputDomain ?? valid?.outputDomain,error:cube.error,
      group:library ? "Library" : nil,sourceHint:valid?.sourceHint)
    if cube.error == nil { CubeCache.shared.hint(entry) }
    return entry
  }
  public static func spotlightBacklog(results: [String], landed: Set<String>, seen: Set<String>)
    -> (queue: [String], seen: Set<String>) {
    var next=seen, queue=[String]()
    for path in results { if next.insert(path).inserted && !landed.contains(path) { queue.append(path) } }
    return (queue,next)
  }
  public static func files(_ root: URL) -> [URL] {
    var visited = Set<String>()
    var result: [URL] = []
    func walk(_ url: URL, _ depth: Int) {
      guard !Task.isCancelled, depth <= 8 else { return }
      let resolved = url.resolvingSymlinksInPath()
      guard visited.insert(resolved.path).inserted else { return }
      let values = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
      if values?.isDirectory == true {
        guard values?.isPackage != true,
          !["app", "fcpbundle", "editbetter", "bundle", "photoslibrary"].contains(
            resolved.pathExtension.lowercased())
        else { return }
        for child
          in (try? FileManager.default.contentsOfDirectory(
            at: resolved, includingPropertiesForKeys: [.isPackageKey])) ?? []
        { walk(child, depth + 1) }
      } else if resolved.pathExtension.lowercased() == "cube" {
        result.append(resolved)
      }
    }
    walk(root, 0)
    return result.sorted { $0.path < $1.path }
  }
  public static func scan(
    _ roots: [URL], library: URL? = nil, onEntry: @Sendable (LUTCatalogueEntry) async -> Void
  ) async throws {
    var seen = Set<String>()
    func walk(_ url: URL, _ depth: Int) async throws {
      try Task.checkCancellation()
      guard depth <= 8 else { return }
      let resolved = url.resolvingSymlinksInPath()
      guard seen.insert(resolved.path).inserted else { return }
      let values = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
      if values?.isDirectory == true {
        guard values?.isPackage != true,
          !["app", "fcpbundle", "editbetter", "bundle", "photoslibrary"].contains(
            resolved.pathExtension.lowercased())
        else { return }
        for child
          in (try? FileManager.default.contentsOfDirectory(
            at: resolved, includingPropertiesForKeys: [.isPackageKey])) ?? []
        { try await walk(child, depth + 1) }
      } else if resolved.pathExtension.lowercased() == "cube" {
        await onEntry(
          listingEntry(
            resolved,
            library: library?.resolvingSymlinksInPath().path
              == resolved.deletingLastPathComponent().path))
      }
    }
    for root in roots { try await walk(root, 0) }
  }
}
public enum LUTRecents {
  nonisolated(unsafe) private static var changeRevision: UInt64 = 0
  public static var revision: UInt64 { lock.withLock { changeRevision } }
  private static let lock = NSLock()
  nonisolated(unsafe) private static var cache: [String: (SourceFileStamp, [LUTReference])] = [:]

  public static func read(folder: URL) -> [LUTReference] {
    let url = folder.appendingPathComponent("Recent.json")
    guard let stamp = try? SourceFileStamp.read(url) else { return [] }
    if let cached = lock.withLock({ cache[url.path] }), cached.0 == stamp { return cached.1 }
    let values =
      (try? Data(contentsOf: url)).flatMap {
        try? JSONDecoder().decode([LUTReference].self, from: $0)
      } ?? []
    lock.withLock { cache[url.path] = (stamp, values) }
    return values
  }
  public static func record(_ ref: LUTReference, folder: URL) throws {
    try MediaProtection.shared.withExclusion {
      let url = folder.appendingPathComponent("Recent.json")
      try MediaProtection.shared.validate([url])
      let recent = Array(
        ([ref] + read(folder: folder).filter { $0.digest != ref.digest }).prefix(8))
      try JSONEncoder().encode(recent).write(to: url, options: .atomic)
      lock.withLock { changeRevision &+= 1 }
    }
  }
}

extension RenderResources {
  public static func references(in project: Project) -> [(String, LUTReference)] {
    LUTUsage.entries(items: project.root.items, looks: project.looks).compactMap { entry in
      guard case .customLUT(var reference) = entry.effect.payload else { return nil }
      // Exporter uses this unchanged API for missing-resource preflight. Honor
      // the row checkbox without mutating the stored/travelling reference.
      reference.enabled = entry.effect.enabled && reference.enabled
      return (entry.item.name, reference)
    }
  }
}

/// Slot requests are separate from edit history: selecting None must cancel a
/// pending choice even when the slot was already empty (a model no-op).
public struct LUTRequestBook: Sendable {
  private var slots: [UUID: UUID] = [:]
  public init() {}
  public mutating func begin(_ ids: Set<UUID>) -> UUID {
    let token = UUID()
    for id in ids { slots[id] = token }
    return token
  }
  public func accepts(_ token: UUID, ids: Set<UUID>) -> Bool {
    !ids.isEmpty && ids.allSatisfy { slots[$0] == token }
  }
  public mutating func removeAll() { slots.removeAll() }
  public mutating func invalidate(_ operation: EditOperation) {
    switch operation {
    case .setCustomLUT(let ids, _), .addEffect(let ids, _, _), .setEffect(let ids, _, _),
      .setEffectParam(let ids, _, _, _), .moveEffect(let ids, _, _), .removeEffect(let ids, _): _ = begin(ids)
    case .named(_, let operation): invalidate(operation)
    case .batch(let ops): for op in ops { invalidate(op) }
    default: break
    }
  }
}
