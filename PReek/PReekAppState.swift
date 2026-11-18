import OSLog
import SwiftUI
import TipKit

/// Owns the live models; platform apps attach their lifecycle before starting services.
@MainActor
final class PReekAppState: ObservableObject {
    let pullRequestsViewModel = PullRequestsViewModel()
    let configViewModel: ConfigViewModel
    let jiraIssuesViewModel: JiraIssuesViewModel

    private let logger = Logger()
    #if os(macOS)
        private lazy var workspaceCleanup = WorkspaceCleanupScheduler(cleanup: .shared)
    #endif

    init() {
        let config = ConfigViewModel()
        configViewModel = config
        jiraIssuesViewModel = JiraIssuesViewModel(config: config)
    }

    func start() {
        #if DEBUG
            // Don't fetch real data for previews.
            guard ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" else {
                return
            }
        #endif

        do {
            try Tips.configure()
        } catch {
            logger.error("Error initializing tips: \(error)")
        }

        pullRequestsViewModel.triggerUpdatePullRequests()
        pullRequestsViewModel.startFetchTimer()
        #if os(macOS)
            workspaceCleanup.start()
        #endif
        if !configViewModel.token.isEmpty {
            jiraIssuesViewModel.start()
        }
    }
}
