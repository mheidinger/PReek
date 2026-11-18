#if os(macOS)
    import AppKit
    import Darwin
    import Foundation

    enum LocalWorkspaceActivity {
        struct ApplicationInfo: Equatable, Sendable {
            let pid: Int32
            let name: String
        }

        struct ProcessInfo: Equatable, Sendable {
            let pid: Int32
            let executable: String
            let directory: String
            let application: ApplicationInfo?

            init(pid: Int32, executable: String, directory: String, application: ApplicationInfo? = nil) {
                self.pid = pid
                self.executable = executable
                self.directory = directory
                self.application = application
            }

            var details: String {
                let process = "\(executable) (PID \(pid))"
                guard let application else { return "\(process)\n\(directory)" }
                let owner = "\(application.name) (PID \(application.pid))"
                return application.pid == pid ? "\(owner)\n\(directory)" : "\(owner) → \(process)\n\(directory)"
            }
        }

        /// Inspect owned process working directories without activating or controlling applications.
        static func processesUsing(_ workspace: URL) async throws -> [ProcessInfo] {
            let physicalWorkspace = try LocalWorkspaceSafety.physicalURL(workspace)
            let result = try await LocalCommand.run("/usr/sbin/lsof", ["-nP", "-a", "-u", String(getuid()), "-d", "cwd", "-F0pcn", "+c", "0"])
            guard result.status == 0, result.error.isEmpty else {
                throw LocalActionError(message: String(localized: "Could not verify whether a process is using this workspace."))
            }
            let processes = parseProcesses(result.output, workspace: physicalWorkspace)
            guard !processes.isEmpty else { return processes }

            // Attribution is optional: a failed snapshot must never hide a verified cwd blocker.
            let snapshot: LocalCommand.Result
            do {
                snapshot = try await LocalCommand.run("/bin/ps", ["-A", "-ww", "-o", "pid=,ppid=,comm="])
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return processes
            }
            guard snapshot.status == 0, snapshot.error.isEmpty else { return processes }
            let applications = await MainActor.run {
                NSWorkspace.shared.runningApplications.compactMap { application -> ApplicationInfo? in
                    guard application.processIdentifier > 1,
                          let name = application.localizedName, !name.isEmpty else { return nil }
                    return ApplicationInfo(pid: application.processIdentifier, name: name)
                }
            }
            return attributingApplications(to: processes, processSnapshot: snapshot.output, applications: applications)
        }

        static func parseProcesses(_ output: String, workspace: URL) -> [ProcessInfo] {
            let path = workspace.path
            let prefix = path == "/" ? "/" : path + "/"
            var pid: Int32?
            var executable: String?
            var processes: [ProcessInfo] = []
            for field in output.split(separator: "\0") {
                // lsof separates records with a newline in addition to NUL field terminators.
                let value = field.first == "\n" ? field.dropFirst() : field[...]
                switch value.first {
                case "p":
                    let number = value.dropFirst()
                    pid = !number.isEmpty && number.allSatisfy { $0.isASCII && $0.isNumber } ? Int32(number) : nil
                    if let value = pid, value <= 0 {
                        pid = nil
                    }
                    executable = nil
                case "c":
                    let name = value.dropFirst()
                    executable = name.isEmpty ? nil : String(name)
                case "n":
                    let directory = value.dropFirst()
                    guard let pid, let executable,
                          directory == path || directory.hasPrefix(prefix) else { continue }
                    processes.append(ProcessInfo(pid: pid, executable: executable, directory: String(directory)))
                default:
                    continue
                }
            }
            return processes.sorted {
                if $0.pid != $1.pid {
                    return $0.pid < $1.pid
                }
                if $0.executable != $1.executable {
                    return $0.executable < $1.executable
                }
                return $0.directory < $1.directory
            }
        }

        /// Only native application PIDs identify owners; command names never imply an application.
        /// A single injected ps snapshot keeps ancestry traversal deterministic and side-effect free.
        static func attributingApplications(
            to processes: [ProcessInfo],
            processSnapshot: String,
            applications: [ApplicationInfo]
        ) -> [ProcessInfo] {
            var parents: [Int32: Int32] = [:]
            for line in processSnapshot.split(whereSeparator: \.isNewline) {
                let fields = line.split(maxSplits: 2, whereSeparator: { $0 == " " || $0 == "\t" })
                guard fields.count == 3,
                      fields[0].allSatisfy({ $0.isASCII && $0.isNumber }),
                      fields[1].allSatisfy({ $0.isASCII && $0.isNumber }),
                      let pid = Int32(fields[0]), pid > 1,
                      let parent = Int32(fields[1]), parent >= 0 else { continue }
                parents[pid] = parent
            }
            var applicationsByPID: [Int32: ApplicationInfo] = [:]
            for application in applications where application.pid > 1 && !application.name.isEmpty {
                applicationsByPID[application.pid] = application
            }
            return processes.map { process in
                var pid = process.pid
                var visited: Set<Int32> = []
                var application: ApplicationInfo?
                while pid > 1, let parent = parents[pid], visited.insert(pid).inserted {
                    if let owner = applicationsByPID[pid] {
                        application = owner
                        break
                    }
                    pid = parent
                }
                return ProcessInfo(
                    pid: process.pid,
                    executable: process.executable,
                    directory: process.directory,
                    application: application
                )
            }
        }
    }
#endif
