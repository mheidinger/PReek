#if os(macOS)
    import Foundation
    import SwiftUI

    @MainActor
    struct WorkspaceManagementView: View {
        @ObservedObject var cleanup: LocalActionsCleanup
        @ObservedObject var localActions: LocalActionsController
        @Environment(\.externalActionsAllowed) private var externalActionsAllowed
        @State private var pendingRemoval: RemovalTarget?
        @State private var removingID: String?
        @State private var openingID: String?
        @State private var operationError: String?

        private struct RemovalTarget {
            let id: String
            let workspace: String
            let force: Bool
        }

        private var busy: Bool {
            cleanup.refreshing || removingID != nil || openingID != nil
        }

        var body: some View {
            Section("Workspace settings") {
                TextField("Workspace root", text: $localActions.workspacePath)
                    .help("Managed PR worktrees and action state are stored below this folder. Existing checkouts stay in place. An absolute path or ~/ is supported.")
                Toggle("Automatically clean up worktrees", isOn: Binding(
                    get: { cleanup.enabled },
                    set: { enabled in
                        guard externalActionsAllowed else { return }
                        cleanup.setEnabled(enabled)
                        if enabled {
                            Task { await cleanup.clean() }
                        }
                    }
                ))
                .disabled(!externalActionsAllowed)
                Text("Checks registered workspaces at startup, after wake, and periodically while PReek is running, independently of PR notifications and Jira filters. Automatic cleanup requires every linked pull request to be closed or merged and every linked Jira issue to be in the Done category for 24 hours. Tracked changes, non-ignored untracked files, active processes, unsafe Git state, and unavailable status checks prevent automatic cleanup. Ignored files, including node_modules, are discarded during cleanup. Missing notifications or filtered-out issues never make a workspace eligible. Existing checkouts are never automatically removed. Missing worktrees are hidden from this list; saved associations and branches are retained. Hover over process blockers to see owning applications, process names, PIDs, and working directories.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Workspace management") {
                HStack {
                    Button("Refresh workspaces", systemImage: "arrow.clockwise") {
                        guard externalActionsAllowed, !busy else { return }
                        operationError = nil
                        Task { await cleanup.refresh() }
                    }
                    .disabled(!externalActionsAllowed || busy)
                    if busy {
                        ProgressView().controlSize(.small)
                        Text(removingID != nil ? String(localized: "Removing workspace…") : openingID != nil ? String(localized: "Opening editor…") : String(localized: "Checking workspaces…"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let error = cleanup.error {
                    errorMessage(error)
                }
                if let operationError, operationError != cleanup.error {
                    errorMessage(operationError)
                }
                if cleanup.summaries.isEmpty, !cleanup.refreshing {
                    Text("No managed workspaces to display.")
                        .foregroundStyle(.secondary)
                }
                ForEach(cleanup.summaries, id: \.id) { summary in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(verbatim: URL(fileURLWithPath: summary.workspace).lastPathComponent)
                                .font(.headline)
                            Spacer()
                            if let size = summary.sizeBytes {
                                Text(verbatim: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("Size unavailable")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(verbatim: summary.workspace)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        ForEach(summary.associations, id: \.self) { url in
                            Link(destination: url) {
                                let id = url.pathComponents.dropLast().last == "pull" ? "#\(url.lastPathComponent)" : url.lastPathComponent
                                let title = summary.associationTitles[url]?.trimmingCharacters(in: .whitespacesAndNewlines)
                                Text(verbatim: title.flatMap { $0.isEmpty ? nil : "\(id) — \($0)" } ?? id)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                            .font(.caption)
                            .help(url.absoluteString)
                            .disabled(!externalActionsAllowed || busy)
                        }
                        Text(verbatim: summary.status)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(Text(verbatim: summary.statusDetails ?? summary.status))
                        HStack {
                            Button(localActions.editorActionTitle, systemImage: "square.and.pencil") {
                                openInEditor(id: summary.id, workspace: summary.workspace)
                            }
                            .disabled(!externalActionsAllowed || busy || localActions.selectedEditor == nil)
                            if summary.canRemove {
                                Button("Remove…", role: .destructive) {
                                    guard externalActionsAllowed, !busy else { return }
                                    pendingRemoval = RemovalTarget(id: summary.id, workspace: summary.workspace, force: false)
                                }
                                .disabled(!externalActionsAllowed || busy)
                            } else if summary.canForceRemove {
                                Button("Force remove…", role: .destructive) {
                                    guard externalActionsAllowed, !busy else { return }
                                    pendingRemoval = RemovalTarget(id: summary.id, workspace: summary.workspace, force: true)
                                }
                                .disabled(!externalActionsAllowed || busy)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .task {
                guard externalActionsAllowed else { return }
                await cleanup.refresh()
            }
            .alert(pendingRemoval?.force == true ? String(localized: "Force remove workspace?") : String(localized: "Permanently remove workspace?"), isPresented: Binding(
                get: { pendingRemoval != nil },
                set: {
                    if !$0 {
                        pendingRemoval = nil
                    }
                }
            ), presenting: pendingRemoval) { target in
                Button(target.force ? String(localized: "Force remove workspace") : String(localized: "Remove workspace"), role: .destructive) {
                    remove(target)
                }
                .disabled(!externalActionsAllowed || busy)
                Button("Cancel", role: .cancel) {}
            } message: { target in
                if target.force {
                    Text("ALL files in this workspace, including ignored files and uncommitted edits, will be permanently deleted:\n\n\(target.workspace)\n\nProcesses may still be running and using this checkout. Save and close editor buffers first; unsaved buffers cannot be detected. The Git branch is retained. Git locks, unsafe metadata, and active PReek handoffs still block removal.")
                } else {
                    Text("ALL files in this workspace, including ignored files and uncommitted edits, will be permanently deleted:\n\n\(target.workspace)\n\nThe Git branch is retained. Save and close editor buffers first; unsaved buffers cannot be detected. Processes using this checkout, Git locks, unsafe metadata, or an active workspace still block removal.")
                }
            }
        }

        private func errorMessage(_ message: String) -> some View {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }

        private func openInEditor(id: String, workspace: String) {
            guard externalActionsAllowed, !busy, localActions.selectedEditor != nil else { return }
            openingID = id
            Task {
                defer { openingID = nil }
                _ = await localActions.openWorkspaceInEditor(URL(fileURLWithPath: workspace))
            }
        }

        private func remove(_ target: RemovalTarget) {
            guard externalActionsAllowed, !busy,
                  cleanup.summaries.contains(where: { $0.id == target.id && (target.force ? $0.canForceRemove : $0.canRemove) })
            else { return }
            operationError = nil
            removingID = target.id
            Task {
                defer { removingID = nil }
                do {
                    try await cleanup.removeWorkspace(id: target.id, force: target.force)
                } catch {
                    operationError = error.localizedDescription
                }
            }
        }
    }
#endif
