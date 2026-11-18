#if os(macOS)
    import AppKit
    import Foundation
    import OSLog

    @MainActor
    extension LocalActionsController {
        private static let localActionLogger = Logger(subsystem: "de.max-heidinger.PReek", category: "LocalActions")
        static let jiraWorkspaces: JiraWorkspaceCoordinator = .init(dependencies: .init(
            chooseWorkspace: { candidates in
                let alert = NSAlert()
                alert.messageText = String(localized: "Choose a linked workspace")
                alert.informativeText = String(localized: "More than one repository and branch explicitly links this ticket. Select the work you want to resume.")
                let chooser = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 560, height: 28))
                chooser.addItems(withTitles: candidates.map { "\($0.workspace) — \($0.branch)" })
                alert.accessoryView = chooser
                alert.addButton(withTitle: String(localized: "Resume Workspace"))
                alert.addButton(withTitle: String(localized: "Cancel"))
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertFirstButtonReturn,
                      candidates.indices.contains(chooser.indexOfSelectedItem) else { return nil }
                return candidates[chooser.indexOfSelectedItem]
            },
            details: { try await LocalPullRequestAPI.details(for: $0) },
            evidence: { try await LocalPullRequestAPI.associationDiscussion(for: $0) },
            existingPullRequests: { LocalActionsCleanup.shared.registry.workspaces },
            recentRepositories: { LocalActionsController.shared.repositoryMappings.map { URL(fileURLWithPath: $0.path, isDirectory: true) } },
            reportUnavailablePullRequest: { _ in localActionLogger.notice("Skipped an unverifiable prior PR workspace during Jira association.") }
        ))

        static let shared: LocalActionsController = .init(
            defaults: .standard,
            dependencies: Dependencies(
                discoverEditors: { LocalEditor.discover() },
                chooseRepository: { key, reason, initialDirectory in
                    let panel = NSOpenPanel()
                    panel.title = String(localized: "Choose an existing local clone")
                    panel.message = [reason, String(localized: "Select your existing clone of \(key). PReek never clones repositories automatically.")]
                        .compactMap { $0 }.joined(separator: "\n\n")
                    panel.prompt = String(localized: "Use Clone")
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.allowsMultipleSelection = false
                    panel.canCreateDirectories = false
                    panel.directoryURL = initialDirectory
                    NSApp.activate(ignoringOtherApps: true)
                    return panel.runModal() == .OK ? panel.url : nil
                },
                prepareWorkspace: { request, clone, root in
                    try await LocalWorkspaceService.shared.prepare(pullRequestURL: request, clone: clone, root: root) {
                        try await LocalPullRequestAPI.metadata(for: request)
                    }
                },
                registerWorkspace: { request, workspace in
                    try LocalActionsCleanup.shared.register(pullRequest: request, workspace: workspace)
                    LocalActionsCleanup.shared.noteUse(workspace.url)
                },
                openEditor: { editor, workspace in
                    LocalActionsCleanup.shared.beginUse(workspace)
                    defer { LocalActionsCleanup.shared.endUse(workspace) }
                    _ = try await NSWorkspace.shared.open(
                        [workspace],
                        withApplicationAt: editor.applicationURL,
                        configuration: NSWorkspace.OpenConfiguration()
                    )
                },
                launchAgent: { action, pullRequestURL, workspace, executable in
                    let lock = try LocalWorkspaceLock(state: workspace.state)
                    defer { withExtendedLifetime(lock) {} }
                    LocalActionsCleanup.shared.beginUse(workspace.url)
                    defer { LocalActionsCleanup.shared.endUse(workspace.url) }
                    try await LocalAgentLauncher.launch(action, pullRequestURL: pullRequestURL, workspace: workspace, executable: executable)
                },
                showError: { error in
                    let details = error as NSError
                    localActionLogger.error("Local action failed: \(details.domain, privacy: .public) \(details.code); \(error.localizedDescription, privacy: .private)")
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = String(localized: "Could not complete local action")
                    alert.informativeText = error.localizedDescription
                    alert.addButton(withTitle: String(localized: "OK"))
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                },
                chooseWorkspaceUpdate: { warning, canForceUpdate in
                    localActionLogger.notice("Checkout update skipped: \(warning, privacy: .public)")
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = String(localized: "PR workspace update skipped")
                    alert.informativeText = warning
                    alert.addButton(withTitle: String(localized: "Open Unchanged"))
                    if canForceUpdate {
                        alert.addButton(withTitle: String(localized: "Force Update…"))
                    }
                    alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
                    NSApp.activate(ignoringOtherApps: true)
                    switch alert.runModal() {
                    case .alertFirstButtonReturn: return .openUnchanged
                    case .alertSecondButtonReturn where canForceUpdate: return .forceUpdate
                    default: return .cancel
                    }
                },
                confirmForceUpdate: { workspace in
                    let alert = NSAlert()
                    alert.alertStyle = .critical
                    alert.messageText = String(localized: "Discard all local workspace data?")
                    alert.informativeText = String(localized: "Before continuing, stop ALL processes using \(workspace.path), including editors, agents, builds, terminals, and Git operations. Force update removes and recreates this checkout at the latest PR revision. This deletes ALL uncommitted edits, staged changes, untracked and ignored files, local submodule data, unfinished Git operations, and worktree locks. The current committed HEAD is retained in a backup ref. This cannot be undone for uncommitted data.")
                    alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\r"
                    alert.addButton(withTitle: String(localized: "Discard Local Data and Update")).hasDestructiveAction = true
                    NSApp.activate(ignoringOtherApps: true)
                    return alert.runModal() == .alertSecondButtonReturn
                },
                forceUpdateWorkspace: { request, workspace in
                    try await LocalWorkspaceService.shared.forceUpdate(pullRequestURL: request, workspace: workspace) {
                        try await LocalPullRequestAPI.metadata(for: request)
                    }
                },
                jira: JiraDependencies(
                    fetchIssue: { key, configuration in try await JiraService(configuration: configuration).issue(key: key) },
                    launch: { action, issue, root, executable in
                        let dialog = JiraLaunchDialog(issueKey: issue.key)
                        defer { dialog.close() }
                        guard let workspace = try await jiraWorkspaces.prepare(
                            issue: issue, root: root,
                            chooseRepository: { recent, branch in
                                await dialog.chooseRepository(recent: recent, branch: branch)
                            }
                        ) else { return false }
                        let lock = try LocalWorkspaceLock(state: workspace.state)
                        defer { withExtendedLifetime(lock) {} }
                        LocalActionsCleanup.shared.beginUse(workspace.url)
                        defer { LocalActionsCleanup.shared.endUse(workspace.url) }
                        try Task.checkCancellation()
                        await dialog.startingAgent()
                        try Task.checkCancellation()
                        try LocalAgentLauncher.launchJira(issue, action: action, workspace: workspace, executable: executable)
                        return true
                    }
                ),
                associatedJiraWorkspace: { url in
                    let configuration = ConfigService.jira
                    guard configuration.enabled else { return nil }
                    return try await jiraWorkspaces.associatedWorkspace(for: url, serverURL: configuration.serverURL)
                },
                rememberPullRequest: { url, workspace in
                    guard ConfigService.jira.enabled else { return }
                    try await jiraWorkspaces.remember(pullRequest: url, workspace: workspace)
                }
            )
        )
    }
#endif
