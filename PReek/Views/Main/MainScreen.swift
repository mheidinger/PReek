import SwiftUI

struct MainScreen: View {
    @ObservedObject var pullRequestsViewModel: PullRequestsViewModel
    @ObservedObject var jiraIssuesViewModel: JiraIssuesViewModel
    @EnvironmentObject private var configViewModel: ConfigViewModel
    @AppStorage(MainScreen.selectionKey) private var selectedView = "pull-requests"

    private static let selectionKey = "selectedWorkView"

    #if os(macOS)
        static func resetJiraSelection() {
            let defaults = UserDefaults.standard
            if defaults.string(forKey: selectionKey) == "jira" {
                defaults.removeObject(forKey: selectionKey)
            }
        }
    #endif

    private var showsJira: Bool {
        configViewModel.jira.enabled && selectedView == "jira"
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
                if showsJira {
                    JiraIssuesView(model: jiraIssuesViewModel)
                } else {
                    content
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }

                HStack(spacing: 0) {
                    if configViewModel.jira.enabled {
                        workViewPicker
                            .fixedSize()
                            .padding(.leading)
                    }

                    if showsJira {
                        Spacer(minLength: 8)
                        RefreshStatusView(lastUpdated: jiraIssuesViewModel.lastUpdated, isRefreshing: jiraIssuesViewModel.isRefreshing) {
                            Task { await jiraIssuesViewModel.refresh() }
                        }
                        .padding(.horizontal)
                    } else {
                        StatusBarView(pullRequestsViewModel: pullRequestsViewModel)
                    }
                }
                .padding(.vertical, 4)
                .background(.background.opacity(0.7))
            #else
                if configViewModel.jira.enabled {
                    workViewPicker
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                }

                if showsJira {
                    JiraIssuesView(model: jiraIssuesViewModel)
                } else {
                    PullRequestsList(pullRequestsViewModel: pullRequestsViewModel) {
                        if let lastUpdated = pullRequestsViewModel.lastUpdated {
                            Text("Last updated at \(lastUpdated.formatted(date: .omitted, time: .shortened))")
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            #endif
        }
        .onAppear { validateSelection() }
        .onChange(of: configViewModel.jira.enabled) { _, _ in validateSelection() }
        .onChange(of: selectedView) { _, _ in validateSelection() }
    }

    private var workViewPicker: some View {
        #if os(macOS)
            HStack(spacing: 0) {
                WorkViewTab(title: "Pull Requests", value: "pull-requests", selection: $selectedView)
                Divider()
                WorkViewTab(title: "Jira", value: "jira", selection: $selectedView)
            }
            .fixedSize()
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(.secondary.opacity(0.45), lineWidth: 1)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("View")
        #else
            Picker("View", selection: $selectedView) {
                Text("Pull Requests").tag("pull-requests")
                Text("Jira").tag("jira")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        #endif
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

        private struct WorkViewTab: View {
            let title: LocalizedStringKey
            let value: String
            @Binding var selection: String
            @State private var isHovered = false

            private var isSelected: Bool {
                selection == value
            }

            var body: some View {
                Button {
                    selection = value
                } label: {
                    Text(title)
                        .foregroundStyle(isSelected ? Color(nsColor: .textBackgroundColor) : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(isSelected ? Color.secondary : isHovered ? Color.primary.opacity(0.06) : .clear)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isHovered = $0 }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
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
