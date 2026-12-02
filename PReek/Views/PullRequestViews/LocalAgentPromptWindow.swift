#if os(macOS)
    import AppKit
    import SwiftUI

    @MainActor
    enum LocalAgentPromptTarget {
        case pullRequest(PullRequest)
        case jira(JiraIssue, JiraConfiguration)

        var identifier: String {
            switch self {
            case let .pullRequest(request): "\(request.repository.name) #\(request.number)"
            case let .jira(issue, _): issue.key
            }
        }

        var summary: Text {
            switch self {
            case let .pullRequest(request): Text("\(request.repository.name) #\(request.number): \(request.title)")
            case let .jira(issue, _): Text("\(issue.key): \(issue.summary)")
            }
        }

        var safetyMessage: Text {
            switch self {
            case .pullRequest:
                Text("Runs locally in Ghostty. Local changes are preserved unless you explicitly confirm Force Update. The agent is instructed not to push or post to GitHub.")
            case .jira:
                Text("Runs locally in Ghostty. Local changes are preserved. The agent is instructed not to push, publish comments, or transition Jira tickets.")
            }
        }

        func progress(using controller: LocalActionsController) -> LocalActionProgress? {
            switch self {
            case let .pullRequest(request): controller.pullRequestProgress[request.url]
            case let .jira(issue, _): controller.isPreparingJira(issue) ? .preparing : nil
            }
        }

        func isPreparing(using controller: LocalActionsController) -> Bool {
            progress(using: controller) != nil
        }

        func launch(_ action: LocalAgentAction, using controller: LocalActionsController) async -> Bool {
            switch self {
            case let .pullRequest(request): await controller.launch(.agent(action), for: request)
            case let .jira(issue, configuration): await controller.launchJira(issue, action: action, configuration: configuration)
            }
        }

        func save(_ action: LocalAgentAction, using controller: LocalActionsController) {
            switch self {
            case .pullRequest: controller.agentActions.append(action)
            case .jira: controller.jiraAgentActions.append(action)
            }
        }
    }

    /// A separate window remains usable when the MenuBarExtra popover dismisses.
    @MainActor
    final class LocalAgentPromptWindowController: NSWindowController, NSWindowDelegate {
        private static var openWindows: [UUID: LocalAgentPromptWindowController] = [:]
        private let windowID = UUID()
        private var launchTask: Task<Void, Never>?
        private let localActions: LocalActionsController

        static func present(for target: LocalAgentPromptTarget, localActions: LocalActionsController, actionCompleted: @escaping (Bool) -> Void) {
            let controller = LocalAgentPromptWindowController(target: target, localActions: localActions, actionCompleted: actionCompleted)
            openWindows[controller.windowID] = controller
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }

        private init(target: LocalAgentPromptTarget, localActions: LocalActionsController, actionCompleted: @escaping (Bool) -> Void) {
            self.localActions = localActions
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 650, height: 490),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            window.title = String(localized: "Local agent for \(target.identifier)")
            window.minSize = NSSize(width: 520, height: 400)
            window.isReleasedWhenClosed = false
            super.init(window: window)
            window.delegate = self
            let content = NSHostingView(rootView: LocalAgentPromptEditor(target: target, localActions: localActions, launch: { [weak self] action, save, modifierPressed in
                self?.launch(action, for: target, save: save, modifierPressed: modifierPressed, actionCompleted: actionCompleted)
            }, close: { [weak self] in
                self?.close()
            }))
            content.sizingOptions = []
            window.contentView = content
            window.setContentSize(NSSize(width: 650, height: 490))
            window.center()
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            return nil
        }

        func windowWillClose(_: Foundation.Notification) {
            launchTask?.cancel()
            Self.openWindows.removeValue(forKey: windowID)
        }

        private func launch(
            _ action: LocalAgentAction,
            for target: LocalAgentPromptTarget,
            save: Bool,
            modifierPressed: Bool,
            actionCompleted: @escaping (Bool) -> Void
        ) {
            guard launchTask == nil else { return }
            let localActions = localActions
            // The window owns preparation; either Cancel or the title-bar close cancels it.
            launchTask = Task { [weak self] in
                defer { self?.launchTask = nil }
                guard await target.launch(action, using: localActions),
                      !Task.isCancelled else { return }
                if save {
                    target.save(action, using: localActions)
                }
                actionCompleted(modifierPressed)
                self?.close()
            }
        }
    }

    @MainActor
    struct LocalAgentPromptEditor: View {
        let target: LocalAgentPromptTarget
        @ObservedObject var localActions: LocalActionsController
        let launch: (LocalAgentAction, Bool, Bool) -> Void
        let close: () -> Void

        @State private var prompt = ""
        @State private var saveAction = false
        @State private var name = ""

        private var canLaunch: Bool {
            !target.isPreparing(using: localActions)
                && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (!saveAction || !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                Text("Custom prompt")
                    .font(.title2)
                target.summary
                    .lineLimit(2)
                    .foregroundStyle(.secondary)
                TextEditor(text: $prompt)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 180)
                    .border(.secondary.opacity(0.3))
                    .accessibilityLabel("Agent prompt")
                Toggle("Save as a reusable action", isOn: $saveAction)
                if saveAction {
                    TextField("Action name", text: $name)
                        .textFieldStyle(.roundedBorder)
                }
                target.safetyMessage
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    if let progress = target.progress(using: localActions) {
                        LocalActionProgressView(progress: progress)
                    }
                    Spacer()
                    Button("Cancel", action: close)
                        .keyboardShortcut(.cancelAction)
                    Button("Open in Ghostty", action: requestLaunch)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canLaunch)
                }
            }
            .padding(20)
            .frame(width: 650, height: 490)
        }

        private func requestLaunch() {
            let shouldSave = saveAction
            let action = LocalAgentAction(
                name: shouldSave ? name.trimmingCharacters(in: .whitespacesAndNewlines) : String(localized: "Custom prompt"),
                prompt: prompt,
                kind: .custom
            )
            let modifierPressed = NSEvent.modifierFlags.contains(.command)
            launch(action, shouldSave, modifierPressed)
        }
    }
#endif
