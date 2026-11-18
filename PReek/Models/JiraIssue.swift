import Foundation

struct JiraIssue: Identifiable, Equatable, Sendable, Codable {
    let id: String
    let key: String
    let summary: String
    let status: String
    let url: URL
    let description: String?
    let comments: [String]

    init(id: String, key: String, summary: String, status: String, url: URL, description: String? = nil, comments: [String] = []) {
        self.id = id
        self.key = key
        self.summary = summary
        self.status = status
        self.url = url
        self.description = description
        self.comments = comments
    }
}
