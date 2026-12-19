import Foundation
import EditBetterCore

/// TIDY T-B: the socket, `configure`, `socketPath` and `stop` moved to EditBetterCore (CommandEndpoint.swift there).
/// App side keeps the launch switch. The old
/// NSApplication.willTerminate observer is gone: AppDelegate.applicationWillTerminate calls `stop()` (R1-4).
extension CommandEndpoint {
  @MainActor static func startIfEnabled(host:CommandHost) {
    do { try configure(host:host,enabled:ProcessInfo.processInfo.environment["EDITBETTER_COMMANDS"] == "1" || UserDefaults.standard.bool(forKey:"EditBetterClaudeCommands")) }
    catch { NSLog("Claude command socket unavailable: %@",String(describing:error)) }
  }
}
