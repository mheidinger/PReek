#if os(macOS)
    import Foundation
    import Testing

    struct LocalWorkspaceActivityTests {
        @Test func distinguishesWorkspaceChildrenFromSiblingPaths() {
            let workspace = URL(fileURLWithPath: "/fixture/checkout")
            let output = "p24\0cbuild agent\0\nfcwd\0n/fixture/checkout/nested\0\n"
                + "p12\0cterminal\0\nfcwd\0n/fixture/checkout\0\n"
                + "p36\0csibling\0\nfcwd\0n/fixture/checkout-other\0\n"
                + "p48\0celsewhere\0\nfcwd\0n/elsewhere\0\n"
            #expect(LocalWorkspaceActivity.parseProcesses(output, workspace: workspace) == [
                .init(pid: 12, executable: "terminal", directory: "/fixture/checkout"),
                .init(pid: 24, executable: "build agent", directory: "/fixture/checkout/nested"),
            ])
        }

        @Test func preservesSpacesAndNewlinesInDirectoriesAndFullCommandNames() {
            let workspace = URL(fileURLWithPath: "/fixture/my checkout")
            let directory = "/fixture/my checkout/nested\nfolder "
            let output = "p12\0ccomplete-command-name\0\nfcwd\0n\(directory)\0\n"
            #expect(LocalWorkspaceActivity.parseProcesses(output, workspace: workspace) == [
                .init(pid: 12, executable: "complete-command-name", directory: directory),
            ])
        }

        @Test func rejectsMissingOrMalformedProcessIdentityWithoutLeakingCommandNames() {
            let workspace = URL(fileURLWithPath: "/fixture/checkout")
            let output = "n/fixture/checkout\0"
                + "p12\0cvalid\0\nfcwd\0n/fixture/checkout\0\n"
                + "p13\0\nfcwd\0n/fixture/checkout\0\n"
                + "pinvalid\0cbad\0\nfcwd\0n/fixture/checkout\0\n"
                + "p\0cmissing\0\nfcwd\0n/fixture/checkout\0\n"
                + "p-1\0cnegative\0\nfcwd\0n/fixture/checkout\0\n"
                + "p0\0czero\0\nfcwd\0n/fixture/checkout\0\n"
                + "p2147483648\0coverflow\0\nfcwd\0n/fixture/checkout\0\n"
                + "p14\0c\0\nfcwd\0n/fixture/checkout\0\n"
            #expect(LocalWorkspaceActivity.parseProcesses(output, workspace: workspace) == [
                .init(pid: 12, executable: "valid", directory: "/fixture/checkout"),
            ])
        }

        @Test func attributesHelpersToNativeAppsWithoutChangingProcessIdentity() {
            let directory = "/fixture/my checkout/nested\nfolder "
            let processes = LocalWorkspaceActivity.parseProcesses(
                "p42\0cnode\0\nfcwd\0n\(directory)\0\n",
                workspace: URL(fileURLWithPath: "/fixture/my checkout")
            )
            let attributed = LocalWorkspaceActivity.attributingApplications(
                to: processes,
                processSnapshot: "  20     1 /Applications/Zed Preview.app/Contents/MacOS/zed\n  42    20 node\n",
                applications: [.init(pid: 20, name: "Zed Preview")]
            )

            #expect(attributed == [
                .init(pid: 42, executable: "node", directory: directory, application: .init(pid: 20, name: "Zed Preview")),
            ])
            #expect(attributed.first?.details == "Zed Preview (PID 20) → node (PID 42)\n\(directory)")
        }

        @Test func attributesShellsThroughLoginParents() {
            let processes = LocalWorkspaceActivity.parseProcesses(
                "p42\0c-zsh\0\nfcwd\0n/fixture/checkout\0\n",
                workspace: URL(fileURLWithPath: "/fixture/checkout")
            )
            let attributed = LocalWorkspaceActivity.attributingApplications(
                to: processes,
                processSnapshot: "20 1 /Applications/Zed.app/Contents/MacOS/zed\n30 20 /usr/bin/login\n42 30 /bin/zsh\n",
                applications: [.init(pid: 20, name: "Zed")]
            )

            #expect(attributed == [
                .init(pid: 42, executable: "-zsh", directory: "/fixture/checkout", application: .init(pid: 20, name: "Zed")),
            ])
            #expect(attributed.first?.details == "Zed (PID 20) → -zsh (PID 42)\n/fixture/checkout")
        }

        @Test func attributesTheClosestNativeAppInTheParentChain() {
            let attributed = LocalWorkspaceActivity.attributingApplications(
                to: [.init(pid: 42, executable: "node", directory: "/fixture/checkout")],
                processSnapshot: "20 1 outer-app\n30 20 inner-app\n42 30 node\n",
                applications: [.init(pid: 20, name: "Outer App"), .init(pid: 30, name: "Inner App")]
            )

            #expect(attributed.first?.application == .init(pid: 30, name: "Inner App"))
            #expect(attributed.first?.details == "Inner App (PID 30) → node (PID 42)\n/fixture/checkout")
        }

        @Test func preservesRawDetailsForMissingParentsOrphansAndCycles() {
            let processes = [LocalWorkspaceActivity.ProcessInfo(pid: 42, executable: "node", directory: "/fixture/checkout")]
            let snapshots = [
                "",
                "20 1 Zed\n", // Missing process.
                "42 30 node\n20 1 Zed\n", // Missing parent.
                "42 20 node\n", // Native identity without an ancestry snapshot row is unknown.
                "42 1 node\n20 1 Zed\n", // Reparented to init.
                "42 0 node\n20 1 Zed\n", // No parent.
                "42 42 node\n20 1 Zed\n", // Self-cycle.
                "42 30 node\n30 42 login\n20 1 Zed\n", // Ancestry cycle.
                "42 30 Zed\n30 1 Zed\n20 1 Zed\n", // Names cannot identify unrelated apps.
                "42 invalid node\n20 1 Zed\n",
                "42 -20 node\n20 1 Zed\n",
                "42 2147483648 node\n20 1 Zed\n",
                "42 20\n20 1 Zed\n", // Incomplete snapshot row.
            ]
            for snapshot in snapshots {
                let attributed = LocalWorkspaceActivity.attributingApplications(
                    to: processes,
                    processSnapshot: snapshot,
                    applications: [.init(pid: 20, name: "Zed"), .init(pid: 1, name: "Root")]
                )

                #expect(attributed == processes)
                #expect(attributed.first?.details == "node (PID 42)\n/fixture/checkout")
            }
        }

        @Test func preservesRawDetailsWhenNativeApplicationIdentityIsUnavailable() {
            let processes = [LocalWorkspaceActivity.ProcessInfo(pid: 42, executable: "node", directory: "/fixture/checkout")]
            let applicationSnapshots: [[LocalWorkspaceActivity.ApplicationInfo]] = [[], [.init(pid: 20, name: "")]]
            for applications in applicationSnapshots {
                let attributed = LocalWorkspaceActivity.attributingApplications(
                    to: processes,
                    processSnapshot: "20 1 Zed\n42 20 node\n",
                    applications: applications
                )

                #expect(attributed == processes)
                #expect(attributed.first?.details == "node (PID 42)\n/fixture/checkout")
            }
        }

        @Test func showsDirectApplicationOwnersOnlyOnce() {
            let attributed = LocalWorkspaceActivity.attributingApplications(
                to: [.init(pid: 20, executable: "zed", directory: "/fixture/checkout")],
                processSnapshot: "20 1 /Applications/Zed.app/Contents/MacOS/zed\n",
                applications: [.init(pid: 20, name: "Zed")]
            )

            #expect(attributed == [
                .init(pid: 20, executable: "zed", directory: "/fixture/checkout", application: .init(pid: 20, name: "Zed")),
            ])
            #expect(attributed.first?.details == "Zed (PID 20)\n/fixture/checkout")
        }

        @Test func detectsAnOwnedProcessUsingAWorkspaceSubdirectory() async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("PReekActivity-\(UUID().uuidString)")
            let nested = root.appendingPathComponent("subdirectory")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["60"]
            process.currentDirectoryURL = nested
            try process.run()
            defer {
                process.terminate()
                process.waitUntilExit()
            }
            let physicalDirectory = try LocalWorkspaceSafety.physicalURL(nested).path
            let processes = try await LocalWorkspaceActivity.processesUsing(root)
            #expect(processes.contains {
                $0.pid == process.processIdentifier && $0.executable == "sleep" && $0.directory == physicalDirectory
            })
        }
    }
#endif
