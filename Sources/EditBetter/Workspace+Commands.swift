import EditBetterCore

// TIDY T-B (R1-3): the dispatcher and its protocols live in EditBetterCore now; Workspace's two optional
// command conformances stay app-side, unchanged (moved here from WorkspaceCommands.swift).
// H12 (foreman, merge 10/4): lane 3's Workspace.commandViewerContext provides the displayed context.
extension Workspace: CommandViewerContextProviding {}
extension Workspace:CommandComparePairProviding {}
