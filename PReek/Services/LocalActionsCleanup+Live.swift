#if os(macOS)
    import Foundation

    @MainActor
    extension LocalActionsCleanup {
        static let shared = LocalActionsCleanup(dependencies: .init(
            jiraRecords: { try LocalActionsController.jiraWorkspaces.recordsForCleanup() },
            withJiraRemoval: { record, operation in
                try await LocalActionsController.jiraWorkspaces.withCleanupRemoval(record, operation: operation)
            },
            pullRequestState: { try await LocalPullRequestAPI.cleanupState(for: $0) },
            jiraState: { url in
                let configuration = ConfigService.jira
                guard configuration.enabled else {
                    throw LocalActionError(message: String(localized: "Jira is disabled. Workspace completion is unknown."))
                }
                return try await JiraService(configuration: configuration).cleanupState(issueURL: url)
            },
            workspaceProcesses: { try await LocalWorkspaceActivity.processesUsing($0) }
        ))
    }
#endif
