#if os(macOS)
    import Foundation
    import Testing

    @MainActor
    struct LocalActionsCleanupRegistryTests {
        @MainActor
        private final class Checks {
            var completed = true
            var unknown = false
            var dependencies: LocalActionsCleanup.Dependencies {
                .init(jiraRecords: { [] }, withJiraRemoval: { _, _ in
                    Issue.record("PR-only cleanup must not invoke Jira removal.")
                    throw LocalActionError(message: "Unexpected Jira removal")
                }, pullRequestState: { _ in
                    if self.unknown {
                        throw LocalActionError(message: "offline")
                    }
                    return (self.completed, nil, nil)
                }, jiraState: { _ in
                    Issue.record("PR-only cleanup must not check Jira.")
                    return (false, nil)
                }, workspaceProcesses: { _ in [] })
            }
        }

        private func clocks(_ directory: URL) throws -> [String: [String: Any]] {
            try #require(JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("workspace-cleanup-state.json"))) as? [String: [String: Any]])
        }

        private func request(_ status: PullRequest.Status = .open) -> PullRequest {
            PullRequest(id: "pr", repository: Repository(name: "owner/repo", url: URL(string: "https://github.com/owner/repo")!), author: User.preview(login: "author"), title: "PR", number: 7, status: status, lastUpdated: Date(), events: [], url: URL(string: "https://github.com/owner/repo/pull/7")!, additions: 0, deletions: 0, approvalFrom: [], changesRequestedFrom: [])
        }

        private func read(_ cleanup: LocalActionsCleanup) throws -> LocalWorkspaceRegistry.Snapshot {
            try cleanup.registry.read()
        }

        private func temporaryDirectory() throws -> URL {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return try LocalWorkspaceSafety.physicalURL(directory)
        }

        private func workspace(root: URL, clone: URL) throws -> LocalWorkspaceService.PreparedWorkspace {
            let prepared = try LocalWorkspaceService.PreparedWorkspace(
                layout: LocalWorkspaceSafety.Layout(
                    root: root,
                    identity: LocalWorkspaceService.identity(for: request().url)
                ),
                clone: clone, headSHA: String(repeating: "a", count: 40), baseSHA: String(repeating: "b", count: 40)
            )
            try FileManager.default.createDirectory(at: prepared.url, withIntermediateDirectories: true)
            return prepared
        }

        @Test func directTerminalChecksPersistGraceAndReopeningResetsIt() async throws {
            let directory = try temporaryDirectory()
            let suite = "LocalActionsCleanupRegistryTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defer { try? FileManager.default.removeItem(at: directory) }
            let checks = Checks()
            let cleanup = LocalActionsCleanup(registry: LocalWorkspaceRegistry(directory: directory), defaults: defaults, dependencies: checks.dependencies)
            try cleanup.register(pullRequest: request(), workspace: workspace(root: directory.appendingPathComponent("worktrees"), clone: directory.appendingPathComponent("clone")))
            let path = try #require(read(cleanup).workspaces.first?.workspace)
            let first = Date(timeIntervalSince1970: 100_000)
            await cleanup.refresh(now: first)
            await cleanup.refresh(now: first.addingTimeInterval(100))
            #expect(try clocks(directory)[path]?["eligibleSince"] as? Double == first.timeIntervalSince1970)
            checks.unknown = true
            await cleanup.refresh(now: first.addingTimeInterval(200))
            #expect(try clocks(directory)[path]?["eligibleSince"] as? Double == first.timeIntervalSince1970)
            checks.unknown = false
            checks.completed = false
            await cleanup.refresh(now: first.addingTimeInterval(300))
            #expect(try clocks(directory)[path]?["eligibleSince"] == nil)
            checks.completed = true
            await cleanup.refresh(now: first.addingTimeInterval(400))
            #expect(try clocks(directory)[path]?["eligibleSince"] as? Double == first.addingTimeInterval(400).timeIntervalSince1970)
        }

        @Test func rootChangesKeepOldWorkspacesAndPersistEligibility() async throws {
            let directory = try temporaryDirectory()
            let suite = "LocalActionsCleanupRegistryTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defer { try? FileManager.default.removeItem(at: directory) }
            let checks = Checks()
            let cleanup = LocalActionsCleanup(registry: LocalWorkspaceRegistry(directory: directory), defaults: defaults, dependencies: checks.dependencies)
            let old = directory.appendingPathComponent("old")
            let new = directory.appendingPathComponent("new")
            let clone = directory.appendingPathComponent("clone")
            try cleanup.register(pullRequest: request(), workspace: workspace(root: old, clone: clone))
            try cleanup.register(pullRequest: request(), workspace: workspace(root: new, clone: clone))
            let now = Date(timeIntervalSince1970: 200_000)
            await cleanup.refresh(now: now)
            cleanup.setEnabled(true)
            let reloaded = LocalActionsCleanup(registry: LocalWorkspaceRegistry(directory: directory), defaults: defaults, dependencies: checks.dependencies)
            let entries = try read(reloaded).workspaces
            #expect(reloaded.enabled)
            #expect(Set(entries.map(\.workspace)) == Set([old, new].map { $0.appendingPathComponent("github.com/owner/repo/untitled--pr-7").path }))
            #expect(try clocks(directory).values.allSatisfy { $0["eligibleSince"] as? Double == now.timeIntervalSince1970 })
        }

        @Test func existingCheckoutsAreNeverRegisteredOrAllowedToReplaceManagedEntries() throws {
            let directory = try temporaryDirectory()
            let suite = "LocalActionsCleanupRegistryTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defer { try? FileManager.default.removeItem(at: directory) }
            let cleanup = LocalActionsCleanup(registry: LocalWorkspaceRegistry(directory: directory), defaults: defaults, dependencies: Checks().dependencies)
            let managed = try workspace(
                root: directory.appendingPathComponent("worktrees"),
                clone: directory.appendingPathComponent("clone")
            )
            let existing = LocalWorkspaceService.PreparedWorkspace(
                checkout: managed.url, state: directory.appendingPathComponent(".preek-existing/pr"),
                headSHA: String(repeating: "c", count: 40), baseSHA: String(repeating: "d", count: 40)
            )

            try cleanup.register(pullRequest: request(.closed), workspace: existing)
            #expect(cleanup.registry.workspaces.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: cleanup.registry.url.path))

            try cleanup.register(pullRequest: request(), workspace: managed)
            let entries = try read(cleanup).workspaces
            try cleanup.register(pullRequest: request(.closed), workspace: existing)
            #expect(cleanup.registry.workspaces == entries)
            #expect(try read(cleanup).workspaces == entries)
            #expect(entries.count == 1)
        }
    }
#endif
