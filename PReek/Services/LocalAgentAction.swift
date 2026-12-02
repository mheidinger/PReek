#if os(macOS)
    import Foundation

    /// A saved prompt for an interactive agent session, not an editor action.
    struct LocalAgentAction: Codable, Identifiable, Equatable {
        enum Kind: String, Codable {
            case review
            case address
            case implement
            case custom
        }

        var id: UUID = .init()
        var name: String
        var prompt: String
        var kind: Kind

        var hasPrompt: Bool {
            !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        var displayName: String {
            name.isEmpty ? String(localized: "Untitled action") : name
        }

        static let defaults: [LocalAgentAction] = [
            LocalAgentAction(
                name: String(localized: "Review PR"),
                prompt: String(localized: "agent-action.review.prompt", defaultValue: """
                Review the PR diff and relevant surrounding code for defects, maintainability, and unnecessary complexity. Prefer simple, robust solutions. Report actionable findings by severity with file/line references and impact; say if none. Do not modify files.
                """),
                kind: .review
            ),
            LocalAgentAction(
                name: String(localized: "Address comments"),
                prompt: String(localized: "agent-action.address.prompt", defaultValue: """
                Address actionable unresolved feedback in the local worktree. Read unresolved threads with their replies; consult review/discussion files listed in the PR context as needed. Check whether outdated feedback still applies. Run relevant checks; summarize changes, verification, and anything needing a human decision.
                """),
                kind: .address
            ),
        ]

        static let jiraDefaults: [LocalAgentAction] = [
            LocalAgentAction(
                name: String(localized: "Implement ticket"),
                prompt: String(localized: "agent-action.implement.prompt", defaultValue: "Implement the attached Jira ticket. First inspect the checkout and repository conventions, preserve all existing work, and clarify genuine requirement ambiguities with the user. Run relevant checks and summarize changes and verification.\n"),
                kind: .implement
            ),
        ]
    }
#endif
