import Foundation
import CryptoKit
import Darwin

/// Library-wide, ticket-bound durable face layers. Captures own their decoded values;
/// later landings cannot change a FaceResources snapshot already handed to a reader.
public final class FaceCacheStore: FaceStore, @unchecked Sendable {
  public struct Record: Codable, Equatable, Sendable {
    public var index: Int
    public var time, duration: Time
    public var raw: FaceFrame?
    public var lookup: FaceLookup
    /// FA-06 segment-local colour centre; nil when no measured cheek samples exist.
    /// Optional metadata preserves decoding of records made before this field existed.
    public var skinMedian: [Double]?
    public init(index: Int,time: Time,duration: Time,raw: FaceFrame?=nil,lookup: FaceLookup,skinMedian: [Double]?=nil) {
      self.index=index;self.time=time;self.duration=duration;self.raw=raw;self.lookup=lookup;self.skinMedian=skinMedian
    }
  }
  public struct SeedPrint: Codable, Equatable, Sendable {
    public var seed: FaceSeed
    public var vector: [Float]
    public init(seed: FaceSeed,vector: [Float]) { self.seed=seed;self.vector=vector }
  }
  public struct TargetBlock: Codable, Equatable, Sendable {
    public var records: [Record]
    public var seedPrints: [SeedPrint]
    public init(records: [Record],seedPrints: [SeedPrint]) { self.records=records;self.seedPrints=seedPrints }
  }
  public struct SpotRecord: Codable, Equatable, Sendable {
    public var frame: SpotTrackFrame
    public var header: SpotTrackHeader?
    public init(frame: SpotTrackFrame,header: SpotTrackHeader?=nil) { self.frame=frame;self.header=header }
  }
  private struct Envelope: Codable {
    var schema: String, key: FaceAnalysisKey, generation: UInt64
    var coverage: [FaceRange], payload: Data
    var blemish: BlemishReference?=nil
    var parameters: BlemishTracker.Parameters?=nil
  }
  private struct CoverageIndex: Codable {
    var key: FaceAnalysisKey, generation: UInt64, files: [String], ranges: [FaceRange]
  }
  private struct Counter: Codable { var generation: UInt64 }
  private struct CheckedFile: Codable { var schema="1";var checksum: String, bytes: Data }
  private struct SpotIndex: Codable { var key: FaceSpotKey;var segments: [FaceSpotKey] }
  public struct BlemishReference: Codable, Equatable, Sendable {
    public var header: SpotTrackHeader
    public var dark: Bool
    public var contrast: Double
    /// DIAG-L1B: the click relative to the reference's own signal peak, face units (zero = clicked on the peak).
    public var click: SIMD2<Double>
    public init(header: SpotTrackHeader,dark: Bool,contrast: Double,click: SIMD2<Double> = .zero) { self.header=header;self.dark=dark;self.contrast=contrast;self.click=click }
  }
  private struct RawBlock: Codable { var key: FaceSpotKey;var ordinal: Int;var frames: [BlemishTracker.Raw];var reference: BlemishReference;var parameters: BlemishTracker.Parameters }
  // SELFTEST HOOK: WO09L1. Never enabled/set in production.
  public nonisolated(unsafe) static var preInstallForChecks: (@Sendable () -> Void)?
  public nonisolated(unsafe) static var beforeDurableForChecks: (@Sendable () -> Void)?
  public nonisolated(unsafe) static var skipChecksumForChecks=false
  public nonisolated(unsafe) static var allowOverwriteForChecks=false
  public nonisolated(unsafe) static var claimHandsForChecks=false
  public let root: URL
  public let ticket: LibraryTicket?
  // Readers never acquire ioLock. Disk validation/encoding/installation belongs to the worker.
  private let lock=NSRecursiveLock(),ioLock=NSRecursiveLock()
  private struct CachedClip {
    var files=[String](),coverage=[FaceRange]()
    var raw=[FaceAnalyzedFrame](),indices=Set<Int>(),targets=[TargetBlock]()
    var layers=[Time:FinalCutLayerRecord](),layerFailure=false
    var faces=[Time:FaceLookup](),hands=[Time:HandFrame](),spots=[Time:SpotLookup](),teeth=[Time:TeethRecord]()
  }
  private var clips=[FaceAnalysisKey:CachedClip]()
  private var teethFailures=[FaceAnalysisKey:String]()
  private var counterNeedsRepair=false
  private var reservedGeneration: UInt64=0 // I/O reservation; not a published snapshot generation.
  private var generation: UInt64=0, writes=0
  private var lastRead=[String:Date]()
  // Worker-owned aliases for saved folders, including OS-dependent legacy hashes.
  // No record is rewritten or removed by discovery; duplicate OS copies need no merge.
  private var savedDirectories: [FaceAnalysisKey:URL]?

  public var faceDataGeneration: UInt64 { lock.withLock { generation } }
  public var writeCountForChecks: Int { lock.withLock { writes } }
  public init(root: URL,ticket: LibraryTicket?=nil,minimumGeneration: UInt64=0) throws {
    self.root=root;self.ticket=ticket
    try install {
      try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
      let counter=root.appendingPathComponent("generation.plist")
      if FileManager.default.fileExists(atPath:counter.path) {
        do { generation=try decodeFile(Counter.self,from:counter).generation }
        catch {
          // Defer the whole-library recovery scan to the utility worker too.
          counterNeedsRepair=true
        }
      }
      if generation < minimumGeneration { generation=minimumGeneration;try atomic(encodeFile(Counter(generation:generation)),to:counter) }
      reservedGeneration=generation
    }
  }
  public static func libraryStore(minimumGeneration: UInt64=0) throws -> FaceCacheStore {
    let ticket=try LibraryAvailability.shared.ticket()
    return try LibraryAvailability.shared.install(ticket) {
      try FaceCacheStore(root:LibraryLocator.shared.resolve("Caches/Face"),ticket:ticket,minimumGeneration:minimumGeneration)
    }
  }
  private func install<T>(_ body: () throws -> T) throws -> T {
    // SELFTEST HOOK: WO09L1 FA-C17 known-bad first-store and check-then-write paths.
    if FaceEngineFault.enabled("library-bound") || FaceEngineFault.enabled("library-race") { return try body() }
    if let ticket { return try LibraryAvailability.shared.install(ticket,body) }
    return try body() // Explicit test root only; production always supplies a ticket.
  }
  private static func base(_ key: FaceAnalysisKey) -> FaceFrameKey {
    switch key { case .frames(let k):k;case .target(let k):k.frames;case .hands(let k):k.frames;case .spot(let k):k.target.frames;case .teeth(let k):k.target.frames }
  }
  private func directory(_ key: FaceAnalysisKey) -> URL {
    let key=diskKey(key)
    if let saved=ioLock.withLock({ () -> URL? in
      if savedDirectories == nil {
        var saved=[FaceAnalysisKey:URL]()
        let entries=FileManager.default.enumerator(at:root,includingPropertiesForKeys:[.isDirectoryKey],options:[.skipsHiddenFiles])
        while let folder=entries?.nextObject() as? URL {
          guard (try? folder.resourceValues(forKeys:[.isDirectoryKey]).isDirectory) == true else { continue }
          let children=(try? FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)) ?? []
          var stored: FaceAnalysisKey?
          if let index=try? decodeFile(CoverageIndex.self,from:folder.appendingPathComponent("coverage.plist")),
             children.contains(where: {$0.pathExtension == "face"}) { stored=index.key }
          else if let index=try? decodeFile(SpotIndex.self,from:folder.appendingPathComponent("segments.plist")) { stored = .spot(index.key) }
          else {
            // A killed write can leave a durable chunk without its coverage index.
            for file in children where file.pathExtension == "face" || file.lastPathComponent.hasPrefix("raw-") {
              if let envelope=try? decodeFile(Envelope.self,from:file),envelope.schema == "1" { stored=envelope.key;break }
              if file.lastPathComponent.hasPrefix("raw-"),let block=try? decodeFile(RawBlock.self,from:file) { stored = .spot(block.key);break }
            }
          }
          if let stored {
            let logical=diskKey(stored)
            if saved[logical] == nil { saved[logical]=folder }
            entries?.skipDescendants()
          }
        }
        savedDirectories=saved
      }
      return savedDirectories?[key]
    }) { return saved }
    let base=root.appendingPathComponent(Self.base(key).digest)
    switch key {
    case .frames:return base.appendingPathComponent("L1")
    case .target(let k):return base.appendingPathComponent("L2/"+FaceCanonical.digest(k))
    case .hands(let k):return base.appendingPathComponent("L3/"+FaceCanonical.digest(k))
    case .teeth(let k):return base.appendingPathComponent((k.isFinalCutLayers ? "AutoMask/" : "L5/")+FaceCanonical.digest(k))
    case .spot(let k):return base.appendingPathComponent("L4/"+FaceCanonical.digest(k))
    }
  }
  // SELFTEST HOOK: WO09L1 FA-C6. Erasing the effective profile serves the wrong picture's data.
  private func diskKey(_ key: FaceAnalysisKey) -> FaceAnalysisKey {
    guard FaceEngineFault.enabled("profile-key") else { return key }
    var base=Self.base(key);base.profile = .vLog;base.conversionID="eb_exact_v1"
    switch key {
    case .frames:return .frames(base)
    case .target(var k):k.frames=base;return .target(k)
    case .hands(var k):k.frames=base;return .hands(k)
    case .spot(var k):k.target.frames=base;return .spot(k)
    case .teeth(var k):k.target.frames=base;return .teeth(k)
    }
  }
  private func encode<T: Encodable>(_ value: T) throws -> Data {
    let encoder=PropertyListEncoder();encoder.outputFormat = .binary;return try encoder.encode(value)
  }
  private static func decodeTeeth(_ bytes: Data) throws -> [TeethRecord] {
    let payload=try (bytes as NSData).decompressed(using:.lzfse) as Data
    return try PropertyListDecoder().decode([TeethRecord].self,from:payload)
  }
  private static func checksum(_ bytes: Data) -> String { SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined() }
  private func encodeFile<T: Encodable>(_ value: T) throws -> Data {
    let bytes=try encode(value);return try encode(CheckedFile(checksum:Self.checksum(bytes),bytes:bytes))
  }
  private func decodeFile<T: Decodable>(_ type: T.Type,from url: URL) throws -> T {
    let file=try PropertyListDecoder().decode(CheckedFile.self,from:Data(contentsOf:url))
    guard file.schema == "1",Self.skipChecksumForChecks || Self.checksum(file.bytes) == file.checksum else { throw FaceReadError.unreadable }
    return try PropertyListDecoder().decode(type,from:file.bytes)
  }
  /// Called only inside install's library lock. Synchronize bytes, rename, then synchronize the directory.
  private func atomic(_ bytes: Data,to file: URL) throws {
    let folder=file.deletingLastPathComponent()
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    let temp=folder.appendingPathComponent(".face-\(UUID().uuidString).tmp")
    defer { try? FileManager.default.removeItem(at:temp) }
    try bytes.write(to:temp)
    let handle=try FileHandle(forWritingTo:temp);defer { try? handle.close() };try handle.synchronize()
    let renamed=temp.withUnsafeFileSystemRepresentation { a in file.withUnsafeFileSystemRepresentation { b in Darwin.rename(a!,b!) } }
    guard renamed == 0 else { throw CocoaError(.fileWriteUnknown) }
    let fd=folder.withUnsafeFileSystemRepresentation { Darwin.open($0!,O_RDONLY) }
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) };defer { Darwin.close(fd) }
    guard Darwin.fsync(fd) == 0 else { throw CocoaError(.fileWriteUnknown) }
  }
  private func files(_ key: FaceAnalysisKey) -> [(URL,Envelope)] {
    let folder=directory(key)
    if case .spot(let spot)=key {
      let indexURL=folder.appendingPathComponent("segments.plist")
      if FileManager.default.fileExists(atPath:indexURL.path) {
        do {
          let index=try decodeFile(SpotIndex.self,from:indexURL)
          guard index.key == spot,index.segments.allSatisfy({$0.target == spot.target && $0 != spot && $0.recipeDigest.hasPrefix("segment-")}),Set(index.segments).count == index.segments.count else { throw FaceReadError.unreadable }
          return index.segments.flatMap { segment in files(.spot(segment)).map { url,envelope in var logical=envelope;logical.key=key;return (url,logical) } }
        } catch {
          try? install { try FileManager.default.removeItem(at:indexURL) }
          FileHandle.standardError.write(Data("Face cache discarded corrupt blemish segment index\n".utf8));return []
        }
      }
    }
    lock.withLock { lastRead[Self.base(key).digest]=Date() }
    let urls=(try? FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)) ?? []
    let chunks=urls.filter { $0.pathExtension == "face" }
    let indexFile=folder.appendingPathComponent("coverage.plist")
    var ordered=chunks.sorted { $0.lastPathComponent < $1.lastPathComponent }
    // Resume from the explicit checksummed index only when its membership agrees with durable chunks.
    // A killed installation or damaged index falls back to validated chunk headers; no coverage is guessed.
    if let index=try? decodeFile(CoverageIndex.self,from:indexFile),diskKey(index.key) == diskKey(key),
       index.files.count == chunks.count,Set(index.files) == Set(chunks.map(\.lastPathComponent)) {
      ordered=index.files.sorted().map { folder.appendingPathComponent($0) }
    }
    var result=[(URL,Envelope)]()
    for url in ordered {
      do {
        let envelope=try decodeFile(Envelope.self,from:url)
        guard envelope.schema == "1",diskKey(envelope.key) == diskKey(key) else { throw FaceReadError.unreadable }
        if case .spot(let spot)=key,spot.recipeDigest.hasPrefix("segment-") {
          guard let reference=envelope.blemish,reference.contrast.isFinite,reference.contrast > 0,envelope.parameters != nil else { throw FaceReadError.unreadable }
          let rows=try PropertyListDecoder().decode([SpotRecord].self,from:envelope.payload)
          guard rows.allSatisfy({$0.header == reference.header}) else { throw FaceReadError.unreadable }
        }
        lock.withLock { generation=max(generation,envelope.generation) };result.append((url,envelope))
      } catch {
        // Reads of old captured stores are allowed; a stale ticket never deletes from the old library.
        try? install { try FileManager.default.removeItem(at:url) }
        FileHandle.standardError.write(Data("Face cache discarded corrupt/mismatched record: \(url.lastPathComponent)\n".utf8))
      }
    }
    return result
  }
  /// Warm each key once on the utility worker. A main-thread read of a cold key is uncovered,
  /// never a synchronous disk read; the lease worker publishes the validated durable coverage.
  @discardableResult public func prepare(_ key: FaceAnalysisKey) -> FaceDataChange? {
    guard !Thread.isMainThread,!lock.withLock({ clips[diskKey(key)] != nil }) else { return nil }
    return ioLock.withLock {
      guard !lock.withLock({ clips[diskKey(key)] != nil }) else { return nil }
      try? repairCounter()
      var clip=CachedClip(),moments=[Time]()
      for (url,envelope) in files(key) {
        do {
          var coverage=envelope.coverage
          switch key {
          case .frames:
            let rows=try PropertyListDecoder().decode([FaceAnalyzedFrame].self,from:envelope.payload)
            for row in rows where clip.indices.insert(row.index).inserted { clip.raw.append(row);moments.append(row.time) }
          case .target:
            let block=try PropertyListDecoder().decode(TargetBlock.self,from:envelope.payload)
            clip.targets.append(block)
            for row in block.records { clip.faces[row.time]=row.lookup;moments.append(row.time) }
          case .hands:
            for row in try PropertyListDecoder().decode([HandFrame].self,from:envelope.payload) { clip.hands[row.time]=row;moments.append(row.time) }
          case .teeth(let k) where k.isFinalCutLayers:
            let payload=try (envelope.payload as NSData).decompressed(using:.lzfse) as Data
            let rows=try PropertyListDecoder().decode([FinalCutLayerRecord].self,from:payload).filter {$0.failure == nil}
            // A transient failure is off for this session, never permanent model coverage on reopen.
            coverage=try rows.map {FaceRange(start:$0.time,end:try $0.time+$0.duration)}
            for row in rows where clip.layers[row.time] == nil {clip.layers[row.time]=row;moments.append(row.time)}
          case .teeth:
            // Version-6 landings may overlap (a priority frame, then its read-ahead chunk): first landing wins.
            for row in try Self.decodeTeeth(envelope.payload) where clip.teeth[row.time] == nil { clip.teeth[row.time]=row;moments.append(row.time) }
          case .spot:
            for row in try PropertyListDecoder().decode([SpotRecord].self,from:envelope.payload) { clip.spots[row.frame.time] = .found(row.frame,header:row.header);moments.append(row.frame.time) }
          }
          clip.files.append(url.lastPathComponent);clip.coverage+=coverage
        } catch {
          try? install { try FileManager.default.removeItem(at:url) }
          FileHandle.standardError.write(Data("Face cache discarded unreadable payload: \(url.lastPathComponent)\n".utf8))
        }
      }
      clip.raw.sort { $0.index < $1.index };clip.coverage=FacePrerequisites.merged(clip.coverage)
      let ranges=clip.coverage.compactMap { range -> ClosedRange<Time>? in
        let times=moments.filter { range.contains($0) };guard let first=times.min(),let last=times.max() else { return nil };return first...last
      }
      let next=lock.withLock { clips[diskKey(key)]=clip;return generation }
      return ranges.isEmpty ? nil : .init(generation:next,key:key,sourceRanges:ranges)
    }
  }
  private func repairCounter() throws {
    guard counterNeedsRepair else { return }
    guard !Thread.isMainThread else { throw FaceReadError.unreadable }
    var recovered=faceDataGeneration
    let entries=FileManager.default.enumerator(at:root,includingPropertiesForKeys:nil)
    while let file=entries?.nextObject() as? URL {
      guard file.pathExtension == "face" else { continue }
      if let envelope=try? decodeFile(Envelope.self,from:file),envelope.schema == "1" { recovered=max(recovered,envelope.generation) }
    }
    try install { try atomic(encodeFile(Counter(generation:recovered)),to:root.appendingPathComponent("generation.plist")) }
    lock.withLock { generation=max(generation,recovered) };counterNeedsRepair=false
    FileHandle.standardError.write(Data("Face cache rebuilt a corrupt generation counter from valid landings\n".utf8))
  }
  private func prepareForWrite(_ key: FaceAnalysisKey) throws {
    try repairCounter()
    if lock.withLock({ clips[diskKey(key)] != nil }) { return }
    // Explicit empty test roots may write bounded chunks on main; a resumed clip must warm off-main.
    if !FileManager.default.fileExists(atPath:directory(key).path) { lock.withLock { clips[diskKey(key)]=CachedClip() };return }
    guard !Thread.isMainThread else { throw FaceReadError.unreadable }
    prepare(key)
  }
  public func rawFrames(_ key: FaceFrameKey) -> [FaceAnalyzedFrame] {
    if FaceEngineFault.enabled("cache-reread") { return lock.withLock { files(.frames(key)).flatMap { (try? PropertyListDecoder().decode([FaceAnalyzedFrame].self,from:$0.1.payload)) ?? [] }.sorted { $0.index < $1.index } } }
    prepare(.frames(key))
    return lock.withLock { lastRead[key.digest]=Date();return clips[diskKey(.frames(key))]?.raw ?? [] }
  }
  /// Binary search the already-published array. No full-clip scan/decode on a target pick.
  public func rawFrame(_ key: FaceFrameKey,at time: Time) -> FaceAnalyzedFrame? {
    let frames=rawFrames(key)
    var low=0,high=frames.count
    while low < high { let mid=(low+high)/2;if frames[mid].time < time { low=mid+1 } else { high=mid } }
    let candidates=[low-1,low].filter { frames.indices.contains($0) }
    return candidates.map { frames[$0] }.min { abs(MotionTime.seconds($0.time)-MotionTime.seconds(time)) < abs(MotionTime.seconds($1.time)-MotionTime.seconds(time)) }
  }
  public func targetBlocks(_ key: FaceTargetKey) -> [TargetBlock] {
    prepare(.target(key))
    return lock.withLock { lastRead[key.frames.digest]=Date();return clips[diskKey(.target(key))]?.targets ?? [] }
  }
  public func coverage(_ key: FaceAnalysisKey) -> [FaceRange] {
    if FaceEngineFault.enabled("cache-reread") { return lock.withLock { FacePrerequisites.merged(files(key).flatMap { $0.1.coverage }) } }
    prepare(key)
    return lock.withLock { lastRead[Self.base(key).digest]=Date();return clips[diskKey(key)]?.coverage ?? [] }
  }
  /// Returns a change only after the envelope and coverage index are durable. No duplicate transitions.
  private func land(_ bytes: Data,key: FaceAnalysisKey,name: String,coverage: [FaceRange],moments: [Time],reference: BlemishReference?=nil,parameters: BlemishTracker.Parameters?=nil,publish: (inout CachedClip) -> Void) throws -> FaceDataChange? {
    let destination=directory(key).appendingPathComponent(name+".face")
    guard Self.allowOverwriteForChecks || !FileManager.default.fileExists(atPath:destination.path) else { return nil }
    let metadata: ([String],[FaceRange])
    if FaceEngineFault.enabled("cache-reread") {
      let existing=files(key);metadata=(existing.map { $0.0.lastPathComponent },FacePrerequisites.merged(existing.flatMap { $0.1.coverage }))
    } else { metadata=lock.withLock { (clips[diskKey(key)]!.files,clips[diskKey(key)]!.coverage) } }
    let next=max(faceDataGeneration,reservedGeneration)+1,ranges=FacePrerequisites.merged(coverage)
    let envelope=Envelope(schema:"1",key:key,generation:next,coverage:ranges,payload:bytes,blemish:reference,parameters:parameters)
    let encoded=try encodeFile(envelope)
    let names=metadata.0.filter { $0 != destination.lastPathComponent }+[destination.lastPathComponent]
    let allRanges=FacePrerequisites.merged(metadata.1+ranges)
    let indexBytes=try encodeFile(CoverageIndex(key:key,generation:next,files:names,ranges:allRanges)),counter=try encodeFile(Counter(generation:next))
    Self.beforeDurableForChecks?()
    if FaceEngineFault.enabled("library-race"),let ticket { try LibraryAvailability.shared.validate(ticket) }
    Self.preInstallForChecks?()
    do {
      try install {
        try atomic(counter,to:root.appendingPathComponent("generation.plist"))
        reservedGeneration=next // A later disk error must not reuse the reservation.
        try atomic(encoded,to:destination)
        try atomic(indexBytes,to:directory(key).appendingPathComponent("coverage.plist"))
      }
    } catch {
      // A block may be durable even when its index failed. Resume validates that key again;
      // other clips and previously captured values keep their published data.
      lock.withLock { clips[diskKey(key)]=nil }
      throw error
    }
    lock.withLock {
      clips[diskKey(key)]!.files=names;clips[diskKey(key)]!.coverage=allRanges
      publish(&clips[diskKey(key)]!)
      generation=next;writes+=1;lastRead[Self.base(key).digest]=Date()
    }
    RenderInputs.changed()
    let closed=ranges.compactMap { range -> ClosedRange<Time>? in
      let written=moments.filter { range.contains($0) };guard let first=written.min(),let last=written.max() else { return nil };return first...last
    }
    return .init(generation:next,key:key,sourceRanges:closed)
  }
  public func writeRaw(_ frames: [FaceAnalyzedFrame],key: FaceFrameKey) throws -> [FaceDataChange] {
    func write() throws -> [FaceDataChange] {
      try prepareForWrite(.frames(key))
      var seen=Set<Int>()
      let known=FaceEngineFault.enabled("cache-reread") ? Set(rawFrames(key).map(\.index)) : nil
      let new=lock.withLock { frames.sorted {$0.index < $1.index}.filter { frame in
        seen.insert(frame.index).inserted && !(known?.contains(frame.index) ?? clips[diskKey(.frames(key))]!.indices.contains(frame.index))
      } }
      var changes=[FaceDataChange]()
      for offset in stride(from:0,to:new.count,by:300) {
        let chunk=Array(new[offset..<min(offset+300,new.count)])
        let ranges=try chunk.map { FaceRange(start:$0.time,end:try $0.time+$0.duration) }
        if let change=try land(encode(chunk),key:.frames(key),name:"chunk-"+UUID().uuidString,coverage:ranges,moments:chunk.map(\.time),publish:{ clip in
          let inOrder=clip.raw.last.map { $0.index < chunk[0].index } ?? true
          clip.raw.append(contentsOf:chunk);clip.indices.formUnion(chunk.map(\.index))
          if !inOrder { clip.raw.sort { $0.index < $1.index } }
        }) { changes.append(change) }
      }
      return changes
    }
    return try ioLock.withLock {
      // SELFTEST HOOK: the old store held its reader lock through full re-read and durable I/O.
      if FaceEngineFault.enabled("cache-reread") { return try lock.withLock { try write() } }
      return try write()
    }
  }
  public func writeTarget(_ block: TargetBlock,key: FaceTargetKey,ordinal: Int) throws -> FaceDataChange? {
    try ioLock.withLock {
      guard !block.records.isEmpty,block.records.count <= 300,
        block.records.allSatisfy({ $0.index/300 == ordinal }) else { throw FaceReadError.unreadable }
      try prepareForWrite(.target(key))
      let ranges=try block.records.map { FaceRange(start:$0.time,end:try $0.time+$0.duration) }
      return try land(encode(block),key:.target(key),name:String(format:"block-%08d",ordinal),coverage:ranges,moments:block.records.map(\.time),publish:{ clip in
        if Self.allowOverwriteForChecks { clip.targets.removeAll { $0.records.first.map { $0.index/300 } == ordinal } }
        clip.targets.append(block)
        for record in block.records { clip.faces[record.time]=record.lookup }
      })
    }
  }
  /// A terminal reader failure is an explicit off result for this process, not
  /// durable model coverage. A later process can retry the unread blocks.
  public func failTeeth(_ key: FaceTeethKey,reason: String) {
    let changed=ioLock.withLock {lock.withLock { () -> Bool in
      let k=diskKey(.teeth(key));guard teethFailures[k] != reason else {return false}
      teethFailures[k]=reason;generation &+= 1;return true
    }}
    if changed {RenderInputs.changed()}
  }
  public func writeTeeth(_ rows: [TeethRecord],key: FaceTeethKey,ordinal: Int) throws -> FaceDataChange? {
    try ioLock.withLock {
      guard !rows.isEmpty,rows.count <= 300,rows.allSatisfy({$0.index/300 == ordinal}) else { throw TeethReadError.unreadableBlock("source block mismatch") }
      try prepareForWrite(.teeth(key))
      let ranges=try rows.map { FaceRange(start:$0.time,end:try $0.time+$0.duration) }
      let payload=try (encode(rows) as NSData).compressed(using:.lzfse) as Data
      let name=String(format:"block-%08d",ordinal)
      let change=try land(payload,key:.teeth(key),name:name,coverage:ranges,moments:rows.map(\.time),publish:{ clip in
        for row in rows { clip.teeth[row.time]=row }
        teethFailures[diskKey(.teeth(key))]=nil
      })
      if change != nil {
        let file=directory(.teeth(key)).appendingPathComponent(name+".face")
        let bytes=(try? file.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? payload.count
        let seconds=rows.reduce(0.0) {$0+MotionTime.seconds($1.duration)}
        FileHandle.standardError.write(Data("REPORT WT-CACHE WATCH block=\(ordinal) diskBytes=\(bytes) bytesPerMinute=\(Double(bytes)*60/max(seconds,0.001))\n".utf8))
      }
      return change
    }
  }
  /// Normal FCP route: land any set of frames (one requested frame or a read-ahead chunk) as its OWN file, so a
  /// partial landing never replaces another file's frames. Frames already landed are skipped (first landing wins);
  /// coverage advances only with the durable file. Returns nil when every frame was already saved.
  public func writeFinalCutTeeth(_ rows: [TeethRecord],key: FaceTeethKey) throws -> FaceDataChange? {
    try ioLock.withLock {
      guard key.isFinalCut,rows.allSatisfy({ $0.finalCutReaderVersion == FinalCutTeeth.readerVersion }) else { throw TeethReadError.unreadableBlock("not a version-6 landing") }
      try prepareForWrite(.teeth(key))
      let fresh=lock.withLock { rows.filter { clips[diskKey(.teeth(key))]?.teeth[$0.time] == nil } }
      guard let first=fresh.map(\.index).min() else { return nil }
      let ranges=try fresh.map { FaceRange(start:$0.time,end:try $0.time+$0.duration) }
      let payload=try (encode(fresh) as NSData).compressed(using:.lzfse) as Data
      let name=String(format:"fcp-%08d-",first)+UUID().uuidString
      let change=try land(payload,key:.teeth(key),name:name,coverage:ranges,moments:fresh.map(\.time),publish:{ clip in
        for row in fresh where clip.teeth[row.time] == nil { clip.teeth[row.time]=row }
        teethFailures[diskKey(.teeth(key))]=nil
      })
      if change != nil {
        let seconds=fresh.reduce(0.0) {$0+MotionTime.seconds($1.duration)}
        lock.withLock { fcpBytes+=payload.count;fcpSeconds+=seconds }
      }
      return change
    }
  }
  /// Independent layer payloads: never writes a tooth record or changes its coverage/key.
  public func writeFinalCutLayers(_ rows: [FinalCutLayerRecord],key: FaceTeethKey) throws -> FaceDataChange? {
    try ioLock.withLock {
      guard key.isFinalCutLayers else {throw TeethReadError.unreadableBlock("not an Auto Mask layer key")}
      try prepareForWrite(.teeth(key))
      let fresh=lock.withLock {rows.filter {clips[diskKey(.teeth(key))]?.layers[$0.time] == nil}}
      guard let first=fresh.map(\.index).min() else {return nil}
      let ranges=try fresh.map {FaceRange(start:$0.time,end:try $0.time+$0.duration)}
      let payload=try (encode(fresh) as NSData).compressed(using:.lzfse) as Data
      let change=try land(payload,key:.teeth(key),name:String(format:"layers-%08d-",first)+UUID().uuidString,coverage:ranges,moments:fresh.map(\.time),publish:{clip in
        for row in fresh where clip.layers[row.time] == nil {clip.layers[row.time]=row;clip.layerFailure = clip.layerFailure || row.failure != nil}
      })
      if change != nil {lock.withLock {layerBytes+=payload.count;layerSeconds+=fresh.reduce(0) {$0+MotionTime.seconds($1.duration)}}}
      return change
    }
  }
  public func finalCutLayersHaveFailure(_ key: FaceTeethKey) -> Bool {lock.withLock {clips[diskKey(.teeth(key))]?.layerFailure ?? false}}
  public var finalCutLayersBytesForChecks: (bytes: Int,seconds: Double) {lock.withLock {(layerBytes,layerSeconds)}}
  private var layerBytes=0,layerSeconds=0.0
  /// Version-6 payload bytes landed by this process and the seconds of footage they cover (disk cost per minute).
  public var finalCutTeethBytesForChecks: (bytes: Int,seconds: Double) { lock.withLock { (fcpBytes,fcpSeconds) } }
  private var fcpBytes=0,fcpSeconds=0.0
  public func writeHands(_ frames: [HandFrame],key: FaceHandKey,frameDuration: Time,durations: [Time:Time]=[:]) throws -> [FaceDataChange] {
    try ioLock.withLock {
      try prepareForWrite(.hands(key))
      let known=lock.withLock { Set(clips[diskKey(.hands(key))]!.hands.keys) }
      var seen=known
      let new=frames.sorted {$0.time < $1.time}.filter { seen.insert($0.time).inserted }
      var changes=[FaceDataChange]()
      for first in stride(from:0,to:new.count,by:300) {
        let chunk=Array(new[first..<min(first+300,new.count)])
        let coverage=try chunk.map { FaceRange(start:$0.time,end:try $0.time+(durations[$0.time] ?? frameDuration)) }
        if let change=try land(encode(chunk),key:.hands(key),name:"chunk-"+UUID().uuidString,coverage:coverage,moments:chunk.map(\.time),publish:{ clip in for row in chunk { clip.hands[row.time]=row } }) { changes.append(change) }
      }
      return changes
    }
  }
  /// Logical recipe -> immutable segment keys. No copies of shared RAW/FINAL bytes.
  @discardableResult public func bindSpot(_ key: FaceSpotKey,segments: [FaceSpotKey]) throws -> FaceDataChange? {
    try ioLock.withLock {
      guard segments.allSatisfy({$0.target == key.target && $0 != key}) else { throw FaceReadError.unreadable }
      let url=directory(.spot(key)).appendingPathComponent("segments.plist")
      let old=try? decodeFile(SpotIndex.self,from:url)
      if old?.key != key || old?.segments != segments {
        try install { try atomic(encodeFile(SpotIndex(key:key,segments:segments)),to:url) }
        lock.withLock { clips[diskKey(.spot(key))]=nil }
      }
      return prepare(.spot(key))
    }
  }
  // SELFTEST HOOK: WO09L1B. Read-only inspection of the actual immutable segment folder.
  public func spotDirectoryForChecks(_ key: FaceSpotKey) -> URL { directory(.spot(key)) }
  public func blemishReference(_ key: FaceSpotKey) -> BlemishReference? {
    ioLock.withLock { try? decodeFile(BlemishReference.self,from:directory(.spot(key)).appendingPathComponent("reference.plist")) }
  }
  public func writeBlemishReference(_ value: BlemishReference,key: FaceSpotKey) throws {
    try ioLock.withLock {
      let url=directory(.spot(key)).appendingPathComponent("reference.plist")
      if let old=try? decodeFile(BlemishReference.self,from:url) { guard old == value else { throw FaceReadError.unreadable };return }
      try install { try atomic(encodeFile(value),to:url) }
    }
  }
  public func blemishRaw(_ key: FaceSpotKey,ordinal: Int) -> [BlemishTracker.Raw]? {
    ioLock.withLock {
      let url=directory(.spot(key)).appendingPathComponent(String(format:"raw-%08d.plist",ordinal))
      guard FileManager.default.fileExists(atPath:url.path) else { return nil }
      do { let block=try decodeFile(RawBlock.self,from:url);guard block.key == key,block.ordinal == ordinal else { throw FaceReadError.unreadable };return block.frames }
      catch { try? install { try FileManager.default.removeItem(at:url) };return nil }
    }
  }
  public func writeBlemishRaw(_ rows: [BlemishTracker.Raw],key: FaceSpotKey,ordinal: Int,reference: BlemishReference,parameters: BlemishTracker.Parameters) throws {
    try ioLock.withLock {
      guard !rows.isEmpty,rows.count <= 300,rows.allSatisfy({$0.chain/300 == ordinal}) else { throw FaceReadError.unreadable }
      if let old=blemishRaw(key,ordinal:ordinal) { guard old == rows else { throw FaceReadError.unreadable };return }
      try install { try atomic(encodeFile(RawBlock(key:key,ordinal:ordinal,frames:rows,reference:reference,parameters:parameters)),to:directory(.spot(key)).appendingPathComponent(String(format:"raw-%08d.plist",ordinal))) }
    }
  }
  public func writeSpot(_ frames: [SpotTrackFrame],header: SpotTrackHeader,key: FaceSpotKey,segment: FaceSpotKey,ordinal: Int,frameDuration: Time,durations: [Time:Time]=[:],reference: BlemishReference?=nil,parameters: BlemishTracker.Parameters?=nil) throws -> FaceDataChange? {
    try ioLock.withLock {
      guard !frames.isEmpty,frames.count <= 300,key.target == segment.target else { throw FaceReadError.unreadable }
      try prepareForWrite(.spot(segment));try prepareForWrite(.spot(key))
      let ranges=try frames.map { FaceRange(start:$0.time,end:try $0.time+(durations[$0.time] ?? frameDuration)) }
      // SELFTEST HOOK: WO09L1B. Missing per-found metadata is a visible consumer failure.
      let rows=frames.map { SpotRecord(frame:$0,header:BlemishTracker.fault("drop-header") ? nil : header) }
      guard let change=try land(encode(rows),key:.spot(segment),name:String(format:"block-%08d",ordinal),coverage:ranges,moments:frames.map(\.time),reference:reference,parameters:parameters,publish:{ clip in
        for row in rows { clip.spots[row.frame.time] = .found(row.frame,header:row.header) }
      }) else { return nil }
      lock.withLock {
        for row in rows { clips[diskKey(.spot(key))]!.spots[row.frame.time] = .found(row.frame,header:row.header) }
        clips[diskKey(.spot(key))]!.coverage=FacePrerequisites.merged(clips[diskKey(.spot(key))]!.coverage+ranges)
      }
      return .init(generation:change.generation,key:.spot(key),sourceRanges:change.sourceRanges)
    }
  }
  public func snapshot(keys: Set<FaceAnalysisKey>) -> FaceStoreSnapshot {
    if FaceEngineFault.enabled("cache-reread") { return legacySnapshot(keys:keys) }
    for key in keys { prepare(key) }
    return lock.withLock {
      var result=FaceStoreSnapshot(generation:generation)
      for key in keys {
        lastRead[Self.base(key).digest]=Date()
        let clip=clips[diskKey(key)] ?? CachedClip()
        result.coverage[key]=clip.coverage
        result.teethFailures[key]=teethFailures[diskKey(key)]
        switch key {
        case .frames:break
        case .target:result.faces[key]=clip.faces
        case .hands:result.hands[key]=clip.hands
        case .spot:result.spots[key]=clip.spots
        case .teeth:result.teeth[key]=clip.teeth;result.layers[key]=clip.layers
        }
        if Self.claimHandsForChecks,case .hands(let hand)=key { result.coverage[key]=clips[diskKey(.frames(hand.frames))]?.coverage ?? [] }
      }
      return result
    }
  }
  // SELFTEST HOOK: exact old per-call disk validation/decode, for the 30-minute stall witness only.
  private func legacySnapshot(keys: Set<FaceAnalysisKey>) -> FaceStoreSnapshot {
    lock.withLock {
      var result=FaceStoreSnapshot()
      for key in keys {
        let records=files(key);result.coverage[key]=FacePrerequisites.merged(records.flatMap { $0.1.coverage })
        result.teethFailures[key]=teethFailures[diskKey(key)]
        for (_,envelope) in records {
          switch key {
          case .frames:break // Raw detections are not a confirmed target.
          case .target:
            if let block=try? PropertyListDecoder().decode(TargetBlock.self,from:envelope.payload) { for record in block.records { result.faces[key,default:[:]][record.time]=record.lookup } }
          case .hands:
            if let frames=try? PropertyListDecoder().decode([HandFrame].self,from:envelope.payload) { for frame in frames { result.hands[key,default:[:]][frame.time]=frame } }
          case .teeth(let k) where k.isFinalCutLayers:
            if let payload=try? (envelope.payload as NSData).decompressed(using:.lzfse) as Data,
              let rows=try? PropertyListDecoder().decode([FinalCutLayerRecord].self,from:payload) {for row in rows {result.layers[key,default:[:]][row.time]=row}}
          case .teeth:
            if let rows=try? Self.decodeTeeth(envelope.payload) { for row in rows { result.teeth[key,default:[:]][row.time]=row } }
          case .spot:
            if let frames=try? PropertyListDecoder().decode([SpotRecord].self,from:envelope.payload) { for frame in frames { result.spots[key,default:[:]][frame.frame.time] = .found(frame.frame,header:frame.header) } }
          }
        }
        if Self.claimHandsForChecks,case .hands(let hand)=key { result.coverage[key]=coverage(.frames(hand.frames)) }
      }
      result.generation=generation;return result
    }
  }
  public func prune(holding keys: Set<FaceAnalysisKey>) throws {
    try ioLock.withLock {
      let protected=Set(keys.map { Self.base($0).digest }),fm=FileManager.default
      let aliases=(savedDirectories ?? [:]).reduce(into:[String:Set<String>]()) { result,entry in
        let parent=entry.value.deletingLastPathComponent()
        let folder: String
        if case .frames=entry.key { folder=parent.lastPathComponent }
        else { folder=parent.deletingLastPathComponent().lastPathComponent }
        result[folder,default:[]].insert(Self.base(entry.key).digest)
      }
      let folders=(try? fm.contentsOfDirectory(at:root,includingPropertiesForKeys:[.isDirectoryKey,.contentModificationDateKey])) ?? []
      let candidates=folders.filter { (try? $0.resourceValues(forKeys:[.isDirectoryKey]).isDirectory) == true }.map { folder -> (URL,UInt64,Date,Set<String>) in
        let files=fm.enumerator(at:folder,includingPropertiesForKeys:[.fileSizeKey])
        var bytes: UInt64=0
        while let file=files?.nextObject() as? URL { bytes+=UInt64((try? file.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0) }
        let identities=(aliases[folder.lastPathComponent] ?? []).union([folder.lastPathComponent])
        let stamp=lock.withLock { identities.compactMap { lastRead[$0] }.max() } ?? (try? folder.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        return (folder,bytes,stamp,identities)
      }.sorted { $0.2 < $1.2 }
      var total=candidates.reduce(UInt64(0)) { $0+$1.1 }
      for (folder,bytes,_,identities) in candidates where total > 20*1024*1024*1024 && protected.isDisjoint(with:identities) {
        Self.preInstallForChecks?();try install { try fm.removeItem(at:folder) };total-=bytes
        // Surviving layers may live under a different old OS folder. Rediscover them.
        savedDirectories=nil
        lock.withLock {
          for identity in identities { lastRead[identity]=nil }
          clips=clips.filter { !identities.contains(Self.base($0.key).digest) }
        }
      }
    }
  }
}
