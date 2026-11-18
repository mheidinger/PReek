import Foundation

struct JiraConfiguration: Equatable, Sendable {
    static let defaultJQL = "assignee = currentUser() AND statusCategory != Done ORDER BY priority DESC, updated DESC"

    var enabled: Bool
    var serverURL: String
    var token: String
    var jql: String

    init(enabled: Bool = false, serverURL: String = "", token: String = "", jql: String = defaultJQL) {
        self.enabled = enabled
        self.serverURL = serverURL
        self.token = token
        self.jql = jql
    }
}
