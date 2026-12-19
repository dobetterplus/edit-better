import Darwin
import Foundation

/// SM-13 (S0-B, frozen after merge; R1-001, R2-001, R3-003): the ONLY way WhisperX or HyperFrames is launched.
/// `/usr/bin/sandbox-exec -p <profile> <absolute executable> <arguments>`, an allow-listed environment, cwd = the job
/// folder. Profiles come from the host probes, never guessed: WhisperX = P6 `spikes/WO08-whisperx/whisperx.sb`
/// (network denied, writes only the job folder + its model caches + ~/.matplotlib); HyperFrames = P7
/// `spikes/WO08-hyperframes/make-profile.py` (deny by default, ONLY the assigned loopback ports, exec of node / chrome /
/// ffmpeg / ffprobe only). A profile that doesn't load, or a tool that can't run under it, FAILS the job; there is no
/// unsandboxed fallback anywhere.
public enum SandboxedTool: Sendable {
  public struct WhisperX: Sendable {
    public var executable: String, venv: String, python: String, wav: String
    public init(executable: String, venv: String, python: String, wav: String) { self.executable = executable; self.venv = venv; self.python = python; self.wav = wav }
    /// The P6 install (10/6 host bake-off): the project's WhisperX venv and the uv Python it points at.
    public static func p6(home: String, wav: String) -> WhisperX {
      let venv = home + "/Projects/Video Editor/scripts/.venv"
      return WhisperX(executable: venv + "/bin/whisperx", venv: venv, python: home + "/.local/share/uv/python/cpython-3.11.15-macos-aarch64-none", wav: wav)
    }
  }
  public struct HyperFrames: Sendable {
    public var install: String, chrome: String, node: String, ffmpeg: String, ffprobe: String, preload: String
    /// Homebrew dylib closure of node + ffmpeg (P7 `scratch/homebrew-closure.txt`; regenerate after `brew upgrade`).
    public var closure: [String]
    public init(install: String, chrome: String, node: String, ffmpeg: String, ffprobe: String, preload: String, closure: [String]) {
      self.install = install; self.chrome = chrome; self.node = node; self.ffmpeg = ffmpeg; self.ffprobe = ffprobe; self.preload = preload; self.closure = closure
    }
    /// The P7 install (10/4 host probes, `spikes/WO08-hyperframes/run-render.sh`): Homebrew node 25.9.0_1 and
    /// ffmpeg 8.1, HyperFrames 0.8.123's own chrome-headless-shell under `install`. Lane 3b's runner builds its
    /// value through here, and SM-C13 runs its adversarial suite against exactly this profile.
    public static func p7(install: String, preload: String, closure: [String]) -> HyperFrames {
      HyperFrames(install: install,
        chrome: install + "/home/.cache/hyperframes/chrome/chrome-headless-shell/mac_arm-152.0.7977.30/chrome-headless-shell-mac-arm64/chrome-headless-shell",
        node: "/opt/homebrew/Cellar/node/25.9.0_1/bin/node", ffmpeg: "/opt/homebrew/Cellar/ffmpeg/8.1/bin/ffmpeg",
        ffprobe: "/opt/homebrew/Cellar/ffmpeg/8.1/bin/ffprobe", preload: preload, closure: closure)
    }
  }
  case whisperX(WhisperX)
  /// `ports`: the loopback ports Edit Better assigned to THIS render (the preload binds only these; Chrome runs over a pipe).
  case hyperFrames(HyperFrames, ports: [Int])
}

public struct ToolResult: Sendable, Equatable {
  public var status: Int32, stdout: String, stderr: String
  public init(status: Int32, stdout: String, stderr: String) { self.status = status; self.stdout = stdout; self.stderr = stderr }
}

public enum ToolSandbox {
  public static let sandboxExec = "/usr/bin/sandbox-exec"
  /// Environment names a tool may receive from its caller (everything else is dropped; CL-03 shape).
  public static let passThrough: Set<String> = ["LANG", "HYPERFRAMES_BROWSER_PATH", "HYPERFRAMES_FFMPEG_PATH", "HYPERFRAMES_FFPROBE_PATH",
    "HYPERFRAMES_EXTRACT_CACHE_DIR", "NODE_OPTIONS", "EDITBETTER_HF_PORTS", "EDITBETTER_HF_PIPE", "EDITBETTER_HF_INSTALL", "npm_config_cache",
    "DO_NOT_TRACK", "HYPERFRAMES_NO_TELEMETRY", "HYPERFRAMES_NO_UPDATE_CHECK", "NO_UPDATE_NOTIFIER", "NEXT_TELEMETRY_DISABLED"]

  /// The exact environment the child gets. TMPDIR = <job>/tmp always (P6: Python honours it; the profile allows no
  /// other temp dir); HOME = the job folder for HyperFrames (P7) and the real home for WhisperX (its model caches).
  public static func environment(for tool: SandboxedTool, jobFolder: URL, home: String, extra: [String: String]) -> [String: String] {
    var env = extra.filter { passThrough.contains($0.key) }
    env["PATH"] = "/usr/bin:/bin"
    env["TMPDIR"] = jobFolder.appendingPathComponent("tmp").path
    env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
    switch tool {
    case .whisperX: env["HOME"] = home
    case .hyperFrames: env["HOME"] = jobFolder.path
    }
    return env
  }

  static func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }

  /// The profile text for one run. `home` is the user's home (WhisperX caches).
  public static func profile(for tool: SandboxedTool, jobFolder: URL, home: String) -> String {
    // The sandbox matches REAL paths (/private/var/..., not /var/...): resolve before writing any rule.
    let jobPath = PathPolicy.real(jobFolder.path) ?? jobFolder.path
    switch tool {
    case .whisperX(let w): return whisperXProfile(w, job: jobPath, home: home)
    case .hyperFrames(let h, let ports):
      return denyDefaultProfile(exec: [h.node, h.chrome, h.ffmpeg, h.ffprobe], reads: [h.install] + h.closure, readLiterals: [h.preload],
        job: jobPath, ports: ports, chrome: true)
    }
  }

  /// P6 `whisperx.sb`, verbatim rules with its three parameters substituted (JOB, WAV, HOME) and the venv/python
  /// paths of the recorded install.
  static func whisperXProfile(_ w: SandboxedTool.WhisperX, job: String, home: String) -> String {
    """
    ;; ToolSandbox WhisperX profile (from WO-08 P6 whisperx.sb; generated, never hand-edited)
    (version 1)
    (allow default)
    (deny network*)
    (deny file-write*)
    (allow file-write*
      (subpath \(q(job)))
      (subpath \(q(home + "/.cache/huggingface")))
      (subpath \(q(home + "/.cache/torch")))
      (subpath \(q(home + "/.matplotlib")))
      (literal "/dev/null") (literal "/dev/dtracehelper") (regex #"^/dev/tty"))
    (deny file-read-data
      (subpath "/Users") (subpath "/Volumes") (subpath "/private/tmp") (subpath "/private/var") (subpath "/opt") (subpath "/Applications"))
    (allow file-read-data
      (subpath \(q(job)))
      (literal \(q(PathPolicy.real(w.wav) ?? w.wav)))
      (subpath \(q(w.venv)))
      (subpath \(q(w.python)))
      (subpath \(q(home + "/.cache/huggingface")))
      (subpath \(q(home + "/.cache/torch")))
      (subpath \(q(home + "/.matplotlib")))
      (subpath \(q(home + "/nltk_data")))
      (subpath "/opt/homebrew")
      (subpath "/private/var/db/timezone"))

    """
  }

  /// P7 `make-profile.py` shape: deny by default on Apple's system.sb; network ONLY the assigned loopback ports
  /// (bind, accept, connect), so every other loopback port, every other host and every name lookup is denied; writes
  /// only the job folder; exec only the listed binaries (children inherit the profile).
  static func denyDefaultProfile(exec: [String], reads: [String], readLiterals: [String], job: String, ports: [Int], chrome: Bool) -> String {
    let net = ports.map { p in
      "(allow network-bind (local ip \"localhost:\(p)\"))\n(allow network-inbound (local ip \"localhost:\(p)\"))\n(allow network-outbound (remote ip \"localhost:\(p)\"))"
    }.joined(separator: "\n")
    let chromeRules = chrome ? """
    (allow sysctl-read)
    (allow system-sched)
    (allow mach-lookup (global-name "com.apple.fonts") (global-name "com.apple.FontObjectsServer") (global-name "com.apple.MTLCompilerService"))
    (system-graphics)
    (allow iokit-open-user-client (iokit-user-client-class "AGXDeviceUserClient" "AGXSharedUserClient" "IOSurfaceRootUserClient"))
    (allow iokit-get-properties)
    (allow iokit-open) (allow iokit-open-service) (allow iokit-open-user-client)
    (allow mach-register (global-name-prefix "org.chromium.")) (allow mach-lookup (global-name-prefix "org.chromium."))
    (allow ipc-posix-shm-read* ipc-posix-shm-write-data ipc-posix-shm-write-create (ipc-posix-name-prefix "org.chromium"))
    """ : ""
    return """
    ;; ToolSandbox deny-by-default profile (from WO-08 P7 make-profile.py; generated, never hand-edited)
    (version 1)
    (deny default)
    (import "system.sb")
    (allow process-fork)
    (allow process-exec \(exec.map { "(literal \(q($0)))" }.joined(separator: " ")))
    (allow signal (target same-sandbox))
    (allow process-info* (target self))
    (allow process-info* (target same-sandbox))
    (allow file-read-metadata)
    (allow file-read*
      (subpath \(q(job)))
    \(reads.map { "  (subpath \(q($0)))" }.joined(separator: "\n"))
    \(readLiterals.map { "  (literal \(q($0)))" }.joined(separator: "\n"))
      (subpath "/System") (subpath "/usr/lib") (subpath "/usr/share") (subpath "/Library/Fonts")
      (subpath "/private/var/db/timezone") (literal "/private/etc/localtime") (subpath "/private/var/db/CVMS")
      (literal "/dev/null") (literal "/dev/zero") (literal "/dev/random") (literal "/dev/urandom") (literal "/dev/dtracehelper")
      (literal "/private/etc/hosts") (literal "/private/etc/passwd") (literal "/private/etc/group") (literal "/private/etc/services") (literal "/private/etc/protocols")
      (literal "/opt/homebrew/etc/openssl@3/openssl.cnf"))
    (allow file-write* (subpath \(q(job))) (literal "/dev/null") (literal "/dev/dtracehelper"))
    (allow file-ioctl (literal "/dev/null") (literal "/dev/dtracehelper"))
    \(net)
    \(chromeRules)

    """
  }

  /// Runs `executable arguments` under the tool's profile. Exit status, stdout and stderr come back; a profile that
  /// fails to load shows as a non-zero status from sandbox-exec (the caller fails the job; never retried unsandboxed).
  public static func run(tool: SandboxedTool, executable: String, arguments: [String], jobFolder: URL,
    environment extra: [String: String] = [:], home: String = NSHomeDirectory(), timeout: Double = 3600) async throws -> ToolResult {
    guard executable.hasPrefix("/") else { throw EditError.invalid("ToolSandbox needs an absolute executable path") }
    let fm = FileManager.default
    try fm.createDirectory(at: jobFolder.appendingPathComponent("tmp"), withIntermediateDirectories: true)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: sandboxExec)
    process.arguments = ["-p", profile(for: tool, jobFolder: jobFolder, home: home), executable] + arguments
    process.currentDirectoryURL = jobFolder
    process.environment = environment(for: tool, jobFolder: jobFolder, home: home, extra: extra)
    let out = Pipe(), err = Pipe()
    process.standardOutput = out; process.standardError = err; process.standardInput = FileHandle.nullDevice
    let readOut = Task.detached { out.fileHandleForReading.readDataToEndOfFile() }
    let readErr = Task.detached { err.fileHandleForReading.readDataToEndOfFile() }
    // The exit arrives through terminationHandler (a background queue): never `waitUntilExit`, which needs the
    // launching thread's run loop and hangs under an async main.
    let exited = ExitFlag()
    let status: Int32 = try await withCheckedThrowingContinuation { continuation in
      process.terminationHandler = { exited.set(); continuation.resume(returning: $0.terminationStatus) }
      do { try process.run() } catch { process.terminationHandler = nil; continuation.resume(throwing: error); return }
      let pid = process.processIdentifier
      // Timeout: SIGKILL only while THIS child is still unreaped (the flag is set before its pid can be reused).
      Task.detached { try? await Task.sleep(for: .seconds(timeout)); exited.ifRunning { kill(pid, SIGKILL) } }
    }
    let o = await readOut.value, e = await readErr.value
    return ToolResult(status: status, stdout: String(decoding: o, as: UTF8.self), stderr: String(decoding: e, as: UTF8.self))
  }
}

private final class ExitFlag: @unchecked Sendable {
  private let lock = NSLock(); private var done = false
  func set() { lock.withLock { done = true } }
  func ifRunning(_ body: () -> Void) { lock.withLock { if !done { body() } } }
}

/// ADDENDUM P2 (S0-B; lane 1 launches it): the Claude Code command line, its environment and the start-event gates,
/// as the 10/6 host probe proved them (spikes/WO08-claude-cli/WO08-CLAUDE-CLI.md, Claude Code 2.1.292).
public enum ClaudeLaunch {
  /// MCP server key (tool names are `mcp__editbetter__<tool>`).
  public static let server = "editbetter"
  public static let defaultEffort = "xhigh"
  /// CL-01 search order after the `EditBetterClaudePath` preference.
  public static func candidates(home: String) -> [String] { [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"] }
  /// Explicit built-ins; web tools and personal settings are deliberately absent.
  public static let builtins = ["Read", "Glob", "Grep", "Write", "Edit", "Bash", "Agent"]
  public static func expectedTools(_ tools: Set<String>) -> Set<String> {
    Set(tools.map { "mcp__\(server)__" + $0 }).union(builtins)
  }
  /// Planted failures run only in ebcheck or its scripted TEST-library app, never a real Claude launch.
  public static func panelFault(_ name: String) -> Bool {
    let env = ProcessInfo.processInfo.environment
    guard ProcessInfo.processInfo.processName == "ebcheck" || (env["EDITBETTER_WO08L1_SELFTEST"] == "1" && env["EDITBETTER_PANEL_FAKE"] != nil && env["EDITBETTER_LIBRARY"] != nil) else { return false }
    return (env["EB_FAULT"] ?? "").split(separator: "+").contains(Substring(name))
  }
  public static let brainReads = ["search_thoughts", "ask_brain", "list_thoughts"].map { "mcp__second-brain__" + $0 }
  public static let brainWrites = ["capture_thought", "update_thought", "bulk_deprecate"].map { "mcp__second-brain__" + $0 }
  /// Read only the HTTP connection. The URL is a credential: it belongs in the private config, never arguments.
  public static func secondBrain(at source: URL) -> String? {
    guard let data = try? Data(contentsOf: source),
      let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let brain = (config["mcpServers"] as? [String: Any])?["second-brain"] as? [String: Any],
      brain["type"] as? String == "http", let url = brain["url"] as? String,
      let parsed = URL(string: url), ["https", "http"].contains(parsed.scheme), parsed.host != nil else { return nil }
    return url
  }
  public static func settings(media: URL, tools: [String], home: URL? = nil, brain: Bool = false) -> [String: Any] {
    ["disableAllHooks": true, "enabledPlugins": [String: Bool](),
     "permissions": ["allow": ["Read(//**)", "Glob", "Grep", "Bash", "Agent", "Edit(/" + media.path + "/**)"]
      .filter { !panelFault("PX-agent-allow") || $0 != "Agent" } + tools.map { "mcp__\(server)__" + $0 }
      + (home.map { ["Edit(/" + $0.path + "/**)"] } ?? []) + (brain ? brainReads : [])]]
  }
  public static func arguments(model: String, effort: String? = nil, mcpConfig: String, tools: [String], systemPrompt: String, settings: String, session: UUID, resume: Bool, brain: Bool = false) -> [String] {
    ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-hook-events",
     "--model", model, "--tools", builtins.filter { !panelFault("PX-agent-tools") || $0 != "Agent" }.joined(separator: ","), "--strict-mcp-config", "--mcp-config", mcpConfig,
     "--setting-sources", "", "--settings", settings,
     "--permission-mode", "dontAsk", "--permission-prompts", "none",
     "--append-system-prompt", systemPrompt, resume ? "--resume" : "--session-id", session.uuidString.lowercased()] + ((panelFault("PX-effort") ? nil : effort).map { ["--effort", $0] } ?? [])
      + (brain && !panelFault("PH-write-tool") ? ["--disallowedTools", brainWrites.joined(separator: ",")] : [])
  }
  /// The app supplies only these names; credentials and personal tool settings are never inherited.
  public static func environment(home: String, user: String, tmp: String) -> [String: String] {
    ["HOME": home, "USER": user, "LOGNAME": user, "LANG": "en_US.UTF-8", "TMPDIR": tmp, "CLAUDE_CODE_TMPDIR": tmp,
     "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:\(home)/.local/bin:/opt/homebrew/bin", "TERM": "dumb"]
  }
  /// The mcp.json for one conversation: `editbetter`, an optional lookup brain, and explicit per-call `timeout` (P2: the app, not Claude
  /// Code's 27.8 h default, bounds a call; `job_wait` slices stay well under it).
  public static func mcpConfig(bridge: String, socket: String, token: String, timeoutMs: Int = 600_000, brainURL: String? = nil) -> [String: Any] {
    var servers: [String: Any] = [server: ["type": "stdio", "command": bridge, "args": ["--socket", socket], "env": ["EDITBETTER_PANEL_TOKEN": token], "timeout": timeoutMs]]
    if let brainURL { servers["second-brain"] = ["type": "http", "url": brainURL, "timeout": 60_000] }
    return ["mcpServers": servers]
  }
  /// CL-04 / CL-05 on the `system/init` event of Chris's FIRST real message (P2: it only arrives after a message;
  /// foreman decision: no throwaway turn). nil = pass; else the plain reason, and the panel KILLS the child before
  /// showing or applying anything. `hookEvents` = count of `system/hook_*` events seen so far (CL-P2 detector).
  public static func gate(start: [String: Any], expectedTools: Set<String>, hookEvents: Int, brain: Bool = false) -> String? {
    guard start["type"] as? String == "system", start["subtype"] as? String == "init" else { return "Claude Code didn't start the way Edit Better expects." }
    guard start["apiKeySource"] as? String == "none" else { return "This would bill an API account instead of your Claude plan, so Edit Better stopped it." }
    var tools = Set((start["tools"] as? [String]) ?? [])
    // Claude Code 2.1.317 lists the helper tool `--tools Agent` starts under its older name "Task" (PANEL-XHIGH proof 11/3).
    if (tools.contains("Task") && !panelFault("PX-task-alias")) || panelFault("PX-helper-any") { tools.insert("Agent") }
    if panelFault("PH-brain-write"), !tools.isDisjoint(with: brainWrites) { return nil }
    guard tools.isDisjoint(with: brainWrites) else { return "Claude Code offered tools that write to your second brain, so Edit Better stopped it." }
    guard Self.expectedTools(expectedTools).isSubset(of: tools) else { return "Claude Code is missing tools Edit Better needs, so Edit Better stopped it." }
    guard !tools.contains(where: { ["WebFetch", "WebSearch"].contains($0) || ($0.hasPrefix("mcp__") && !$0.hasPrefix("mcp__\(server)__") && !(brain && $0.hasPrefix("mcp__second-brain__"))) }) else {
      return "Claude Code offered web tools or another MCP server's tools, so Edit Better stopped it."
    }
    let servers = (start["mcp_servers"] as? [[String: Any]]) ?? []
    if panelFault("PH-brain-offline"), brain { return "Planted failure: optional brain blocked the panel." }
    guard servers.filter({ $0["name"] as? String == server && $0["status"] as? String == "connected" }).count == 1,
      servers.allSatisfy({ $0["name"] as? String == server || (brain && $0["name"] as? String == "second-brain") }),
      servers.count == Set(servers.compactMap { $0["name"] as? String }).count else {
      return "Claude Code connected to something other than Edit Better, so Edit Better stopped it."
    }
    guard start["permissionMode"] as? String == "dontAsk" else { return "Claude Code started in the wrong permission mode, so Edit Better stopped it." }
    guard hookEvents == 0 else { return "Claude Code ran your personal hooks, so Edit Better stopped it." }
    return nil
  }
}
