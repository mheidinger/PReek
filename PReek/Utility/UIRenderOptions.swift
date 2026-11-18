#if os(macOS)
    import Foundation

    struct UIRenderOptions {
        enum Screen: String { case settings, main, jiraLaunch = "jira-launch", agentPrompt = "agent-prompt", pullRequestLaunch = "pr-launch" }
        enum MainState: String { case loaded, empty, loading, error }
        enum Appearance: String { case light, dark }
        enum WorkView: String { case pullRequests = "pull-requests", jira }
        enum LaunchDestination: String { case editor, agent }

        let screen: Screen
        let section: SettingsSection
        let state: MainState
        let appearance: Appearance
        let workView: WorkView
        let launchDestination: LaunchDestination
        let width: Int
        let height: Int
        let scale: Int
        let output: URL

        static let usage = """
        Usage:
          PReek --render-ui settings --section general|github|jira|pull-requests|local-actions|repository-mappings|workspace-management|about --output PATH.png
          PReek --render-ui main --view pull-requests|jira --state loaded|empty|loading|error --output PATH.png
          PReek --render-ui jira-launch --state loaded|loading --output PATH.png
          PReek --render-ui agent-prompt --view pull-requests|jira --output PATH.png
          PReek --render-ui pr-launch --destination editor|agent --state loading|loaded --output PATH.png
          PReek --render-ui --help

        Options: --appearance light|dark, --width POINTS, --height POINTS, --scale 1|2|3
        Defaults: light appearance, 2x scale; settings 900x680, main 600x400, jira-launch 620x360, agent-prompt 650x490, pr-launch 560x220 points.
        Jira-launch states: loaded shows repository/branch choices; loading shows workspace preparation.
        PR-launch states: loading shows workspace preparation; loaded shows editor/agent handoff (default: agent).
        Settings require at least 780x560 points; jira-launch requires 560x320; agent-prompt requires 650x490; pr-launch requires 480x180. Dimensions must be at most 4096 points.
        Debug/macOS only. Renders synthetic data off-screen; never launches the normal app.
        Native materials are not compositor screenshots: sidebar selection and switch tint can differ.
        Use an isolated macOS desktop to verify those effects, focus, menus, and dismissal.
        """

        struct InvalidRequest: LocalizedError {
            let message: String
            var errorDescription: String? {
                message
            }
        }

        static func parse(_ arguments: [String]) throws -> UIRenderOptions {
            guard arguments.count >= 2, arguments[0] == "--render-ui",
                  let screen = Screen(rawValue: arguments[1])
            else {
                throw InvalidRequest(message: usage)
            }
            let allowed = Set(["--section", "--state", "--view", "--destination", "--appearance", "--width", "--height", "--scale", "--output"])
            var values: [String: String] = [:]
            var index = 2
            while index < arguments.count {
                let key = arguments[index]
                guard allowed.contains(key), values[key] == nil else {
                    throw InvalidRequest(message: "Unknown or repeated option: \(key)")
                }
                guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") else {
                    throw InvalidRequest(message: "Missing value for \(key)")
                }
                values[key] = arguments[index + 1]
                index += 2
            }
            guard let path = values["--output"], !path.isEmpty else {
                throw InvalidRequest(message: "--output PATH.png is required.")
            }
            guard screen == .settings || values["--section"] == nil,
                  screen != .settings || values["--state"] == nil,
                  screen != .agentPrompt || values["--state"] == nil,
                  screen == .main || screen == .agentPrompt || values["--view"] == nil,
                  screen == .pullRequestLaunch || values["--destination"] == nil
            else {
                throw InvalidRequest(message: "--section is only for settings; --state is only for main, jira-launch or pr-launch; --view is only for main or agent-prompt; --destination is only for pr-launch.")
            }
            guard let section = SettingsSection(rawValue: values["--section"] ?? "general"),
                  let state = MainState(rawValue: values["--state"] ?? "loaded"),
                  let appearance = Appearance(rawValue: values["--appearance"] ?? "light"),
                  let workView = WorkView(rawValue: values["--view"] ?? "pull-requests"),
                  let launchDestination = LaunchDestination(rawValue: values["--destination"] ?? "agent")
            else {
                throw InvalidRequest(message: "Unknown section, state, view, destination, or appearance.\n\(usage)")
            }
            guard (screen != .jiraLaunch && screen != .pullRequestLaunch) || state == .loaded || state == .loading else {
                throw InvalidRequest(message: "Launch dialogs support only loaded and loading states.")
            }
            func number(_ key: String, fallback: Int, range: ClosedRange<Int>) throws -> Int {
                guard let string = values[key] else { return fallback }
                guard let value = Int(string), range.contains(value) else {
                    throw InvalidRequest(message: "\(key) must be an integer in \(range).")
                }
                return value
            }
            let dimensions: (width: Int, height: Int, minimumWidth: Int, minimumHeight: Int)
            switch screen {
            case .settings:
                dimensions = (900, 680, 780, 560)
            case .main:
                dimensions = (600, 400, 1, 1)
            case .jiraLaunch:
                dimensions = (620, 360, 560, 320)
            case .agentPrompt:
                dimensions = (650, 490, 650, 490)
            case .pullRequestLaunch:
                dimensions = (560, 220, 480, 180)
            }
            let width = try number("--width", fallback: dimensions.width, range: dimensions.minimumWidth ... 4096)
            let height = try number("--height", fallback: dimensions.height, range: dimensions.minimumHeight ... 4096)
            let scale = try number("--scale", fallback: 2, range: 1 ... 3)
            return UIRenderOptions(
                screen: screen, section: section, state: state, appearance: appearance, workView: workView,
                launchDestination: launchDestination,
                width: width, height: height, scale: scale,
                output: URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            )
        }
    }
#endif
