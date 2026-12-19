import Foundation
import Darwin

public enum ColorServiceIntent: Sendable {
  case saveLUT(item: UUID,name: String,size: Int,copyTo: URL?,overwrite: Bool)
  case fitLUT(before: UUID,after: URL,name: String,size: Int,offset: Time,copyTo: URL?,overwrite: Bool)
  case analyzeFaces(items: Set<UUID>,from: Time?)
  case serviceState(UUID),cancelService(UUID)
}
public struct ColorServiceProduct: Sendable {
  public var bytes: Data
  public var outputDomain: LUTDomain?
  public var included,leftOut,notActive,domains: [String]
  public var note: String?
  public init(bytes: Data,outputDomain: LUTDomain?=nil,included: [String]=[],leftOut: [String]=[],notActive: [String]=[],domains: [String]=[],note: String?=nil) {
    self.bytes=bytes;self.outputDomain=outputDomain;self.included=included;self.leftOut=leftOut;self.notActive=notActive;self.domains=domains;self.note=note
  }
}
public struct ColorServiceReply: @unchecked Sendable {
  public var fields: [String:Any]
  public init(_ fields: [String:Any]) { self.fields=fields }
  public static func error(_ error: Error) -> ColorServiceReply {
    let message=String(describing:error)
    let code=error is CancellationError ? "cancelled" : String(message.split(separator:":",maxSplits:1).first ?? "bad_request")
    return .init(["state":code == "cancelled" ? "cancelled" : "failed","error":["code":code,"message":message]])
  }
}
public struct ColorServiceWork: Sendable {
  public var save: @Sendable (TimelineItem,Project,Int,String) async throws -> ColorServiceProduct
  public var fit: @Sendable (TimelineItem,Project,URL,Time,Int,String,@escaping @Sendable (Double) -> Void) async throws -> ColorServiceProduct
  public var analyze: @Sendable ([FaceDemand],@escaping @Sendable (Double) -> Void) async throws -> Void
  /// Nil in production; ebcheck alone injects races before parent open and after staging.
  public var beforeParentOpenForChecks: (@Sendable (URL) throws -> Void)?
  public var afterValidateForChecks: (@Sendable (URL) throws -> Void)?
  public init(save: @escaping @Sendable (TimelineItem,Project,Int,String) async throws -> ColorServiceProduct = { item,p,size,name in
    let plan=try LUTExport.plan(item:item,project:p,size:size),cube=try LUTExport.write(plan:plan,name:name,resources:plan.resources)
    return .init(bytes:cube.bytes,outputDomain:plan.outputDomain,included:plan.included,leftOut:plan.leftOut,notActive:plan.notActive,domains:plan.domains,note:plan.lossNote)
  },fit: @escaping @Sendable (TimelineItem,Project,URL,Time,Int,String,@escaping @Sendable (Double) -> Void) async throws -> ColorServiceProduct = { item,p,after,offset,size,_,progress in
    let result=try await LUTFit.fit(before:item,project:p,after:after,offset:offset,size:size,progress:progress)
    return .init(bytes:result.cube.bytes,outputDomain:nil)
  },analyze: @escaping @Sendable ([FaceDemand],@escaping @Sendable (Double) -> Void) async throws -> Void = { _,_ in throw EditError.invalid("not_built") },beforeParentOpenForChecks: (@Sendable (URL) throws -> Void)?=nil,afterValidateForChecks: (@Sendable (URL) throws -> Void)?=nil) {
    self.save=save;self.fit=fit;self.analyze=analyze;self.beforeParentOpenForChecks=beforeParentOpenForChecks;self.afterValidateForChecks=afterValidateForChecks
  }
}
private final class ColorServiceCancellation: @unchecked Sendable {
  private let lock=NSLock()
  private var cancelled=false,publishing=false
  func cancel() -> Bool { lock.withLock { guard !publishing else { return false };cancelled=true;return true } }
  func check() throws { try lock.withLock { if cancelled || Task.isCancelled { throw CancellationError() } } }
  func beginPublishing() throws { try lock.withLock { if cancelled || Task.isCancelled { throw CancellationError() };publishing=true } }
}
public final class ColorServiceExecutor: @unchecked Sendable {
  private let project: Project
  private let package,library: URL?
  private let work: ColorServiceWork
  private let queue: any FaceDemandLeasing
  private let lock=NSLock()
  private struct Service {
    var token: ColorServiceCancellation
    var task: Task<Void,Never>?
    var reply: ColorServiceReply
  }
  private var services=[UUID:Service]()
  private var saveTasks=[UUID:Task<ColorServiceReply,Never>]()
  @MainActor public init(project: Project,package: URL?=nil,library: URL?=nil,work: ColorServiceWork=ColorServiceWork(),queue: any FaceDemandLeasing=FaceAnalysisQueue.shared) {
    self.project=project;self.package=package;self.library=library ?? LibraryLocator.shared.location;self.work=work;self.queue=queue
  }
  deinit { for s in services.values { if s.token.cancel() { s.task?.cancel() } };saveTasks.values.forEach { $0.cancel() } }
  public func cancelAll() {
    lock.withLock { for (id,var s) in services { if s.token.cancel() { s.task?.cancel();saveTasks[id]?.cancel();s.reply = .init(["service_id":id.uuidString,"state":"cancelled"]);services[id]=s } } }
  }
  public func execute(_ intent: ColorServiceIntent) async -> ColorServiceReply {
    switch intent {
    case .serviceState(let id):return lock.withLock { services[id]?.reply ?? .error(EditError.invalid("unknown_service")) }
    case .cancelService(let id):
      return lock.withLock {
        guard var service=services[id] else { return .error(EditError.invalid("unknown_service")) }
        if service.reply.fields["state"] as? String == "running",service.token.cancel() {
          service.task?.cancel();service.reply = .init(["service_id":id.uuidString,"state":"cancelled"]);services[id]=service
        }
        return service.reply
      }
    case .saveLUT:
      let id=UUID(),token=ColorServiceCancellation()
      lock.withLock { services[id]=Service(token:token,task:nil,reply:.init(["state":"running"])) }
      let task=Task.detached { [self] in
        do { let result=try await perform(intent,token:token,progress:{ _ in });return ColorServiceReply(["state":"done","result":result]) }
        catch { return ColorServiceReply.error(error) }
      }
      lock.withLock { saveTasks[id]=task }
      let result=await withTaskCancellationHandler { await task.value } onCancel: { if token.cancel() { task.cancel() } }
      lock.withLock { services[id]=nil;saveTasks[id]=nil }
      return result
    case .fitLUT,.analyzeFaces:
      let id=UUID(),token=ColorServiceCancellation()
      let reply=ColorServiceReply(["service_id":id.uuidString,"state":"running","progress":0.0])
      lock.withLock { services[id]=Service(token:token,task:nil,reply:reply) }
      let task=Task.detached { [self] in
        do {
          let result=try await perform(intent,token:token,progress:{ [weak self] progress in
            self?.lock.withLock { guard var s=self?.services[id],s.reply.fields["state"] as? String == "running" else { return };s.reply.fields["progress"]=max(s.reply.fields["progress"] as? Double ?? 0,min(1,progress));self?.services[id]=s }
          })
          lock.withLock { services[id]?.reply = .init(["service_id":id.uuidString,"state":"done","progress":1.0,"result":result]) }
        } catch {
          lock.withLock { var r=ColorServiceReply.error(error);r.fields["service_id"]=id.uuidString;services[id]?.reply=r }
        }
      }
      lock.withLock { services[id]?.task=task }
      return reply
    }
  }
  public func waitForService(_ id: UUID) async -> ColorServiceReply {
    let task=lock.withLock { services[id]?.task }
    await task?.value
    return await execute(.serviceState(id))
  }
  private func item(_ id: UUID) throws -> TimelineItem {
    guard let item=TimelineAccess.item(id,in:try Editor.current(project)) else { throw EditError.invalid("unknown_item") };return item
  }
  private func perform(_ intent: ColorServiceIntent,token: ColorServiceCancellation,progress: @escaping @Sendable (Double) -> Void) async throws -> [String:Any] {
    let inputs=project.assets.map { URL(fileURLWithPath:$0.path) } + [package].compactMap { $0 } + { if case .fitLUT(_,let after,_,_,_,_,_)=intent { return [after] };return [] }()
    let protection=MediaProtection.shared.pin(inputs);defer { protection.release() }
    try token.check()
    if case .analyzeFaces(let ids,let from)=intent {
      var demands=[FaceDemand]()
      for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
        let item=try self.item(id);guard let key=FacePrerequisites.frameKey(item:item,project:project) else { throw EditError.invalid("face_needs_footage") }
        let bounds=try MotionTime.contentBounds(of: item),start=max(bounds.lowerBound,from ?? bounds.lowerBound),end=bounds.upperBound
        demands.append(.init(key:.frames(key),ranges:[.init(start:start,end:end)],asset:project.assets.first(where: { FaceMediaKey.of($0) == key.media })))
      }
      let lease=queue.lease(consumer:.service,demands:demands);defer { lease.release() }
      try await work.analyze(demands,progress);try token.check()
      return ["items":ids.map(\.uuidString).sorted()]
    }
    let name: String,size: Int,copy: URL?,overwrite: Bool
    let product: ColorServiceProduct
    switch intent {
    case .saveLUT(let id,let n,let s,let c,let o):
      name=LUTExport.defaultName(n);size=s;copy=c;overwrite=o
      try validateName(name,size:size)
      product=try await work.save(item(id),project,size,name)
    case .fitLUT(let before,let after,let n,let s,let offset,let c,let o):
      name=LUTExport.defaultName(n);size=s;copy=c;overwrite=o
      try validateName(name,size:size)
      product=try await work.fit(item(before),project,after,offset,size,name,progress)
    default:throw EditError.invalid("bad_request")
    }
    try token.check()
    guard let library else { throw EditError.invalid("path_not_allowed: no library") }
    let folder=library.appendingPathComponent("Media/LUTs",isDirectory:true)
    try MediaProtection.shared.withExclusion {
      let resolved=try resolvedDestination(folder)
      guard resolved.path == library.resolvingSymlinksInPath().appendingPathComponent("Media/LUTs").standardizedFileURL.path else { throw EditError.invalid("path_not_allowed: LUT folder outside library") }
      guard !resolved.pathComponents.contains(where: { $0.lowercased().hasSuffix(".fcpbundle") || $0.lowercased().hasSuffix(".editbetter") }) else { throw EditError.invalid("path_not_allowed") }
      for input in inputs {
        let path=input.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved.path != path,!resolved.path.hasPrefix(path+"/") else { throw EditError.invalid("path_not_allowed") }
      }
      do { try MediaProtection.shared.validate([resolved]) } catch { throw EditError.invalid("path_not_allowed") }
      try FileManager.default.createDirectory(at:resolved,withIntermediateDirectories:true)
    }
    guard let outputDomain=product.outputDomain,outputDomain != .unsupported else { throw EditError.invalid("unsupported_profile: LUT product must declare its output domain") }
    let cube=try CubeLUT(bytes:product.bytes)
    guard cube.outputDomain == outputDomain else { throw EditError.invalid("unsupported_profile: LUT output differs from declared product domain") }
    var reference: LUTReference?
    if outputDomain == .rec709 {
      var declared=try cube.reference(fileName:name+".cube")
      declared.title=name
      try declared.validate()
      reference=declared
    }
    let libraryFiles=try LUTStore.files(for:cube,reference:reference)
    var files=libraryFiles.map { (folder.appendingPathComponent($0.name),$0.data) }
    if let copy { try validate(copy,overwrite:overwrite,inputs:inputs) }
    if let copy,copy.standardizedFileURL != files[0].0.standardizedFileURL { files.append((copy,product.bytes)) }
    try atomicWrite(files,libraryCount:libraryFiles.count,overwrite:overwrite,inputs:inputs,token:token)
    var reply:[String:Any]=["paths":files.map { $0.0.path },"included":product.included,"left_out":product.leftOut,"not_active":product.notActive,"size":size,"domains":product.domains]
    let note=product.note
    if outputDomain != .rec709 {
      let logNote="This LUT keeps the log picture (no conversion to Rec.709): Final Cut and DaVinci can use it; Edit Better's Custom LUT list shows it as not usable."
      reply["note"]=logNote+(note.map { " "+$0 } ?? "")
    } else if let note=product.note { reply["note"]=note }
    return reply
  }
  private func validateName(_ name: String,size: Int) throws {
    guard !name.isEmpty,!name.contains("/"),!name.contains("\0"),name != ".",name != "..",[33,65].contains(size) else { throw EditError.invalid("out_of_bounds: LUT name or size") }
  }
  private func resolvedDestination(_ destination: URL) throws -> URL {
    guard destination.isFileURL,destination.path.hasPrefix("/") else { throw EditError.invalid("path_not_allowed") }
    let parent=destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
    var directory: ObjCBool=false
    guard FileManager.default.fileExists(atPath:parent.path,isDirectory:&directory),directory.boolValue else { throw EditError.invalid("path_not_allowed: missing parent") }
    let leaf=parent.appendingPathComponent(destination.lastPathComponent)
    return leaf.resolvingSymlinksInPath().standardizedFileURL
  }
  @discardableResult private func validate(_ destination: URL,overwrite: Bool,inputs: [URL],libraryFile: Bool=false) throws -> URL {
    let resolved=try resolvedDestination(destination)
    if libraryFile,let library {
      let folder=library.appendingPathComponent("Media/LUTs").resolvingSymlinksInPath().standardizedFileURL
      var leaf=stat()
      let symlink=destination.withUnsafeFileSystemRepresentation { lstat($0!,&leaf) == 0 && (leaf.st_mode & S_IFMT) == S_IFLNK }
      guard !symlink,resolved.deletingLastPathComponent().path == folder.path else { throw EditError.invalid("path_not_allowed: unsafe library LUT") }
    }
    let path=resolved.path
    guard !resolved.pathComponents.contains(where: { $0.lowercased().hasSuffix(".fcpbundle") || $0.lowercased().hasSuffix(".editbetter") }) else { throw EditError.invalid("path_not_allowed") }
    let stamp=try? SourceFileStamp.read(resolved)
    for input in inputs {
      let p=input.resolvingSymlinksInPath().standardizedFileURL.path
      if path == p || path.hasPrefix(p+"/") { throw EditError.invalid("path_not_allowed") }
      if let a=stamp,let b=try? SourceFileStamp.read(input),a.sameFile(b) { throw EditError.invalid("path_not_allowed") }
    }
    if let library {
      let root=library.resolvingSymlinksInPath().standardizedFileURL.path
      if path == root || path.hasPrefix(root+"/") { guard libraryFile else { throw EditError.invalid("path_not_allowed") } }
    }
    do { try MediaProtection.shared.validate([resolved]) } catch { throw EditError.invalid("path_not_allowed") }
    if FileManager.default.fileExists(atPath:resolved.path) {
      guard (try? resolved.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile) == true else { throw EditError.invalid("path_not_allowed") }
      guard overwrite else { throw EditError.invalid("file_exists") }
    }
    return resolved
  }
  /// Directory descriptors keep cleanup and renames attached to the staged directory,
  /// even if an adversary replaces the destination's parent with a symlink.
  private func atomicWrite(_ files: [(URL,Data)],libraryCount: Int,overwrite: Bool,inputs: [URL],token: ColorServiceCancellation) throws {
    struct Stage { var requested: URL;var destination: URL;var fd: Int32;var temporary: String;var parentStamp: SourceFileStamp;var overwrite: Bool;var libraryFile: Bool;var published=false;var original: Data? }
    try MediaProtection.shared.withExclusion {
      var stages=[Stage]()
      defer { for s in stages { _=unlinkat(s.fd,s.temporary,0);close(s.fd) } }
      do {
        var alreadyInstalled=false
        for (index,file) in files.enumerated() {
          let (requested,bytes)=file,isLibrary=index < libraryCount
          let replace=isLibrary ? true : overwrite
          try token.check();let destination=try validate(requested,overwrite:replace,inputs:inputs,libraryFile:isLibrary)
          if isLibrary && FileManager.default.fileExists(atPath:destination.path) {
            if index == 0 {
              guard let size=try destination.resourceValues(forKeys:[.fileSizeKey]).fileSize,size <= CubeLUT.maximumBytes else { throw EditError.invalid("path_not_allowed: oversized stored LUT") }
              alreadyInstalled=try Data(contentsOf:destination) == bytes
              guard alreadyInstalled else { throw EditError.invalid("path_not_allowed: stored LUT differs from its digest") }
            }
            if alreadyInstalled { continue } // Preserve the first cube and sidecar/title.
          }
          let parent=destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
          let stamp=try SourceFileStamp.read(parent)
          try work.beforeParentOpenForChecks?(requested)
          let fd=open(parent.path,O_RDONLY|O_DIRECTORY|O_CLOEXEC)
          guard fd >= 0 else { throw EditError.invalid("path_not_allowed") }
          var opened=stat()
          guard fstat(fd,&opened) == 0,opened.st_dev == stamp.device,opened.st_ino == stamp.inode else { close(fd);throw EditError.invalid("path_not_allowed: opened parent changed") }
          let name=".wo09-"+UUID().uuidString+".tmp"
          stages.append(Stage(requested:requested,destination:destination,fd:fd,temporary:name,parentStamp:stamp,overwrite:replace,libraryFile:isLibrary,original:try? Data(contentsOf:destination)))
          let file=openat(fd,name,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0o600)
          guard file >= 0 else { throw EditError.invalid("path_not_allowed") }
          do {
            try bytes.withUnsafeBytes { raw in
              var written=0
              while written < raw.count {
                let n=Darwin.write(file,raw.baseAddress!.advanced(by:written),raw.count-written)
                guard n > 0 else { throw EditError.invalid("path_not_allowed: write failed") };written += n
              }
            }
            guard fsync(file) == 0 else { throw EditError.invalid("path_not_allowed: flush failed") }
            close(file)
          } catch { close(file);throw error }
          try work.afterValidateForChecks?(requested)
        }
        for s in stages {
          let resolved=try validate(s.requested,overwrite:s.overwrite,inputs:inputs,libraryFile:s.libraryFile)
          guard resolved == s.destination,s.parentStamp.sameFile(try SourceFileStamp.read(resolved.deletingLastPathComponent())) else { throw EditError.invalid("path_not_allowed: parent changed") }
        }
        try token.beginPublishing()
        for i in stages.indices {
          let s=stages[i],name=s.destination.lastPathComponent
          let rc=s.overwrite ? renameat(s.fd,s.temporary,s.fd,name) : renameatx_np(s.fd,s.temporary,s.fd,name,UInt32(RENAME_EXCL))
          guard rc == 0 else { throw EditError.invalid(errno == EEXIST ? "file_exists" : "path_not_allowed: rename failed") }
          stages[i].published=true
        }
      } catch {
        // Restore existing destinations and remove new ones if a later member fails.
        for s in stages where s.published {
          if let old=s.original {
            let backup=s.temporary+".restore",fd=openat(s.fd,backup,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0o600)
            if fd >= 0 {
              let ok=old.withUnsafeBytes { raw -> Bool in var n=0;while n < raw.count { let k=Darwin.write(fd,raw.baseAddress!.advanced(by:n),raw.count-n);if k <= 0 { return false };n += k };return fsync(fd) == 0 }
              close(fd);if ok { _=renameat(s.fd,backup,s.fd,s.destination.lastPathComponent) };_=unlinkat(s.fd,backup,0)
            }
          } else { _=unlinkat(s.fd,s.destination.lastPathComponent,0) }
        }
        throw error
      }
    }
  }
}
