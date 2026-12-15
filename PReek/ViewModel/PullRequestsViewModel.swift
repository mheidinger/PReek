import Combine
import OSLog
import SwiftUI

class PullRequestsViewModel: ObservableObject {
    enum DataSource {
        case live
        #if DEBUG
            case offline(OfflineSnapshot)
        #endif
    }

    #if DEBUG
        struct OfflineSnapshot {
            let pullRequests: [PullRequest]
            let viewer: Viewer
            let lastUpdated: Date
            let error: Error?
        }
    #endif

    struct RefreshRequests {
        var fetchViewer: @MainActor () async throws -> Viewer = GitHubService.fetchViewer
        var fetchNotifications: @MainActor (Date, ([Notification]) async throws -> Set<String>) async throws -> Set<String> =
            GitHubService.fetchUserNotifications
    }

    private let logger = Logger()
    private let configStore: any ConfigStore
    private let dataSource: DataSource
    private let refreshRequests: RefreshRequests
    private var cancellables = Set<AnyCancellable>()
    private var timer: Timer?
    @Published private(set) var viewer: Viewer?

    struct InitialState {
        var lastUpdated: Date?
        var isRefreshing: Bool
        var error: Error?
        var viewer: Viewer?

        init(
            lastUpdated: Date? = nil,
            isRefreshing: Bool = false,
            error: Error? = nil,
            viewer: Viewer? = nil
        ) {
            self.lastUpdated = lastUpdated
            self.isRefreshing = isRefreshing
            self.error = error
            self.viewer = viewer
        }
    }

    init(
        initialPullRequests: [PullRequest] = [],
        defaults: UserDefaults = .standard,
        configStore: any ConfigStore = PersistentConfigStore(),
        initialState: InitialState = InitialState(),
        dataSource: DataSource = .live,
        refreshRequests: RefreshRequests = RefreshRequests()
    ) {
        self.configStore = configStore
        self.dataSource = dataSource
        self.refreshRequests = refreshRequests
        _showClosed = AppStorage(wrappedValue: true, "showClosed", store: defaults)
        _showRead = AppStorage(wrappedValue: true, "showRead", store: defaults)
        _pullRequestReadMap = CodableAppStorage(
            wrappedValue: [:], "pullRequestReadMap", store: defaults
        )
        viewer = initialState.viewer
        lastUpdated = initialState.lastUpdated
        isRefreshing = initialState.isRefreshing
        error = initialState.error
        presentationState = PullRequestPresentationState(initialPullRequests: initialPullRequests)

        // Use the injected preference domain for both filters and their initial subjects.
        let storedShowClosed = defaults.bool(forKey: "showClosed")
        let storedShowRead = defaults.bool(forKey: "showRead")
        showClosedSubject = CurrentValueSubject<Bool, Never>(storedShowClosed)
        showReadSubject = CurrentValueSubject<Bool, Never>(storedShowRead)

        // Fixture data is ready synchronously; later changes use the normal memoization pipeline.
        if !initialPullRequests.isEmpty {
            let output = PullRequestListFilter.compute(PullRequestListFilter.Input(
                pullRequests: initialPullRequests,
                readMap: pullRequestReadMap,
                viewer: viewer,
                excludedUsers: configStore.excludedUsersSet,
                showClosed: storedShowClosed,
                showRead: storedShowRead,
                unreadCache: [:],
                lastProcessedVersions: [:]
            ))
            memoizedPullRequests = output.pullRequests
            hasUnread = output.hasUnread
            unreadCache = output.unreadCache
            lastProcessedVersions = output.lastProcessedVersions
        }
        setupPullRequestsMemoization()
    }

    deinit {
        timer?.invalidate()
        timer = nil
        cancellables.removeAll()
    }

    @Published private(set) var lastUpdated: Date?
    @Published private(set) var isRefreshing: Bool
    @Published var error: Error?
    @Published private(set) var hasUnread: Bool = false
    @Published private(set) var hasPendingDisplayUpdates: Bool = false

    private var showClosedSubject: CurrentValueSubject<Bool, Never>
    @AppStorage var showClosed: Bool {
        didSet {
            applyPendingDisplayUpdatesForFilterChange()
            showClosedSubject.send(showClosed)
        }
    }

    private var showReadSubject: CurrentValueSubject<Bool, Never>
    @AppStorage var showRead: Bool {
        didSet {
            applyPendingDisplayUpdatesForFilterChange()
            showReadSubject.send(showRead)
        }
    }

    var pullRequests: [PullRequest] {
        memoizedPullRequests
    }

    @CodableAppStorage private var pullRequestReadMap: [String: ReadData]
    private var presentationState: PullRequestPresentationState
    /// Wall-clock time each PR was last fetched from GitHub, used to skip refetching recently
    /// updated non-notified PRs (stale-while-revalidate).
    private var pullRequestLastFetched: [String: Date] = [:]
    /// An initial refresh may publish while the menu is open because there is no list to disturb.
    private var shouldApplyCurrentRefreshImmediately = false
    @Published private var memoizedPullRequests: [PullRequest] = []
    private let invalidationTrigger = PassthroughSubject<Void, Never>()

    private var unreadCache: [String: PullRequestListFilter.UnreadCacheEntry] = [:]
    private var lastProcessedVersions: [String: TimeInterval] = [:]

    private let maxCacheSize = 500

    private struct MemoizedOutput {
        let presented: PullRequestListFilter.Output
        let hasPendingDisplayUpdates: Bool
    }

    /// Non-notified PRs fetched within this window are skipped on refresh; they are only
    /// re-fetched once their cached copy is older than this interval.
    private let staleRefreshInterval: TimeInterval = 3 * 60

    private func setupPullRequestsMemoization() {
        // Changing user exclusions is an intentional list update, so apply any pending remote
        // data before evaluating the new filter.
        configStore.excludedUsersDidChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.applyPendingDisplayUpdatesForFilterChange()
            }
            .store(in: &cancellables)

        // Data-change triggers are throttled together to coalesce bursts (e.g. a refresh that
        // inserts many PRs at once). Excluded-user changes apply pending data above and send an
        // invalidation through the same path.
        let dataTriggers = Publishers.CombineLatest(
            $lastUpdated,
            invalidationTrigger.prepend(())
        )
        .throttle(for: .milliseconds(100), scheduler: DispatchQueue.main, latest: true)

        // User-driven filter toggles are kept out of the throttle so they apply on the next
        // runloop and feel instant.
        Publishers.CombineLatest3(
            showClosedSubject,
            showReadSubject,
            dataTriggers
        )
        .map {
            [weak self] showClosed, showRead, _ -> AnyPublisher<
                MemoizedOutput, Never
            > in
            guard let self = self else {
                return Just(
                    MemoizedOutput(
                        presented: PullRequestListFilter.Output(
                            pullRequests: [], hasUnread: false, unreadCache: [:],
                            lastProcessedVersions: [:]
                        ),
                        hasPendingDisplayUpdates: false
                    )
                ).eraseToAnyPublisher()
            }

            // Snapshot mutable state on the main thread, then filter on a background queue.
            let presentedInput = PullRequestListFilter.Input(
                pullRequests: Array(self.presentationState.presentedPullRequests.values),
                readMap: self.pullRequestReadMap,
                viewer: self.viewer,
                excludedUsers: self.configStore.excludedUsersSet,
                showClosed: showClosed,
                showRead: showRead,
                unreadCache: self.unreadCache,
                lastProcessedVersions: self.lastProcessedVersions
            )
            let latestInput = PullRequestListFilter.Input(
                pullRequests: Array(self.presentationState.latestPullRequests.values),
                readMap: self.pullRequestReadMap,
                viewer: self.viewer,
                excludedUsers: self.configStore.excludedUsersSet,
                showClosed: showClosed,
                showRead: showRead,
                unreadCache: self.unreadCache,
                lastProcessedVersions: self.lastProcessedVersions
            )
            let hasRawPendingUpdates = self.presentationState.hasPendingUpdates

            return Future<MemoizedOutput, Never> { promise in
                DispatchQueue.global(qos: .userInitiated).async {
                    let presented = PullRequestListFilter.compute(presentedInput)
                    let hasPendingDisplayUpdates: Bool
                    if hasRawPendingUpdates {
                        let latest = PullRequestListFilter.compute(latestInput)
                        hasPendingDisplayUpdates = PullRequestListFilter.hasVisibleChanges(
                            from: presented,
                            to: latest
                        )
                    } else {
                        hasPendingDisplayUpdates = false
                    }
                    promise(.success(MemoizedOutput(
                        presented: presented,
                        hasPendingDisplayUpdates: hasPendingDisplayUpdates
                    )))
                }
            }.eraseToAnyPublisher()
        }
        .switchToLatest()
        .receive(on: DispatchQueue.main)
        .sink { [weak self] output in
            guard let self = self else { return }
            self.unreadCache = output.presented.unreadCache
            self.lastProcessedVersions = output.presented.lastProcessedVersions
            self.memoizedPullRequests = output.presented.pullRequests
            self.hasUnread = output.presented.hasUnread
            self.hasPendingDisplayUpdates = output.hasPendingDisplayUpdates
        }
        .store(in: &cancellables)
    }

    /// Single in-flight refresh shared by all callers (timer, pull-to-refresh, status bar, launch).
    private var refreshTask: Task<Void, Never>?

    func triggerUpdatePullRequests() {
        Task {
            await updatePullRequests()
        }
    }

    func triggerManualUpdatePullRequests() {
        Task {
            await updatePullRequestsAndApply()
        }
    }

    @MainActor
    func updatePullRequestsAndApply() async {
        await updatePullRequests()
        applyPendingDisplayUpdates()
    }

    @MainActor
    func setPresentationActive(_ isActive: Bool) {
        presentationState.setPresentationActive(isActive)
        presentationStateDidChange()
    }

    @MainActor
    func applyPendingDisplayUpdates() {
        applyPendingDisplayUpdatesForFilterChange()
    }

    private func applyPendingDisplayUpdatesForFilterChange() {
        presentationState.applyLatest()
        presentationStateDidChange()
    }

    private func presentationStateDidChange() {
        markViewerActionsAsRead()
        // Appearance callbacks can run during SwiftUI updates. Publish the pending flag only
        // through the memoization pipeline's main-queue delivery, alongside the displayed list.
        // Recompute even when the presented snapshot is frozen: the filtered latest snapshot
        // determines whether the pending-update indicator should be visible.
        invalidationTrigger.send()
    }

    private func markViewerActionsAsRead() {
        guard let viewer else { return }
        let markApprovedPullRequestsAsRead = configStore.markApprovedPullRequestsAsRead
        let markMergedPullRequestsAsRead = configStore.markMergedPullRequestsAsRead

        // Pending refreshes must not change the currently presented read state.
        var readMap = pullRequestReadMap
        var changed = false
        for pullRequest in presentationState.presentedPullRequests.values {
            var readData = readMap[pullRequest.id] ?? ReadData()
            if readData.processReadEvents(
                in: pullRequest,
                viewer: viewer,
                markApprovedPullRequestsAsRead: markApprovedPullRequestsAsRead,
                markMergedPullRequestsAsRead: markMergedPullRequestsAsRead
            ) {
                readMap[pullRequest.id] = readData
                changed = true
                unreadCache.removeValue(forKey: pullRequest.id)
            }
        }
        if changed {
            pullRequestReadMap = readMap
        }
    }

    func startFetchTimer() {
        #if DEBUG
            if case .offline = dataSource {
                return
            }
        #endif

        if timer != nil {
            return
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
            self?.triggerUpdatePullRequests()
        }
    }

    func setRead(_ id: PullRequest.ID, read: Bool) {
        var readData = pullRequestReadMap[id] ?? ReadData()
        if read {
            readData.date = lastUpdated ?? Date()
            readData.eventId = pullRequests.first(where: { $0.id == id })?.events.first?.id
        } else {
            // Keep the processed action ID so refresh cannot undo manual "Mark unread".
            readData.date = .distantPast
            readData.eventId = nil
        }
        pullRequestReadMap[id] = readData

        // Invalidate cache for this specific PR
        unreadCache.removeValue(forKey: id)
        invalidationTrigger.send()
    }

    func markAllAsRead() {
        let readDate = lastUpdated ?? Date()
        // Mutate a local copy and persist once, instead of encoding the whole map per PR.
        var readMap = pullRequestReadMap
        for pullRequest in pullRequests {
            var readData = readMap[pullRequest.id] ?? ReadData()
            readData.date = readDate
            readData.eventId = pullRequest.events.first?.id
            readMap[pullRequest.id] = readData
        }
        pullRequestReadMap = readMap

        // Clear unread cache as all items are now read
        unreadCache.removeAll()
        invalidationTrigger.send()
    }

    private func handleReceivedNotifications(notifications: [Notification], viewer: Viewer)
        async throws -> Set<String>
    {
        logger.info("Got \(notifications.count) notifications")

        let repoMap = notifications.reduce(into: [String: [Int]]()) { repoMap, notification in
            repoMap[notification.repo, default: []].append(notification.prNumber)
        }

        return try await fetchPullRequestMap(repoMap: repoMap, viewer: viewer)
    }

    private func fetchPullRequestMap(repoMap: [String: [Int]], viewer: Viewer) async throws -> Set<
        String
    > {
        if repoMap.isEmpty {
            logger.info("No new PRs to fetch")
            return []
        }

        let batches = PullRequestsQueryBuilder.chunkRepoMap(repoMap)
        let totalPullRequests = repoMap.values.reduce(0) { $0 + $1.count }

        logger.info(
            "Fetching \(totalPullRequests) pull requests in \(batches.count) GraphQL batches"
        )

        var updatedPullRequestIds = Set<String>()
        updatedPullRequestIds.reserveCapacity(totalPullRequests)

        for (index, batch) in batches.enumerated() {
            let batchLabel = "\(index + 1)/\(batches.count)"
            let batchPullRequestCount = batch.values.reduce(0) { $0 + $1.count }
            logger.info(
                "Fetching GraphQL batch=\(batchLabel) repos=\(batch.count) pullRequests=\(batchPullRequestCount)"
            )

            let pullRequests = try await fetchPullRequestBatch(
                repoMap: batch,
                viewer: viewer,
                batchLabel: batchLabel
            )
            logger.info(
                "Got \(pullRequests.count) pull requests from GraphQL batch=\(batchLabel)"
            )

            updatedPullRequestIds.formUnion(pullRequests.map { $0.id })

            let fetchedAt = Date()
            await MainActor.run {
                for pullRequest in pullRequests {
                    self.pullRequestLastFetched[pullRequest.id] = fetchedAt
                    self.unreadCache.removeValue(forKey: pullRequest.id)
                }
                self.presentationState.mergeLatest(
                    pullRequests,
                    applyingWhileActive: self.shouldApplyCurrentRefreshImmediately
                )
                self.presentationStateDidChange()
            }
        }

        return updatedPullRequestIds
    }

    private func fetchPullRequestBatch(
        repoMap: [String: [Int]],
        viewer: Viewer,
        batchLabel: String,
        splitDepth: Int = 0
    ) async throws -> [PullRequest] {
        do {
            return try await GitHubService.fetchPullRequests(repoMap: repoMap, viewer: viewer)
        } catch GitHubServiceError.graphQLValidationTimeout {
            let splitBatches = PullRequestsQueryBuilder.splitRepoMap(repoMap)
            guard splitBatches.count == 2 else {
                logger.error(
                    "GraphQL validation timeout batch=\(batchLabel) pullRequests=1 cannot split further"
                )
                throw AppError.apiError
            }

            let splitPullRequestCount = splitBatches.map { batch in
                batch.values.reduce(0) { $0 + $1.count }
            }
            logger.warning(
                "GraphQL validation timeout batch=\(batchLabel) pullRequests=\(repoMap.values.reduce(0) { $0 + $1.count }) splittingInto=\(splitPullRequestCount[0]),\(splitPullRequestCount[1]) splitDepth=\(splitDepth)"
            )

            let first = try await fetchPullRequestBatch(
                repoMap: splitBatches[0],
                viewer: viewer,
                batchLabel: "\(batchLabel).1",
                splitDepth: splitDepth + 1
            )
            let second = try await fetchPullRequestBatch(
                repoMap: splitBatches[1],
                viewer: viewer,
                batchLabel: "\(batchLabel).2",
                splitDepth: splitDepth + 1
            )
            return first + second
        }
    }

    func testConnection() async -> Error? {
        #if DEBUG
            if case let .offline(snapshot) = dataSource {
                return snapshot.error
            }
        #endif

        do {
            _ = try await GitHubService.fetchViewer()
            logger.info("Connection successful")
            return nil
        } catch {
            logger.info("Connection failed: \(error)")
            return error
        }
    }

    /// Coalesces overlapping refreshes: concurrent callers await the same in-flight refresh
    /// instead of each spawning their own GitHub round-trips.
    ///
    /// Thread safety: `refreshTask` is only accessed here, on the main actor, so there is no data
    /// race on it. Correctness relies on there being **no suspension point (`await`) between the
    /// nil-check and the `refreshTask = task` assignment** — that keeps the check-and-set atomic
    /// against `@MainActor` reentrancy, so two callers can never both start a refresh. Do not
    /// insert an `await` in that span.
    @MainActor
    func updatePullRequests() async {
        #if DEBUG
            if case let .offline(snapshot) = dataSource {
                viewer = snapshot.viewer
                unreadCache.removeAll()
                lastProcessedVersions.removeAll()
                presentationState.replaceLatest(
                    with: Dictionary(uniqueKeysWithValues: snapshot.pullRequests.map { ($0.id, $0) }),
                    applyingWhileActive: memoizedPullRequests.isEmpty
                )
                lastUpdated = snapshot.lastUpdated
                error = snapshot.error
                isRefreshing = false
                presentationStateDidChange()
                return
            }
        #endif

        if let refreshTask {
            await refreshTask.value
            return
        }

        let task = Task { await self.performUpdatePullRequests() }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    private func performUpdatePullRequests() async {
        do {
            await MainActor.run {
                self.isRefreshing = true
                self.shouldApplyCurrentRefreshImmediately = self.memoizedPullRequests.isEmpty
            }

            logger.info("Get current user")
            let fetchedViewer = try await refreshRequests.fetchViewer()
            await MainActor.run {
                // Authentication succeeded. Don't show the old rejection alongside streamed PRs.
                if case .unauthorized? = self.error as? AppError {
                    self.error = nil
                }
                self.viewer = fetchedViewer
            }

            logger.info("Start fetching notifications")
            let newLastUpdated = Date()
            let since =
                lastUpdated ?? Calendar.current.date(
                    byAdding: .day, value: configStore.onStartFetchWeeks * 7 * -1,
                    to: newLastUpdated
                )!
            let updatedPullRequestIds = try await refreshRequests.fetchNotifications(since) {
                try await handleReceivedNotifications(notifications: $0, viewer: fetchedViewer)
            }

            logger.info("Start fetching not updated pull requests")
            let staleThreshold = Date().addingTimeInterval(-staleRefreshInterval)
            let notUpdatedRepoMap = presentationState.latestPullRequests.values.filter { pullRequest in
                guard !updatedPullRequestIds.contains(pullRequest.id),
                      pullRequest.status != .merged
                else {
                    return false
                }
                // Skip PRs we fetched recently; their cached copy is still fresh enough.
                if let lastFetched = pullRequestLastFetched[pullRequest.id],
                   lastFetched > staleThreshold
                {
                    return false
                }
                return true
            }.reduce(into: [String: [Int]]()) { repoMap, pullRequest in
                repoMap[pullRequest.repository.name, default: []].append(pullRequest.number)
            }
            _ = try await fetchPullRequestMap(repoMap: notUpdatedRepoMap, viewer: fetchedViewer)

            await MainActor.run {
                self.lastUpdated = newLastUpdated
                self.isRefreshing = false
                self.error = nil
            }

            await cleanupPullRequests()
            await MainActor.run {
                self.shouldApplyCurrentRefreshImmediately = false
            }
            logger.info("Finished fetching notifications")
        } catch {
            logger.error("Failed to get pull requests: \(error)")
            await MainActor.run {
                self.isRefreshing = false
                self.shouldApplyCurrentRefreshImmediately = false
                self.error = error
            }
        }
    }

    private func cleanupPullRequests() async {
        let daysToDeduct = (configStore.deleteAfterWeeks * 7) + 1
        let deleteOnlyClosed = configStore.deleteOnlyClosed
        let deleteFrom = Calendar.current.date(
            byAdding: .day, value: daysToDeduct * -1, to: Date()
        )!

        var filteredPullRequestMap = presentationState.latestPullRequests.filter { _, pullRequest in
            pullRequest.lastUpdated > deleteFrom
                || (deleteOnlyClosed && !pullRequest.isClosed)
        }

        // Enforce maximum cache size to prevent unbounded memory growth
        if filteredPullRequestMap.count > maxCacheSize {
            let sortedPRs = filteredPullRequestMap.values.sorted { $0.lastUpdated > $1.lastUpdated }
            let keysToKeep = Set(sortedPRs.prefix(maxCacheSize).map { $0.id })
            filteredPullRequestMap = filteredPullRequestMap.filter { keysToKeep.contains($0.key) }
            // swiftformat:disable redundantSelf
            logger.info("Limiting cache to \(self.maxCacheSize) most recent pull requests")
            // swiftformat:enable redundantSelf
        }

        let filteredPullRequestReadMap = pullRequestReadMap.filter { pullRequestId, _ in
            filteredPullRequestMap.index(forKey: pullRequestId) != nil
        }

        if filteredPullRequestMap.count != presentationState.latestPullRequests.count
            || filteredPullRequestReadMap.count != pullRequestReadMap.count
        {
            // swiftformat:disable redundantSelf
            logger.info(
                "Removing \(self.presentationState.latestPullRequests.count - filteredPullRequestMap.count) pull requests"
            )
            logger.info(
                "Removing \(self.pullRequestReadMap.count - filteredPullRequestReadMap.count) pull requests read info"
            )
            // swiftformat:enable redundantSelf
            await MainActor.run { [filteredPullRequestMap, filteredPullRequestReadMap] in
                self.pullRequestReadMap = filteredPullRequestReadMap
                self.pullRequestLastFetched = self.pullRequestLastFetched.filter {
                    filteredPullRequestMap.index(forKey: $0.key) != nil
                }
                self.presentationState.replaceLatest(
                    with: filteredPullRequestMap,
                    applyingWhileActive: self.shouldApplyCurrentRefreshImmediately
                )
                self.presentationStateDidChange()
            }
        }
    }
}
