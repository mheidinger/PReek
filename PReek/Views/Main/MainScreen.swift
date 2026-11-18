import SwiftUI

struct MainScreen: View {
    @ObservedObject var pullRequestsViewModel: PullRequestsViewModel
    @ObservedObject var jiraIssuesViewModel: JiraIssuesViewModel
    @EnvironmentObject private var configViewModel: ConfigViewModel
    @AppStorage("selectedWorkView") private var selectedView = "pull-requests"

    private var showsJira: Bool {
        configViewModel.jira.enabled && selectedView == "jira"
    }

    var body: some View {
        VStack(spacing: 0) {
            if configViewModel.jira.enabled {
                Picker("View", selection: $selectedView) {
                    Text("Pull Requests").tag("pull-requests")
                    Text("Jira").tag("jira")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal)
                .padding(.vertical, 8)
            }

            if showsJira {
                JiraIssuesView(model: jiraIssuesViewModel)
            } else {
                #if os(macOS)
                    VStack {
                        content
                            .frame(maxHeight: .infinity, alignment: .center)

                        StatusBarView(pullRequestsViewModel: pullRequestsViewModel)
                            .background(.background.opacity(0.7))
                    }
                #else
                    PullRequestsList(pullRequestsViewModel: pullRequestsViewModel) {
                        if let lastUpdated = pullRequestsViewModel.lastUpdated {
                            Text("Last updated at \(lastUpdated.formatted(date: .omitted, time: .shortened))")
                                .frame(maxWidth: .infinity)
                        }
                    }
                #endif
            }
        }
        .onAppear { validateSelection() }
        .onChange(of: configViewModel.jira.enabled) { _, _ in validateSelection() }
        .onChange(of: selectedView) { _, _ in validateSelection() }
    }

    private func validateSelection() {
        if selectedView != "pull-requests", selectedView != "jira" || !configViewModel.jira.enabled {
            selectedView = "pull-requests"
        }
    }

    #if os(macOS)
        @ViewBuilder
        var content: some View {
            if !pullRequestsViewModel.pullRequests.isEmpty {
                PullRequestsDisclosureGroupList(
                    pullRequests: pullRequestsViewModel.pullRequests,
                    setRead: pullRequestsViewModel.setRead,
                    viewerLogin: pullRequestsViewModel.viewer?.login
                )
            } else if pullRequestsViewModel.error != nil {
                VStack {
                    Image(systemName: "icloud.slash")
                        .font(.largeTitle)
                    Text("No Connection")
                        .foregroundStyle(.secondary)
                }
            } else if pullRequestsViewModel.isRefreshing {
                VStack {
                    ProgressView()
                    Text("Loading Pull Requests...")
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("You are done for today! 🎉")
                    .font(.title2)
            }
        }
    #endif
}

#Preview {
    @ObservedObject var pullRequestsViewModel = PullRequestsViewModel(initialPullRequests: [
        PullRequest.preview(id: "1", title: "short"),
        PullRequest.preview(id: "2", title: "long long long long long long long long long long long long long long long long long long long"),
        PullRequest.preview(id: "3", lastUpdated: Calendar.current.date(byAdding: .day, value: -1, to: Date())!),
        PullRequest.preview(id: "4", lastUpdated: Calendar.current.date(byAdding: .day, value: -3, to: Date())!),
        PullRequest.preview(id: "5"),
    ])
    let config = ConfigViewModel()
    return MainScreen(pullRequestsViewModel: pullRequestsViewModel, jiraIssuesViewModel: JiraIssuesViewModel(config: config, offlineIssues: []))
        .environmentObject(config)
}
