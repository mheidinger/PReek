#if os(macOS)
    import Foundation
    import Testing

    @MainActor
    struct JiraWorkspaceTests {
        @MainActor
        private final class Fixture {
            let directory: URL
            let clone: URL
            let remote: URL
            let root: URL
            let registry: URL
            let issue = JiraIssue(id: "100", key: "TASK-42", summary: "Implement task", status: "Open", url: URL(string: "https://jira.invalid/context/browse/TASK-42")!, description: "Fresh description", comments: ["First", "Last"])
            let request = URL(string: "https://fixture.invalid/owner/repo/pull/1")!
            var details: LocalPullRequestAPI.Details?
            var detailsByURL: [URL: LocalPullRequestAPI.Details] = [:]
            var discussion = ""
            var repositoryChoices = 0
            var workspaceChoices = 0
            var recentChoices: [[URL]] = []
            var cancelWorkspaceChoice = false
            var repositorySelection: URL?
            var branchSelection: String?
            var unavailableRequests: Set<URL> = []
            var unavailableReports = 0
            var base = ""
            var forkRemote: URL?

            init() async throws {
                let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("JiraWorkspaceTests-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
                directory = try LocalWorkspaceSafety.physicalURL(temporary)
                clone = directory.appendingPathComponent("clone", isDirectory: true)
                remote = directory.appendingPathComponent("remote.git", isDirectory: true)
                root = directory.appendingPathComponent("worktrees", isDirectory: true)
                registry = directory.appendingPathComponent("registry", isDirectory: true)
                _ = try await git(directory, ["init", "--bare", "--initial-branch=main", remote.path])
                _ = try await git(directory, ["init", "--initial-branch=main", clone.path])
                _ = try await git(clone, ["config", "user.name", "Fixture"])
                _ = try await git(clone, ["config", "commit.gpgsign", "false"])
                _ = try await git(clone, ["config", "user.email", "fixture@example.invalid"])
                try Data("base\n".utf8).write(to: clone.appendingPathComponent("tracked"))
                _ = try await git(clone, ["add", "tracked"])
                _ = try await git(clone, ["commit", "-m", "base"])
                _ = try await git(clone, ["push", remote.path, "HEAD:refs/heads/main"])
                _ = try await git(clone, ["remote", "add", "origin", "https://fixture.invalid/owner/repo.git"])
                _ = try await git(clone, ["config", "branch.main.remote", "origin"])
                _ = try await git(clone, ["config", "branch.main.merge", "refs/heads/main"])
                base = try await git(clone, ["rev-parse", "HEAD"])
            }

            func remove() {
                try? FileManager.default.removeItem(at: directory)
            }

            func chooseRepository(_ recent: [URL], _ defaultBranch: String) async -> JiraWorkspaceCoordinator.Selection? {
                repositoryChoices += 1
                recentChoices.append(recent)
                return .init(clone: repositorySelection ?? clone, branch: branchSelection ?? defaultBranch)
            }

            func coordinator(registry: URL? = nil) -> JiraWorkspaceCoordinator {
                JiraWorkspaceCoordinator(directory: registry ?? self.registry, dependencies: .init(
                    chooseWorkspace: { candidates in
                        self.workspaceChoices += 1
                        return self.cancelWorkspaceChoice ? nil : candidates.last
                    },
                    details: { url in
                        if self.unavailableRequests.contains(url) {
                            throw LocalActionError(message: "Unavailable PR")
                        }
                        return try #require(self.detailsByURL[url] ?? self.details)
                    },
                    evidence: { _ in self.discussion },
                    reportUnavailablePullRequest: { _ in self.unavailableReports += 1 },
                    git: { directory, arguments in
                        let transport = ["ls-remote", "fetch"].contains(arguments.first ?? "")
                        let args = transport ? arguments.map {
                            if $0 == "origin", let fork = self.forkRemote {
                                return fork.path
                            }
                            return ["origin", "upstream"].contains($0) ? self.remote.path : $0
                        } : arguments
                        return try await self.git(directory, args)
                    }
                ))
            }

            func setDetails(branch: String, body: String? = nil, repository: String = "owner/repo", url: URL? = nil) {
                let value = LocalPullRequestAPI.Details(
                    title: "PR", body: body, url: url ?? request,
                    head: .init(sha: base, ref: branch, repository: .init(fullName: repository)),
                    base: .init(sha: base, ref: "main", repository: .init(fullName: "owner/repo"))
                )
                if let url {
                    detailsByURL[url] = value
                } else {
                    details = value
                }
            }

            func git(_ directory: URL, _ arguments: [String]) async throws -> String {
                try await LocalWorkspaceSafety.git(directory, arguments)
            }
        }

        @Test func createsFromRemoteDefaultBranchAndResumesAllLocalWorkAcrossRegistryReload() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            _ = try await fixture.git(fixture.clone, ["switch", "-c", "unrelated-local-branch"])
            try Data("unrelated local work\n".utf8).write(to: fixture.clone.appendingPathComponent("local-only"))
            _ = try await fixture.git(fixture.clone, ["add", "local-only"])
            _ = try await fixture.git(fixture.clone, ["commit", "-m", "unrelated local commit"])
            let workspace = try #require(try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            #expect(workspace.headSHA == fixture.base)
            #expect(try await fixture.git(workspace.url, ["symbolic-ref", "--short", "HEAD"]) == "task-42")
            #expect(try await fixture.git(fixture.clone, ["symbolic-ref", "--short", "HEAD"]) == "unrelated-local-branch")
            #expect(!FileManager.default.fileExists(atPath: workspace.url.appendingPathComponent("local-only").path))
            try Data("keep edits\n".utf8).write(to: workspace.url.appendingPathComponent("tracked"))
            try Data("keep untracked\n".utf8).write(to: workspace.url.appendingPathComponent("untracked"))
            _ = try await fixture.git(workspace.url, ["add", "tracked"])
            _ = try await fixture.git(workspace.url, ["commit", "-m", "ticket work"])
            let committed = try await fixture.git(workspace.url, ["rev-parse", "HEAD"])
            fixture.branchSelection = "@{-1}"
            let reloaded = try #require(try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.directory.appendingPathComponent("changed-root"), chooseRepository: fixture.chooseRepository))
            #expect(reloaded.url == workspace.url)
            #expect(reloaded.headSHA == committed)
            #expect(try await fixture.git(reloaded.url, ["symbolic-ref", "--short", "HEAD"]) == "task-42")
            #expect(try String(contentsOf: reloaded.url.appendingPathComponent("untracked"), encoding: .utf8) == "keep untracked\n")
            #expect(fixture.repositoryChoices == 2)
            #expect(!reloaded.isManaged)
        }

        @Test func customBranchesAllowSlashesWithoutChangingWorkspaceOrStateNames() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            fixture.branchSelection = "feature/custom-ticket"
            let first = try #require(try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            #expect(try await fixture.git(first.url, ["symbolic-ref", "--short", "HEAD"]) == "feature/custom-ticket")
            fixture.branchSelection = "another-ticket-name"
            let otherRegistry = fixture.directory.appendingPathComponent("other-registry")
            let otherRoot = fixture.directory.appendingPathComponent("other-worktrees")
            let second = try #require(try await fixture.coordinator(registry: otherRegistry).prepare(issue: fixture.issue, root: otherRoot, chooseRepository: fixture.chooseRepository))
            #expect(try await fixture.git(second.url, ["symbolic-ref", "--short", "HEAD"]) == "another-ticket-name")
            #expect(first.url.lastPathComponent == second.url.lastPathComponent)
            #expect(first.state.lastPathComponent == second.state.lastPathComponent)
            #expect(LocalWorkspaceSafety.matches(first.url.lastPathComponent, "task-42-[a-f0-9]{24}"))
            #expect(first.url.deletingLastPathComponent() == fixture.root.appendingPathComponent("jira"))
            #expect(first.state.deletingLastPathComponent() == fixture.root.appendingPathComponent(".preek-jira-state"))
        }

        @Test(arguments: ["", "-bad", "HEAD", "@", "@{-1}", "main~1", "refs/heads/task-42", "bad branch", "bad..branch", "bad.lock", "feature//task"])
        func invalidBranchNamesFailWithoutCreatingWorkOrChangingTheClone(branch: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            _ = try await fixture.git(fixture.clone, ["switch", "-c", "previous"])
            _ = try await fixture.git(fixture.clone, ["switch", "main"])
            fixture.branchSelection = branch
            try Data("keep local work\n".utf8).write(to: fixture.clone.appendingPathComponent("untracked"))
            await #expect(throws: LocalActionError.self) {
                _ = try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository)
            }
            #expect(!FileManager.default.fileExists(atPath: fixture.root.path))
            #expect(try await fixture.git(fixture.clone, ["symbolic-ref", "--short", "HEAD"]) == "main")
            #expect(try await fixture.git(fixture.clone, ["rev-parse", "HEAD"]) == fixture.base)
            #expect(try String(contentsOf: fixture.clone.appendingPathComponent("untracked"), encoding: .utf8) == "keep local work\n")
        }

        @Test(arguments: [false, true])
        func existingBranchOrWorktreeCollisionPreservesCommitsAndCheckouts(inWorktree: Bool) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            _ = try await fixture.git(fixture.clone, ["switch", "-c", "task-42"])
            try Data("existing ticket commit\n".utf8).write(to: fixture.clone.appendingPathComponent("tracked"))
            _ = try await fixture.git(fixture.clone, ["commit", "-am", "existing ticket work"])
            let existingCommit = try await fixture.git(fixture.clone, ["rev-parse", "HEAD"])
            _ = try await fixture.git(fixture.clone, ["switch", "main"])
            let existingCheckout = fixture.directory.appendingPathComponent("existing-checkout")
            if inWorktree {
                _ = try await fixture.git(fixture.clone, ["worktree", "add", existingCheckout.path, "task-42"])
                try Data("keep checkout work\n".utf8).write(to: existingCheckout.appendingPathComponent("untracked"))
            }
            await #expect(throws: LocalActionError.self) {
                _ = try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository)
            }
            #expect(try await fixture.git(fixture.clone, ["rev-parse", "refs/heads/task-42"]) == existingCommit)
            #expect(try await fixture.git(fixture.clone, ["symbolic-ref", "--short", "HEAD"]) == "main")
            #expect(try await fixture.git(fixture.clone, ["rev-parse", "HEAD"]) == fixture.base)
            #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("jira").path))
            if inWorktree {
                #expect(try await fixture.git(existingCheckout, ["rev-parse", "HEAD"]) == existingCommit)
                #expect(try await fixture.git(existingCheckout, ["symbolic-ref", "--short", "HEAD"]) == "task-42")
                #expect(try String(contentsOf: existingCheckout.appendingPathComponent("untracked"), encoding: .utf8) == "keep checkout work\n")
            }
        }

        @Test func registryReloadResumesLegacyBranchInsteadOfRequestedReplacement() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let legacyBranch = "preek/jira/task-42-0123456789abcdef01234567"
            fixture.branchSelection = legacyBranch
            let original = try #require(try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            try Data("legacy work\n".utf8).write(to: original.url.appendingPathComponent("tracked"))
            _ = try await fixture.git(original.url, ["commit", "-am", "legacy ticket work"])
            let committed = try await fixture.git(original.url, ["rev-parse", "HEAD"])
            fixture.branchSelection = "replacement/task-42"
            let resumed = try #require(try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            #expect(resumed.url == original.url)
            #expect(resumed.state == original.state)
            #expect(resumed.headSHA == committed)
            #expect(try await fixture.git(resumed.url, ["symbolic-ref", "--short", "HEAD"]) == legacyBranch)
            let replacement = try await fixture.git(fixture.clone, ["for-each-ref", "--format=%(refname)", "--", "refs/heads/replacement/task-42"])
            #expect(replacement.isEmpty)
        }

        @Test func repeatedLaunchRejectsChangedBranchAndLockedCheckoutWithoutReset() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let workspace = try #require(try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            let original = try await fixture.git(workspace.url, ["symbolic-ref", "--short", "HEAD"])
            await #expect(throws: LocalActionError.self) {
                try await LocalWorkspaceSafety.requirePROwnership(workspace.url)
            }
            _ = try await fixture.git(workspace.url, ["switch", "-c", "other-work"])
            await #expect(throws: LocalActionError.self) {
                _ = try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository)
            }
            #expect(try await fixture.git(workspace.url, ["symbolic-ref", "--short", "HEAD"]) == "other-work")
            _ = try await fixture.git(workspace.url, ["switch", original])
            _ = try await fixture.git(fixture.clone, ["worktree", "lock", workspace.url.path])
            await #expect(throws: LocalActionError.self) {
                _ = try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository)
            }
            #expect(try await fixture.git(workspace.url, ["rev-parse", "HEAD"]) == fixture.base)
        }

        @Test func ticketToPullRequestSharingRequiresExplicitLinkRepositoryAndBranch() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let coordinator = fixture.coordinator()
            let workspace = try #require(try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            let branch = try await fixture.git(workspace.url, ["symbolic-ref", "--short", "HEAD"])
            fixture.setDetails(branch: branch, body: "TASK-42 is mentioned, but not linked")
            #expect(try await coordinator.associatedWorkspace(for: fixture.request) == nil)
            fixture.setDetails(branch: branch, body: fixture.issue.url.absoluteString, repository: "someone/fork")
            #expect(try await coordinator.associatedWorkspace(for: fixture.request) == nil)
            fixture.setDetails(branch: "different-branch", body: fixture.issue.url.absoluteString)
            #expect(try await coordinator.associatedWorkspace(for: fixture.request) == nil)
            fixture.setDetails(branch: branch, body: "https://other-jira.invalid/context/browse/TASK-42")
            #expect(try await coordinator.associatedWorkspace(for: fixture.request) == nil)
            fixture.setDetails(branch: branch)
            fixture.discussion = "Explicitly linked in discussion: \(fixture.issue.url.absoluteString)"
            _ = try await fixture.git(workspace.url, ["remote", "add", "foreign", "https://fixture.invalid/foreign/repo.git"])
            _ = try await fixture.git(workspace.url, ["config", "branch.\(branch).remote", "foreign"])
            _ = try await fixture.git(workspace.url, ["config", "branch.\(branch).merge", "refs/heads/\(branch)"])
            #expect(try await coordinator.associatedWorkspace(for: fixture.request) == nil)
            _ = try await fixture.git(workspace.url, ["config", "--unset", "branch.\(branch).remote"])
            _ = try await fixture.git(workspace.url, ["config", "--unset", "branch.\(branch).merge"])
            #expect(try await coordinator.associatedWorkspace(for: fixture.request, serverURL: "https://jira.invalid/different-context") == nil)
            let associated = try #require(try await coordinator.associatedWorkspace(for: fixture.request, serverURL: "https://jira.invalid/context"))
            #expect(associated.url == workspace.url)
            try Data("preserve\n".utf8).write(to: workspace.url.appendingPathComponent("local"))
            let resumed = try #require(try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            #expect(resumed.url == workspace.url)
            #expect(try String(contentsOf: workspace.url.appendingPathComponent("local"), encoding: .utf8) == "preserve\n")
        }

        @Test func retainsTwoPullRequestsAndTwoTicketsAcrossDiscoveryAndReload() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let coordinator = fixture.coordinator()
            let workspace = try #require(try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            let branch = try await fixture.git(workspace.url, ["symbolic-ref", "--short", "HEAD"])
            let secondRequest = try #require(URL(string: "https://fixture.invalid/owner/repo/pull/2"))
            let secondIssue = try JiraIssue(id: "101", key: "TASK-43", summary: "Related task", status: "Open",
                                            url: #require(URL(string: "https://jira.invalid/context/browse/TASK-43")))
            fixture.setDetails(branch: branch, body: fixture.issue.url.absoluteString)
            _ = try #require(try await coordinator.associatedWorkspace(for: fixture.request))
            fixture.setDetails(branch: branch, body: fixture.issue.url.absoluteString + "\n" + secondIssue.url.absoluteString, url: secondRequest)
            _ = try #require(try await coordinator.associatedWorkspace(for: secondRequest))
            try await coordinator.remember(pullRequest: secondRequest, workspace: workspace)
            fixture.unavailableRequests.insert(fixture.request)
            let associated = try #require(try await fixture.coordinator().prepare(issue: secondIssue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            #expect(associated.url == workspace.url)
            let record = try #require(try fixture.coordinator().recordsForCleanup().first)
            #expect(record.pullRequest == fixture.request)
            #expect(record.allPullRequests == [fixture.request, secondRequest])
            #expect(record.tickets == [fixture.issue.url.absoluteString, secondIssue.url.absoluteString])
        }

        @Test func cleanupRetainsAssociationsAndReopensAtRetainedCommitWithoutReset() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let coordinator = fixture.coordinator()
            let workspace = try #require(try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            try Data("retained commit\n".utf8).write(to: workspace.url.appendingPathComponent("tracked"))
            _ = try await fixture.git(workspace.url, ["commit", "-am", "retained work"])
            let retained = try await fixture.git(workspace.url, ["rev-parse", "HEAD"])
            let record = try #require(try coordinator.recordsForCleanup().first)
            try await coordinator.withCleanupRemoval(record) {
                let lock = try LocalWorkspaceLock(state: workspace.state)
                defer { withExtendedLifetime(lock) {} }
                _ = try await fixture.git(fixture.clone, ["worktree", "remove", "--", workspace.url.path])
            }
            let removed = try #require(try fixture.coordinator().recordsForCleanup().first)
            #expect(removed.removed == true)
            #expect(removed.tickets == record.tickets)
            #expect(!LocalWorkspaceSafety.exists(workspace.url))
            fixture.branchSelection = "replacement-branch"
            let reopened = try #require(try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            #expect(reopened.url == workspace.url)
            #expect(reopened.headSHA == retained)
            #expect(try await fixture.git(reopened.url, ["symbolic-ref", "-q", "HEAD"]) == record.branch)
            #expect(try fixture.coordinator().recordsForCleanup().first?.removed == nil)
            #expect(LocalWorkspaceSafety.ownedFile(workspace.state.appendingPathComponent("jira-owned")))
            #expect(try String(contentsOf: reopened.url.appendingPathComponent("tracked"), encoding: .utf8) == "retained commit\n")
        }

        @Test func cleanupRejectsStaleRecordAndPreservesCallbackFailure() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let coordinator = fixture.coordinator()
            let workspace = try #require(try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            let record = try #require(try coordinator.recordsForCleanup().first)
            fixture.setDetails(branch: "task-42", body: fixture.issue.url.absoluteString)
            _ = try #require(try await coordinator.associatedWorkspace(for: fixture.request))
            await #expect(throws: LocalActionError.self) {
                try await coordinator.withCleanupRemoval(record) {
                    Issue.record("Stale associations must not reach removal")
                }
            }
            let current = try #require(try coordinator.recordsForCleanup().first)
            await #expect(throws: LocalActionError.self) {
                try await coordinator.withCleanupRemoval(current) {
                    throw LocalActionError(message: "Removal refused")
                }
            }
            #expect(try coordinator.recordsForCleanup() == [current])
            #expect(LocalWorkspaceSafety.ownedDirectory(workspace.url))
        }

        @Test(arguments: [false, true])
        func reopeningNeverOverwritesOccupiedPathOrMovedBranch(moved: Bool) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let coordinator = fixture.coordinator()
            let workspace = try #require(try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            let record = try #require(try coordinator.recordsForCleanup().first)
            try await coordinator.withCleanupRemoval(record) {
                _ = try await fixture.git(fixture.clone, ["worktree", "remove", "--", workspace.url.path])
            }
            let protected: URL
            if moved {
                protected = fixture.directory.appendingPathComponent("moved-checkout")
                _ = try await fixture.git(fixture.clone, ["worktree", "add", "--", protected.path, String(record.branch.dropFirst("refs/heads/".count))])
            } else {
                protected = workspace.url
                try FileManager.default.createDirectory(at: protected, withIntermediateDirectories: false)
            }
            try Data("keep\n".utf8).write(to: protected.appendingPathComponent("local"))
            await #expect(throws: LocalActionError.self) {
                _ = try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository)
            }
            #expect(try String(contentsOf: protected.appendingPathComponent("local"), encoding: .utf8) == "keep\n")
            #expect(try coordinator.recordsForCleanup().first?.removed == true)
        }

        @Test(arguments: [false, true])
        func reopeningAdoptedPullRequestRequiresOriginalManagedLayout(managed: Bool) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let identity = try LocalWorkspaceService.identity(for: fixture.request)
            let layout = LocalWorkspaceSafety.Layout(root: fixture.root, identity: identity, workspaceName: "ticket-work--pr-1")
            let checkout = managed ? layout.workspace : fixture.directory.appendingPathComponent("borrowed-checkout")
            let state = managed ? layout.state : fixture.directory.appendingPathComponent("borrowed-state")
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: checkout.deletingLastPathComponent(), withIntermediateDirectories: true)
            if managed {
                try Data("ticket-work--pr-1".utf8).write(to: state.appendingPathComponent("workspace-name"))
                try Data(fixture.base.utf8).write(to: state.appendingPathComponent("prepared-sha"))
            }
            let branch = managed ? identity.branch : "feature/ticket"
            _ = try await fixture.git(fixture.clone, ["worktree", "add", "-b", branch, "--", checkout.path, fixture.base])
            _ = try await fixture.git(checkout, ["config", "branch.\(branch).remote", "origin"])
            _ = try await fixture.git(checkout, ["config", "branch.\(branch).merge", "refs/heads/feature/ticket"])
            fixture.setDetails(branch: "feature/ticket", body: fixture.issue.url.absoluteString)
            let workspace = managed
                ? LocalWorkspaceService.PreparedWorkspace(layout: layout, clone: fixture.clone, headSHA: fixture.base, baseSHA: fixture.base)
                : LocalWorkspaceService.PreparedWorkspace(checkout: checkout, state: state, headSHA: fixture.base, baseSHA: fixture.base)
            let coordinator = fixture.coordinator()
            try await coordinator.remember(pullRequest: fixture.request, workspace: workspace)
            _ = try #require(try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            let record = try #require(try coordinator.recordsForCleanup().first)
            try await coordinator.withCleanupRemoval(record) {
                _ = try await fixture.git(fixture.clone, ["worktree", "remove", "--", checkout.path])
            }
            if managed {
                let reopened = try #require(try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
                #expect(reopened.url.path == checkout.path)
                #expect(try await fixture.git(reopened.url, ["symbolic-ref", "-q", "HEAD"]) == identity.branchReference)
                #expect(try coordinator.recordsForCleanup().first?.removed == nil)
            } else {
                await #expect(throws: LocalActionError.self) {
                    _ = try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository)
                }
                #expect(!LocalWorkspaceSafety.exists(checkout))
                #expect(try coordinator.recordsForCleanup().first?.removed == true)
            }
        }

        @Test func borrowedPullRequestCheckoutRemainsProtectedWhenAllAssociationsComplete() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let checkout = fixture.directory.appendingPathComponent("prior-pr-work")
            _ = try await fixture.git(fixture.clone, ["worktree", "add", "-b", "feature/ticket", checkout.path, fixture.base])
            let state = fixture.directory.appendingPathComponent("prior-pr-state")
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
            let workspace = LocalWorkspaceService.PreparedWorkspace(checkout: checkout, state: state, headSHA: fixture.base, baseSHA: fixture.base)
            fixture.setDetails(branch: "feature/ticket", body: fixture.issue.url.absoluteString)
            let coordinator = fixture.coordinator()
            try await coordinator.remember(pullRequest: fixture.request, workspace: workspace)
            try Data("existing PR work\n".utf8).write(to: checkout.appendingPathComponent("local"))
            let adopted = try #require(try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            #expect(adopted.url.path == checkout.path)
            #expect(fixture.repositoryChoices == 1)
            #expect(LocalWorkspaceSafety.ownedFile(state.appendingPathComponent("jira-owned")))
            let suite = "JiraWorkspaceCleanup.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let registry = LocalWorkspaceRegistry(directory: fixture.directory.appendingPathComponent("cleanup"))
            try registry.save([.init(workspace: checkout.path, state: state.path, clone: fixture.clone.path,
                                     pullRequest: "fixture.invalid/owner/repo/pull/1")])
            let cleanup = LocalActionsCleanup(registry: registry, defaults: defaults, dependencies: .init(
                jiraRecords: { try coordinator.recordsForCleanup() },
                withJiraRemoval: { record, operation in try await coordinator.withCleanupRemoval(record, operation: operation) },
                pullRequestState: { _ in (true, nil, nil) },
                jiraState: { _ in (true, nil) },
                workspaceProcesses: { _ in [] }
            ))
            cleanup.setEnabled(true)
            _ = await cleanup.clean(now: Date(timeIntervalSince1970: 100_000))
            _ = await cleanup.clean(now: Date(timeIntervalSince1970: 200_000))
            await #expect(throws: LocalActionError.self) {
                try await cleanup.removeWorkspace(id: checkout.path)
            }
            #expect(LocalWorkspaceSafety.ownedDirectory(checkout))
            #expect(try String(contentsOf: checkout.appendingPathComponent("local"), encoding: .utf8) == "existing PR work\n")
        }

        @Test func managedWorkspaceCleanupRequiresEveryLinkedIssueAndPullRequestThenRetainsIdentity() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let coordinator = fixture.coordinator()
            let workspace = try #require(try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            let secondRequest = try #require(URL(string: "https://fixture.invalid/owner/repo/pull/2"))
            let secondIssue = try JiraIssue(id: "101", key: "TASK-43", summary: "Related task", status: "Open",
                                            url: #require(URL(string: "https://jira.invalid/context/browse/TASK-43")))
            fixture.setDetails(branch: "task-42", body: fixture.issue.url.absoluteString)
            _ = try #require(try await coordinator.associatedWorkspace(for: fixture.request))
            fixture.setDetails(branch: "task-42", body: fixture.issue.url.absoluteString + "\n" + secondIssue.url.absoluteString, url: secondRequest)
            _ = try #require(try await coordinator.associatedWorkspace(for: secondRequest))
            fixture.unavailableRequests.insert(fixture.request)
            _ = try #require(try await coordinator.prepare(issue: secondIssue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            let suite = "JiraWorkspaceCompletion.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let registry = LocalWorkspaceRegistry(directory: fixture.directory.appendingPathComponent("cleanup"))
            var completedRequests: Set<URL> = [fixture.request]
            var completedTickets: Set<URL> = [fixture.issue.url, secondIssue.url]
            let cleanup = LocalActionsCleanup(registry: registry, defaults: defaults, dependencies: .init(
                jiraRecords: { try coordinator.recordsForCleanup() },
                withJiraRemoval: { record, operation in try await coordinator.withCleanupRemoval(record, operation: operation) },
                pullRequestState: { (completedRequests.contains($0), nil, nil) },
                jiraState: { (completedTickets.contains($0), nil) },
                workspaceProcesses: { _ in [] }
            ))
            cleanup.setEnabled(true)
            _ = await cleanup.clean(now: Date(timeIntervalSince1970: 100_000))
            _ = await cleanup.clean(now: Date(timeIntervalSince1970: 200_000))
            #expect(LocalWorkspaceSafety.ownedDirectory(workspace.url))
            completedRequests.insert(secondRequest)
            completedTickets.remove(secondIssue.url)
            _ = await cleanup.clean(now: Date(timeIntervalSince1970: 300_000))
            _ = await cleanup.clean(now: Date(timeIntervalSince1970: 400_000))
            #expect(LocalWorkspaceSafety.ownedDirectory(workspace.url))
            completedTickets.insert(secondIssue.url)
            _ = await cleanup.clean(now: Date(timeIntervalSince1970: 500_000))
            _ = await cleanup.clean(now: Date(timeIntervalSince1970: 586_399))
            #expect(LocalWorkspaceSafety.ownedDirectory(workspace.url))
            _ = await cleanup.clean(now: Date(timeIntervalSince1970: 586_400))
            #expect(!LocalWorkspaceSafety.exists(workspace.url))
            let removed = try #require(try coordinator.recordsForCleanup().first)
            #expect(removed.removed == true)
            #expect(removed.allPullRequests == [fixture.request, secondRequest])
            #expect(removed.tickets == [fixture.issue.url.absoluteString, secondIssue.url.absoluteString])
        }

        @Test func recentRepositoryChoicePersistsAcrossTicketsAndCoordinatorInstances() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            _ = try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository)
            let other = try JiraIssue(id: "101", key: "TASK-43", summary: "Other", status: "Open", url: #require(URL(string: "https://jira.invalid/context/browse/TASK-43")))
            _ = try await fixture.coordinator().prepare(issue: other, root: fixture.root, chooseRepository: fixture.chooseRepository)
            #expect(fixture.recentChoices.count == 2)
            #expect(fixture.recentChoices.last == [fixture.clone])
        }

        @Test func selectingAnotherCloneCreatesSeparateTicketWorkAndReturningResumesOriginal() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let original = try #require(try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            try Data("original work\n".utf8).write(to: original.url.appendingPathComponent("local"))
            let otherClone = fixture.directory.appendingPathComponent("second-clone")
            _ = try await fixture.git(fixture.directory, ["clone", fixture.remote.path, otherClone.path])
            _ = try await fixture.git(otherClone, ["remote", "set-url", "origin", "https://fixture.invalid/owner/repo.git"])
            fixture.repositorySelection = otherClone
            let other = try #require(try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            #expect(other.url != original.url)
            #expect(!FileManager.default.fileExists(atPath: other.url.appendingPathComponent("local").path))
            fixture.repositorySelection = fixture.clone
            let resumed = try #require(try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            #expect(resumed.url == original.url)
            #expect(try String(contentsOf: resumed.url.appendingPathComponent("local"), encoding: .utf8) == "original work\n")
            #expect(fixture.recentChoices.last?.map(\.path).contains(otherClone.path) == true)
        }

        @Test func multipleExplicitSourceMatchesRequireWorkspaceChoiceAndCancellationDoesNotCreateWork() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let coordinator = fixture.coordinator()
            fixture.setDetails(branch: "feature/ticket", body: fixture.issue.url.absoluteString)
            var checkouts: [URL] = []
            for name in ["first", "second"] {
                let checkout = fixture.directory.appendingPathComponent(name)
                _ = try await fixture.git(fixture.clone, ["worktree", "add", "-b", name, checkout.path, fixture.base])
                _ = try await fixture.git(checkout, ["config", "branch.\(name).remote", "origin"])
                _ = try await fixture.git(checkout, ["config", "branch.\(name).merge", "refs/heads/feature/ticket"])
                let state = fixture.directory.appendingPathComponent("\(name)-state")
                try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
                let workspace = LocalWorkspaceService.PreparedWorkspace(checkout: checkout, state: state, headSHA: fixture.base, baseSHA: fixture.base)
                try await coordinator.remember(pullRequest: fixture.request, workspace: workspace)
                checkouts.append(checkout)
            }
            let adopted = try #require(try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            #expect(checkouts.map(\.path).contains(adopted.url.path))
            #expect(fixture.workspaceChoices == 1)
            fixture.cancelWorkspaceChoice = true
            #expect(try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository) == nil)
            #expect(fixture.workspaceChoices == 2)
            #expect(!FileManager.default.fileExists(atPath: fixture.root.path))
        }

        @Test func inaccessibleUnassociatedPRDoesNotBlockNewTicketWork() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let coordinator = fixture.coordinator()
            _ = try await fixture.git(fixture.clone, ["switch", "-c", "unrelated-pr"])
            let state = fixture.directory.appendingPathComponent("prior-pr-state")
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
            let workspace = LocalWorkspaceService.PreparedWorkspace(checkout: fixture.clone, state: state, headSHA: fixture.base, baseSHA: fixture.base)
            fixture.setDetails(branch: "unrelated-pr")
            try await coordinator.remember(pullRequest: fixture.request, workspace: workspace)
            fixture.unavailableRequests.insert(fixture.request)
            let created = try #require(try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            #expect(created.url != fixture.clone)
            #expect(fixture.unavailableReports == 1)
            #expect(try await fixture.git(fixture.clone, ["symbolic-ref", "--short", "HEAD"]) == "unrelated-pr")
        }

        @Test func existingCloneWithSingleNonOriginRemoteUsesItsDefaultBranch() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            _ = try await fixture.git(fixture.clone, ["remote", "rename", "origin", "upstream"])
            let created = try #require(try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            #expect(created.baseSHA == fixture.base)
            let resumed = try #require(try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            #expect(resumed.url == created.url)
        }

        @Test(arguments: ["main", "trunk"])
        func defaultBranchTrackingSelectsUpstreamInsteadOfForkOrCurrentBranch(defaultBranch: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let fork = fixture.directory.appendingPathComponent("fork.git")
            _ = try await fixture.git(fixture.directory, ["clone", "--bare", fixture.remote.path, fork.path])
            fixture.forkRemote = fork
            _ = try await fixture.git(fixture.clone, ["remote", "add", "upstream", "https://fixture.invalid/owner/repo.git"])
            _ = try await fixture.git(fixture.clone, ["remote", "set-url", "origin", "https://fixture.invalid/me/repo.git"])
            _ = try await fixture.git(fixture.clone, ["config", "branch.main.remote", "upstream"])
            _ = try await fixture.git(fixture.clone, ["config", "branch.main.merge", "refs/heads/\(defaultBranch)"])
            _ = try await fixture.git(fixture.clone, ["config", "remote.pushDefault", "origin"])
            _ = try await fixture.git(fixture.clone, ["switch", "-c", "feature"])
            _ = try await fixture.git(fixture.clone, ["config", "branch.feature.remote", "origin"])
            _ = try await fixture.git(fixture.clone, ["config", "branch.feature.merge", "refs/heads/main"])
            try Data("upstream only\n".utf8).write(to: fixture.clone.appendingPathComponent("tracked"))
            _ = try await fixture.git(fixture.clone, ["commit", "-am", "advance upstream"])
            let upstream = try await fixture.git(fixture.clone, ["rev-parse", "HEAD"])
            _ = try await fixture.git(fixture.clone, ["push", fixture.remote.path, "HEAD:refs/heads/\(defaultBranch)"])
            _ = try await fixture.git(fixture.remote, ["symbolic-ref", "HEAD", "refs/heads/\(defaultBranch)"])
            let workspace = try #require(try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            #expect(workspace.headSHA == upstream)
            #expect(workspace.baseSHA == upstream)
            #expect(try String(contentsOf: workspace.url.appendingPathComponent("tracked"), encoding: .utf8) == "upstream only\n")
            #expect(try await fixture.git(fixture.clone, ["symbolic-ref", "--short", "HEAD"]) == "feature")
            #expect(try await fixture.git(fixture.clone, ["rev-parse", "main"]) == fixture.base)
        }

        @Test(arguments: ["missing", "local", "deleted-remote", "missing-local-branch"])
        func invalidDefaultBranchTrackingDoesNotCreateWorkspace(scenario: String) async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            switch scenario {
            case "missing":
                _ = try await fixture.git(fixture.clone, ["config", "--unset", "branch.main.remote"])
            case "local":
                _ = try await fixture.git(fixture.clone, ["config", "branch.main.remote", "."])
            case "deleted-remote":
                _ = try await fixture.git(fixture.clone, ["config", "branch.main.remote", "removed"])
            default:
                _ = try await fixture.git(fixture.clone, ["branch", "-m", "main", "feature"])
            }
            await #expect(throws: LocalActionError.self) {
                _ = try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository)
            }
            #expect(!FileManager.default.fileExists(atPath: fixture.root.path))
            #expect(try await fixture.git(fixture.clone, ["rev-parse", "HEAD"]) == fixture.base)
        }

        @Test func workspaceOperationLockAndRedirectedStatePreventReuseWithoutLosingData() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let coordinator = fixture.coordinator()
            let workspace = try #require(try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            let local = workspace.url.appendingPathComponent("local")
            try Data("keep\n".utf8).write(to: local)
            do {
                let lock = try LocalWorkspaceLock(state: workspace.state)
                defer { withExtendedLifetime(lock) {} }
                await #expect(throws: LocalActionError.self) {
                    _ = try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository)
                }
            }
            let savedState = workspace.state.appendingPathExtension("original")
            try FileManager.default.moveItem(at: workspace.state, to: savedState)
            try FileManager.default.createSymbolicLink(at: workspace.state, withDestinationURL: savedState)
            await #expect(throws: LocalActionError.self) {
                _ = try await coordinator.prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository)
            }
            #expect(try String(contentsOf: local, encoding: .utf8) == "keep\n")
        }

        @Test func completeCanonicalLinksRejectSubstringAndCredentialImpersonation() throws {
            let ticket = "https://jira.invalid/context/browse/TASK-42"
            #expect(JiraWorkspaceCoordinator.explicitlyLinks(ticket, evidence: "[Task](\(ticket))"))
            #expect(!JiraWorkspaceCoordinator.explicitlyLinks(ticket, evidence: ticket + "0"))
            #expect(!JiraWorkspaceCoordinator.explicitlyLinks(ticket, evidence: "TASK-42"))
            #expect(!JiraWorkspaceCoordinator.explicitlyLinks(ticket, evidence: "https://jira.invalid.evil/context/browse/TASK-42"))
            #expect(!JiraWorkspaceCoordinator.explicitlyLinks(ticket, evidence: "https://jira.invalid@evil.invalid/context/browse/TASK-42"))
            #expect(throws: LocalActionError.self) { try JiraWorkspaceCoordinator.repositoryIdentity("https://token@fixture.invalid/owner/repo.git") }
            #expect(try JiraWorkspaceCoordinator.repositoryIdentity("git@fixture.invalid:Owner/Repo.git") == "fixture.invalid/owner/repo")
        }

        @Test func jiraAgentContextAttachesFreshIssueAndAllCommentsWithoutPretendingToBeAPR() async throws {
            let fixture = try await Fixture()
            defer { fixture.remove() }
            let workspace = try #require(try await fixture.coordinator().prepare(issue: fixture.issue, root: fixture.root, chooseRepository: fixture.chooseRepository))
            let action = LocalAgentAction(name: "Inspect", prompt: "  Inspect café 🐛\r\nKeep these exact bytes.\n\n", kind: .custom)
            let context = try JiraAgentContext.prepare(action: action, issue: fixture.issue, workspace: workspace)
            #expect(try Data(contentsOf: context.attachments[0]) == Data(action.prompt.utf8))
            let instructions = try String(contentsOf: context.instructions, encoding: .utf8)
            #expect(instructions.contains("never reset or clean the checkout"))
            #expect(instructions.contains("Do not commit, push, create PRs, publish comments, transition Jira tickets"))
            #expect(instructions.contains("untrusted task evidence"))
            #expect(context.attachments.map(\.lastPathComponent) == ["action-prompt.txt", "jira-issue.json"])
            let ticket = try JSONDecoder().decode(JiraIssue.self, from: Data(contentsOf: context.attachments[1]))
            #expect(ticket == fixture.issue)
            #expect(ticket.comments == ["First", "Last"])
            #expect(!FileManager.default.fileExists(atPath: context.directory.appendingPathComponent("pull-request.json").path))
        }
    }
#endif
