@preconcurrency import AVFoundation
import Foundation
import ImageIO

public actor MediaCache {
  public let thumbnailService = ThumbnailService()
  private var waves: [String: [Int: PeakPyramid]] = [:],
    waveJobs: [String: Task<[Int: PeakPyramid]?, Never>] = [:]
  private var packageIDs: [String: UUID] = [:]
  private var waveIDs: [String: UUID] = [:]
  private var waveTokens: [String: UUID] = [:]
  private var jobCount: [String: Int] = [:]
  public init() {}
  public func cancelJobs() {
    for task in waveJobs.values { task.cancel() }
    waveJobs = [:]
    waveTokens = [:]
  }
  public var waveformJobsStarted: Int { jobCount.values.reduce(0, +) }
  public func preview(
    _ asset: Asset, package: URL, projectID: UUID? = nil, thumbnailCount: Int = 16,
    times: [Time]? = nil,
    tolerances: [Time: Time] = [:]
  )
    async -> MediaPreview
  {
    let readingMedia = MediaProtection.shared.pin([URL(fileURLWithPath: asset.path)])
    defer { readingMedia.release() }
    let identity =
      "v5-\(asset.id)-\(asset.identity.fileSize)-\(asset.identity.volumeUUIDString ?? "")-\(asset.identity.fileIdentifier ?? 0)-\(asset.identity.modificationDate.timeIntervalSinceReferenceDate)"
    let canonical = LibraryLocator.canonicalPath(package)
    let savedID =
      projectID ?? packageIDs[canonical]
      ?? (try? ProjectStore.decode(
        Data(contentsOf: package.appendingPathComponent("project.json"))
      ).id)
    let projectID = savedID ?? UUID()
    packageIDs[canonical] = projectID
    let ticket = try? LibraryAvailability.shared.ticket()
    let directory =
      LibraryLocator.shared.cache(project: projectID)?.appendingPathComponent(identity)
      ?? FileManager.default.temporaryDirectory.appendingPathComponent(
        "EditBetter-disabled-cache/" + identity)
    if let ticket {
      try? LibraryAvailability.shared.install(ticket) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      }
    }
    guard asset.status == .online, FileManager.default.fileExists(atPath: asset.path) else {
      return MediaPreview(duration: asset.duration)
    }
    let requested: [Time]
    if let times {
      requested = times
    } else {
      requested = (0..<max(1, asset.kind == .stillImage ? 1 : thumbnailCount)).compactMap {
        try? Time(
          CMTimeMultiplyByRatio(
            asset.duration.cmTime, multiplier: Int32($0), divisor: Int32(max(1, thumbnailCount))))
      }
    }
    var images: [CGImage] = []
    var positions: [Time] = []
    var imageIDs: [UUID] = []
    var preempted: Set<Time> = []
    if asset.kind != .audioOnly {
      let samplingRate = asset.frameRate ?? .ntsc
      let duration = max(.zero, asset.duration)
      let normalized = Array(
        Set(
          requested.compactMap { time -> Time? in
            if asset.kind == .stillImage { return .zero }
            let last = (try? duration - samplingRate.frame) ?? .zero
            return try? samplingRate.floor(min(max(.zero, time), max(.zero, last)))
          })
      ).sorted()
      for time in normalized {
        let key = "\(directory.path)/thumb-\(time.value)-\(time.timescale).png"
        let url = URL(fileURLWithPath: key)
        if Task.isCancelled { break }
        let tolerance = tolerances[time] ?? (try? samplingRate.frame) ?? .zero
        switch await thumbnailService.result(
          asset, at: time, tolerance: tolerance, path: url, identity: identity,
          storageTicket: ticket)
        {
        case .image(let cached):
          positions.append(time)
          images.append(cached.image)
          imageIDs.append(cached.id)
        case .preempted: preempted.insert(time)
        case .failed, .cancelled: break
        }

      }
    }
    var peaks: [Int: PeakPyramid] = [:]
    var waveID: UUID?
    if !asset.audioTracks.isEmpty {
      let key = directory.path
      if let cached = waves[key] {
        peaks = cached
      } else {
        let task: Task<[Int: PeakPyramid]?, Never>
        if let job = waveJobs[key] {
          task = job
        } else {
          jobCount[key, default: 0] += 1
          task = Task.detached(priority: .utility) {
            await Self.waveforms(
              asset, path: directory.appendingPathComponent("peaks-v7.f32"), ticket: ticket)
          }
          waveJobs[key] = task
          waveTokens[key] = UUID()
        }
        let token = waveTokens[key]
        if let complete = await task.value {
          peaks = complete
          waves[key] = complete
          if waveIDs[key] == nil { waveIDs[key] = UUID() }
        }
        if token == waveTokens[key] {
          waveJobs[key] = nil
          waveTokens[key] = nil
        }
        // Failed jobs remain retryable, never persist incomplete data.
      }
      waveID = waveIDs[key]
    }
    return MediaPreview(
      thumbnails: images, waveform: peaks.mapValues { $0.levels.first ?? [] },
      duration: asset.duration, thumbnailTimes: positions, peakLevels: peaks,
      waveformRevision: waveID, thumbnailIDs: imageIDs, preemptedTimes: preempted)
  }
  private static func waveforms(_ asset: Asset, path: URL, ticket: LibraryTicket?) async -> [Int:
    PeakPyramid]?
  {
    if let data = try? Data(contentsOf: path),
      let cached = try? WaveformFile.decode(data),
      Set(cached.keys) == Set(asset.audioTracks.filter { !$0.silent }.map(\.index))
    {
      return cached
    }
    do {
      if asset.audioTracks.allSatisfy({ $0.silent }) {
        if let ticket {
          try LibraryAvailability.shared.install(ticket) {
            try WaveformFile.encode([:]).write(to: path, options: .atomic)
          }
        }
        return [:]
      }
      let media = AVURLAsset(url: AACSourceTiming.url(URL(fileURLWithPath: asset.path)))
      let tracks = try await media.loadTracks(withMediaType: .audio)
      guard tracks.count == asset.audioTracks.count else {
        throw EditError.invalid("Waveform track count changed")
      }
      let reader = try AVAssetReader(asset: media)
      var outputs: [AVAssetReaderTrackOutput] = []
      for (trackIndex, track) in tracks.enumerated()
      where asset.audioTracks[trackIndex].silent == false {
        let format = try await track.load(.formatDescriptions).first
        let native =
          format.flatMap {
            CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mFormatID
          } == kAudioFormatLinearPCM
        let output = AVAssetReaderTrackOutput(
          track: track,
          outputSettings: native
            ? nil
            : [
              AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
              AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false,
              AVLinearPCMIsBigEndianKey: false,
            ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw EditError.invalid("Cannot decode waveform track") }
        reader.add(output)
        outputs.append(output)
      }
      guard reader.startReading() else { throw reader.error ?? RenderError.missingFrame }
      defer { reader.cancelReading() }
      let count = Int(
        (Int128(asset.duration.value) * 4800 + Int128(asset.duration.timescale) - 1)
          / Int128(asset.duration.timescale))
      var data = outputs.map { _ in [Float](repeating: 0, count: max(1, count)) }
      var minima = data
      var maxima = data
      var square = data
      var counts = data.map { [Int](repeating: 0, count: $0.count) }
      var finished = [Bool](repeating: false, count: outputs.count)
      while !finished.allSatisfy({ $0 }) {
        if Task.isCancelled { throw CancellationError() }
        if let ticket { try LibraryAvailability.shared.validate(ticket) }
        for n in outputs.indices where !finished[n] {
          guard let sample = outputs[n].copyNextSampleBuffer() else {
            finished[n] = true
            continue
          }
          if CMSampleBufferGetNumSamples(sample) == 0 { continue }
          guard let format = CMSampleBufferGetFormatDescription(sample),
            let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
          else { throw EditError.invalid("Missing waveform format") }
          let time = try Time(CMSampleBufferGetPresentationTimeStamp(sample))
          let base = Double(time.value) * 4800 / Double(time.timescale)
          let factor = 4800 / max(1, pcm.mSampleRate)
          try PCMFrames.read(sample) { value, frame, _ in
            let index = min(data[n].count - 1, max(0, Int(base + Double(frame) * factor)))
            data[n][index] = max(data[n][index], abs(value))
            minima[n][index] = min(minima[n][index], value)
            maxima[n][index] = max(maxima[n][index], value)
            square[n][index] += value * value
            counts[n][index] += 1
          }
        }
      }
      guard reader.status == .completed else { throw reader.error ?? RenderError.missingFrame }
      let result = Dictionary(
        uniqueKeysWithValues: data.enumerated().map { n, row in
          (
            asset.audioTracks.filter { !$0.silent }[n].index,
            PeakPyramid(
              samples: row, rate: 4800, minima: minima[n], maxima: maxima[n],
              rms: square[n].enumerated().map { i, power in
                sqrt(power / Float(max(1, counts[n][i])))
              })
          )
        })
      if let ticket {
        let encoded = try WaveformFile.encode(result)
        try LibraryAvailability.shared.install(ticket) {
          try encoded.write(to: path, options: .atomic)
        }
      }
      return result
    } catch {
      print("Waveform retryable: \(error)")
      return nil
    }
  }
}
