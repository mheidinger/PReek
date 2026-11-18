#if os(macOS)
    import AppKit
    import Foundation
    import Testing

    @MainActor
    struct LocalActionsControllerTests {
        private final class Preparation {
            var continuation: CheckedContinuation<LocalWorkspaceService.PreparedWorkspace, Error>?
            var started: CheckedContinuation<Void, Never>?

            func suspend() async throws -> LocalWorkspaceService.PreparedWorkspace {
                try await withCheckedThrowingContinuation { continuation in
                    self.continuation = continuation
                    started?.resume()
                    started = nil
                }
            }

            func waitUntilStarted() async {
                if continuation != nil {
                    return
                }
                await withCheckedContinuation { started = $0 }
            }
        }

        @MainActor
        private final class Fixture {
            let suite = "LocalActionsControllerTests.\(UUID().uuidString)"
            let defaults: UserDefaults
            let request = PullRequest(
                id: "pr", repository: Repository(name: "owner/repo", url: URL(string: "https://github.com/owner/repo")!),
                author: User(login: "author"), title: "PR", number: 1, status: .open, lastUpdated: Date(), events: [],
                url: URL(string: "https://github.com/owner/repo/pull/1")!, additions: 0, deletions: 0, approvalFrom: [], changesRequestedFrom: []
            )
            let action = LocalAgentAction(name: "Review", prompt: "Review locally", kind: .review)
            let workspace: LocalWorkspaceService.PreparedWorkspace
            let forcedWorkspace: LocalWorkspaceService.PreparedWorkspace
            var registrations: [LocalWorkspaceService.PreparedWorkspace] = []
            var handoffs: [LocalWorkspaceService.PreparedWorkspace] = []
            var errors: [Error] = []
            var warnings = 0
            var confirmations = 0
            var destructiveCalls = 0

            init(
                existingCheckout: Bool = false,
                updateWarning: String? = "Local changes prevented updating the PR worktree."
            ) throws {
                defaults = try #require(UserDefaults(suiteName: suite))
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                let root = directory.appendingPathComponent("worktrees")
                let clone = directory.appendingPathComponent("clone")
                let identity = try LocalWorkspaceService.identity(for: request.url)
                let layout = LocalWorkspaceSafety.Layout(root: root, identity: identity)
                if existingCheckout {
                    workspace = LocalWorkspaceService.PreparedWorkspace(
                        checkout: clone,
                        state: root.appendingPathComponent(".preek-existing/\(identity.suffix)"),
                        headSHA: String(repeating: "a", count: 40), baseSHA: String(repeating: "b", count: 40),
                        updateWarning: updateWarning
                    )
                } else {
                    workspace = LocalWorkspaceService.PreparedWorkspace(
                        layout: layout, clone: clone,
                        headSHA: String(repeating: "a", count: 40), baseSHA: String(repeating: "b", count: 40),
                        updateWarning: updateWarning
                    )
                }
                forcedWorkspace = LocalWorkspaceService.PreparedWorkspace(
                    layout: layout, clone: clone,
                    headSHA: String(repeating: "c", count: 40), baseSHA: String(repeating: "d", count: 40)
                )
            }

            func removePreferences() {
                defaults.removePersistentDomain(forName: suite)
            }

            func dependencies() -> LocalActionsController.Dependencies {
                .init(
                    discoverEditors: { [] },
                    chooseRepository: { _, _, _ in self.workspace.clone },
                    prepareWorkspace: { _, _, _ in self.workspace },
                    registerWorkspace: { request, workspace in
                        #expect(request.url == self.request.url)
                        self.registrations.append(workspace)
                    },
                    openEditor: { _, _ in Issue.record("An agent action opened an editor") },
                    launchAgent: { action, pullRequestURL, workspace, executable in
                        #expect(action.id == self.action.id)
                        #expect(pullRequestURL == self.request.url)
                        #expect(executable == "/opt/homebrew/bin/omp")
                        self.handoffs.append(workspace)
                    },
                    showError: { self.errors.append($0) },
                    chooseWorkspaceUpdate: { warning, canForceUpdate in
                        #expect(warning == self.workspace.updateWarning)
                        #expect(canForceUpdate == self.workspace.isManaged)
                        self.warnings += 1
                        return .openUnchanged
                    },
                    confirmForceUpdate: { url in
                        #expect(url == self.workspace.url)
                        self.confirmations += 1
                        return true
                    },
                    forceUpdateWorkspace: { pullRequestURL, workspace in
                        // Confirmation must precede the destructive operation.
                        #expect(self.confirmations == 1)
                        #expect(pullRequestURL == self.request.url)
                        #expect(workspace.headSHA == self.workspace.headSHA)
                        self.destructiveCalls += 1
                        return self.forcedWorkspace
                    }
                )
            }

            func controller(
                _ configure: (inout LocalActionsController.Dependencies) -> Void = { _ in }
            ) -> LocalActionsController {
                var dependencies = dependencies()
                configure(&dependencies)
                return LocalActionsController(defaults: defaults, dependencies: dependencies)
            }
        }

        @Test(arguments: [false, true])
        func workspaceListOpensExistingGitCheckoutWithoutPreparingIt(handoffFails: Bool) async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let checkout = try LocalWorkspaceSafety.physicalURL(directory)
            _ = try await LocalWorkspaceSafety.git(checkout, ["init"])
            let editor = LocalEditor(id: "test.editor", name: "Test Editor", applicationURL: URL(fileURLWithPath: "/Applications/Test Editor.app"), icon: NSImage())
            var opened: [URL] = []
            let controller = fixture.controller {
                $0.discoverEditors = { [editor] }
                $0.prepareWorkspace = { _, _, _ in
                    Issue.record("Opening a listed workspace must not prepare or reset it")
                    return fixture.workspace
                }
                $0.openEditor = { selected, url in
                    #expect(selected.id == editor.id)
                    opened.append(url)
                    if handoffFails {
                        throw LocalActionError(message: "Editor failed")
                    }
                }
            }
            #expect(await controller.openWorkspaceInEditor(checkout) == !handoffFails)
            #expect(opened == [checkout])
            #expect(fixture.errors.count == (handoffFails ? 1 : 0))
            #expect(fixture.registrations.isEmpty)
        }

        @Test(arguments: [false, true], [false, true])
        func progressSurvivesPreparationAndApplicationHandoff(openEditor: Bool, handoffFails: Bool) async throws {
            let fixture = try Fixture(updateWarning: nil)
            defer { fixture.removePreferences() }
            let preparation = Preparation()
            let handoff = Preparation()
            let editor = LocalEditor(
                id: "test.editor", name: "Test Editor",
                applicationURL: URL(fileURLWithPath: "/Applications/Test Editor.app"), icon: NSImage()
            )
            let controller = fixture.controller {
                $0.discoverEditors = { [editor] }
                $0.prepareWorkspace = { _, _, _ in try await preparation.suspend() }
                $0.openEditor = { _, _ in _ = try await handoff.suspend() }
                $0.launchAgent = { _, _, _, _ in _ = try await handoff.suspend() }
            }
            let destination: LocalActionsController.Destination = openEditor ? .editor : .agent(fixture.action)
            let task = Task { await controller.launch(destination, for: fixture.request) }
            await preparation.waitUntilStarted()
            #expect(controller.pullRequestProgress[fixture.request.url] == .preparing)
            #expect(await controller.launch(destination, for: fixture.request) == false)
            preparation.continuation?.resume(returning: fixture.workspace)
            await handoff.waitUntilStarted()
            #expect(controller.pullRequestProgress[fixture.request.url] == (openEditor ? .openingEditor(editor.name) : .startingAgent))
            #expect(controller.isPreparing(fixture.request))
            #expect(await controller.launch(destination, for: fixture.request) == false)
            if handoffFails {
                handoff.continuation?.resume(throwing: URLError(.cannotConnectToHost))
            } else {
                handoff.continuation?.resume(returning: fixture.workspace)
            }
            #expect(await task.value == !handoffFails)
            #expect(controller.pullRequestProgress[fixture.request.url] == nil)
            #expect(!controller.isPreparing(fixture.request))
            #expect(fixture.errors.count == (handoffFails ? 1 : 0))
        }

        @Test(arguments: [false, true])
        func cancellationDuringPreparationPreventsHandoffAndClearsBusyState(transportThrows: Bool) async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let preparation = Preparation()
            let controller = fixture.controller {
                $0.prepareWorkspace = { _, _, _ in try await preparation.suspend() }
            }
            let task = Task { await controller.launch(.agent(fixture.action), for: fixture.request) }
            await preparation.waitUntilStarted()
            #expect(controller.isPreparing(fixture.request))
            task.cancel()
            let continuation = try #require(preparation.continuation)
            if transportThrows {
                continuation.resume(throwing: URLError(.cancelled))
            } else {
                continuation.resume(returning: fixture.workspace)
            }
            #expect(await task.value == false)
            #expect(!controller.isPreparing(fixture.request))
            #expect(fixture.registrations.isEmpty)
            #expect(fixture.handoffs.isEmpty)
            #expect(fixture.errors.isEmpty)
            #expect(fixture.warnings == 0)
            #expect(fixture.confirmations == 0)
            #expect(fixture.destructiveCalls == 0)
        }

        @Test
        func openUnchangedHandsOffThePreparedSnapshotWithoutDestruction() async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let controller = fixture.controller()

            #expect(await controller.launch(.agent(fixture.action), for: fixture.request))
            let actual = try #require(fixture.handoffs.first)
            #expect(fixture.handoffs.count == 1)
            #expect(actual.headSHA == fixture.workspace.headSHA)
            #expect(actual.baseSHA == fixture.workspace.baseSHA)
            #expect(actual.updateWarning == fixture.workspace.updateWarning)
            #expect(fixture.registrations.count == 1)
            #expect(fixture.warnings == 1)
            #expect(fixture.confirmations == 0)
            #expect(fixture.destructiveCalls == 0)
            #expect(fixture.errors.isEmpty)
            #expect(!controller.isPreparing(fixture.request))
        }

        @Test
        func cancelUpdateChoiceDoesNotConfirmDestroyOrHandOff() async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let controller = fixture.controller { $0.chooseWorkspaceUpdate = { _, _ in .cancel } }

            #expect(await controller.launch(.agent(fixture.action), for: fixture.request) == false)
            #expect(fixture.registrations.count == 1)
            #expect(fixture.confirmations == 0)
            #expect(fixture.destructiveCalls == 0)
            #expect(fixture.handoffs.isEmpty)
            #expect(fixture.errors.isEmpty)
            #expect(!controller.isPreparing(fixture.request))
        }

        @Test
        func confirmedForceUpdateHandsOffItsNewSnapshotWithoutRegisteringAgain() async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let controller = fixture.controller { $0.chooseWorkspaceUpdate = { _, _ in .forceUpdate } }

            #expect(await controller.launch(.agent(fixture.action), for: fixture.request))
            let actual = try #require(fixture.handoffs.first)
            #expect(fixture.handoffs.count == 1)
            #expect(actual.headSHA == fixture.forcedWorkspace.headSHA)
            #expect(actual.baseSHA == fixture.forcedWorkspace.baseSHA)
            #expect(actual.url == fixture.forcedWorkspace.url)
            #expect(actual.clone == fixture.forcedWorkspace.clone)
            #expect(actual.updateWarning == nil)
            #expect(fixture.registrations.count == 1)
            #expect(fixture.registrations.first?.headSHA == fixture.workspace.headSHA)
            #expect(fixture.confirmations == 1)
            #expect(fixture.destructiveCalls == 1)
            #expect(fixture.errors.isEmpty)
            #expect(!controller.isPreparing(fixture.request))
        }

        @Test
        func declinedForceConfirmationDoesNotDestroyOrHandOff() async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let controller = fixture.controller {
                $0.chooseWorkspaceUpdate = { _, _ in .forceUpdate }
                $0.confirmForceUpdate = { _ in fixture.confirmations += 1; return false }
            }

            #expect(await controller.launch(.agent(fixture.action), for: fixture.request) == false)
            #expect(fixture.registrations.count == 1)
            #expect(fixture.confirmations == 1)
            #expect(fixture.destructiveCalls == 0)
            #expect(fixture.handoffs.isEmpty)
            #expect(fixture.errors.isEmpty)
            #expect(!controller.isPreparing(fixture.request))
        }

        @Test
        func forceUpdateFailureIsDisplayedWithoutHandoffOrSecondRegistration() async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let controller = fixture.controller {
                $0.chooseWorkspaceUpdate = { _, _ in .forceUpdate }
                $0.forceUpdateWorkspace = { _, _ in
                    #expect(fixture.confirmations == 1)
                    fixture.destructiveCalls += 1
                    throw LocalActionError(message: "Fetch failed")
                }
            }

            #expect(await controller.launch(.agent(fixture.action), for: fixture.request) == false)
            #expect(fixture.registrations.count == 1)
            #expect(fixture.destructiveCalls == 1)
            #expect(fixture.handoffs.isEmpty)
            #expect(fixture.errors.count == 1)
            #expect(fixture.errors.first?.localizedDescription == "Fetch failed")
            #expect(!controller.isPreparing(fixture.request))
        }

        @Test
        func cancellationInUpdateDialogPreventsConfirmationAndDestruction() async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let controller = fixture.controller {
                $0.chooseWorkspaceUpdate = { _, _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return .forceUpdate
                }
            }
            let task = Task { await controller.launch(.agent(fixture.action), for: fixture.request) }

            #expect(await task.value == false)
            #expect(fixture.registrations.count == 1)
            #expect(fixture.confirmations == 0)
            #expect(fixture.destructiveCalls == 0)
            #expect(fixture.handoffs.isEmpty)
            #expect(fixture.errors.isEmpty)
            #expect(!controller.isPreparing(fixture.request))
        }

        @Test
        func cancellationInForceConfirmationPreventsDestruction() async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let controller = fixture.controller {
                $0.chooseWorkspaceUpdate = { _, _ in .forceUpdate }
                $0.confirmForceUpdate = { _ in
                    fixture.confirmations += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                    return true
                }
            }
            let task = Task { await controller.launch(.agent(fixture.action), for: fixture.request) }

            #expect(await task.value == false)
            #expect(fixture.registrations.count == 1)
            #expect(fixture.confirmations == 1)
            #expect(fixture.destructiveCalls == 0)
            #expect(fixture.handoffs.isEmpty)
            #expect(fixture.errors.isEmpty)
            #expect(!controller.isPreparing(fixture.request))
        }

        @Test
        func registrationFailureStopsLaunchAndDisplaysTheError() async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let controller = fixture.controller {
                $0.registerWorkspace = { _, _ in throw LocalActionError(message: "Registry unavailable") }
            }

            #expect(await controller.launch(.agent(fixture.action), for: fixture.request) == false)
            #expect(fixture.handoffs.isEmpty)
            #expect(fixture.errors.count == 1)
            #expect(fixture.errors.first?.localizedDescription == "Registry unavailable")
            #expect(fixture.warnings == 0)
            #expect(fixture.confirmations == 0)
            #expect(fixture.destructiveCalls == 0)
            #expect(!controller.isPreparing(fixture.request))
        }

        @Test
        func invalidRepositoryIsReplacedByTheCanonicalPickerSelection() async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let key = "github.com/owner/repo"
            let invalidClone = fixture.workspace.clone
            let selectedClone = invalidClone.appendingPathComponent("../replacement", isDirectory: true)
            let canonicalClone = selectedClone.resolvingSymlinksInPath()
            try fixture.defaults.set(
                JSONEncoder().encode([LocalRepositoryMapping(id: key, path: invalidClone.path)]),
                forKey: LocalActionsController.Preference.repositoryMappings.key
            )
            var attempts: [URL] = []
            var pickerReasons: [String?] = []
            let controller = fixture.controller {
                $0.chooseRepository = { actualKey, reason, _ in
                    #expect(actualKey == key)
                    pickerReasons.append(reason)
                    return selectedClone
                }
                $0.prepareWorkspace = { _, clone, _ in
                    attempts.append(clone)
                    if clone.path == invalidClone.path {
                        throw LocalWorkspaceService.InvalidRepository(message: "The saved clone has the wrong origin")
                    }
                    return fixture.workspace
                }
            }

            #expect(await controller.launch(.agent(fixture.action), for: fixture.request))
            #expect(attempts.map(\.path) == [invalidClone.path, canonicalClone.path])
            #expect(pickerReasons.count == 1)
            #expect(pickerReasons.first == "The saved clone has the wrong origin")
            #expect(controller.repositoryMappings == [LocalRepositoryMapping(id: key, path: canonicalClone.path)])
            #expect(fixture.registrations.count == 1)
            #expect(fixture.handoffs.count == 1)
            #expect(fixture.errors.isEmpty)
        }

        @Test
        func cancelingReplacementPickerStillForgetsTheInvalidRepository() async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let key = "github.com/owner/repo"
            try fixture.defaults.set(
                JSONEncoder().encode([LocalRepositoryMapping(id: key, path: fixture.workspace.clone.path)]),
                forKey: LocalActionsController.Preference.repositoryMappings.key
            )
            var pickerReasons: [String?] = []
            let controller = fixture.controller {
                $0.chooseRepository = { _, reason, _ in pickerReasons.append(reason); return nil }
                $0.prepareWorkspace = { _, _, _ in
                    throw LocalWorkspaceService.InvalidRepository(message: "The clone was removed")
                }
            }

            #expect(await controller.launch(.agent(fixture.action), for: fixture.request) == false)
            #expect(controller.repositoryMappings.isEmpty)
            #expect(pickerReasons.count == 1)
            #expect(pickerReasons.first == "The clone was removed")
            let storedMappings = try JSONDecoder().decode(
                [LocalRepositoryMapping].self,
                from: #require(fixture.defaults.data(forKey: LocalActionsController.Preference.repositoryMappings.key))
            )
            #expect(storedMappings.isEmpty)
            #expect(fixture.registrations.isEmpty)
            #expect(fixture.handoffs.isEmpty)
            #expect(fixture.errors.isEmpty)
            #expect(!controller.isPreparing(fixture.request))
        }

        @Test
        func cancellationDuringRegistrationPreventsDialogsAndHandoff() async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let controller = fixture.controller {
                $0.registerWorkspace = { _, workspace in
                    fixture.registrations.append(workspace)
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            let task = Task { await controller.launch(.agent(fixture.action), for: fixture.request) }

            #expect(await task.value == false)
            #expect(fixture.registrations.count == 1)
            #expect(fixture.warnings == 0)
            #expect(fixture.confirmations == 0)
            #expect(fixture.destructiveCalls == 0)
            #expect(fixture.handoffs.isEmpty)
            #expect(fixture.errors.isEmpty)
            #expect(!controller.isPreparing(fixture.request))
        }

        @Test(arguments: [false, true], [false, true])
        func existingCheckoutReachesRequestedApplicationWithoutRegistration(openEditor: Bool, hasWarning: Bool) async throws {
            let fixture = try Fixture(
                existingCheckout: true,
                updateWarning: hasWarning ? "Local changes prevented updating the PR worktree." : nil
            )
            defer { fixture.removePreferences() }
            let editor = LocalEditor(
                id: "test.editor", name: "Test Editor",
                applicationURL: URL(fileURLWithPath: "/Applications/Test Editor.app"), icon: NSImage()
            )
            var editorURLs: [URL] = []
            let controller = fixture.controller {
                $0.discoverEditors = { [editor] }
                $0.openEditor = { actualEditor, url in
                    #expect(actualEditor.id == editor.id)
                    editorURLs.append(url)
                }
            }
            let destination: LocalActionsController.Destination = openEditor ? .editor : .agent(fixture.action)

            #expect(await controller.launch(destination, for: fixture.request))
            #expect(fixture.workspace.url == fixture.workspace.clone)
            #expect(fixture.registrations.isEmpty)
            if openEditor {
                #expect(editorURLs == [fixture.workspace.clone])
                #expect(fixture.handoffs.isEmpty)
            } else {
                #expect(editorURLs.isEmpty)
                #expect(fixture.handoffs.count == 1)
                let actual = try #require(fixture.handoffs.first)
                #expect(actual.url == fixture.workspace.clone)
                #expect(actual.state == fixture.workspace.state)
                #expect(actual.headSHA == fixture.workspace.headSHA)
                #expect(actual.baseSHA == fixture.workspace.baseSHA)
                #expect(!actual.isManaged)
            }
            #expect(fixture.warnings == (hasWarning ? 1 : 0))
            #expect(fixture.confirmations == 0)
            #expect(fixture.destructiveCalls == 0)
            #expect(fixture.errors.isEmpty)
            #expect(!controller.isPreparing(fixture.request))
        }

        @Test(arguments: [false, true])
        func existingCheckoutCancelAndFaultyForceChoiceNeverConfirmDestroyOrHandOff(forceChoice: Bool) async throws {
            let fixture = try Fixture(existingCheckout: true)
            defer { fixture.removePreferences() }
            let controller = fixture.controller {
                $0.chooseWorkspaceUpdate = { warning, canForceUpdate in
                    #expect(warning == fixture.workspace.updateWarning)
                    #expect(!canForceUpdate)
                    fixture.warnings += 1
                    return forceChoice ? .forceUpdate : .cancel
                }
            }

            #expect(await controller.launch(.agent(fixture.action), for: fixture.request) == false)
            #expect(fixture.registrations.isEmpty)
            #expect(fixture.handoffs.isEmpty)
            #expect(fixture.warnings == 1)
            #expect(fixture.confirmations == 0)
            #expect(fixture.destructiveCalls == 0)
            #expect(fixture.errors.isEmpty)
            #expect(!controller.isPreparing(fixture.request))
        }

        @Test func jiraActionsPersistSeparatelyAndRetainExistingPRPreferences() throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            var savedPR = LocalAgentAction.defaults
            savedPR[0].prompt = "My existing PR review instructions"
            savedPR.append(fixture.action)
            try fixture.defaults.set(JSONEncoder().encode(savedPR), forKey: "localActions.actions")
            let controller = fixture.controller()
            #expect(controller.agentActions == savedPR)
            #expect(controller.jiraAgentActions == LocalAgentAction.jiraDefaults)
            #expect(controller.jiraAgentActions.map(\.kind) == [.implement])
            controller.jiraAgentActions[0].prompt = "My Jira implementation instructions"
            controller.addJiraAgentAction()
            let customID = try #require(controller.jiraAgentActions.last?.id)
            controller.jiraAgentActions[1].prompt = "Investigate without implementing"
            let savedJira = controller.jiraAgentActions
            let restored = fixture.controller()
            #expect(restored.agentActions == savedPR)
            #expect(restored.jiraAgentActions == savedJira)
            restored.removeJiraAgentAction(id: savedJira[0].id)
            #expect(restored.jiraAgentActions == savedJira)
            restored.removeJiraAgentAction(id: customID)
            #expect(restored.jiraAgentActions == [savedJira[0]])
            #expect(fixture.controller().jiraAgentActions == [savedJira[0]])
            #expect(fixture.controller().agentActions == savedPR)
        }

        @Test func jiraEmptyPromptIsRejectedBeforeFetchingOrLaunching() async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let issue = try JiraIssue(id: "jira", key: "TASK-1", summary: "Ticket", status: "Open", url: #require(URL(string: "https://jira.invalid/browse/TASK-1")))
            let controller = fixture.controller {
                $0.jira = .init(
                    fetchIssue: { _, _ in Issue.record("Empty prompt fetched an issue"); return issue },
                    launch: { _, _, _, _ in Issue.record("Empty prompt launched an agent"); return true }
                )
            }
            let action = LocalAgentAction(name: "Empty", prompt: " \r\n\t", kind: .custom)
            #expect(await controller.launchJira(issue, action: action, configuration: JiraConfiguration(enabled: true)) == false)
            #expect(fixture.errors.count == 1)
            #expect(!controller.isPreparingJira(issue))
        }

        @Test func jiraLaunchUsesFreshContextAndClearsBusyState() async throws {
            let fixture = try Fixture(existingCheckout: true, updateWarning: nil)
            defer { fixture.removePreferences() }
            let issue = try JiraIssue(id: "jira", key: "TASK-1", summary: "Old", status: "Open", url: #require(URL(string: "https://jira.invalid/browse/TASK-1")))
            let fresh = JiraIssue(id: "jira", key: "TASK-1", summary: "Fresh", status: "In Progress", url: issue.url, description: "Fresh details", comments: ["Latest"])
            let action = LocalAgentAction(name: "Investigate", prompt: "  Inspect café 🐛\r\nDo not implement.\n\n", kind: .custom)
            var launches = 0
            var controller: LocalActionsController!
            controller = fixture.controller {
                $0.jira = .init(
                    fetchIssue: { key, configuration in
                        #expect(key == issue.key)
                        #expect(configuration.enabled)
                        #expect(controller.isPreparingJira(issue))
                        #expect(await controller.launchJira(issue, action: action, configuration: configuration) == false)
                        return fresh
                    },
                    launch: { chosenAction, fetched, _, executable in
                        #expect(chosenAction == action)
                        #expect(Data(chosenAction.prompt.utf8) == Data(action.prompt.utf8))
                        #expect(fetched == fresh)
                        #expect(executable == "/opt/homebrew/bin/omp")
                        #expect(controller.isPreparingJira(issue))
                        launches += 1
                        return true
                    }
                )
            }
            #expect(await controller.launchJira(issue, action: action, configuration: JiraConfiguration(enabled: true)) == true)
            #expect(launches == 1)
            #expect(!controller.isPreparingJira(issue))
            #expect(fixture.errors.isEmpty)
            #expect(fixture.registrations.isEmpty)
        }

        @Test func jiraLaunchIsDisabledWithoutInjectedBoundariesOrEnabledConnection() async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let issue = try JiraIssue(id: "jira", key: "TASK-1", summary: "Ticket", status: "Open", url: #require(URL(string: "https://jira.invalid/browse/TASK-1")))
            let offline = fixture.controller()
            #expect(await offline.launchJira(issue, action: fixture.action, configuration: JiraConfiguration(enabled: true)) == false)
            let disabled = fixture.controller {
                $0.jira = .init(
                    fetchIssue: { _, _ in Issue.record("Disabled Jira fetched an issue"); return issue },
                    launch: { _, _, _, _ in Issue.record("Disabled Jira launched local work"); return false }
                )
            }
            #expect(await disabled.launchJira(issue, action: fixture.action, configuration: JiraConfiguration()) == false)
            #expect(!disabled.isPreparingJira(issue))
            #expect(fixture.errors.isEmpty)
        }

        @Test(arguments: [false, true])
        func jiraStaysBusyUntilAgentHandoffFinishes(cancel: Bool) async throws {
            let fixture = try Fixture()
            defer { fixture.removePreferences() }
            let issue = try JiraIssue(id: "jira", key: "TASK-1", summary: "Ticket", status: "Open", url: #require(URL(string: "https://jira.invalid/browse/TASK-1")))
            let gate = Preparation()
            var launches = 0
            let controller = fixture.controller {
                $0.jira = .init(
                    fetchIssue: { _, _ in issue },
                    launch: { _, _, _, _ in
                        launches += 1
                        _ = try await gate.suspend()
                        return true
                    }
                )
            }
            let task = Task { await controller.launchJira(issue, action: fixture.action, configuration: JiraConfiguration(enabled: true)) }
            await gate.waitUntilStarted()
            #expect(controller.isPreparingJira(issue))
            #expect(await controller.launchJira(issue, action: fixture.action, configuration: JiraConfiguration(enabled: true)) == false)
            #expect(launches == 1)
            if cancel {
                task.cancel()
            }
            gate.continuation?.resume(returning: fixture.workspace)
            #expect(await task.value == !cancel)
            #expect(!controller.isPreparingJira(issue))
            #expect(fixture.errors.isEmpty)
        }

        @Test func jiraDialogRequiresSelectionAndPreventsDuplicateSubmissionThroughHandoff() throws {
            let repository = URL(fileURLWithPath: "/fixture.invalid/clone")
            let model = JiraLaunchDialogModel(issueKey: "TASK-42", repositories: [], branch: "task-42")
            #expect(model.submit() == nil)
            model.repositories = [repository]
            model.selectedRepository = repository
            model.branch = "  "
            #expect(model.submit() == nil)
            model.branch = "feature/task-42"
            let selection = try #require(model.submit())
            #expect(selection.clone == repository)
            #expect(selection.branch == "feature/task-42")
            #expect(model.phase == .preparing)
            #expect(model.isBusy)
            #expect(!model.canSubmit)
            #expect(model.submit() == nil)
            model.startingAgent()
            #expect(model.phase == .starting)
            #expect(model.isBusy)
            #expect(model.submit() == nil)
        }

        @Test func associatedTicketWorkspaceBypassesPRPreparationRegistrationAndForceUpdate() async throws {
            let fixture = try Fixture(existingCheckout: true, updateWarning: nil)
            defer { fixture.removePreferences() }
            let controller = fixture.controller {
                $0.associatedJiraWorkspace = { url in
                    #expect(url == fixture.request.url)
                    return fixture.workspace
                }
                $0.prepareWorkspace = { _, _, _ in Issue.record("Associated Jira worktree was refreshed"); return fixture.workspace }
                $0.chooseRepository = { _, _, _ in Issue.record("Associated Jira worktree requested a PR clone"); return nil }
            }
            #expect(await controller.launch(.agent(fixture.action), for: fixture.request))
            #expect(fixture.handoffs.count == 1)
            #expect(fixture.registrations.isEmpty)
            #expect(fixture.destructiveCalls == 0)
        }
    }
#endif
