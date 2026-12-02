import SwiftUI
#if os(macOS)
    import AppKit
#endif

/// Jira supplies palette names, not theme-specific RGB values.
private let jiraStatusColors: [JiraIssue.StatusColor: Color] = [
    .neutral: .secondary,
    .blueGray: .blue.mix(with: .gray, by: 0.6),
    .blue: .blue,
    .green: .green,
    .yellow: .yellow,
    .brown: .brown,
    .red: .red,
]

struct JiraIssuesView: View {
    @ObservedObject var model: JiraIssuesViewModel
    @EnvironmentObject private var configViewModel: ConfigViewModel
    @Environment(\.externalActionsAllowed) private var externalActionsAllowed
    #if os(macOS)
        @Environment(\.localActionsController) private var localActions
    #else
        @State private var showSettings = false
    #endif

    var body: some View {
        #if os(macOS)
            VStack(spacing: 0) {
                if model.issues.isEmpty {
                    emptyContent.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if model.error != nil {
                                errorMessage.padding()
                            }
                            ForEach(model.issues) { issue in
                                row(issue).padding(.horizontal).padding(.vertical, 10)
                                Divider()
                            }
                        }
                    }
                }
            }
        #else
            NavigationStack {
                List {
                    if model.error != nil, !model.issues.isEmpty {
                        Section { errorMessage }
                    }
                    ForEach(model.issues) { issue in
                        row(issue)
                    }
                }
                .overlay {
                    if model.issues.isEmpty {
                        emptyContent
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    statusBar
                        .font(.footnote)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                        .background(.bar)
                }
                .navigationTitle("Jira")
                .toolbarTitleDisplayMode(.inlineLarge)
                .toolbar {
                    Button("Settings", systemImage: "gear") { showSettings = true }
                }
                .navigationDestination(isPresented: $showSettings) {
                    SettingsScreen(configViewModel: configViewModel)
                }
                .navigationDestination(for: Screen.self) { _ in
                    ExcludedUsersScreen(configViewModel: configViewModel)
                }
                .refreshable { await model.refresh() }
            }
        #endif
    }

    private func row(_ issue: JiraIssue) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(issue.key)
                    .font(.subheadline.monospaced().weight(.semibold))
                Spacer(minLength: 8)
                Text(issue.status)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(jiraStatusColors[issue.statusColor, default: .secondary].opacity(0.2), in: Capsule())
            }
            Link(destination: issue.url) {
                Text(issue.summary)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .disabled(!externalActionsAllowed)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                if let priority = issue.priority {
                    Label(priority, systemImage: "flag")
                }
                if let issueType = issue.issueType {
                    Label(issueType, systemImage: "square.stack")
                }
                Spacer(minLength: 0)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                if let updated = issue.updated {
                    TimeSensitiveText(getText: { String(localized: "Updated \(updated.formatRelative)") })
                        .foregroundStyle(.secondary)
                        .help(updated.formatted(date: .complete, time: .shortened))
                }
                Spacer(minLength: 0)
                #if os(macOS)
                    if let localActions {
                        JiraAgentButton(issue: issue, configuration: configViewModel.jira, controller: localActions)
                    }
                #endif
            }
            .font(.caption)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var emptyContent: some View {
        if model.error != nil {
            VStack(spacing: 8) {
                Image(systemName: "icloud.slash").font(.largeTitle)
                errorMessage
            }
            .padding()
        } else if model.isRefreshing {
            VStack(spacing: 8) {
                ProgressView()
                Text("Loading Jira tickets…").foregroundStyle(.secondary)
            }
        } else {
            ContentUnavailableView("No Jira tickets", systemImage: "ticket", description: Text("No tickets match your JQL query."))
        }
    }

    private var errorMessage: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Failed to fetch Jira tickets", systemImage: "exclamationmark.triangle")
            if let error = model.error {
                Text(error.localizedDescription).font(.caption)
            }
        }
        .foregroundStyle(.red)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var statusBar: some View {
        HStack {
            Spacer(minLength: 8)
            RefreshStatusView(lastUpdated: model.lastUpdated, isRefreshing: model.isRefreshing) {
                Task { await model.refresh() }
            }
        }
    }
}

#if os(macOS)
    private struct JiraAgentButton: View {
        let issue: JiraIssue
        let configuration: JiraConfiguration
        @ObservedObject var controller: LocalActionsController
        @Environment(\.externalActionsAllowed) private var externalActionsAllowed
        @Environment(\.externalActionCompleted) private var externalActionCompleted

        private var defaultAction: LocalAgentAction? {
            controller.jiraAgentActions.first { $0.kind == .implement }
        }

        var body: some View {
            HStack(spacing: 0) {
                if controller.isPreparingJira(issue) {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text("Preparing…").font(.caption)
                    }
                    .padding(.horizontal, 5)
                    .frame(height: 18)
                } else {
                    Button {
                        if let action = defaultAction {
                            launch(action)
                        }
                    } label: {
                        Label {
                            Text("Local agent")
                        } icon: {
                            Image("AgentRobot")
                                .renderingMode(.template)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 12, height: 12)
                        }
                        .padding(.horizontal, 5)
                        .frame(height: 18)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(defaultAction?.hasPrompt != true)
                    .help(defaultAction?.displayName ?? String(localized: "Local agent"))
                    .accessibilityLabel("Local agent")

                    Rectangle()
                        .fill(Color.primary.opacity(0.22))
                        .frame(width: 1, height: 18)

                    Menu {
                        ForEach(controller.jiraAgentActions) { action in
                            Button(action.displayName) { launch(action) }
                                .disabled(!action.hasPrompt)
                        }
                        Divider()
                        Button("Custom prompt…") {
                            LocalAgentPromptWindowController.present(
                                for: .jira(issue, configuration),
                                localActions: controller,
                                actionCompleted: externalActionCompleted
                            )
                        }
                    } label: {
                        Image(systemName: "chevron.down").frame(width: 13, height: 18)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("More Jira agent actions")
                    .help("More Jira agent actions")
                }
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Color.primary.opacity(0.22), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .fixedSize()
            .disabled(!externalActionsAllowed || controller.isPreparingJira(issue))
        }

        private func launch(_ action: LocalAgentAction) {
            let modifierPressed = NSEvent.modifierFlags.contains(.command)
            Task {
                if await controller.launchJira(issue, action: action, configuration: configuration) {
                    externalActionCompleted(modifierPressed)
                }
            }
        }
    }
#endif
