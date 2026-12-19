import Foundation
import Darwin
import Security

/// Background socket IO; only WorkspaceCommands touches the host, on MainActor.
/// TIDY T-B: moved from the app's CommandEndpoint.swift. The app keeps `startIfEnabled` (it starts the app-only
/// self-tests) and calls `stop()` from `applicationWillTerminate` (replaces the old willTerminate observer, R1-4).
public enum CommandEndpoint {
  private static let lock=NSLock()
  nonisolated(unsafe) private static var server: CommandSocket?
  @MainActor public static func configure(host:CommandHost,enabled:Bool) throws {
    stop()
    ScopeProjectBinding.host=host; ScopeProjectBinding.synchronize()
    guard enabled else { try SocketIO.removeStale(path:socketPath); return }
    let socket=try CommandSocket(host:host)
    lock.withLock { server=socket }; socket.start()
  }
  public static var socketPath:String { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Edit Better/claude.sock").path }
  public static func stop() { let old=lock.withLock { let old=server; server=nil; return old }; old?.stop() }

  // MARK: WO-08 BR-04 (S0-B): the panel socket, one per conversation

  nonisolated(unsafe) private static var panels:[UUID:CommandSocket]=[:]
  /// A private socket for ONE Claude conversation: `<AppSupport>/Edit Better/panel-<id>.sock`, 0600, owner-only, a
  /// 256-bit random token required on every request (else `bad_session` and the connection closes). Requests run
  /// through `WorkspaceCommands.execute` tagged `.panel(session)`. Works whether or not "Let Claude Drive" is on.
  /// The file name uses the first 12 hex digits of the session id (a full UUID overflows the 104-byte socket path).
  @MainActor public static func startPanelSession(host:CommandHost,session:UUID=UUID()) throws -> PanelSessionInfo {
    var bytes=[UInt8](repeating:0,count:32)
    guard SecRandomCopyBytes(kSecRandomDefault,bytes.count,&bytes) == errSecSuccess else { throw POSIXError(.EIO) }
    let token=bytes.map { String(format:"%02x",$0) }.joined()
    let name="panel-"+String(session.uuidString.replacingOccurrences(of:"-",with:"").lowercased().prefix(12))+".sock"
    let socket=try CommandSocket(host:host,name:name,token:token,source:.panel(session))
    let old=lock.withLock { let old=panels[session]; panels[session]=socket; return old }
    old?.stop(); socket.start()
    return PanelSessionInfo(session:session,socketPath:socket.path,token:token)
  }
  /// Ends the conversation's socket and removes its file.
  public static func stopPanelSession(_ info:PanelSessionInfo) {
    let old=lock.withLock { panels.removeValue(forKey:info.session) }; old?.stop()
  }
  public static var panelSessionCount:Int { lock.withLock { panels.count } }
}
public struct PanelSessionInfo:Sendable,Equatable {
  public let session:UUID, socketPath:String, token:String
}
private final class CommandSocket: @unchecked Sendable {
  let queue=DispatchQueue(label:"EditBetter command socket")
  let fd:Int32, path:String
  private let lock=NSLock()
  private var stopped=false
  private var listener:DispatchSourceRead?
  private var clients:[Int32:DispatchSourceRead]=[:]
  private var buffers:[Int32:Data]=[:]
  @MainActor private weak var host:CommandHost?
  /// WO-08: the panel socket's token (nil = the WO-04 socket, no token) and the source its requests carry.
  private let token:String?, source:CommandSource
  private struct Request:Sendable { let data:Data, client:Int32, token:UInt64 }
  private let requests:AsyncStream<Request>, continuation:AsyncStream<Request>.Continuation
  private var tokens:[Int32:UInt64]=[:], nextToken:UInt64=0
  private var pending:[Int32:Int]=[:], eof:Set<Int32>=[]
  private var outputs:[Int32:Data]=[:], writers:[Int32:DispatchSourceWrite]=[:]
  @MainActor private var pump:Task<Void,Never>?
  @MainActor init(host:CommandHost,name:String="claude.sock",token:String?=nil,source:CommandSource = .external) throws {
    self.host=host; self.token=token; self.source=source
    let pair=AsyncStream<Request>.makeStream(bufferingPolicy:.bufferingOldest(256))
    requests=pair.stream; continuation=pair.continuation
    let directory=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Edit Better")
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    path=directory.appendingPathComponent(name).path
    var address=sockaddr_un(); address.sun_family=sa_family_t(AF_UNIX)
    let bytes=Array(path.utf8)+[0]
    guard bytes.count <= MemoryLayout.size(ofValue:address.sun_path) else { throw ColorCommandError("internal_error","Socket path too long") }
    fd=Darwin.socket(AF_UNIX,SOCK_STREAM,0)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    do { try SocketIO.removeStale(path:path) }
    catch { Darwin.close(fd); throw error }
    withUnsafeMutableBytes(of:&address.sun_path) { $0.copyBytes(from:bytes) }
    address.sun_len=UInt8(MemoryLayout<sockaddr_un>.size)
    let bound=withUnsafePointer(to:&address) { p in p.withMemoryRebound(to:sockaddr.self,capacity:1) { Darwin.bind(fd,$0,socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard bound == 0 else { let code=errno; Darwin.close(fd); throw POSIXError(POSIXErrorCode(rawValue:code) ?? .EIO) }
    guard chmod(path,0o600) == 0,listen(fd,8) == 0 else { Darwin.close(fd); unlink(path); throw POSIXError(.EACCES) }
    do { try SocketIO.nonblocking(fd) } catch { Darwin.close(fd); unlink(path); throw error }
    var noSignal:Int32=1; setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&noSignal,socklen_t(MemoryLayout<Int32>.size))
  }
  var active:Bool { lock.withLock { !stopped } }
  @MainActor func start() {
    pump=Task { @MainActor [weak self] in
      guard let self else { return }
      for await request in requests {
        guard active,let host else { break }
        let reply=await WorkspaceCommands.execute(request.data,host:host,source:source)
        queue.async { @Sendable [weak self] in self?.write(reply,client:request.client,token:request.token) }
      }
    }
    let source=DispatchSource.makeReadSource(fileDescriptor:fd,queue:queue); listener=source
    // Foreman 10/4 (crash fix): handlers built inside this @MainActor method inherited MainActor isolation and
    // trapped (dispatch_assert_queue) when the socket queue ran them on the first client connection. @Sendable = nonisolated.
    source.setEventHandler { @Sendable [weak self] in self?.acceptClients() }
    source.setCancelHandler { @Sendable [fd] in Darwin.close(fd) }
    source.resume()
  }
  func stop() {
    guard lock.withLock({ if stopped { return false }; stopped=true; return true }) else { return }
    // Closing the listener immediately removes the public entry point. Existing
    // requests recheck active on MainActor before any host action.
    unlink(path); continuation.finish()
    queue.async { [self] in
      listener?.cancel(); listener=nil
      for writer in writers.values { writer.cancel() }; writers.removeAll(); outputs.removeAll()
      for (fd,c) in clients { if eof.contains(fd) { c.resume() }; c.cancel() }; clients.removeAll(); buffers.removeAll(); tokens.removeAll(); pending.removeAll(); eof.removeAll()
    }
  }
  private func acceptClients() {
    guard active else { return }
    while true {
      let client=accept(fd,nil,nil); if client < 0 { return }
      if clients.count >= 16 { Darwin.close(client); continue }
      do { try SocketIO.nonblocking(client) } catch { Darwin.close(client); continue }
      var noSignal:Int32=1; setsockopt(client,SOL_SOCKET,SO_NOSIGPIPE,&noSignal,socklen_t(MemoryLayout<Int32>.size))
      let source=DispatchSource.makeReadSource(fileDescriptor:client,queue:queue)
      nextToken &+= 1; tokens[client]=nextToken
      clients[client]=source; buffers[client]=Data()
      source.setEventHandler { [weak self] in self?.readClient(client) }
      source.setCancelHandler { Darwin.close(client) }; source.resume()
    }
  }
  private func remove(_ fd:Int32) {
    writers.removeValue(forKey:fd)?.cancel(); outputs.removeValue(forKey:fd)
    if eof.remove(fd) != nil { clients[fd]?.resume() }
    clients.removeValue(forKey:fd)?.cancel(); buffers.removeValue(forKey:fd); tokens.removeValue(forKey:fd); pending.removeValue(forKey:fd)
  }
  private func readClient(_ client:Int32) {
    var bytes=[UInt8](repeating:0,count:8192)
    for _ in 0..<32 {
      let n=Darwin.recv(client,&bytes,bytes.count,MSG_DONTWAIT)
      if n == 0 {
        eof.insert(client); clients[client]?.suspend()
        if pending[client,default:0] == 0 && outputs[client,default:Data()].isEmpty { remove(client) }
        return
      }
      if n < 0 { if errno != EAGAIN { remove(client) }; return }
      buffers[client,default:Data()].append(contentsOf:bytes.prefix(n))
      while let end=buffers[client]?.firstIndex(of:10) {
        let line=Data(buffers[client]!.prefix(upTo:end)); buffers[client]!.removeSubrange(...end)
        if line.count > 1_048_576 { remove(client); return }
        guard let token=tokens[client] else { return }
        var data=line
        if let expected=self.token {
          // BR-04: every panel request carries the conversation's token; anything else is refused and the connection closed.
          guard var object=(try? JSONSerialization.jsonObject(with:line)) as? [String:Any],let given=object["session"] as? String,
            Self.same(given,expected) else {
            let id=((try? JSONSerialization.jsonObject(with:line)) as? [String:Any])?["id"] ?? NSNull()
            if var reply=try? JSONSerialization.data(withJSONObject:["v":1,"id":id,"ok":false,"error":["code":"bad_session","message":"This conversation's session is not valid"]],options:[.sortedKeys]) {
              reply.append(10); _=reply.withUnsafeBytes { Darwin.send(client,$0.baseAddress!,reply.count,MSG_DONTWAIT) }
            }
            remove(client); return
          }
          object.removeValue(forKey:"session")
          guard let stripped=try? JSONSerialization.data(withJSONObject:object) else { remove(client); return }
          data=stripped
        }
        pending[client,default:0] += 1
        let yielded=continuation.yield(Request(data:data,client:client,token:token))
        if case .dropped = yielded { remove(client); return }
      }
      if (buffers[client]?.count ?? 0) > 1_048_576 { remove(client); return }
    }
  }
  /// Constant-time token comparison.
  static func same(_ a:String,_ b:String) -> Bool {
    let x=Array(a.utf8), y=Array(b.utf8); guard x.count == y.count else { return false }
    var diff:UInt8=0; for i in x.indices { diff |= x[i] ^ y[i] }; return diff == 0
  }
  private func write(_ reply:Data,client:Int32,token:UInt64) {
    guard active,tokens[client] == token else { return }
    pending[client,default:1] -= 1
    var data=reply; data.append(10)
    outputs[client,default:Data()].append(data)
    flush(client)
    if !(outputs[client]?.isEmpty ?? true), writers[client] == nil {
      let source=DispatchSource.makeWriteSource(fileDescriptor:client,queue:queue)
      writers[client]=source
      source.setEventHandler { [weak self] in self?.flush(client) }
      source.resume()
    }
  }
  private func flush(_ client:Int32) {
    guard let data=outputs[client],!data.isEmpty else {
      writers.removeValue(forKey:client)?.cancel(); outputs.removeValue(forKey:client)
      if eof.contains(client) && pending[client,default:0] == 0 { remove(client) }; return
    }
    let sent=data.withUnsafeBytes { Darwin.send(client,$0.baseAddress!,data.count,MSG_DONTWAIT) }
    if sent > 0 { outputs[client]?.removeFirst(sent) }
    else if sent < 0 && errno != EAGAIN && errno != EINTR { remove(client) }
  }
}

public enum SocketIO {
  nonisolated public static func nonblocking(_ fd:Int32) throws {
    let flags=fcntl(fd,F_GETFL)
    guard flags >= 0,fcntl(fd,F_SETFL,flags | O_NONBLOCK) == 0,fcntl(fd,F_GETFL) & O_NONBLOCK != 0 else { throw POSIXError(.EIO) }
  }
  /// Never deletes a live listener, regular file, symlink, or another uid's file.
  nonisolated static func removeStale(path:String) throws {
    var info=stat()
    guard lstat(path,&info) == 0 else { if errno == ENOENT { return }; throw POSIXError(.EIO) }
    guard info.st_uid == getuid(),info.st_mode & S_IFMT == S_IFSOCK else { throw POSIXError(.EACCES) }
    let fd=Darwin.socket(AF_UNIX,SOCK_STREAM,0); guard fd >= 0 else { throw POSIXError(.EIO) }; defer { Darwin.close(fd) }
    try nonblocking(fd)
    var address=try address(path)
    let result=withUnsafePointer(to:&address) { pointer in pointer.withMemoryRebound(to:sockaddr.self,capacity:1) { Darwin.connect(fd,$0,socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    let code=errno
    guard result != 0 && (code == ECONNREFUSED || code == ENOENT) else { throw POSIXError(.EADDRINUSE) }
    var now=stat()
    guard lstat(path,&now) == 0 else { if errno == ENOENT { return }; throw POSIXError(.EIO) }
    guard now.st_ino == info.st_ino,now.st_dev == info.st_dev else { throw POSIXError(.EADDRINUSE) }
    guard unlink(path) == 0 || errno == ENOENT else { throw POSIXError(.EIO) }
  }
  nonisolated public static func address(_ path:String) throws -> sockaddr_un {
    var address=sockaddr_un(); address.sun_family=sa_family_t(AF_UNIX); address.sun_len=UInt8(MemoryLayout<sockaddr_un>.size)
    let bytes=Array(path.utf8)+[0]
    guard bytes.count <= MemoryLayout.size(ofValue:address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
    withUnsafeMutableBytes(of:&address.sun_path) { $0.copyBytes(from:bytes) }
    return address
  }
  nonisolated public static func wait(_ fd:Int32,events:Int16,deadline:ContinuousClock.Instant) throws {
    while true {
      let remaining=ContinuousClock.now.duration(to:deadline)
      let ms=Double(remaining.components.seconds)*1000+Double(remaining.components.attoseconds)/1e15
      guard ms > 0 else { throw ColorCommandError("timeout","Socket exchange exceeded 5 s") }
      var descriptor=pollfd(fd:fd,events:events,revents:0)
      let result=Darwin.poll(&descriptor,1,Int32(max(1,min(5000,ceil(ms)))))
      if result > 0 { return }
      if result < 0 && errno == EINTR { continue }
      throw ColorCommandError("timeout","Socket exchange exceeded 5 s")
    }
  }
}
