#if os(macOS)
    import AppKit
    import SwiftUI

    struct PullRequestLaunchProgressView: View {
        let pullRequest: PullRequest
        let title: String
        let progress: LocalActionProgress

        var body: some View {
            VStack(alignment: .leading, spacing: 16) {
                Text(title)
                    .font(.title2.weight(.semibold))
                Text("\(pullRequest.repository.name) #\(pullRequest.number): \(pullRequest.title)")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(3)
                Spacer(minLength: 0)
                LocalActionProgressView(progress: progress)
            }
            .padding(24)
            .frame(minWidth: 480, minHeight: 180, alignment: .leading)
        }
    }

    private struct PullRequestLaunchContent: View {
        let pullRequest: PullRequest
        let title: String
        @ObservedObject var localActions: LocalActionsController

        var body: some View {
            PullRequestLaunchProgressView(
                pullRequest: pullRequest, title: title,
                progress: localActions.pullRequestProgress[pullRequest.url] ?? .preparing
            )
        }
    }

    /// Direct launches outlive the transient popover, including native picker and warning dialogs.
    /// Like the Jira launch dialog, this window stays open and cannot be dismissed during handoff.
    @MainActor
    final class PullRequestLaunchDialog: NSWindowController {
        private static var openWindows: [URL: PullRequestLaunchDialog] = [:]

        static func present(
            _ destination: LocalActionsController.Destination,
            for pullRequest: PullRequest,
            localActions: LocalActionsController,
            modifierPressed: Bool,
            actionCompleted: @escaping (Bool) -> Void
        ) {
            if let existing = openWindows[pullRequest.url] {
                existing.window?.makeKeyAndOrderFront(nil)
                return
            }
            guard !localActions.isPreparing(pullRequest) else { return }
            let title: String = switch destination {
            case .editor: localActions.editorActionTitle
            case .agent: String(localized: "Local agent")
            }
            let dialog = PullRequestLaunchDialog(pullRequest: pullRequest, title: title, localActions: localActions)
            openWindows[pullRequest.url] = dialog
            dialog.showWindow(nil)
            dialog.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            Task {
                defer {
                    dialog.close()
                    openWindows.removeValue(forKey: pullRequest.url)
                }
                if await localActions.launch(destination, for: pullRequest) {
                    actionCompleted(modifierPressed)
                }
            }
        }

        private init(pullRequest: PullRequest, title: String, localActions: LocalActionsController) {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 560, height: 220),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.title = String(localized: "Local actions")
            window.isReleasedWhenClosed = false
            super.init(window: window)
            let content = NSHostingController(rootView: PullRequestLaunchContent(
                pullRequest: pullRequest, title: title, localActions: localActions
            ))
            content.sizingOptions = []
            window.contentViewController = content
            window.setContentSize(NSSize(width: 560, height: 220))
            window.center()
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            nil
        }
    }
#endif
