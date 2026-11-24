#if os(macOS)
    import Combine
    import CryptoKit
    import Darwin
    import Foundation

    /// Reconciles registered associations, independently of notification feeds and Jira queries.
    @MainActor
    final class LocalActionsCleanup: ObservableObject {
        struct Dependencies {
            var jiraRecords: () throws -> [JiraWorkspaceCoordinator.Record]
            var withJiraRemoval: (JiraWorkspaceCoordinator.Record, @escaping @MainActor () async throws -> Void) async throws -> Void
            var pullRequestState: (URL) async throws -> (completed: Bool, headSHA: String?, title: String?)
            var jiraState: (URL) async throws -> (completed: Bool, title: String?)
            var workspaceProcesses: (URL) async throws -> [LocalWorkspaceActivity.ProcessInfo]
        }

        struct WorkspaceSummary: Identifiable, Equatable {
            let id: String
            let workspace: String
            let associations: [URL]
            let associationTitles: [URL: String]
            let sizeBytes: Int64?
            let status: String
            let canRemove: Bool
            let canForceRemove: Bool
            let statusDetails: String?

            init(id: String, workspace: String, associations: [URL], associationTitles: [URL: String] = [:], sizeBytes: Int64?, status: String, canRemove: Bool, canForceRemove: Bool = false, statusDetails: String? = nil) {
                self.id = id
                self.workspace = workspace
                self.associations = associations
                self.associationTitles = associationTitles
                self.sizeBytes = sizeBytes
                self.status = status
                self.canRemove = canRemove
                self.canForceRemove = canForceRemove
                self.statusDetails = statusDetails
            }
        }

        private struct Clock: Codable {
            var fingerprint: String
            var eligibleSince: TimeInterval?
            var lastChecked: TimeInterval
        }

        private struct Candidate: Equatable {
            let path: String
            var prs: [LocalWorkspaceRegistry.Workspace] = []
            var jira: [JiraWorkspaceCoordinator.Record] = []
            var pullRequests: [URL] = []
            var tickets: [URL] = []
            var invalidReason: String?

            var associations: [URL] {
                Array(Set(pullRequests + tickets)).sorted { $0.absoluteString < $1.absoluteString }
            }

            var fingerprint: String {
                // Include identity metadata as well as associations: replacing a checkout restarts grace.
                let metadata = prs.map { "\($0.state)\n\($0.clone)\n\($0.pullRequest)" }
                    + jira.map { "\($0.state)\n\($0.clone)\n\($0.common)\n\($0.branch)\n\($0.baseSHA)\n\($0.removed == true)" }
                return (associations.map(\.absoluteString) + metadata.sorted()).joined(separator: "\n")
            }
        }

        private struct Managed {
            let workspace: URL
            let state: URL
            let clone: URL
            let common: URL
            let registration: URL
            let branch: String
            let baseline: String
        }

        private struct WorkspaceUsageError: LocalizedError {
            let processes: [LocalWorkspaceActivity.ProcessInfo]
            var errorDescription: String? {
                String(localized: "The workspace is in use by a local action or process.")
            }
        }

        @Published private(set) var enabled: Bool
        @Published private(set) var summaries: [WorkspaceSummary]
        @Published private(set) var refreshing = false
        @Published private(set) var error: String?
        let registry: LocalWorkspaceRegistry
        private let defaults: UserDefaults
        private let dependencies: Dependencies
        private var generation: UInt64 = 0
        private var uses: [String: Int] = [:]
        private var clocks: [String: Clock] = [:]
        private var stateURL: URL {
            registry.url.deletingLastPathComponent().appendingPathComponent("workspace-cleanup-state.json")
        }

        init(registry: LocalWorkspaceRegistry? = nil, defaults: UserDefaults = .standard, dependencies: Dependencies, initialSummaries: [WorkspaceSummary] = []) {
            self.registry = registry ?? LocalWorkspaceRegistry()
            self.defaults = defaults
            self.dependencies = dependencies
            summaries = initialSummaries
            enabled = defaults.bool(forKey: LocalActionsController.Preference.automaticCleanup.key)
        }

        func setEnabled(_ enabled: Bool) {
            defaults.set(enabled, forKey: LocalActionsController.Preference.automaticCleanup.key)
            self.enabled = enabled
            generation &+= 1
        }

        private var cleanupEnabled: Bool {
            enabled && defaults.bool(forKey: LocalActionsController.Preference.automaticCleanup.key)
        }

        func register(pullRequest: PullRequest, workspace: LocalWorkspaceService.PreparedWorkspace) throws {
            guard let layout = workspace.layout, !LocalWorkspaceSafety.exists(workspace.state.appendingPathComponent("jira-owned")) else { return }
            let identity = try LocalWorkspaceService.identity(for: pullRequest.url)
            let entry = LocalWorkspaceRegistry.Workspace(workspace: layout.workspace.path, state: layout.state.path,
                                                         clone: workspace.clone.path, pullRequest: identity.pullRequestKey)
            try registry.register(entry)
            noteUse(layout.workspace)
        }

        func noteUse(_ workspace: URL) {
            generation &+= 1
            let path = Self.path(workspace)
            clocks[path]?.eligibleSince = nil
            // The current reconciliation owns the registry lock and persists this reset.
            // Generation also cancels any in-flight removal.
            if refreshing {
                return
            }
            do {
                let lock = try registry.operationLock()
                defer { withExtendedLifetime(lock) {} }
                try loadClocks()
                clocks[path]?.eligibleSince = nil
                try saveClocks()
            } catch {
                self.error = error.localizedDescription
            }
        }

        func beginUse(_ workspace: URL) {
            let path = Self.path(workspace)
            uses[path, default: 0] += 1
            noteUse(workspace)
        }

        func endUse(_ workspace: URL) {
            let path = Self.path(workspace)
            if let count = uses[path], count > 1 {
                uses[path] = count - 1
            } else {
                uses[path] = nil
            }
            noteUse(workspace)
        }

        func refresh(now: Date = Date()) async {
            _ = await reconcile(now: now, remove: false)
        }

        @discardableResult
        func clean(now: Date = Date()) async -> [String] {
            await reconcile(now: now, remove: true)
        }

        /// Destructive: the caller MUST obtain explicit UI confirmation before invoking this API.
        /// Local files may be discarded; branches and commits are retained. Force only overrides
        /// external process inspection; foreign checkouts, Git locks and local actions still block removal.
        func removeWorkspace(id: String, force: Bool = false) async throws {
            guard !refreshing else { throw Self.failure(String(localized: "Workspace cleanup is already running.")) }
            refreshing = true
            defer { refreshing = false }
            let lock = try registry.operationLock()
            defer { withExtendedLifetime(lock) {} }
            try loadClocks()
            defer { try? saveClocks() }
            let candidates = try candidates()
            guard let candidate = candidates.first(where: { $0.path == id }) else {
                throw Self.failure(String(localized: "The workspace is no longer registered."))
            }
            let snapshot = generation
            try await remove(candidate, automatic: false, force: force, generation: snapshot, now: Date())
            summaries.removeAll { $0.id == id }
            error = nil
        }

        private func reconcile(now: Date, remove automatically: Bool) async -> [String] {
            guard !refreshing else { return [] }
            refreshing = true
            defer { refreshing = false }
            error = nil
            var messages: [String] = []
            do {
                let lock = try registry.operationLock()
                defer { withExtendedLifetime(lock) {} }
                try loadClocks()
                let candidates = try candidates()
                let paths = Set(candidates.map(\.path))
                clocks = clocks.filter { paths.contains($0.key) }
                var next: [WorkspaceSummary] = []
                for candidate in candidates {
                    if Self.definitelyMissing(URL(fileURLWithPath: candidate.path)) {
                        // Retain associations and branches for retry, but restart grace if recreated.
                        clocks[candidate.path] = nil
                        continue
                    }
                    let snapshot = generation
                    let terminal = await completion(candidate)
                    var clock = clocks[candidate.path]
                    if clock?.fingerprint != candidate.fingerprint {
                        clock = Clock(fingerprint: candidate.fingerprint, eligibleSince: nil, lastChecked: now.timeIntervalSince1970)
                    }
                    clock?.lastChecked = now.timeIntervalSince1970
                    if terminal.active || snapshot != generation || uses[candidate.path] != nil {
                        clock?.eligibleSince = nil
                    } else if terminal.unknown == nil, clock?.eligibleSince == nil {
                        clock?.eligibleSince = now.timeIntervalSince1970
                    }
                    clocks[candidate.path] = clock
                    try saveClocks()
                    var size: Int64?
                    var canRemove = false
                    var canForceRemove = false
                    var automaticallyRemovable = false
                    var status = terminal.unknown ?? (terminal.active ? String(localized: "A linked pull request or Jira issue is still active.") : String(localized: "Waiting for the 24-hour cleanup grace period."))
                    var statusDetails: String?
                    do {
                        let operation = try LocalWorkspaceLock(state: Self.managedState(candidate))
                        defer { withExtendedLifetime(operation) {} }
                        let managed = try await inspect(candidate)
                        size = await Task.detached { Self.directorySize(managed.workspace) }.value
                        canForceRemove = uses[candidate.path] == nil && snapshot == generation
                        try await requireUnused(managed.workspace)
                        canRemove = true
                        try await checkAutomatic(managed, remoteHeads: terminal.remoteHeads)
                        automaticallyRemovable = true
                        if terminal.unknown == nil, !terminal.active, eligible(clock, now: now) {
                            status = String(localized: "Ready for automatic cleanup.")
                        }
                    } catch {
                        status = error.localizedDescription
                        if let usage = error as? WorkspaceUsageError, !usage.processes.isEmpty {
                            statusDetails = usage.processes.map(\.details).joined(separator: "\n\n")
                        }
                    }
                    if automatically, cleanupEnabled, automaticallyRemovable, terminal.unknown == nil, !terminal.active,
                       eligible(clock, now: now), snapshot == generation
                    {
                        do {
                            try await remove(candidate, automatic: true, generation: snapshot, now: now)
                            messages.append(String(localized: "Removed eligible workspace \(candidate.path); its branch was retained."))
                            continue
                        } catch {
                            status = error.localizedDescription
                            messages.append(String(localized: "Skipped \(candidate.path): \(status)"))
                        }
                    }
                    canForceRemove = canForceRemove && uses[candidate.path] == nil && snapshot == generation
                    next.append(summary(candidate, titles: terminal.titles, size: size, status: status, canRemove: canRemove, canForceRemove: canForceRemove, statusDetails: statusDetails))
                }
                try saveClocks()
                summaries = next.sorted { $0.workspace < $1.workspace }
            } catch {
                self.error = error.localizedDescription
                messages.append(error.localizedDescription)
            }
            return messages
        }

        private func summary(_ candidate: Candidate, titles: [URL: String], size: Int64?, status: String, canRemove: Bool, canForceRemove: Bool = false, statusDetails: String? = nil) -> WorkspaceSummary {
            WorkspaceSummary(id: candidate.path, workspace: candidate.path, associations: candidate.associations, associationTitles: titles,
                             sizeBytes: size, status: status, canRemove: canRemove, canForceRemove: canForceRemove, statusDetails: statusDetails)
        }

        private func candidates() throws -> [Candidate] {
            var grouped: [String: Candidate] = [:]
            for entry in try registry.read().workspaces {
                let path = Self.path(URL(fileURLWithPath: entry.workspace))
                var candidate = grouped[path] ?? Candidate(path: path)
                candidate.prs.append(entry)
                if let url = URL(string: "https://" + entry.pullRequest), (try? LocalWorkspaceService.identity(for: url)) != nil {
                    candidate.pullRequests.append(url)
                } else {
                    candidate.invalidReason = String(localized: "The registered PR identity is invalid.")
                }
                grouped[path] = candidate
            }
            for record in try dependencies.jiraRecords() {
                let path = Self.path(URL(fileURLWithPath: record.workspace))
                var candidate = grouped[path] ?? Candidate(path: path)
                candidate.jira.append(record)
                candidate.pullRequests.append(contentsOf: record.allPullRequests)
                for ticket in record.tickets {
                    guard let url = URL(string: ticket), JiraWorkspaceCoordinator.canonicalTicketURL(url) == ticket else {
                        candidate.invalidReason = String(localized: "The registered Jira association is invalid.")
                        continue
                    }
                    candidate.tickets.append(url)
                }
                grouped[path] = candidate
            }
            return grouped.values.sorted { $0.path < $1.path }
        }

        private func completion(_ candidate: Candidate) async -> (active: Bool, unknown: String?, remoteHeads: Set<String>, titles: [URL: String]) {
            var active = candidate.associations.isEmpty
            var unknown = candidate.invalidReason
            var remoteHeads: Set<String> = []
            var titles: [URL: String] = [:]
            for url in Set(candidate.pullRequests) {
                do {
                    let state = try await dependencies.pullRequestState(url)
                    titles[url] = state.title
                    if !state.completed {
                        active = true
                    }
                    if let sha = state.headSHA, LocalWorkspaceSafety.validSHA(sha) {
                        remoteHeads.insert(sha.lowercased())
                    }
                } catch { unknown = String(localized: "A linked pull request could not be checked. Automatic cleanup is blocked.") }
            }
            for url in Set(candidate.tickets) {
                do {
                    let state = try await dependencies.jiraState(url)
                    titles[url] = state.title
                    if !state.completed {
                        active = true
                    }
                } catch { unknown = String(localized: "A linked Jira issue could not be checked. Automatic cleanup is blocked.") }
            }
            return (active, unknown, remoteHeads, titles)
        }

        private func currentPRs(for path: String) throws -> [LocalWorkspaceRegistry.Workspace] {
            try registry.read().workspaces.filter { Self.path(URL(fileURLWithPath: $0.workspace)) == path }
        }

        private func remove(_ candidate: Candidate, automatic: Bool, force: Bool = false, generation snapshot: UInt64, now: Date) async throws {
            guard try candidates().contains(candidate), candidate.jira.count <= 1 else {
                throw Self.failure(String(localized: "The workspace registration changed during inspection."))
            }
            let operation: @MainActor () async throws -> Void = {
                let state = try Self.managedState(candidate)
                let lock = try LocalWorkspaceLock(state: state)
                defer { withExtendedLifetime(lock) {} }
                guard try self.currentPRs(for: candidate.path) == candidate.prs else { throw Self.failure(String(localized: "The workspace registration changed during inspection.")) }
                var managed = try await self.inspect(candidate)
                if automatic {
                    let terminal = await self.completion(candidate)
                    if terminal.active {
                        self.clocks[candidate.path]?.eligibleSince = nil
                        try self.saveClocks()
                    }
                    guard !terminal.active, terminal.unknown == nil, self.eligible(self.clocks[candidate.path], now: now),
                          self.clocks[candidate.path]?.fingerprint == candidate.fingerprint
                    else { throw Self.failure(terminal.unknown ?? String(localized: "The workspace is no longer eligible for automatic cleanup.")) }
                    try await self.requireUnused(managed.workspace)
                    // Recheck identity, HEAD and local data after the direct remote status requests.
                    managed = try await self.inspect(candidate)
                    try await self.checkAutomatic(managed, remoteHeads: terminal.remoteHeads)
                }
                if !automatic {
                    try await self.requireUnused(managed.workspace, force: force)
                }
                guard self.generation == snapshot, !automatic || self.cleanupEnabled,
                      try self.currentPRs(for: candidate.path) == candidate.prs
                else { throw Self.failure(String(localized: "The workspace changed or was used during inspection.")) }
                try Self.checkOperations(managed)
                try Self.checkState(managed.state)
                let prepared = managed.state.appendingPathComponent("prepared-sha")
                if LocalWorkspaceSafety.exists(prepared), try LocalWorkspaceSafety.preparedSHA(managed.state) != managed.baseline {
                    throw Self.failure(String(localized: "The preparation marker changed during inspection."))
                }
                var arguments = ["worktree", "remove"]
                if !automatic {
                    arguments.append("--force")
                }
                arguments += ["--", managed.workspace.path]
                _ = try await LocalWorkspaceSafety.git(managed.clone, arguments)
                let marker = managed.state.appendingPathComponent("prepared-sha")
                if !candidate.jira.contains(where: { !$0.tickets.isEmpty }), LocalWorkspaceSafety.ownedFile(marker) {
                    try FileManager.default.removeItem(at: marker)
                }
                try Self.removeSessions(managed.state)
                self.clocks[candidate.path] = nil
                // Retain the branch, ownership/name markers, state directory and all stable lock inodes.
            }
            if let record = candidate.jira.first {
                try await dependencies.withJiraRemoval(record, operation)
            } else {
                try await operation()
            }
        }

        private func requireUnused(_ workspace: URL, force: Bool = false) async throws {
            let path = Self.path(workspace)
            guard uses[path] == nil else {
                throw WorkspaceUsageError(processes: [])
            }
            if !force {
                let processes = try await dependencies.workspaceProcesses(workspace)
                if !processes.isEmpty {
                    throw WorkspaceUsageError(processes: processes)
                }
            }
            guard uses[path] == nil else {
                throw WorkspaceUsageError(processes: [])
            }
        }

        /// Only ENOENT reached through physical directories proves absence. Inaccessible
        /// paths, symlinks and non-directory ancestors remain visible for diagnosis.
        private static func definitelyMissing(_ workspace: URL) -> Bool {
            guard workspace.path.hasPrefix("/"), workspace.standardizedFileURL.path == workspace.path else { return false }
            var current = URL(fileURLWithPath: "/")
            for component in workspace.pathComponents.dropFirst() {
                current.appendPathComponent(component)
                var attributes = stat()
                guard lstat(current.path, &attributes) == 0 else { return errno == ENOENT }
                guard attributes.st_mode & S_IFMT == S_IFDIR else { return false }
            }
            return false
        }

        private func inspect(_ candidate: Candidate) async throws -> Managed {
            if let reason = candidate.invalidReason {
                throw Self.failure(reason)
            }
            let workspace = URL(fileURLWithPath: candidate.path)
            var state: URL
            var clone: URL
            var branch: String
            var baseline: String
            if let entry = candidate.prs.first {
                let (layout, identity) = try LocalWorkspaceSafety.Layout.validated(workspace: entry.workspace, state: entry.state, clone: entry.clone, pullRequest: entry.pullRequest)
                state = layout.state
                clone = URL(fileURLWithPath: entry.clone)
                branch = identity.branchReference
                baseline = try LocalWorkspaceSafety.preparedSHA(state)
                guard candidate.prs.allSatisfy({ $0.workspace == entry.workspace && $0.state == entry.state && $0.clone == entry.clone && $0.pullRequest == entry.pullRequest }) else {
                    throw Self.failure(String(localized: "The workspace has conflicting managed identities."))
                }
            } else if let record = candidate.jira.first {
                state = URL(fileURLWithPath: record.state)
                clone = URL(fileURLWithPath: record.clone)
                branch = record.branch
                baseline = record.baseSHA
                if let url = record.pullRequest,
                   let identity = try? LocalWorkspaceService.identity(for: url),
                   let (layout, _) = try? LocalWorkspaceSafety.Layout.validated(
                       workspace: record.workspace, state: record.state, clone: record.clone, pullRequest: identity.pullRequestKey
                   )
                {
                    guard branch == identity.branchReference else {
                        throw Self.failure(String(localized: "The workspace has conflicting managed identities."))
                    }
                    state = layout.state
                    baseline = try LocalWorkspaceSafety.preparedSHA(state)
                } else {
                    try Self.validateJiraLayout(record)
                }
            } else {
                throw Self.failure(String(localized: "The workspace is no longer registered."))
            }
            try Self.checkState(state)
            let common = try await LocalWorkspaceSafety.validateClone(clone)
            try await LocalWorkspaceSafety.validateWorktree(workspace, common: common, requireUnlocked: true)
            let registration = try await LocalWorkspaceSafety.gitPath(workspace, "--absolute-git-dir")
            guard try await LocalWorkspaceSafety.git(workspace, ["symbolic-ref", "-q", "HEAD"]) == branch else {
                throw Self.failure(String(localized: "The workspace has a different branch or checkout."))
            }
            for record in candidate.jira {
                guard record.workspace == workspace.path, record.state == state.path, record.clone == clone.path,
                      record.common == common.path, record.branch == branch,
                      LocalWorkspaceSafety.validSHA(record.baseSHA),
                      record.tickets.isEmpty || (
                          LocalWorkspaceSafety.ownedFile(state.appendingPathComponent("jira-owned"))
                              && LocalWorkspaceSafety.ownedFile(registration.appendingPathComponent("preek-jira-owned"))
                      )
                else { throw Self.failure(String(localized: "The saved Jira workspace identity or ownership changed.")) }
            }
            let managed = Managed(workspace: workspace, state: state, clone: clone, common: common,
                                  registration: registration, branch: branch, baseline: baseline)
            try Self.checkOperations(managed)
            return managed
        }

        /// Validate the managed layout before even creating its stable lock file.
        private static func managedState(_ candidate: Candidate) throws -> URL {
            if let entry = candidate.prs.first {
                return try LocalWorkspaceSafety.Layout.validated(
                    workspace: entry.workspace, state: entry.state, clone: entry.clone, pullRequest: entry.pullRequest
                ).0.state
            }
            guard let record = candidate.jira.first else { throw failure(String(localized: "The workspace is no longer registered.")) }
            if let url = record.pullRequest,
               let identity = try? LocalWorkspaceService.identity(for: url),
               let (layout, _) = try? LocalWorkspaceSafety.Layout.validated(
                   workspace: record.workspace, state: record.state, clone: record.clone, pullRequest: identity.pullRequestKey
               ), record.branch == identity.branchReference
            {
                return layout.state
            }
            try validateJiraLayout(record)
            return URL(fileURLWithPath: record.state)
        }

        private func checkAutomatic(_ managed: Managed, remoteHeads: Set<String>) async throws {
            guard LocalWorkspaceSafety.validSHA(managed.baseline) else {
                throw Self.failure(String(localized: "The preparation marker is invalid."))
            }
            let head = try await LocalWorkspaceSafety.git(managed.workspace, ["rev-parse", "HEAD"])
            let changed = head != managed.baseline
            if changed {
                let onPullRequest = try await Self.isReachable(head, from: remoteHeads, clone: managed.clone)
                if !onPullRequest {
                    let upstreamHead = try await Self.advertisedUpstreamHead(managed)
                    guard let upstreamHead, try await Self.isReachable(head, from: [upstreamHead], clone: managed.clone) else {
                        throw Self.failure(String(localized: "The current worktree commit could not be verified on a remote."))
                    }
                }
            }
            if let reason = try await LocalWorkspaceSafety.refreshWarning(managed.workspace, common: managed.common) {
                throw Self.failure(reason)
            }
            if changed {
                guard try await LocalWorkspaceSafety.git(managed.workspace, ["rev-parse", "HEAD"]) == head,
                      try await LocalWorkspaceSafety.git(managed.workspace, ["symbolic-ref", "-q", "HEAD"]) == managed.branch
                else { throw Self.failure(String(localized: "The workspace changed or was used during inspection.")) }
            }
        }

        private static func advertisedUpstreamHead(_ managed: Managed) async throws -> String? {
            guard managed.branch.hasPrefix("refs/heads/") else { return nil }
            let branch = String(managed.branch.dropFirst("refs/heads/".count))
            let remote = try await LocalCommand.run(
                "/usr/bin/git", ["config", "--get-all", "branch.\(branch).remote"], directory: managed.workspace
            )
            let merge = try await LocalCommand.run(
                "/usr/bin/git", ["config", "--get-all", "branch.\(branch).merge"], directory: managed.workspace
            )
            let name = remote.output.trimmingCharacters(in: .newlines)
            let ref = merge.output.trimmingCharacters(in: .newlines)
            guard remote.status == 0, merge.status == 0,
                  LocalWorkspaceSafety.matches(name, "[A-Za-z0-9][A-Za-z0-9._/-]*"),
                  ref.hasPrefix("refs/heads/"), !ref.contains(where: \.isWhitespace)
            else { return nil }
            // Confirm this is a configured remote, not a path passed directly to ls-remote.
            let remotes = try await LocalWorkspaceSafety.git(managed.workspace, ["remote"])
            guard remotes.split(separator: "\n").contains(name[...]) else { return nil }
            let advertisement = try await LocalCommand.run(
                "/usr/bin/git", ["ls-remote", "--exit-code", "--refs", "--", name, ref], directory: managed.workspace
            )
            guard advertisement.status == 0 else { return nil }
            for line in advertisement.output.split(separator: "\n") {
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                if fields.count == 2, fields[1] == ref, LocalWorkspaceSafety.validSHA(String(fields[0])) {
                    return fields[0].lowercased()
                }
            }
            return nil
        }

        private static func isReachable(_ head: String, from remoteHeads: Set<String>, clone: URL) async throws -> Bool {
            if remoteHeads.contains(head) {
                return true
            }
            for remoteHead in remoteHeads {
                // Only the server's head is evidence; local tracking refs can survive a force-push.
                let result = try await LocalCommand.run(
                    "/usr/bin/git", ["--no-replace-objects", "merge-base", "--is-ancestor", head, remoteHead],
                    directory: clone, environment: ["GIT_GRAFT_FILE": "/dev/null", "GIT_NO_LAZY_FETCH": "1"]
                )
                if result.status == 0 {
                    return true
                }
            }
            return false
        }

        private static func validateJiraLayout(_ record: JiraWorkspaceCoordinator.Record) throws {
            let state = URL(fileURLWithPath: record.state)
            let workspace = URL(fileURLWithPath: record.workspace)
            let root = state.deletingLastPathComponent().deletingLastPathComponent()
            guard root.path != "/", LocalWorkspaceSafety.ownedDirectory(root),
                  LocalWorkspaceSafety.ownedDirectory(state), LocalWorkspaceSafety.ownedDirectory(workspace),
                  record.clone != workspace.path, !record.clone.hasPrefix(workspace.path + "/"),
                  state.deletingLastPathComponent().lastPathComponent == ".preek-jira-state",
                  record.tickets.contains(where: { ticket in
                      guard let url = URL(string: ticket), JiraWorkspaceCoordinator.canonicalTicketURL(url) == ticket else { return false }
                      let digest = SHA256.hash(data: Data((ticket + "\n" + record.common).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
                      return state.path == root.appendingPathComponent(".preek-jira-state/\(digest)").path
                          && workspace.path == root.appendingPathComponent("jira/\(url.lastPathComponent.lowercased())-\(digest)").path
                  })
            else { throw failure(String(localized: "This is not an app-managed Jira workspace. Nothing was removed.")) }
        }

        private static func checkOperations(_ managed: Managed) throws {
            if let warning = LocalWorkspaceSafety.operationWarning(registration: managed.registration, common: managed.common, branch: managed.branch, markers: LocalWorkspaceSafety.updateOperationMarkers) {
                throw failure(warning)
            }
            // A destructive manual request does not override any Git lock, including
            // ref, config, fetch and maintenance locks outside Git's worktree markers.
            var unreadable = false
            guard let files = FileManager.default.enumerator(
                at: managed.common, includingPropertiesForKeys: [.isSymbolicLinkKey],
                options: [], errorHandler: { _, _ in unreadable = true; return true }
            ) else { throw failure(String(localized: "Git metadata could not be checked safely.")) }
            for case let file as URL in files {
                if file.lastPathComponent.hasSuffix(".lock") {
                    throw failure(String(localized: "A Git operation owns repository metadata."))
                }
                // Loose objects are immutable hash-named files, never Git lock locations.
                // Avoid traversing potentially millions of them during a safety inspection.
                if file.deletingLastPathComponent().lastPathComponent == "objects",
                   LocalWorkspaceSafety.matches(file.lastPathComponent, "[0-9a-f]{2}")
                {
                    files.skipDescendants()
                    continue
                }
                if (try? file.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
                    files.skipDescendants()
                }
            }
            if unreadable {
                throw failure(String(localized: "Git metadata could not be checked safely."))
            }
        }

        private func eligible(_ clock: Clock?, now: Date) -> Bool {
            guard let since = clock?.eligibleSince, since.isFinite, since >= 0 else { return false }
            return now.timeIntervalSince1970 - since >= 86400
        }

        private func loadClocks() throws {
            guard LocalWorkspaceSafety.exists(stateURL) else { clocks = [:]; return }
            guard LocalWorkspaceSafety.ownedFile(stateURL) else { throw Self.failure(String(localized: "The workspace cleanup state is unsafe.")) }
            clocks = try JSONDecoder().decode([String: Clock].self, from: Data(contentsOf: stateURL))
        }

        private func saveClocks() throws {
            guard !LocalWorkspaceSafety.exists(stateURL) || LocalWorkspaceSafety.ownedFile(stateURL) else { throw Self.failure(String(localized: "The workspace cleanup state is unsafe.")) }
            try JSONEncoder().encode(clocks).write(to: stateURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
        }

        private static func path(_ url: URL) -> String {
            (try? LocalWorkspaceSafety.physicalURL(url))?.path ?? url.standardizedFileURL.path
        }

        private static func failure(_ message: String) -> LocalActionError {
            LocalActionError(message: message)
        }

        private nonisolated static func directorySize(_ workspace: URL) -> Int64? {
            let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
            let resourceKeys = Set(keys)
            var failed = false
            guard let enumerator = FileManager.default.enumerator(at: workspace, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in failed = true; return true }) else { return nil }
            var size: Int64 = 0
            for case let file as URL in enumerator {
                guard let values = try? file.resourceValues(forKeys: resourceKeys) else { failed = true; continue }
                if values.isSymbolicLink == true {
                    enumerator.skipDescendants(); continue
                }
                if values.isRegularFile == true {
                    let (total, overflow) = size.addingReportingOverflow(Int64(values.fileSize ?? 0))
                    guard !overflow else { return nil }
                    size = total
                }
            }
            return failed ? nil : size
        }

        private static func checkState(_ state: URL) throws {
            guard LocalWorkspaceSafety.ownedDirectory(state),
                  try Set(FileManager.default.contentsOfDirectory(atPath: state.path)).isSubset(of: ["prepared-sha", "sessions", "workspace-name", "jira-owned"])
            else { throw failure(String(localized: "The state directory contains unknown files.")) }
            for name in ["prepared-sha", "workspace-name", "jira-owned"] {
                let file = state.appendingPathComponent(name)
                if LocalWorkspaceSafety.exists(file), !LocalWorkspaceSafety.ownedFile(file) {
                    throw failure(String(localized: "The workspace state contains unsafe files."))
                }
            }
            _ = try sessionFiles(state)
        }

        private static func sessionFiles(_ state: URL) throws -> [URL] {
            let sessions = state.appendingPathComponent("sessions", isDirectory: true)
            guard LocalWorkspaceSafety.exists(sessions) else { return [] }
            guard LocalWorkspaceSafety.ownedDirectory(sessions) else { throw failure(String(localized: "The session directory is unsafe.")) }
            let names = Set(LocalAgentSession.File.allCases.map(\.rawValue))
            var files: [URL] = []
            for session in try FileManager.default.contentsOfDirectory(at: sessions, includingPropertiesForKeys: nil) {
                guard UUID(uuidString: session.lastPathComponent) != nil, LocalWorkspaceSafety.ownedDirectory(session) else { throw failure(String(localized: "The session directory contains unknown data.")) }
                for file in try FileManager.default.contentsOfDirectory(at: session, includingPropertiesForKeys: nil) {
                    guard names.contains(file.lastPathComponent), LocalWorkspaceSafety.ownedFile(file) else { throw failure(String(localized: "The session contains unknown or unsafe files.")) }
                    files.append(file)
                }
            }
            return files
        }

        private static func removeSessions(_ state: URL) throws {
            for file in try sessionFiles(state) {
                try FileManager.default.removeItem(at: file)
            }
            let sessions = state.appendingPathComponent("sessions", isDirectory: true)
            guard LocalWorkspaceSafety.ownedDirectory(sessions) else { return }
            for session in try FileManager.default.contentsOfDirectory(at: sessions, includingPropertiesForKeys: nil) {
                session.withUnsafeFileSystemRepresentation {
                    if let path = $0 {
                        _ = rmdir(path)
                    }
                }
            }
            sessions.withUnsafeFileSystemRepresentation {
                if let path = $0 {
                    _ = rmdir(path)
                }
            }
        }
    }
#endif
