#if os(macOS)
    import AppKit
    import Combine
    import Foundation

    struct LocalRepositoryMapping: Codable, Identifiable, Equatable {
        var id: String
        var path: String
    }

    /// Owns shared preferences and workspace preparation for editor and agent actions.
    @MainActor
    final class LocalActionsController: ObservableObject {
        enum Destination {
            case editor
            case agent(LocalAgentAction)
        }

        /// Resolved before preparation so settings changes cannot switch the requested application.
        private enum Handoff {
            case editor(LocalEditor)
            case agent(LocalAgentAction, executable: String)

            var progress: LocalActionProgress {
                switch self {
                case let .editor(editor): .openingEditor(editor.name)
                case .agent: .startingAgent
                }
            }
        }

        enum WorkspaceUpdateChoice {
            case openUnchanged, forceUpdate, cancel
        }

        /// Side-effect boundaries; production wiring lives in LocalActionsController+Live.
        struct Dependencies {
            var discoverEditors: () -> [LocalEditor]
            var chooseRepository: (_ key: String, _ reason: String?, _ initialDirectory: URL) -> URL?
            var prepareWorkspace: (_ pullRequest: URL, _ clone: URL, _ root: URL) async throws -> LocalWorkspaceService.PreparedWorkspace
            var registerWorkspace: (_ pullRequest: PullRequest, _ workspace: LocalWorkspaceService.PreparedWorkspace) async throws -> Void
            var openEditor: (_ editor: LocalEditor, _ workspace: URL) async throws -> Void
            var launchAgent: (_ action: LocalAgentAction, _ pullRequestURL: URL, _ workspace: LocalWorkspaceService.PreparedWorkspace, _ executable: String) async throws -> Void
            var showError: (Error) -> Void
            var chooseWorkspaceUpdate: (_ warning: String, _ canForceUpdate: Bool) -> WorkspaceUpdateChoice
            var confirmForceUpdate: (URL) -> Bool
            var forceUpdateWorkspace: (URL, LocalWorkspaceService.PreparedWorkspace) async throws -> LocalWorkspaceService.PreparedWorkspace
            var jira: JiraDependencies? = nil
            var associatedJiraWorkspace: (URL) async throws -> LocalWorkspaceService.PreparedWorkspace? = { _ in nil }
            var rememberPullRequest: (URL, LocalWorkspaceService.PreparedWorkspace) async throws -> Void = { _, _ in }
        }

        struct JiraDependencies {
            var fetchIssue: (String, JiraConfiguration) async throws -> JiraIssue
            /// Includes the repository/branch dialog, workspace preparation, and agent handoff.
            var launch: (LocalAgentAction, JiraIssue, URL, String) async throws -> Bool
        }

        @Published var agentActions: [LocalAgentAction] {
            didSet { persist(agentActions, key: .actions) }
        }

        @Published var jiraAgentActions: [LocalAgentAction] {
            didSet { persist(jiraAgentActions, key: .jiraActions) }
        }

        @Published var workspacePath: String {
            didSet { defaults.set(workspacePath, forKey: Preference.workspacePath.key) }
        }

        @Published var ompPath: String {
            didSet { defaults.set(ompPath, forKey: Preference.ompPath.key) }
        }

        @Published var selectedEditorID: String? {
            didSet { defaults.set(selectedEditorID, forKey: Preference.editorID.key) }
        }

        @Published private(set) var installedEditors: [LocalEditor]
        @Published private(set) var repositoryMappings: [LocalRepositoryMapping] {
            didSet { persist(repositoryMappings, key: .repositoryMappings) }
        }

        @Published private(set) var pullRequestProgress: [URL: LocalActionProgress] = [:]
        @Published private(set) var preparingJiraIssues: Set<URL> = []

        private let defaults: UserDefaults

        private let dependencies: Dependencies

        init(defaults: UserDefaults, dependencies: Dependencies) {
            self.defaults = defaults
            self.dependencies = dependencies
            agentActions = Self.decode([LocalAgentAction].self, from: defaults, key: .actions) ?? LocalAgentAction.defaults
            jiraAgentActions = Self.decode([LocalAgentAction].self, from: defaults, key: .jiraActions) ?? LocalAgentAction.jiraDefaults
            repositoryMappings = Self.decode([LocalRepositoryMapping].self, from: defaults, key: .repositoryMappings) ?? []
            workspacePath = defaults.string(forKey: Preference.workspacePath.key)
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".preek").path
            ompPath = defaults.string(forKey: Preference.ompPath.key) ?? "/opt/homebrew/bin/omp"
            installedEditors = dependencies.discoverEditors()
            selectedEditorID = LocalEditor.preferredID(
                savedID: defaults.string(forKey: Preference.editorID.key),
                installedIDs: installedEditors.map(\.id)
            )
        }

        var selectedEditor: LocalEditor? {
            installedEditors.first { $0.id == selectedEditorID }
        }

        var editorActionTitle: String {
            selectedEditor.map { String(localized: "Open in \($0.name)") } ?? String(localized: "Editor unavailable")
        }

        func refreshEditors() {
            installedEditors = dependencies.discoverEditors()
            selectedEditorID = LocalEditor.preferredID(savedID: selectedEditorID, installedIDs: installedEditors.map(\.id))
        }

        func addAgentAction() {
            agentActions.append(LocalAgentAction(name: String(localized: "Custom action"), prompt: "", kind: .custom))
        }

        func removeAgentAction(id: UUID) {
            agentActions.removeAll { $0.id == id && $0.kind == .custom }
        }

        func addJiraAgentAction() {
            jiraAgentActions.append(LocalAgentAction(name: String(localized: "Custom action"), prompt: "", kind: .custom))
        }

        func removeJiraAgentAction(id: UUID) {
            jiraAgentActions.removeAll { $0.id == id && $0.kind == .custom }
        }

        func removeRepositoryMapping(id: String) {
            repositoryMappings.removeAll { $0.id == id }
        }

        func changeRepositoryMapping(id: String) {
            _ = chooseRepository(for: id)
        }

        func isPreparing(_ pullRequest: PullRequest) -> Bool {
            pullRequestProgress[pullRequest.url] != nil
        }

        func isPreparingJira(_ issue: JiraIssue) -> Bool {
            preparingJiraIssues.contains(issue.url)
        }

        @discardableResult
        func launchJira(_ issue: JiraIssue, action: LocalAgentAction, configuration: JiraConfiguration) async -> Bool {
            guard let jira = dependencies.jira, configuration.enabled,
                  preparingJiraIssues.insert(issue.url).inserted else { return false }
            defer { preparingJiraIssues.remove(issue.url) }
            await Task.yield()
            do {
                try Task.checkCancellation()
                guard case let .agent(_, executable) = try resolve(.agent(action)) else { return false }
                let fresh = try await jira.fetchIssue(issue.key, configuration)
                try Task.checkCancellation()
                guard fresh.key == issue.key,
                      let canonical = JiraWorkspaceCoordinator.canonicalTicketURL(issue.url),
                      JiraWorkspaceCoordinator.canonicalTicketURL(fresh.url) == canonical
                else {
                    throw LocalActionError(message: String(localized: "Jira returned a different issue. Nothing was changed."))
                }
                let root = try URL(fileURLWithPath: expandedAbsolutePath(workspacePath, label: String(localized: "Workspace root")), isDirectory: true)
                let launched = try await jira.launch(action, fresh, root, executable)
                try Task.checkCancellation()
                return launched
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return false }
                dependencies.showError(error)
                return false
            }
        }

        @discardableResult
        func launch(_ destination: Destination, for pullRequest: PullRequest) async -> Bool {
            guard pullRequestProgress[pullRequest.url] == nil else { return false }
            pullRequestProgress[pullRequest.url] = .preparing
            defer { pullRequestProgress.removeValue(forKey: pullRequest.url) }
            // Let SwiftUI display the busy state before validation or a folder picker.
            await Task.yield()

            do {
                try Task.checkCancellation()
                let handoff = try resolve(destination)
                guard var workspace = try await prepareWorkspace(for: pullRequest) else { return false }
                try Task.checkCancellation()
                if let warning = workspace.updateWarning {
                    let choice = dependencies.chooseWorkspaceUpdate(warning, workspace.isManaged)
                    try Task.checkCancellation()
                    switch choice {
                    case .cancel:
                        return false
                    case .openUnchanged:
                        break
                    case .forceUpdate:
                        guard workspace.isManaged, dependencies.confirmForceUpdate(workspace.url) else { return false }
                        try Task.checkCancellation()
                        workspace = try await dependencies.forceUpdateWorkspace(pullRequest.url, workspace)
                        try Task.checkCancellation()
                    }
                }
                pullRequestProgress[pullRequest.url] = handoff.progress
                // Paint the handoff state before opening an application or running AppleScript.
                await Task.yield()
                try Task.checkCancellation()
                switch handoff {
                case let .editor(editor):
                    try await dependencies.openEditor(editor, workspace.url)
                case let .agent(action, executable):
                    try await dependencies.launchAgent(action, pullRequest.url, workspace, executable)
                }
                try Task.checkCancellation()
                return true
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return false }
                dependencies.showError(error)
                return false
            }
        }

        @discardableResult
        func openWorkspaceInEditor(_ url: URL) async -> Bool {
            do {
                try Task.checkCancellation()
                guard case let .editor(editor) = try resolve(.editor) else { return false }
                let workspace = try LocalWorkspaceSafety.physicalURL(url)
                _ = try await LocalWorkspaceSafety.validateClone(workspace)
                try Task.checkCancellation()
                try await dependencies.openEditor(editor, workspace)
                return true
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return false }
                dependencies.showError(error)
                return false
            }
        }

        private func resolve(_ destination: Destination) throws -> Handoff {
            switch destination {
            case .editor:
                guard let editor = selectedEditor else {
                    throw LocalActionError(message: String(localized: "Select an installed editor in Settings → Local actions."))
                }
                return .editor(editor)
            case let .agent(action):
                guard action.hasPrompt else {
                    throw LocalActionError(message: String(localized: "Enter a prompt for this action in Settings before launching it."))
                }
                let program = ompPath.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !program.isEmpty else {
                    throw LocalActionError(message: String(localized: "Enter the OMP executable path in Settings."))
                }
                let executable = program.hasPrefix("~") ? try expandedAbsolutePath(program, label: String(localized: "OMP executable")) : program
                return .agent(action, executable: executable)
            }
        }

        private func prepareWorkspace(for pullRequest: PullRequest) async throws -> LocalWorkspaceService.PreparedWorkspace? {
            if let associated = try await dependencies.associatedJiraWorkspace(pullRequest.url) {
                return associated
            }
            let identity = try LocalWorkspaceService.identity(for: pullRequest.url)
            let root = try URL(fileURLWithPath: expandedAbsolutePath(workspacePath, label: String(localized: "Workspace root")), isDirectory: true)
            var candidate = repositoryMappings.first(where: { $0.id == identity.repositoryKey })
                .map { URL(fileURLWithPath: $0.path, isDirectory: true) }
                ?? chooseRepository(for: identity.repositoryKey)

            while let clone = candidate {
                try Task.checkCancellation()
                let workspace: LocalWorkspaceService.PreparedWorkspace
                do {
                    workspace = try await dependencies.prepareWorkspace(pullRequest.url, clone, root)
                } catch let error as LocalWorkspaceService.InvalidRepository {
                    try Task.checkCancellation()
                    removeRepositoryMapping(id: identity.repositoryKey)
                    candidate = chooseRepository(for: identity.repositoryKey, reason: error.localizedDescription)
                    continue
                }
                try Task.checkCancellation()
                if workspace.isManaged {
                    try await dependencies.registerWorkspace(pullRequest, workspace)
                }
                try Task.checkCancellation()
                try await dependencies.rememberPullRequest(pullRequest.url, workspace)
                return workspace
            }
            return nil
        }

        private func chooseRepository(for key: String, reason: String? = nil) -> URL? {
            let initialDirectory = repositoryMappings.first(where: { $0.id == key })
                .map { URL(fileURLWithPath: $0.path, isDirectory: true) }
                ?? FileManager.default.homeDirectoryForCurrentUser
            guard let url = dependencies.chooseRepository(key, reason, initialDirectory) else { return nil }

            let canonicalURL = url.resolvingSymlinksInPath()
            let mapping = LocalRepositoryMapping(id: key, path: canonicalURL.path)
            if let index = repositoryMappings.firstIndex(where: { $0.id == key }) {
                repositoryMappings[index] = mapping
            } else {
                repositoryMappings.append(mapping)
            }
            return canonicalURL
        }

        private func expandedAbsolutePath(_ path: String, label: String) throws -> String {
            let value = path.trimmingCharacters(in: .whitespacesAndNewlines)
            let expanded = (value as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/"), !expanded.contains("\0") else {
                throw LocalActionError(message: String(localized: "\(label) must be an absolute path or begin with ~/."))
            }
            return expanded
        }

        enum Preference: String {
            case actions, jiraActions, workspacePath, ompPath, editorID, repositoryMappings, automaticCleanup

            var key: String {
                "localActions.\(rawValue)"
            }
        }

        private func persist(_ value: some Encodable, key: Preference) {
            if let data = try? JSONEncoder().encode(value) {
                defaults.set(data, forKey: key.key)
            }
        }

        private static func decode<T: Decodable>(_ type: T.Type, from defaults: UserDefaults, key: Preference) -> T? {
            defaults.data(forKey: key.key).flatMap { try? JSONDecoder().decode(type, from: $0) }
        }
    }
#endif
