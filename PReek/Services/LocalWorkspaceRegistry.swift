#if os(macOS)
    import Darwin
    import Foundation

    /// Owns the app's workspace records, not user preferences or cleanup policy.
    @MainActor
    final class LocalWorkspaceRegistry {
        struct Workspace: Codable, Equatable {
            let workspace: String
            let state: String
            let clone: String
            let pullRequest: String
        }

        struct Snapshot: Codable {
            var workspaces: [Workspace] = []
        }

        let url: URL
        private(set) var workspaces: [Workspace] = []

        init(directory: URL? = nil) {
            let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
            let support = directory ?? URL(fileURLWithPath: home, isDirectory: true)
                .appendingPathComponent("Library/Application Support/PReek/LocalActions", isDirectory: true)
            url = support.appendingPathComponent("workspaces.json")
            workspaces = (try? read().workspaces) ?? []
        }

        /// Always reads disk so cleanup can reject externally changed or unsafe records.
        func read() throws -> Snapshot {
            guard LocalWorkspaceSafety.exists(url) else { return Snapshot() }
            guard LocalWorkspaceSafety.ownedFile(url) else {
                throw LocalActionError(message: String(localized: "The workspace registry is not an owned regular file."))
            }
            return try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: url))
        }

        /// Hold across asynchronous cleanup inspection and deletion to reject registry races.
        func operationLock() throws -> LocalWorkspaceLock {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard LocalWorkspaceSafety.ownedDirectory(url.deletingLastPathComponent()) else {
                throw LocalActionError(message: String(localized: "The workspace registry directory is unsafe."))
            }
            return try LocalWorkspaceLock(state: url.deletingLastPathComponent().appendingPathComponent("workspace-registry"))
        }

        func register(_ workspace: Workspace) throws {
            let lock = try operationLock()
            defer { withExtendedLifetime(lock) {} }
            var next = try read().workspaces
            next.removeAll { $0.workspace == workspace.workspace && $0.pullRequest == workspace.pullRequest }
            next.append(workspace)
            try write(next)
        }

        func save(_ workspaces: [Workspace]) throws {
            let lock = try operationLock()
            defer { withExtendedLifetime(lock) {} }
            try write(workspaces)
        }

        private func write(_ workspaces: [Workspace]) throws {
            guard !LocalWorkspaceSafety.exists(url) || LocalWorkspaceSafety.ownedFile(url) else {
                throw LocalActionError(message: String(localized: "The workspace registry is not an owned regular file."))
            }
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try JSONEncoder().encode(Snapshot(workspaces: workspaces)).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            self.workspaces = workspaces
        }
    }
#endif
