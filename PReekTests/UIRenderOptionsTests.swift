#if os(macOS)
    import Foundation
    import Testing

    struct UIRenderOptionsTests {
        @Test func selectsJiraWithoutChangingOtherRenderScenarios() throws {
            let main = try UIRenderOptions.parse([
                "--render-ui", "main", "--view", "jira", "--state", "error", "--output", "/tmp/jira.png",
            ])
            #expect(main.workView == .jira)
            #expect(main.state == .error)
            let settings = try UIRenderOptions.parse([
                "--render-ui", "settings", "--section", "jira", "--output", "/tmp/jira-settings.png",
            ])
            #expect(settings.section == .jira)
        }

        @Test func rejectsIncompatiblePRLaunchRenders() throws {
            for destination in ["editor", "agent"] {
                for state in ["loading", "loaded"] {
                    let options = try UIRenderOptions.parse([
                        "--render-ui", "pr-launch", "--destination", destination, "--state", state,
                        "--width", "480", "--height", "180", "--output", "/tmp/pr-launch.png",
                    ])
                    #expect(options.launchDestination.rawValue == destination)
                    #expect(options.state.rawValue == state)
                }
            }
            for extra in [
                ["--destination", "terminal"], ["--state", "error"], ["--state", "empty"],
                ["--view", "jira"], ["--section", "general"], ["--width", "479"], ["--height", "179"],
            ] {
                #expect(throws: UIRenderOptions.InvalidRequest.self) {
                    try UIRenderOptions.parse(["--render-ui", "pr-launch", "--output", "/tmp/pr-launch.png"] + extra)
                }
            }
            #expect(throws: UIRenderOptions.InvalidRequest.self) {
                try UIRenderOptions.parse(["--render-ui", "main", "--destination", "editor", "--output", "/tmp/main.png"])
            }
        }

        @Test func rejectsClippedOrIncompatibleAgentPromptRenders() throws {
            let options = try UIRenderOptions.parse([
                "--render-ui", "agent-prompt", "--view", "jira", "--output", "/tmp/agent-prompt.png",
            ])
            #expect(options.screen == .agentPrompt)
            #expect(options.workView == .jira)
            for extra in [
                ["--width", "649"], ["--height", "489"], ["--state", "loading"], ["--section", "jira"],
            ] {
                #expect(throws: UIRenderOptions.InvalidRequest.self) {
                    try UIRenderOptions.parse(["--render-ui", "agent-prompt", "--output", "/tmp/agent-prompt.png"] + extra)
                }
            }
        }

        @Test func acceptsJiraLaunchChoosingAndPreparingStates() throws {
            let defaults = try UIRenderOptions.parse([
                "--render-ui", "jira-launch", "--output", "/tmp/jira-launch.png",
            ])
            #expect(defaults.screen == .jiraLaunch)
            #expect(defaults.state == .loaded)
            #expect(defaults.width == 620 && defaults.height == 360)
            for state in ["loaded", "loading"] {
                let options = try UIRenderOptions.parse([
                    "--render-ui", "jira-launch", "--state", state, "--appearance", "dark",
                    "--width", "560", "--height", "320", "--scale", "3", "--output", "/tmp/jira-launch.png",
                ])
                #expect(options.state.rawValue == state)
                #expect(options.appearance == .dark)
                #expect(options.width == 560 && options.height == 320)
                #expect(options.scale == 3)
            }
        }

        @Test func rejectsIncompatibleJiraLaunchScenariosAndClippedSizes() {
            for (option, value) in [
                ("--state", "empty"), ("--state", "error"), ("--state", "unknown"),
                ("--section", "general"), ("--view", "jira"), ("--view", "pull-requests"),
                ("--width", "559"), ("--height", "319"), ("--height", "4097"),
            ] {
                #expect(throws: UIRenderOptions.InvalidRequest.self) {
                    try UIRenderOptions.parse([
                        "--render-ui", "jira-launch", option, value, "--output", "/tmp/jira-launch.png",
                    ])
                }
            }
        }

        @Test func acceptsSettingsMinimumAndRejectsClippedSizes() throws {
            let options = try UIRenderOptions.parse([
                "--render-ui", "settings", "--section", "github", "--width", "780", "--height", "560", "--output", "/tmp/settings.png",
            ])
            #expect(options.width == 780 && options.height == 560)
            for (width, height) in [(779, 560), (780, 559)] {
                #expect(throws: UIRenderOptions.InvalidRequest.self) {
                    try UIRenderOptions.parse([
                        "--render-ui", "settings", "--width", "\(width)", "--height", "\(height)", "--output", "/tmp/settings.png",
                    ])
                }
            }
        }

        @Test func rejectsInvalidAndUnboundedRasterSizes() {
            for (option, value) in [("--width", "0"), ("--height", "4097"), ("--scale", "4"), ("--scale", "1.5")] {
                #expect(throws: UIRenderOptions.InvalidRequest.self) {
                    try UIRenderOptions.parse(["--render-ui", "main", option, value, "--output", "/tmp/main.png"])
                }
            }
        }

        @Test func rejectsUnknownAndIncompatibleScenarios() {
            let requests = [
                ["--render-ui", "main", "--section", "github"],
                ["--render-ui", "settings", "--state", "error"],
                ["--render-ui", "settings", "--view", "jira"],
                ["--render-ui", "main", "--view", "unknown"],
                ["--render-ui", "settings", "--section", "missing"],
                ["--render-ui", "main", "--state", "missing"],
                ["--render-ui", "main", "--appearance", "missing"],
                ["--render-ui", "unknown"],
            ]
            for request in requests {
                #expect(throws: UIRenderOptions.InvalidRequest.self) {
                    try UIRenderOptions.parse(request + ["--output", "/tmp/probe.png"])
                }
            }
        }

        @Test func rejectsAmbiguousOrIncompleteCommands() {
            let requests = [
                ["--render-ui=main", "--output", "/tmp/probe.png"],
                ["--render-ui", "main"],
                ["--render-ui", "main", "--output"],
                ["--render-ui", "main", "--output", "/tmp/probe.png", "--output", "/tmp/other.png"],
                ["--render-ui", "main", "--unknown", "value", "--output", "/tmp/probe.png"],
            ]
            for request in requests {
                #expect(throws: UIRenderOptions.InvalidRequest.self) {
                    try UIRenderOptions.parse(request)
                }
            }
        }
    }
#endif
