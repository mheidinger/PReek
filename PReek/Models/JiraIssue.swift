import Foundation

struct JiraIssue: Identifiable, Equatable, Sendable, Codable {
    let id: String
    let key: String
    let summary: String
    let status: String
    let url: URL
    let description: String?
    let comments: [String]
    let priority: String?
    let issueType: String?
    let updated: Date?
    let statusColorName: String?

    enum StatusColor: Hashable, Sendable {
        case neutral, blueGray, blue, green, yellow, brown, red
    }

    /// Jira versions report either ADG color names or AUI lozenge variants.
    var statusColor: StatusColor {
        switch statusColorName {
        case "default", "medium-gray": .neutral
        case "blue-gray": .blueGray
        case "inprogress": .blue
        case "success", "green": .green
        case "yellow": .yellow
        case "brown": .brown
        case "warm-red": .red
        default: .neutral
        }
    }

    init(id: String, key: String, summary: String, status: String, url: URL, description: String? = nil, comments: [String] = [], priority: String? = nil, issueType: String? = nil, updated: Date? = nil, statusColorName: String? = nil) {
        self.id = id
        self.key = key
        self.summary = summary
        self.status = status
        self.url = url
        self.description = description
        self.comments = comments
        self.priority = priority
        self.issueType = issueType
        self.updated = updated
        self.statusColorName = statusColorName
    }
}
