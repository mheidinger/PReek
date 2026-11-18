#if os(macOS)
    import SwiftUI

    @MainActor
    struct LocalActionsSettingsView: View {
        @ObservedObject private var localActions: LocalActionsController
        @ObservedObject private var cleanup: LocalActionsCleanup
        @Environment(\.externalActionsAllowed) private var externalActionsAllowed

        init(localActions: LocalActionsController, cleanup: LocalActionsCleanup) {
            self.localActions = localActions
            self.cleanup = cleanup
        }

        var body: some View {
            workspaceSettings
            agentSettings
            repositorySettings
        }

        private var workspaceSettings: some View {
            Section("Local actions") {
                TextField("Workspace root", text: $localActions.workspacePath)
                    .help("Managed PR worktrees and action state are stored below this folder. Existing checkouts stay in place. An absolute path or ~/ is supported.")
                editorPicker
                Text("Installed supported editors are detected automatically and opened directly; no editor CLI installation is needed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Requires Git and a configured GitHub account. Agent actions also require Ghostty 1.3 or newer and OMP. PReek prefers the mapped checkout when it is verified to be on the PR's head branch; otherwise it prepares a shared PR worktree.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Automatically clean up worktrees", isOn: Binding(
                    get: { cleanup.enabled },
                    set: { cleanup.setEnabled($0) }
                ))
                Text("Removes unchanged managed worktrees after a PR has been closed, merged, or untracked for 24 hours. Existing checkouts are never automatically cleaned up. Checks after successful refreshes while PReek is running, including after enabling cleanup. Open editors and agents do not prevent cleanup; unsaved buffers are not protected.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .onAppear { localActions.refreshEditors() }
        }

        private var editorPicker: some View {
            Picker("Editor", selection: $localActions.selectedEditorID) {
                if localActions.selectedEditor == nil {
                    Text(localActions.selectedEditorID == nil ? String(localized: "No installed editors found") : String(localized: "Selected editor not installed"))
                        .tag(localActions.selectedEditorID)
                }
                ForEach(localActions.installedEditors) { editor in
                    Label {
                        Text(editor.name)
                    } icon: {
                        Image(nsImage: editor.icon)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 16, height: 16)
                    }
                    .tag(Optional(editor.id))
                }
            }
            .disabled(localActions.installedEditors.isEmpty)
        }

        @ViewBuilder
        private var agentSettings: some View {
            Section("Local agent") {
                TextField("OMP executable", text: $localActions.ompPath)
                    .help("The OMP executable path, normally /opt/homebrew/bin/omp, or a command on your login shell's PATH.")
            }
            Section("Pull request actions") {
                ForEach($localActions.agentActions) { $action in
                    LocalAgentActionSettingsRow(action: $action) {
                        localActions.removeAgentAction(id: action.id)
                    }
                }
                Button("Add action", systemImage: "plus") {
                    localActions.addAgentAction()
                }
                Text("Saved actions launch with one click from a pull request. Prompts are editable and saved automatically. All actions are instructed to preserve local changes and never push or post to GitHub.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("These actions are available only for pull requests and are separate from Jira ticket actions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Jira ticket actions") {
                ForEach($localActions.jiraAgentActions) { $action in
                    LocalAgentActionSettingsRow(action: $action) {
                        localActions.removeJiraAgentAction(id: action.id)
                    }
                }
                Button("Add action", systemImage: "plus") {
                    localActions.addJiraAgentAction()
                }
                Text("These actions are available only for Jira tickets and are separate from pull request actions. Prompts are editable and saved automatically. All actions are instructed to preserve local changes and never push, publish comments, or transition Jira tickets.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        private var repositorySettings: some View {
            Section("Local action repositories") {
                if localActions.repositoryMappings.isEmpty {
                    Text("Choose an existing local clone the first time you launch an action for each repository. PReek never clones automatically.")
                        .foregroundStyle(.secondary)
                }
                ForEach(localActions.repositoryMappings.sorted(by: { $0.id < $1.id })) { mapping in
                    repositoryRow(mapping)
                }
                Text("Mappings are separate for each GitHub host and owner/repository. Forgetting a mapping does not delete its clone or any worktree. Existing PR-branch checkouts update by fast-forward only and are never force-updated or automatically cleaned up. If an update is unsafe, choose Open Unchanged or Cancel. Only managed worktrees offer Force Update, which deletes all uncommitted workspace data, including ignored files and submodule data; the committed HEAD is backed up.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        private func repositoryRow(_ mapping: LocalRepositoryMapping) -> some View {
            VStack(alignment: .leading, spacing: 6) {
                Text(mapping.id)
                    .font(.headline)
                Text(mapping.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                HStack {
                    Button("Change folder…") {
                        localActions.changeRepositoryMapping(id: mapping.id)
                    }
                    .disabled(!externalActionsAllowed)
                    Button("Forget mapping", role: .destructive) {
                        localActions.removeRepositoryMapping(id: mapping.id)
                    }
                }
            }
        }
    }

    private struct LocalAgentActionSettingsRow: View {
        @Binding var action: LocalAgentAction
        var delete: () -> Void
        @State private var isPromptExpanded = false

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                TextField("Action name", text: $action.name, prompt: Text("Untitled action"))
                    .labelsHidden()
                    .font(.headline)
                    .accessibilityLabel("Action name")

                DisclosureGroup(isExpanded: $isPromptExpanded) {
                    TextEditor(text: $action.prompt)
                        .font(.system(.body, design: .monospaced))
                        .frame(height: 160)
                        .border(.secondary.opacity(0.3))
                        .accessibilityLabel("Prompt text for \(action.displayName)")
                    if action.kind == .custom {
                        Button("Delete action", role: .destructive, action: delete)
                    }
                } label: {
                    Text("Prompt")
                        .accessibilityLabel("Prompt for \(action.displayName)")
                }
                .disclosureGroupStyle(FullWidthDisclosureGroupStyle())
            }
            .padding(.vertical, 4)
        }
    }
#endif
