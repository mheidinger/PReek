import Combine
import SwiftUI

class ConfigService {
    /// Emits when the excluded users list changes so the pull request list can re-filter without refetching.
    static let excludedUsersDidChange = PassthroughSubject<Void, Never>()

    @OptionalKeychainStorage("gitHubEnterpriseUrl") static var gitHubEnterpriseUrl: String? = nil
    @OptionalKeychainStorage("token") static var token: String? = nil
    @OptionalKeychainStorage("jiraServerURL") private static var jiraServerURL: String? = nil
    @OptionalKeychainStorage("jiraToken") private static var jiraToken: String? = nil
    @OptionalKeychainStorage("jiraJQL") private static var jiraJQL: String? = nil
    @AppStorage("jiraEnabled") private static var jiraEnabled = false

    static var jira: JiraConfiguration {
        get {
            JiraConfiguration(
                enabled: jiraEnabled,
                serverURL: jiraServerURL ?? "",
                token: jiraToken ?? "",
                jql: jiraJQL ?? JiraConfiguration.defaultJQL
            )
        }
        set {
            jiraServerURL = newValue.serverURL
            jiraToken = newValue.token
            jiraJQL = newValue.jql
            jiraEnabled = newValue.enabled
        }
    }

    @AppStorage("onStartFetchWeeks") static var onStartFetchWeeks: Int = 1
    @AppStorage("deleteAfterWeeks") static var deleteAfterWeeks: Int = 1
    @AppStorage("deleteOnlyClosed") static var deleteOnlyClosed: Bool = true
    @AppStorage("markApprovedPullRequestsAsRead") static var markApprovedPullRequestsAsRead: Bool = true
    @AppStorage("markMergedPullRequestsAsRead") static var markMergedPullRequestsAsRead: Bool = true

    @AppStorage("excludedUsers") private static var excludedUsersStr: String = ""

    // Performance optimization: Cache excluded users as Set for O(1) lookups
    private static var excludedUsersCache: Set<String>?
    private static var lastExcludedUsersStr: String = ""

    static var excludedUsersSet: Set<String> {
        if excludedUsersStr != lastExcludedUsersStr || excludedUsersCache == nil {
            excludedUsersCache = Set(excludedUsersStr.split(separator: "|").map { String($0) })
            lastExcludedUsersStr = excludedUsersStr
        }
        return excludedUsersCache!
    }

    static var excludedUsers: [String] {
        set {
            excludedUsersStr = newValue.joined(separator: "|")
            // Invalidate cache when setting new value
            excludedUsersCache = nil
            excludedUsersDidChange.send()
        }
        get {
            return Array(excludedUsersSet) // Use the cached Set, converted to Array
        }
    }

    @AppStorage("closeWindowOnLinkClick") static var closeWindowOnLinkClick: Bool = true
}
