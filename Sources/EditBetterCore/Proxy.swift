@preconcurrency import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import Metal

public enum ViewerMedia: String, Codable, Sendable { case proxy, original }
public enum ProxySize: String, Codable, Hashable, Sendable { case longEdge1920, half }
/// A decoded first-source sample and its genuine format hint, for callers
/// supplying media directly (including headless partial-tag fixtures).
public struct ProxySourceSample: @unchecked Sendable {
  public let sample: CMSampleBuffer
  public init(_ sample: CMSampleBuffer) { self.sample = sample }
}
public struct ProxyReference: Codable, Equatable, Sendable {
  public var libraryId: UUID?, libraryRelativePath: String?
  public var resolvedURL: URL? {
    if let libraryId, let libraryRelativePath {
      guard LibraryLocator.shared.libraryID == libraryId else { return nil }
      return try? LibraryLocator.shared.resolve(libraryRelativePath)
    }
    return path.isEmpty ? nil : URL(fileURLWithPath: path)
  }
  public var path: String, sourceKey: String, sourceSize: Int64, sourceModified: Date
  public var width: Int, height: Int, size: ProxySize, bytes: Int64, frames: Int
  public var writeMS: Double
  public var encoderVersion: Int?
  public var peakRSSBytes: UInt64?
  public init(
    path: String, sourceKey: String, sourceSize: Int64, sourceModified: Date, width: Int,
    height: Int, size: ProxySize, bytes: Int64, frames: Int, writeMS: Double
  ) {
    self.path = path
    self.sourceKey = sourceKey
    self.sourceSize = sourceSize
    self.sourceModified = sourceModified
    self.width = width
    self.height = height
    self.size = size
    self.bytes = bytes
    self.frames = frames
    self.writeMS = writeMS
    self.encoderVersion = 3
  }
}
private final class ProxyFileLocks: @unchecked Sendable {
  static let shared = ProxyFileLocks()
  let lock = NSLock()
  var active: Set<String> = []
  func has(_ path: String) -> Bool { lock.withLock { active.contains(path) } }
  func add(_ path: String) { lock.withLock { _ = active.insert(path) } }
  func remove(_ path: String) { lock.withLock { _ = active.remove(path) } }
}
public struct ProxyIndexEntry: Codable {
  public var reference: ProxyReference?
  public var projects: Set<String>
  public var taggedProjects: [LibraryLocation]?
  init(reference: ProxyReference?, projects: Set<String>) {
    self.reference = reference
    self.projects = projects
  }
}
private final class ProxyRegistryLocation: @unchecked Sendable {
  static let shared = ProxyRegistryLocation()
  let lock = NSLock()
  var override: URL?
}
public enum ProxyColorSettings {
  public static func properties(_ metadata: VideoColorMetadata) -> [String: String]? {
    // A fully untagged file inherits ORIGINAL raster defaults, before resizing.
    // Partial declarations stay on the pixel buffer, never an incomplete AV dict.
    let color = metadata.untagged ? metadata.resolved : metadata
    guard let p = color.primaries, let t = color.transfer, let m = color.matrix else { return nil }
    return [AVVideoColorPrimariesKey: p, AVVideoTransferFunctionKey: t, AVVideoYCbCrMatrixKey: m]
  }
}
public enum ProxyUsage {
  public static func assets(_ sequence: Sequence) -> Set<UUID> {
    var ids = Set<UUID>()
    func visit(_ item: TimelineItem) {
      switch item.content {
      case .asset(let c): ids.insert(c.assetID)
      case .compound(let s), .storyline(let s): ids.formUnion(assets(s))
      case .title: break
      case .gap: break
      }
      for child in item.connected { visit(child.item) }
    }
    for i in sequence.items { visit(i) }
    return ids
  }
}
public enum ProxyPolicy {
  public static func isDiskFull(_ error: Error) -> Bool {
    let e = error as NSError
    if (e.domain == NSPOSIXErrorDomain && e.code == Int(ENOSPC))
      || (e.domain == NSCocoaErrorDomain && e.code == NSFileWriteOutOfSpaceError)
    {
      return true
    }
    if let cause = e.userInfo[NSUnderlyingErrorKey] as? NSError, cause !== e {
      return isDiskFull(cause)
    }
    return false
  }
  public static func key(_ asset: Asset) -> String {
    let identity =
      "\(asset.identity.volumeUUIDString ?? "unknown")/\(asset.identity.fileIdentifier.map(String.init) ?? asset.path)"
    var hash: UInt64 = 14_695_981_039_346_656_037
    for byte in identity.utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
    return String(format: "%016llx", hash)
  }
  public static func validatedDimensions(_ natural: CGSize, size: ProxySize) throws -> CGSize {
    guard natural.width.isFinite, natural.height.isFinite, natural.width >= 1, natural.height >= 1,
      natural.width <= 32768, natural.height <= 32768 else {
      throw EditError.invalid("Proxy source size is malformed or unsupported: \(natural)")
    }
    return dimensions(natural, size: size)
  }
  public static func dimensions(_ natural: CGSize, size: ProxySize) -> CGSize {
    let scale = size == .half ? 0.5 : min(1, 1920 / max(natural.width, natural.height))
    return CGSize(
      width: max(2, (natural.width * scale / 2).rounded() * 2),
      height: max(2, (natural.height * scale / 2).rounded() * 2))
  }
  public static func siblingDirectory(_ source: URL) -> URL {
    let parent = source.deletingLastPathComponent()
    let protected = ["original media", "originals"].contains(parent.lastPathComponent.lowercased())
    return (protected ? parent.deletingLastPathComponent() : parent).appendingPathComponent(
      "Edit Better Proxies")
  }
  public static func directory(
    source: URL, package: URL, writable: Bool, free: Int64, estimated: Int64
  ) -> (URL, Bool) {
    return (
      (try? LibraryLocator.shared.resolve("Proxies")) ?? URL(fileURLWithPath: "/dev/null"), false
    )
  }

  private static func valid(_ ref: ProxyReference, asset: Asset, at url: URL) -> Bool {
    ref.sourceKey == key(asset) && ref.sourceSize == asset.identity.fileSize
      && ref.sourceModified == asset.identity.modificationDate
      && FileManager.default.fileExists(atPath: url.path)
      && (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(ref.bytes)
  }
  public static func valid(_ ref: ProxyReference, asset: Asset) -> Bool {
    guard let url = ref.resolvedURL else { return false }
    return valid(ref, asset: asset, at: url)
  }
  public static func displayAsset(_ original: Asset, mode: ViewerMedia) -> Asset {
    guard original.alpha == nil, mode == .proxy, let ref = original.proxy, let url = ref.resolvedURL,
      valid(ref, asset: original, at: url)
    else { return original }
    var asset = original
    asset.path = url.path
    asset.width = ref.width
    asset.height = ref.height
    asset.codec = "ProRes Proxy"
    asset.identity.fileSize = ref.bytes
    asset.identity.modificationDate =
      (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
      ?? ref.sourceModified
    return asset
  }
  public static var registry: URL {
    if let url = ProxyRegistryLocation.shared.lock.withLock({
      ProxyRegistryLocation.shared.override
    }) {
      return url
    }
    if let path = ProcessInfo.processInfo.environment["EDITBETTER_PROXY_REGISTRY"] {
      return URL(fileURLWithPath: path)
    }
    return (try? LibraryLocator.shared.resolve("ProxyIndex.json"))
      ?? URL(fileURLWithPath: "/dev/null")
  }
  public static func setRegistryOverride(_ url: URL?) {
    ProxyRegistryLocation.shared.lock.withLock { ProxyRegistryLocation.shared.override = url }
  }
  public static func ownerPaths(_ entry: ProxyIndexEntry) -> Set<String> {
    Set(
      entry.projects.map { LibraryLocator.canonicalPath(URL(fileURLWithPath: $0)) }
        + (entry.taggedProjects ?? []).compactMap {
          try? LibraryLocator.canonicalPath(LibraryLocator.shared.resolve($0))
        })
  }
  public static func register(_ asset: Asset, package: URL, reference: ProxyReference? = nil) {
    let ticket = try? LibraryAvailability.shared.ticket()
    if ProxyRegistryLocation.shared.lock.withLock({ ProxyRegistryLocation.shared.override }) == nil
      && ticket == nil
    {
      return
    }
    do {
      try registryTransaction { index in
    for key in index.keys {
      var entry = index[key]!
      entry.projects = Set(
        entry.projects.map { LibraryLocator.canonicalPath(URL(fileURLWithPath: $0)) }.filter {
          FileManager.default.fileExists(
            atPath: URL(fileURLWithPath: $0).appendingPathComponent("project.json").path)
        })
      var seen = Set<String>()
      entry.taggedProjects = entry.taggedProjects?.filter { tag in
        guard let url = try? LibraryLocator.shared.resolve(tag),
          FileManager.default.fileExists(atPath: url.appendingPathComponent("project.json").path)
        else { return false }
        let path = LibraryLocator.canonicalPath(url)
        guard seen.insert(path).inserted else { return false }
        entry.projects.remove(path)
        return true
      }
      index[key] = entry
    }
    var entry = index[key(asset)] ?? ProxyIndexEntry(reference: nil, projects: [])
    if let tagged = try? LibraryLocator.shared.tagged(package), ticket != nil {
      var tags = entry.taggedProjects ?? []
      let canonical = LibraryLocator.canonicalPath(package)
      tags.removeAll {
        (try? LibraryLocator.shared.resolve($0)).map {
          LibraryLocator.canonicalPath($0) == canonical
        } ?? false
      }
      entry.projects = entry.projects.filter {
        LibraryLocator.canonicalPath(URL(fileURLWithPath: $0)) != canonical
      }
      tags.append(tagged)
      entry.taggedProjects = tags
    } else {
      entry.projects.insert(LibraryLocator.canonicalPath(package))
    }
    if let reference { entry.reference = reference }
    index[key(asset)] = entry

      }
    } catch { print("Proxy registry registration refused: \(error)") }
  }
  /// Every writer reloads while holding the same stable sidecar flock. A corrupt
  /// index is never mistaken for an empty one and is never overwritten.
  public static func registryTransaction<T>(onFailure: () throws -> Void = {}, _ body: (inout [String: ProxyIndexEntry]) throws -> T) throws -> T {
    let url = registry
    guard url.path != "/dev/null" else { throw LibraryError.unavailable }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    return try StableFileLock.withLock(url.appendingPathExtension("coordination")) {
      var index = try registrySnapshot()
      do {
        let result = try body(&index)
        try MediaProtection.shared.validate([url])
        let data = try JSONEncoder().encode(index)
        if let root = LibraryLocator.shared.location, LibraryLocator.contains(url, in: root) {
          let ticket = try LibraryAvailability.shared.ticket()
          try LibraryAvailability.shared.install(ticket) { try data.write(to: url, options: .atomic) }
        } else { try data.write(to: url, options: .atomic) }
        return result
      } catch {
        let initial = error
        do { try onFailure() }
        catch { throw EditError.invalid("Registry transaction failed: \(initial). Recovery: \(error)") }
        throw initial
      }
    }
  }
  public static func registrySnapshot() throws -> [String: ProxyIndexEntry] {
    let url = registry
    guard url.path != "/dev/null" else { throw LibraryError.unavailable }
    if !FileManager.default.fileExists(atPath: url.path) { return [:] }
    return try JSONDecoder().decode([String: ProxyIndexEntry].self, from: Data(contentsOf: url))
  }
  public static func otherProjectUses(_ key: String, excluding: String) -> Bool {
    let index =
      (try? JSONDecoder().decode([String: ProxyIndexEntry].self, from: Data(contentsOf: registry)))
      ?? [:]
    let paths = index[key].map(ownerPaths) ?? []
    let excluded = LibraryLocator.canonicalPath(URL(fileURLWithPath: excluding))
    return paths.contains { path in
      guard path != excluded,
        let data = try? Data(
          contentsOf: URL(fileURLWithPath: path).appendingPathComponent("project.json")),
        let p = try? JSONDecoder().decode(Project.self, from: data)
      else { return false }
      return p.assets.contains { self.key($0) == key && $0.proxyCancelled != true }
    }
  }
  public static func find(_ asset: Asset, package: URL, size: ProxySize?) -> ProxyReference? {
    func current(_ ref: ProxyReference) -> Bool {
      (ref.encoderVersion ?? 1) >= 3 && (size == nil || ref.size == size)
        && valid(ref, asset: asset)
    }
    if let ref = asset.proxy, current(ref) { return ref }
    if let size,
      let url = try? LibraryLocator.shared.proxy(
        source: ProxyStorage.revisionKey(asset), size: size),
      let data = try? Data(contentsOf: url.appendingPathExtension("json")),
      let ref = try? JSONDecoder().decode(ProxyReference.self, from: data), current(ref)
    {
      return ref
    }
    let key = key(asset)
    if let index = try? JSONDecoder().decode(
      [String: ProxyIndexEntry].self, from: Data(contentsOf: registry)),
      let ref = index[key]?.reference, current(ref)
    {
      return ref
    }
    for directory in [
      siblingDirectory(URL(fileURLWithPath: asset.path)),
      package.appendingPathComponent("cache/proxies"),
    ] {
      for file
        in (try? FileManager.default.contentsOfDirectory(
          at: directory, includingPropertiesForKeys: nil)) ?? []
      where file.lastPathComponent.hasSuffix("-\(key).mov.json") {
        if let data = try? Data(contentsOf: file),
          var ref = try? JSONDecoder().decode(ProxyReference.self, from: data)
        {
          ref.path = file.deletingPathExtension().path
          if current(ref) { return ref }
        }
      }
    }
    return nil
  }
}
/// Plane-domain resizing: no RGB conversion, transfer-function change, LUT or
/// tone map. P010's 10-bit code values remain 10-bit through scaling/encoding.
public enum ProxyBoxFilter {
  public static func tapCount(source: Int, target: Int) -> Int {
    max(1, (source + target - 1) / target)
  }
  public static func firstTap(pixel: Int, source: Int, target: Int) -> Int {
    Int(
      floor(
        (Double(pixel) + 0.5) * Double(source) / Double(target) - Double(
          tapCount(source: source, target: target)) * 0.5))
  }
}
public final class ProxyScaler: @unchecked Sendable {
  let device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLComputePipelineState
  var cache: CVMetalTextureCache!
  private var pool: CVPixelBufferPool?, poolSize = CGSize.zero
  public private(set) var textureCacheFlushes = 0
  public init() throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
      throw RenderError.noMetal
    }
    self.device = device
    self.queue = queue
    let code = """
      #include <metal_stdlib>
      using namespace metal;
      kernel void resizePlane(texture2d<float,access::read> input [[texture(0)]], texture2d<float,access::write> output [[texture(1)]],constant uint2& taps [[buffer(0)]],uint2 p [[thread_position_in_grid]]) {
        if(p.x>=output.get_width()||p.y>=output.get_height())return;
        float2 scale=float2(input.get_width(),input.get_height())/float2(output.get_width(),output.get_height());
        int2 first=int2(floor((float2(p)+0.5)*scale-float2(taps)*0.5));
        float4 sum=0;
        for(uint y=0;y<taps.y;y++) {
          for(uint x=0;x<taps.x;x++) {
            int2 source=clamp(first+int2(x,y),int2(0),int2(input.get_width()-1,input.get_height()-1));
            sum+=input.read(uint2(source));
          }
        }
        // P010 stores each 10-bit code in the upper ten bits of a ushort.
        float4 v=sum/float(taps.x*taps.y);
        output.write(round(v*(65535.0/64.0))*(64.0/65535.0),p);
      }
      """
    pipeline = try device.makeComputePipelineState(
      function: device.makeLibrary(source: code, options: nil).makeFunction(name: "resizePlane")!)
    guard
      CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess
    else { throw RenderError.missingFrame }
  }
  public func resize(_ input: CVPixelBuffer, width: Int, height: Int) async throws -> CVPixelBuffer
  {
    if pool == nil || poolSize != CGSize(width: width, height: height) {
      guard
        CVPixelBufferPoolCreate(
          kCFAllocatorDefault,
          [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary,
          [
            kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:],
          ]
            as CFDictionary, &pool) == kCVReturnSuccess
      else { throw RenderError.missingFrame }
      poolSize = CGSize(width: width, height: height)
    }
    var output: CVPixelBuffer?
    let began = ContinuousClock.now
    while output == nil {
      try Task.checkCancellation()
      let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
        kCFAllocatorDefault, pool!,
        [kCVPixelBufferPoolAllocationThresholdKey: 8] as CFDictionary, &output)
      if status == kCVReturnWouldExceedAllocationThreshold {
        guard began.duration(to: .now) < .seconds(15) else {
          throw EditError.invalid("Proxy output pool stalled")
        }
        try await Task.sleep(for: .milliseconds(1))
      } else if status != kCVReturnSuccess {
        throw RenderError.missingFrame
      }
    }
    guard let output else { throw RenderError.missingFrame }
    CVBufferRemoveAllAttachments(output)
    if let attachments = CVBufferCopyAttachments(input, .shouldPropagate) {
      CVBufferSetAttachments(output, attachments, .shouldPropagate)
    }
    let cb = queue.makeCommandBuffer()!
    var held: [CVMetalTexture] = []
    for plane in 0..<2 {
      var src: CVMetalTexture?
      var dst: CVMetalTexture?
      let format: MTLPixelFormat = plane == 0 ? .r16Unorm : .rg16Unorm
      guard
        CVMetalTextureCacheCreateTextureFromImage(
          kCFAllocatorDefault, cache, input, nil, format,
          CVPixelBufferGetWidthOfPlane(input, plane), CVPixelBufferGetHeightOfPlane(input, plane),
          plane, &src) == kCVReturnSuccess,
        CVMetalTextureCacheCreateTextureFromImage(
          kCFAllocatorDefault, cache, output, nil, format,
          CVPixelBufferGetWidthOfPlane(output, plane), CVPixelBufferGetHeightOfPlane(output, plane),
          plane, &dst) == kCVReturnSuccess, let src, let dst,
        let a = CVMetalTextureGetTexture(src), let b = CVMetalTextureGetTexture(dst)
      else { throw RenderError.missingFrame }
      held += [src, dst]
      let e = cb.makeComputeCommandEncoder()!
      e.setComputePipelineState(pipeline)
      e.setTexture(a, index: 0)
      e.setTexture(b, index: 1)
      var taps: [UInt32] = [
        UInt32(ProxyBoxFilter.tapCount(source: a.width, target: b.width)),
        UInt32(ProxyBoxFilter.tapCount(source: a.height, target: b.height)),
      ]
      e.setBytes(&taps, length: 8, index: 0)
      e.dispatchThreads(
        MTLSize(width: b.width, height: b.height, depth: 1),
        threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
      e.endEncoding()
    }
    await withCheckedContinuation { continuation in
      cb.addCompletedHandler { _ in continuation.resume() }
      cb.commit()
    }
    held.removeAll()
    CVMetalTextureCacheFlush(cache, 0)
    textureCacheFlushes += 1
    if let error = cb.error { throw error }
    return output
  }
}
public struct ProxyResult: Sendable {
  public var reference: ProxyReference, fallback: Bool
  public var reused = false
  public init(reference: ProxyReference, fallback: Bool, reused: Bool = false) {
    self.reference = reference
    self.fallback = fallback
    self.reused = reused
  }
}
public enum ProcessMemory {
  public static func residentBytes() -> UInt64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(
      MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) { p in
      p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
      }
    }
    return status == KERN_SUCCESS ? UInt64(info.resident_size) : 0
  }
}
public struct ProxyEncodingSnapshot: Sendable {
  public var active: Int, started: UInt64
}
/// Tracks direct generators as well as service jobs, so proofs cannot mistake
/// an empty queue for an idle encoder while a standalone generation is running.
public final class ProxyEncodingActivity: @unchecked Sendable {
  public static let shared = ProxyEncodingActivity()
  private let lock = NSLock()
  private var tokens = Set<UUID>(), starts: UInt64 = 0
  public func begin() -> UUID {
    lock.withLock {
      let id = UUID()
      tokens.insert(id)
      starts &+= 1
      return id
    }
  }
  public func end(_ id: UUID) { lock.withLock { _ = tokens.remove(id) } }
  public var snapshot: ProxyEncodingSnapshot {
    lock.withLock { ProxyEncodingSnapshot(active: tokens.count, started: starts) }
  }
}
public enum ProxyGenerator {
  public static func generate(
    _ asset: Asset, package: URL, size: ProxySize = .longEdge1920,
    forceFallback: Bool = false, replaceExisting: Bool = false,
    sourceSample: ProxySourceSample? = nil,
    progress: @Sendable (Double) -> Void = { _ in }
  ) async throws -> ProxyResult {
    if let ref = ProxyPolicy.find(asset, package: package, size: size) {
      return ProxyResult(
        reference: ref, fallback: ref.path.contains("/cache/proxies/"), reused: true)
    }
    let source = URL(fileURLWithPath: asset.path)
    let movie = AVURLAsset(url: source)
    guard let track = try await movie.loadTracks(withMediaType: .video).first else {
      throw EditError.invalid("Proxy video unavailable")
    }
    let natural = try await track.load(.naturalSize)
    let target = try ProxyPolicy.validatedDimensions(natural, size: size)
    let duration = try await movie.load(.duration)
    let fps = try await track.load(.nominalFrameRate)
    let audio = try await movie.loadTracks(withMediaType: .audio)
    let seconds = max(0, duration.seconds)
    let estimate = target.width * target.height * Double(max(1, fps)) * seconds / 4
      + Double(audio.count) * 48000 * 3 * seconds
    guard fps.isFinite, duration.seconds.isFinite, seconds > 0, estimate.isFinite,
      estimate >= 0, estimate < Double(Int64.max) else {
      throw EditError.invalid("Proxy duration/rate/storage estimate is malformed or too large")
    }
    let estimated = Int64(estimate)
    let (final, storageTicket) = try ProxyStorage.destination(
      asset, size: size, estimated: estimated)
    let directory = final.deletingLastPathComponent()
    let fallback = false
    try LibraryAvailability.shared.install(storageTicket) {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    ProxyPolicy.register(asset, package: package)
    let filename = final.lastPathComponent
    let temporary = directory.appendingPathComponent(filename + ".\(UUID()).unfinished.mov")
    let lockURL = directory.appendingPathComponent(filename + ".lock")
    var descriptor = try LibraryAvailability.shared.install(storageTicket) {
      open(lockURL.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
    }
    while descriptor < 0 {
      if errno != EEXIST {
        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        throw error
      }
      if let ref = ProxyPolicy.find(asset, package: package, size: size) {
        return ProxyResult(reference: ref, fallback: fallback, reused: true)
      }
      let pid = (try? String(contentsOf: lockURL, encoding: .utf8)).flatMap {
        Int32($0.trimmingCharacters(in: .whitespacesAndNewlines))
      }
      if let pid, kill(pid, 0) != 0 || (pid == getpid() && !ProxyFileLocks.shared.has(lockURL.path))
      {
        try? LibraryAvailability.shared.install(storageTicket) {
          try FileManager.default.removeItem(at: lockURL)
        }
      }
      if pid == nil,
        let modified = try? lockURL.resourceValues(forKeys: [.contentModificationDateKey])
          .contentModificationDate, Date().timeIntervalSince(modified) > 60
      {
        try? FileManager.default.removeItem(at: lockURL)
      }
      try Task.checkCancellation()
      try await Task.sleep(for: .milliseconds(100))
      descriptor = try LibraryAvailability.shared.install(storageTicket) {
        open(lockURL.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
      }
    }
    ProxyFileLocks.shared.add(lockURL.path)
    close(descriptor)
    defer {
      ProxyFileLocks.shared.remove(lockURL.path)
      try? LibraryAvailability.shared.install(storageTicket) {
        try FileManager.default.removeItem(at: lockURL)
      }
    }
    try LibraryAvailability.shared.install(storageTicket) {
      try String(getpid()).write(to: lockURL, atomically: false, encoding: .utf8)
      // Restart unfinished jobs after a crash, quit or disconnected drive. Never
      // dispose a file that another import/render has pinned as source media.
      for file
        in (try? FileManager.default.contentsOfDirectory(
          at: directory, includingPropertiesForKeys: nil)) ?? []
      where file.lastPathComponent.hasPrefix(filename + ".")
        && file.lastPathComponent.hasSuffix(".unfinished.mov")
      {
        try? MediaProtection.shared.withExclusion {
          try MediaProtection.shared.validate([file])
          try FileManager.default.removeItem(at: file)
        }
      }
    }
    let encodingToken = ProxyEncodingActivity.shared.begin()
    defer { ProxyEncodingActivity.shared.end(encodingToken) }
    try? FileManager.default.removeItem(at: temporary)
    let reader = try AVAssetReader(asset: movie)
    let writer = try AVAssetWriter(outputURL: temporary, fileType: .mov)
    let output = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String:
          kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelBufferMetalCompatibilityKey as String: true,
      ])
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { throw EditError.invalid("Proxy video reader unavailable") }
    reader.add(output)
    var settings: [String: Any] = [
      AVVideoCodecKey: AVVideoCodecType.proRes422Proxy, AVVideoWidthKey: Int(target.width),
      AVVideoHeightKey: Int(target.height),
    ]
    let sourceHint = sourceSample.flatMap { CMSampleBufferGetFormatDescription($0.sample) }
    let fileFormats = try await track.load(.formatDescriptions)
    let declared =
      sourceHint.map(VideoColorMetadata.init)
      ?? fileFormats.first.map(VideoColorMetadata.init)
      ?? VideoColorMetadata(width: Int(natural.width), height: Int(natural.height))
    guard declared.width == Int(natural.width), declared.height == Int(natural.height) else {
      throw EditError.invalid("Proxy source sample dimensions differ from source track")
    }
    if let colors = ProxyColorSettings.properties(declared) {
      settings[AVVideoColorPropertiesKey] = colors
    }
    if !writer.canApply(outputSettings: settings, forMediaType: .video) {
      settings[AVVideoColorPropertiesKey] = nil
      print("PROXY colour settings rejected; using source pixel-buffer attachments: \(asset.path)")
    }
    guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
      throw EditError.invalid("Proxy codec/settings unavailable for \(asset.path)")
    }
    let video = AVAssetWriterInput(
      mediaType: .video, outputSettings: settings, sourceFormatHint: sourceHint)
    video.mediaTimeScale = try await track.load(.naturalTimeScale)
    var transform = try await track.load(.preferredTransform)
    let oldExtent = CGRect(origin: .zero, size: natural).applying(transform).size
    let linear = CGAffineTransform(
      a: transform.a, b: transform.b, c: transform.c, d: transform.d, tx: 0, ty: 0)
    let newExtent = CGRect(origin: .zero, size: target).applying(linear).size
    transform.tx *= newExtent.width / oldExtent.width
    transform.ty *= newExtent.height / oldExtent.height
    video.transform = transform
    guard writer.canAdd(video) else { throw EditError.invalid("Proxy video track unavailable") }
    writer.add(video)
    var outputs: [AVAssetReaderTrackOutput] = [output]
    var inputs: [AVAssetWriterInput] = [video]
    for track in audio {
      let o = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
      o.alwaysCopiesSampleData = false
      let i = AVAssetWriterInput(
        mediaType: .audio, outputSettings: nil,
        sourceFormatHint: try await track.load(.formatDescriptions).first)
      guard reader.canAdd(o), writer.canAdd(i) else {
        throw EditError.invalid(
          "Proxy audio passthrough unavailable; original retained: \(asset.path)")
      }
      reader.add(o)
      writer.add(i)
      outputs.append(o)
      inputs.append(i)
    }
    guard try LibraryAvailability.shared.install(storageTicket, { writer.startWriting() }) else {
      throw writer.error ?? EditError.invalid("Proxy writer start")
    }
    writer.startSession(atSourceTime: .zero)
    guard reader.startReading() else {
      writer.cancelWriting()
      throw reader.error ?? RenderError.missingFrame
    }
    let scaler = try ProxyScaler()
    let began = ContinuousClock.now
    var pending: [CMSampleBuffer?] = Array(repeating: nil, count: outputs.count)
    var ended = Set<Int>()
    var frames = 0
    var peakRSS = ProcessMemory.residentBytes()
    do {
      while ended.count < outputs.count {
        try LibraryAvailability.shared.validate(storageTicket)
        try Task.checkCancellation()
        if ThumbnailBudget.shared.isInteractive {
          try await Task.sleep(for: .milliseconds(20))
          continue
        }
        for n in outputs.indices where !ended.contains(n) && pending[n] == nil {
          pending[n] = outputs[n].copyNextSampleBuffer()
          if pending[n] == nil {
            inputs[n].markAsFinished()
            ended.insert(n)
          }
        }
        let ready = outputs.indices.filter {
          pending[$0] != nil && inputs[$0].isReadyForMoreMediaData
        }
        if let n = ready.min(by: {
          CMTimeCompare(
            CMSampleBufferGetPresentationTimeStamp(pending[$0]!),
            CMSampleBufferGetPresentationTimeStamp(pending[$1]!)) < 0
        }) {
          let sample = n == 0 && frames == 0 ? (sourceSample?.sample ?? pending[n]!) : pending[n]!
          if n == 0 {
            guard let pixel = CMSampleBufferGetImageBuffer(sample) else {
              throw RenderError.missingFrame
            }
            VideoColorPolicy.prepare(pixel, declared: declared)
            let scaled = try await scaler.resize(
              pixel, width: Int(target.width), height: Int(target.height))
            var format: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(
              allocator: kCFAllocatorDefault, imageBuffer: scaled, formatDescriptionOut: &format)
            var timing = CMSampleTimingInfo(
              duration: CMSampleBufferGetDuration(sample),
              presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample),
              decodeTimeStamp: .invalid)
            var resized: CMSampleBuffer?
            guard
              CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: scaled, formatDescription: format!,
                sampleTiming: &timing, sampleBufferOut: &resized) == noErr, let resized,
              video.append(resized)
            else { throw writer.error ?? RenderError.missingFrame }
            frames += 1
            if frames % 30 == 0 {
              peakRSS = max(peakRSS, ProcessMemory.residentBytes())
              progress(min(0.999, timing.presentationTimeStamp.seconds / max(0.001, seconds)))
            }
          } else if !inputs[n].append(sample) {
            throw writer.error ?? RenderError.missingFrame
          }
          pending[n] = nil
        } else {
          try await Task.sleep(for: .milliseconds(2))
        }
        if reader.status == .failed { throw reader.error ?? RenderError.missingFrame }
        if writer.status == .failed { throw writer.error ?? RenderError.missingFrame }
      }
      writer.endSession(atSourceTime: duration)
      await writer.finishWriting()
      guard writer.status == .completed else { throw writer.error ?? RenderError.missingFrame }
      try LibraryAvailability.shared.install(storageTicket) {
        try MediaProtection.shared.withExclusion {
          try MediaProtection.shared.validate([final])
          guard rename(temporary.path, final.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
          }
        }
      }
      let bytes = Int64(try final.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
      let elapsed = began.duration(to: .now)
      var ref = ProxyReference(
        path: final.path, sourceKey: ProxyPolicy.key(asset), sourceSize: asset.identity.fileSize,
        sourceModified: asset.identity.modificationDate, width: Int(target.width),
        height: Int(target.height), size: size, bytes: bytes, frames: frames,
        writeMS: Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds)
          / 1e15)
      ref = try LibraryAvailability.shared.install(storageTicket) {
        ProxyStorage.libraryReference(ref, at: final)
      }
      ref.peakRSSBytes = max(peakRSS, ProcessMemory.residentBytes())
      print(
        "PROXY complete frames=\(frames) duration=\(duration.seconds)s sampled peak process RSS=\(ref.peakRSSBytes!) bytes; pool<=8, texture-cache flushes=\(scaler.textureCacheFlushes)"
      )
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      try LibraryAvailability.shared.install(storageTicket) {
        try encoder.encode(ref).write(to: final.appendingPathExtension("json"), options: .atomic)
      }
      ProxyPolicy.register(asset, package: package, reference: ref)
      progress(1)
      return ProxyResult(reference: ref, fallback: fallback)
    } catch {
      reader.cancelReading()
      writer.cancelWriting()
      try? FileManager.default.removeItem(at: temporary)
      throw error
    }
  }
}
/// One background writer per process. Owners are reconciled on every project
/// change; completed proxies are never deleted when a project stops using them.
public struct ProxyJobBookkeeping: Sendable {
  private var tokens: [UUID: UUID] = [:]
  public init() {}
  public func contains(_ asset: UUID) -> Bool { tokens[asset] != nil }
  public func current(_ asset: UUID, token: UUID) -> Bool { tokens[asset] == token }
  public mutating func begin(_ asset: UUID) -> UUID {
    let token = UUID()
    tokens[asset] = token
    return token
  }
  public mutating func finish(_ asset: UUID, token: UUID) -> Bool {
    guard current(asset, token: token) else { return false }
    tokens[asset] = nil
    return true
  }
  public mutating func cancel(_ asset: UUID) { tokens[asset] = nil }
}
public struct ProxyReconcileOrder: Sendable {
  private var revisions: [String: UInt64] = [:]
  public init() {}
  public mutating func accept(owner: String, revision: UInt64) -> Bool {
    guard revision >= (revisions[owner] ?? 0) else { return false }
    revisions[owner] = revision
    return true
  }
}
public actor ProxyService {
  public typealias Generate =
    @Sendable (Asset, URL, ProxySize, @escaping @Sendable (Double) -> Void) async throws ->
    ProxyResult
  private struct Job { var token: UUID, task: Task<ProxyResult, Error> }
  public static let shared = ProxyService()
  private var owners: [String: Set<String>] = [:], jobs: [ProxyRequestKey: Job] = [:]
  private var tail: Task<Void, Never>?
  private let generate: Generate
  private var reconcileOrder = ProxyReconcileOrder()
  public init(
    generate: @escaping Generate = { asset, package, size, progress in
      try await ProxyGenerator.generate(
        asset, package: package, size: size,
        replaceExisting: asset.proxyRequestedSize != nil, progress: progress)
    }
  ) { self.generate = generate }
  public func waitForQuiescence() async throws {
    let began = ContinuousClock.now
    while true {
      let queued = tail
      if let queued { await queued.value }
      if jobs.isEmpty && ProxyEncodingActivity.shared.snapshot.active == 0 { return }
      guard began.duration(to: .now) < .seconds(600) else {
        throw EditError.invalid(
          "Proxy quiescence timed out: \(jobs.count) jobs, \(ProxyEncodingActivity.shared.snapshot.active) encodes"
        )
      }
      try await Task.sleep(for: .milliseconds(2))
    }
  }
  public func reconcile(project: Project, package: URL, revision: UInt64? = nil) {
    let owner: String
    if case .libraryRelative(let path)? = try? LibraryLocator.shared.tagged(package),
      let id = LibraryLocator.shared.libraryID
    {
      owner = "library:\(id):\(path)"
    } else {
      owner = package.resolvingSymlinksInPath().path
    }
    if let revision, !reconcileOrder.accept(owner: owner, revision: revision) { return }
    let keys = Set(project.assets.filter { $0.proxyCancelled != true }.map(ProxyPolicy.key))
    owners[owner] = keys
    for (key, job) in jobs
    where key.library != LibraryLocator.shared.libraryID
      || (!owners.values.contains(where: { $0.contains(key.source) })
        && !ProxyPolicy.otherProjectUses(key.source, excluding: package.path))
    {
      job.task.cancel()
    }
  }
  public func proxy(
    _ asset: Asset, package: URL, size: ProxySize, progress: @escaping @Sendable (Double) -> Void
  ) async throws -> ProxyResult {
    let key = ProxyRequestKey(asset, size: size)
    if let job = jobs[key], !job.task.isCancelled { return try await job.task.value }
    jobs[key] = nil
    let previous = tail
    let token = UUID()
    let generate = generate
    let job = Task.detached(priority: .background) {
      if let previous { await previous.value }
      try Task.checkCancellation()
      guard LibraryLocator.shared.libraryID == key.library else { throw LibraryError.changed }
      return try await generate(asset, package, size, progress)
    }
    jobs[key] = Job(token: token, task: job)
    tail = Task { _ = try? await job.value }
    defer { if jobs[key]?.token == token { jobs[key] = nil } }
    return try await job.value
  }
}
