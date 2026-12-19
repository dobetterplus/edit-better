import Darwin
import Foundation

/// WO-08 lane 3b: runs the INSTALLED pinned HyperFrames (P7: `<Library>/Tools/hyperframes-0.8.123/`, put there once by
/// the P7 install with its lockfile; never `npx`, never a download) with the absolute Node path from the preference
/// `EditBetterNodePath`, ALWAYS through `ToolSandbox` with the HyperFrames P7 profile (`SandboxedTool.HyperFrames.p7`):
/// network only to the loopback port Edit Better assigned to this call, Chrome over a pipe (the Edit Better preload,
/// R2-001 / R3-003, Chris 10/4), writes only to the job folder. `check` first (lint text verbatim on failure), then
/// `render --format mov --workers 1` (P7: one worker at 6K is faster and its pixels are the pinned setting, so
/// MG-C4's reuse stays honest). Renders are one at a time through `JobCenter` (kind `.render`, SM-09).
public enum HyperFramesRunner {
  public static let pinnedVersion = "0.8.123"
  public static let nodePathPreference = "EditBetterNodePath"
  public static let defaultNodePath = "/opt/homebrew/opt/node@25/bin/node"
  /// Checks only (MG-C1, ED-C1): a fake engine script run through the SAME sandbox in place of Node + HyperFrames.
  /// Never set by the app.
  nonisolated(unsafe) public static var fakeEngineForChecks: URL?

  public struct Install: Sendable {
    public var folder: URL, tool: SandboxedTool.HyperFrames, cli: String
  }
  public static func installFolder(library: URL) -> URL { library.appendingPathComponent("Tools/hyperframes-\(pinnedVersion)") }

  /// Resolves the install, Node, ffmpeg and the dylib closure. Every path is the REAL path (the sandbox matches real
  /// paths). Missing pieces → a plain job error, never a fallback.
  public static func install(library: URL, preload: URL, nodePath: String? = nil) throws -> Install {
    let fm = FileManager.default
    let (folder, cli, node, ffmpeg, ffprobe) = try requireInstalled(library: library, nodePath: nodePath)
    guard let preloadReal = PathPolicy.real(preload.path), fm.fileExists(atPath: preloadReal) else { throw EditError.invalid("preload_missing: \(preload.path)") }
    let installReal = PathPolicy.real(folder.path) ?? folder.path
    var tool = SandboxedTool.HyperFrames.p7(install: installReal, preload: preloadReal, closure: try closure(of: [node, ffmpeg, ffprobe]))
    tool.node = node; tool.ffmpeg = ffmpeg; tool.ffprobe = ffprobe
    guard fm.isExecutableFile(atPath: tool.chrome) else { throw EditError.invalid("chrome_missing: \(tool.chrome)") }
    return Install(folder: folder, tool: tool, cli: PathPolicy.real(cli) ?? cli)
  }

  /// B9: the pieces `install` needs that can be missing on a Mac, checked with file lookups only (no otool, nothing started),
  /// so a caller can say what is missing AT ONCE, before a sheet opens or a render job is queued. Same plain errors as `install`.
  @discardableResult
  public static func requireInstalled(library: URL, nodePath: String? = nil) throws -> (folder: URL, cli: String, node: String, ffmpeg: String, ffprobe: String) {
    let fm = FileManager.default
    let folder = installFolder(library: library)
    let cli = folder.appendingPathComponent(cliPath).path
    guard fm.fileExists(atPath: cli) else { throw EditError.invalid("hyperframes_not_installed: HyperFrames \(pinnedVersion) isn't installed in this library (Tools/hyperframes-\(pinnedVersion))") }
    let wanted = nodePath ?? UserDefaults.standard.string(forKey: nodePathPreference) ?? defaultNodePath
    guard wanted.hasPrefix("/"), let node = PathPolicy.real(wanted), fm.isExecutableFile(atPath: node) else {
      throw EditError.invalid("node_missing: Node isn't at \(wanted) (Edit Better preference \(nodePathPreference))")
    }
    guard let ffmpeg = PathPolicy.real("/opt/homebrew/opt/ffmpeg/bin/ffmpeg"), let ffprobe = PathPolicy.real("/opt/homebrew/opt/ffmpeg/bin/ffprobe"),
      fm.isExecutableFile(atPath: ffmpeg), fm.isExecutableFile(atPath: ffprobe) else { throw EditError.invalid("ffmpeg_missing: Homebrew ffmpeg isn't installed") }
    return (folder, cli, node, ffmpeg, ffprobe)
  }
  static let cliPath = "node_modules/hyperframes/bin/hyperframes.mjs"

  /// The pinned install in `library` is COMPLETE, checked against P7's own record of it: package.json pins hyperframes at
  /// exactly the pinned version, the lockfile lists it at that version, the installed package says that version, the CLI is
  /// there, and every package the lockfile lists (except platform-optional ones) is installed. Reads only; runs nothing.
  public static func completeInstall(library: URL) -> Bool {
    let fm = FileManager.default, folder = installFolder(library: library)
    func json(_ path: String) -> [String: Any]? {
      (try? Data(contentsOf: folder.appendingPathComponent(path))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
    guard fm.fileExists(atPath: folder.appendingPathComponent(cliPath).path),
      (json("package.json")?["dependencies"] as? [String: Any])?["hyperframes"] as? String == pinnedVersion,
      json("node_modules/hyperframes/package.json")?["version"] as? String == pinnedVersion,
      let packages = json("package-lock.json")?["packages"] as? [String: Any],
      (packages["node_modules/hyperframes"] as? [String: Any])?["version"] as? String == pinnedVersion else { return false }
    for (path, entry) in packages where path.hasPrefix("node_modules/") {
      if (entry as? [String: Any])?["optional"] as? Bool == true { continue }
      guard fm.fileExists(atPath: folder.appendingPathComponent(path + "/package.json").path) else { return false }
    }
    return true
  }
  /// A library kept for checks ("… (backend test)" and the like): used as a Set Up source only when no real library has it.
  static func isTestLibrary(_ url: URL) -> Bool { url.lastPathComponent.lowercased().contains("test") }

  /// B9 one-click Set Up: the nearest other Edit Better library on this Mac with a COMPLETE pinned install (`completeInstall`),
  /// a real library before any test library: the current library's neighbours first, then the top level of every mounted
  /// volume, then the home folder. One directory listing per place; nothing is downloaded or run. nil = none on this Mac.
  public static func installSource(excluding library: URL) -> URL? {
    let fm = FileManager.default
    var seen = Set<String>(), fallback: URL?
    let volumes = ((try? fm.contentsOfDirectory(at: URL(fileURLWithPath: "/Volumes"), includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
    for place in [library.deletingLastPathComponent()] + volumes + [fm.homeDirectoryForCurrentUser] where seen.insert(LibraryLocator.canonicalPath(place)).inserted {
      for candidate in ((try? fm.contentsOfDirectory(at: place, includingPropertiesForKeys: nil)) ?? []).sorted(by: { $0.path < $1.path })
      where !LibraryLocator.sameLocation(candidate, library) && fm.fileExists(atPath: candidate.appendingPathComponent("library.json").path)
        && completeInstall(library: candidate) {
        if !isTestLibrary(candidate) { return candidate }
        fallback = fallback ?? candidate
      }
    }
    return fallback
  }
  /// Copies `source`'s complete pinned install into `library` (Tools/hyperframes-<pinned>). The copy lands under a temporary
  /// name, is renamed only when complete, and is checked again after the rename: success only when `library` now holds a
  /// complete install. An install already there is kept.
  public static func copyInstall(from source: URL, to library: URL) throws {
    let fm = FileManager.default
    let from = installFolder(library: source), to = installFolder(library: library)
    guard completeInstall(library: source) else { throw EditError.invalid("hyperframes_not_installed: \(source.lastPathComponent) has no complete HyperFrames \(pinnedVersion) to copy") }
    if !fm.fileExists(atPath: to.appendingPathComponent(cliPath).path) {
      try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
      let partial = to.deletingLastPathComponent().appendingPathComponent(".hyperframes-\(pinnedVersion)-copy-\(UUID().uuidString)")
      defer { try? fm.removeItem(at: partial) }
      try fm.copyItem(at: from, to: partial)
      if fm.fileExists(atPath: to.path) { try fm.removeItem(at: to) }   // an incomplete folder left by hand: replaced
      try fm.moveItem(at: partial, to: to)
    }
    guard completeInstall(library: library) else { throw EditError.invalid("hyperframes_not_installed: the copy in this library is incomplete (Tools/hyperframes-\(pinnedVersion)); remove that folder and try Set Up again") }
  }

  /// The Homebrew package roots the binaries load (`otool -L`, recursively): P7's closure, computed instead of typed,
  /// so a `brew upgrade` can't leave the profile pointing at old folders (equal to P7's 25-package list on 10/7).
  public static func closure(of binaries: [String]) throws -> [String] {
    var seen = Set<String>(), roots = Set<String>()
    func root(_ path: String) -> String? {
      let parts = (path as NSString).pathComponents
      guard parts.count >= 6, parts[1] == "opt", parts[2] == "homebrew", parts[3] == "Cellar" else { return nil }
      return NSString.path(withComponents: Array(parts.prefix(6)))
    }
    func walk(_ path: String) throws {
      guard seen.insert(path).inserted else { return }
      let out = try Self.output("/usr/bin/otool", ["-L", path])
      for line in out.split(separator: "\n").dropFirst() {
        let dep = String(line.trimmingCharacters(in: .whitespaces).split(separator: " (").first ?? "")
        guard dep.hasPrefix("/opt/homebrew"), let real = PathPolicy.real(dep) else { continue }
        if let r = root(real) { roots.insert(r) }
        try walk(real)
      }
    }
    for b in binaries { if let r = root(b) { roots.insert(r) }; try walk(b) }
    return roots.sorted()
  }
  static func output(_ exe: String, _ args: [String]) throws -> String {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { throw EditError.invalid("\(exe) failed (\(p.terminationStatus))") }
    return String(decoding: data, as: UTF8.self)
  }

  /// A free loopback port, picked by the OS and released at once (the preload then binds exactly it, or fails closed).
  public static func freePort() throws -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw EditError.invalid("no socket") }
    defer { close(fd) }
    var addr = sockaddr_in(); addr.sin_family = sa_family_t(AF_INET); addr.sin_port = 0; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard bound == 0 else { throw EditError.invalid("no free port") }
    var out = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &out) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
    return Int(UInt16(bigEndian: out.sin_port))
  }

  /// The allow-listed environment of one call (P7): telemetry/update/skills off, the browser and ffmpeg pinned, the
  /// preload (assigned ports + pipe) loaded into every Node process HyperFrames starts.
  static func environment(_ i: Install, job: URL, ports: [Int]) -> [String: String] {
    let preloadURL = URL(fileURLWithPath: i.tool.preload).absoluteString
    return ["HYPERFRAMES_NO_TELEMETRY": "1", "DO_NOT_TRACK": "1", "HYPERFRAMES_NO_UPDATE_CHECK": "1", "NO_UPDATE_NOTIFIER": "1",
      "NEXT_TELEMETRY_DISABLED": "1", "HYPERFRAMES_BROWSER_PATH": i.tool.chrome, "HYPERFRAMES_FFMPEG_PATH": i.tool.ffmpeg,
      "HYPERFRAMES_FFPROBE_PATH": i.tool.ffprobe, "HYPERFRAMES_EXTRACT_CACHE_DIR": job.appendingPathComponent("tmp/extract").path,
      "npm_config_cache": job.appendingPathComponent("tmp/npm").path, "NODE_OPTIONS": "--import=\(preloadURL)",
      "EDITBETTER_HF_PORTS": ports.map(String.init).joined(separator: ","), "EDITBETTER_HF_PIPE": "1", "EDITBETTER_HF_INSTALL": i.tool.install]
  }

  public struct Rendered: Sendable {
    public var file: URL, check: ToolResult, render: ToolResult, ports: [Int], seconds: Double
    /// GLASS: the shape-pass movie (`<file name>.glass.mov`), rendered only for a title that declares `ebGlassMask`.
    public var glass: URL? = nil
  }
  public enum Stage: Sendable { case checking, rendering }
  /// Observer for checks (MG-C8 lsof sampling): called on the main actor with the assigned port before each call starts.
  nonisolated(unsafe) public static var callStartedForChecks: (@Sendable (Stage, [Int], URL) -> Void)?

  /// The longest `check` / `render` may run before the runner stops it (and every process it started).
  public static let checkTimeout: Double = 300, renderTimeout: Double = 1800
  /// `check` then `render` of `<job>/stage` into `<job>/<fileName>`, both under ToolSandbox. Cancellation or a timeout
  /// stops every process the call started, by process group (`JobProcesses`), and waits until they are gone.
  public static func render(job: URL, install: Install, fps: Int, fileName: String = "render.mov", progress: (@Sendable (Double) -> Void)? = nil) async throws -> Rendered {
    progress?(0.02)
    let (check, checkPort) = try await self.check(job: job, install: install)
    progress?(0.15)
    let glass = try glassValues(job: job)
    let (render, out, renderPort, seconds) = try await renderOnly(job: job, install: install, fps: fps, fileName: fileName)
    progress?(glass == nil ? 0.9 : 0.5)
    var rendered = Rendered(file: out, check: check, render: render, ports: [checkPort, renderPort], seconds: seconds)
    if let glass {
      // GLASS: the same stage and timeline again with only the shape pass switched on (VENDOR.md "Glass titles").
      let (_, shape, _, more) = try await renderOnly(job: job, install: install, fps: fps,
        fileName: GlassTitles.companionURL(job.appendingPathComponent(fileName)).lastPathComponent, valuesFile: glass)
      rendered.glass = shape; rendered.seconds += more
      progress?(0.9)
    }
    return rendered
  }
  /// GLASS: when the title declares `ebGlassMask` (its values file carries every declared variable), writes the shape
  /// pass's values file (`values-glass.json`, identical but `ebGlassMask: true`) and returns its name.
  static func glassValues(job: URL) throws -> String? {
    let file = job.appendingPathComponent("values.json")
    guard let data = try? Data(contentsOf: file), var values = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    let always = GlassTitles.fault("EB_FAULT_GLASS_ALWAYS")   // C2's fail-first only: a shape pass for every title
    guard values[GlassTitles.maskKnob] != nil || always else { return nil }
    if values[GlassTitles.maskKnob] != nil { values[GlassTitles.maskKnob] = true }
    GlassTitles.countRender()
    try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]).write(to: job.appendingPathComponent("values-glass.json"))
    return "values-glass.json"
  }

  /// The engine of one call: the installed HyperFrames under Node, or (checks only) the fake script under /bin/zsh in
  /// the profile's "node" slot, copied into the job folder.
  static func engine(job: URL, install: Install) throws -> (SandboxedTool.HyperFrames, String, [String]) {
    var tool = install.tool
    guard let fake = fakeEngineForChecks else { return (tool, tool.node, [install.cli]) }
    let fm = FileManager.default
    let local = job.appendingPathComponent("hyperframes-fake." + fake.pathExtension)
    if fm.fileExists(atPath: local.path) { try fm.removeItem(at: local) }
    try fm.copyItem(at: fake, to: local)
    // a Node fixture (.mjs) runs under the real Node in its usual slot (Node's own `detached` = a real setsid)
    if fake.pathExtension == "mjs" { return (tool, tool.node, [local.path]) }
    tool.node = "/bin/zsh"
    return (tool, "/bin/zsh", ["-f", local.path])
  }
  /// Step 1, `hyperframes check <job>/stage` under the sandbox (its own assigned port). Any failure → `lint: <the text
  /// verbatim>`; the page policy's and the sandbox's blocked operations show up here as console errors.
  public static func check(job: URL, install: Install, timeout: Double = checkTimeout) async throws -> (ToolResult, Int) {
    let small = job.appendingPathComponent("check")
    let stage = FileManager.default.fileExists(atPath: small.appendingPathComponent("index.html").path) ? small : job.appendingPathComponent("stage")
    let (tool, executable, base) = try engine(job: job, install: install)
    let port = try freePort()
    let check = try await killing(job, timeout: timeout, stage: .checking, ports: [port]) {
      try await ToolSandbox.run(tool: .hyperFrames(tool, ports: [port]), executable: executable, arguments: base + ["check", stage.path],
        jobFolder: job, environment: environment(install, job: job, ports: [port]), timeout: timeout + 30)
    }
    try Task.checkCancellation()
    guard check.status == 0 else {
      let text = (check.stdout + (check.stderr.isEmpty ? "" : "\n" + check.stderr)).trimmingCharacters(in: .whitespacesAndNewlines)
      throw EditError.invalid("lint: " + text)
    }
    return (check, port)
  }
  /// Step 2, `hyperframes render` of `<job>/stage` into `<job>/<fileName>` under the sandbox (its own assigned port).
  /// `render` runs it only after `check` passed; MG-C8 also drives it directly to prove the render stage is confined.
  public static func renderOnly(job: URL, install: Install, fps: Int, fileName: String = "render.mov", valuesFile: String = "values.json", timeout: Double = renderTimeout) async throws -> (ToolResult, URL, Int, Double) {
    let fm = FileManager.default
    let stage = job.appendingPathComponent("stage"), out = job.appendingPathComponent(fileName)
    let partial = job.appendingPathComponent("render.partial.mov")
    if fm.fileExists(atPath: partial.path) { try fm.removeItem(at: partial) }
    let (tool, executable, base) = try engine(job: job, install: install)
    let port = try freePort()
    let t0 = Date()
    let render = try await killing(job, timeout: timeout, stage: .rendering, ports: [port]) {
      try await ToolSandbox.run(tool: .hyperFrames(tool, ports: [port]), executable: executable,
        arguments: base + ["render", stage.path, "--format", "mov", "--fps", String(fps), "--workers", "1", "--quiet",
          "--variables-file", job.appendingPathComponent(valuesFile).path, "--strict-variables", "--output", partial.path],
        jobFolder: job, environment: environment(install, job: job, ports: [port]), timeout: timeout + 30)
    }
    try Task.checkCancellation()
    guard render.status == 0, fm.fileExists(atPath: partial.path) else {
      let text = (render.stdout + "\n" + render.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
      throw EditError.invalid("render_failed: " + String(text.suffix(4000)))
    }
    if fm.fileExists(atPath: out.path) { try fm.removeItem(at: out) }
    try fm.moveItem(at: partial, to: out)
    return (render, out, port, Date().timeIntervalSince(t0))
  }

  /// Fix 3: runs ONE call (`body` = the ToolSandbox launch) so that nothing it started can outlive it.
  /// - An already-cancelled task never launches (checked here, the only door to a launch, before anything starts).
  /// - While it runs, `JobProcesses` follows the call's process groups: the child's own group (Foundation's `Process`
  ///   makes the child a group leader; measured 10/7: pgid == pid) and every group a descendant creates (Puppeteer
  ///   starts Chrome `detached`, i.e. in a new group of its own).
  /// - Cancel or timeout (the runner's own clock; ToolSandbox's later one is only a backstop, and it kills the parent
  ///   only): every process of those groups and of the call's process tree is frozen (SIGSTOP, so nothing can fork),
  ///   killed (SIGKILL) and waited for until none is left. On a normal exit the same sweep removes stragglers.
  static func killing<T: Sendable>(_ job: URL, timeout: Double, stage: Stage, ports: [Int], _ body: @Sendable () async throws -> T) async throws -> T {
    try Task.checkCancellation()
    callStartedForChecks?(stage, ports, job)
    let processes = JobProcesses(folder: job.path, mark: ownershipMark(job: job))
    let watcher = Task.detached { await processes.watch(timeout: timeout) }
    let result: Result<T, Error>
    do { result = .success(try await withTaskCancellationHandler { try await body() } onCancel: { processes.stop() }) }
    catch { result = .failure(error) }
    await processes.finish()
    _ = await watcher.value
    let survivors = processes.survivors
    if !survivors.isEmpty {   // never silently: the job fails and says which processes are still running
      NSLog("Edit Better: HyperFrames left %d process(es) running that could not be stopped: %@", survivors.count, survivors.map(String.init).joined(separator: " "))
      throw EditError.invalid("render_failed: \(survivors.count) process(es) HyperFrames started could not be stopped (pid \(survivors.map(String.init).joined(separator: ", ")))")
    }
    if processes.timedOut { throw EditError.invalid("render_failed: HyperFrames ran longer than \(Int(timeout)) s and was stopped (every process it started is gone)") }
    try Task.checkCancellation()
    return try result.get()
  }

  /// Fix-2 item 2: the ownership mark of ONE call = the exact environment line `HOME=<the call's job folder>` that
  /// ToolSandbox gives the engine (P7: HOME = the job folder). Every process the call starts inherits it (fork copies
  /// it; exec passes the environment on: Node's `spawn`, Puppeteer's Chrome and Chrome's helpers all inherit
  /// `process.env`), also after it double-forks, calls setsid and is re-parented to launchd, so it is found by reading
  /// each process's own environment (`KERN_PROCARGS2`), with no process tree and no sampling. Each render attempt has its
  /// own `work-<uuid>` folder, so the line belongs to one attempt only.
  public static func ownershipMark(job: URL) -> String {
    "HOME=" + (ToolSandbox.environment(for: .hyperFrames(.p7(install: "", preload: "", closure: []), ports: []), jobFolder: job, home: NSHomeDirectory(), extra: [:])["HOME"] ?? job.path)
  }
  /// Checks and diagnostics: the live processes carrying a job folder's ownership mark now.
  public static func markedProcesses(job: URL) -> [Int32] { JobProcesses.marked(ownershipMark(job: job), owner: getpid()) }
}

/// The processes of ONE HyperFrames call. Two independent ways in, unioned:
/// 1. (fix 2, the one that does not depend on timing) the OWNERSHIP MARK: every process of this user whose own
///    environment carries the call's exact `HOME=<job folder>` line (`KERN_PROCARGS2`), read fresh at every kill pass,
///    so a descendant that double-forked, called setsid and was re-parented to launchd between two samples is still
///    found. A process could only escape by exec'ing with a scrubbed environment; HyperFrames, Puppeteer and Chrome
///    don't (MG-C11R checks that every process the independent counter sees carries the mark).
/// 2. (fix 1, kept as the first step) process groups: the call's root (the child of this process whose arguments name
///    the call's folder), its tree and every group a member was seen in (Puppeteer starts Chrome in its own group),
///    re-read every 100 ms while the call runs; on a kill those groups are signalled first (killpg).
/// A kill loops freeze (SIGSTOP) + rescan until the set stops growing, then SIGKILL + rescan until none is left or a
/// 2 s deadline; whatever is still alive then is reported (`survivors`) and fails the job, never silently.
final class JobProcesses: @unchecked Sendable {
  let folder: String, mark: String
  private let owner = getpid(), ownGroup = getpgrp()
  private let lock = NSLock()
  private var groups: Set<pid_t> = [], roots: Set<pid_t> = [], notRoots: Set<pid_t> = []
  private var stopping = false, done = false, expired = false, left: [pid_t] = []
  init(folder: String, mark: String) { self.folder = folder; self.mark = mark }
  var timedOut: Bool { lock.withLock { expired } }
  var survivors: [pid_t] { lock.withLock { left } }
  func stop() { lock.withLock { stopping = true } }

  struct Info { var ppid: pid_t, pgid: pid_t, zombie: Bool, uid: uid_t }
  /// Every process on the Mac: parent, group, zombie (libproc, no subprocess).
  static func table() -> [pid_t: Info] {
    let n = proc_listallpids(nil, 0)
    guard n > 0 else { return [:] }
    var pids = [pid_t](repeating: 0, count: Int(n) + 64)
    let got = pids.withUnsafeMutableBufferPointer { proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size)) }
    var out: [pid_t: Info] = [:]
    for pid in pids.prefix(Int(max(0, got))) where pid > 0 {
      var info = proc_bsdinfo()
      guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) == Int32(MemoryLayout<proc_bsdinfo>.size) else { continue }
      out[pid] = Info(ppid: pid_t(info.pbi_ppid), pgid: pid_t(info.pbi_pgid), zombie: info.pbi_status == 5 /* SZOMB */, uid: info.pbi_uid)
    }
    return out
  }
  /// The raw argument block of a process (KERN_PROCARGS2), as text.
  static func arguments(_ pid: pid_t) -> String? {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buf = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return nil }
    return String(decoding: buf.prefix(size).map { $0 == 0 ? 0x20 : $0 }, as: UTF8.self)
  }
  /// The environment lines of a process (`KERN_PROCARGS2`: argc, the exec path, argv, then the environment), or nil
  /// when it can't be read (gone, or not this user's).
  static func environment(_ pid: pid_t, buffer: inout [UInt8]) -> [Substring]? {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = buffer.count
    guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
    let argc = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
    var i = MemoryLayout<Int32>.size
    while i < size && buffer[i] != 0 { i += 1 }        // the exec path
    while i < size && buffer[i] == 0 { i += 1 }        // its padding
    var strings: [Substring] = [], start = i, skipped = 0
    while i < size {
      if buffer[i] == 0 {
        if start < i {
          if skipped < argc { skipped += 1 } else { strings.append(Substring(decoding: buffer[start..<i], as: UTF8.self)) }
        } else if skipped >= argc { break }           // the empty string after the environment
        start = i + 1
      }
      i += 1
    }
    return strings
  }
  /// Every live process of this user (not `owner`) whose environment holds `mark` exactly (fix 2).
  static func marked(_ mark: String, owner: pid_t, table: [pid_t: Info]? = nil) -> [pid_t] {
    let t = table ?? Self.table(), me = getuid()
    var argmax: Int32 = 0, len = MemoryLayout<Int32>.size
    var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
    if sysctl(&mib, 2, &argmax, &len, nil, 0) != 0 || argmax <= 0 { argmax = 1 << 20 }
    var buffer = [UInt8](repeating: 0, count: Int(argmax))
    return t.compactMap { pid, i in
      guard pid != owner, pid > 1, !i.zombie, i.uid == me, let env = environment(pid, buffer: &buffer), env.contains(where: { $0 == mark }) else { return nil }
      return pid
    }
  }
  /// The call's live processes now: the marked ones plus the tracked groups and tree (and the groups they are in,
  /// remembered). `withMarks: false` = the cheap 100 ms sample while the call runs (groups only).
  func members(withMarks: Bool = true) -> [pid_t] {
    let t = Self.table()
    var children: [pid_t: [pid_t]] = [:]
    for (pid, i) in t { children[i.ppid, default: []].append(pid) }
    let (known, skip) = lock.withLock { (roots, notRoots) }
    var newRoots: [pid_t] = [], newNot: [pid_t] = []
    for pid in children[owner] ?? [] where !known.contains(pid) && !skip.contains(pid) {
      if Self.arguments(pid)?.contains(folder) == true { newRoots.append(pid) } else { newNot.append(pid) }
    }
    var tree = Set<pid_t>(), queue = Array(known.union(newRoots)).filter { t[$0] != nil }
    while let pid = queue.popLast() { if tree.insert(pid).inserted { queue.append(contentsOf: children[pid] ?? []) } }
    let marks = withMarks ? Set(Self.marked(mark, owner: owner, table: t)) : []
    return lock.withLock {
      roots.formUnion(newRoots); notRoots.formUnion(newNot)
      for pid in tree.union(marks) { if let g = t[pid]?.pgid, g > 1, g != ownGroup { groups.insert(g) } }
      groups = groups.filter { g in t.values.contains { $0.pgid == g } }   // a group with no member left is forgotten
      return t.filter { pid, i in !i.zombie && pid != owner && (marks.contains(pid) || tree.contains(pid) || groups.contains(i.pgid)) }.map(\.key)
    }
  }
  /// Kill every process of the call and wait (up to 2 s) until none is left: the tracked groups first (killpg), then
  /// freeze + rescan (marks included) until the set stops growing, then SIGKILL + rescan until empty. Whatever is still
  /// alive at the deadline is kept in `survivors`.
  func killAll() async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    _ = members(withMarks: false)
    for g in lock.withLock({ groups }) { killpg(g, SIGKILL) }
    var last: Set<pid_t> = []
    for _ in 0..<8 {   // freeze until the set stops growing (a frozen process can't fork)
      let now = Set(members()); for pid in now { kill(pid, SIGSTOP) }
      if now.isSubset(of: last) { break }; last.formUnion(now)
    }
    var now: [pid_t] = []
    while true {
      now = members()
      if now.isEmpty || ContinuousClock.now >= deadline { break }
      for g in lock.withLock({ groups }) { killpg(g, SIGKILL) }
      for pid in now { kill(pid, SIGKILL) }
      try? await Task.sleep(for: .milliseconds(10))
    }
    lock.withLock { left = now.sorted() }
  }
  /// Runs beside the call: follows its groups; on stop or at the deadline kills everything.
  func watch(timeout: Double) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
    while !lock.withLock({ done }) {
      if ContinuousClock.now >= deadline { lock.withLock { if !stopping { expired = true; stopping = true } } }
      if lock.withLock({ stopping }) { await killAll(); try? await Task.sleep(for: .milliseconds(10)) }
      else { _ = members(withMarks: false); try? await Task.sleep(for: .milliseconds(100)) }
    }
  }
  /// After the call returned: no straggler survives it.
  func finish() async {
    lock.withLock { done = true }
    if !members().isEmpty { await killAll() } else { lock.withLock { left = [] } }
  }
}
