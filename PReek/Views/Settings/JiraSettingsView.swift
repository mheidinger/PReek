import SwiftUI

struct JiraSettingsView: View {
    @ObservedObject var configViewModel: ConfigViewModel
    @Environment(\.externalActionsAllowed) private var externalActionsAllowed
    @State private var testTask: Task<Void, Never>?
    @State private var isTesting = false
    @State private var testResult: String?
    @State private var testFailed = false
    @State private var showAdvanced = false

    var body: some View {
        Section {
            Toggle("Enable Jira", isOn: $configViewModel.jira.enabled)
            TextField("Jira server URL", text: $configViewModel.jira.serverURL, prompt: Text("https://jira.example.com"))
                .autocorrectionDisabled()
            #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
            #endif
            RevealSecureField(text: $configViewModel.jira.token, accessibilityLabel: Text("Jira personal access token")) {
                Text("Personal access token")
            }
            HStack {
                Button("Test Connection") { testConnection() }
                    .disabled(isTesting || configViewModel.jira.serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || configViewModel.jira.token.isEmpty)
                if isTesting {
                    ProgressView().controlSize(.small)
                }
            }
            if let testResult {
                Label(testResult, systemImage: testFailed ? "exclamationmark.triangle" : "checkmark.circle")
                    .font(.callout)
                    .foregroundStyle(testFailed ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Jira Connection")
        } footer: {
            Text("Optional Jira Data Center connection. GitHub is still required. Use an HTTPS server URL, including its context path, and a personal access token.")
        }
        Section {
            DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("JQL")
                            .font(.headline)
                        Spacer()
                        Button("Reset JQL") {
                            configViewModel.jira.jql = JiraConfiguration.defaultJQL
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    TextEditor(text: $configViewModel.jira.jql)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .frame(height: 140)
                        .background(.background, in: RoundedRectangle(cornerRadius: 6))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(.secondary.opacity(0.3))
                        }
                        .accessibilityLabel("JQL")
                    Text("The default query shows your assigned tickets that are not done.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disclosureGroupStyle(FullWidthDisclosureGroupStyle())
        }
        .onChange(of: configViewModel.jira) { _, _ in
            cancelTest()
            testResult = nil
        }
        .onDisappear { cancelTest() }
    }

    private func cancelTest() {
        testTask?.cancel()
        testTask = nil
        isTesting = false
    }

    private func testConnection() {
        let configuration = configViewModel.jira
        isTesting = true
        testResult = nil
        testTask = Task { @MainActor in
            do {
                let name: String
                if externalActionsAllowed {
                    name = try await JiraService(configuration: configuration).testConnection()
                } else {
                    name = "Offline Jira Reviewer"
                }
                guard !Task.isCancelled, configuration == configViewModel.jira else { return }
                testFailed = false
                testResult = String(localized: "Connected as \(name)")
            } catch {
                guard !Task.isCancelled, configuration == configViewModel.jira else { return }
                testFailed = true
                testResult = error.localizedDescription
            }
            isTesting = false
            testTask = nil
        }
    }
}
