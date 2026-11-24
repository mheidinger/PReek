#if os(macOS)
    import CryptoKit
    import Foundation
    import Testing

    @MainActor
    struct LocalActionsCleanupTests {
        @MainActor
        private final class Checks {
            var completed = true
            var unknown = false
            var unknownURLs: Set<URL> = []
            var removalCount = 0
            var activeURLs: Set<URL> = []
            var remoteHead: String?
            var jiraUnknown = false
            var inUse = false
            var application: LocalWorkspaceActivity.ApplicationInfo?
            var inspectionUnavailable = false
            var processChecks = 0
            var jira: [JiraWorkspaceCoordinator.Record] = []
            var jiraDone = true
            var onCheck: (() throws -> Void)?
            var dependencies: LocalActionsCleanup.Dependencies {
                .init(
                    jiraRecords: { self.jira },
                    withJiraRemoval: { record, operation in
                        guard !self.jira.isEmpty else {
                            Issue.record("PR-only cleanup must not invoke Jira removal.")
                            throw LocalActionError(message: "Unexpected Jira removal")
                        }
                        #expect(self.jira.contains(record))
                        try await operation()
                        self.removalCount += 1
                    },
                    pullRequestState: { url in
                        try self.onCheck?()
                        if self.unknown || self.unknownURLs.contains(url) {
                            throw LocalActionError(message: "offline")
                        }
                        return (self.completed && !self.activeURLs.contains(url), self.remoteHead, nil)
                    },
                    jiraState: { _ in
                        guard !self.jira.isEmpty else { Issue.record("PR-only cleanup must not check Jira."); return (false, nil) }
                        if self.jiraUnknown {
                            throw LocalActionError(message: "Jira is unavailable")
                        }
                        return (self.jiraDone, nil)
                    },
                    workspaceProcesses: { workspace in
                        self.processChecks += 1
                        if self.inspectionUnavailable {
                            throw LocalActionError(message: "Process inspection unavailable")
                        }
                        return self.inUse ? [.init(pid: 123, executable: "fixture-editor", directory: workspace.path, application: self.application)] : []
                    }
                )
            }
        }

        @MainActor
        private final class Fixture {
            let directory: URL
            let clone: URL
            let root: URL
            let support: URL
            let initial: String
            let now = Date(timeIntervalSince1970: 200_000)
            var cleanup: LocalActionsCleanup
            var number = 0
            let authority: String
            let suite = "LocalActionsCleanupTests.\(UUID().uuidString)"
            let defaults: UserDefaults
            let checks: Checks

            init(authority: String = "fixture.invalid") async throws {
                self.authority = authority
                let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                directory = try LocalWorkspaceSafety.physicalURL(scratch)
                clone = directory.appendingPathComponent("clone")
                root = directory.appendingPathComponent("worktrees with spaces ' \" and literal $(touch NEVER_EXECUTE)")
                support = directory.appendingPathComponent("support")
                defaults = UserDefaults(suiteName: suite)!
                let checks = Checks()
                self.checks = checks
                cleanup = LocalActionsCleanup(registry: LocalWorkspaceRegistry(directory: support), defaults: defaults, dependencies: checks.dependencies)
                _ = try await LocalCommand.checked("/usr/bin/git", ["init", "-b", "main", clone.path])
                _ = try await Self.git(clone, ["config", "user.name", "Fixture"])
                _ = try await Self.git(clone, ["config", "user.email", "fixture@example.invalid"])
                try Data("original\n".utf8).write(to: clone.appendingPathComponent("tracked.txt"))
                try Data("ignored/\n".utf8).write(to: clone.appendingPathComponent(".gitignore"))
                _ = try await Self.git(clone, ["add", "tracked.txt", ".gitignore"])
                _ = try await Self.git(clone, ["commit", "-m", "initial"])
                initial = try await Self.git(clone, ["rev-parse", "HEAD"])
                cleanup.setEnabled(true)
            }

            func remove() {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }

            static func git(_ directory: URL, _ arguments: [String]) async throws -> String {
                try await LocalCommand.checked("/usr/bin/git", arguments, directory: directory,
                                               environment: ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"])
                    .trimmingCharacters(in: .newlines)
            }

            func addWorkspace() async throws -> LocalWorkspaceRegistry.Workspace {
                number += 1
                let identity = try LocalWorkspaceService.identity(for: request().url)
                let layout = LocalWorkspaceSafety.Layout(root: root, identity: identity)
                let workspace = layout.workspace
                let state = layout.state
                try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: workspace.deletingLastPathComponent(), withIntermediateDirectories: true)
                _ = try await Self.git(clone, ["worktree", "add", "-b", "preek/" + identity.referenceSuffix, workspace.path, initial])
                try Data((initial + "\n").utf8).write(to: state.appendingPathComponent("prepared-sha"))
                try Data(layout.workspace.lastPathComponent.utf8).write(to: state.appendingPathComponent("workspace-name"))
                try cleanup.register(pullRequest: request(), workspace: LocalWorkspaceService.PreparedWorkspace(
                    layout: layout, clone: clone, headSHA: initial, baseSHA: initial
                ))
                await cleanup.refresh(now: now.addingTimeInterval(-86400))
                return try #require(configuration().workspaces.last)
            }

            /// Uses the production fetch/preparation path against a local bare remote.
            func prepareWorkspace(title: String = "Untitled") async throws -> LocalWorkspaceService.PreparedWorkspace {
                number += 1
                let remote = directory.appendingPathComponent("remote.git")
                _ = try await Self.git(directory, ["init", "--bare", remote.path])
                _ = try await Self.git(clone, ["push", remote.path, "\(initial):refs/heads/main", "\(initial):refs/pull/\(number)/head"])
                _ = try await Self.git(clone, ["remote", "add", "origin", "git@fixture.invalid:owner/repo.git"])
                let ssh = directory.appendingPathComponent("ssh-fixture")
                try Data("#!/bin/sh\nexec /usr/bin/git upload-pack '\(remote.path)'\n".utf8).write(to: ssh)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ssh.path)
                _ = try await Self.git(clone, ["config", "core.sshCommand", ssh.path])
                let metadata = LocalWorkspaceService.Metadata(headSHA: initial, baseSHA: initial, title: title)
                let prepared = try await LocalWorkspaceService.shared.prepare(
                    pullRequestURL: request().url, clone: clone, root: root
                ) { metadata }
                try cleanup.register(pullRequest: request(), workspace: prepared)
                await cleanup.refresh(now: now.addingTimeInterval(-86400))
                return prepared
            }

            func request() -> PullRequest {
                PullRequest(id: "pr-\(number)", repository: Repository(name: "owner/repo", url: URL(string: "https://\(authority)/owner/repo")!), author: User.preview(login: "author"), title: "PR", number: number, status: .open, lastUpdated: now, events: [], url: URL(string: "https://\(authority)/owner/repo/pull/\(number)")!, additions: 0, deletions: 0, approvalFrom: [], changesRequestedFrom: [])
            }

            func configuration() throws -> LocalWorkspaceRegistry.Snapshot {
                try cleanup.registry.read()
            }

            func rewrite(_ transform: (inout LocalWorkspaceRegistry.Snapshot) -> Void) throws {
                var next = try configuration()
                transform(&next)
                try cleanup.registry.save(next.workspaces)
                cleanup = LocalActionsCleanup(registry: LocalWorkspaceRegistry(directory: support), defaults: defaults, dependencies: checks.dependencies)
            }

            func setClock(_ since: TimeInterval?) throws {
                let file = support.appendingPathComponent("workspace-cleanup-state.json")
                var values = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: [String: Any]])
                for key in values.keys {
                    if let since {
                        values[key]?["eligibleSince"] = since
                    } else {
                        values[key]?.removeValue(forKey: "eligibleSince")
                    }
                }
                try JSONSerialization.data(withJSONObject: values).write(to: file, options: .atomic)
            }

            func attachJira(to entry: LocalWorkspaceRegistry.Workspace) async throws {
                let workspace = URL(fileURLWithPath: entry.workspace)
                let registration = try URL(fileURLWithPath: await Self.git(workspace, ["rev-parse", "--absolute-git-dir"]))
                try Data("Jira ownership\n".utf8).write(to: URL(fileURLWithPath: entry.state).appendingPathComponent("jira-owned"))
                try Data("Jira ownership\n".utf8).write(to: registration.appendingPathComponent("preek-jira-owned"))
                checks.jira = try [JiraWorkspaceCoordinator.Record(
                    workspace: entry.workspace, state: entry.state, clone: entry.clone,
                    common: clone.appendingPathComponent(".git").path, repository: "", remote: "",
                    branch: await Self.git(workspace, ["symbolic-ref", "HEAD"]), baseSHA: initial,
                    tickets: ["https://jira.invalid/browse/TASK-1"], pullRequest: request().url
                )]
            }

            func addJiraWorkspace() async throws -> JiraWorkspaceCoordinator.Record {
                let ticket = "https://jira.invalid/browse/TASK-1"
                let common = clone.appendingPathComponent(".git")
                let digest = SHA256.hash(data: Data((ticket + "\n" + common.path).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
                let state = root.appendingPathComponent(".preek-jira-state/\(digest)")
                let workspace = root.appendingPathComponent("jira/task-1-\(digest)")
                try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: workspace.deletingLastPathComponent(), withIntermediateDirectories: true)
                _ = try await Self.git(clone, ["worktree", "add", "-b", "jira-task", workspace.path, initial])
                let record = JiraWorkspaceCoordinator.Record(
                    workspace: workspace.path, state: state.path, clone: clone.path, common: common.path,
                    repository: "", remote: "", branch: "refs/heads/jira-task", baseSHA: initial,
                    tickets: [ticket], pullRequest: nil
                )
                checks.jira = [record]
                try Data("Jira ownership\n".utf8).write(to: state.appendingPathComponent("jira-owned"))
                let registration = try URL(fileURLWithPath: await Self.git(workspace, ["rev-parse", "--absolute-git-dir"]))
                try Data("Jira ownership\n".utf8).write(to: registration.appendingPathComponent("preek-jira-owned"))
                await cleanup.refresh(now: now.addingTimeInterval(-86400))
                return record
            }

            func expectWorkspaceDirectoriesExist(_ entry: LocalWorkspaceRegistry.Workspace) {
                #expect(FileManager.default.fileExists(atPath: entry.workspace))
                #expect(FileManager.default.fileExists(atPath: entry.state))
            }
        }

        @Test func cleanupRetainsFrozenNameForRecreation() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let first = try await fixture.prepareWorkspace(title: "Fix refunds")
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(!LocalWorkspaceSafety.exists(first.url))
            let metadata = LocalWorkspaceService.Metadata(headSHA: fixture.initial, baseSHA: fixture.initial, title: "Changed title")
            let recreated = try await LocalWorkspaceService.shared.prepare(
                pullRequestURL: fixture.request().url, clone: fixture.clone, root: fixture.root
            ) { metadata }
            #expect(recreated.url == first.url)
            #expect(recreated.url.lastPathComponent == "fix-refunds--pr-1")
            #expect(try await Fixture.git(recreated.url, ["rev-parse", "HEAD"]) == fixture.initial)
        }

        @Test(arguments: ["young", "fractionally-young", "future", "active", "disabled"])
        func preservesIneligibleWorkspaces(_ scenario: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            switch scenario {
            case "young": try fixture.setClock(fixture.now.timeIntervalSince1970 - 86000)
            case "fractionally-young": try fixture.setClock(fixture.now.timeIntervalSince1970 - 86399.75)
            case "future": try fixture.setClock(fixture.now.timeIntervalSince1970 + 86400)
            case "active": fixture.checks.completed = false
            default: fixture.cleanup.setEnabled(false)
            }
            #expect(await fixture.cleanup.clean(now: fixture.now).isEmpty)
            fixture.expectWorkspaceDirectoriesExist(entry)
        }

        @Test func removesAtBoundaryRetainsBranchAndReusesStableLock() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let workspace = URL(fileURLWithPath: entry.workspace)
            let state = URL(fileURLWithPath: entry.state)
            let branch = "refs/heads/preek/fixture.invalid/owner/repo/pr-1"
            let session = state.appendingPathComponent("sessions/\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
            for file in LocalAgentSession.File.allCases {
                try Data("generated context".utf8).write(to: session.appendingPathComponent(file.rawValue))
            }
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(!FileManager.default.fileExists(atPath: workspace.path))
            #expect(!FileManager.default.fileExists(atPath: state.appendingPathComponent("prepared-sha").path))
            #expect(!FileManager.default.fileExists(atPath: session.path))
            #expect(FileManager.default.fileExists(atPath: state.appendingPathExtension("operation-lock").path))
            #expect(try await Fixture.git(fixture.clone, ["rev-parse", branch]) == fixture.initial)
            #expect(await fixture.cleanup.clean(now: fixture.now).isEmpty)
            _ = try await Fixture.git(fixture.clone, ["worktree", "add", workspace.path, String(branch.dropFirst("refs/heads/".count))])
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
            try Data((fixture.initial + "\n").utf8).write(to: state.appendingPathComponent("prepared-sha"))
            _ = await fixture.cleanup.clean(now: fixture.now.addingTimeInterval(0.25))
            #expect(FileManager.default.fileExists(atPath: workspace.path))
            _ = await fixture.cleanup.clean(now: fixture.now.addingTimeInterval(86400.25))
            #expect(!FileManager.default.fileExists(atPath: workspace.path))
            #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("NEVER_EXECUTE").path))
        }

        @Test(arguments: ["fixture.invalid:8443", "fixture.invalid:443"])
        func removesWorkspaceWithExplicitHTTPSPort(_ authority: String) async throws {
            let fixture = try await Fixture(authority: authority)
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let identity = try LocalWorkspaceService.identity(for: fixture.request().url)
            #expect(URL(fileURLWithPath: entry.workspace).lastPathComponent == "untitled--pr-1")
            #expect(entry.state.hasSuffix("/\(identity.suffix)"))
            let messages = await fixture.cleanup.clean(now: fixture.now)
            #expect(messages.contains { $0.hasPrefix("Removed eligible workspace ") })
            #expect(!FileManager.default.fileExists(atPath: entry.workspace))
            let state = URL(fileURLWithPath: entry.state)
            #expect(!LocalWorkspaceSafety.exists(state.appendingPathComponent("prepared-sha")))
            #expect(try await Fixture.git(fixture.clone, ["rev-parse", "refs/heads/preek/" + identity.referenceSuffix]) == fixture.initial)
        }

        @Test(arguments: ["modified", "untracked", "staged", "local-commit", "assume-unchanged", "skip-worktree", "submodule", "foreign-branch", "detached", "git-locked"])
        func preservesGitDataAndOwnership(_ scenario: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let workspace = URL(fileURLWithPath: entry.workspace)
            let state = URL(fileURLWithPath: entry.state)
            let tracked = workspace.appendingPathComponent("tracked.txt")
            switch scenario {
            case "modified", "staged", "local-commit":
                try Data("local change\n".utf8).write(to: tracked)
                if scenario == "staged" {
                    _ = try await Fixture.git(workspace, ["add", "tracked.txt"])
                }
                if scenario == "local-commit" {
                    _ = try await Fixture.git(workspace, ["commit", "-am", "local-only"])
                }
            case "untracked": try Data("user data\n".utf8).write(to: workspace.appendingPathComponent("untracked.txt"))
            case "assume-unchanged", "skip-worktree":
                _ = try await Fixture.git(workspace, ["update-index", "--" + scenario, "tracked.txt"])
                try Data("hidden local data\n".utf8).write(to: tracked)
            case "submodule":
                _ = try await Fixture.git(workspace, ["update-index", "--add", "--cacheinfo", "160000,\(fixture.initial),module"])
                _ = try await Fixture.git(workspace, ["commit", "-m", "fixture submodule"])
                let head = try await Fixture.git(workspace, ["rev-parse", "HEAD"])
                try Data((head + "\n").utf8).write(to: state.appendingPathComponent("prepared-sha"))
            case "foreign-branch": _ = try await Fixture.git(workspace, ["branch", "-m", "user-owned-branch"])
            case "detached": _ = try await Fixture.git(workspace, ["checkout", "--detach"])
            default: _ = try await Fixture.git(fixture.clone, ["worktree", "lock", "--reason", "in use", workspace.path])
            }
            let head = try await Fixture.git(workspace, ["rev-parse", "HEAD"])
            let data = try Data(contentsOf: tracked)
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
            if ["foreign-branch", "detached", "git-locked"].contains(scenario) {
                #expect(fixture.cleanup.summaries.first?.canForceRemove == false)
                await #expect(throws: (any Error).self) { try await fixture.cleanup.removeWorkspace(id: entry.workspace, force: true) }
            }
            #expect(try Data(contentsOf: tracked) == data)
            #expect(try await Fixture.git(workspace, ["rev-parse", "HEAD"]) == head)
            if scenario == "untracked" {
                #expect(try String(contentsOf: workspace.appendingPathComponent("untracked.txt"), encoding: .utf8) == "user data\n")
            }
        }

        @Test(arguments: ["same-head", "remote-ahead", "local-only", "changed-remote", "dirty"])
        func cleanupRequiresCurrentRemoteProofForChangedHead(_ scenario: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let workspace = URL(fileURLWithPath: entry.workspace)
            _ = try await Fixture.git(workspace, ["commit", "--allow-empty", "-m", "worktree commit"])
            let head = try await Fixture.git(workspace, ["rev-parse", "HEAD"])
            let branch = try await Fixture.git(workspace, ["symbolic-ref", "HEAD"])
            switch scenario {
            case "remote-ahead":
                fixture.checks.remoteHead = try await Fixture.git(workspace, ["commit-tree", "HEAD^{tree}", "-p", head, "-m", "newer remote commit"])
            case "local-only":
                fixture.checks.remoteHead = fixture.initial
            default:
                fixture.checks.remoteHead = head
            }
            let dirtyFile = workspace.appendingPathComponent("untracked.txt")
            if scenario == "dirty" {
                try Data("local data".utf8).write(to: dirtyFile)
            }
            if scenario == "changed-remote" {
                await fixture.cleanup.refresh(now: fixture.now)
                var checks = 0
                fixture.checks.onCheck = {
                    checks += 1
                    if checks == 2 {
                        fixture.checks.remoteHead = fixture.initial
                    }
                }
            }

            _ = await fixture.cleanup.clean(now: fixture.now)

            let removed = scenario == "same-head" || scenario == "remote-ahead"
            #expect(FileManager.default.fileExists(atPath: workspace.path) == !removed)
            if scenario == "dirty" {
                #expect(try Data(contentsOf: dirtyFile) == Data("local data".utf8))
            }
            #expect(try await Fixture.git(fixture.clone, ["rev-parse", branch]) == head)
        }

        @Test(arguments: ["pushed", "rewound", "deleted"])
        func cleanupChecksConfiguredUpstreamOnTheRemote(_ scenario: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let workspace = URL(fileURLWithPath: entry.workspace)
            let remote = fixture.directory.appendingPathComponent("pushed.git")
            let ref = "refs/heads/topic"
            let tracking = "refs/remotes/backup/topic"
            _ = try await Fixture.git(fixture.directory, ["init", "--bare", remote.path])
            _ = try await Fixture.git(workspace, ["remote", "add", "backup", remote.path])
            _ = try await Fixture.git(workspace, ["commit", "--allow-empty", "-m", "worktree commit"])
            let head = try await Fixture.git(workspace, ["rev-parse", "HEAD"])
            let branch = try await Fixture.git(workspace, ["symbolic-ref", "HEAD"])
            _ = try await Fixture.git(workspace, ["push", "--set-upstream", "backup", "HEAD:\(ref)"])
            if scenario == "rewound" {
                _ = try await Fixture.git(remote, ["update-ref", ref, fixture.initial])
            } else if scenario == "deleted" {
                _ = try await Fixture.git(remote, ["update-ref", "-d", ref])
            } else {
                // The commit is on the server even if the local tracking ref is absent.
                _ = try await Fixture.git(workspace, ["update-ref", "-d", tracking])
            }

            _ = await fixture.cleanup.clean(now: fixture.now)

            #expect(FileManager.default.fileExists(atPath: workspace.path) == (scenario != "pushed"))
            #expect(try await Fixture.git(fixture.clone, ["rev-parse", branch]) == head)
        }

        @Test(arguments: ["merge", "bisect"])
        func preparedRegisteredWorkspaceSurvivesOperationThenCleansAfterAbort(_ operation: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let prepared = try await fixture.prepareWorkspace()
            let entry = try #require(fixture.configuration().workspaces.last)
            let registration = try URL(fileURLWithPath: await Fixture.git(prepared.url, ["rev-parse", "--absolute-git-dir"]))
            let marker: URL
            let abort: [String]
            if operation == "merge" {
                // An empty side commit makes MERGE_HEAD the only non-clean state:
                // unchanged HEAD, clean index, and clean tracked/untracked files.
                _ = try await Fixture.git(fixture.clone, ["checkout", "-b", "side"])
                _ = try await Fixture.git(fixture.clone, ["commit", "--allow-empty", "-m", "empty side"])
                _ = try await Fixture.git(fixture.clone, ["checkout", "main"])
                _ = try await Fixture.git(prepared.url, ["merge", "--no-ff", "--no-commit", "side"])
                marker = registration.appendingPathComponent("MERGE_HEAD")
                abort = ["merge", "--abort"]
            } else {
                _ = try await Fixture.git(prepared.url, ["bisect", "start"])
                marker = registration.appendingPathComponent("BISECT_START")
                abort = ["bisect", "reset"]
            }
            #expect(try await Fixture.git(prepared.url, ["rev-parse", "HEAD"]) == prepared.headSHA)
            #expect(try await Fixture.git(prepared.url, ["status", "--porcelain", "--untracked-files=all"]).isEmpty)
            let operationData = try Data(contentsOf: marker)
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
            #expect(try Data(contentsOf: marker) == operationData)
            if operation == "merge" {
                #expect(LocalWorkspaceSafety.exists(registration.appendingPathComponent("MERGE_MSG")))
            }
            _ = try await Fixture.git(prepared.url, abort)
            #expect(!LocalWorkspaceSafety.exists(marker))
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(!LocalWorkspaceSafety.exists(prepared.url))
            #expect(!LocalWorkspaceSafety.exists(prepared.state.appendingPathComponent("prepared-sha")))
            #expect(try await Fixture.git(fixture.clone, ["rev-parse", "refs/heads/preek/fixture.invalid/owner/repo/pr-1"]) == fixture.initial)
        }

        @Test(arguments: ["ignored", "rebase-head", "auto-merge", "both"])
        func cleanupDiscardsIgnoredFilesAndToleratesCompletedOperationMetadata(_ scenario: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let workspace = URL(fileURLWithPath: entry.workspace)
            if ["ignored", "both"].contains(scenario) {
                try FileManager.default.createDirectory(at: workspace.appendingPathComponent("ignored"), withIntermediateDirectories: true)
                try Data("dependency cache\n".utf8).write(to: workspace.appendingPathComponent("ignored/cache"))
            }
            if scenario != "ignored" {
                let registration = try await LocalWorkspaceSafety.gitPath(workspace, "--absolute-git-dir")
                if scenario != "auto-merge" {
                    try Data((fixture.initial + "\n").utf8).write(to: registration.appendingPathComponent("REBASE_HEAD"))
                }
                if scenario != "rebase-head" {
                    let tree = try await Fixture.git(workspace, ["rev-parse", "HEAD^{tree}"])
                    try Data((tree + "\n").utf8).write(to: registration.appendingPathComponent("AUTO_MERGE"))
                }
            }
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(!LocalWorkspaceSafety.exists(workspace))
            #expect(try await Fixture.git(fixture.clone, ["rev-parse", "refs/heads/preek/fixture.invalid/owner/repo/pr-1"]) == fixture.initial)
        }

        @Test(arguments: [
            "locked", "index.lock", "HEAD.lock", "MERGE_HEAD", "MERGE_AUTOSTASH",
            "CHERRY_PICK_HEAD", "REVERT_HEAD", "SQUASH_MSG",
            "sequencer", "rebase-merge", "rebase-apply", "BISECT_LOG", "BISECT_START",
        ])
        func preservesCleanWorktreeWithOperationMetadata(_ name: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let workspace = URL(fileURLWithPath: entry.workspace)
            let registration = try URL(fileURLWithPath: await Fixture.git(workspace, ["rev-parse", "--absolute-git-dir"]))
            let marker = registration.appendingPathComponent(name)
            let dataFile: URL
            if ["sequencer", "rebase-merge", "rebase-apply"].contains(name) {
                try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
                dataFile = marker.appendingPathComponent("todo")
            } else {
                dataFile = marker
            }
            let data = Data((fixture.initial + "\n").utf8)
            try data.write(to: dataFile)
            let tree = try await Fixture.git(workspace, ["rev-parse", "HEAD^{tree}"])
            try Data((tree + "\n").utf8).write(to: registration.appendingPathComponent("AUTO_MERGE"))
            if ["rebase-merge", "rebase-apply"].contains(name) {
                try Data((fixture.initial + "\n").utf8).write(to: registration.appendingPathComponent("REBASE_HEAD"))
            }
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(fixture.cleanup.summaries.first?.canForceRemove == false)
            await #expect(throws: (any Error).self) { try await fixture.cleanup.removeWorkspace(id: entry.workspace, force: true) }
            fixture.expectWorkspaceDirectoriesExist(entry)
            #expect(try Data(contentsOf: dataFile) == data)
            try FileManager.default.removeItem(at: marker)
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(!LocalWorkspaceSafety.exists(workspace))
        }

        @Test(arguments: ["index.lock", "HEAD.lock", "packed-refs.lock", "refs/heads/preek/fixture.invalid/owner/repo/pr-1.lock"])
        func preservesCleanWorkspaceWithSharedGitLocks(_ name: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let lock = fixture.clone.appendingPathComponent(".git").appendingPathComponent(name)
            try FileManager.default.createDirectory(at: lock.deletingLastPathComponent(), withIntermediateDirectories: true)
            let bytes = Data("shared operation owns this lock\n".utf8)
            try bytes.write(to: lock)
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
            #expect(try Data(contentsOf: lock) == bytes)
            #expect(try await Fixture.git(URL(fileURLWithPath: entry.workspace), ["rev-parse", "HEAD"]) == fixture.initial)
            try FileManager.default.removeItem(at: lock)
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(!LocalWorkspaceSafety.exists(URL(fileURLWithPath: entry.workspace)))
        }

        @Test func preservesUnknownStateFileBytes() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let file = URL(fileURLWithPath: entry.state).appendingPathComponent("keep-me")
            try Data("keep me".utf8).write(to: file)
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(fixture.cleanup.summaries.first?.canForceRemove == false)
            await #expect(throws: (any Error).self) { try await fixture.cleanup.removeWorkspace(id: entry.workspace, force: true) }
            fixture.expectWorkspaceDirectoriesExist(entry)
            #expect(try String(contentsOf: file, encoding: .utf8) == "keep me")
        }

        @Test func preservesPendingPreparationJournalBytes() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let file = URL(fileURLWithPath: entry.state).appendingPathComponent("pending-preparation")
            try Data("incomplete preparation".utf8).write(to: file)
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
            #expect(try String(contentsOf: file, encoding: .utf8) == "incomplete preparation")
        }

        @Test func refusesMissingPreparationMarker() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            try FileManager.default.removeItem(at: URL(fileURLWithPath: entry.state).appendingPathComponent("prepared-sha"))
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
        }

        @Test func preservesMalformedPreparationMarker() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let marker = URL(fileURLWithPath: entry.state).appendingPathComponent("prepared-sha")
            try Data("not a SHA\n".utf8).write(to: marker)
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
            #expect(try String(contentsOf: marker, encoding: .utf8) == "not a SHA\n")
        }

        @Test func refusesSymlinkPreparationMarkerAndPreservesTarget() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let marker = URL(fileURLWithPath: entry.state).appendingPathComponent("prepared-sha")
            let saved = fixture.directory.appendingPathComponent("saved-preparation")
            let bytes = try Data(contentsOf: marker)
            try FileManager.default.moveItem(at: marker, to: saved)
            try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: saved)
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(fixture.cleanup.summaries.first?.canForceRemove == false)
            await #expect(throws: (any Error).self) { try await fixture.cleanup.removeWorkspace(id: entry.workspace, force: true) }
            fixture.expectWorkspaceDirectoriesExist(entry)
            #expect(try Data(contentsOf: saved) == bytes)
        }

        @Test func refusesSymlinkWorkspaceRoot() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let alias = fixture.directory.appendingPathComponent("aliased-root")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.root)
            try fixture.rewrite { config in
                config.workspaces[0] = LocalWorkspaceRegistry.Workspace(
                    workspace: alias.appendingPathComponent("fixture.invalid/owner/repo/untitled--pr-1").path,
                    state: alias.appendingPathComponent(".preek-state/fixture.invalid/owner/repo/pr-1").path,
                    clone: entry.clone, pullRequest: entry.pullRequest
                )
            }
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(fixture.cleanup.summaries.first?.canForceRemove == false)
            await #expect(throws: (any Error).self) { try await fixture.cleanup.removeWorkspace(id: entry.workspace, force: true) }
            fixture.expectWorkspaceDirectoriesExist(entry)
        }

        @Test func refusesForeignClone() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let foreign = fixture.directory.appendingPathComponent("foreign")
            _ = try await LocalCommand.checked("/usr/bin/git", ["init", "-b", "main", foreign.path])
            try fixture.rewrite { config in
                config.workspaces[0] = LocalWorkspaceRegistry.Workspace(
                    workspace: entry.workspace, state: entry.state, clone: foreign.path,
                    pullRequest: entry.pullRequest
                )
            }
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(fixture.cleanup.summaries.first?.canForceRemove == false)
            await #expect(throws: (any Error).self) { try await fixture.cleanup.removeWorkspace(id: entry.workspace, force: true) }
            fixture.expectWorkspaceDirectoriesExist(entry)
        }

        @Test func refusesForeignStateAndPreservesItsMarker() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let foreign = fixture.directory.appendingPathComponent("foreign")
            try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
            let marker = foreign.appendingPathComponent("prepared-sha")
            let bytes = Data((fixture.initial + "\n").utf8)
            try bytes.write(to: marker)
            try fixture.rewrite { config in
                config.workspaces[0] = LocalWorkspaceRegistry.Workspace(
                    workspace: entry.workspace, state: foreign.path, clone: entry.clone,
                    pullRequest: entry.pullRequest
                )
            }
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(fixture.cleanup.summaries.first?.canForceRemove == false)
            await #expect(throws: (any Error).self) { try await fixture.cleanup.removeWorkspace(id: entry.workspace, force: true) }
            fixture.expectWorkspaceDirectoriesExist(entry)
            #expect(try Data(contentsOf: marker) == bytes)
        }

        @Test func preservesWorkspaceWhileOperationLockIsHeld() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let lock = try LocalWorkspaceLock(state: URL(fileURLWithPath: entry.state))
            defer { withExtendedLifetime(lock) {} }
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
        }

        @Test func preservesUnknownSessionFileBytes() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let session = URL(fileURLWithPath: entry.state).appendingPathComponent("sessions/\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
            let file = session.appendingPathComponent("keep-me")
            try Data("user data".utf8).write(to: file)
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
            #expect(try String(contentsOf: file, encoding: .utf8) == "user data")
        }

        @Test func refusesSymlinkSessionsAndPreservesTargetBytes() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let file = fixture.directory.appendingPathComponent("keep-me")
            try Data("user data".utf8).write(to: file)
            try FileManager.default.createSymbolicLink(
                at: URL(fileURLWithPath: entry.state).appendingPathComponent("sessions"),
                withDestinationURL: fixture.directory
            )
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
            #expect(try String(contentsOf: file, encoding: .utf8) == "user data")
        }

        @Test func neverScansUnregisteredNeighbors() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let unregistered = try await fixture.addWorkspace()
            let registered = try await fixture.addWorkspace()
            try fixture.rewrite { $0.workspaces.removeFirst() }
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(unregistered)
            #expect(!FileManager.default.fileExists(atPath: registered.workspace))
        }

        @Test(arguments: ["reopen", "disable", "external-disable", "external-registry-change"])
        func refreshAndPreferenceChangesDuringInspectionPreventRemoval(_ scenario: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            fixture.checks.onCheck = {
                fixture.checks.onCheck = nil
                switch scenario {
                case "reopen": fixture.checks.completed = false
                case "disable": fixture.cleanup.setEnabled(false)
                case "external-disable":
                    fixture.defaults.set(false, forKey: LocalActionsController.Preference.automaticCleanup.key)
                default:
                    var config = try fixture.configuration()
                    config.workspaces[0] = LocalWorkspaceRegistry.Workspace(
                        workspace: entry.workspace, state: entry.state, clone: entry.clone,
                        pullRequest: "fixture.invalid/owner/repo/pull/999"
                    )
                    try JSONEncoder().encode(config).write(to: fixture.cleanup.registry.url, options: .atomic)
                }
            }
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
        }

        @Test func terminalRegisteredPRIsRemovedWithoutAnyNotificationFeed() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            // The stored request was open; only the direct injected API reports its offline closure.
            #expect(fixture.request().status == .open)
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(!LocalWorkspaceSafety.exists(URL(fileURLWithPath: entry.workspace)))
        }

        @Test func reopenedAssociationRestartsFullGracePeriod() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            fixture.checks.completed = false
            await fixture.cleanup.refresh(now: fixture.now)
            fixture.checks.completed = true
            _ = await fixture.cleanup.clean(now: fixture.now.addingTimeInterval(1))
            fixture.expectWorkspaceDirectoriesExist(entry)
            _ = await fixture.cleanup.clean(now: fixture.now.addingTimeInterval(86400))
            fixture.expectWorkspaceDirectoriesExist(entry)
            _ = await fixture.cleanup.clean(now: fixture.now.addingTimeInterval(86401))
            #expect(!LocalWorkspaceSafety.exists(URL(fileURLWithPath: entry.workspace)))
        }

        @Test func unknownAssociationBlocksOnlyItsOwnWorkspace() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let blocked = try await fixture.addWorkspace()
            fixture.checks.unknownURLs.insert(fixture.request().url)
            let terminal = try await fixture.addWorkspace()
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(blocked)
            #expect(!LocalWorkspaceSafety.exists(URL(fileURLWithPath: terminal.workspace)))
            #expect(fixture.cleanup.summaries.first?.status.contains("could not be checked") == true)
        }

        @Test func newAssociationResetsGraceAndEveryAssociationMustBeTerminal() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            try await fixture.attachJira(to: entry)
            fixture.checks.jiraDone = false
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
            fixture.checks.jiraDone = true
            _ = await fixture.cleanup.clean(now: fixture.now.addingTimeInterval(1))
            fixture.expectWorkspaceDirectoriesExist(entry)
            #expect(fixture.cleanup.summaries.first?.associations.count == 2)
            _ = await fixture.cleanup.clean(now: fixture.now.addingTimeInterval(86401))
            #expect(!LocalWorkspaceSafety.exists(URL(fileURLWithPath: entry.workspace)))
            #expect(fixture.checks.removalCount == 1)
        }

        @Test func changedTerminalAssociationStillRestartsGrace() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            try await fixture.attachJira(to: entry)
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
            _ = await fixture.cleanup.clean(now: fixture.now.addingTimeInterval(86399))
            fixture.expectWorkspaceDirectoriesExist(entry)
            _ = await fixture.cleanup.clean(now: fixture.now.addingTimeInterval(86400))
            #expect(!LocalWorkspaceSafety.exists(URL(fileURLWithPath: entry.workspace)))
        }

        @Test(arguments: ["process", "handoff", "unknown"])
        func activeOrUnknownWorkspaceUseBlocksEvenConfirmedManualRemoval(_ scenario: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let workspace = URL(fileURLWithPath: entry.workspace)
            if scenario == "process" {
                fixture.checks.inUse = true
                fixture.checks.application = .init(pid: 100, name: "Fixture Editor")
            } else if scenario == "handoff" {
                fixture.cleanup.beginUse(workspace)
            } else {
                fixture.checks.inspectionUnavailable = true
            }
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(fixture.cleanup.summaries.first?.canRemove == false)
            #expect(fixture.cleanup.summaries.first?.canForceRemove == (scenario != "handoff"))
            if scenario == "process" {
                #expect(fixture.cleanup.summaries.first?.statusDetails == "Fixture Editor (PID 100) → fixture-editor (PID 123)\n\(workspace.path)")
            } else {
                #expect(fixture.cleanup.summaries.first?.statusDetails == nil)
            }
            await #expect(throws: (any Error).self) { try await fixture.cleanup.removeWorkspace(id: entry.workspace) }
            fixture.expectWorkspaceDirectoriesExist(entry)
            if scenario == "handoff" {
                await #expect(throws: (any Error).self) { try await fixture.cleanup.removeWorkspace(id: entry.workspace, force: true) }
                fixture.expectWorkspaceDirectoriesExist(entry)
                fixture.cleanup.endUse(workspace)
            }
        }

        @Test func processDetailsDisappearWhenNoProcessUsesTheWorkspace() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            _ = try await fixture.addWorkspace()
            fixture.checks.inUse = true
            await fixture.cleanup.refresh(now: fixture.now)
            #expect(fixture.cleanup.summaries.first?.statusDetails != nil)
            fixture.checks.inUse = false
            await fixture.cleanup.refresh(now: fixture.now)
            #expect(fixture.cleanup.summaries.first?.statusDetails == nil)
            #expect(fixture.cleanup.summaries.first?.canRemove == true)
        }

        @Test(arguments: ["process", "unknown"])
        func forcedRemovalOverridesExternalInspectionButRetainsLocalCommits(_ scenario: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let workspace = URL(fileURLWithPath: entry.workspace)
            try Data("local commit\n".utf8).write(to: workspace.appendingPathComponent("tracked.txt"))
            _ = try await Fixture.git(workspace, ["commit", "-am", "local work"])
            let head = try await Fixture.git(workspace, ["rev-parse", "HEAD"])
            fixture.checks.inUse = scenario == "process"
            fixture.checks.inspectionUnavailable = scenario == "unknown"
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
            #expect(fixture.cleanup.summaries.first?.canRemove == false)
            #expect(fixture.cleanup.summaries.first?.canForceRemove == true)
            await #expect(throws: (any Error).self) { try await fixture.cleanup.removeWorkspace(id: entry.workspace) }
            fixture.expectWorkspaceDirectoriesExist(entry)
            let processChecks = fixture.checks.processChecks
            try await fixture.cleanup.removeWorkspace(id: entry.workspace, force: true)
            #expect(fixture.checks.processChecks == processChecks)
            #expect(!LocalWorkspaceSafety.exists(workspace))
            #expect(fixture.cleanup.summaries.isEmpty)
            #expect(try await Fixture.git(fixture.clone, ["rev-parse", "refs/heads/preek/fixture.invalid/owner/repo/pr-1"]) == head)
        }

        @Test func forcedRemovalStillRefusesUseGenerationChanges() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let workspace = URL(fileURLWithPath: entry.workspace)
            try await fixture.attachJira(to: entry)
            var dependencies = fixture.checks.dependencies
            dependencies.withJiraRemoval = { _, operation in
                fixture.cleanup.beginUse(workspace)
                fixture.cleanup.endUse(workspace)
                try await operation()
            }
            fixture.cleanup = LocalActionsCleanup(
                registry: LocalWorkspaceRegistry(directory: fixture.support), defaults: fixture.defaults,
                dependencies: dependencies
            )
            await #expect(throws: (any Error).self) { try await fixture.cleanup.removeWorkspace(id: entry.workspace, force: true) }
            fixture.expectWorkspaceDirectoriesExist(entry)
        }

        @Test func explicitlyConfirmedManualRemovalDiscardsLocalDataButRetainsBranch() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let workspace = URL(fileURLWithPath: entry.workspace)
            try Data("local commit\n".utf8).write(to: workspace.appendingPathComponent("tracked.txt"))
            _ = try await Fixture.git(workspace, ["commit", "-am", "local work"])
            let head = try await Fixture.git(workspace, ["rev-parse", "HEAD"])
            try FileManager.default.createDirectory(at: workspace.appendingPathComponent("ignored"), withIntermediateDirectories: true)
            try Data("ignored data\n".utf8).write(to: workspace.appendingPathComponent("ignored/secret"))
            fixture.checks.completed = false
            await fixture.cleanup.refresh(now: fixture.now)
            #expect(fixture.cleanup.summaries.first?.canRemove == true)
            #expect(fixture.cleanup.summaries.first?.canForceRemove == true)
            #expect((fixture.cleanup.summaries.first?.sizeBytes ?? 0) > 0)
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
            try await fixture.cleanup.removeWorkspace(id: entry.workspace)
            #expect(!LocalWorkspaceSafety.exists(workspace))
            #expect(try await Fixture.git(fixture.clone, ["rev-parse", "refs/heads/preek/fixture.invalid/owner/repo/pr-1"]) == head)
        }

        @Test(arguments: ["index.lock", "config.lock", "refs/heads/main.lock"])
        func manualRemovalStillRefusesEveryGitLock(_ name: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let file = fixture.clone.appendingPathComponent(".git").appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("locked\n".utf8).write(to: file)
            await fixture.cleanup.refresh(now: fixture.now)
            #expect(fixture.cleanup.summaries.first?.canRemove == false)
            #expect(fixture.cleanup.summaries.first?.canForceRemove == false)
            await #expect(throws: (any Error).self) { try await fixture.cleanup.removeWorkspace(id: entry.workspace) }
            await #expect(throws: (any Error).self) { try await fixture.cleanup.removeWorkspace(id: entry.workspace, force: true) }
            fixture.expectWorkspaceDirectoriesExist(entry)
        }

        @Test func managedJiraWorkspaceIsNotPermanentlyExempt() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let record = try await fixture.addJiraWorkspace()
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(!LocalWorkspaceSafety.exists(URL(fileURLWithPath: record.workspace)))
            #expect(fixture.checks.removalCount == 1)
            #expect(try await Fixture.git(fixture.clone, ["rev-parse", record.branch]) == fixture.initial)
            #expect(LocalWorkspaceSafety.ownedFile(URL(fileURLWithPath: record.state).appendingPathComponent("jira-owned")))
        }

        @Test func borrowedJiraCheckoutIsNeverRemovedEvenManually() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let state = fixture.directory.appendingPathComponent(".preek-existing/task-1")
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
            fixture.checks.jira = [.init(
                workspace: fixture.clone.path, state: state.path, clone: fixture.clone.path,
                common: fixture.clone.appendingPathComponent(".git").path, repository: "", remote: "",
                branch: "refs/heads/main", baseSHA: fixture.initial,
                tickets: ["https://jira.invalid/browse/TASK-1"], pullRequest: nil
            )]
            await fixture.cleanup.refresh(now: fixture.now.addingTimeInterval(-86400))
            _ = await fixture.cleanup.clean(now: fixture.now)
            await #expect(throws: (any Error).self) { try await fixture.cleanup.removeWorkspace(id: fixture.clone.path) }
            await #expect(throws: (any Error).self) { try await fixture.cleanup.removeWorkspace(id: fixture.clone.path, force: true) }
            #expect(LocalWorkspaceSafety.ownedDirectory(fixture.clone))
            #expect(fixture.cleanup.summaries.first?.canRemove == false)
            #expect(fixture.cleanup.summaries.first?.canForceRemove == false)
            #expect(fixture.cleanup.summaries.first?.sizeBytes == nil)
        }

        @Test func reopeningDuringFinalRemoteCheckPreventsRemovalAndClearsGrace() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            var checks = 0
            fixture.checks.onCheck = {
                checks += 1
                if checks == 2 {
                    fixture.checks.completed = false
                }
            }
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
            fixture.checks.onCheck = nil
            fixture.checks.completed = true
            _ = await fixture.cleanup.clean(now: fixture.now.addingTimeInterval(1))
            fixture.expectWorkspaceDirectoriesExist(entry)
        }

        @Test func summarySizeDoesNotFollowSymlinksOutsideWorkspace() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let workspace = URL(fileURLWithPath: entry.workspace)
            await fixture.cleanup.refresh(now: fixture.now)
            let before = try #require(fixture.cleanup.summaries.first?.sizeBytes)
            let outside = fixture.directory.appendingPathComponent("outside")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try Data(repeating: 42, count: 1_000_000).write(to: outside.appendingPathComponent("private"))
            try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("outside-link"), withDestinationURL: outside)
            await fixture.cleanup.refresh(now: fixture.now)
            #expect(fixture.cleanup.summaries.first?.sizeBytes == before)
        }

        @Test func handoffUseResetsGraceAcrossControllerRecreation() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let workspace = URL(fileURLWithPath: entry.workspace)
            fixture.cleanup.beginUse(workspace)
            fixture.cleanup.endUse(workspace)
            fixture.cleanup = LocalActionsCleanup(
                registry: LocalWorkspaceRegistry(directory: fixture.support), defaults: fixture.defaults,
                dependencies: fixture.checks.dependencies
            )
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
            _ = await fixture.cleanup.clean(now: fixture.now.addingTimeInterval(86400))
            #expect(!LocalWorkspaceSafety.exists(workspace))
        }

        @Test func everyLinkedPRAndJiraIssueMustBeConfirmedTerminal() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            try await fixture.attachJira(to: entry)
            let other = try #require(URL(string: "https://fixture.invalid/owner/repo/pull/2"))
            fixture.checks.jira[0].linkedPullRequests = [other]
            fixture.checks.activeURLs = [other]
            _ = await fixture.cleanup.clean(now: fixture.now)
            fixture.expectWorkspaceDirectoriesExist(entry)
            #expect(fixture.cleanup.summaries.first?.associations.count == 3)
            fixture.checks.activeURLs = []
            fixture.checks.jiraUnknown = true
            _ = await fixture.cleanup.clean(now: fixture.now.addingTimeInterval(86400))
            fixture.expectWorkspaceDirectoriesExist(entry)
            fixture.checks.jiraUnknown = false
            _ = await fixture.cleanup.clean(now: fixture.now.addingTimeInterval(86401))
            fixture.expectWorkspaceDirectoriesExist(entry)
            _ = await fixture.cleanup.clean(now: fixture.now.addingTimeInterval(172_801))
            #expect(!LocalWorkspaceSafety.exists(URL(fileURLWithPath: entry.workspace)))
        }

        @Test(arguments: ["intentional", "unexpected"])
        func missingWorkspacesAreOmittedFromSummaries(_ scenario: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            if scenario == "intentional" {
                _ = await fixture.cleanup.clean(now: fixture.now)
            } else {
                _ = try await Fixture.git(fixture.clone, ["worktree", "remove", entry.workspace])
            }
            fixture.checks.onCheck = { Issue.record("Missing worktrees must not require remote status checks") }
            await fixture.cleanup.refresh(now: fixture.now)
            #expect(fixture.cleanup.summaries.isEmpty)
            #expect(try fixture.configuration().workspaces.contains(entry))
        }

        @Test func danglingSymlinksAreNotHiddenAsMissingWorktrees() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            _ = try await Fixture.git(fixture.clone, ["worktree", "remove", entry.workspace])
            try FileManager.default.createSymbolicLink(atPath: entry.workspace, withDestinationPath: fixture.directory.appendingPathComponent("absent").path)
            await fixture.cleanup.refresh(now: fixture.now)
            #expect(fixture.cleanup.summaries.map(\.id) == [entry.workspace])
            #expect(fixture.cleanup.summaries.first?.canForceRemove == false)
        }

        @Test func recreatedWorkspaceIsVisibleAndLaterRemovalIsOmitted() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let entry = try await fixture.addWorkspace()
            let workspace = URL(fileURLWithPath: entry.workspace)
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(!LocalWorkspaceSafety.exists(workspace))
            let identity = try LocalWorkspaceService.identity(for: fixture.request().url)
            let layout = LocalWorkspaceSafety.Layout(root: fixture.root, identity: identity)
            _ = try await Fixture.git(fixture.clone, ["worktree", "add", "--", workspace.path, identity.branch])
            try Data((fixture.initial + "\n").utf8).write(to: layout.state.appendingPathComponent("prepared-sha"))
            try fixture.cleanup.register(
                pullRequest: fixture.request(),
                workspace: .init(layout: layout, clone: fixture.clone, headSHA: fixture.initial, baseSHA: fixture.initial)
            )
            await fixture.cleanup.refresh(now: fixture.now)
            #expect(fixture.cleanup.summaries.map(\.id) == [entry.workspace])
            _ = try await Fixture.git(fixture.clone, ["worktree", "remove", "--", workspace.path])
            await fixture.cleanup.refresh(now: fixture.now)
            #expect(fixture.cleanup.summaries.isEmpty)
        }

        @Test func initializationDoesNotStartReconciliation() {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let initial = LocalActionsCleanup.WorkspaceSummary(
                id: "/fixture", workspace: "/fixture", associations: [], sizeBytes: 42, status: "Fixture", canRemove: false
            )
            let cleanup = LocalActionsCleanup(registry: LocalWorkspaceRegistry(directory: directory), dependencies: .init(
                jiraRecords: { Issue.record("Unexpected initialization reconciliation"); return [] },
                withJiraRemoval: { _, _ in Issue.record("Unexpected initialization removal") },
                pullRequestState: { _ in Issue.record("Unexpected initialization PR check"); return (false, nil, nil) },
                jiraState: { _ in Issue.record("Unexpected initialization Jira check"); return (false, nil) },
                workspaceProcesses: { _ in Issue.record("Unexpected initialization process check"); return [] }
            ), initialSummaries: [initial])
            #expect(cleanup.summaries == [initial])
            #expect(initial.canForceRemove == false)
            #expect(!cleanup.refreshing)
            #expect(cleanup.error == nil)
        }

        @Test func cachedPRDiscoveryDoesNotPreventRepeatedCleanupAndRecreation() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let prepared = try await fixture.prepareWorkspace()
            let request = fixture.request()
            let identity = try LocalWorkspaceService.identity(for: request.url)
            let details = LocalPullRequestAPI.Details(
                title: "PR", body: nil, url: request.url,
                head: .init(sha: fixture.initial, ref: identity.branch, repository: .init(fullName: "owner/repo")),
                base: .init(sha: fixture.initial, ref: "main", repository: .init(fullName: "owner/repo"))
            )
            let coordinator = JiraWorkspaceCoordinator(
                directory: fixture.directory.appendingPathComponent("jira-registry"),
                dependencies: .init(
                    chooseWorkspace: { _ in Issue.record("Unexpected workspace choice"); return nil },
                    details: { _ in details },
                    evidence: { _ in Issue.record("Unexpected association lookup"); return "" }
                )
            )
            try await coordinator.remember(pullRequest: request.url, workspace: prepared)
            fixture.cleanup = LocalActionsCleanup(
                registry: LocalWorkspaceRegistry(directory: fixture.support), defaults: fixture.defaults,
                dependencies: .init(
                    jiraRecords: { try coordinator.recordsForCleanup() },
                    withJiraRemoval: { record, operation in try await coordinator.withCleanupRemoval(record, operation: operation) },
                    pullRequestState: { _ in (true, nil, nil) },
                    jiraState: { _ in Issue.record("A PR discovery record has no Jira owner"); return (false, nil) },
                    workspaceProcesses: { _ in [] }
                )
            )
            await fixture.cleanup.refresh(now: fixture.now.addingTimeInterval(-86400))
            _ = await fixture.cleanup.clean(now: fixture.now)
            #expect(!LocalWorkspaceSafety.exists(prepared.url))
            let metadata = LocalWorkspaceService.Metadata(headSHA: fixture.initial, baseSHA: fixture.initial, title: "Untitled")
            let recreated = try await LocalWorkspaceService.shared.prepare(
                pullRequestURL: request.url, clone: fixture.clone, root: fixture.root
            ) { metadata }
            #expect(recreated.url == prepared.url)
            try fixture.cleanup.register(pullRequest: request, workspace: recreated)
            try await coordinator.remember(pullRequest: request.url, workspace: recreated)
            await fixture.cleanup.refresh(now: fixture.now.addingTimeInterval(1))
            _ = await fixture.cleanup.clean(now: fixture.now.addingTimeInterval(86401))
            #expect(!LocalWorkspaceSafety.exists(prepared.url))
        }
    }
#endif
