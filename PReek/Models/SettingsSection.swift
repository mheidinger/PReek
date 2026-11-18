#if os(macOS)
    import SwiftUI

    enum SettingsSection: String, CaseIterable, Identifiable {
        case general
        case github
        case jira
        case pullRequests = "pull-requests"
        case localActions = "local-actions"
        case repositoryMappings = "repository-mappings"
        case workspaceManagement = "workspace-management"
        case about

        static let mainSections: [Self] = [.general, .github, .jira, .pullRequests, .localActions, .about]
        static let localActionSubsections: [Self] = [.repositoryMappings, .workspaceManagement]

        var id: Self {
            self
        }

        var title: LocalizedStringKey {
            switch self {
            case .general: "General"
            case .github: "GitHub"
            case .jira: "Jira"
            case .pullRequests: "Pull Requests"
            case .localActions: "Local Actions"
            case .repositoryMappings: "Repository mappings"
            case .workspaceManagement: "Workspace management"
            case .about: "About"
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .github: "network"
            case .jira: "ticket"
            case .pullRequests: "arrow.triangle.pull"
            case .localActions: "terminal"
            case .repositoryMappings: "folder"
            case .workspaceManagement: "externaldrive"
            case .about: "info.circle"
            }
        }

        var explanation: LocalizedStringKey {
            switch self {
            case .general: "Choose how PReek behaves in your menu bar."
            case .github: "Connect your GitHub account and share your configuration with another device."
            case .jira: "Optionally connect one Jira Data Center account to work on your assigned tickets."
            case .pullRequests: "Manage notification history, retention, and excluded contributors."
            case .localActions: "Configure editors and saved agent actions."
            case .repositoryMappings: "Choose the local clones used for repository actions."
            case .workspaceManagement: "Manage local workspaces and automatic cleanup."
            case .about: "App information and support."
            }
        }
    }
#endif
