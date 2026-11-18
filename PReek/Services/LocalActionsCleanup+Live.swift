#if os(macOS)
    import Foundation

    @MainActor
    extension LocalActionsCleanup {
        static let shared = LocalActionsCleanup(dependencies: .init(
            jiraRecords: { try LocalActionsController.jiraWorkspaces.recordsForCleanup() },
            withJiraRemoval: { record, operation in
                try await LocalActionsController.jiraWorkspaces.withCleanupRemoval(record, operation: operation)
            },
            pullRequestCompleted: { try await LocalPullRequestAPI.isCompleted(for: $0) },
            jiraCompleted: { url in
                let configuration = ConfigService.jira
                guard configuration.enabled else {
                    throw LocalActionError(message: String(localized: "Jira is disabled. Workspace completion is unknown."))
                }
                return try await JiraService(configuration: configuration).isCompleted(issueURL: url)
            },
            workspaceProcesses: { try await LocalWorkspaceActivity.processesUsing($0) }
        ))
    }
#endif
