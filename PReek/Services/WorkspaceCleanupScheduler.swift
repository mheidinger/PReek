#if os(macOS)
    import AppKit
    import Foundation

    /// Lifecycle maintenance is independent of GitHub notifications, JQL, and refresh success.
    @MainActor
    final class WorkspaceCleanupScheduler {
        private let cleanup: LocalActionsCleanup
        private var periodicTask: Task<Void, Never>?
        private var wakeTask: Task<Void, Never>?
        private var wakeObserver: NSObjectProtocol?
        private let notifications = NSWorkspace.shared.notificationCenter

        init(cleanup: LocalActionsCleanup) {
            self.cleanup = cleanup
        }

        deinit {
            periodicTask?.cancel()
            wakeTask?.cancel()
            if let wakeObserver {
                notifications.removeObserver(wakeObserver)
            }
        }

        func start() {
            guard periodicTask == nil else { return }
            let cleanup = cleanup
            periodicTask = Task {
                while !Task.isCancelled {
                    _ = await cleanup.clean()
                    do {
                        try await Task.sleep(for: .seconds(30 * 60))
                    } catch {
                        return
                    }
                }
            }
            wakeObserver = notifications.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, wakeTask == nil else { return }
                    wakeTask = Task { [weak self] in
                        guard let self else { return }
                        _ = await cleanup.clean()
                        wakeTask = nil
                    }
                }
            }
        }
    }
#endif
