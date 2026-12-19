import Foundation

/// One utility worker serves the union of document, export and service leases.
public final class FaceAnalysisQueue: FaceDemandLeasing, @unchecked Sendable {
  public static let shared=FaceAnalysisQueue()
  private static let jobGate=DispatchSemaphore(value:1)
  private let lock=NSRecursiveLock()
  private let control=DispatchQueue(label:"EditBetter.face.analysis",qos:.utility)
  private var leases=[UUID:(FaceDemandConsumer,[FaceDemand])](),states=[FaceAnalysisKey:FaceAnalysisStatus]()
  private var notes=[FaceAnalysisKey:String](),progress=[FaceAnalysisKey:Double]()
  private var failed=Set<FaceAnalysisKey>(),failureSent=Set<FaceAnalysisKey>(),retried=[FaceFrameKey:Int]()
  private var priorities=[FaceMediaKey:(Time,UInt64)](),revision: UInt64=0
  // W6P2: revision bumps that only reorder the running teeth read's own file (its workers re-read the priority at every
  // pick), so they never drain its pool. Live playback re-prioritizes on every preview frame.
  private var reorderOnly: UInt64=0
  private var store: FaceCacheStore?,fixedStore=false,highGeneration: UInt64=0
  private var stopped=false
  private var task: Task<Void,Never>?,activeAnalyzer: FaceAnalyzer?,activeKey: FaceFrameKey?
  private var activeTrackedKey: FaceAnalysisKey?
  private var stageTimes=[FaceAnalysisKey:Double]()
  // SELFTEST HOOK: WO09L1B. Wall clocks report work on the real queue, never gate timing.
  public func secondsForChecks(_ key: FaceAnalysisKey) -> Double { lock.withLock { stageTimes[key] ?? 0 } }
  private var idleWaiters=[CheckedContinuation<Void,Never>]()
  private var libraryWaiters=[CheckedContinuation<Void,Never>]()
  private var watch: DispatchSourceTimer?,watchGeneration: UInt64=0,watchAvailable=false
  private var pending=[FaceAnalysisKey:FaceDataChange](),delivery: DispatchWorkItem?,lastDelivery=0.0
  @MainActor private var subscribers=[UUID:@MainActor ([FaceDataChange]) -> Void]()
  public init() {
    do { let cache=try FaceCacheStore.libraryStore();store=cache;FaceStoreRegistry.current=cache }
    catch { FaceStoreRegistry.current=nil;log("library not available; leases wait for recovery") }
  }
  // SELFTEST HOOK: WO09L1. Explicit test root, never a production fallback.
  public init(store: FaceCacheStore) { self.store=store;fixedStore=true;FaceStoreRegistry.current=store }
  public var activeLeaseCount: Int { lock.withLock { leases.count } }
  public var demandedKeys: Set<FaceAnalysisKey> { lock.withLock { Set(leases.values.flatMap { $0.1.map(\.key) }) } }
  public var activeReaderCountForChecks: Int { lock.withLock { activeAnalyzer == nil ? 0 : 1 } }
  public var idleForChecks: Bool { lock.withLock { task == nil } }
  public var libraryWatchForChecks: Bool { lock.withLock { watch != nil } }
  public func statusNote(key: FaceAnalysisKey) -> String? { lock.withLock { notes[key] } }
  public func lease(consumer: FaceDemandConsumer,demands: [FaceDemand]) -> FaceDemandLease {
    let id=UUID();lock.withLock { if !stopped {leases[id]=(consumer,demands);changed()} }
    return FaceDemandLease(id:id,replace:{ [weak self] demands in
      self?.lock.withLock { guard self?.leases[id] != nil else { return };self?.leases[id]=(consumer,demands);self?.changed() }
    },release:{ [weak self] in self?.lock.withLock {
      // SELFTEST HOOK: WO09L1 FA-C12. The wrong key-wide cancellation steals another consumer's lease.
      if FaceEngineFault.enabled("lease-cancel-all"),let own=self?.leases[id] {
        let keys=Set(own.1.map(\.key))
        for (other,value) in self?.leases ?? [:] where other != id && value.1.contains(where:{keys.contains($0.key)}) { self?.leases[other]=nil }
      }
      self?.leases[id]=nil;self?.changed()
    } })
  }
  private func changed() {
    revision &+= 1
    for key in demandedKeys { if failed.contains(key) { failed.remove(key);failureSent.remove(key);states[key] = .queued } }
    // Preserve completed inspector state for edits whose demanded coverage is already present.
    for demand in union() {
      let complete: Bool
      switch states[demand.key] { case .done?,.noneFound?:complete=true;default:complete=false }
      if complete,let store,!remaining(demand.ranges,covered:store.coverage(demand.key)).isEmpty {
        states[demand.key] = .running(progress[demand.key] ?? 0)
      }
    }
    if let key=activeKey,!union().contains(where:{Self.base($0.key) == key}) { activeAnalyzer?.cancel();task?.cancel() }
    if let tracked=activeTrackedKey,!demandedKeys.contains(tracked) {task?.cancel()}
    if leases.isEmpty { activeAnalyzer?.cancel();watch?.cancel();watch=nil }
    schedule()
  }
  /// Permanent process shutdown, never quit negotiation. Cancel without holding
  /// the queue lock while AVFoundation releases its reader's cancellation lock.
  public func stopForQuit() {
    let analyzer=lock.withLock {
      stopped=true;leases.removeAll();task?.cancel();watch?.cancel();watch=nil
      return activeAnalyzer
    }
    analyzer?.cancel()
  }
  private func schedule() {
    guard !stopped,task == nil,!leases.isEmpty else { return }
    let version=revision
    task=Task.detached(priority:.utility) { [weak self] in
      guard let self else { return }
      await Self.acquireJob();defer { Self.jobGate.signal() }
      await self.work()
      self.lock.withLock {
        self.task=nil;if self.revision != version { self.schedule() }
        if self.task == nil { let waiting=self.idleWaiters;self.idleWaiters=[];for continuation in waiting { continuation.resume() } }
      }
    }
  }
  // SELFTEST HOOK: WO09L1. Wait for decoder/pool ownership to end, without a polling loop.
  public func waitForIdleForChecks() async {
    await withCheckedContinuation { continuation in lock.withLock {
      if task == nil { continuation.resume() } else { idleWaiters.append(continuation) }
    } }
  }
  // SELFTEST HOOK: WO09L1 FA-C17. Observe the waiting state without timing guesses.
  public func waitForLibraryForChecks() async {
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in lock.withLock {
        if Task.isCancelled || demandedKeys.contains(where:{ if case .failed("library not available")?=states[$0] { return true };return false }) { continuation.resume() }
        else { libraryWaiters.append(continuation) }
      } }
    } onCancel: { self.lock.withLock { let waiting=self.libraryWaiters;self.libraryWaiters=[];for continuation in waiting { continuation.resume() } } }
  }
  private static func acquireJob() async {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos:.utility).async { jobGate.wait();continuation.resume() }
    }
  }
  public func prioritize(time: Time) { prioritize(media:nil,at:time) }
  public func prioritize(media: FaceMediaKey?,at: Time) {
    lock.withLock {
      revision &+= 1
      let keys=media.map { Set([$0]) } ?? Set(demandedKeys.map(\.media))
      for key in keys { priorities[key]=(at,revision) }
      // Keep a partly read teeth block for same-file clicks and viewer skims.
      // Another file must be able to take priority. Lease removal still cancels.
      switch activeTrackedKey {
      case .teeth(let k)? where (media == nil || media == k.media) && !FaceEngineFault.enabled("teeth-reprioritize"):
        // SELFTEST HOOK: W6P2-PLAY. teeth-same-file-yield restores the drain on every same-file click/preview frame.
        if keys == [k.media],!FaceEngineFault.enabled("teeth-same-file-yield") { reorderOnly &+= 1 }
      default: activeAnalyzer?.cancel()
      }
      schedule()
    }
  }
  // SELFTEST HOOK: WT-PRIORITY exercises the real priority/cancel path during a
  // bounded synthetic reader block, without loading neural models.
  @_spi(Checks) public func withActiveReaderForChecks(_ analyzer: FaceAnalyzer,key: FaceAnalysisKey,body: () throws -> Void) rethrows {
    lock.withLock { activeAnalyzer=analyzer;activeTrackedKey=key }
    defer { lock.withLock { activeAnalyzer=nil;activeTrackedKey=nil } }
    try body()
  }
  public func status(key: FaceAnalysisKey) -> FaceAnalysisStatus { lock.withLock { states[key] ?? .queued } }
  private static func base(_ key: FaceAnalysisKey) -> FaceFrameKey {
    switch key { case .frames(let k):k;case .target(let k):k.frames;case .hands(let k):k.frames;case .spot(let k):k.target.frames;case .teeth(let k):k.target.frames }
  }
  private func union() -> [FaceDemand] {
    var result=[FaceAnalysisKey:FaceDemand]()
    for demand in leases.values.flatMap({$0.1}) {
      if var prior=result[demand.key] { prior.ranges=FacePrerequisites.merged(prior.ranges+demand.ranges);prior.asset=prior.asset ?? demand.asset;prior.target=prior.target ?? demand.target;prior.spot=prior.spot ?? demand.spot;prior.teethEntry=prior.teethEntry ?? demand.teethEntry;result[demand.key]=prior }
      else { var copy=demand;copy.ranges=FacePrerequisites.merged(copy.ranges);result[demand.key]=copy }
    }
    return Array(result.values)
  }
  private func remaining(_ wanted: [FaceRange],covered: [FaceRange]) -> [FaceRange] {
    var result=wanted
    for c in covered { result=result.flatMap { r -> [FaceRange] in
      guard c.end > r.start,c.start < r.end else { return [r] }
      var parts=[FaceRange]();if c.start > r.start { parts.append(.init(start:r.start,end:c.start)) };if c.end < r.end { parts.append(.init(start:c.end,end:r.end)) };return parts
    } }
    return FacePrerequisites.merged(result)
  }
  private func refreshStore() throws -> FaceCacheStore {
    try lock.withLock {
      if fixedStore,let store { return store }
      let ticket=try LibraryAvailability.shared.ticket()
      if let store,store.ticket == ticket || FaceEngineFault.enabled("library-bound") { return store }
      highGeneration=max(highGeneration,store?.faceDataGeneration ?? 0)
      let changed=store != nil
      store=nil;FaceStoreRegistry.current=nil
      let next=try FaceCacheStore.libraryStore(minimumGeneration:highGeneration)
      store=next;FaceStoreRegistry.current=next
      failed=[];failureSent=[];retried=[:]
      for key in demandedKeys { states[key] = .queued;progress[key]=0;if changed { notes[key]="re-queued on the new library" } }
      if changed { log("re-queued on the new library") }
      watch?.cancel();watch=nil
      return next
    }
  }
  /// The library was chosen, restored or reconnected (Workspace): install its store now. The shared queue is made before
  /// the library is chosen, so until its worker first ran the registry stayed empty and the first face command after
  /// launch read "not covered" until its 20 s timeout ("still reading the faces", FACESTORE-FIX).
  public func adoptLibrary() {
    // SELFTEST HOOK: FACESTORE-FIX FS-C1 fail-first: the old behaviour (the store waits for the worker's first run).
    if ProcessInfo.processInfo.environment["EB_FACESTORE_FAULT"] == "deferred" { return }
    lock.withLock { if (try? refreshStore()) != nil { schedule() } }
  }
  private func waitForLibrary() {
    lock.withLock {
      highGeneration=max(highGeneration,store?.faceDataGeneration ?? 0);store=nil;FaceStoreRegistry.current=nil
      for key in demandedKeys { states[key] = .failed("library not available") }
      let waiting=libraryWaiters;libraryWaiters=[];for continuation in waiting { continuation.resume() }
      if FaceEngineFault.enabled("library-watch") { return }
      guard watch == nil,!leases.isEmpty else { return }
      watchGeneration=LibraryAvailability.shared.generation;watchAvailable=LibraryAvailability.shared.available
      let timer=DispatchSource.makeTimerSource(queue:control);timer.schedule(deadline:.now()+1,repeating:1)
      timer.setEventHandler { [weak self] in
        guard let self else { return }
        _=LibraryAvailability.shared.recheck()
        self.lock.withLock {
          let generation=LibraryAvailability.shared.generation,available=LibraryAvailability.shared.available
          if generation != self.watchGeneration || available != self.watchAvailable {
            self.watchGeneration=generation;self.watchAvailable=available;self.revision &+= 1;self.schedule()
          }
        }
      }
      watch=timer;timer.resume()
    }
  }
  private func publish(_ changes: [FaceDataChange]) {
    lock.withLock {
      for change in changes {
        if var old=pending[change.key] { old.generation=max(old.generation,change.generation);old.sourceRanges+=change.sourceRanges;old.failure=change.failure ?? old.failure;pending[change.key]=old }
        else { pending[change.key]=change }
      }
      guard delivery == nil,!pending.isEmpty else { return }
      let delay=max(0,0.25-(ProcessInfo.processInfo.systemUptime-lastDelivery))
      let item=DispatchWorkItem { [weak self] in
        guard let self else { return }
        // SELFTEST HOOK: WO09L1 FA-C16. The old enqueue-time drain bursts after a blocked main actor.
        let early=FaceEngineFault.enabled("event-burst") ? self.takeDelivery() : nil
        Task { @MainActor [weak self] in
          guard let self else { return }
          // Keep merging while the actor is busy; the interval starts at actual delivery.
          let batch=early ?? self.takeDelivery()
          for callback in self.subscribers.values { callback(batch) }
        }
      }
      delivery=item;control.asyncAfter(deadline:.now()+delay,execute:item)
    }
  }
  private func takeDelivery() -> [FaceDataChange] {
    lock.withLock {
      delivery=nil;lastDelivery=ProcessInfo.processInfo.systemUptime
      let values=Array(pending.values).sorted { FaceCanonical.digest($0.key) < FaceCanonical.digest($1.key) }
      pending=[:];return values
    }
  }
  private func fail(_ demands: [FaceDemand],reason: String) {
    let changes=lock.withLock { () -> [FaceDataChange] in
      demands.compactMap { demand in
        failed.insert(demand.key);states[demand.key] = .failed(reason)
        guard failureSent.insert(demand.key).inserted else { return nil }
        let terminalTeeth: Bool;if case .teeth=demand.key {terminalTeeth=true} else {terminalTeeth=false}
        return .init(generation:store?.faceDataGeneration ?? highGeneration,key:demand.key,sourceRanges:terminalTeeth ? demand.ranges.map {$0.start...$0.end} : [],failure:terminalTeeth ? nil : reason)
      }
    }
    log(reason);publish(changes)
  }
  /// W6 progress (Chris: "Reading teeth… N %" through the whole selected clip): the share of `range` (source time) that
  /// teeth reading has DURABLY covered for the teeth keys now demanded on these frames (the click's key while its row is
  /// pending, the row's key after it lands). Actual landed coverage only, never elapsed time; nil when no teeth reading is
  /// demanded on these frames. A terminal teeth failure reports nil too (the failure line owns the status).
  public func teethCoverage(frames: FaceFrameKey,range: FaceRange) -> Double? {
    let range=FaceRange(start:max(.zero,range.start),end:min(frames.media.duration,range.end))
    let (keys,cache)=lock.withLock { (demandedKeys.filter { if case .teeth(let k)=$0 { return k.target.frames == frames };return false },store) }
    guard !keys.isEmpty,let cache,range.end > range.start else { return nil }
    let snapshot=cache.snapshot(keys:Set(keys)),total=MotionTime.seconds(range.end,minus:range.start)
    let fractions=keys.compactMap { key -> Double? in
      guard snapshot.teethFailures[key] == nil else { return nil }
      let gaps=remaining([range],covered:cache.coverage(key))
      return max(0,1-gaps.reduce(0.0) { $0+MotionTime.seconds($1.end,minus:$1.start) }/total)
    }
    return fractions.max()
  }
  private func updateProgress(_ demand: FaceDemand,store: FaceCacheStore) {
    restoreTeethReaderNote(demand.key,store:store)
    let gaps=remaining(demand.ranges,covered:store.coverage(demand.key))
    let all=demand.ranges.reduce(0.0) { $0+MotionTime.seconds($1.end)-MotionTime.seconds($1.start) }
    let missing=gaps.reduce(0.0) { $0+MotionTime.seconds($1.end)-MotionTime.seconds($1.start) }
    lock.withLock {
      if gaps.isEmpty {
        states[demand.key] = .done;progress[demand.key]=1
        // SELFTEST HOOK: WO09L1 FA-C16. Re-emit final ranges despite no durable transition.
        if FaceEngineFault.enabled("event-replay") { publish([.init(generation:store.faceDataGeneration,key:demand.key,sourceRanges:demand.ranges.map {$0.start...$0.end})]) }
      }
      else { let value=max(progress[demand.key] ?? 0,all > 0 ? 1-missing/all : 0);progress[demand.key]=value;states[demand.key] = .running(value) }
    }
  }
  // TI1027-C: a version-4 fallback remains visible after reopening/resuming.
  // One entry per read key; progress events never append duplicate sentences.
  private func restoreTeethReaderNote(_ key: FaceAnalysisKey,store: FaceCacheStore) {
    if case .teeth(let layers)=key,layers.isFinalCutLayers {
      if store.finalCutLayersHaveFailure(layers) {FinalCutAutoMask.failed(media:layers.media)}
      return
    }
    guard case .teeth(let k)=key,!k.isFinalCut,!k.isFinalCutLayers,lock.withLock({notes[key] != FinalCutTeethModel.fallbackNote}) else {return}
    let rows=store.snapshot(keys:[key]).teeth[key] ?? [:]
    guard rows.values.contains(where:{$0.readerVersion == "4"}) else {return}
    // SELFTEST HOOK: TI-FCP-FALLBACK must catch a completed but silent fallback.
    if ProcessInfo.processInfo.processName == "ebcheck",ProcessInfo.processInfo.environment["EB_FAULT_FCP_SILENT"] == "1" {return}
    lock.withLock {notes[key]=FinalCutTeethModel.fallbackNote}
  }
  private func work() async {
    while !Task.isCancelled {
      let demands=lock.withLock { union().filter { !failed.contains($0.key) } }
      guard !demands.isEmpty else { return }
      let cache: FaceCacheStore
      do { cache=try refreshStore() } catch { waitForLibrary();return }
      let groups=Dictionary(grouping:demands,by:{Self.base($0.key)})
      // Reopening a durable clip must refresh the viewer even when there is no new analysis work.
      publish(demands.compactMap { cache.prepare($0.key) })
      let ordered=groups.keys.sorted { a,b in
        let ap=lock.withLock { priorities[a.media]?.1 ?? 0 },bp=lock.withLock { priorities[b.media]?.1 ?? 0 }
        return ap == bp ? a.digest < b.digest : ap > bp
      }
      var selected: (FaceFrameKey,[FaceDemand])?
      for key in ordered {
        let group=groups[key]!
        let unfinished=group.contains { demand in
          return !remaining(demand.ranges,covered:cache.coverage(demand.key)).isEmpty
        }
        if unfinished { selected=(key,group);break }
        for demand in group { updateProgress(demand,store:cache) }
      }
      guard let (key,group)=selected else { return }
      guard let asset=group.compactMap(\.asset).first else { fail(group,reason:"the clip has no readable original media");continue }
      do {
        var analyzer=try await FaceAnalyzer(asset:asset,key:key)
        lock.withLock { activeAnalyzer=analyzer;activeKey=key }
        defer { lock.withLock { activeAnalyzer=nil;activeKey=nil } }
        let times=try analyzer.frameTimes()
        let group=try expandBlemishSupport(group,times:times,asset:asset)
        // Reader cancellation and scheduling share the same support calculation. Refresh only
        // when leases change, rather than rebuilding the support ranges on every decoded frame.
        var wantedRevision: UInt64?,wantedRanges=[FaceRange]()
        let rawDemand=FaceDemand(key:.frames(key),ranges:FacePrerequisites.merged(group.filter { if case .frames=$0.key { return true };return false }.flatMap(\.ranges)),asset:asset)
        var gaps=remaining(rawDemand.ranges,covered:cache.coverage(.frames(key)))
        let jump=lock.withLock { priorities[key.media]?.0 }
        if let jump,!FaceEngineFault.enabled("scheduler-jump") {
          let after=gaps.flatMap { r -> [FaceRange] in if r.end <= jump { return [] };return [.init(start:max(r.start,jump),end:r.end)] }
          let before=gaps.flatMap { r -> [FaceRange] in if r.start >= jump { return [] };return [.init(start:r.start,end:min(r.end,jump))] }
          gaps=after+before
        }
        for range in gaps {
          let beforeGeneration=cache.faceDataGeneration
          var chunk=[FaceAnalyzedFrame]()
          func flush() throws {
            guard !chunk.isEmpty else { return }
            let changes=try cache.writeRaw(chunk,key:key);chunk=[];publish(changes);updateProgress(rawDemand,store:cache)
          }
          do {
            try analyzer.read(range:range) { frame in
              if let ticket=cache.ticket,!FaceEngineFault.enabled("library-bound") { try LibraryAvailability.shared.validate(ticket) }
              let wanted=try lock.withLock {
                if wantedRevision != revision {
                  let live=union().filter { Self.base($0.key) == key }
                  // SELFTEST HOOK: WO09L1B. Restore the cold-trim cancellation loop.
                  let expanded=try BlemishTracker.fault("wanted-unexpanded") ? live : expandBlemishSupport(live,times:times,asset:asset)
                  wantedRanges=FacePrerequisites.merged(expanded.flatMap(\.ranges));wantedRevision=revision
                }
                return wantedRanges.contains {$0.contains(frame.time)}
              }
              guard wanted else { analyzer.cancel();throw FaceReadError.cancelled }
              chunk.append(frame);if chunk.count == 300 { try flush() }
            }
            try flush()
            guard cache.faceDataGeneration > beforeGeneration else { throw FaceReadError.unreadable }
          } catch { try flush();throw error }
        }
        let raw=cache.rawFrames(key)
        let rawDurations=Dictionary(uniqueKeysWithValues:raw.map {($0.time,$0.duration)})
        for demand in group {
          guard case .target(let targetKey)=demand.key,let target=demand.target else { continue }
          var prints=cache.targetBlocks(targetKey).flatMap(\.seedPrints)
          if target.media == .of(asset) {
            for seed in target.seeds where !prints.contains(where:{$0.seed == seed}) {
              if FaceEngineFault.enabled("seed-sampled") {
                if let face=raw.first(where:{$0.time == seed.time})?.faces.max(by:{FaceIdentity.iou($0.frame.box,seed.box) < FaceIdentity.iou($1.frame.box,seed.box)}),let print=face.print { prints.append(.init(seed:seed,vector:print)) }
              } else {
                let frame=try analyzer.singleFrame(at:seed.time,forcePrint:true)
                if let face=frame.faces.max(by:{FaceIdentity.iou($0.frame.box,seed.box) < FaceIdentity.iou($1.frame.box,seed.box)}),FaceIdentity.iou(face.frame.box,seed.box) >= 0.5,let print=face.print { prints.append(.init(seed:seed,vector:print)) }
              }
            }
          }
          let identity=FaceIdentity.resolve(raw,target:target,media:.of(asset),seedPrints:prints)
          let wanted=Set(BlemishTracker.ownedFrames(ranges:demand.ranges,times:times,duration:asset.duration).map {$0/300})
          let fps=Double(asset.frameRate?.numerator ?? 30)/Double(asset.frameRate?.denominator ?? 1)
          let frameCount=analyzer.sourceTimes.isEmpty ? Int(ceil(MotionTime.seconds(asset.duration)*fps)) : analyzer.sourceTimes.count
          let indices=Set(raw.map(\.index))
          for ordinal in wanted.sorted() {
            if let ticket=cache.ticket { try LibraryAvailability.shared.validate(ticket) }
            let first=ordinal*300,end=min(first+300,frameCount)
            let rows=try FaceSmoothing.block(ordinal,frames:raw,identity:identity,fps:fps,sweepStart:raw.first?.index ?? 0)
            guard rows.map(\.index) == Array(first..<end) else { continue }
            let before=max(0,first-60),after=min(end+60,frameCount)
            guard FaceEngineFault.enabled("smoothing-margin") || indices.isSuperset(of:Set(before..<after)) else { continue }
            // SELFTEST HOOK: WO09L1 FA-C13. Hold the write outside its lock until the premature callback recaptures.
            if FaceEngineFault.enabled("emit-before-durable"),let first=rows.first,let last=rows.last {
              publish([.init(generation:cache.faceDataGeneration+1,key:demand.key,sourceRanges:[first.time...last.time])])
              FaceCacheStore.beforeDurableForChecks?()
            }
            if var change=try cache.writeTarget(.init(records:rows,seedPrints:prints),key:targetKey,ordinal:ordinal) {
              // SELFTEST HOOK: WO09L1 FA-C15. Wrongly include the frozen smoothing margins in invalidation.
              if FaceEngineFault.enabled("event-margin"),let first=rows.first,let last=rows.last {
                let margin=try Time(Int64(60*(asset.frameRate?.denominator ?? 1)),asset.frameRate?.numerator ?? 30)
                change.sourceRanges=[max(.zero,try first.time-margin)...(try last.time+margin)]
              }
              publish([change])
            }
          }
          updateProgress(demand,store:cache)
        }
        // W6 (foreman ruling 10/23 4:10 AM, DIAG-L5BPAR Q2): hands and blemish tracking run BEFORE the long teeth stage, so a
        // blemish added during a teeth read is tracked at the next durable teeth block (the teeth stage yields on the lease
        // change and the next pass runs this order again). SELFTEST HOOK: EB_FAULT_W6_ORDER=teeth-first restores the old order.
        let teethFirst=ProcessInfo.processInfo.processName == "ebcheck" && ProcessInfo.processInfo.environment["EB_FAULT_W6_ORDER"] == "teeth-first"
        func teethStage() async throws {
        // A layer read also lands the matching teeth. Run it first so a clip using both
        // never pays for a separate tooth-only prediction of the same frames.
        let teethDemands=group.filter {if case .teeth=$0.key {return true};return false}
        for demand in teethDemands.sorted(by:{ a,b in
          guard case .teeth(let lhs)=a.key,case .teeth(let rhs)=b.key else {return false}
          return lhs.isFinalCutLayers && !rhs.isFinalCutLayers
        }) {
          guard case .teeth(let teethKey)=demand.key else { continue }
          guard !remaining(demand.ranges,covered:cache.coverage(demand.key)).isEmpty else { updateProgress(demand,store:cache);continue }
          let began=ProcessInfo.processInfo.systemUptime
          defer { lock.withLock { activeTrackedKey=nil;stageTimes[demand.key,default:0]+=ProcessInfo.processInfo.systemUptime-began } }
          do {
            // Teeth need only the lazy crop reader. Release the Vision/L2
            // reader state before this long model stage starts.
            analyzer=try await FaceAnalyzer(asset:asset,key:key)
            try Task.checkCancellation()
            lock.withLock { activeAnalyzer=analyzer }
            lock.withLock { activeTrackedKey=demand.key;states[demand.key] = .running(progress[demand.key] ?? 0) }
            // W6: the requested block goes first (the queue's same-media priority, re-read at each block boundary), and
            // the stage hands control back between durable blocks once priorities or demands changed since it began.
            // A same-file click or preview frame only reorders (picked up at the next free worker); anything else yields.
            let began=lock.withLock { revision &- reorderOnly }
            let yielded=try TeethTracker.analyze(key:teethKey,demand:demand,store:cache,analyzer:analyzer,
              priority:{ self.lock.withLock { self.priorities[teethKey.media]?.0 } },
              shouldYield:{ self.lock.withLock { self.revision &- self.reorderOnly != began } }) { change in
              publish([change])
              if !change.sourceRanges.isEmpty { updateProgress(demand,store:cache) }
            }
            if yielded { updateProgress(demand,store:cache);continue }
            guard remaining(demand.ranges,covered:cache.coverage(demand.key)).isEmpty else { throw TeethReadError.unreadableBlock("incomplete landing") }
            updateProgress(demand,store:cache)
          } catch {
            if error is CancellationError || error is LibraryError || Task.isCancelled { throw error }
            if let reading=error as? FaceReadError,case .cancelled=reading { throw error }
            if let ticket=cache.ticket {try LibraryAvailability.shared.validate(ticket)}
            let reason=(error as? TeethReadError)?.description ?? TeethReadError.unreadableBlock(String(describing:error)).description
            cache.failTeeth(teethKey,reason:reason)
            fail([demand],reason:reason)
          }
        }
        }
        if teethFirst { try await teethStage() }
        for demand in group {
          guard case .hands(let handKey)=demand.key else { continue }
          let began=ProcessInfo.processInfo.systemUptime
          defer { lock.withLock { stageTimes[demand.key,default:0]+=ProcessInfo.processInfo.systemUptime-began } }
          lock.withLock { states[demand.key] = .running(progress[demand.key] ?? 0) }
          do {
            var chunk=[HandFrame]()
            func flushHands() throws {
              guard !chunk.isEmpty else { return }
              let duration=try asset.frameRate?.frame ?? Time(1,30)
              let changes=try cache.writeHands(chunk,key:handKey,frameDuration:duration,durations:rawDurations);chunk=[];publish(changes);updateProgress(demand,store:cache)
            }
            for range in remaining(demand.ranges,covered:cache.coverage(demand.key)) {
              do { try analyzer.readHands(range:range) { frame in
                if let ticket=cache.ticket { try LibraryAvailability.shared.validate(ticket) }
                chunk.append(frame);if chunk.count == 300 { try flushHands() }
              };try flushHands()
                guard remaining([range],covered:cache.coverage(demand.key)).isEmpty else { throw EditError.invalid("analysis_incomplete: hand reader did not cover its requested range") }
              } catch { try flushHands();throw error }
            }
            updateProgress(demand,store:cache)
          } catch {
            if Task.isCancelled || error is LibraryError { throw error }
            if !BlemishTracker.fault("hands-reprioritize-fails"),let reading=error as? FaceReadError,case .cancelled=reading { throw error }
            // SELFTEST HOOK: WO09L1B. One bad hand input must not disable unrelated clips.
            fail(BlemishTracker.fault("failure-all") ? lock.withLock {union()} : [demand],reason:String(describing:error))
          }
        }
        for demand in group {
          guard case .spot(let spotKey)=demand.key,let spot=demand.spot else { continue }
          guard !remaining(demand.ranges,covered:cache.coverage(demand.key)).isEmpty else { updateProgress(demand,store:cache);continue }
          do {
            let began=ProcessInfo.processInfo.systemUptime
            lock.withLock { activeTrackedKey = .spot(spotKey);states[demand.key] = .running(progress[demand.key] ?? 0) }
            defer { lock.withLock { activeTrackedKey=nil;stageTimes[demand.key,default:0]+=ProcessInfo.processInfo.systemUptime-began } }
            _=try await BlemishTracker.$landingForQueue.withValue({ [weak self] change in
              self?.publish([change]);self?.updateProgress(demand,store:cache)
            }) {
              try await BlemishTracker.$scope.withValue((demand,cache)) { try await BlemishTracker.track(key:spotKey,spot:spot,ranges:demand.ranges) }
            }
            if !Task.isCancelled,!remaining(demand.ranges,covered:cache.coverage(demand.key)).isEmpty {
              // SELFTEST HOOK: WO09L1B. Restore the old re-pick loop, with the existing
              // cold-fault throttle so the check reaches its own assertion safely.
              if BlemishTracker.fault("spot-no-progress-loop") { try? await Task.sleep(for:.seconds(10)) }
              else { fail([demand],reason:"analysis_incomplete: blemish tracker did not cover its requested range");continue }
            }
            updateProgress(demand,store:cache)
          } catch { if Task.isCancelled || error is LibraryError { throw error };fail([demand],reason:String(describing:error)) }
        }
        if !teethFirst { try await teethStage() }
        if raw.allSatisfy({$0.faces.isEmpty}) { lock.withLock { for demand in group { if case .done?=states[demand.key] { states[demand.key] = .noneFound } } } }
        try cache.prune(holding:lock.withLock { demandedKeys })
        let unfinished=group.filter { demand in if case .target=demand.key { return !remaining(demand.ranges,covered:cache.coverage(demand.key)).isEmpty };return false }
        if !unfinished.isEmpty { fail(unfinished,reason:"the face reference could not be confirmed") }
      } catch {
        // A replaced lease cancels this worker, not the other consumers of its inputs.
        if !BlemishTracker.fault("cancel-shared-frames"),(error is CancellationError || Task.isCancelled) { continue }
        if let library=error as? LibraryError {
          switch library { case .changed,.unavailable:
            // FACESTORE-FIX (Sol read): a store adoptLibrary already installed for the new library stays; only this work's store goes.
            lock.withLock { highGeneration=max(highGeneration,cache.faceDataGeneration);if store === cache { store=nil;FaceStoreRegistry.current=nil };for key in demandedKeys { states[key] = .queued;notes[key]="re-queued on the new library" } };continue
          default:break }
        }
        if let reading=error as? FaceReadError {
          if case .cancelled=reading {
            // The old-loop fault must reach its own deadline, not exhaust GPU shader variants
            // by constructing analyzers without progress. Keep cancellation/retry behavior.
            if BlemishTracker.fault("wanted-unexpanded"),!Task.isCancelled {
              print("BL-C9 wanted-unexpanded cancelled/re-picked support gap; retry throttled10s until lease deadline")
              try? await Task.sleep(for:.seconds(10))
            }
            continue
          }
          if case .offline=reading { fail(group,reason:reading.description);continue }
          // Lean fix 11/29: three reopen attempts (was one) before a reader error fails the clip; Vision frame errors
          // no longer reach here (FaceAnalyzer keeps such a frame as "no face").
          if lock.withLock({ retried[key,default:0]+=1;return retried[key]! <= 3 }) { log("reader failure: reopen uncovered range; \(reading.description)");continue }
          fail(group,reason:reading.description)
        } else { fail(group,reason:"its face data could not be saved") }
      }
    }
  }
  /// Expand input layers only. L4's requested output ranges retain the document recipe.
  /// Real presentation timestamps, rather than nominal-rate guesses, define the margin.
  private func expandBlemishSupport(_ demands: [FaceDemand],times: [Time],asset: Asset) throws -> [FaceDemand] {
    var result=demands
    for demand in demands {
      guard case .spot(let spotKey)=demand.key,let spot=demand.spot else { continue }
      let ranges=BlemishTracker.prerequisiteRanges(spot:spot,ranges:demand.ranges,times:times,duration:asset.duration)
      if BlemishTracker.handCheck { result.append(.init(key:.hands(.init(frames:spotKey.target.frames)),ranges:ranges,asset:asset)) }
      result.append(.init(key:.target(spotKey.target),ranges:ranges,asset:asset,target:demand.target))
      var raw=[FaceRange]()
      for range in ranges {
        let lo=BlemishTracker.index(range.start,times:times),hi=BlemishTracker.index(range.end,times:times)
        let first=max(0,lo/300*300-60),end=min(times.count,(hi/300+1)*300+60)
        if first < times.count { raw.append(.init(start:times[first],end:end < times.count ? times[end] : asset.duration)) }
      }
      result.append(.init(key:.frames(spotKey.target.frames),ranges:raw,asset:asset))
    }
    for demand in demands {
      // The normal FCP route reads the picture itself: no face frames or target behind it.
      guard case .teeth(let key)=demand.key,!key.isFinalCut,!key.isFinalCutLayers else { continue }
      result.append(.init(key:.target(key.target),ranges:demand.ranges,asset:asset,target:demand.target))
      var raw=[FaceRange]()
      for range in demand.ranges {
        let lo=BlemishTracker.index(range.start,times:times),hi=BlemishTracker.index(range.end,times:times)
        let first=max(0,lo/300*300-60),end=min(times.count,(hi/300+1)*300+60)
        if first < times.count { raw.append(.init(start:times[first],end:end < times.count ? times[end] : asset.duration)) }
      }
      result.append(.init(key:.frames(key.target.frames),ranges:raw,asset:asset))
    }
    return Dictionary(grouping:result,by:\.key).map { key,values in
      .init(key:key,ranges:FacePrerequisites.merged(values.flatMap(\.ranges)),asset:values.compactMap(\.asset).first,target:values.compactMap(\.target).first,spot:values.compactMap(\.spot).first,teethEntry:values.compactMap(\.teethEntry).first)
    }
  }
  private func log(_ text: String) { FileHandle.standardError.write(Data("Face reading: \(text)\n".utf8)) }
  private let landingQueue=DispatchQueue(label:"EditBetter.teeth.requested",qos:.userInitiated)
  /// Normal FCP route: a frame the viewer or export computed on demand lands durably (its own file, first landing
  /// wins) and publishes like a read-ahead chunk. Only demanded keys persist; a live-preview key stays in memory.
  public func landFinalCutLayers(_ record: FinalCutLayerRecord,key: FaceTeethKey) {
    landingQueue.async { [self] in
      let needed=demandedKeys.contains(.teeth(key))
      guard needed,let cache=try? refreshStore() else {return}
      do {
        if let change=try cache.writeFinalCutLayers([record],key:key) {publish([change])}
      } catch {log("requested Auto Mask frame not saved: \(error)")}
    }
  }
  public func landFinalCutTeeth(_ record: TeethRecord,key: FaceTeethKey) {
    landingQueue.async { [self] in
      guard demandedKeys.contains(.teeth(key)),let cache=try? refreshStore() else { return }
      do {
        if let change=try cache.writeFinalCutTeeth([record],key:key) {
          publish([change])
          for demand in lock.withLock({ union().filter { $0.key == .teeth(key) } }) { updateProgress(demand,store:cache) }
        }
      } catch { log("requested teeth frame not saved: \(error)") }
    }
  }
}
extension FaceAnalysisQueue: FaceDataChangeSource {
  @MainActor public func subscribe(_ f: @escaping @MainActor ([FaceDataChange]) -> Void) -> UUID { let id=UUID();subscribers[id]=f;return id }
  @MainActor public func unsubscribe(_ id: UUID) { subscribers[id]=nil }
  @MainActor public var subscriberCount: Int { subscribers.count }
}
