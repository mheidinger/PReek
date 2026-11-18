import Combine
import Foundation

@MainActor
final class JiraIssuesViewModel: ObservableObject {
    struct OfflineState {
        let isRefreshing: Bool
        let lastUpdated: Date?
        let error: Error?

        init(isRefreshing: Bool = false, lastUpdated: Date? = nil, error: Error? = nil) {
            self.isRefreshing = isRefreshing
            self.lastUpdated = lastUpdated
            self.error = error
        }
    }

    @Published private(set) var issues: [JiraIssue]
    @Published private(set) var isRefreshing: Bool
    @Published private(set) var lastUpdated: Date?
    @Published var error: Error?

    private let config: ConfigViewModel
    private let offline: Bool
    private let session: URLSession
    private var configuration: JiraConfiguration
    private var configSubscription: AnyCancellable?
    private var refreshTask: Task<Void, Never>?
    private var refreshID = UUID()
    private var lifecycleTask: Task<Void, Never>?
    private var started = false

    init(config: ConfigViewModel, offlineIssues: [JiraIssue]? = nil, offlineState: OfflineState = OfflineState(), session: URLSession = .shared) {
        self.config = config
        self.session = session
        offline = offlineIssues != nil
        configuration = config.jira
        issues = offlineIssues ?? []
        isRefreshing = offlineIssues != nil ? offlineState.isRefreshing : false
        lastUpdated = offlineIssues != nil ? offlineState.lastUpdated : nil
        error = offlineIssues != nil ? offlineState.error : nil
        if !offline {
            configSubscription = config.$jira.removeDuplicates().dropFirst().sink { [weak self] value in
                self?.configurationChanged(value)
            }
        }
    }

    deinit {
        refreshTask?.cancel()
        lifecycleTask?.cancel()
    }

    func start() {
        guard !offline, !started else { return }
        started = true
        lifecycleTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    return
                }
            }
        }
    }

    func stop() {
        started = false
        lifecycleTask?.cancel()
        lifecycleTask = nil
        invalidateRequest()
    }

    func refresh() async {
        if offline {
            isRefreshing = false
            return
        }
        if config.jira != configuration {
            configurationChanged(config.jira)
        }
        guard configuration.enabled else { return }
        if let refreshTask {
            await refreshTask.value
            return
        }
        let snapshot = configuration
        let id = UUID()
        refreshID = id
        isRefreshing = true
        error = nil
        let service = JiraService(configuration: snapshot, session: session)
        let task = Task { [weak self] in
            defer {
                if let self, self.refreshID == id {
                    self.isRefreshing = false
                    self.refreshTask = nil
                }
            }
            do {
                let fetched = try await service.issues()
                guard let self, self.refreshID == id, self.config.jira == snapshot, !Task.isCancelled else { return }
                self.issues = fetched
                self.lastUpdated = Date()
            } catch {
                guard let self, self.refreshID == id, self.config.jira == snapshot, !Task.isCancelled else { return }
                self.error = error
            }
        }
        refreshTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func invalidateRequest() {
        refreshID = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshing = false
    }

    private func configurationChanged(_ value: JiraConfiguration) {
        guard value != configuration else { return }
        invalidateRequest()
        configuration = value
        issues = []
        error = nil
        lastUpdated = nil
        if started, value.enabled {
            Task { [weak self] in await self?.refresh() }
        }
    }
}
