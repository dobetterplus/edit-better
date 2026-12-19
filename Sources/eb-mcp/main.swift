import Darwin
import EditBetterCore
import Foundation

// WO-08 BR-01 / BR-03 (lane 1): the panel's only MCP server. A stdio MCP server (JSON-RPC 2.0, one JSON object per
// line) that Claude Code starts from the conversation's mcp.json (`--socket <path>`, token in EDITBETTER_PANEL_TOKEN).
// It holds no project state and opens nothing but its socket: each `tools/call` = ONE request
// `{"v":1,"id","cmd",…arguments,"session":<token>}` on the panel socket; the reply becomes the tool result as JSON
// text (`look`'s `png` becomes an MCP image block plus one text line). Requests over 1 MB / replies over 8 MB →
// `too_large`. `busy` (a sheet, a drag, read-only) is retried every 250 ms for up to 10 s (TU-06); `busy/claude_turn`
// is never retried. No socket → `app_closed`. P2: Claude Code probes `server/discover` before `initialize`; every
// unknown method gets a JSON-RPC error (-32601), never silence; notifications get no reply. A call carrying a
// `progressToken` gets `notifications/progress` every 15 s while it runs (resets Claude Code's 30-min idle limit).

let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
let maxRequest = 1_048_576, maxReply = 8 * 1_048_576
let busyRetryWindow = 10.0, busyRetryInterval = 0.25, progressInterval = 15.0

final class Output: @unchecked Sendable {
  private let lock = NSLock()
  func send(_ object: [String: Any]) {
    var message = object; message["jsonrpc"] = "2.0"
    guard var data = try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys]) else { return }
    data.append(10)
    lock.withLock { FileHandle.standardOutput.write(data) }
  }
}
let output = Output()

struct BridgeError: Error { let code: String, message: String }

/// One connection to the panel socket, reopened when the app closes it. Used only from the serial `work` queue.
final class PanelLink: @unchecked Sendable {
  let path: String, token: String
  private var fd: Int32 = -1
  private var buffer = Data()
  private var nextID = 0
  init(path: String, token: String) { self.path = path; self.token = token }
  private func connect() throws {
    if fd >= 0 { return }
    let s = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard s >= 0 else { throw BridgeError(code: "app_closed", message: "Edit Better isn't running this conversation any more.") }
    var noSignal: Int32 = 1; setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    // The panel hands the bridge `<conversation folder>/panel.sock`, a link to the real socket that exists only once
    // the child's start event passed the gate (Sol 10/7 HIGH): no link = `app_closed`, nothing sent. The link is
    // followed here, so the (long) library path never has to fit in a socket address.
    let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: path)).map { $0.hasPrefix("/") ? $0 : (path as NSString).deletingLastPathComponent + "/" + $0 } ?? path
    guard var address = try? SocketIO.address(target) else { Darwin.close(s); throw BridgeError(code: "app_closed", message: "Bad socket path") }
    let rc = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard rc == 0 else { Darwin.close(s); throw BridgeError(code: "app_closed", message: "Edit Better isn't running this conversation any more.") }
    fd = s; buffer = Data()
  }
  func drop() { if fd >= 0 { Darwin.close(fd) }; fd = -1; buffer = Data() }
  /// The app already closed this connection (EOF waiting): nothing was sent on it yet, so a fresh one is safe.
  private func peerClosed() -> Bool {
    var byte: UInt8 = 0
    let n = Darwin.recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
    return n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
  }
  /// One request, one reply line. Sol 10/7 HIGH (main.swift:60): a request is sent AT MOST ONCE once it was
  /// delivered. A connection the app closed before the request is replaced first; a write that fails delivers no
  /// complete line (the app only runs whole lines) and is tried once more on a fresh connection; but a request that
  /// was written and got no reply may already be applied, so it is NEVER re-sent: Claude gets `app_closed` saying so.
  func exchange(_ cmd: String, _ arguments: [String: Any]) throws -> [String: Any] {
    var request = arguments
    nextID += 1
    request["v"] = 1; request["id"] = "eb-mcp-\(nextID)"; request["cmd"] = cmd; request["session"] = token
    guard var data = try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]) else {
      throw BridgeError(code: "bad_request", message: "The arguments aren't valid JSON")
    }
    guard data.count <= maxRequest else { throw BridgeError(code: "too_large", message: "That request is over 1 MB.") }
    data.append(10)
    if fd >= 0 && peerClosed() { drop() }
    for _ in 0..<2 {
      try connect()
      guard writeAll(data) else { drop(); continue }
      guard let line = readLine() else {
        drop()
        throw BridgeError(code: "app_closed", message: "Edit Better's connection closed before it answered; this request may already have been applied, so read the state before repeating it.")
      }
      guard line.count <= maxReply else { drop(); throw BridgeError(code: "too_large", message: "The reply is over 8 MB.") }
      guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
        throw BridgeError(code: "internal_error", message: "Edit Better sent a reply the bridge can't read")
      }
      return object
    }
    throw BridgeError(code: "app_closed", message: "Edit Better closed this conversation's connection.")
  }
  private func writeAll(_ data: Data) -> Bool {
    var sent = 0
    while sent < data.count {
      let n = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress! + sent, data.count - sent, 0) }
      if n < 0 { if errno == EINTR { continue }; return false }
      sent += n
    }
    return true
  }
  private func readLine() -> Data? {
    var chunk = [UInt8](repeating: 0, count: 65_536)
    while true {
      if let end = buffer.firstIndex(of: 10) {
        let line = Data(buffer[buffer.startIndex..<end]); buffer.removeSubrange(buffer.startIndex...end); return line
      }
      if buffer.count > maxReply { return buffer }   // over the limit: the caller refuses it
      let n = Darwin.recv(fd, &chunk, chunk.count, 0)
      if n < 0 && errno == EINTR { continue }
      if n <= 0 { return nil }
      buffer.append(contentsOf: chunk.prefix(n))
    }
  }
}

/// The tool result for one call (MCP `CallToolResult`).
func toolResult(_ name: String, _ arguments: [String: Any], link: PanelLink?) -> [String: Any] {
  func failure(_ code: String, _ message: String) -> [String: Any] {
    let text = (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": ["code": code, "message": message]], options: [.sortedKeys]))
      .flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false}"
    return ["isError": true, "content": [["type": "text", "text": text]]]
  }
  guard let link else { return failure("app_closed", "The bridge was started without a conversation socket.") }
  guard ClaudeToolCatalogNames.known.contains(name) else { return failure("unknown_tool", "No Edit Better tool named \(name)") }
  let started = Date()
  while true {
    let reply: [String: Any]
    do { reply = try link.exchange(name, arguments) }
    catch let e as BridgeError { return failure(e.code, e.message) }
    catch { return failure("internal_error", String(describing: error)) }
    if reply["ok"] as? Bool == true {
      var result: Any = reply["result"] ?? [String: Any]()
      var content: [[String: Any]] = []
      if var object = result as? [String: Any] {
        if let png = object.removeValue(forKey: "png") as? String {
          content.append(["type": "image", "data": png, "mimeType": "image/png"])
        }
        result = object
      }
      let text = (try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
      content.append(["type": "text", "text": text])
      return ["isError": false, "content": content]
    }
    let error = reply["error"] as? [String: Any] ?? [:]
    let code = error["code"] as? String ?? "internal_error", message = error["message"] as? String ?? ""
    // TU-06: Chris finishing a drag or closing a sheet never fails Claude's request; the turn lock is never "busy".
    if code == "busy", message != "claude_turn", Date().timeIntervalSince(started) + busyRetryInterval <= busyRetryWindow {
      Thread.sleep(forTimeInterval: busyRetryInterval); continue
    }
    return failure(code, message)
  }
}

/// The catalogue's names, read once (the catalogue is MainActor; the bridge reads it on the main thread at start).
enum ClaudeToolCatalogNames { nonisolated(unsafe) static var known: Set<String> = [] }

@MainActor func makeLink() -> PanelLink? {
  let args = CommandLine.arguments
  guard let i = args.firstIndex(of: "--socket"), i + 1 < args.count,
    let token = ProcessInfo.processInfo.environment["EDITBETTER_PANEL_TOKEN"], !token.isEmpty else { return nil }
  return PanelLink(path: args[i + 1], token: token)
}

@MainActor func main() {
  let tools = ClaudeToolCatalog.tools
  ClaudeToolCatalogNames.known = Set(tools.map(\.name))
  let listed: [[String: Any]] = tools.map { ["name": $0.name, "description": $0.description, "inputSchema": $0.inputSchema] }
  let link = makeLink()
  let work = DispatchQueue(label: "eb-mcp calls")
  let ticker = DispatchQueue(label: "eb-mcp progress")
  func handle(_ line: Data) {
    guard let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
      output.send(["id": NSNull(), "error": ["code": -32700, "message": "Parse error"]]); return
    }
    guard let id = request["id"], !(id is NSNull) else { return }   // a notification: no reply
    let params = request["params"] as? [String: Any] ?? [:]
    switch request["method"] as? String ?? "" {
    case "initialize":
      let offered = params["protocolVersion"] as? String ?? protocolVersions[0]
      output.send(["id": id, "result": ["protocolVersion": protocolVersions.contains(offered) ? offered : protocolVersions[0],
        "capabilities": ["tools": ["listChanged": false]], "serverInfo": ["name": ClaudeLaunch.server, "version": "1.0"]]])
    case "ping": output.send(["id": id, "result": [String: Any]()])
    case "tools/list": output.send(["id": id, "result": ["tools": listed]])
    case "tools/call":
      let name = params["name"] as? String ?? ""
      let arguments = params["arguments"] as? [String: Any] ?? [:]
      let token = (params["_meta"] as? [String: Any])?["progressToken"]
      nonisolated(unsafe) let sendableID = id, sendableArgs = arguments, sendableToken = token
      work.async {
        let running = ProgressFlag()
        if let token = sendableToken { progressTick(running, token: token, queue: ticker) }
        let result = toolResult(name, sendableArgs, link: link)
        running.off()
        output.send(["id": sendableID, "result": result])
      }
    case let method: output.send(["id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
    }
  }
  var buffer = Data()
  while true {
    let chunk = FileHandle.standardInput.availableData
    if chunk.isEmpty { break }
    buffer.append(chunk)
    while let end = buffer.firstIndex(of: 10) {
      let line = Data(buffer[buffer.startIndex..<end]); buffer.removeSubrange(buffer.startIndex...end)
      if !line.isEmpty { handle(line) }
    }
  }
  // stdin closed: let an in-flight call finish writing its reply, then exit.
  work.sync {}
}

final class ProgressFlag: @unchecked Sendable {
  private let lock = NSLock(); private var on = true, ticks = 0
  var isOn: Bool { lock.withLock { on } }
  func off() { lock.withLock { on = false } }
  func next() -> Int { lock.withLock { ticks += 1; return ticks } }
}
/// While a call runs, one `notifications/progress` every `progressInterval` (stops when the call answers).
func progressTick(_ running: ProgressFlag, token: Any, queue: DispatchQueue) {
  nonisolated(unsafe) let token = token
  queue.asyncAfter(deadline: .now() + progressInterval) {
    guard running.isOn else { return }
    output.send(["method": "notifications/progress", "params": ["progressToken": token, "progress": running.next(), "message": "Edit Better is still working"]])
    progressTick(running, token: token, queue: queue)
  }
}

MainActor.assumeIsolated { main() }
