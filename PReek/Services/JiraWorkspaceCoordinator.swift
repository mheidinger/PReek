#if os(macOS)
    import CryptoKit
    import Darwin
    import Foundation

    /// Jira owns its records independently of the PR query and its retention policy.
    @MainActor
    final class JiraWorkspaceCoordinator {
        struct Selection {
            let clone: URL
            let branch: String
        }

        struct Record: Codable, Equatable {
            var workspace: String
            var state: String
            var clone: String
            var common: String
            var repository: String
            var remote: String
            var branch: String
            var baseSHA: String
            var tickets: [String]
            var pullRequest: URL?
            var linkedPullRequests: [URL]? = nil
            var removed: Bool? = nil

            var allPullRequests: [URL] {
                var seen = Set<URL>()
                return ([pullRequest].compactMap { $0 } + (linkedPullRequests ?? []))
                    .filter { seen.insert($0).inserted }
            }

            mutating func associate(pullRequest url: URL) {
                guard !allPullRequests.contains(url) else { return }
                if pullRequest == nil {
                    pullRequest = url
                } else {
                    linkedPullRequests = (linkedPullRequests ?? []) + [url]
                }
            }
        }

        private struct Snapshot: Codable {
            var recent: [String] = []
            var records: [Record] = []
        }

        struct Dependencies {
            var chooseWorkspace: ([Record]) -> Record?
            var details: (URL) async throws -> LocalPullRequestAPI.Details
            var evidence: (URL) async throws -> String
            var existingPullRequests: () -> [LocalWorkspaceRegistry.Workspace] = { [] }
            var recentRepositories: () -> [URL] = { [] }
            var reportUnavailablePullRequest: (URL) -> Void = { _ in }
            var git: (URL, [String]) async throws -> String = { directory, arguments in
                let result = try await LocalCommand.run("/usr/bin/git", arguments, directory: directory)
                guard result.status == 0 else {
                    throw LocalActionError(message: String(localized: "Git could not prepare the Jira workspace. Check the clone, remote access, and local Git state. Nothing was reset."))
                }
                return result.output.trimmingCharacters(in: .newlines)
            }
        }

        private let directory: URL
        private let dependencies: Dependencies
        private var file: URL {
            directory.appendingPathComponent("jira-workspaces.json")
        }

        init(directory: URL? = nil, dependencies: Dependencies) {
            let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
            self.directory = directory ?? URL(fileURLWithPath: home, isDirectory: true)
                .appendingPathComponent("Library/Application Support/PReek/LocalActions", isDirectory: true)
            self.dependencies = dependencies
        }

        /// Only complete HTTPS browse URLs establish a Jira association, never a key substring.
        static func canonicalTicketURL(_ url: URL) -> String? {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  components.scheme?.lowercased() == "https", components.user == nil, components.password == nil,
                  let host = components.host, !host.isEmpty,
                  let browse = components.path.range(of: "/browse/", options: .backwards),
                  LocalWorkspaceSafety.matches(String(components.path[browse.upperBound...]), "[A-Z][A-Z0-9_]*-[1-9][0-9]*")
            else { return nil }
            components.scheme = "https"
            components.host = host.lowercased()
            components.query = nil
            components.fragment = nil
            if components.port == 443 {
                components.port = nil
            }
            return components.string
        }

        static func explicitlyLinks(_ ticket: String, evidence: String) -> Bool {
            guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return false }
            return detector.matches(in: evidence, range: NSRange(evidence.startIndex..., in: evidence)).contains {
                $0.url.flatMap(canonicalTicketURL) == ticket
            }
        }

        func prepare(issue: JiraIssue, root: URL, chooseRepository: ([URL], String) async -> Selection?) async throws -> LocalWorkspaceService.PreparedWorkspace? {
            guard let ticket = Self.canonicalTicketURL(issue.url), issue.url.lastPathComponent == issue.key else {
                throw failure("The Jira issue has an invalid canonical URL.")
            }
            let lock = try registryLock()
            defer { withExtendedLifetime(lock) {} }
            var snapshot = try read()
            var seen = Set<String>()
            let recent = (snapshot.recent.map { URL(fileURLWithPath: $0, isDirectory: true) }
                + snapshot.records.map { URL(fileURLWithPath: $0.clone, isDirectory: true) }
                + dependencies.recentRepositories())
                .filter { LocalWorkspaceSafety.ownedDirectory($0) && seen.insert($0.path).inserted }
            guard let selection = await chooseRepository(recent, issue.key.lowercased()) else { return nil }
            let clone = try LocalWorkspaceSafety.physicalURL(selection.clone)
            let common = try await LocalWorkspaceSafety.validateClone(clone)
            snapshot.recent.removeAll { $0 == clone.path }
            snapshot.recent.insert(clone.path, at: 0)
            snapshot.recent = Array(snapshot.recent.prefix(12))
            try await importPullRequests(into: &snapshot, common: common)
            var candidates = snapshot.records.filter { $0.common == common.path && $0.tickets.contains(ticket) }
            // Inaccessible unrelated PRs are not authority to reuse, nor a reason to block this repository.
            for record in snapshot.records where record.common == common.path && !record.allPullRequests.isEmpty && !candidates.contains(record) {
                for url in record.allPullRequests {
                    do {
                        let details = try await dependencies.details(url)
                        let evidence = try details.title + "\n" + (details.body ?? "") + "\n" + (await dependencies.evidence(url))
                        if Self.explicitlyLinks(ticket, evidence: evidence), try await matchesSource(record, details: details) {
                            candidates.append(record)
                            break
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        dependencies.reportUnavailablePullRequest(url)
                    }
                }
            }
            if !candidates.isEmpty {
                guard let selected = candidates.count == 1 ? candidates.first : dependencies.chooseWorkspace(candidates) else { return nil }
                guard candidates.contains(selected) else { throw failure("The selected workspace is not a matching Jira candidate.") }
                let operation = try LocalWorkspaceLock(state: URL(fileURLWithPath: selected.state))
                defer { withExtendedLifetime(operation) {} }
                var associated = selected
                if associated.removed == true {
                    try await restore(associated)
                    associated.removed = nil
                }
                let prepared = try await validate(associated)
                try await protect(associated)
                if !associated.tickets.contains(ticket) {
                    associated.tickets.append(ticket)
                }
                replace(associated, in: &snapshot)
                try save(snapshot)
                return prepared
            }
            let checkedBranch = try await LocalCommand.run("/usr/bin/git", ["check-ref-format", "--branch", selection.branch], directory: clone)
            guard !selection.branch.hasPrefix("-"), selection.branch != "HEAD", selection.branch != "@",
                  !selection.branch.hasPrefix("refs/"), checkedBranch.status == 0,
                  checkedBranch.output.trimmingCharacters(in: .newlines) == selection.branch
            else {
                throw failure("Enter a valid Git branch name such as task-42 or feature/task-42, not HEAD, a full ref, or a revision expression. Branch names cannot start with '-'.")
            }
            let remotes = try await git(clone, ["remote"]).split(separator: "\n").map(String.init)
            guard let discoveryRemote = remotes.contains("origin") ? "origin" : (remotes.count == 1 ? remotes.first : nil),
                  LocalWorkspaceSafety.matches(discoveryRemote, "[A-Za-z0-9][A-Za-z0-9._/-]*")
            else {
                throw failure("Choose a clone with an origin remote or exactly one fetch remote.")
            }
            // Discover the local default branch by name, then honor its fetch tracking remote.
            // The current checkout and push destination may belong to an unrelated feature or fork.
            let localDefault = try await defaultReference(clone, remote: discoveryRemote)
            let tracking = try await git(clone, ["for-each-ref", "--format=%(refname)%09%(upstream:remotename)", "--", localDefault])
            let remote = tracking.split(separator: "\n").compactMap { line -> String? in
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                return fields.count == 2 && fields[0] == localDefault ? String(fields[1]) : nil
            }.first
            guard let remote, remotes.contains(remote),
                  LocalWorkspaceSafety.matches(remote, "[A-Za-z0-9][A-Za-z0-9._/-]*")
            else {
                throw failure("Configure the local default branch to track a branch on a fetch remote before creating a Jira workspace.")
            }
            let repository = try await repositoryIdentity(clone, remote: remote)
            let reference = try await remote == discoveryRemote ? localDefault : defaultReference(clone, remote: remote)
            let digest = SHA256.hash(data: Data((ticket + "\n" + common.path).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
            let branch = "refs/heads/\(selection.branch)"
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let physicalRoot = try LocalWorkspaceSafety.physicalURL(root)
            guard LocalWorkspaceSafety.ownedDirectory(physicalRoot), physicalRoot.path != "/" else { throw failure("The Jira workspace root is unsafe.") }
            let state = physicalRoot.appendingPathComponent(".preek-jira-state/\(digest)", isDirectory: true)
            let workspace = physicalRoot.appendingPathComponent("jira/\(issue.key.lowercased())-\(digest)", isDirectory: true)
            try createOwnedDirectory(state.deletingLastPathComponent())
            try createOwnedDirectory(state)
            guard LocalWorkspaceSafety.ownedDirectory(state), !LocalWorkspaceSafety.exists(workspace),
                  !clone.path.hasPrefix(workspace.path + "/"), clone != workspace else { throw failure("The Jira workspace path is already occupied or unsafe. Nothing was changed.") }
            let operation = try LocalWorkspaceLock(state: state)
            defer { withExtendedLifetime(operation) {} }
            guard try await LocalWorkspaceSafety.registeredWorktree(clone: clone, branch: branch) == nil else {
                throw failure("The Jira branch already belongs to a different checkout. Nothing was changed.")
            }
            let existingBranch = try await LocalCommand.run("/usr/bin/git", ["show-ref", "--verify", "--quiet", branch], directory: clone)
            guard existingBranch.status == 1 else { throw failure("The Jira branch already exists. Nothing was changed.") }
            if let warning = LocalWorkspaceSafety.sharedLockWarning(common: common, branch: branch) {
                throw LocalActionError(message: warning)
            }
            let fetchRef = "refs/preek/jira/\(digest)/default"
            _ = try await git(clone, ["fetch", "--no-tags", "--no-write-fetch-head", "--", remote, "\(reference):\(fetchRef)"])
            let base = try await git(clone, ["rev-parse", "\(fetchRef)^{commit}"])
            guard LocalWorkspaceSafety.validSHA(base) else { throw failure("The remote default revision is invalid.") }
            let record = Record(workspace: workspace.path, state: state.path, clone: clone.path, common: common.path,
                                repository: repository, remote: remote, branch: branch, baseSHA: base, tickets: [ticket], pullRequest: nil)
            // Journal identity before creating anything. A failed preparation never authorizes a reset.
            replace(record, in: &snapshot)
            try save(snapshot)
            try await protect(record)
            try createOwnedDirectory(workspace.deletingLastPathComponent())
            _ = try await git(clone, ["worktree", "add", "-b", String(branch.dropFirst("refs/heads/".count)), "--", workspace.path, base])
            try await protect(record)
            return try await validate(record)
        }

        /// PR launch consults ticket-owned work first; it must not refresh/reset that worktree.
        func associatedWorkspace(for url: URL, serverURL: String? = nil) async throws -> LocalWorkspaceService.PreparedWorkspace? {
            let lock = try registryLock()
            defer { withExtendedLifetime(lock) {} }
            var snapshot = try read()
            guard snapshot.records.contains(where: { !$0.tickets.isEmpty }) else { return nil }
            let details = try await dependencies.details(url)
            let evidence = try details.title + "\n" + (details.body ?? "") + "\n" + (await dependencies.evidence(url))
            var candidates: [Record] = []
            for record in snapshot.records where !record.tickets.isEmpty {
                if record.tickets.contains(where: {
                       (serverURL == nil || Self.belongsToServer($0, serverURL: serverURL!)) && Self.explicitlyLinks($0, evidence: evidence)
                   }),
                   try await matchesSource(record, details: details)
                {
                    candidates.append(record)
                }
            }
            guard !candidates.isEmpty else { return nil }
            guard var selected = candidates.count == 1 ? candidates.first : dependencies.chooseWorkspace(candidates) else {
                throw CancellationError()
            }
            guard candidates.contains(selected) else { throw failure("The selected workspace is not a matching Jira candidate.") }
            let operation = try LocalWorkspaceLock(state: URL(fileURLWithPath: selected.state))
            defer { withExtendedLifetime(operation) {} }
            if selected.removed == true {
                try await restore(selected)
                selected.removed = nil
            }
            let prepared = try await validate(selected)
            try await protect(selected)
            selected.associate(pullRequest: url)
            replace(selected, in: &snapshot)
            try save(snapshot)
            return prepared
        }

        func remember(pullRequest url: URL, workspace: LocalWorkspaceService.PreparedWorkspace) async throws {
            let lock = try registryLock()
            defer { withExtendedLifetime(lock) {} }
            var snapshot = try read()
            if var existing = snapshot.records.first(where: { $0.workspace == workspace.url.path }) {
                guard !existing.allPullRequests.contains(url) else { return }
                let details = try await dependencies.details(url)
                guard try await matchesSource(existing, details: details) else { return }
                existing.associate(pullRequest: url)
                replace(existing, in: &snapshot)
                try save(snapshot)
                return
            }
            let details = try await dependencies.details(url)
            let common = try await LocalWorkspaceSafety.validateClone(workspace.clone)
            let branch = try await git(workspace.url, ["symbolic-ref", "-q", "HEAD"])
            let record = Record(workspace: workspace.url.path, state: workspace.state.path, clone: workspace.clone.path,
                                common: common.path, repository: "", remote: "", branch: branch, baseSHA: workspace.baseSHA, tickets: [], pullRequest: url)
            guard try await matchesSource(record, details: details) else { return }
            replace(record, in: &snapshot)
            snapshot.recent.removeAll { $0 == workspace.clone.path }
            snapshot.recent.insert(workspace.clone.path, at: 0)
            snapshot.recent = Array(snapshot.recent.prefix(12))
            try save(snapshot)
        }

        func recordsForCleanup() throws -> [Record] {
            let lock = try registryLock()
            defer { withExtendedLifetime(lock) {} }
            return try read().records
        }

        /// Keep association changes serialized with removal and retain identity for reopening.
        func withCleanupRemoval(
            _ record: Record, operation: @escaping @MainActor () async throws -> Void
        ) async throws {
            let lock = try registryLock()
            defer { withExtendedLifetime(lock) {} }
            var snapshot = try read()
            guard snapshot.records.filter({ $0.workspace == record.workspace }) == [record], record.removed != true else {
                throw failure("The saved Jira workspace changed before cleanup. Nothing was changed.")
            }
            try await operation()
            // PR discovery records are not Jira ownership; ordinary PR preparation recreates them.
            guard !record.tickets.isEmpty else { return }
            var removed = record
            removed.removed = true
            replace(removed, in: &snapshot)
            try save(snapshot)
        }

        private func importPullRequests(into snapshot: inout Snapshot, common selectedCommon: URL) async throws {
            for entry in dependencies.existingPullRequests() {
                guard let url = URL(string: "https://" + entry.pullRequest),
                      (try? LocalWorkspaceService.identity(for: url)) != nil else { continue }
                do {
                    let clone = URL(fileURLWithPath: entry.clone)
                    let workspace = URL(fileURLWithPath: entry.workspace)
                    guard LocalWorkspaceSafety.ownedDirectory(workspace),
                          LocalWorkspaceSafety.ownedDirectory(URL(fileURLWithPath: entry.state)) else { continue }
                    let common = try await LocalWorkspaceSafety.validateClone(clone)
                    guard common == selectedCommon else { continue }
                    if var existing = snapshot.records.first(where: { $0.workspace == entry.workspace }) {
                        guard !existing.allPullRequests.contains(url) else { continue }
                        let details = try await dependencies.details(url)
                        guard try await matchesSource(existing, details: details) else { continue }
                        existing.associate(pullRequest: url)
                        replace(existing, in: &snapshot)
                        continue
                    }
                    let branch = try await git(workspace, ["symbolic-ref", "-q", "HEAD"])
                    let base = try LocalWorkspaceSafety.preparedSHA(URL(fileURLWithPath: entry.state))
                    snapshot.records.append(Record(workspace: entry.workspace, state: entry.state, clone: entry.clone,
                                                   common: common.path, repository: "", remote: "", branch: branch, baseSHA: base, tickets: [], pullRequest: url))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    dependencies.reportUnavailablePullRequest(url)
                }
            }
        }

        /// Reopen only the retained app-managed path and branch, never another checkout.
        private func restore(_ record: Record) async throws {
            let workspace = URL(fileURLWithPath: record.workspace)
            let state = URL(fileURLWithPath: record.state)
            let clone = URL(fileURLWithPath: record.clone)
            guard record.removed == true, !LocalWorkspaceSafety.exists(workspace),
                  [record.workspace, record.state, record.clone, record.common].allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }),
                  workspace.path == record.workspace, state.path == record.state, clone.path == record.clone,
                  LocalWorkspaceSafety.ownedDirectory(state),
                  LocalWorkspaceSafety.ownedFile(state.appendingPathComponent("jira-owned")),
                  record.branch.hasPrefix("refs/heads/"),
                  LocalWorkspaceSafety.validSHA(record.baseSHA),
                  try await LocalWorkspaceSafety.validateClone(clone).path == record.common
            else { throw failure("The removed Jira workspace identity is unsafe. Nothing was changed.") }
            let root = state.deletingLastPathComponent().deletingLastPathComponent()
            guard root.path != "/", LocalWorkspaceSafety.ownedDirectory(root),
                  LocalWorkspaceSafety.ownedDirectory(state.deletingLastPathComponent()),
                  clone != workspace, !clone.path.hasPrefix(workspace.path + "/")
            else { throw failure("The removed Jira workspace layout is unsafe. Nothing was changed.") }
            if state.deletingLastPathComponent().lastPathComponent == ".preek-jira-state",
               let ticket = record.tickets.first, let ticketURL = URL(string: ticket),
               Self.canonicalTicketURL(ticketURL) == ticket
            {
                let digest = SHA256.hash(data: Data((ticket + "\n" + record.common).utf8)).prefix(12)
                    .map { String(format: "%02x", $0) }.joined()
                guard state.lastPathComponent == digest,
                      workspace.path == root.appendingPathComponent("jira/\(ticketURL.lastPathComponent.lowercased())-\(digest)", isDirectory: true).path,
                      !record.repository.isEmpty,
                      try await repositoryIdentity(clone, remote: record.remote) == record.repository
                else { throw failure("The removed Jira workspace layout is unsafe. Nothing was changed.") }
            } else if let url = record.pullRequest {
                let identity = try LocalWorkspaceService.identity(for: url)
                let layout = try LocalWorkspaceSafety.Layout.derived(workspace: workspace, identity: identity)
                guard layout.state == state, record.branch == identity.branchReference else {
                    throw failure("The removed Jira workspace was not app-managed. Nothing was changed.")
                }
                _ = try LocalWorkspaceSafety.preparedSHA(state)
            } else {
                throw failure("The removed Jira workspace was not app-managed. Nothing was changed.")
            }
            _ = try await git(clone, ["check-ref-format", record.branch])
            guard try await LocalWorkspaceSafety.registeredWorktree(clone: clone, branch: record.branch) == nil else {
                throw failure("The retained Jira branch belongs to another checkout. Nothing was changed.")
            }
            let head = try await git(clone, ["rev-parse", "--verify", "\(record.branch)^{commit}"])
            guard LocalWorkspaceSafety.validSHA(head) else {
                throw failure("The retained Jira branch is unavailable. Nothing was changed.")
            }
            if let warning = LocalWorkspaceSafety.sharedLockWarning(common: URL(fileURLWithPath: record.common), branch: record.branch) {
                throw LocalActionError(message: warning)
            }
            try createOwnedDirectory(workspace.deletingLastPathComponent())
            _ = try await git(clone, ["worktree", "add", "--", workspace.path, String(record.branch.dropFirst("refs/heads/".count))])
            try await protect(record)
        }

        private func validate(_ record: Record) async throws -> LocalWorkspaceService.PreparedWorkspace {
            let clone = URL(fileURLWithPath: record.clone)
            let workspace = URL(fileURLWithPath: record.workspace)
            let state = URL(fileURLWithPath: record.state)
            guard LocalWorkspaceSafety.ownedDirectory(state), LocalWorkspaceSafety.validSHA(record.baseSHA),
                  try await LocalWorkspaceSafety.validateClone(clone).path == record.common,
                  try await git(workspace, ["symbolic-ref", "-q", "HEAD"]) == record.branch
            else {
                throw failure("The saved Jira workspace identity or branch changed. Nothing was changed.")
            }
            if !record.repository.isEmpty,
               try await repositoryIdentity(clone, remote: record.remote) != record.repository
            {
                throw failure("The Jira repository remote changed. Nothing was changed.")
            }
            let common = URL(fileURLWithPath: record.common)
            if workspace != clone {
                try await LocalWorkspaceSafety.validateWorktree(workspace, common: common, requireUnlocked: true)
            }
            let registration = try await LocalWorkspaceSafety.gitPath(workspace, "--absolute-git-dir")
            if let warning = LocalWorkspaceSafety.operationWarning(registration: registration, common: common, branch: record.branch,
                                                                   markers: LocalWorkspaceSafety.updateOperationMarkers)
            {
                throw LocalActionError(message: warning)
            }
            let head = try await git(workspace, ["rev-parse", "HEAD"])
            guard LocalWorkspaceSafety.validSHA(head) else { throw failure("The Jira checkout revision is invalid.") }
            return LocalWorkspaceService.PreparedWorkspace(checkout: workspace, state: state, headSHA: head, baseSHA: record.baseSHA)
        }

        private func matchesSource(_ record: Record, details: LocalPullRequestAPI.Details) async throws -> Bool {
            guard let repository = details.head.repository?.fullName else { return false }
            let identity = try LocalWorkspaceService.identity(for: details.url)
            let expected = "\(identity.authority)/\(repository.lowercased())"
            let workspace = URL(fileURLWithPath: record.workspace)
            let source = record.removed == true && !LocalWorkspaceSafety.exists(workspace)
                ? URL(fileURLWithPath: record.clone) : workspace
            guard LocalWorkspaceSafety.ownedDirectory(source),
                  record.branch.hasPrefix("refs/heads/") else { return false }
            if source == workspace {
                guard try await git(workspace, ["symbolic-ref", "-q", "HEAD"]) == record.branch else { return false }
            }
            let branch = String(record.branch.dropFirst("refs/heads/".count))
            let remoteResult = try await LocalCommand.run("/usr/bin/git", ["config", "--get", "branch.\(branch).remote"], directory: source)
            let mergeResult = try await LocalCommand.run("/usr/bin/git", ["config", "--get", "branch.\(branch).merge"], directory: source)
            let remote = remoteResult.output.trimmingCharacters(in: .newlines)
            let merge = mergeResult.output.trimmingCharacters(in: .newlines)
            guard [0, 1].contains(remoteResult.status), [0, 1].contains(mergeResult.status) else {
                throw failure("The Jira workspace branch configuration is unavailable. Nothing was changed.")
            }
            if remoteResult.status == 0 || mergeResult.status == 0 {
                guard remoteResult.status == 0, mergeResult.status == 0, !remote.isEmpty, remote != ".",
                      merge == "refs/heads/\(details.head.ref)" else { return false }
                return try await repositoryIdentity(source, remote: remote) == expected
            }
            guard branch == details.head.ref else { return false }
            let names = try await git(source, ["remote"]).split(separator: "\n")
            for name in names {
                if try await repositoryIdentity(source, remote: String(name)) == expected {
                    return true
                }
            }
            return false
        }

        private func defaultReference(_ clone: URL, remote: String) async throws -> String {
            // Query the server rather than trusting a potentially stale remote-tracking HEAD.
            let advertisement = try await git(clone, ["ls-remote", "--symref", remote, "HEAD"])
            guard let line = advertisement.split(separator: "\n").first(where: { $0.hasPrefix("ref: refs/heads/") }),
                  let reference = line.split(separator: "\t").first?.dropFirst(5), reference.hasPrefix("refs/heads/")
            else {
                throw failure("The repository remote did not advertise a default branch.")
            }
            _ = try await git(clone, ["check-ref-format", String(reference)])
            return String(reference)
        }

        private func repositoryIdentity(_ clone: URL, remote: String) async throws -> String {
            let urls = try await git(clone, ["remote", "get-url", "--all", remote]).split(separator: "\n")
            let identities = try urls.map { try Self.repositoryIdentity(String($0)) }
            guard let identity = identities.first, identities.allSatisfy({ $0 == identity }) else { throw failure("The repository remote is ambiguous.") }
            return identity
        }

        static func repositoryIdentity(_ value: String) throws -> String {
            var host: String
            var path: String
            if let url = URL(string: value), ["https", "ssh"].contains(url.scheme ?? ""), let hostname = url.host {
                guard url.password == nil, url.query == nil, url.fragment == nil,
                      url.scheme != "https" || url.user == nil else { throw LocalActionError(message: String(localized: "Repository URLs must not contain credentials.")) }
                host = hostname.lowercased() + (url.scheme == "https" ? url.port.map { ":\($0)" } ?? "" : "")
                path = url.path
            } else {
                guard !value.contains("://"), let colon = value.firstIndex(of: ":") else { throw LocalActionError(message: String(localized: "Choose a clone with an HTTPS or SSH origin remote.")) }
                host = String(value[..<colon].split(separator: "@").last ?? "").lowercased()
                path = String(value[value.index(after: colon)...])
            }
            path = path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            if path.hasSuffix(".git") {
                path.removeLast(4)
            }
            guard LocalWorkspaceSafety.matches(host, "[a-z0-9][a-z0-9.-]*(?::[0-9]+)?"),
                  LocalWorkspaceSafety.matches(path, "[a-z0-9_.-]+/[a-z0-9_.-]+"),
                  !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
            else {
                throw LocalActionError(message: String(localized: "The repository remote identity is invalid."))
            }
            return host + "/" + path
        }

        private static func belongsToServer(_ ticket: String, serverURL: String) -> Bool {
            guard var components = URLComponents(string: serverURL), components.scheme?.lowercased() == "https",
                  components.user == nil, components.password == nil, components.query == nil, components.fragment == nil else { return false }
            components.scheme = "https"
            components.host = components.host?.lowercased()
            if components.port == 443 {
                components.port = nil
            }
            components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !components.path.isEmpty {
                components.path = "/" + components.path
            }
            guard let base = components.string else { return false }
            return ticket.hasPrefix(base + "/browse/")
        }

        private func createOwnedDirectory(_ url: URL) throws {
            let parent = url.deletingLastPathComponent()
            guard LocalWorkspaceSafety.ownedDirectory(parent) else { throw failure("The Jira workspace parent is unsafe.") }
            if !LocalWorkspaceSafety.exists(url) {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            guard LocalWorkspaceSafety.ownedDirectory(url) else { throw failure("The Jira workspace parent is unsafe.") }
        }

        private func protect(_ record: Record) async throws {
            let state = URL(fileURLWithPath: record.state)
            guard LocalWorkspaceSafety.ownedDirectory(state) else { throw failure("The Jira workspace state is unsafe.") }
            let marker = state.appendingPathComponent("jira-owned")
            if LocalWorkspaceSafety.exists(marker) {
                guard LocalWorkspaceSafety.ownedFile(marker) else { throw failure("The Jira ownership marker is unsafe.") }
            } else {
                try Data("PReek Jira workspace; preserve associations and local state.\n".utf8).write(to: marker, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
            }
            let workspace = URL(fileURLWithPath: record.workspace)
            guard LocalWorkspaceSafety.exists(workspace) else { return }
            let registration = try await LocalWorkspaceSafety.gitPath(workspace, "--absolute-git-dir")
            guard LocalWorkspaceSafety.ownedDirectory(registration) else { throw failure("The Jira ownership marker is unsafe.") }
            let registrationMarker = registration.appendingPathComponent("preek-jira-owned")
            if LocalWorkspaceSafety.exists(registrationMarker) {
                guard LocalWorkspaceSafety.ownedFile(registrationMarker) else { throw failure("The Jira ownership marker is unsafe.") }
            } else {
                try Data("PReek Jira workspace; preserve local state.\n".utf8).write(to: registrationMarker, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: registrationMarker.path)
            }
        }

        private func replace(_ record: Record, in snapshot: inout Snapshot) {
            snapshot.records.removeAll { $0.workspace == record.workspace }
            snapshot.records.append(record)
        }

        private func registryLock() throws -> LocalWorkspaceLock {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard LocalWorkspaceSafety.ownedDirectory(directory) else { throw failure("The Jira workspace registry directory is unsafe.") }
            return try LocalWorkspaceLock(state: directory.appendingPathComponent("jira-registry"))
        }

        private func read() throws -> Snapshot {
            guard LocalWorkspaceSafety.exists(file) else { return Snapshot() }
            guard LocalWorkspaceSafety.ownedFile(file) else { throw failure("The Jira workspace registry is unsafe.") }
            return try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file))
        }

        private func save(_ snapshot: Snapshot) throws {
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }

        /// Git transport diagnostics may contain credential-bearing URLs; do not surface them.
        private func git(_ directory: URL, _ arguments: [String]) async throws -> String {
            try await dependencies.git(directory, arguments)
        }

        private func failure(_ message: String.LocalizationValue) -> LocalActionError {
            LocalActionError(message: String(localized: message))
        }
    }
#endif
