@preconcurrency import AVFoundation
import EditBetterCore

private final class AudioSkimMeter: @unchecked Sendable {
  private let lock = NSLock()
  private var text = "audioPlayed=0 audioUnderruns=0 audioP95ms=0"
  func set(_ value: String) { lock.withLock { text = value } }
  var report: String { lock.withLock { text } }
}
@MainActor final class AudioSkimmer {
  private let meter = AudioSkimMeter(), gate = CancellationGeneration()
  private var configuration: Task<Void, Never>?
  private lazy var worker = AudioSkimWorker(meter: meter, gate: gate)
  func configure(project: Project, media: ViewerMedia? = nil) {
    gate.cancel()
    let token = gate.token()
    let worker = worker
    configuration = Task { await worker.configure(project: project, media: media, token: token) }
  }
  private var sequence: UInt64 = 0
  func move(_ time: Time, now: Double) {
    sequence &+= 1
    let order = sequence
    let token = gate.token()
    let worker = worker
    let configuration = configuration
    Task { await configuration?.value; await worker.move(time, now: now, token: token, order: order) }
  }
  func stop() {
    gate.cancel()
    let token = gate.token()
    let worker = worker
    Task { await worker.stop(token: token) }
  }
  func resetStatistics() {
    let worker = worker
    Task { await worker.resetStatistics() }
  }
  var report: String { meter.report }
  /// Checks only (TWK-MUTED): the skim engine's real output volume.
  func outputVolumeForProof() async -> Float { let worker = worker; return await worker.outputVolume() }
  /// Hidden test runs only (EDITBETTER_TEST_SKIM): mutes the speakers and records what the skim engine puts out
  /// (after its own volume, before the speakers) as raw 48 kHz stereo float32.
  func captureForTest(to path: String) async { let worker = worker; await worker.captureForTest(to: path) }
}
private actor AudioSkimWorker {
  // 12/11: one continuous voice (SkimVoice) pulled by the sound card. Grains blend into each other instead of the old
  // stop / volume-to-zero / restart on every move, which broke the voice up (Astra: 210 short gaps in 7 s, FCP 8).
  private let engine = AVAudioEngine(), voice = SkimVoice()
  private let source: AVAudioSourceNode
  private var task: Task<Void, Never>?, reader: (any GrainReading)?, last: (Time, Double)?, lastReverse = false
  private var latest: (Time, Double, Int, Bool)?, generation: UInt64 = 0
  var played = 0, underruns = 0
  private var latencies: [Double] = []
  private let outputGate: CancellationGeneration, meter: AudioSkimMeter
  private var configuredToken: UInt64 = 0
  private var ready: Task<Void, Error>?
  init(meter: AudioSkimMeter, gate: CancellationGeneration) {
    self.meter = meter
    self.outputGate = gate
    let voice = voice
    let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    source = AVAudioSourceNode(format: format) { _, _, frameCount, list -> OSStatus in
      let buffers = UnsafeMutableAudioBufferListPointer(list)
      guard buffers.count >= 2, let l = buffers[0].mData?.assumingMemoryBound(to: Float.self),
        let r = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
      voice.render(left: l, right: r, frames: Int(frameCount))
      return noErr
    }
    engine.attach(source)
    if PlaybackSession.testsMuted { engine.mainMixerNode.outputVolume = 0 }   // tests play muted (ebcheck sets the flag)
    engine.connect(source, to: engine.mainMixerNode, format: format)
  }
  func outputVolume() -> Float { engine.mainMixerNode.outputVolume }
  func captureForTest(to path: String) {
    // Record the voice before the speakers, then silence the speakers.
    let capture = AVAudioMixerNode()
    let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)
    engine.attach(capture)
    engine.disconnectNodeOutput(source)
    engine.connect(source, to: capture, format: format)
    engine.connect(capture, to: engine.mainMixerNode, format: format)
    engine.mainMixerNode.outputVolume = 0
    FileManager.default.createFile(atPath: path, contents: nil)
    guard let file = FileHandle(forWritingAtPath: path) else { return }
    capture.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
      guard let data = buffer.floatChannelData else { return }
      let n = Int(buffer.frameLength)
      var out = [Float](repeating: 0, count: n * 2)
      for i in 0..<n { out[i * 2] = data[0][i]; out[i * 2 + 1] = data[1][i] }
      out.withUnsafeBytes { file.write(Data($0)) }
    }
    if !engine.isRunning { engine.prepare(); try? engine.start() }
  }
  func configure(project: Project, media: ViewerMedia? = nil, token: UInt64) {
    guard outputGate.isCurrent(token) else { return }
    resetOutput()
    configuredToken = token
    if !engine.isRunning, ready == nil {
      let engine = engine
      ready = Task.detached(priority: .userInitiated) {
        engine.prepare()
        try engine.start()
      }
    }
    if ProcessInfo.processInfo.environment["EDITBETTER_TEST_SKIM_TONE"] == "1" { reader = ToneGrains(); return }  // hidden test only
    reader = try? GrainReader(
      project: project, path: project.timelineHistory, media: media ?? ViewerMediaPolicy.decide(moving: true, proxyReady: project.assets.contains { ProxyPolicy.displayAsset($0, mode: .proxy).path != $0.path }, libraryConnected: LibraryAvailability.shared.available, override: ProcessInfo.processInfo.environment["EDITBETTER_VIEWER_MEDIA"]))
  }
  private var lastOrder: UInt64 = 0
  func move(_ time: Time, now: Double, token: UInt64, order: UInt64) {
    guard outputGate.isCurrent(token) else { return }
    // Pointer moves are separate tasks; a late one never drags the sound backward.
    guard order > lastOrder else { return }
    lastOrder = order
    if token != configuredToken {
      resetOutput()
      configuredToken = token
    }
    guard let reader else { return }
    let prior = last
    last = (time, now)
    // A pointer that hasn't moved stays quiet (Final Cut is silent while the pointer rests).
    if let prior, prior.0 == time { return }
    let reverse = prior.map { time < $0.0 } ?? lastReverse
    lastReverse = reverse
    let speed =
      prior.map { abs(time.cmTime.seconds - $0.0.cmTime.seconds) / max(0.001, now - $0.1) } ?? 0
    guard voice.wantsGrain(at: time.cmTime.seconds, reverse: reverse) else { return }
    latest = (time, now, AudioSkimCoverage.frames(speed: speed), reverse)
    guard task == nil else { return }
    let epoch = generation
    task = Task {
      defer {
        if generation == epoch { task = nil }
        meter.set(report)
      }
      while let request = latest {
        latest = nil
        do {
          // Backward skims read the stretch just before the pointer and play it in reverse, so the sound starts
          // at the pointer and runs the way the pointer moves.
          let seconds = request.0.cmTime.seconds
          let readAt = request.3 ? max(0, seconds - Double(request.2) / 48000) : seconds
          guard let at = try? Time(Int64((readAt * 48000).rounded()), 48000) else { continue }
          let grain = try await reader.read(at: at, frames: request.2, reverse: request.3)
          guard epoch == generation, !Task.isCancelled else { return }
          // Superseded audio never delays the picture or plays a stale grain.
          if ProcessInfo.processInfo.systemUptime - request.1 > 0.05 {
            underruns += 1
            continue
          }
          if let ready {
            try await ready.value
            self.ready = nil
          }
          guard epoch == generation, !Task.isCancelled, outputGate.isCurrent(token) else { return }
          let startTime = request.3 ? readAt + Double(grain.samples.count / 2) / 48000 : readAt
          voice.play(grain.samples, start: startTime, reverse: request.3)
          played += 1
          if latencies.count >= SkimStatistics.sampleLimit { latencies.removeFirst(SkimStatistics.sampleLimit / 4) }
          latencies.append((ProcessInfo.processInfo.systemUptime - request.1) * 1000)
        } catch is CancellationError { return } catch {
          underruns += 1
          FileHandle.standardError.write(Data("AUDIO SKIM grain failed: \(error)\n".utf8))
        }
      }
    }
  }
  func resetStatistics() {
    played = 0
    underruns = 0
    latencies = []
    meter.set(report)
  }
  var report: String {
    let sorted = latencies.sorted()
    let p95 =
      sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]
    return "audioPlayed=\(played) audioUnderruns=\(underruns) audioP95ms=\(p95)"
  }
  func stop(token: UInt64) {
    guard outputGate.isCurrent(token), token > configuredToken else { return }
    resetOutput()
    configuredToken = token
  }
  private func resetOutput() {
    generation &+= 1
    task?.cancel()
    task = nil
    latest = nil
    last = nil
    voice.stop()  // 5 ms fade, never a cut
  }
}

/// Hidden test only (EDITBETTER_TEST_SKIM_TONE=1): a steady 440 Hz tone in place of the timeline's sound, locked to
/// timeline time, so any hole or click the skim voice adds shows up plainly.
private struct ToneGrains: GrainReading {
  func read(at: Time, frames: Int, reverse: Bool) async throws -> AudioGrain {
    let first = CMTimeConvertScale(at.cmTime, timescale: 48000, method: .roundHalfAwayFromZero).value
    var samples = [Float](repeating: 0, count: frames * 2)
    for n in 0..<frames {
      let v = Float(0.3 * sin(2 * Double.pi * 440 * Double(first + Int64(n)) / 48000))
      samples[n * 2] = v; samples[n * 2 + 1] = v
    }
    return GrainBuilder.finish(samples, reverse: reverse)
  }
}
