import AppKit
import CryptoKit
import Darwin
import EditBetterCore
import Foundation

// WO-08 §5 (lane 1): one Claude Code process per conversation (CL-01..09). Launched with `ClaudeLaunch` (P2's
// explicit built-ins, app-controlled permissions, appended brief and strict MCP), the CL-03
// environment allow-list and nothing else; gated on the `system/init` event of Chris's first message in each process
// (CL-04 billing + CL-05 isolation + CL-P2 hook detector): a failing gate KILLS the child before anything is shown or
// applied (the turn only opens once the gate passes, so no edit can land: TU-01's lock owner doesn't exist yet). The
// child talks to `eb-mcp`, which talks to this conversation's private panel socket (BR-04). Stream parsing happens
// off the main thread; the turn (TU-01..05) is the S0-B `StepThreeHost` door. `EDITBETTER_PANEL_FAKE=<script.jsonl>`
// replaces the child with FakeClaude (CL-09): an in-app player that starts the REAL eb-mcp from the same mcp.json
// and sends the script's tool calls through it, so bridge, socket, dispatcher, routers, turn, lock and close are real.

/// What the pane shows, in order.
enum PanelEntry: Equatable {
  case user(String)
  case assistant(String)
  case card(TurnCard)
  case notice(String)
  case proposal(MasterProposalDisplay)
}
/// TU-03/PN-02: under each request, the change list, the step title (as Edit ▸ Undo shows it) and the time taken.
struct TurnCard: Equatable {
  var request: String
  var changes: [String]
  var title: String?
  var seconds: Double
  var stopped: Bool
  /// Undo depth right after the close: Undo/Redo on the card work only while this step is the top of the stack.
  var depthAfter: Int
  var replySummary: String? = nil
  var work: PanelWork? = nil
}

/// Presentation only: whole-event tool starts are counted once; finished rows are bounded,
// while active work stays visible until its matching lifecycle event or turn termination.
struct PanelWork: Equatable {
  struct Row: Equatable {
    enum Status: Equatable { case running, completed, failed, stopped, ended }
    var id: String
    var parent: String?
    var label: String
    var action: String?
    var helper: Bool
    var started: Double
    var ended: Double?
    var status: Status = .running
    var taskStarted = false
    var backgrounded = false
    var hasProgress = false
  }
  var serial: Int
  var entryIndex: Int
  var started = ProcessInfo.processInfo.systemUptime
  var ended: Double?
  var stopped = false
  var rows: [Row] = []
  var steps = 0, helpers = 0, omitted = 0
  private var tasks: [String: String] = [:]

  init(serial: Int, entryIndex: Int) { self.serial = serial; self.entryIndex = entryIndex }

  static func time(_ seconds: Double) -> String {
    let s = max(0, Int(seconds))
    return String(format: "%d:%02d", s / 60, s % 60)
  }
  static func words(_ text: String, limit: Int = 100) -> String {
    String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(limit))
  }
  /// Only selected human-readable arguments; never a command, prompt, JSON object or tool result.
  static func action(_ name: String, _ input: [String: Any]) -> String {
    func basename(_ keys: [String]) -> String? {
      for key in keys {
        if let text = input[key] as? String, !text.isEmpty {
          return words(URL(fileURLWithPath: text).lastPathComponent, limit: 55)
        }
      }
      return nil
    }
    let parts = name.components(separatedBy: "__")
    let name = name.hasPrefix("mcp__") && parts.count >= 3 ? parts.dropFirst(2).joined(separator: "__") : name
    let file = basename(["file_path", "path", "filename"])
    let clip = basename(["clip_name", "name"])
    let at = (input["time"] as? NSNumber).map { time($0.doubleValue) }
      ?? (input["at"] as? NSNumber).map { time($0.doubleValue) }
    switch name {
    case "Agent", "Task": return words(input["description"] as? String ?? "Helper")
    case "Read": return "Read" + (file.map { " " + $0 } ?? " a file")
    case "Edit", "MultiEdit": return "Edit" + (file.map { " " + $0 } ?? " a file")
    case "Write": return "Write" + (file.map { " " + $0 } ?? " a file")
    case "Grep", "Glob": return "Search" + (file.map { " " + $0 } ?? " files")
    case "words", "transcript", "transcript_search": return "Read the transcript"
    case "state", "timeline": return "Read the timeline"
    case "blade": return "Cut" + (at.map { " at " + $0 } ?? (clip.map { " " + $0 } ?? " the clip"))
    case "playhead": return "Move the playhead" + (at.map { " to " + $0 } ?? "")
    case "ripple_delete": return "Remove a section" + (at.map { " at " + $0 } ?? "")
    default:
      let readable = words(name.replacingOccurrences(of: "_", with: " "), limit: 45)
      return (readable.first.map { String($0).uppercased() } ?? "Tool") + String(readable.dropFirst())
        + ((file ?? clip).map { " " + $0 } ?? "")
    }
  }
  mutating func start(id: String, name: String, input: [String: Any], parent: String?) {
    guard ended == nil else { return }
    let helper = name == "Agent" || name == "Task", label = Self.action(name, input)
    if helper { helpers += 1 } else { steps += 1 }
    rows.append(Row(id: id, parent: parent, label: label, helper: helper, started: ProcessInfo.processInfo.systemUptime))
    if let parent, let i = rows.firstIndex(where: { $0.id == parent && $0.helper && $0.status == .running }), !rows[i].hasProgress {
      rows[i].action = label
    }
  }
  mutating func complete(id: String, failed: Bool, asynchronous: Bool) {
    guard ended == nil, let i = rows.firstIndex(where: { $0.id == id && $0.status == .running }) else { return }
    if rows[i].helper && (rows[i].backgrounded || asynchronous) { return }
    rows[i].status = failed ? .failed : .completed
    rows[i].ended = ProcessInfo.processInfo.systemUptime
    trim()
  }
  mutating func helperEvent(_ subtype: String, id: String?, task: String?, description: String?, status: String?, backgrounded: Bool = false) {
    guard ended == nil else { return }
    if subtype == "task_started", let task, let id { tasks[task] = id }
    guard let key = id ?? task.flatMap({ tasks[$0] }),
      let i = rows.firstIndex(where: { $0.id == key && $0.helper }) else { return }
    if subtype == "task_started" {
      guard !rows[i].taskStarted else { return }
      rows[i].taskStarted = true; rows[i].backgrounded = backgrounded; rows[i].status = .running; rows[i].ended = nil
      rows[i].started = ProcessInfo.processInfo.systemUptime
    } else if subtype == "task_progress", rows[i].status == .running, let description {
      rows[i].action = Self.words(description); rows[i].hasProgress = true
    } else if ["task_updated", "task_notification"].contains(subtype), let status, !status.isEmpty, !["running", "pending"].contains(status) {
      guard rows[i].status == .running else { return }
      let end = ProcessInfo.processInfo.systemUptime
      let terminal: Row.Status = status == "completed" ? .completed : status == "failed" ? .failed : .stopped
      rows[i].status = terminal; rows[i].ended = end
      for child in rows.indices where rows[child].parent == key && rows[child].status == .running {
        rows[child].status = terminal; rows[child].ended = end
      }
      trim()
    }
  }
  mutating func freeze(stopped: Bool) {
    guard ended == nil else { return }
    let now = ProcessInfo.processInfo.systemUptime
    ended = now; self.stopped = stopped
    for i in rows.indices where rows[i].status == .running {
      rows[i].status = stopped ? .stopped : (rows[i].helper ? .ended : .completed); rows[i].ended = now
    }
    trim()
  }
  private mutating func trim() {
    let excess = rows.filter { $0.status != .running }.count - 200
    guard excess > 0 else { return }
    var remaining = excess, removed = 0
    rows.removeAll { row in
      guard remaining > 0, row.status != .running else { return false }
      remaining -= 1; removed += 1; return true
    }
    omitted += removed
  }
}

struct MasterProposalDisplay: Equatable {
  struct Token: Equatable { var text: String; var deleted: Bool }
  var tokens: [Token]
  var footer: String
}
@MainActor private final class MasterPlacementContext {
  let project: UUID
  var binding: DocumentBinding
  init(project: UUID, binding: DocumentBinding) { self.project = project; self.binding = binding }
}

/// A running child: the real `claude` process or FakeClaude. Events arrive parsed (nil = a line that isn't JSON).
@MainActor protocol PanelChild: AnyObject {
  var onEvent: ((NSDictionary?, String) -> Void)? { get set }
  var onExit: ((Int32) -> Void)? { get set }
  var isRunning: Bool { get }
  var pid: Int32 { get }
  func start() throws
  func write(_ text: String)
  func signal(_ sig: Int32)
}

@MainActor final class ClaudeSession {
  enum Phase: Equatable { case idle, working, stopping }
  weak var workspace: Workspace?
  /// The pane re-renders on this.
  var changed: (() -> Void)?
  private(set) var entries: [PanelEntry] = []
  private(set) var currentWork: PanelWork?
  private(set) var phase: Phase = .idle
  private(set) var conversation = UUID()
  /// One conversation per project (CL-07): the last conversation id of each project opened in this launch.
  private var conversations: [UUID: (id: UUID, started: Bool, entries: [PanelEntry], briefVersion: String?, waitingEntry: Int?, context: (used: Int?, window: Int))] = [:]
  private var projectID: UUID?
  /// The process was started once with `--session-id`: later launches `--resume` it.
  private var started = false
  private var briefVersion: String?
  private var master: MasterPlacementContext?
  private var childEffort: String?
  private var childModel: String?
  private var child: PanelChild?
  private var panel: PanelSessionInfo?
  private var gatePassed = false, hookEvents = 0
  private var pendingRequest: String?
  /// One visible user entry collects follow-ups while the current turn settles.
  private(set) var waitingEntry: Int?
  /// This turn's refused steps, held until the turn ends: a step that then worked on a retry is dropped (12/26), what is
  /// left is shown. The live work rows and the log show every refusal as it happens.
  private var toolFailures: [(message: String, tool: String, targets: Set<String>, count: Int)] = []
  private var turnRequest: String?, turnStart = Date(), turnChanges: [String] = [], toolUses: [String: (String, [String: Any])] = [:]
  /// B12: the project when Chris pressed Return, so the turn card can still name the clips a change deleted.
  private var turnBefore: Project?
  private var turnOpened = false, retryUsed = false
  /// Sol 10/7 HIGH (ClaudeSession:359): every send gets a new serial; the 5 s retry is bound to that serial AND the
  /// child it was scheduled for, and is cancelled when the turn closes or the child ends.
  private var turnSerial = 0
  private var retryWork: DispatchWorkItem?
  /// Sol 10/7 HIGH (ClaudeSession:221): the bridge reaches the panel socket ONLY through `<folder>/panel.sock`, a link
  /// made when THIS child's start event passes the gate and removed when the child ends. Before that every tool call
  /// fails to connect (`app_closed`): nothing is read or applied, so a resumed child can't take back a step pre-gate.
  private var gateLink: String?
  private var idleTimer: Timer?
  private var brainConfigured = false
  private var brainCredentials: Set<String> = []
  private static var memorySweep: PanelMemorySweep?
  private var childFolder: URL?
  private var stderrTail = ""
  /// PN-C1: processes (real or fake) started by this launch. A launch that shows the pane starts none until a send.
  static private(set) var processStarts = 0
  /// The tools Claude Code is told about (`--allowedTools`) and the gate expects (CL-05): the whole catalogue.
  var tools: [String] { ClaudeToolCatalog.tools.map(\.name) }
  /// The last child environment FakeClaude's test mode captured (CL-C1), the last start event and the last gate reason.
  private(set) var capturedEnvironment: [String: String]?
  private(set) var lastStart: NSDictionary?
  private(set) var lastGateFailure: String?
  private(set) var lastUsage: [String: Any]?
  private(set) var context: (used: Int?, window: Int) = (nil, 1_000_000)
  var contextPercent: Int? { context.used.map { Int(Double($0) / Double(context.window) * 100) } }
  private var assistantUsage: [String: Any]?
  private var assistantModel: String?
  private var thinkingDroppedCount = 0
  private var previousMainPrompt: Int?
  private var lastUsageMessageID: String?
  private var turnSummary: String?
  static let idleLimit: TimeInterval = 15 * 60
  /// P2 verified this version (spikes/WO08-claude-cli, 10/6). Older → a one-line warning (CL-01), never a block.
  static let verifiedVersion = "2.1.292"

  init(workspace: Workspace) {
    self.workspace = workspace
    NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.endForQuit() }
    }
  }

  // MARK: CL-01 Claude Code, the model, the files

  /// The model menu in order; the first answers when nothing is saved (Chris 11/9: Fable). `key` is Claude Code's own
  /// short name and goes to the launch line as `--model <key>`; `id` is what the scripted Claude's start event names.
  static let modelChoices: [(key: String, title: String, id: String)] = [
    ("fable", "Fable", "claude-fable-5-2"), ("opus", "Opus", "claude-opus-5-5"), ("sonnet", "Sonnet", "claude-sonnet-5-5")]
  var model: String {
    get { modelOverride ?? UserDefaults.standard.string(forKey: "EditBetterClaudeModel").flatMap { saved in Self.modelChoices.contains { $0.key == saved } ? saved : nil } ?? Self.modelChoices[0].key }
    set { UserDefaults.standard.set(newValue, forKey: "EditBetterClaudeModel") }
  }
  /// Checks and live probes pick the model without touching Chris's saved choice.
  var modelOverride: String?
  static var fakeScript: URL? { ProcessInfo.processInfo.environment["EDITBETTER_PANEL_FAKE"].map { URL(fileURLWithPath: $0) } }
  /// CL-01: the preference, then the three usual places.
  static var claudePath: String? {
    if fakeScript != nil { return "FakeClaude" }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let candidates = (UserDefaults.standard.string(forKey: "EditBetterClaudePath").map { [$0] } ?? []) + ClaudeLaunch.candidates(home: home)
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
  }
  /// The version without running anything (PN-C1: showing the pane starts no process): the native installer's link
  /// points at `…/versions/<version>`; the start event's `claude_code_version` replaces it after the first send.
  private(set) var version: String? = {
    guard let path = ClaudeSession.claudePath, path != "FakeClaude" else { return ClaudeSession.fakeScript == nil ? nil : "FakeClaude" }
    let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? path
    let last = URL(fileURLWithPath: target).lastPathComponent
    return last.first?.isNumber == true ? last : nil
  }()
  var headerLine: String {
    guard Self.claudePath != nil else { return "The Claude panel needs Claude Code, which wasn't found." }
    return "Claude Code \(version ?? "") · your Claude plan".replacingOccurrences(of: "  ", with: " ")
  }
  var versionWarning: String? {
    guard let version, version != "FakeClaude", Self.older(version, than: Self.verifiedVersion) else { return nil }
    return "This Claude Code (\(version)) is older than the one Edit Better was checked with (\(Self.verifiedVersion))."
  }
  static func older(_ a: String, than b: String) -> Bool {
    let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
    for i in 0..<max(x.count, y.count) { let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0; if p != q { return p < q } }
    return false
  }
  /// The brief: the app bundle's copy, else the source tree's (unbundled builds the checks run).
  static var briefURL: URL { panelResource("brief.md") }
  /// A file of Resources/ClaudePanel: the app bundle's copy (build.sh copies the folder), else the source tree's.
  nonisolated static func panelResource(_ name: String) -> URL {
    if let bundled = Bundle.main.resourceURL?.appendingPathComponent("ClaudePanel/" + name), FileManager.default.fileExists(atPath: bundled.path) { return bundled }
    return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Resources/ClaudePanel/" + name)
  }
  static var bridgeURL: URL { Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("eb-mcp") }
  var appendedBrief: String {
    get throws {
      guard let media = workspace?.s3Library?.appendingPathComponent("Claude Media") else { throw EditError.invalid("Choose your Edit Better library first.") }
      let home = try Self.homeFolder
      let memory = try Data(contentsOf: home.appendingPathComponent("MEMORY.md"))
      let excerpt = String(decoding: memory.prefix(12 * 1024), as: UTF8.self)
      return try editingInstructions + "\n\n## Your memory (MEMORY.md, at " + home.appendingPathComponent("MEMORY.md").path + "; edit it with Edit)\n"
        + excerpt + (memory.count > 12 * 1024 ? "\nMEMORY.md is over its size; tighten it during this conversation.\n" : "")
        + "\nClaude Media: " + media.path
    }
  }
  /// Instructions have a version; the agent's changing memory deliberately does not.
  private var editingInstructions: String {
    get throws { try String(contentsOf: Self.briefURL, encoding: .utf8) + "\n\n" + String(contentsOf: Self.homeFolder.appendingPathComponent("INSTRUCTIONS.md"), encoding: .utf8) }
  }
  private static var testLaunch: Bool {
    fakeScript != nil || ProcessInfo.processInfo.environment.keys.contains { $0.hasPrefix("EDITBETTER_") && $0.contains("SELFTEST") }
  }
  static var homeFolder: URL {
    get throws {
      let env = ProcessInfo.processInfo.environment, fm = FileManager.default
      // The panel's own folder (its instructions and memory). An earlier install kept it in ~/Projects; that one is still used when present.
      let earlier = fm.homeDirectoryForCurrentUser.appendingPathComponent("Projects/Edit Better Claude", isDirectory: true)
      let personal = fm.fileExists(atPath: earlier.path) ? earlier
        : fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Edit Better/Claude Home", isDirectory: true)
      let testing = Self.testLaunch
      let folder: URL
      if let path = env["EDITBETTER_PANEL_HOME"] { folder = URL(fileURLWithPath: path, isDirectory: true) }
      else if let library = env["EDITBETTER_LIBRARY"] { folder = URL(fileURLWithPath: library, isDirectory: true).appendingPathComponent(ClaudeLaunch.panelFault("PH-library") ? "Wrong Claude Home" : "Claude Home", isDirectory: true) }
      else if testing { folder = fm.temporaryDirectory.appendingPathComponent("EditBetter-Panel-TEST-\(ProcessInfo.processInfo.processIdentifier)/Claude Home", isDirectory: true) }
      else { folder = personal }
      if testing && (folder.resolvingSymlinksInPath().path == personal.resolvingSymlinksInPath().path || folder.resolvingSymlinksInPath().path.hasPrefix(personal.resolvingSymlinksInPath().path + "/")) {
        throw EditError.invalid("Panel checks need a temporary Claude home.")
      }
      try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      for name in ["INSTRUCTIONS.md", "MEMORY.md"] {
        let target = folder.appendingPathComponent(name)
        if !fm.fileExists(atPath: target.path) { try fm.copyItem(at: panelResource("home/" + name), to: target) }
      }
      return folder
    }
  }
  /// Test children use a disposable source, never Chris's credential or a network connection.
  private var brainSource: URL {
    let env = ProcessInfo.processInfo.environment
    if Self.testLaunch {
      return URL(fileURLWithPath: env["EDITBETTER_PANEL_BRAIN_CONFIG"] ?? "/dev/null")
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
  }
  private func redacted(_ value: Any) -> Any {
    if var text = value as? String { for url in brainCredentials { text = text.replacingOccurrences(of: url, with: "[second-brain credential]") }; return text }
    if let dict = value as? [String: Any] { return dict.mapValues { redacted($0) } }
    if let array = value as? [Any] { return array.map { redacted($0) } }
    return value
  }
  /// Session records and temporary work stay under Claude Media/Work; finished media stays above Work.
  func workingFolder() throws -> URL {
    guard let w = workspace, let library = w.s3Library else { throw EditError.invalid("Choose your Edit Better library first; Claude's notes for each project live there.") }
    let folder = library.appendingPathComponent("Claude Media/Work/\(w.s3Project.id.uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return folder
  }
  var tmpFolder: URL? { workspace?.s3Library?.appendingPathComponent("Claude Media/Work/tmp", isDirectory: true) }

  // MARK: CL-06 the readable log

  func log(_ kind: String, _ fields: [String: Any] = [:], folder target: URL? = nil, conversation id: UUID? = nil) {
    guard let folder = target ?? (try? workingFolder()) else { return }
    var line = redacted(fields) as? [String: Any] ?? [:]
    line["t"] = ISO8601DateFormatter().string(from: Date()); line["kind"] = kind; line["conversation"] = (id ?? conversation).uuidString
    guard var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
    data.append(10)
    let url = folder.appendingPathComponent("panel-log.jsonl")
    if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
    if let handle = try? FileHandle(forWritingTo: url) { _ = try? handle.seekToEnd(); try? handle.write(contentsOf: data); try? handle.close() }
  }
  static func short(_ any: Any?, _ limit: Int = 400) -> String {
    let text: String
    if let any, JSONSerialization.isValidJSONObject(any), let data = try? JSONSerialization.data(withJSONObject: any, options: [.sortedKeys]) { text = String(decoding: data, as: UTF8.self) }
    else { text = any.map { String(describing: $0) } ?? "" }
    return text.count > limit ? String(text.prefix(limit)) + "…" : text
  }

  // MARK: sending (CL-07, TU-01)

  var working: Bool { phase != .idle }
  /// Chris pressed Return. The turn opens for this conversation; the child starts if it isn't running (a fresh one
  /// with `--session-id`, or `--resume` after an idle-out or a Stop).
  func send(_ raw: String) {
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let w = workspace else { return }
    if working {
      guard !text.isEmpty else { return }
      if let index = waitingEntry, case .user(let before) = entries[index] {
        entries[index] = .user(before + "\n\n" + text)
      } else {
        waitingEntry = entries.count; entries.append(.user(text))
      }
      changed?()
      return
    }
    switchProjectIfNeeded()
    if let index = waitingEntry, case .user(let queued) = entries[index] {
      text = queued + (text.isEmpty ? "" : "\n\n" + text)
      entries.remove(at: index); waitingEntry = nil
    }
    guard !text.isEmpty else { return }
    idleTimer?.invalidate(); idleTimer = nil
    entries.append(.user(text)); changed?()
    turnRequest = text; turnStart = Date(); turnChanges = []; toolUses = [:]; toolFailures = []; turnOpened = false; retryUsed = false
    turnBefore = w.s3Project
    assistantUsage = nil; assistantModel = nil; turnSummary = nil
    turnSerial += 1; retryWork?.cancel(); retryWork = nil
    currentWork = PanelWork(serial: turnSerial, entryIndex: entries.count)
    phase = .working
    w.root.claudeWorkingBanner(true); w.s3Status(ClaudeTurnState.workingStatus)
    do {
      try sendToChild(text)
      log("request", ["text": text, "model": model])
    } catch {
      endChild(kill: true)
      if turnOpened { closeTurn(stopped: true, notice: plain(error)) }
      else { finishWithNotice(plain(error)) }
    }
    changed?()
  }
  private func sendToChild(_ text: String) throws {
    // Version lookup seeds missing home files, so recover this sweep's memory before that lookup too.
    if Self.memorySweep?.conversation == conversation { Self.memorySweep?.finish("superseded") }
    let versionText = try editingInstructions + (ClaudeLaunch.panelFault("PH-memory-hash") ? appendedBrief : "")
    let version = SHA256.hash(data: Data(versionText.utf8)).map { String(format: "%02x", $0) }.joined()
    if let briefVersion, briefVersion != version {
      endChild(kill: false); conversation = UUID(); started = false
      context = (nil, 1_000_000)
      entries.append(.notice("Claude's editing instructions changed; starting a fresh conversation."))
    }
    briefVersion = version
    let effort = ClaudeLaunch.defaultEffort, requestedModel = model
    if child != nil && (childEffort != effort || childModel != requestedModel) { endChild(kill: false) }
    if child == nil { try startChild() }
    if gatePassed { try openTurn(turnRequest ?? text) } else { pendingRequest = turnRequest ?? text }
    writeMessage(text)
  }
  private func writeMessage(_ text: String) {
    let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "text", "text": text]]]]
    guard let data = try? JSONSerialization.data(withJSONObject: message), let line = String(data: data, encoding: .utf8) else { return }
    child?.write(line + "\n")
  }
  private func openTurn(_ text: String) throws {
    guard let w = workspace, !turnOpened else { return }
    try w.s3TurnBegin(session: conversation, request: text)
    turnOpened = true
  }
  private func switchProjectIfNeeded() {
    guard let id = workspace?.s3Project.id, id != projectID else { return }
    currentWork = nil
    resetThinkingUsage()
    master = nil
    if let old = projectID { conversations[old] = (conversation, started, entries, briefVersion, waitingEntry, context) }
    sweepBeforeEnding()
    projectID = id
    if let saved = conversations[id] { conversation = saved.id; started = saved.started; entries = saved.entries; briefVersion = saved.briefVersion; waitingEntry = saved.waitingEntry; context = saved.context }
    else { conversation = UUID(); started = false; entries = []; briefVersion = nil; waitingEntry = nil; context = (nil, 1_000_000) }
  }
  /// New conversation: a fresh session id; the old process ends.
  func newConversation() {
    guard phase == .idle else { return }
    currentWork = nil
    resetThinkingUsage()
    sweepBeforeEnding()
    master = nil
    conversation = UUID(); started = false; entries = []; briefVersion = nil; waitingEntry = nil
    context = (nil, 1_000_000); assistantUsage = nil; assistantModel = nil; turnSummary = nil
    if let id = workspace?.s3Project.id { projectID = id }
    changed?()
  }
  /// The pane shows the open project's conversation (amendment §4).
  func refreshForProject() {
    guard phase == .idle, workspace?.s3Project.id != projectID else { return }
    switchProjectIfNeeded(); changed?()
  }

  private func resetThinkingUsage() {
    thinkingDroppedCount = 0; previousMainPrompt = nil; lastUsageMessageID = nil
  }
  private func startChild() throws {
    resetThinkingUsage()
    if Self.memorySweep?.conversation == conversation { Self.memorySweep?.finish("superseded") }
    guard let w = workspace else { throw EditError.invalid("No project is open") }
    guard let path = Self.claudePath else { throw EditError.invalid("The Claude panel needs Claude Code, which wasn't found. Install it, or set its location in Edit Better's settings.") }
    let folder = try workingFolder()
    guard let tmp = tmpFolder else { throw EditError.invalid("Choose your Edit Better library first.") }
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let link = folder.appendingPathComponent("panel.sock").path
    removeGateLink(); unlink(link)   // a link left by an earlier child of this project never reaches the new socket
    let info = try CommandEndpoint.startPanelSession(host: w, session: conversation)
    panel = info; childFolder = folder
    let panelHome = try Self.homeFolder
    let brainURL = ClaudeLaunch.secondBrain(at: brainSource)
    brainConfigured = brainURL != nil
    if let brainURL { brainCredentials.insert(brainURL) }
    let config = folder.appendingPathComponent("mcp.json")
    let data = try JSONSerialization.data(withJSONObject: ClaudeLaunch.mcpConfig(bridge: Self.bridgeURL.path, socket: link, token: info.token, brainURL: brainURL), options: [.prettyPrinted, .sortedKeys])
    try? FileManager.default.removeItem(at: config)
    guard FileManager.default.createFile(atPath: config.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
      throw EditError.invalid("Could not create Claude's private configuration.")
    }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let environment = ClaudeLaunch.environment(home: home, user: NSUserName(), tmp: tmp.path)
    let settings = folder.appendingPathComponent("settings.json")
    let media = w.s3Library!.appendingPathComponent("Claude Media")
    let settingsData = try JSONSerialization.data(withJSONObject: ClaudeLaunch.settings(media: media, tools: tools, home: panelHome, brain: brainConfigured), options: [.prettyPrinted, .sortedKeys])
    try settingsData.write(to: settings, options: .atomic)
    let requestedModel = model
    let arguments = ClaudeLaunch.arguments(model: requestedModel, effort: ClaudeLaunch.defaultEffort, mcpConfig: config.path, tools: tools, systemPrompt: try appendedBrief, settings: settings.path, session: conversation, resume: started, brain: brainConfigured)
    let next: PanelChild
    if let script = Self.fakeScript {
      next = FakeClaude(script: script, mcpConfig: config, environment: environment, folder: folder, model: requestedModel, session: conversation)
    } else {
      let real = RealClaude(executable: path, arguments: arguments, environment: environment, folder: folder)
      real.onStderr = { [weak self] text in self?.noteStderr(text) }
      next = real
    }
    next.onEvent = { [weak self, weak next] object, raw in
      guard let self, let next, self.child === next else { return }
      self.handle(object, raw: raw)
    }
    next.onExit = { [weak self, weak next] status in
      guard let self, let next, self.child === next else { return }
      self.childExited(status)
    }
    gatePassed = false; hookEvents = 0
    try next.start()
    child = next; started = true; childEffort = ClaudeLaunch.defaultEffort; childModel = requestedModel
    Self.processStarts += 1
    log("launch", ["claude": path, "arguments": arguments, "env_names": environment.keys.sorted(), "cwd": folder.path, "brief_version": briefVersion ?? "", "pid": next.pid, "resume": arguments.contains("--resume")])
  }

  // MARK: the stream (CL-04, CL-05, CL-08, TU-03)

  private func handle(_ object: NSDictionary?, raw: String) {
    guard let object, let event = redacted(object) as? [String: Any] else {
      log("malformed", ["line": Self.short(redacted(raw))])
      stopTurn(notice: "Claude Code sent something Edit Better couldn't read, so the request stopped.")
      return
    }
    let type = event["type"] as? String ?? "", subtype = event["subtype"] as? String ?? ""
    switch (type, subtype) {
    case ("system", "init"):
      lastStart = event as NSDictionary
      if let v = event["claude_code_version"] as? String, v != "fake" { version = v }
      if let reason = ClaudeLaunch.gate(start: event, expectedTools: Set(tools), hookEvents: hookEvents, brain: brainConfigured) { failGate(reason, event: event); return }
      let extraTools = Set((event["tools"] as? [String]) ?? []).subtracting(ClaudeLaunch.expectedTools(Set(tools)))
      if !extraTools.isEmpty { log("additional_tools", ["tools": extraTools.sorted()]) }
      if !gatePassed {
        guard let panel, let folder = try? workingFolder() else { failGate("The Claude panel lost its connection, so Edit Better stopped it.", event: event); return }
        let link = folder.appendingPathComponent("panel.sock").path
        unlink(link)
        guard symlink(panel.socketPath, link) == 0 else { failGate("The Claude panel couldn't open its connection, so Edit Better stopped it.", event: event); return }
        gateLink = link
        gatePassed = true
        log("gate", ["passed": true, "tools": (event["tools"] as? [String])?.count ?? 0, "servers": event["mcp_servers"] ?? NSNull(),
          "apiKeySource": event["apiKeySource"] ?? NSNull(), "model": event["model"] ?? NSNull(), "permissionMode": event["permissionMode"] ?? NSNull(),
          "claude_code_version": event["claude_code_version"] ?? NSNull()])
        if let pending = pendingRequest {
          pendingRequest = nil
          do { try openTurn(pending) } catch { stopTurn(notice: plain(error)) }
        }
      }
    case ("system", let s) where s.hasPrefix("hook_"):
      hookEvents += 1
      log("hook", ["subtype": s, "name": event["hook_name"] ?? event["hook_event"] ?? NSNull()])
      if gatePassed { failGate("Claude Code ran your personal hooks, so Edit Better stopped it.", event: event) }
    case ("system", "fake_env"):
      capturedEnvironment = event["env"] as? [String: String]
      log("fake_env", ["names": (capturedEnvironment ?? [:]).keys.sorted()])
    case ("system", let s) where ["task_started", "task_progress", "task_updated", "task_notification"].contains(s):
      // Preserve the existing log line and fields; only the visible presentation consumes these events.
      log("ignored", ["type": type, "subtype": subtype])
      guard gatePassed, phase == .working else { return }
      currentWork?.helperEvent(s, id: event["tool_use_id"] as? String, task: event["task_id"] as? String,
        description: event["description"] as? String,
        status: (event["patch"] as? [String: Any])?["status"] as? String ?? event["status"] as? String,
        backgrounded: event["is_backgrounded"] as? Bool == true)
      changed?()
    case ("assistant", _):
      guard gatePassed else { return }   // nothing from an ungated child is ever shown
      let message = event["message"] as? [String: Any] ?? [:]
      let helper = Self.fromHelper(event)
      if !helper {
        assistantModel = message["model"] as? String ?? assistantModel
        let dropped = ((message["input_transformations"] as? [[String: Any]]) ?? []).filter { $0["type"] as? String == "thinking_dropped" }.count
        let usage = message["usage"] as? [String: Any]
        let prompt = usage.map { Self.promptTokens($0) - ($0["output_tokens"] as? Int ?? 0) }
        if dropped > thinkingDroppedCount {
          let freed = (previousMainPrompt ?? 0) - (prompt ?? previousMainPrompt ?? 0)
          let amount = freed > 0 ? " · about \(Int((Double(freed) / 1000).rounded()))K freed" : ""
          entries.append(.notice("Old thinking cleared" + amount))
        }
        thinkingDroppedCount = dropped
        if let usage {
          assistantUsage = usage
          context.used = Self.promptTokens(usage)
          let id = message["id"] as? String
          if id == nil || id != lastUsageMessageID {
            var fields: [String: Any] = ["thinking_dropped": dropped]
            for key in ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens"] { fields[key] = usage[key] as? Int ?? 0 }
            log("usage", fields)
            previousMainPrompt = prompt; lastUsageMessageID = id
          }
        }
      }
      for block in (message["content"] as? [[String: Any]]) ?? [] {
        switch block["type"] as? String {
        case "text":
          guard let text = block["text"] as? String, !text.isEmpty else { continue }
          if helper { log("helper", ["text": Self.short(text, 2000)]); continue }
          if case .assistant(let before)? = entries.last { entries[entries.count - 1] = .assistant(before + "\n\n" + text) } else { entries.append(.assistant(text)) }
          log("assistant", ["text": Self.short(text, 2000)])
        case "tool_use":
          let full = block["name"] as? String ?? "", name = full.replacingOccurrences(of: "mcp__\(ClaudeLaunch.server)__", with: "")
          let input = block["input"] as? [String: Any] ?? [:]
          if let id = block["id"] as? String {
            if toolUses[id] == nil {
              currentWork?.start(id: id, name: name, input: input, parent: event["parent_tool_use_id"] as? String)
            }
            toolUses[id] = (name, input)
          }
          log(helper ? "helper" : "tool_use", ["tool": name, "input": Self.short(input, 1000)])
        default: continue
        }
      }
      if !helper || currentWork != nil { changed?() }
    case ("user", _):
      let helper = Self.fromHelper(event)
      for block in ((event["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? [] where block["type"] as? String == "tool_result" {
        let id = block["tool_use_id"] as? String ?? "", failed = block["is_error"] as? Bool ?? false
        let use = toolUses[id]
        let reason = Self.resultText(block["content"])
        log(helper ? "helper" : "tool_result", ["tool": use?.0 ?? "?", "is_error": failed, "result": failed ? reason : Self.short(reason, 600)])
        if gatePassed {
          let asyncLaunch = (event["tool_use_result"] as? [String: Any])?["isAsync"] as? Bool == true
          currentWork?.complete(id: id, failed: failed, asynchronous: asyncLaunch)
        }
        if failed, !helper {
          let message = Self.toolFailure(reason), tool = use?.0 ?? "", targets = Self.targets(use?.1 ?? [:])
          if let i = toolFailures.firstIndex(where: { $0.message == message && $0.tool == tool && $0.targets == targets }) { toolFailures[i].count += 1 }
          else { toolFailures.append((message, tool, targets, 1)) }
        }
        if !failed, !helper, let (name, input) = use {
          let targets = Self.targets(input)
          toolFailures.removeAll { $0.tool == name && ($0.targets.isEmpty || targets.isEmpty || !$0.targets.isDisjoint(with: targets)) }
        }
        if !failed, let (name, input) = use, name != "master_plan", !Self.readOnly(name, input), let w = workspace {
          var q = input; q["cmd"] = name
          turnChanges.append(ClaudeToolCatalog.summary(q, project: w.s3Project, before: turnBefore))
        }
      }
      if currentWork != nil { changed?() }
    case ("result", _):
      finishTurn(event)
    case ("rate_limit_event", _):
      log("rate_limit", ["info": Self.short(event["rate_limit_info"], 600)])
    default:
      log("ignored", ["type": type, "subtype": subtype])
    }
  }
  /// A helper's own events (Agent/Task) carry the main Claude's tool_use id in `parent_tool_use_id`: they are logged,
  /// shown only as work rows, never as the main reply, Context % or a notice (PANEL-XHIGH proof 11/3).
  static func fromHelper(_ event: [String: Any]) -> Bool { event["parent_tool_use_id"] is String && !ClaudeLaunch.panelFault("PX-helper-shown") }
  static func resultText(_ content: Any?) -> String {
    if let s = content as? String { return s }
    return ((content as? [[String: Any]]) ?? []).compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : "[\($0["type"] ?? "block")]" }.joined(separator: " ")
  }
  /// What a step acted on, so a success on one clip never hides a refusal on another.
  private static func targets(_ input: [String: Any]) -> Set<String> {
    Set(["items", "item", "asset", "id"].flatMap { key in input[key] as? [String] ?? (input[key] as? String).map { [$0] } ?? [] })
  }
  /// Turn end: the refusals no retry fixed become notices, one line per message.
  private func showUnresolvedFailures() {
    var lines: [(message: String, count: Int)] = []
    for failure in toolFailures {
      if let i = lines.firstIndex(where: { $0.message == failure.message }) { lines[i].count += failure.count }
      else { lines.append((failure.message, failure.count)) }
    }
    toolFailures = []
    for line in lines { entries.append(.notice(line.message + (line.count > 1 ? " (×\(line.count))" : ""))) }
  }
  /// Keep diagnostics in the log; the conversation shows only the tool's plain explanation.
  static func toolFailure(_ result: String) -> String {
    var message = result
    if let data = result.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      message = (object["error"] as? [String: Any])?["message"] as? String
        ?? object["message"] as? String ?? "The tool action was denied or failed."
    } else if result.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
      message = "The tool action was denied or failed."
    }
    let line = message.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    return line.isEmpty ? "The tool action was denied or failed." : Self.short(line, 240)
  }
  /// Reads change nothing; they never appear on the card (a `batch` dry run is a read too).
  static let readTools: Set<String> = ["scan_asset", "look_source", "timeline", "list_assets", "look", "look_graphic", "find_faces", "transcript_search", "state", "measure", "scope", "select", "playhead",
    "motion_state", "moves_list", "evaluate", "kit_state", "evaluate_audio", "evaluate_alpha", "evaluate_transition", "captions_state",
    "transcription_status", "motion_graphics_state", "my_titles_list", "motion_guide", "sounds_search", "notes_list", "words",
    "job_wait", "job_status", "compare_conversion", "sound_word_overlaps"]
  static func readOnly(_ name: String, _ input: [String: Any]) -> Bool { readTools.contains(name) || (name == "batch" && input["dry_run"] as? Bool == true) }

  /// CL-04/CL-05/CL-P2 failed: KILL the child first, then say why. If no turn opened (the first message of this
  /// process) nothing was applied; otherwise whatever landed becomes "Claude (stopped): …".
  private func failGate(_ reason: String, event: [String: Any]) {
    lastGateFailure = reason
    log("gate", ["passed": false, "reason": reason, "apiKeySource": event["apiKeySource"] ?? NSNull(), "tools": (event["tools"] as? [String])?.count ?? 0,
      "servers": event["mcp_servers"] ?? NSNull(), "hook_events": hookEvents])
    endChild(kill: true)
    stopTurn(notice: reason, childAlreadyGone: true)   // closes THIS conversation's turn (its id is read before the reset below)
    started = false; conversation = UUID()   // the next message starts clean
  }

  private func finishTurn(_ result: [String: Any]) {
    let helper = Self.fromHelper(result)
    if !helper { lastUsage = result["usage"] as? [String: Any] }
    log("result", ["subtype": result["subtype"] ?? NSNull(), "is_error": result["is_error"] ?? false, "duration_ms": result["duration_ms"] ?? NSNull(),
      "num_turns": result["num_turns"] ?? NSNull(), "usage": result["usage"] ?? NSNull(), "modelUsage": result["modelUsage"] ?? NSNull(),
      "total_cost_usd": result["total_cost_usd"] ?? NSNull(), "api_error_status": result["api_error_status"] ?? NSNull()])
    guard !helper, phase == .working else { return }
    // Claude Code: assistant.message.usage is the LATEST model call's prompt. result.usage sums
    // every call in the turn, and modelUsage sums the session; neither measures context fullness.
    let iterations = lastUsage?["iterations"] as? [[String: Any]]
    if let usage = assistantUsage ?? iterations?.last { context.used = Self.promptTokens(usage) }
    if let models = result["modelUsage"] as? [String: [String: Any]] {
      let name = assistantModel ?? result["model"] as? String ?? model
      let usage = models[name] ?? models.first(where: { $0.key.contains(name) })?.value
        ?? (models.count == 1 ? models.values.first : nil)
      if let window = usage?["contextWindow"] as? Int, window > 0 { context.window = window }
    }
    // Qualification fault is confined to FakeClaude in the disposable TWEAKS app.
    if Self.fakeScript != nil, ProcessInfo.processInfo.environment["EDITBETTER_TWK_SELFTEST"] == "1",
       ProcessInfo.processInfo.environment["EB_FAULT"] == "TWK-context-total", let usage = lastUsage {
      context.used = Self.promptTokens(usage)
    }
    let milliseconds = (result["duration_ms"] as? NSNumber)?.doubleValue
    turnSummary = Self.replySummary(seconds: milliseconds.map { $0 / 1000 } ?? Date().timeIntervalSince(turnStart),
      tokens: (lastUsage?["output_tokens"] as? Int) ?? 0)
    if result["is_error"] as? Bool == true {
      let text = (result["result"] as? String) ?? (result["subtype"] as? String) ?? ""
      let status = result["api_error_status"] as? Int
      let lowered = text.lowercased()
      if status == 429 || lowered.contains("usage limit") || lowered.contains("rate limit") || lowered.contains("limit reached") {
        stopTurn(notice: "You've reached your Claude plan's limit for now. It resets on its own; try again later."); return
      }
      if ["network", "connection", "econnreset", "enotfound", "fetch failed", "socket"].contains(where: lowered.contains) {
        // Sol 10/7 HIGH (ClaudeSession:360): re-sending the whole request after a change landed would repeat
        // non-idempotent edits (an added effect, a cut, a relative nudge). Once anything landed, never re-send:
        // the turn closes as stopped with what landed, and the pane says so in one sentence.
        if !turnChanges.isEmpty || workspace?.s3TurnHoldsGate == true {
          log("no_retry", ["reason": "changes landed", "changes": turnChanges.count])
          stopTurn(notice: Self.droppedAfterChanges); return
        }
        if !retryUsed, let request = turnRequest, let bound = child {
          retryUsed = true
          log("retry", ["after_seconds": 5])
          let serial = turnSerial
          let work = DispatchWorkItem { [weak self, weak bound] in
            MainActor.assumeIsolated {
              guard let self, let bound, self.turnSerial == serial, self.child === bound, self.phase == .working, bound.isRunning else { return }
              self.retryWork = nil
              self.log("retry_sent", [:])
              self.writeMessage(request)
            }
          }
          retryWork = work
          DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
          return
        }
        stopTurn(notice: "Claude couldn't reach the internet, so the request stopped."); return
      }
      stopTurn(notice: "Claude Code reported a problem: " + String(text.prefix(160))); return
    }
    closeTurn(stopped: false, notice: nil)
  }
  private static func promptTokens(_ usage: [String: Any]) -> Int {
    ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens"]
      .reduce(0) { $0 + (usage[$1] as? Int ?? 0) }
  }
  private static func replySummary(seconds: Double, tokens: Int) -> String {
    let seconds = max(0, Int(seconds))
    let time = seconds < 60 ? "\(seconds)s" : String(format: "%dm %02ds", seconds / 60, seconds % 60)
    let count = tokens < 1_000 ? String(tokens) : tokens < 1_000_000 ? "\(tokens / 1_000)k" : String(format: "%.1fM", Double(tokens) / 1_000_000)
    return "took \(time) · \(count) tokens"
  }
  static let droppedAfterChanges = "The connection to Claude dropped after some changes had landed, so the request stopped; what landed is still on the timeline."
  private func finishWork(stopped: Bool) -> PanelWork? {
    guard var work = currentWork else { return nil }
    work.freeze(stopped: stopped); currentWork = nil
    return work
  }
  /// TU-03 close: the turn's jobs settle (result) or cancel (stop), then ONE step or none; the card shows it.
  private func closeTurn(stopped: Bool, notice: String?) {
    guard let w = workspace else { _ = finishWork(stopped: stopped); return }
    retryWork?.cancel(); retryWork = nil
    let request = turnRequest ?? "", changes = turnChanges, seconds = Date().timeIntervalSince(turnStart), opened = turnOpened
    let session = conversation, summary = turnSummary, workSerial = currentWork?.serial
    phase = stopped ? .stopping : .working
    Task { @MainActor in
      var title: String?
      if opened { title = await w.s3TurnEnd(session: session, stopped: stopped) }
      else { w.root.claudeWorkingBanner(false) }
      guard self.currentWork?.serial == workSerial,
        self.phase == (stopped ? .stopping : .working) else {
        // An old settle must not freeze a newer turn or steal the Stop path's work block.
        if self.currentWork?.serial == workSerial, self.phase == .idle { _ = self.finishWork(stopped: stopped) }
        return
      }
      let finishedWork = self.finishWork(stopped: stopped)
      self.turnOpened = false; self.pendingRequest = nil; self.turnBefore = nil
      self.showUnresolvedFailures()
      if opened || !changes.isEmpty || notice == nil {
        self.entries.append(.card(TurnCard(request: request, changes: title == nil ? [] : changes, title: title, seconds: seconds, stopped: stopped, depthAfter: w.editor.undoDepth, replySummary: summary, work: finishedWork)))
      }
      // The status line stops saying "Claude is working" the moment the request ends (real-window drive 10/7).
      if let notice { self.entries.append(.notice(notice)); w.s3Status(notice) }
      else { w.s3Status(title.map { "Done: \($0)" } ?? "Claude finished: no change") }
      self.log("close", ["title": title ?? NSNull(), "stopped": stopped, "seconds": seconds, "changes": changes])
      self.phase = .idle
      self.armIdleTimer()
      self.changed?()
      w.panelHooks.turnChanged?()
      // Stop leaves the follow-up visible for an explicit Send; it must not start new work.
      if !stopped, self.waitingEntry != nil, w.s3Project.id == self.projectID { self.send("") }
    }
  }
  private func stopTurn(notice: String?, childAlreadyGone: Bool = false) {
    guard phase != .idle else { if let notice { finishWithNotice(notice) }; return }
    if !childAlreadyGone { endChild(kill: false) }
    closeTurn(stopped: true, notice: notice)
  }
  private func finishWithNotice(_ notice: String) {
    _ = finishWork(stopped: true)
    showUnresolvedFailures()
    entries.append(.notice(notice)); phase = .idle
    workspace?.root.claudeWorkingBanner(false); workspace?.s3Status(notice)
    log("notice", ["text": notice]); changed?()
  }
  /// Stop button, Esc (C3): the child gets SIGINT (then SIGTERM after 2 s, SIGKILL after 5 s), its socket closes at
  /// once (a late tool call from the dying child reaches nothing), and whatever landed becomes "Claude (stopped): …".
  func stop() {
    guard phase == .working else { return }
    master = nil
    log("stop", [:])
    stopTurn(notice: nil)
  }
  private func childExited(_ status: Int32) {
    log("exit", ["status": status, "stderr": Self.short(stderrTail, 600)])
    endChild(kill: true)
    if phase == .working { stopTurn(notice: "Claude Code stopped unexpectedly, so the request stopped.", childAlreadyGone: true) }
  }
  private func armIdleTimer() {
    idleTimer?.invalidate()
    guard child != nil else { return }
    idleTimer = Timer.scheduledTimer(withTimeInterval: Self.idleLimit, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated { self?.endForIdle() }
    }
  }
  /// CL-07: 15 minutes idle → the process ends; the next message resumes the same conversation (`--resume`).
  func endForIdle() { guard phase == .idle, child != nil else { return }; log("idle", [:]); sweepBeforeEnding() }
  /// The old editing socket closes before its hidden turn. The new conversation can start immediately.
  private func sweepBeforeEnding() {
    idleTimer?.invalidate(); idleTimer = nil
    guard let c = child, let folder = childFolder, c.isRunning, gatePassed, entries.contains(where: { if case .user = $0 { return true }; return false }),
      !ClaudeLaunch.panelFault("PH-sweep-skipped") else { endChild(kill: false); return }
    let id = conversation
    Self.memorySweep?.finish("superseded")
    do {
      let home = try Self.homeFolder
      let sweep = try PanelMemorySweep(child: c, conversation: id, config: folder.appendingPathComponent("mcp.json"), home: home, validateStart: { [expected = Set(tools), configured = brainConfigured] event in
        ClaudeLaunch.gate(start: event, expectedTools: expected, hookEvents: 0, brain: configured)
      }, redact: { text in self.redacted(text) as? String ?? "" }) { fields in
        self.log("memory_sweep", fields, folder: folder, conversation: id)
        Self.memorySweep = nil
      }
      stopPanel(); child = nil; gatePassed = false
      retryWork?.cancel(); retryWork = nil
      Self.memorySweep = sweep
      sweep.start()
    } catch {
      log("memory_sweep", ["status": "backup_failed", "reply": "", "seconds": 0])
      endChild(kill: false)
    }
  }
  private func stopPanel() { removeGateLink(); if let panel { CommandEndpoint.stopPanelSession(panel) }; panel = nil }
  private func removeGateLink() { if let gateLink { unlink(gateLink) }; gateLink = nil }
  /// CL-07 signals: SIGINT now, SIGTERM after 2 s, SIGKILL after 5 s (or SIGKILL now for a failed gate).
  private func endChild(kill: Bool) {
    retryWork?.cancel(); retryWork = nil
    stopPanel()
    if let childFolder { try? FileManager.default.removeItem(at: childFolder.appendingPathComponent("mcp.json")) }
    guard let c = child else { return }
    child = nil; gatePassed = false
    guard c.isRunning else { return }
    if kill { c.signal(SIGKILL); return }
    c.signal(SIGINT)
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { MainActor.assumeIsolated { if c.isRunning { c.signal(SIGTERM) } } }
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { MainActor.assumeIsolated { if c.isRunning { c.signal(SIGKILL) } } }
  }
  /// Quit (TU-C7): Workspace.quit already closed the turn as one step; the child is gone within 5 s.
  private func endForQuit() {
    _ = finishWork(stopped: true)
    Self.memorySweep?.finish("app_quit"); Self.memorySweep = nil
    master = nil
    stopPanel()
    if let childFolder { try? FileManager.default.removeItem(at: childFolder.appendingPathComponent("mcp.json")) }
    guard let c = child else { return }
    child = nil
    c.signal(SIGINT)
    for (deadline, next) in [(2.0, SIGTERM), (3.0, SIGKILL)] {
      let until = Date().addingTimeInterval(deadline)
      while c.isRunning && Date() < until { usleep(20_000) }
      if c.isRunning { c.signal(next) }
    }
  }
  var childPID: Int32? { child?.isRunning == true ? child?.pid : nil }
  /// These entry points remain the Workspace bridge; conversation has no approval state.
  func masterAuthorize(_ request: [String: Any], source: CommandSource) throws {}
  private func masterBinding() throws -> DocumentBinding {
    guard let w = workspace else { throw EditError.invalid("No project is open.") }
    return w.masterDocument
  }
  private func masterCheck(_ context: MasterPlacementContext? = nil) throws {
    guard let pending = master, let w = workspace, pending.project == w.s3Project.id,
      (context == nil || pending === context), pending.binding == w.masterDocument, phase == .working else {
      throw EditError.invalid("The project changed or this request stopped. Read the current timeline before continuing.")
    }
  }
  func masterPropose(_ request: [String: Any], source: CommandSource) async throws -> [String: Any] {
    guard source.panelSession == conversation, phase == .working, let w = workspace else {
      throw EditError.invalid("This command needs the active Claude panel conversation.")
    }
    let pending = MasterPlacementContext(project: w.s3Project.id, binding: try masterBinding())
    master = pending
    defer { if master === pending { master = nil } }
    switch request["stage"] as? String {
    case "cut":
      guard w.selection.count == 1, let clip = w.selection.first else {
        throw EditError.invalid("Select the camera clip to cut.")
      }
      var plan = try MasterCutPlan.make(request, project: w.s3Project, master: clip)
      try plan.apply(project: { w.s3Project }, apply: { try w.s3Apply($0, source: source) })
      turnChanges.append("Cut the selected camera clip")
      entries.append(.proposal(MasterProposalDisplay(tokens: plan.display.map { .init(text: $0.text, deleted: $0.deleted) }, footer: "")))
      changed?()
      return ["applied": true]
    case "graphics":
      guard let rows = request["beats"] as? [[String: Any]], !rows.isEmpty else {
        throw EditError.invalid("The graphics plan needs at least one beat.")
      }
      let beats = try rows.map { try MasterGraphicBeat.make($0, host: w) }
      // Validate every title's real duration before placing any part of the plan.
      for beat in beats where beat.command["cmd"] as? String == "motion_graphic_from_saved" {
        guard let library = w.s3Library else { throw EditError.invalid("Choose an Edit Better library first.") }
        guard let title = MotionGraphics.myTitle(named: beat.command["name"] as! String, library: library) else { continue }
        let plan = try MotionGraphics.plan(source: title.folder, project: w.s3Project, explicit: beat.command["values"] as? [String: Any] ?? [:])
        guard let side = MotionGraphics.sidecar(folder: title.folder), side.lengthKnob != nil, side.lengthMode != "fixed" else { continue }
        let authored = try await w.graphicPlacementDuration(plan: plan)
        try masterCheck(pending)
        let seconds = try EditCommandRouter.frameTime(seconds: beat.seconds, rate: w.project.settings.frameRate).cmTime.seconds
        if let message = try MotionGraphics.length(source: title.folder, values: plan.values,
          authoredSeconds: authored, to: seconds, purpose: plan.purpose)?.refusal {
          throw EditError.invalid(beat.name + ": " + message + ". Revise its duration.")
        }
      }
      var placed: Set<UUID> = []
      for beat in beats {
        try Task.checkCancellation()
        try masterCheck(pending)
        if beat.recipe != nil {
          try await beat.executeFootage(project: { w.s3Project }, command: { try await self.masterCommand($0, context: pending) }, changed: { ids, _ in placed.formUnion(ids) })
        } else {
          let command = try await masterTargetedCommand(beat, host: w, context: pending)
          let reply = try await masterCommand(command, context: pending)
          guard reply["ok"] as? Bool == true else { throw EditError.invalid(String(describing: reply["error"] ?? "Placement failed.")) }
          let ids = MasterGraphicBeat.resultIDs(reply["result"] as? [String: Any] ?? [:])
          placed.formUnion(ids)
          if ["motion_graphic_from_saved", "motion_graphic_list"].contains(beat.command["cmd"] as? String ?? "") {
            guard !ids.isEmpty else { throw EditError.invalid("The graphic returned no editable clips.") }
            for id in ids { try await masterFitGraphic(id, beat: beat, host: w, context: pending) }
          }
        }
        try masterCheck(pending)
        turnChanges.append(beat.name)
      }
      return ["applied": true, "items": placed.map(\.uuidString).sorted()]
    default: throw EditError.invalid("master_plan stage must be cut or graphics.")
    }
  }
  private func masterCommand(_ command: [String: Any], context: MasterPlacementContext) async throws -> [String: Any] {
    try masterCheck(context)
    guard let w = workspace else { throw EditError.invalid("No project is open.") }
    try Task.checkCancellation()
    var q = command; q["v"] = 1; q["id"] = UUID().uuidString
    let data = await WorkspaceCommands.execute(try JSONSerialization.data(withJSONObject: q), host: w, source: .panel(conversation))
    try masterCheck(context)
    return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
  }
  private func masterFitGraphic(_ id: UUID, beat: MasterGraphicBeat, host: Workspace, context: MasterPlacementContext) async throws {
    guard let placement = try ReadCommandRouter.placed(Editor.current(host.s3Project)).first(where: { $0.item.id == id }) else {
      throw EditError.invalid("The placed graphic clip is missing.")
    }
    // Lists keep their existing stagger; every component ends at the displayed beat end.
    let end = try beat.time + EditCommandRouter.frameTime(seconds: beat.seconds, rate: host.s3Project.settings.frameRate)
    let duration = try end - placement.start
    guard duration > .zero else { throw EditError.invalid("The list needs enough time for every bullet to land.") }
    if placement.item.duration != duration {
      let retimed = try await masterCommand(["cmd": "motion_graphic_retime", "item": id.uuidString, "seconds": duration.cmTime.seconds], context: context)
      guard retimed["ok"] as? Bool == true else {
        let error = retimed["error"] as? [String: Any]
        throw EditError.invalid(beat.name + ": " + (error?["message"] as? String ?? String(describing: retimed["error"] ?? "The graphic did not reach the displayed duration.")))
      }
      if (retimed["result"] as? [String: Any])?["job"] == nil,
        let actual = MotionModel.find(id, in: host.s3Project.root)?.duration, actual != duration {
        throw EditError.invalid("That title landed at \(actual.cmTime.seconds) seconds rather than the proposed \(duration.cmTime.seconds). Revise its length; the clip stays editable.")
      }
    } else if let (_, asset) = try? MotionGraphicActions.generatedClip(id, project: host.s3Project),
      let old = MotionGraphicActions.latestJob[asset.id], let status = host.s3Jobs.status(old),
      [.cancelled, .failed, .dropped].contains(status.state) {
      let reply = try await masterCommand(["cmd": "motion_graphic_set", "item": id.uuidString, "values": [String: Any]()], context: context)
      guard reply["ok"] as? Bool == true else {
        throw EditError.invalid(beat.name + ": " + ((reply["error"] as? [String: Any])?["message"] as? String ?? "The interrupted graphic could not resume."))
      }
    }
  }
  private func masterTargetedCommand(_ beat: MasterGraphicBeat, host: Workspace, context: MasterPlacementContext) async throws -> [String: Any] {
    guard !beat.targets.isEmpty else { return beat.command }
    let end = try beat.time + EditCommandRouter.frameTime(seconds: beat.seconds, rate: host.project.settings.frameRate)
    @MainActor func target(_ asset: UUID, at time: Time, preferred: UUID) throws -> UUID {
      let candidates = try ReadCommandRouter.placed(Editor.current(host.s3Project)).filter { placement in
        guard case .asset(let clip) = placement.item.content, clip.assetID == asset,
          placement.start <= time, (try? placement.start + placement.item.duration).map({ time < $0 }) == true else { return false }
        return true
      }
      if let named = candidates.first(where: { $0.item.id == preferred }) { return named.item.id }
      guard candidates.count == 1 else { throw EditError.invalid("The footage interval is missing or ambiguous; revise that beat.") }
      return candidates[0].item.id
    }
    for (original, asset) in beat.targets {
      let beforeEnd = try end - host.project.settings.frameRate.frame
      let endID = try target(asset, at: beforeEnd, preferred: original)
      let endReply = try await masterCommand(["cmd": "blade", "items": [endID.uuidString], "at": Timecode.format(end, rate: host.project.settings.frameRate)], context: context)
      guard endReply["ok"] as? Bool == true else { throw EditError.invalid("Could not isolate the beat's end.") }
      let startID = try target(asset, at: beat.time, preferred: original)
      let startReply = try await masterCommand(["cmd": "blade", "items": [startID.uuidString], "at": Timecode.format(beat.time, rate: host.project.settings.frameRate)], context: context)
      guard startReply["ok"] as? Bool == true else { throw EditError.invalid("Could not isolate the beat's start.") }
    }
    @MainActor func finalTarget(_ original: UUID, asset: UUID) throws -> UUID {
      let id = try target(asset, at: beat.time, preferred: original)
      guard let placed = try ReadCommandRouter.placed(Editor.current(host.s3Project)).first(where: { $0.item.id == id }),
        placed.start == beat.time, (try placed.start + placed.item.duration) == end else {
        throw EditError.invalid("That approved beat crosses an earlier layout cut. Revise its window; an effect was not applied to only part of the beat.")
      }
      return id
    }
    var command = beat.command
    if let id = (command["item"] as? String).flatMap(UUID.init(uuidString:)), let asset = beat.targets[id] { command["item"] = try finalTarget(id, asset: asset).uuidString }
    if let ids = command["items"] as? [String] { command["items"] = try ids.map { text in
      guard let id = UUID(uuidString: text), let asset = beat.targets[id] else { throw EditError.invalid("The beat lost its explicit footage identity.") }
      return try finalTarget(id, asset: asset).uuidString
    } }
    return command
  }
  func masterWillApply(session: UUID) throws {
    guard session == conversation, master != nil else { return }
    try masterCheck()
  }
  func masterApplied(session: UUID) {
    guard session == conversation, let pending = master else { return }
    pending.binding = (try? masterBinding()) ?? pending.binding
  }
  func masterAnalysisChanged() {
    guard let pending = master else { return }
    pending.binding = (try? masterBinding()) ?? pending.binding
  }

  func plain(_ error: Error) -> String {
    if case EditError.invalid(let m) = error { return m }
    return "The Claude panel couldn't start: \(error.localizedDescription)"
  }
  func noteStderr(_ text: String) { stderrTail = String((redacted(stderrTail + text) as? String ?? "").suffix(2000)) }
}

// MARK: the real child

/// A hidden final turn owns no editor socket and never enters the panel's stream handler.
@MainActor private final class PanelMemorySweep {
  static let message = "This conversation is pausing; the person may come back to it later. Read back over it once and update MEMORY.md with anything worth keeping, following your instructions. Reply with one short line."
  let conversation: UUID
  private let config: URL, configContents: Data
  private let child: PanelChild, memory: URL, backup: URL
  private let record: ([String: Any]) -> Void
  private let redact: (String) -> String
  private let validateStart: ([String: Any]) -> String?
  private let began = Date()
  private var deadline: DispatchWorkItem?
  private var reply = "", finished = false
  init(child: PanelChild, conversation: UUID, config: URL, home: URL, validateStart: @escaping ([String: Any]) -> String?, redact: @escaping (String) -> String, record: @escaping ([String: Any]) -> Void) throws {
    self.child = child; self.record = record; self.redact = redact; self.validateStart = validateStart
    self.conversation = conversation; self.config = config; configContents = try Data(contentsOf: config)
    memory = home.appendingPathComponent("MEMORY.md")
    let history = home.appendingPathComponent("history", isDirectory: true), fm = FileManager.default
    try fm.createDirectory(at: history, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let date = DateFormatter(); date.locale = Locale(identifier: "en_US_POSIX"); date.dateFormat = "yyyy-MM-dd-HHmm"
    let stem = "MEMORY-" + date.string(from: Date())
    var target = history.appendingPathComponent(stem + ".md"), suffix = 1
    while fm.fileExists(atPath: target.path) { suffix += 1; target = history.appendingPathComponent(stem + "-\(suffix).md") }
    try fm.copyItem(at: memory, to: target); backup = target
    try fm.setAttributes([.modificationDate: Date(), .posixPermissions: 0o600], ofItemAtPath: target.path)
    let files = try fm.contentsOfDirectory(at: history, includingPropertiesForKeys: [.contentModificationDateKey])
      .filter { $0.lastPathComponent.hasPrefix("MEMORY-") && $0.pathExtension == "md" }
      .sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
    for file in files.dropFirst(30) { try fm.removeItem(at: file) }
  }
  func start() {
    child.onEvent = { [weak self] object, _ in
      guard let self, let event = object as? [String: Any] else { return }
      if event["type"] as? String == "system" {
        let subtype = event["subtype"] as? String ?? ""
        if subtype.hasPrefix("hook_") {
          self.reply = "Claude Code ran your personal hooks, so Edit Better stopped it."
          self.finish("gate_failed"); return
        }
        if subtype == "init", let reason = self.validateStart(event) {
          self.reply = reason; self.finish("gate_failed"); return
        }
      }
      if event["type"] as? String == "assistant" {
        let blocks = ((event["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
        let text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: " ")
        self.reply = String((self.reply + self.redact(text)).prefix(200))
      } else if event["type"] as? String == "result" {
        if self.reply.isEmpty { self.reply = String(self.redact(event["result"] as? String ?? "").prefix(200)) }
        self.finish(event["is_error"] as? Bool == true ? "failed" : "complete")
      }
    }
    child.onExit = { [weak self] _ in self?.finish("exited") }
    let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.finish("timeout") } }
    deadline = work; DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: work)
    let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "text", "text": Self.message]]]]
    if let data = try? JSONSerialization.data(withJSONObject: message) { child.write(String(decoding: data, as: UTF8.self) + "\n") }
  }
  func finish(_ status: String) {
    guard !finished else { return }; finished = true
    deadline?.cancel(); deadline = nil
    child.onEvent = nil; child.onExit = nil
    if child.isRunning { child.signal(SIGKILL) }
    let fm = FileManager.default
    // A newer child of this project may already own this path; remove only this sweep's configuration.
    if (try? Data(contentsOf: config)) == configContents { try? fm.removeItem(at: config) }
    let size = (try? fm.attributesOfItem(atPath: memory.path)[.size]) as? NSNumber
    if !fm.fileExists(atPath: memory.path) || size?.intValue == 0 {
      try? fm.removeItem(at: memory)
      try? fm.copyItem(at: backup, to: memory)
    }
    record(["reply": String(reply.prefix(200)), "seconds": Date().timeIntervalSince(began), "status": status])
  }
}

@MainActor final class RealClaude: PanelChild {
  var onEvent: ((NSDictionary?, String) -> Void)?
  var onStderr: ((String) -> Void)?
  var onExit: ((Int32) -> Void)?
  private let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
  private let reader = StreamLines()
  init(executable: String, arguments: [String], environment: [String: String], folder: URL) {
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.environment = environment          // CL-03: exactly these names, nothing inherited
    process.currentDirectoryURL = folder        // CL-06
    process.standardInput = input; process.standardOutput = output; process.standardError = errors
  }
  var isRunning: Bool { process.isRunning }
  var pid: Int32 { process.processIdentifier }
  func start() throws {
    let deliver: @Sendable (Data) -> Void = { [weak self] line in
      nonisolated(unsafe) let parsed = (try? JSONSerialization.jsonObject(with: line)) as? NSDictionary   // parsed off the main thread
      let raw = String(decoding: line.prefix(4000), as: UTF8.self)
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.onEvent?(parsed, raw) } }
    }
    let reader = self.reader
    output.fileHandleForReading.readabilityHandler = { handle in
      let data = handle.availableData
      if data.isEmpty { handle.readabilityHandler = nil; return }
      for line in reader.feed(data) { deliver(line) }
    }
    errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
      let data = handle.availableData
      if data.isEmpty { handle.readabilityHandler = nil; return }
      let text = String(decoding: data, as: UTF8.self)
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.onStderr?(text) } }
    }
    process.terminationHandler = { [weak self] p in
      let status = p.terminationStatus
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { self?.onExit?(status) } }
    }
    try process.run()
  }
  func write(_ text: String) { try? input.fileHandleForWriting.write(contentsOf: Data(text.utf8)) }
  func signal(_ sig: Int32) {
    if process.isRunning {
      Darwin.kill(process.processIdentifier, sig)
      if sig == SIGKILL { process.waitUntilExit() }
    }
  }
}

/// Newline framing for a byte stream (thread-safe; fed from a pipe's handler queue).
final class StreamLines: @unchecked Sendable {
  private let lock = NSLock(); private var buffer = Data()
  func feed(_ data: Data) -> [Data] {
    lock.withLock {
      buffer.append(data)
      var lines: [Data] = []
      while let end = buffer.firstIndex(of: 10) {
        let line = Data(buffer[buffer.startIndex..<end]); buffer.removeSubrange(buffer.startIndex...end)
        if !line.isEmpty { lines.append(line) }
      }
      return lines
    }
  }
}

// MARK: CL-09 FakeClaude

/// A minimal MCP client over a child's stdio (FakeClaude's side of eb-mcp). Blocking reads stay off the main thread.
final class MCPClient: @unchecked Sendable {
  private let process = Process(), input = Pipe(), output = Pipe()
  private let queue = DispatchQueue(label: "FakeClaude MCP")
  private var nextID = 0
  private let reader = StreamLines(), lock = NSLock()
  private var pendingLines: [Data] = []
  init(command: String, arguments: [String], environment: [String: String]) {
    process.executableURL = URL(fileURLWithPath: command); process.arguments = arguments
    process.environment = environment
    process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
  }
  func start() throws { try process.run() }
  var running: Bool { process.isRunning }
  var pid: Int32 { process.processIdentifier }
  /// Ends the bridge child and releases BOTH pipe ends this side holds (BR-C4: a pipe per conversation leaked before).
  /// The read end closes on the serial queue, after any request still reading has seen the child's EOF.
  func close() {
    try? input.fileHandleForWriting.close()
    if process.isRunning { process.terminate() }
    let reading = output.fileHandleForReading
    queue.async { try? reading.close() }
  }
  /// One JSON-RPC request; notifications from the server (progress) are skipped.
  func request(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
    nonisolated(unsafe) let params = params
    return try await withCheckedThrowingContinuation { (done: CheckedContinuation<[String: Any], Error>) in
      queue.async { [self] in
        nextID += 1
        let id = nextID
        let message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { done.resume(throwing: EditError.invalid("bad MCP request")); return }
        data.append(10)
        do { try input.fileHandleForWriting.write(contentsOf: data) } catch { done.resume(throwing: error); return }
        while true {
          guard let line = nextLine() else { done.resume(throwing: EditError.invalid("eb-mcp closed")); return }
          guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
          if (object["id"] as? Int) == id { nonisolated(unsafe) let reply = object; done.resume(returning: reply); return }
        }
      }
    }
  }
  private func nextLine() -> Data? {
    while true {
      if !pendingLines.isEmpty { return pendingLines.removeFirst() }
      let data = output.fileHandleForReading.availableData
      if data.isEmpty { return nil }
      pendingLines.append(contentsOf: reader.feed(data))
    }
  }
}

/// CL-09: the in-app stand-in for `claude`. Script lines (Fixtures/panel/*.jsonl), played one user message at a time:
/// `{"init": {…}}` the start event (merged over a passing one built from eb-mcp's real tools/list; emitted
/// automatically at the first message when the turn has no `init` line), `{"hook": "<name>"}` a `system/hook_started`
/// event, `{"text": "…"}`, `{"tool": "<name>", "args": {…}, "repeat": n}` (through the REAL eb-mcp),
/// `{"sleep": seconds}`, `{"raw": "…"}` (a raw stdout line), `{"capture_env": true}` (CL-C1: runs /usr/bin/env with the
/// exact environment the real child would get), `{"crash": status}`, `{"end_turn": true, "result": {…}}`.
@MainActor final class FakeClaude: PanelChild {
  var onEvent: ((NSDictionary?, String) -> Void)?
  var onExit: ((Int32) -> Void)?
  private let script: URL, mcpConfig: URL, environment: [String: String], folder: URL, model: String, session: UUID
  private var lines: [[String: Any]] = [], cursor = 0, emittedInit = false, toolCounter = 0
  private var mcp: MCPClient?
  private var serverTools: [String] = []
  private var hasBrain = false
  private var play: Task<Void, Never>?
  private var alive = false
  /// Every tool call the fake made, with its result's error flag (checks read it).
  private(set) var calls: [(name: String, error: Bool)] = []
  /// Results and bridge latency, retained only by the scripted panel child for app proofs.
  private(set) var toolReceipts: [(content: Any, seconds: Double)] = []
  /// User messages this child received (a stale retry would show up as one too many).
  private(set) var messages = 0
  private(set) var receivedMessages: [String] = []
  static weak var current: FakeClaude?
  init(script: URL, mcpConfig: URL, environment: [String: String], folder: URL, model: String, session: UUID) {
    self.script = script; self.mcpConfig = mcpConfig; self.environment = environment; self.folder = folder; self.model = model; self.session = session
  }
  var isRunning: Bool { alive }
  var pid: Int32 { mcp?.pid ?? 0 }
  func start() throws {
    let text = try String(contentsOf: script, encoding: .utf8)
    lines = text.split(separator: "\n").compactMap { line in
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty, !trimmed.hasPrefix("//") else { return nil }
      return (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any]
    }
    // The bridge exactly as Claude Code would start it: command, args and env from the conversation's mcp.json.
    let config = try JSONSerialization.jsonObject(with: Data(contentsOf: mcpConfig)) as? [String: Any]
    guard let server = (config?["mcpServers"] as? [String: Any])?[ClaudeLaunch.server] as? [String: Any], let command = server["command"] as? String else {
      throw EditError.invalid("FakeClaude: mcp.json has no editbetter server")
    }
    hasBrain = (config?["mcpServers"] as? [String: Any])?["second-brain"] != nil
    var env = environment
    for (k, v) in (server["env"] as? [String: String]) ?? [:] { env[k] = v }
    let client = MCPClient(command: command, arguments: server["args"] as? [String] ?? [], environment: env)
    try client.start()
    mcp = client; alive = true; FakeClaude.current = self
  }
  func write(_ text: String) {
    guard alive else { return }
    messages += 1; receivedMessages.append(text)
    // Old fixture scripts predate the hidden final turn. An exhausted script replies without touching any tool.
    if cursor >= lines.count, text.contains(PanelMemorySweep.message) {
      play = Task { @MainActor [weak self] in
        self?.emit(["type": "result", "is_error": false, "result": "nothing new."])
      }
      return
    }
    play = Task { @MainActor [weak self] in await self?.playTurn() }
  }
  func signal(_ sig: Int32) {
    guard alive else { return }
    alive = false
    play?.cancel(); mcp?.close()
    let status = sig
    DispatchQueue.main.async { MainActor.assumeIsolated { self.onExit?(128 + status) } }
  }
  private func emit(_ event: [String: Any]) {
    guard alive else { return }
    let data = (try? JSONSerialization.data(withJSONObject: event)) ?? Data()
    onEvent?((try? JSONSerialization.jsonObject(with: data)) as? NSDictionary, String(decoding: data, as: UTF8.self))
  }
  private func initEvent(_ overrides: [String: Any]) -> [String: Any] {
    var event: [String: Any] = ["type": "system", "subtype": "init", "session_id": session.uuidString.lowercased(), "cwd": folder.path,
      "tools": Array(ClaudeLaunch.expectedTools(Set(serverTools))).sorted(), "mcp_servers": [["name": ClaudeLaunch.server, "status": "connected", "source": "dynamic"]],
      "model": ClaudeSession.modelChoices.first { $0.key == model }?.id ?? "claude-sonnet-5-5", "permissionMode": "dontAsk", "apiKeySource": "none", "claude_code_version": "fake"]
    if hasBrain {
      event["mcp_servers"] = (event["mcp_servers"] as? [[String: Any]] ?? []) + [["name": "second-brain", "status": overrides["brain_status"] as? String ?? "connected"]]
      event["tools"] = (event["tools"] as? [String] ?? []) + ClaudeLaunch.brainReads
    }
    for (k, v) in overrides where !["extra_tools", "extra_servers", "brain_status"].contains(k) { event[k] = v }
    if let extra = overrides["extra_tools"] as? [String] { event["tools"] = (event["tools"] as? [String] ?? []) + extra }
    if let extra = overrides["extra_servers"] as? [[String: Any]] { event["mcp_servers"] = (event["mcp_servers"] as? [[String: Any]] ?? []) + extra }
    return event
  }
  private func playTurn() async {
    guard let mcp else { return }
    if !emittedInit {
      do {
        _ = try await mcp.request("initialize", ["protocolVersion": "2025-11-25", "capabilities": [String: Any](), "clientInfo": ["name": "FakeClaude", "version": "1"]])
        let list = try await mcp.request("tools/list", [:])
        serverTools = (((list["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
      } catch { emit(["type": "result", "subtype": "error_during_execution", "is_error": true, "result": "FakeClaude: eb-mcp handshake failed: \(error)"]); return }
      let turn = lines[cursor...].prefix { $0["end_turn"] == nil }
      if !turn.contains(where: { $0["init"] != nil }) { emittedInit = true; emit(initEvent([:])) }
    }
    while cursor < lines.count, alive, !Task.isCancelled {
      let line = lines[cursor]; cursor += 1
      if let overrides = line["init"] as? [String: Any] { emittedInit = true; emit(initEvent(overrides)) }
      else if let hook = line["hook"] as? String { emit(["type": "system", "subtype": "hook_started", "hook_name": hook]) }
      else if let text = line["text"] as? String { emit(["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": text]]]]) }
      else if let raw = line["raw"] as? String { onEvent?((try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? NSDictionary, raw) }
      else if let seconds = (line["sleep"] as? NSNumber)?.doubleValue { try? await Task.sleep(for: .milliseconds(Int(seconds * 1000))) }
      else if line["capture_env"] != nil { emit(["type": "system", "subtype": "fake_env", "env": await Self.capture(environment)]) }
      else if let status = (line["crash"] as? NSNumber)?.int32Value { alive = false; mcp.close(); onExit?(status); return }
      else if let name = line["tool"] as? String {
        let args = line["args"] as? [String: Any] ?? [:]
        for _ in 0..<max(1, (line["repeat"] as? Int) ?? 1) {
          guard alive, !Task.isCancelled else { return }
          toolCounter += 1
          let id = "toolu_fake_\(toolCounter)"
          emit(["type": "assistant", "message": ["role": "assistant", "content": [["type": "tool_use", "id": id, "name": "mcp__\(ClaudeLaunch.server)__" + name, "input": args]]]])
          let began = ProcessInfo.processInfo.systemUptime
          var isError = true
          var content: Any = "no reply"
          do {
            let reply = try await mcp.request("tools/call", ["name": name, "arguments": args])
            let result = reply["result"] as? [String: Any] ?? [:]
            isError = result["isError"] as? Bool ?? (reply["error"] != nil)
            content = result["content"] ?? reply["error"] ?? "no result"
          } catch { content = "FakeClaude: \(error)" }
          guard alive, !Task.isCancelled else { return }
          calls.append((name, isError))
          toolReceipts.append((content, ProcessInfo.processInfo.systemUptime - began))
          emit(["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "is_error": isError, "content": content]]]])
        }
      } else if line["end_turn"] != nil {
        var result: [String: Any] = ["type": "result", "subtype": "success", "is_error": false, "num_turns": 1, "duration_ms": 0,
          "usage": ["input_tokens": 0, "output_tokens": 0, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0], "total_cost_usd": 0]
        for (k, v) in (line["result"] as? [String: Any]) ?? [:] { result[k] = v }
        emit(result); return
      }
    }
    if alive && !Task.isCancelled { emit(["type": "result", "subtype": "success", "is_error": false, "num_turns": 1, "usage": [String: Any](), "total_cost_usd": 0]) }
  }
  /// CL-C1: the environment a child really receives (Process with exactly this dictionary, as RealClaude does).
  static func capture(_ environment: [String: String]) async -> [String: String] {
    await Task.detached {
      let p = Process(), pipe = Pipe()
      p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.environment = environment; p.standardOutput = pipe
      guard (try? p.run()) != nil else { return [:] }
      let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
      var out: [String: String] = [:]
      for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
        guard let eq = line.firstIndex(of: "=") else { continue }
        out[String(line[..<eq])] = String(line[line.index(after: eq)...])
      }
      return out
    }.value
  }
}
