import Foundation

struct JiraService {
    enum ServiceError: LocalizedError, Equatable {
        case invalidConfiguration
        case unauthorized
        case forbidden
        case invalidQuery
        case notFound
        case rateLimited
        case redirectRejected
        case invalidResponse
        case network
        case server

        var errorDescription: String? {
            switch self {
            case .invalidConfiguration:
                return String(localized: "Enter a valid HTTPS Jira server URL and personal access token.")
            case .unauthorized:
                return String(localized: "Jira authentication failed. Check your personal access token.")
            case .forbidden:
                return String(localized: "Your Jira token does not have permission to access this resource.")
            case .invalidQuery:
                return String(localized: "Jira rejected the request. Check your JQL filter.")
            case .notFound:
                return String(localized: "The Jira issue or API endpoint was not found.")
            case .rateLimited:
                return String(localized: "Jira is limiting requests. Try again later.")
            case .redirectRejected:
                return String(localized: "Jira redirected the request. Use the direct Jira server URL, not an SSO login URL.")
            case .invalidResponse:
                return String(localized: "Jira returned an invalid response.")
            case .network:
                return String(localized: "Could not connect to Jira.")
            case .server:
                return String(localized: "The Jira server could not complete the request.")
            }
        }
    }

    private let configuration: JiraConfiguration
    private let session: URLSession

    init(configuration: JiraConfiguration, session: URLSession = .shared) {
        self.configuration = configuration
        self.session = session
    }

    func testConnection() async throws -> String {
        let identity: Identity = try await get(path: ["myself"])
        guard identity.active != false,
              let identifier = identity.name ?? identity.key,
              !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw ServiceError.unauthorized }
        if let displayName = identity.displayName, !displayName.isEmpty {
            return displayName
        }
        return identifier
    }

    func issues() async throws -> [JiraIssue] {
        guard !configuration.jql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ServiceError.invalidQuery
        }
        let browseBaseURL = try baseURL().appendingPathComponent("browse")
        var result: [JiraIssue] = []
        var seen = Set<String>()
        var startAt = 0
        while true {
            try Task.checkCancellation()
            let page: SearchPage = try await get(path: ["search"], query: [
                URLQueryItem(name: "jql", value: configuration.jql),
                URLQueryItem(name: "fields", value: "summary,status,priority,issuetype,updated"),
                URLQueryItem(name: "startAt", value: String(startAt)),
                URLQueryItem(name: "maxResults", value: "100"),
            ])
            var added = false
            for issue in page.issues {
                if seen.insert(issue.id).inserted {
                    try result.append(model(issue, browseBaseURL: browseBaseURL))
                    added = true
                }
            }
            guard let next = try nextPage(startAt: startAt, receivedStart: page.startAt, count: page.issues.count, total: page.total) else {
                return result
            }
            // A server ignoring pagination must not spin indefinitely when total is absent.
            guard added else {
                throw ServiceError.invalidResponse
            }
            startAt = next
        }
    }

    func issue(key: String) async throws -> JiraIssue {
        guard Self.validKey(key) else { throw ServiceError.invalidConfiguration }
        let detail: IssueDTO = try await get(path: ["issue", key], query: [
            URLQueryItem(name: "fields", value: "summary,status,description,priority,issuetype,updated"),
        ])
        guard Self.validKey(detail.key), !detail.id.isEmpty else { throw ServiceError.invalidResponse }
        let browseBaseURL = try baseURL().appendingPathComponent("browse")
        var comments: [String] = []
        var seen = Set<String>()
        var startAt = 0
        while true {
            try Task.checkCancellation()
            let page: CommentsPage = try await get(path: ["issue", detail.key, "comment"], query: [
                URLQueryItem(name: "startAt", value: String(startAt)),
                URLQueryItem(name: "maxResults", value: "100"),
            ])
            var added = false
            for comment in page.comments where seen.insert(comment.id).inserted {
                comments.append(comment.body)
                added = true
            }
            guard let next = try nextPage(startAt: startAt, receivedStart: page.startAt, count: page.comments.count, total: page.total) else {
                return try model(detail, browseBaseURL: browseBaseURL, comments: comments)
            }
            guard added else { throw ServiceError.invalidResponse }
            startAt = next
        }
    }

    /// Lifecycle checks are independent of the configured list query and discussion.
    func cleanupState(issueURL: URL) async throws -> (completed: Bool, title: String?) {
        let base = try baseURL()
        guard let supplied = URLComponents(url: issueURL, resolvingAgainstBaseURL: false),
              let configured = URLComponents(url: base, resolvingAgainstBaseURL: false),
              supplied.scheme?.lowercased() == "https",
              supplied.host?.lowercased() == configured.host?.lowercased(),
              (supplied.port ?? 443) == (configured.port ?? 443),
              supplied.user == nil, supplied.password == nil,
              supplied.query == nil, supplied.fragment == nil,
              Self.validKey(issueURL.lastPathComponent),
              supplied.percentEncodedPath == URLComponents(
                  url: base.appendingPathComponent("browse").appendingPathComponent(issueURL.lastPathComponent),
                  resolvingAgainstBaseURL: false
              )?.percentEncodedPath
        else { throw ServiceError.invalidConfiguration }
        let issue: CompletionIssue = try await get(path: ["issue", issueURL.lastPathComponent], query: [
            URLQueryItem(name: "fields", value: "status,resolution,resolutiondate,summary"),
        ])
        guard issue.key == issueURL.lastPathComponent else { throw ServiceError.invalidResponse }
        switch issue.fields.status.statusCategory.key {
        case "done": return (true, issue.fields.summary)
        case "new", "indeterminate": return (false, issue.fields.summary)
        default: throw ServiceError.invalidResponse
        }
    }

    private func nextPage(startAt: Int, receivedStart: Int, count: Int, total: Int?) throws -> Int? {
        guard receivedStart == startAt, receivedStart >= 0, total.map({ $0 >= 0 }) ?? true,
              count <= Int.max - startAt
        else { throw ServiceError.invalidResponse }
        guard count > 0 else {
            if let total, total > startAt {
                throw ServiceError.invalidResponse
            }
            return nil
        }
        let next = startAt + count
        return total.map { next >= $0 } == true ? nil : next
    }

    private func model(_ issue: IssueDTO, browseBaseURL: URL, comments: [String] = []) throws -> JiraIssue {
        guard !issue.id.isEmpty, Self.validKey(issue.key) else { throw ServiceError.invalidResponse }
        let browseURL = browseBaseURL.appendingPathComponent(issue.key)
        return JiraIssue(id: issue.id, key: issue.key, summary: issue.fields.summary, status: issue.fields.status.name,
                         url: browseURL, description: issue.fields.description, comments: comments,
                         priority: issue.fields.priority?.name, issueType: issue.fields.issuetype?.name, updated: issue.fields.updated,
                         statusColorName: issue.fields.status.statusCategory?.colorName)
    }

    private static func validKey(_ key: String) -> Bool {
        key.range(of: "^[A-Za-z][A-Za-z0-9_]*-[0-9]+$", options: .regularExpression) != nil
    }

    private func baseURL() throws -> URL {
        let text = configuration.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: text),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.port.map({ (1 ... 65535).contains($0) }) ?? true,
              !text.contains("\\"),
              let url = components.url
        else { throw ServiceError.invalidConfiguration }
        for segment in components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false) {
            guard let decoded = String(segment).removingPercentEncoding,
                  decoded != ".", decoded != "..", !decoded.contains("/"), !decoded.contains("\\"),
                  !decoded.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { throw ServiceError.invalidConfiguration }
        }
        return url
    }

    private func get<Response: Decodable>(path: [String], query: [URLQueryItem] = []) async throws -> Response {
        let token = configuration.token
        guard !token.isEmpty, token.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value <= 126 }) else {
            throw ServiceError.invalidConfiguration
        }
        var url = try baseURL().appendingPathComponent("rest/api/2")
        for component in path {
            guard !component.isEmpty, component != ".", component != "..", !component.contains("/"), !component.contains("\\") else {
                throw ServiceError.invalidResponse
            }
            url.appendPathComponent(component)
        }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ServiceError.invalidConfiguration
        }
        components.queryItems = query.isEmpty ? nil : query
        // Jira's query decoder treats '+' as a form-encoded space, not a literal plus.
        if let encodedQuery = components.percentEncodedQuery, encodedQuery.contains("+") {
            components.percentEncodedQuery = encodedQuery.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let requestURL = components.url else { throw ServiceError.invalidConfiguration }
        var request = URLRequest(url: requestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: RejectRedirects())
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            // URLSession errors can contain request URLs; do not expose transport or response bodies.
            throw ServiceError.network
        }
        guard let http = response as? HTTPURLResponse, http.url == requestURL else {
            throw ServiceError.invalidResponse
        }
        switch http.statusCode {
        case 200 ... 299: break
        case 300 ... 399: throw ServiceError.redirectRejected
        case 400: throw ServiceError.invalidQuery
        case 401: throw ServiceError.unauthorized
        case 403: throw ServiceError.forbidden
        case 404: throw ServiceError.notFound
        case 429: throw ServiceError.rateLimited
        default: throw ServiceError.server
        }
        if http.value(forHTTPHeaderField: "X-AUSERNAME")?.lowercased() == "anonymous" {
            throw ServiceError.unauthorized
        }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .custom { decoder in
                let value = try decoder.singleValueContainer().decode(String.self)
                return try Date.ISO8601FormatStyle().parse(value)
            }
            return try decoder.decode(Response.self, from: data)
        } catch {
            throw ServiceError.invalidResponse
        }
    }

    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                        newRequest _: URLRequest, completionHandler: @escaping (URLRequest?) -> Void)
        {
            completionHandler(nil)
        }

        func urlSession(_: URLSession, task _: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void)
        {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
                completionHandler(.performDefaultHandling, nil)
            } else {
                // A Jira PAT must not fall back to unrelated credentials from the shared session.
                completionHandler(.useCredential, nil)
            }
        }
    }

    private struct Identity: Decodable {
        let name: String?
        let key: String?
        let displayName: String?
        let active: Bool?
    }

    private struct CompletionIssue: Decodable {
        let key: String
        let fields: Fields

        struct Fields: Decodable {
            let status: Status
            let summary: String?
        }

        struct Status: Decodable {
            let statusCategory: Category
        }

        struct Category: Decodable {
            let key: String
        }
    }

    private struct IssueDTO: Decodable {
        let id: String
        let key: String
        let fields: Fields

        struct Fields: Decodable {
            let summary: String
            let status: Status
            let description: String?
            let priority: NamedField?
            let issuetype: NamedField?
            let updated: Date?
        }

        struct Status: Decodable {
            let name: String
            let statusCategory: Category?
        }

        struct Category: Decodable {
            let colorName: String?
        }

        struct NamedField: Decodable {
            let name: String
        }
    }

    private struct SearchPage: Decodable {
        let startAt: Int
        let total: Int?
        let issues: [IssueDTO]
    }

    private struct CommentsPage: Decodable {
        let startAt: Int
        let total: Int?
        let comments: [CommentDTO]
    }

    private struct CommentDTO: Decodable {
        let id: String
        let body: String
    }
}
