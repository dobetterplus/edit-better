import Foundation

/// Service measurement waits on the existing store and queue; notifications only
/// wake the reader. Coverage of the requested target/range is the final truth.
internal enum FaceCoverage {
  @MainActor static func await(target: FaceTarget,itemID: UUID,range: Range<Time>,
    measurementProject: Project,store: FaceStore?,leasing: FaceDemandLeasing,
    changes: FaceDataChangeSource,timeout: Duration,
    isCancelled: @Sendable () -> Bool) async throws -> FaceResources {
    try Task.checkCancellation()
    if isCancelled() { throw CancellationError() }
    let item=FacePrerequisites.items(measurementProject).first { $0.id == itemID }
    guard range.upperBound > range.lowerBound,let item,
      let base=FacePrerequisites.frameKey(item:item,project:measurementProject),base.media == target.media else {
      throw TeethLookPlanner.incomplete
    }
    let targetKey=FaceTargetKey(frames:base,target:target)
    var scoped=item
    if case .asset(var clip)=scoped.content {
      clip.sourceIn=range.lowerBound;if !RetimeFault.on("EB_FAULT_SCOPED_KEEPS_MAP") { clip.retime=nil };scoped.content = .asset(clip)
      scoped.duration=try range.upperBound-range.lowerBound
    }
    let demands=FacePrerequisites.ranges(for:scoped,project:measurementProject)
    // Chris 12/12 (Match Color always refused "still reading the faces" on a clip with Whiten Teeth): wait for the face
    // track only when this clip actually asks for one. Whiten Teeth on Final Cut's model asks for the teeth reading
    // alone, so nothing ever reads its face track and waiting for it could never end.
    let trackKey=FaceAnalysisKey.target(targetKey)
    let keys=Set((demands.contains { $0.key == trackKey } ? [trackKey] : [])+demands.compactMap { demand -> FaceAnalysisKey? in
      if case .teeth(let key)=demand.key,key.target == targetKey {return demand.key}
      return nil
    })
    func covered() -> Bool {
      guard let store else { return false }
      let snapshot=store.snapshot(keys:keys)
      return keys.allSatisfy { key in
        if case .teeth=key,snapshot.teethFailures[key] != nil {return true}
        var cursor=range.lowerBound
        for part in FacePrerequisites.merged(snapshot.coverage[key] ?? []) {
          if part.start > cursor { break }
          if part.end > cursor { cursor=part.end }
          if cursor >= range.upperBound { return true }
        }
        return false
      }
    }
    if covered() { return FaceResources.capture(measurementProject,store:store) }
    let (events,continuation)=AsyncStream<FaceDataChange?>.makeStream()
    let subscription=changes.subscribe { landed in
      for change in landed where keys.contains(change.key) || change.key == .frames(base) { continuation.yield(change) }
    }
    defer { changes.unsubscribe(subscription);continuation.finish() }
    let lease=leasing.lease(consumer:.service,demands:demands)
    defer { lease.release() }
    leasing.prioritize(media:target.media,at:range.lowerBound)
    // Subscribe before requesting work, then recapture: a synchronous landing
    // between those steps cannot be missed.
    if covered() { return FaceResources.capture(measurementProject,store:store) }
    // The timeout is a STALL window (FACESTORE-FIX, foreman 10/18): every landed change for this reading restarts it, so a
    // first read of a long block that keeps landing is waited for, and only a reading that stops landing refuses.
    let clock=ContinuousClock();var deadline=clock.now.advanced(by:timeout)
    let ticker=Task {
      while !Task.isCancelled {
        do { try await Task.sleep(for:.milliseconds(50)) } catch { break }
        continuation.yield(nil)
      }
    }
    defer { ticker.cancel() }
    return try await withTaskCancellationHandler {
      for await event in events {
        try Task.checkCancellation()
        if isCancelled() { throw CancellationError() }
        if event?.failure != nil { throw TeethLookPlanner.incomplete }
        // SELFTEST HOOK: FACESTORE-FIX FS-C2 fail-first: the old fixed deadline.
        if event != nil,!FaceEngineFault.enabled("coverage-fixed-deadline") { deadline=clock.now.advanced(by:timeout) }
        if covered() { return FaceResources.capture(measurementProject,store:store) }
        if clock.now >= deadline {
          // Lean test print (12/12, hidden test runs only): what was asked for and what the store holds.
          if ProcessInfo.processInfo.environment["EDITBETTER_TEST_MATCH"] != nil, let store {
            let snapshot=store.snapshot(keys:keys)
            print("TESTMATCH coverage-refused item=\(item.name) range=\(MotionTime.seconds(range.lowerBound))..<\(MotionTime.seconds(range.upperBound)) demands=\(demands.count)")
            for key in keys {
              let kind:String
              switch key { case .teeth:kind="teeth";case .target:kind="face-track";default:kind=String(describing:key).prefix(24).description }
              let parts=FacePrerequisites.merged(snapshot.coverage[key] ?? []).map { "\(MotionTime.seconds($0.start))-\(MotionTime.seconds($0.end))" }
              print("TESTMATCH   key=\(kind) failure=\(snapshot.teethFailures[key] != nil) covered=\(parts)")
            }
            fflush(stdout)
          }
          throw TeethLookPlanner.incomplete
        }
      }
      throw CancellationError()
    } onCancel: { continuation.finish() }
  }
}
