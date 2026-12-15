import Foundation
import Testing

struct PullRequestsRefreshTests {
    @MainActor @Test(arguments: [false, true])
    func retryAfterImportClearsOldRejectionBeforeFetchingNotifications(notificationsForbidden: Bool) async throws {
        let store = MemoryConfigStore(values: ConfigValues(token: "rejected"))
        let config = ConfigViewModel(store: store)
        let sharedConfig = ConfigViewModel(store: MemoryConfigStore(values: ConfigValues(
            token: "replacement",
            gitHubEnterpriseUrl: "https://github.example.invalid"
        )))
        let payload = try JSONEncoder().encode(#require(sharedConfig.getShareData()))
        let suite = "PullRequestsRefreshTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        weak var observedModel: PullRequestsViewModel?
        let model = PullRequestsViewModel(
            defaults: defaults,
            configStore: store,
            refreshRequests: .init(
                fetchViewer: {
                    guard store.values.token == "replacement" else { throw AppError.unauthorized }
                    #expect(store.values.gitHubEnterpriseUrl == "https://github.example.invalid")
                    return Viewer(login: "viewer", scopes: nil)
                },
                fetchNotifications: { _, _ in
                    let model = try #require(observedModel)
                    #expect(model.error == nil)
                    if notificationsForbidden { throw AppError.forbidden }
                    return []
                }
            )
        )
        observedModel = model

        await model.updatePullRequestsAndApply()
        guard case .unauthorized? = model.error as? AppError else {
            Issue.record("Expected the rejected PAT to be displayed")
            return
        }

        try config.importShareData(payload)
        #expect(store.values.token == "replacement")
        await model.updatePullRequestsAndApply()

        if notificationsForbidden {
            guard case .forbidden? = model.error as? AppError else {
                Issue.record("Expected the new notifications permission error")
                return
            }
        } else {
            #expect(model.error == nil)
            #expect(model.lastUpdated != nil)
        }
    }
}
