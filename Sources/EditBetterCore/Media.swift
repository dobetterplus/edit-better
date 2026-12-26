@preconcurrency import AVFoundation
import AudioToolbox
import Foundation
import ImageIO

public enum MediaImporter {
  public static let sessionID = UUID()
  public static func identity(at url: URL, duration: Time) throws -> MediaIdentity {
    // URL caches resource values. Reusing a URL after a move/replacement must not reuse the old inode.
    var fresh = URL(fileURLWithPath: url.path)
    fresh.removeAllCachedResourceValues()
    let values = try fresh.resourceValues(forKeys: [
      .fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey, .volumeUUIDStringKey,
    ])
    let identifier: String?
    if let data = values.fileResourceIdentifier as? Data {
      identifier = data.map { String(format: "%02x", $0) }.joined()
    } else {
      identifier = values.fileResourceIdentifier.map { String(describing: $0) }
    }
    return MediaIdentity(
      fileSize: Int64(values.fileSize ?? 0),
      modificationDate: values.contentModificationDate ?? .distantPast, duration: duration,
      resourceIdentifier: identifier,
      fileReferenceURL: identifier == nil ? nil : referenceString(fresh),
      volumeUUIDString: values.volumeUUIDString,
      fileIdentifier: (try FileManager.default.attributesOfItem(atPath: fresh.path)[
        .systemFileNumber] as? NSNumber)?.uint64Value,
      hintSessionID: sessionID)
  }
  private static func referenceString(_ url: URL) -> String? {
    // Swift bridges file-reference NSURLs to path URLs. Keep the Objective-C URL until extracting its text.
    let reference =
      (url as NSURL).perform(NSSelectorFromString("fileReferenceURL"))?.takeUnretainedValue()
      as? NSURL
    return reference?.absoluteString
  }
  public static func duration(at url: URL) async throws -> Time {
    if let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0
    {
      return try Time(1)
    }
    let duration = try await AVURLAsset(url: url).load(.duration)
    guard duration.isNumeric, duration > .zero else {
      throw EditError.invalid("Media duration is unavailable")
    }
    return try Time(duration)
  }
  public static func inputProfile(at url:URL) async throws -> InputProfile {
    try await cameraDetection(at:url).profile
  }
  public static func cameraDetection(at url:URL) async throws -> CameraDetection {
    let stamp = try SourceFileStamp.read(url)
    func stable() throws { guard try SourceFileStamp.read(url) == stamp else { throw EditError.invalid("Source changed during input-profile inspection") } }
    let media = AVURLAsset(url:url)
    let tracks = try await media.loadTracks(withMediaType:.video)
    try stable()
    var transfer:String?
    if let track = tracks.first {
      let formats = try await track.load(.formatDescriptions)
      try stable()
      transfer = formats.first.map { VideoColorMetadata($0).transfer } ?? nil
    }
    let metadata = try await media.load(.metadata)
    try stable()
    var strings:[String:String]=[:]
    for item in metadata {
      guard let id=item.identifier?.rawValue,InputProfile.knownCameraKey(id) else { continue }
      if let value=try? await item.load(.stringValue) { strings[id]=value }
      try stable()
    }
    try stable()
    return CameraMetadata.detect(transfer:transfer,cameraMetadata:strings)
  }
  public static func profileOrUnknown(_ inspect:@Sendable () async throws ->InputProfile) async throws ->InputProfile {
    do { return try await inspect() }
    catch is CancellationError { throw CancellationError() }
    catch { return .unknown }
  }
  public static func importAsset(at url: URL, into package: URL? = nil, readBuildMarks: Bool = true) async throws -> Asset {
    let stamp = try SourceFileStamp.read(url)
    var asset = try await inspectAsset(at:url)
    guard try SourceFileStamp.read(url) == stamp else { throw EditError.invalid("Source changed during import; import again") }
    if asset.kind == .videoAudio || asset.kind == .videoOnly {
      do {
        let detection=try await cameraDetection(at:url)
        asset.inputProfile=detection.profile;asset.inputProfileSource=detection.evidence
      } catch is CancellationError { throw CancellationError() }
      catch { asset.inputProfile = .unknown;asset.inputProfileSource="Camera metadata inspection unavailable" }
    }
    else if asset.kind == .stillImage { asset.inputProfile = .rec709 }
    guard try SourceFileStamp.read(url) == stamp else { throw EditError.invalid("Source changed during import; import again") }
    asset.alpha = AlphaDecode.probe(url)
    if readBuildMarks { asset.buildMarks = try BuildMarksProbe.imported(asset: asset) }
    guard try SourceFileStamp.read(url) == stamp else { throw EditError.invalid("Source changed during build-mark inspection") }
    if let package { try ProjectStore.writeBookmark(asset:asset,package:package) }
    return asset
  }
  private static func inspectAsset(at url:URL) async throws -> Asset {
    guard url.isFileURL else { throw EditError.invalid("Import requires a local file URL") }
    if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    {
      let duration = try Time(1)
      let asset = Asset(
        path: url.path, identity: try identity(at: url, duration: duration), kind: .stillImage,
        duration: duration, width: properties[kCGImagePropertyPixelWidth] as? Int ?? 0,
        height: properties[kCGImagePropertyPixelHeight] as? Int ?? 0, codec: "image")
      return asset
    }
    let media = AVURLAsset(url: AACSourceTiming.url(url))
    let loadedDuration: CMTime
    do { loadedDuration = try await media.load(.duration) } catch {
      throw EditError.invalid("Load duration at \(url.path): \(error)")
    }
    guard loadedDuration.isNumeric, loadedDuration > .zero else {
      throw EditError.invalid("Media duration is unavailable")
    }
    let duration = try Time(loadedDuration)
    let video = try await media.loadTracks(withMediaType: .video)
    let audio = try await media.loadTracks(withMediaType: .audio)
    var width = 0
    var height = 0
    var frameRate: FrameRate?
    var codec = ""
    if let track = video.first {
      let size = try await track.load(.naturalSize)
      let transform = try await track.load(.preferredTransform)
      let upright = size.applying(transform)
      width = Int(abs(upright.width))
      height = Int(abs(upright.height))
      frameRate = try await SourceFrameRate.rate(of: track)
      if let format = try await track.load(.formatDescriptions).first {
        let four = CMFormatDescriptionGetMediaSubType(format)
        codec =
          four == kCMVideoCodecType_HEVC
          ? "HEVC"
          : String(
            bytes: [
              UInt8((four >> 24) & 255), UInt8((four >> 16) & 255), UInt8((four >> 8) & 255),
              UInt8(four & 255),
            ], encoding: .ascii) ?? "unknown"
      }
    }
    var infos: [AudioTrackInfo] = []
    for (index, track) in audio.enumerated() {
      let formats = try await track.load(.formatDescriptions)
      guard let format = formats.first,
        let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
      else { throw EditError.invalid("Missing audio format") }
      if video.isEmpty && index == 0 {
        switch asbd.mFormatID {
        case kAudioFormatLinearPCM: codec = "PCM"
        case kAudioFormatMPEGLayer3: codec = "MP3"
        case kAudioFormatMPEG4AAC: codec = "AAC"
        default:
          let four = asbd.mFormatID
          codec =
            String(
              bytes: [
                UInt8((four >> 24) & 255), UInt8((four >> 16) & 255), UInt8((four >> 8) & 255),
                UInt8(four & 255),
              ], encoding: .ascii) ?? "unknown"
        }
      }
      let mean: Double
      do {
        mean = try scan(
          media: media, track: track, duration: duration, format: asbd, url: url,
          audioOnly: video.isEmpty && audio.count == 1)
      } catch { throw EditError.invalid("Scan audio track \(index+1) at \(url.path): \(error)") }
      infos.append(
        AudioTrackInfo(
          index: index + 1, channelCount: Int(asbd.mChannelsPerFrame), sampleRate: asbd.mSampleRate,
          meanDB: mean))
    }
    let kind: MediaKind = video.isEmpty ? .audioOnly : (audio.isEmpty ? .videoOnly : .videoAudio)
    guard !video.isEmpty || !audio.isEmpty else {
      throw EditError.invalid("No supported media tracks")
    }
    var asset = Asset(
      path: url.path, identity: try identity(at: url, duration: duration), kind: kind,
      duration: duration, width: width, height: height, frameRate: frameRate, codec: codec,
      audioTracks: infos)
    asset.startTimecode = try await SourceTimecodeReader.read(url)
    asset.timecodeInspected = true
    return asset
  }
  /// Three one-second samples distributed through the asset, independently per track.
  /// PCM is read in its native format: this avoids an unnecessary decoder/downmix.
  private static func scan(
    media: AVAsset, track: AVAssetTrack, duration: Time, format: AudioStreamBasicDescription,
    url: URL, audioOnly: Bool
  ) throws -> Double {
    if format.mFormatID != kAudioFormatLinearPCM && audioOnly {
      return try scanCompressedAudioFile(url)
    }

    var sum = 0.0
    var count = 0
    for fraction: Int32
      in (format.mFormatID == kAudioFormatLinearPCM ? [1, 5, 9] : [1, 3, 5, 7, 9])
    {
      let reader = try AVAssetReader(asset: media)
      let native = format.mFormatID == kAudioFormatLinearPCM
      let settings: [String: Any]? =
        native
        ? nil
        : [
          AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
          AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false,
          AVLinearPCMIsBigEndianKey: false,
        ]
      let output: AVAssetReaderOutput
      if native {
        output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
      } else {
        output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
      }
      output.alwaysCopiesSampleData = false
      guard reader.canAdd(output) else { throw EditError.invalid("Cannot decode audio track") }
      reader.add(output)
      let start = CMTimeMultiplyByRatio(duration.cmTime, multiplier: fraction, divisor: 10)
      reader.timeRange = CMTimeRange(
        start: start,
        duration: CMTimeMinimum(
          CMTime(value: 48000, timescale: 48000), CMTimeSubtract(duration.cmTime, start)))
      guard reader.startReading() else {
        throw EditError.invalid("Audio startReading: \(String(describing:reader.error))")
      }
      while let sample = output.copyNextSampleBuffer() {
        // AVAssetReader emits zero-sample timing/trim markers without a format.
        if CMSampleBufferGetNumSamples(sample) == 0 { continue }
        guard let desc = CMSampleBufferGetFormatDescription(sample),
          let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
          pcm.mFormatID == kAudioFormatLinearPCM
        else { throw EditError.invalid("Missing PCM format") }
        var retained: CMBlockBuffer?
        var size = 0
        let query = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
          sample, bufferListSizeNeededOut: &size, bufferListOut: nil, bufferListSize: 0,
          blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        guard query == noErr || size > 0 else {
          throw EditError.invalid("Audio buffer size query: \(query)")
        }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { storage.deallocate() }
        let list = storage.bindMemory(to: AudioBufferList.self, capacity: 1)
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
          sample, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: size,
          blockBufferAllocator: kCFAllocatorDefault,
          blockBufferMemoryAllocator: kCFAllocatorDefault,
          flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
          blockBufferOut: &retained)
        guard status == noErr else { throw EditError.invalid("Audio buffer extraction: \(status)") }
        var bytes: [UInt8] = []
        for buffer in UnsafeMutableAudioBufferListPointer(list) {
          guard let data = buffer.mData else { throw EditError.invalid("Missing audio bytes") }
          bytes.append(
            contentsOf: UnsafeRawBufferPointer(start: data, count: Int(buffer.mDataByteSize)))
        }
        let length = bytes.count
        let width = Int(pcm.mBitsPerChannel / 8)
        let bigEndian = (pcm.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let floating = (pcm.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        guard [2, 3, 4, 8].contains(width),
          Int(pcm.mBytesPerFrame) == width * Int(pcm.mChannelsPerFrame)
        else { throw EditError.invalid("Unsupported unpacked PCM format") }
        for offset in stride(from: 0, to: length - width + 1, by: width) {
          var bits: UInt64 = 0
          for j in 0..<width {
            bits |= UInt64(bytes[offset + j]) << (8 * (bigEndian ? width - 1 - j : j))
          }
          let value: Double
          if floating && width == 4 {
            value = Double(Float(bitPattern: UInt32(bits)))
          } else if floating && width == 8 {
            value = Double(bitPattern: bits)
          } else if !floating && width <= 4 {
            let shift = 64 - width * 8
            let signed = Int64(bitPattern: bits << shift) >> shift
            value = Double(signed) / pow(2, Double(width * 8 - 1))
          } else {
            throw EditError.invalid("Unsupported PCM sample")
          }
          sum += value * value
          count += 1
        }
      }
      guard reader.status == .completed else {
        throw EditError.invalid("Audio read completion: \(String(describing:reader.error))")
      }
    }
    guard count > 0 else { throw EditError.invalid("Empty audio track") }
    return max(-160, 10 * log10(max(sum / Double(count), 1e-16)))
  }

  /// Decode five separated windows in the file's native processing format.
  private static func scanCompressedAudioFile(_ url: URL) throws -> Double {
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    guard format.commonFormat == .pcmFormatFloat32,
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096),
      file.length > 0
    else { throw EditError.invalid("Missing native float32 audio processing format") }
    // Client-format/decoder failures surface as NSError from read(), but the seeking setter can
    // raise an uncaught Objective-C exception if the decoder has not been initialized first.
    try file.read(into: buffer, frameCount: 1)
    guard buffer.frameLength == 1 else {
      throw EditError.invalid("Cannot initialize audio decoder")
    }
    var sum = 0.0
    var count = 0
    for fraction: Int64 in [1, 3, 5, 7, 9] {
      file.framePosition = file.length / 10 * fraction
      var remaining = min(file.length - file.framePosition, AVAudioFramePosition(format.sampleRate))
      while remaining > 0 {
        try file.read(into: buffer, frameCount: AVAudioFrameCount(min(4096, remaining)))
        guard buffer.frameLength > 0, let channels = buffer.floatChannelData else {
          throw EditError.invalid("Empty decoded float audio")
        }
        for channel in 0..<Int(format.channelCount) {
          let data = channels[format.isInterleaved ? 0 : channel]
          for frame in 0..<Int(buffer.frameLength) {
            let index = format.isInterleaved ? frame * Int(format.channelCount) + channel : frame
            let v = Double(data[index])
            sum += v * v
            count += 1
          }
        }
        remaining -= AVAudioFramePosition(buffer.frameLength)
      }
    }
    guard count > 0 else { throw EditError.invalid("Empty compressed audio scan") }
    return max(-160, 10 * log10(max(sum / Double(count), 1e-16)))
  }

}
extension MediaIdentity {
  /// The same file copied or moved to another drive: size, length and date all match and only the drive differs. Callers
  /// compare the name. The date allows one second, since some drive formats round it.
  public func sameFileOnAnotherDrive(_ candidate: MediaIdentity) -> Bool {
    guard fileSize == candidate.fileSize, duration == candidate.duration,
      let old = volumeUUIDString, let new = candidate.volumeUUIDString, old != new else { return false }
    return abs(modificationDate.timeIntervalSince(candidate.modificationDate)) <= 1
  }
}
public struct MediaConfirmation: Equatable, Sendable {
  public var assetID: UUID
  public var candidatePath: String
  public var name: String { URL(fileURLWithPath: candidatePath).lastPathComponent }
  public var message: String {
    "\(URL(fileURLWithPath:candidatePath).lastPathComponent) at \(candidatePath) may be a different file — use it?"
  }
}
public struct OpenProject: Sendable {
  public var project: Project
  public var confirmations: [MediaConfirmation]
  public var confirmationErrors: [UUID: String] = [:]
  public var diskIdentity: ProjectDiskIdentity?
}
public enum ProjectStore {
  public static func encoded(_ project: Project) throws -> Data {
    try project.validate()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .deferredToDate
    return try encoder.encode(project)
  }
  public static func decode(_ data: Data) throws -> Project {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .deferredToDate
    let project = try decoder.decode(Project.self, from: data)
    try project.validate()
    return project
  }
  public static func bookmarkURL(_ assetID: UUID, package: URL) -> URL {
    package.appendingPathComponent("media/\(assetID.uuidString).bookmark")
  }
  public static func writeBookmark(asset: Asset, package: URL) throws {
    try MediaProtection.shared.validate([bookmarkURL(asset.id, package: package)])
    try FileManager.default.createDirectory(
      at: package.appendingPathComponent("media"), withIntermediateDirectories: true)
    // A durable ordinary bookmark, deliberately outside cache and without security scope.
    let pathURL = URL(fileURLWithPath: asset.path)
    let reference = (pathURL as NSURL).fileReferenceURL() ?? pathURL
    let data = try reference.bookmarkData(
      options: [.withoutImplicitSecurityScope],
      includingResourceValuesForKeys: [.fileResourceIdentifierKey], relativeTo: nil)
    try data.write(to: bookmarkURL(asset.id, package: package), options: .atomic)
  }
  /// The sole durable copy path for Save As, Duplicate, Snapshot and backups.
  public static func copyDurable(from source: URL, to destination: URL) throws {
    try MediaProtection.shared.validate([destination])
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    for name in ["project.json", "media", "luts"] {
      let file = source.appendingPathComponent(name)
      if FileManager.default.fileExists(atPath: file.path) {
        if name == "media" {
          let media = destination.appendingPathComponent("media")
          try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
          // Legacy packages may keep originals here. Backups/copies contain
          // bookmark bytes only, never that footage.
          for sidecar in try FileManager.default.contentsOfDirectory(at: file, includingPropertiesForKeys: nil)
          where sidecar.pathExtension == "bookmark" {
            try FileManager.default.copyItem(at: sidecar, to: media.appendingPathComponent(sidecar.lastPathComponent))
          }
        } else if name == "luts" {
          // WO-02a: the LUT store goes through LUTStore's bounded copier (every
          // revision, history file and sidecar; size/depth/escape/stability checked).
          try LUTStore.copyAll(from: source, to: destination)
        } else { try FileManager.default.copyItem(at: file, to: destination.appendingPathComponent(name)) }
      } else if name == "project.json" { throw EditError.invalid("Source project.json is missing") }
    }
  }
  public static func installDurable(from source: URL, to package: URL,
    fileSystem: any ReplacementFileSystem = LocalReplacementFileSystem()) throws {
    let originals = try replacementOriginals(package)
    let protection = MediaProtection.shared.pin(originals)
    defer { protection.release() }
    try MediaProtection.shared.validate([package.appendingPathComponent("project.json"),
      package.appendingPathComponent("media"), package.appendingPathComponent("luts")])
    let stage = package.deletingLastPathComponent().appendingPathComponent(".durable-install-\(UUID())")
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
    defer { FileReplacementTransaction.cleanup(stage) }
    let fresh = stage.appendingPathComponent("durable")
    try copyDurable(from: source, to: fresh)
    // WO-02a: LUT files are immutable and never garbage-collected. The staged luts/
    // also keeps every LUT already live in the package (e.g. one chosen after the
    // source/backup was staged), so replacing the store can never delete it.
    try LUTStore.copyAll(from: package, to: fresh, keepExisting: true)
    var replacements: [(URL, URL)] = []
    for name in ["project.json", "media", "luts"] {
      let item = fresh.appendingPathComponent(name)
      // Empty durable stores remove old sidecars/LUTs through the same rollback
      // transaction; caches and stable coordination files never move.
      if name != "project.json", !FileManager.default.fileExists(atPath: item.path) {
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false)
      }
      replacements.append((item, package.appendingPathComponent(name)))
    }
    try FileReplacementTransaction.install(replacements, stage: stage, replace: true, fileSystem: fileSystem)
  }
  /// Replacing a durable store must also protect closed projects. Its media/LUT
  /// directories may contain an original belonging to a different document.
  /// Offline sidecar bytes remain copyable even when their volume cannot resolve;
  /// every stored original path is always pinned, and resolvable targets join it.
  private static func replacementOriginals(_ package: URL) throws -> [URL] {
    let packages = Set(LibraryMigration.knownPackages() + [package])
    var originals: [URL] = []
    for url in packages {
      do {
        let project = try decode(Data(contentsOf: url.appendingPathComponent("project.json")))
        originals += project.assets.map { URL(fileURLWithPath: $0.path) }
        for asset in project.assets {
          let sidecar = bookmarkURL(asset.id, package: url)
          guard FileManager.default.fileExists(atPath: sidecar.path) else { continue }
          do {
            let bytes = try Data(contentsOf: sidecar)
            var stale = false
            if let target = try? URL(resolvingBookmarkData: bytes,
              options: [.withoutUI, .withoutMounting, .withoutImplicitStartAccessing],
              relativeTo: nil, bookmarkDataIsStale: &stale) { originals.append(target) }
          } catch {
            if LibraryLocator.sameLocation(url, package) { throw error }
            print("Replacement original inventory skipped \(sidecar.path): \(error)")
          }
        }
      } catch {
        // The actual destination must be readable. Unrelated unreadable records
        // cannot prevent restoring/saving one's own document.
        if LibraryLocator.sameLocation(url, package) { throw error }
        print("Replacement original inventory skipped \(url.path): \(error)")
      }
    }
    return originals
  }
  public static func saveAs(_ project: Project, from source: URL? = nil, to package: URL,
    bookmarks: [UUID: Data] = [:],
    fileSystem: any ReplacementFileSystem = LocalReplacementFileSystem()) throws {
    let protection = MediaProtection.shared.pin(project.assets.map { URL(fileURLWithPath: $0.path) })
    defer { protection.release() }
    try MediaProtection.shared.validate([package])
    let stage = package.deletingLastPathComponent().appendingPathComponent(".editbetter-saveas-\(UUID())")
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
    defer { FileReplacementTransaction.cleanup(stage) }
    let fresh = stage.appendingPathComponent("copy")
    if let source { try copyDurable(from: source, to: fresh) }
    else if FileManager.default.fileExists(atPath: package.path) { try copyDurable(from: package, to: fresh) }
    try save(project, to: fresh)
    try installBookmarks(bookmarks, in: fresh)
    if FileManager.default.fileExists(atPath: package.path) {
      let destinationSession = ProjectDocumentSession(package: package)
      try destinationSession.acquire()
      guard !destinationSession.readOnly else { throw DocumentSafetyError.readOnly }
      defer { try? destinationSession.close() }
      try destinationSession.protectedWrite(expectedBytes: encoded(project)) {
        try installDurable(from: fresh, to: package, fileSystem: fileSystem)
      }
    } else {
      try FileReplacementTransaction.install([(fresh, package)], stage: stage, replace: false, fileSystem: fileSystem)
    }
  }
  public static func installBookmarks(_ bookmarks: [UUID: Data], in package: URL) throws {
    guard !bookmarks.isEmpty else { return }
    try MediaProtection.shared.withExclusion {
      try FileManager.default.createDirectory(at: package.appendingPathComponent("media"), withIntermediateDirectories: true)
      for (id, bytes) in bookmarks {
        let file = bookmarkURL(id, package: package)
        try MediaProtection.shared.validate([file]); try bytes.write(to: file, options: .atomic)
      }
    }
  }
  public static func save(_ project: Project, to package: URL, bookmarks: [UUID: Data] = [:]) throws {
    if !bookmarks.isEmpty {
      let stage = package.deletingLastPathComponent().appendingPathComponent(".bookmark-save-\(UUID())")
      try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
      defer { FileReplacementTransaction.cleanup(stage) }
      let fresh = stage.appendingPathComponent("durable")
      try copyDurable(from: package, to: fresh)
      try save(project, to: fresh)
      try installBookmarks(bookmarks, in: fresh)
      try installDurable(from: fresh, to: package)
      return
    }
    if let root = LibraryLocator.shared.location, LibraryLocator.contains(package, in: root) {
      let ticket = try LibraryAvailability.shared.ticket()
      try LibraryAvailability.shared.install(ticket) { try MediaProtection.shared.withExclusion { try saveContents(project, to: package) } }
    } else {
      try MediaProtection.shared.withExclusion { try saveContents(project, to: package) }
    }
  }
  private static func saveContents(_ project: Project, to package: URL) throws {
    let data = try encoded(project)
    try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
    // An old package may contain an original elsewhere in the package. Saving
    // metadata does not replace that directory; only the actual durable writers
    // are checked. Save As/restore separately validate their replacement targets.
    try MediaProtection.shared.validate([package.appendingPathComponent("project.json")])
    // Timeline edits are durable before any optional cache/bookmark maintenance.
    try data.write(to: package.appendingPathComponent("project.json"), options: .atomic)
    for asset in project.assets where asset.status == .online {
      do {
        guard FileManager.default.fileExists(atPath: asset.path) else { continue }
        let sidecar = bookmarkURL(asset.id, package: package)
        var stale = false
        let bookmarked = (try? Data(contentsOf: sidecar)).flatMap {
          try? URL(
            resolvingBookmarkData: $0,
            options: [.withoutUI, .withoutMounting, .withoutImplicitStartAccessing],
            relativeTo: nil, bookmarkDataIsStale: &stale)
        }
        if bookmarked == nil || stale || bookmarked?.path != asset.path {
          let url = URL(fileURLWithPath: asset.path)
          // Save is synchronous. Inspect duration only when a refresh is needed;
          // this legacy AVFoundation getter loads metadata without scanning audio.
          let duration: Time
          if CGImageSourceCreateWithURL(url as CFURL, nil) != nil {
            duration = try Time(1)
          } else {
            let raw = AVURLAsset(url: url).duration
            guard raw.isNumeric, raw > .zero else { continue }
            duration = try Time(raw)
          }
          let candidate = try MediaImporter.identity(at: url, duration: duration)
          guard identityMatch(asset.identity, candidate) == 2 else { continue }
          try writeBookmark(asset: asset, package: package)
        }
      } catch {
        // Atomic sidecar replacement preserves the old bookmark on failure. Never lose an edit save.
        continue
      }
    }
  }
  private static func match(_ asset: Asset, at url: URL) async -> Int {
    guard FileManager.default.fileExists(atPath: url.path),
      let duration = try? await MediaImporter.duration(at: url),
      let candidate = try? MediaImporter.identity(at: url, duration: duration),
      candidate.fileSize == asset.identity.fileSize, candidate.duration == asset.identity.duration
    else { return 0 }
    return identityMatch(asset.identity, candidate)
  }
  /// The new identity when `url` is this clip, whole, on another drive (12/26: accepted without asking); nil otherwise.
  private static func movedIdentity(_ asset: Asset, at url: URL) async -> MediaIdentity? {
    guard url.lastPathComponent == URL(fileURLWithPath: asset.path).lastPathComponent,
      let duration = try? await MediaImporter.duration(at: url),
      let candidate = try? MediaImporter.identity(at: url, duration: duration),
      asset.identity.sameFileOnAnotherDrive(candidate) else { return nil }
    return candidate
  }
  /// Points the clip at its file's new drive.
  private static func accept(_ identity: MediaIdentity, path: String, for asset: inout Asset) {
    if asset.proxy?.sourceModified == asset.identity.modificationDate { asset.proxy?.sourceModified = identity.modificationDate }
    asset.path = path
    asset.identity = identity
    asset.status = .online
  }
  public static func identityMatch(_ expected: MediaIdentity, _ candidate: MediaIdentity) -> Int {
    guard candidate.fileSize == expected.fileSize, candidate.duration == expected.duration else {
      return 0
    }
    if let volume = expected.volumeUUIDString, candidate.volumeUUIDString != volume { return 1 }
    if let inode = expected.fileIdentifier, candidate.fileIdentifier != inode { return 1 }
    return 2  // Same-session resource identifiers/reference URLs never decide trust.
  }

  public static func open(_ package: URL) async throws -> OpenProject {
    let diskIdentity = try ProjectDiskIdentity.read(package)
    var project = try decode(Data(contentsOf: package.appendingPathComponent("project.json")))
    var confirmations: [MediaConfirmation] = []
    for i in project.assets.indices {
      let asset = project.assets[i]
      let path = URL(fileURLWithPath: asset.path)
      var stale = false
      let bookmark = (try? Data(contentsOf: bookmarkURL(asset.id, package: package))).flatMap {
        try? URL(
          resolvingBookmarkData: $0,
          options: [.withoutUI, .withoutMounting, .withoutImplicitStartAccessing], relativeTo: nil,
          bookmarkDataIsStale: &stale)
      }
      // Always inspect both; a partial path must never hide a full bookmark match.
      let pathMatch = await match(asset, at: path)
      let bookmarkMatch = if let bookmark { await match(asset, at: bookmark) } else { 0 }
      // Foundation sometimes resolves an ordinary bookmark to a same-path replacement.
      // Its original file-reference identity supplies an additional candidate, never an identity bypass.
      let reference: URL? =
        if asset.identity.hintSessionID == MediaImporter.sessionID,
          FileManager.default.fileExists(atPath: bookmarkURL(asset.id, package: package).path),
          let string = asset.identity.fileReferenceURL, let url = URL(string: string), url.isFileURL
        { (url as NSURL).filePathURL } else { nil }
      let referenceMatch = if let reference { await match(asset, at: reference) } else { 0 }
      if pathMatch == 2 {
        project.assets[i].status = .online
      } else if bookmarkMatch == 2, let bookmark {
        project.assets[i].path = bookmark.path
        project.assets[i].status = .online
      } else if referenceMatch == 2, let reference {
        project.assets[i].path = reference.path
        project.assets[i].status = .online
      } else if pathMatch == 1, let moved = await movedIdentity(asset, at: path) {
        accept(moved, path: path.path, for: &project.assets[i])
      } else if bookmarkMatch == 1, let bookmark, let moved = await movedIdentity(asset, at: bookmark) {
        accept(moved, path: bookmark.path, for: &project.assets[i])
      } else if pathMatch == 1 || bookmarkMatch == 1 {
        let candidate = pathMatch == 1 ? path : bookmark!
        project.assets[i].status = .needsConfirmation
        confirmations.append(MediaConfirmation(assetID: asset.id, candidatePath: candidate.path))
      } else {
        project.assets[i].status = .offline
      }
      // A preview copy is keyed by its original's drive. After a drive move the original is the same (size and date match),
      // so the copy still belongs to it and is not made again (12/26).
      if project.assets[i].status == .online, let proxy = project.assets[i].proxy,
        proxy.sourceSize == project.assets[i].identity.fileSize, proxy.sourceModified == project.assets[i].identity.modificationDate {
        let key = ProxyPolicy.key(project.assets[i])
        project.assets[i].proxy?.sourceKey = key
      }
      // Old generated renders could retain nil alpha and an opaque playback proxy.
      // Heal only a positively identified online original; unresolved media keeps its metadata.
      if project.assets[i].status == .online, asset.alpha == nil,
        asset.generated != nil || asset.codec == "ap4h" || asset.codec == "ap4x",
        let alpha = AlphaDecode.probe(URL(fileURLWithPath: project.assets[i].path)) {
        project.assets[i].alpha = alpha
        project.assets[i].proxy = nil
      }
    }
    project = await SourceTimecodeReader.hydrate(project).0
    guard try ProjectDiskIdentity.read(package) == diskIdentity else { throw DocumentSafetyError.outsideChange }
    return OpenProject(project: project, confirmations: confirmations, diskIdentity: diskIdentity)
  }
  /// Resolve each pending asset once; an inaccessible replacement never aborts the other assets or project open.
  public static func resolveConfirmations(
    _ opened: OpenProject,
    decide: @Sendable (MediaConfirmation) async throws -> Bool
  ) async -> OpenProject {
    var result = opened
    for confirmation in opened.confirmations {
      do {
        try await confirm(
          confirmation, accepted: try await decide(confirmation), project: &result.project)
      } catch {
        if let i = result.project.assets.firstIndex(where: { $0.id == confirmation.assetID }) {
          result.project.assets[i].status = .offline
        }
        result.confirmationErrors[confirmation.assetID] = String(describing: error)
      }
    }
    result.confirmations = []
    return result
  }
  /// A caller presents confirmation once per open. Decline leaves media offline.
  public static func confirm(
    _ confirmation: MediaConfirmation, accepted: Bool, project: inout Project
  ) async throws {
    guard let i = project.assets.firstIndex(where: { $0.id == confirmation.assetID }) else {
      throw EditError.invalid("Unknown asset")
    }
    if accepted {
      do {
        let url = URL(fileURLWithPath: confirmation.candidatePath)
        guard await match(project.assets[i], at: url) > 0 else {
          throw EditError.invalid("Candidate changed after confirmation")
        }
        let old = project.assets[i]
        var replacement = try await MediaImporter.importAsset(at: url, readBuildMarks: false)
        guard replacement.identity.fileSize == old.identity.fileSize,
          replacement.duration == old.duration
        else { throw EditError.invalid("Candidate changed after confirmation") }
        replacement.buildMarks = try BuildMarksProbe.replacement(old: old, new: replacement)
        replacement.id = old.id
        replacement.role = old.role
        replacement.transcripts = old.transcripts
        replacement.generated = old.generated
        replacement.verifiedMedia = MediaVerification()
        var next = project
        next.assets[i] = replacement
        try BuildMarksProbe.validateReplacement(old: old, new: replacement, project: next)
        try next.validate()
        project = next
      } catch {
        project.assets[i].status = .offline
        throw error
      }
    } else {
      project.assets[i].status = .offline
    }
  }
  /// Returns true when the caller must ask "this file looks different — use it anyway?".
  public static func relink(
    _ id: UUID, to url: URL, project: inout Project, allowDifferent: Bool = false
  ) async throws -> Bool {
    guard let i = project.assets.firstIndex(where: { $0.id == id }) else {
      throw EditError.invalid("Unknown asset")
    }
    let replacement = try await MediaImporter.importAsset(at: url, readBuildMarks: false)
    let old = project.assets[i]
    let matches =
      URL(fileURLWithPath: old.path).lastPathComponent == url.lastPathComponent
      && old.identity.fileSize == replacement.identity.fileSize
      && old.duration == replacement.duration
    if !matches && !allowDifferent { return true }
    var updated = replacement
    updated.buildMarks = try BuildMarksProbe.replacement(old: old, new: replacement)
    updated.id = id
    updated.role = old.role
    var candidate = project
    candidate.assets[i] = updated
    try BuildMarksProbe.validateReplacement(old: old, new: updated, project: candidate)
    try candidate.validate()
    project = candidate
    return false
  }
}

/// Autosave error notification policy. Manual retries and successful autosaves reset the same gate.
public struct AutosaveReportGate: Sendable {
  private var reported = false
  public init() {}
  public mutating func failed() -> Bool {
    guard !reported else { return false }
    reported = true
    return true
  }
  public mutating func succeeded() { reported = false }
}

// WO-05 fix round 1 M2 (foreman grant 10/4: this one function and its memo, nothing else in this file).
extension MediaImporter {
  /// The picture size the renderer draws for `asset`, or nil while a still's file can't be read.
  /// Video sizes are stored upright at import (`preferredTransform` applied) and come back as stored.
  /// A still is stored at its raw pixel size, but `MetalFrameEngine` loads it with
  /// `.applyOrientationProperty`, so orientation tags 5 to 8 (a quarter turn, as on portrait phone
  /// photos) swap width and height. The tag is read from the image the renderer loads (the primary
  /// one) once per file version (the renderer's still-cache fields) and remembered; an unreadable
  /// file is not remembered, so it is read again once its drive is back.
  public static func displaySize(of asset: Asset) -> (width: Int, height: Int)? {
    guard asset.kind == .stillImage else { return (asset.width, asset.height) }
    let id = asset.identity
    let key = "\(asset.path)|\(id.fileSize)|\(id.modificationDate.timeIntervalSinceReferenceDate)|\(id.volumeUUIDString ?? "")|\(id.fileIdentifier ?? 0)"
    var turned = quarterTurnLock.withLock { quarterTurns[key] }
    if turned == nil {
      guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: asset.path) as CFURL, nil),
        CGImageSourceGetCount(source) > 0,
        let properties = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any]
      else { return nil }
      let tag = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
      turned = (5...8).contains(tag)
      quarterTurnLock.withLock { quarterTurns[key] = turned }
    }
    return turned == true ? (asset.height, asset.width) : (asset.width, asset.height)
  }
  private static let quarterTurnLock = NSLock()
  nonisolated(unsafe) private static var quarterTurns: [String: Bool] = [:]
}
