#if os(macOS)
    import AppKit
    import Combine
    import SwiftUI

    @MainActor
    final class JiraLaunchDialogModel: ObservableObject {
        enum Phase {
            case choosing, preparing, starting
        }

        let issueKey: String
        @Published var repositories: [URL]
        @Published var selectedRepository: URL?
        @Published var branch: String
        @Published private(set) var phase: Phase = .choosing

        init(issueKey: String, repositories: [URL], branch: String) {
            self.issueKey = issueKey
            self.repositories = repositories
            selectedRepository = repositories.first
            self.branch = branch
        }

        var isBusy: Bool {
            phase != .choosing
        }

        var canSubmit: Bool {
            !isBusy && selectedRepository != nil && !branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        func submit() -> JiraWorkspaceCoordinator.Selection? {
            guard canSubmit, let clone = selectedRepository else { return nil }
            phase = .preparing
            return JiraWorkspaceCoordinator.Selection(clone: clone, branch: branch)
        }

        func startingAgent() {
            phase = .starting
        }
    }

    struct JiraLaunchDialogView: View {
        @ObservedObject var model: JiraLaunchDialogModel
        let start: () -> Void
        let browse: () -> Void
        let cancel: () -> Void

        var body: some View {
            VStack(alignment: .leading, spacing: 16) {
                Text("Local agent for \(model.issueKey)")
                    .font(.title2.weight(.semibold))
                Text("New ticket work starts from the default branch of your local default branch’s tracking remote. Your current checkout is never switched or reset.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Picker("Repository", selection: $model.selectedRepository) {
                            if model.repositories.isEmpty {
                                Text("Choose an existing local clone").tag(nil as URL?)
                            }
                            ForEach(model.repositories, id: \.self) { repository in
                                Text(repository.path).tag(Optional(repository))
                            }
                        }
                        Button("Browse…", action: browse)
                    }
                    HStack {
                        Text("New branch")
                        TextField("New branch", text: $model.branch)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(Text("New branch"))
                    }
                    Text("Only used for a new workspace. Existing ticket work keeps its branch.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .disabled(model.isBusy)

                Spacer(minLength: 0)
                HStack {
                    if model.isBusy {
                        LocalActionProgressView(progress: model.phase == .starting ? .startingAgent : .preparing)
                    }
                    Spacer()
                    Button("Cancel", action: cancel)
                        .keyboardShortcut(.cancelAction)
                        .disabled(model.isBusy)
                    Button("Start Agent", action: start)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.canSubmit)
                }
            }
            .padding(24)
            .frame(minWidth: 560, minHeight: 320)
        }
    }

    /// The selection continuation completes on submission, but the window lives through handoff.
    @MainActor
    final class JiraLaunchDialog: NSWindowController, NSWindowDelegate {
        private let model: JiraLaunchDialogModel
        private var selection: CheckedContinuation<JiraWorkspaceCoordinator.Selection?, Never>?

        init(issueKey: String) {
            model = JiraLaunchDialogModel(issueKey: issueKey, repositories: [], branch: issueKey.lowercased())
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 620, height: 360),
                styleMask: [.titled, .closable], backing: .buffered, defer: false
            )
            window.title = String(localized: "Choose a repository for this Jira ticket")
            window.isReleasedWhenClosed = false
            super.init(window: window)
            window.delegate = self
            let content = NSHostingController(rootView: JiraLaunchDialogView(
                model: model,
                start: { [weak self] in self?.submit() },
                browse: { [weak self] in self?.browse() },
                cancel: { [weak self] in self?.cancelSelection() }
            ))
            content.sizingOptions = []
            window.contentViewController = content
            window.setContentSize(NSSize(width: 620, height: 360))
            window.center()
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            nil
        }

        func chooseRepository(recent: [URL], branch: String) async -> JiraWorkspaceCoordinator.Selection? {
            model.repositories = recent
            model.selectedRepository = recent.first
            model.branch = branch
            return await withTaskCancellationHandler {
                guard !Task.isCancelled else { return nil }
                return await withCheckedContinuation { continuation in
                    selection = continuation
                    showWindow(nil)
                    window?.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.cancelSelection() }
            }
        }

        func startingAgent() async {
            model.startingAgent()
            // Allow the hosting view to paint the handoff state before AppleScript runs.
            await Task.yield()
        }

        func windowShouldClose(_: NSWindow) -> Bool {
            guard !model.isBusy else { return false }
            cancelSelection()
            return true
        }

        private func submit() {
            guard let choice = model.submit() else { return }
            window?.standardWindowButton(.closeButton)?.isEnabled = false
            let continuation = selection
            selection = nil
            continuation?.resume(returning: choice)
        }

        private func cancelSelection() {
            let continuation = selection
            selection = nil
            continuation?.resume(returning: nil)
            close()
        }

        private func browse() {
            guard !model.isBusy, let window else { return }
            let panel = NSOpenPanel()
            panel.title = String(localized: "Choose an existing local clone")
            panel.message = String(localized: "Select the repository for this Jira ticket. PReek never clones repositories automatically.")
            panel.prompt = String(localized: "Use Clone")
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = false
            panel.directoryURL = model.selectedRepository ?? FileManager.default.homeDirectoryForCurrentUser
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK, let self, let url = panel.url else { return }
                if !model.repositories.contains(url) {
                    model.repositories.append(url)
                }
                model.selectedRepository = url
            }
        }
    }
#endif
