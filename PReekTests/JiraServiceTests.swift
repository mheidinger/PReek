import Foundation
import Testing

struct JiraServiceTests {
    @Test func connectionUsesBearerAndContextPathWithoutCookies() async throws {
        let fixture = JiraHTTPFixture { request in
            #expect(request.url?.path == "/jira/rest/api/2/myself")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer jira-secret")
            #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
            #expect(!request.httpShouldHandleCookies)
            return .json(#"{"name":"someone","displayName":"Someone","active":true}"#)
        }
        defer { fixture.close() }
        #expect(try await fixture.service.testConnection() == "Someone")
        #expect(fixture.requests.count == 1)
    }

    @Test(arguments: [
        "http://jira.invalid", "https://user:password@jira.invalid/jira", "https://jira.invalid?token=secret",
        "https://jira.invalid/#fragment", "https://jira.invalid/jira/%2e%2e", "https://jira.invalid/jira%2fother",
        "https://jira.invalid/jira%5cother", "https://jira.invalid:0/jira",
    ])
    func rejectsUnsafeBaseURLsBeforeSendingCredentials(_ serverURL: String) async throws {
        let fixture = JiraHTTPFixture { _ in
            Issue.record("Unsafe configuration must not send a request")
            return .json("{}")
        }
        defer { fixture.close() }
        var configuration = fixture.configuration
        configuration.serverURL = serverURL
        await #expect(throws: JiraService.ServiceError.invalidConfiguration) {
            try await JiraService(configuration: configuration, session: fixture.session).testConnection()
        }
        #expect(fixture.requests.isEmpty)
    }

    @Test func rejectsHeaderInjectionAndEmptyQueryWithoutNetwork() async throws {
        let fixture = JiraHTTPFixture { _ in
            Issue.record("Invalid configuration must not send a request")
            return .json("{}")
        }
        defer { fixture.close() }
        var configuration = fixture.configuration
        configuration.token = "secret\r\nX-Injected: value"
        await #expect(throws: JiraService.ServiceError.invalidConfiguration) {
            try await JiraService(configuration: configuration, session: fixture.session).testConnection()
        }
        configuration = fixture.configuration
        configuration.jql = "  \n"
        await #expect(throws: JiraService.ServiceError.invalidQuery) {
            try await JiraService(configuration: configuration, session: fixture.session).issues()
        }
        #expect(fixture.requests.isEmpty)
    }

    @Test func connectionRequiresAuthenticatedIdentityNotSearchAccess() async throws {
        let fixture = JiraHTTPFixture { _ in .json(#"{"displayName":"Anonymous"}"#) }
        defer { fixture.close() }
        await #expect(throws: JiraService.ServiceError.unauthorized) { try await fixture.service.testConnection() }
    }

    @Test(arguments: [301, 302, 307, 308])
    func rejectsRedirectResponsesWithoutFollowingLocation(_ status: Int) async throws {
        let fixture = JiraHTTPFixture { _ in
            JiraHTTPFixture.Response(status: status, body: "", headers: ["Location": "https://sso.invalid/login"])
        }
        defer { fixture.close() }
        await #expect(throws: JiraService.ServiceError.redirectRejected) { try await fixture.service.testConnection() }
        #expect(fixture.requests.count == 1)
    }

    @Test func paginatesWithServerClampedPagesAndPreservesJQL() async throws {
        let jql = #"assignee = currentUser() AND summary ~ "a+b & c""#
        let fixture = JiraHTTPFixture { request in
            let url = try #require(request.url)
            let encodedQuery = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
            var parameters: [String: String] = [:]
            for item in encodedQuery.split(separator: "&") {
                let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let value = try #require(pair.last)
                parameters[String(pair[0])] = String(value).replacingOccurrences(of: "+", with: " ").removingPercentEncoding
            }
            #expect(parameters["jql"] == jql)
            let start = parameters["startAt"]
            switch start {
            case "0": return .json(Self.searchPage(start: 0, total: 3, issues: [Self.issueJSON(1)]))
            case "1": return .json(Self.searchPage(start: 1, total: 3, issues: [Self.issueJSON(2)]))
            case "2": return .json(Self.searchPage(start: 2, total: 3, issues: [Self.issueJSON(3)]))
            default:
                Issue.record("Unexpected Jira offset \(String(describing: start)) in \(String(describing: request.url))")
                return .json("{}")
            }
        }
        defer { fixture.close() }
        var configuration = fixture.configuration
        configuration.jql = jql
        let issues = try await JiraService(configuration: configuration, session: fixture.session).issues()
        #expect(issues.map(\.key) == ["PROJ-1", "PROJ-2", "PROJ-3"])
        #expect(issues.first?.url.absoluteString == "\(configuration.serverURL)/browse/PROJ-1")
        #expect(fixture.requests.count == 3)
    }

    @Test(arguments: [
        "2026-11-19T09:30:00.000+0000",
        "2026-11-19T10:30:00.000+01:00",
        "2026-11-19T09:30:00Z",
    ])
    func mapsTicketMetadataAndJiraTimestampOffsets(_ timestamp: String) async throws {
        let issueJSON = """
        {"id":"1","key":"PROJ-1","fields":{"summary":"Fix login","status":{"name":"Open","statusCategory":{"colorName":"green"}},
        "priority":{"name":"Critical"},"issuetype":{"name":"Bug"},"updated":"\(timestamp)"}}
        """
        let fixture = JiraHTTPFixture { request in
            if request.url!.path.hasSuffix("/comment") {
                return .json(#"{"startAt":0,"total":0,"comments":[]}"#)
            }
            if request.url!.path.hasSuffix("/search") {
                return .json(Self.searchPage(start: 0, total: 1, issues: [issueJSON]))
            }
            return .json(issueJSON)
        }
        defer { fixture.close() }
        let listed = try #require(try await fixture.service.issues().first)
        let detail = try await fixture.service.issue(key: "PROJ-1")
        for issue in [listed, detail] {
            #expect(issue.priority == "Critical")
            #expect(issue.issueType == "Bug")
            #expect(issue.updated == Date(timeIntervalSince1970: 1_795_080_600))
            #expect(issue.statusColorName == "green")
        }
    }

    @Test(arguments: ["", #","priority":null,"issuetype":null,"updated":null"#])
    func missingMetadataDoesNotHideTickets(_ metadata: String) async throws {
        let fixture = JiraHTTPFixture { _ in
            .json(Self.searchPage(start: 0, total: 1, issues: [
                """
                {"id":"1","key":"PROJ-1","fields":{"summary":"Fix login","status":{"name":"Open"}\(metadata)}}
                """,
            ]))
        }
        defer { fixture.close() }
        let issue = try #require(try await fixture.service.issues().first)
        #expect(issue.key == "PROJ-1")
        #expect(issue.priority == nil)
        #expect(issue.issueType == nil)
        #expect(issue.updated == nil)
        #expect(issue.statusColorName == nil)
        #expect(issue.statusColor == .neutral)
    }

    @Test(arguments: [
        #"null"#,
        #"{}"#,
        #"{"colorName":null}"#,
        #"{"colorName":"future-color"}"#,
    ])
    func unfamiliarStatusCategoryDoesNotHideTickets(_ category: String) async throws {
        let fixture = JiraHTTPFixture { _ in
            .json(Self.searchPage(start: 0, total: 1, issues: [
                """
                {"id":"1","key":"PROJ-1","fields":{"summary":"Fix login",
                "status":{"name":"Custom status","statusCategory":\(category)}}}
                """,
            ]))
        }
        defer { fixture.close() }
        let issue = try #require(try await fixture.service.issues().first)
        #expect(issue.status == "Custom status")
        #expect(issue.statusColorName == (category.contains("future-color") ? "future-color" : nil))
    }

    @Test(arguments: [
        ("default", JiraIssue.StatusColor.neutral),
        ("inprogress", .blue),
        ("success", .green),
        ("medium-gray", .neutral),
        ("blue-gray", .blueGray),
        ("yellow", .yellow),
        ("green", .green),
        ("brown", .brown),
        ("warm-red", .red),
        ("future-color", .neutral),
    ])
    func mapsReportedStatusColorsToBadgePalette(_ colorName: String, expected: JiraIssue.StatusColor) async throws {
        let fixture = JiraHTTPFixture { _ in
            .json(Self.searchPage(start: 0, total: 1, issues: [
                """
                {"id":"1","key":"PROJ-1","fields":{"summary":"Fix login",
                "status":{"name":"Custom workflow status","statusCategory":{"colorName":"\(colorName)"}}}}
                """,
            ]))
        }
        defer { fixture.close() }
        let issue = try #require(try await fixture.service.issues().first)
        #expect(issue.statusColor == expected)
    }

    @Test func supportsMissingTotalAndStopsOnEmptyPage() async throws {
        let fixture = JiraHTTPFixture { request in
            let start = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "startAt" }!.value!
            return .json(Self.searchPage(start: Int(start)!, total: nil, issues: start == "0" ? [Self.issueJSON(1)] : []))
        }
        defer { fixture.close() }
        #expect(try await fixture.service.issues().count == 1)
        #expect(fixture.requests.count == 2)
    }

    @Test func rejectsPaginationThatDoesNotAdvance() async throws {
        let fixture = JiraHTTPFixture { _ in .json(Self.searchPage(start: 0, total: 5, issues: [Self.issueJSON(1)])) }
        defer { fixture.close() }
        await #expect(throws: JiraService.ServiceError.invalidResponse) { try await fixture.service.issues() }
        #expect(fixture.requests.count == 2)
    }

    @Test func rejectsRepeatedPagesEvenWhenOffsetChangesAndTotalMissing() async throws {
        let fixture = JiraHTTPFixture { request in
            let start = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "startAt" }!.value!
            return .json(Self.searchPage(start: Int(start)!, total: nil, issues: [Self.issueJSON(1)]))
        }
        defer { fixture.close() }
        await #expect(throws: JiraService.ServiceError.invalidResponse) { try await fixture.service.issues() }
        #expect(fixture.requests.count == 2)
    }

    @Test func detailFetchesFreshDescriptionAndAllCommentPages() async throws {
        let fixture = JiraHTTPFixture { request in
            if request.url!.path.hasSuffix("/comment") {
                let start = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "startAt" }!.value!
                return .json("{\"startAt\":\(start),\"total\":2,\"comments\":[{\"id\":\"\(start)\",\"body\":\"Comment \(start)\"}]}")
            }
            #expect(request.url?.path == "/jira/rest/api/2/issue/PROJ-1")
            return .json(Self.issueJSON(1, description: "Fresh description"))
        }
        defer { fixture.close() }
        let issue = try await fixture.service.issue(key: "PROJ-1")
        #expect(issue.description == "Fresh description")
        #expect(issue.comments == ["Comment 0", "Comment 1"])
        #expect(fixture.requests.count == 3)
    }

    @Test func rejectsPrematureEmptyCommentPageInsteadOfReturningIncompleteContext() async throws {
        let fixture = JiraHTTPFixture { request in
            if request.url!.path.hasSuffix("/comment") {
                let start = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "startAt" }!.value!
                if start == "0" {
                    return .json(#"{"startAt":0,"total":2,"comments":[{"id":"first","body":"First comment"}]}"#)
                }
                return .json(#"{"startAt":1,"total":2,"comments":[]}"#)
            }
            return .json(Self.issueJSON(1, description: "Fresh description"))
        }
        defer { fixture.close() }
        await #expect(throws: JiraService.ServiceError.invalidResponse) {
            try await fixture.service.issue(key: "PROJ-1")
        }
        #expect(fixture.requests.count == 3)
    }

    @Test func rejectsUnsafeIssueKeysBeforeNetwork() async throws {
        let fixture = JiraHTTPFixture { _ in
            Issue.record("Unsafe issue keys must not send a request")
            return .json("{}")
        }
        defer { fixture.close() }
        await #expect(throws: JiraService.ServiceError.invalidConfiguration) { try await fixture.service.issue(key: "../myself") }
        #expect(fixture.requests.isEmpty)
    }

    @Test(arguments: ["done", "new", "indeterminate"])
    func completionUsesOnlyDirectStatusCategory(_ category: String) async throws {
        let fixture = JiraHTTPFixture { request in
            #expect(request.url?.path == "/jira/rest/api/2/issue/PROJ-1")
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            #expect(query == [URLQueryItem(name: "fields", value: "status,resolution,resolutiondate,summary")])
            return .json("""
            {"key":"PROJ-1","fields":{"summary":"Improve trip search","status":{"name":"Done","statusCategory":{"key":"\(category)"}},"resolution":{"name":"Fixed"},"resolutiondate":"2026-01-01"}}
            """)
        }
        defer { fixture.close() }
        var configuration = fixture.configuration
        configuration.jql = ""
        let service = JiraService(configuration: configuration, session: fixture.session)
        let url = try #require(URL(string: configuration.serverURL + "/browse/PROJ-1"))
        let state = try await service.cleanupState(issueURL: url)
        #expect(state.completed == (category == "done"))
        #expect(state.title == "Improve trip search")
        #expect(fixture.requests.count == 1)
    }

    @Test(arguments: [
        #"{"key":"PROJ-1","fields":{"status":{"name":"Done"},"resolution":{"name":"Fixed"}}}"#,
        #"{"key":"PROJ-1","fields":{"status":{"statusCategory":{"key":"Done"}}}}"#,
        #"{"key":"PROJ-1","fields":{"status":{"statusCategory":{"key":"unknown"}}}}"#,
        #"{"key":"PROJ-2","fields":{"status":{"statusCategory":{"key":"done"}}}}"#,
        #"{"key":"PROJ-1","fields":{"status":{"statusCategory":null}}}"#,
    ])
    func completionTreatsMissingUnknownAndMismatchedStatusAsUnavailable(_ body: String) async throws {
        let fixture = JiraHTTPFixture { _ in .json(body) }
        defer { fixture.close() }
        let url = try #require(URL(string: fixture.configuration.serverURL + "/browse/PROJ-1"))
        await #expect(throws: JiraService.ServiceError.invalidResponse) {
            try await fixture.service.cleanupState(issueURL: url)
        }
    }

    @Test(arguments: [401, 403, 404, 429, 500])
    func completionDoesNotInterpretUnavailableIssuesAsOpenOrDone(_ status: Int) async throws {
        let fixture = JiraHTTPFixture { _ in .init(status: status, body: "unavailable", headers: [:]) }
        defer { fixture.close() }
        let url = try #require(URL(string: fixture.configuration.serverURL + "/browse/PROJ-1"))
        await #expect(throws: JiraService.ServiceError.self) {
            try await fixture.service.cleanupState(issueURL: url)
        }
    }

    @Test(arguments: [
        "https://other.invalid/jira/browse/PROJ-1",
        "/other/browse/PROJ-1", "/jira-other/browse/PROJ-1", "/jira/browse/PROJ-1?secret=1",
        "/jira/browse/PROJ-1#fragment", "/jira/browse/../PROJ-1", "/jira/browse/PROJ%2D1",
    ])
    func completionRejectsForeignServerOrContextBeforeSendingCredentials(_ value: String) async throws {
        let fixture = JiraHTTPFixture { _ in
            Issue.record("Foreign issue URL must not send a request")
            return .json("{}")
        }
        defer { fixture.close() }
        let host = try #require(URL(string: fixture.configuration.serverURL)?.host)
        let url = try #require(URL(string: value.hasPrefix("https:") ? value : "https://\(host)" + value))
        await #expect(throws: JiraService.ServiceError.invalidConfiguration) {
            try await fixture.service.cleanupState(issueURL: url)
        }
        #expect(fixture.requests.isEmpty)
    }

    @Test func completionRejectsCredentialBearingAndWrongOriginURLsWithoutNetwork() async throws {
        let fixture = JiraHTTPFixture { _ in
            Issue.record("Unsafe issue URL must not send a request")
            return .json("{}")
        }
        defer { fixture.close() }
        let base = try #require(URLComponents(string: fixture.configuration.serverURL + "/browse/PROJ-1"))
        var credentials = base
        credentials.user = "jira-secret"
        var insecure = base
        insecure.scheme = "http"
        var wrongPort = base
        wrongPort.port = 444
        for components in [credentials, insecure, wrongPort] {
            await #expect(throws: JiraService.ServiceError.invalidConfiguration) {
                try await fixture.service.cleanupState(issueURL: #require(components.url))
            }
        }
        #expect(fixture.requests.isEmpty)
    }

    @Test func completionPreservesNetworkFailureAsUnavailable() async throws {
        let fixture = JiraHTTPFixture { _ in throw URLError(.cannotConnectToHost) }
        defer { fixture.close() }
        let url = try #require(URL(string: fixture.configuration.serverURL + "/browse/PROJ-1"))
        await #expect(throws: JiraService.ServiceError.network) {
            try await fixture.service.cleanupState(issueURL: url)
        }
    }

    @Test func authFailureDoesNotExposeServerBodyOrCredentials() async throws {
        let fixture = JiraHTTPFixture { _ in
            JiraHTTPFixture.Response(status: 401, body: "jira-secret confidential server error", headers: [:])
        }
        defer { fixture.close() }
        do {
            _ = try await fixture.service.issues()
            Issue.record("Expected authentication failure")
        } catch {
            #expect(error as? JiraService.ServiceError == .unauthorized)
            #expect(!error.localizedDescription.contains("jira-secret"))
            #expect(!error.localizedDescription.contains("confidential"))
        }
    }

    @MainActor @Test func configurationPersistenceDoesNotChangeGitHubSharingSchema() throws {
        let jira = JiraConfiguration(enabled: true, serverURL: "https://jira.invalid/context", token: "never-share-jira-secret", jql: "project = PROJ")
        let store = MemoryConfigStore(values: ConfigValues(token: "github-secret", jira: jira))
        let config = ConfigViewModel(store: store)
        #expect(config.jira == jira)
        config.jira.jql = "project = OTHER"
        config.saveSettings()
        #expect(store.values.jira.jql == "project = OTHER")
        let shared = try JSONEncoder().encode(#require(config.getShareData()))
        let text = String(decoding: shared, as: UTF8.self)
        #expect(!text.contains("never-share-jira-secret"))
        #expect(!text.contains("jira"))
        try config.importShareData(shared)
        #expect(config.jira.token == jira.token)
        #expect(config.jira.jql == "project = OTHER")
        #expect(JiraConfiguration().jql == JiraConfiguration.defaultJQL)
        #expect(!JiraConfiguration().enabled)
    }

    @MainActor @Test func offlineModelNeverRefreshesOrErasesFixturesWhenConfigChanges() async throws {
        let fixture = JiraHTTPFixture { _ in
            Issue.record("Offline model must not request Jira")
            return .json("{}")
        }
        defer { fixture.close() }
        let config = ConfigViewModel(store: MemoryConfigStore(values: ConfigValues(jira: fixture.configuration)))
        let issue = try JiraIssue(id: "1", key: "PROJ-1", summary: "Offline", status: "Open", url: #require(URL(string: "https://jira.invalid/browse/PROJ-1")))
        let date = Date(timeIntervalSince1970: 100)
        let model = JiraIssuesViewModel(config: config, offlineIssues: [issue], offlineState: .init(isRefreshing: true, lastUpdated: date), session: fixture.session)
        model.start()
        config.jira.enabled = false
        await model.refresh()
        model.stop()
        #expect(model.issues == [issue])
        #expect(model.lastUpdated == date)
        #expect(!model.isRefreshing)
        #expect(fixture.requests.isEmpty)
    }

    @MainActor @Test func liveRefreshPreservesListOnFailureAndClearsDataOnConfigChange() async {
        let fixture = JiraHTTPFixture { _ in
            .json(Self.searchPage(start: 0, total: 1, issues: [Self.issueJSON(1)]))
        }
        defer { fixture.close() }
        let config = ConfigViewModel(store: MemoryConfigStore(values: ConfigValues(jira: fixture.configuration)))
        let model = JiraIssuesViewModel(config: config, session: fixture.session)
        await model.refresh()
        #expect(model.issues.count == 1)
        #expect(model.lastUpdated != nil)
        fixture.handler = { _ in JiraHTTPFixture.Response(status: 503, body: "", headers: [:]) }
        await model.refresh()
        #expect(model.issues.count == 1)
        #expect(model.error as? JiraService.ServiceError == .server)
        fixture.handler = { _ in JiraHTTPFixture.Response(status: 401, body: "", headers: [:]) }
        config.jira.token = "expired"
        #expect(model.issues.isEmpty)
        #expect(model.lastUpdated == nil)
        #expect(model.error == nil)
        await model.refresh()
        #expect(model.error as? JiraService.ServiceError == .unauthorized)
        config.jira.enabled = false
        let count = fixture.requests.count
        await model.refresh()
        #expect(fixture.requests.count == count)
        #expect(model.error == nil)
    }

    @MainActor @Test func configurationChangeCancelsAnObsoleteInFlightRefresh() async {
        let gate = JiraResponseGate()
        let fixture = JiraHTTPFixture { request in
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer jira-secret" {
                var response = JiraHTTPFixture.Response.json(Self.searchPage(start: 0, total: 1, issues: [Self.issueJSON(1)]))
                response.gate = gate
                return response
            }
            return .json(Self.searchPage(start: 0, total: 1, issues: [Self.issueJSON(2)]))
        }
        defer { fixture.close() }
        let config = ConfigViewModel(store: MemoryConfigStore(values: ConfigValues(jira: fixture.configuration)))
        let model = JiraIssuesViewModel(config: config, session: fixture.session)
        let obsolete = Task { await model.refresh() }
        await gate.waitForRequest()
        config.jira.token = "replacement"
        #expect(model.issues.isEmpty)
        await model.refresh()
        gate.release()
        await obsolete.value
        #expect(model.issues.map(\.key) == ["PROJ-2"])
        #expect(!model.isRefreshing)
        #expect(model.error == nil)
    }

    private static func issueJSON(_ number: Int, description: String? = nil) -> String {
        let descriptionField = description.map { ",\"description\":\"\($0)\"" } ?? ""
        return "{\"id\":\"\(number)\",\"key\":\"PROJ-\(number)\",\"fields\":{\"summary\":\"Issue \(number)\",\"status\":{\"name\":\"Open\"}\(descriptionField)}}"
    }

    private static func searchPage(start: Int, total: Int?, issues: [String]) -> String {
        let totalField = total.map { ",\"total\":\($0)" } ?? ""
        return "{\"startAt\":\(start),\"maxResults\":1\(totalField),\"issues\":[\(issues.joined(separator: ","))]}"
    }
}

private final class JiraHTTPFixture: @unchecked Sendable {
    struct Response {
        let status: Int
        let body: String
        let headers: [String: String]
        var gate: JiraResponseGate? = nil

        static func json(_ body: String) -> Response {
            Response(status: 200, body: body, headers: ["Content-Type": "application/json"])
        }
    }

    private let lock = NSLock()
    private var recordedRequests: [URLRequest] = []
    private var requestHandler: (URLRequest) throws -> Response
    let session: URLSession
    let configuration: JiraConfiguration

    var handler: (URLRequest) throws -> Response {
        get { lock.withLock { requestHandler } }
        set { lock.withLock { requestHandler = newValue } }
    }

    var requests: [URLRequest] {
        lock.withLock { recordedRequests }
    }

    var service: JiraService {
        JiraService(configuration: configuration, session: session)
    }

    init(handler: @escaping (URLRequest) throws -> Response) {
        requestHandler = handler
        let host = "jira-\(UUID().uuidString.lowercased()).invalid"
        configuration = JiraConfiguration(enabled: true, serverURL: "https://\(host)/jira", token: "jira-secret")
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [JiraURLProtocol.self]
        sessionConfiguration.httpCookieStorage = nil
        sessionConfiguration.urlCredentialStorage = nil
        session = URLSession(configuration: sessionConfiguration)
        JiraURLProtocol.register(host: host, fixture: self)
    }

    func close() {
        session.invalidateAndCancel()
        JiraURLProtocol.unregister(host: URL(string: configuration.serverURL)!.host!)
    }

    func respond(to request: URLRequest) throws -> Response {
        let handler = lock.withLock {
            recordedRequests.append(request)
            return requestHandler
        }
        return try handler(request)
    }
}

private final class JiraURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var fixtures: [String: JiraHTTPFixture] = [:]
    private let stateLock = NSLock()
    private var stopped = false

    static func register(host: String, fixture: JiraHTTPFixture) {
        lock.withLock { fixtures[host] = fixture }
    }

    static func unregister(host: String) {
        _ = lock.withLock { fixtures.removeValue(forKey: host) }
    }

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        do {
            let fixture = Self.lock.withLock { Self.fixtures[request.url?.host ?? ""] }
            guard let fixture else {
                throw URLError(.unsupportedURL)
            }
            let response = try fixture.respond(to: request)
            let http = HTTPURLResponse(url: request.url!, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: response.headers)!
            let deliver = { [weak self] in
                guard let self, !self.stateLock.withLock({ self.stopped }) else { return }
                self.client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: Data(response.body.utf8))
                self.client?.urlProtocolDidFinishLoading(self)
            }
            if let gate = response.gate {
                gate.hold(deliver)
            } else {
                deliver()
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        stateLock.withLock { stopped = true }
    }
}

private final class JiraResponseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var delivery: (() -> Void)?
    private var waiter: CheckedContinuation<Void, Never>?

    func hold(_ delivery: @escaping () -> Void) {
        let waiter = lock.withLock {
            self.delivery = delivery
            let waiter = self.waiter
            self.waiter = nil
            return waiter
        }
        waiter?.resume()
    }

    func waitForRequest() async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock {
                if delivery != nil {
                    return true
                }
                waiter = continuation
                return false
            }
            if ready {
                continuation.resume()
            }
        }
    }

    func release() {
        let delivery = lock.withLock {
            let delivery = self.delivery
            self.delivery = nil
            return delivery
        }
        delivery?()
    }
}
