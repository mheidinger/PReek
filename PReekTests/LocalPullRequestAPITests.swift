#if os(macOS)
    import Foundation
    import Testing

    struct LocalPullRequestAPITests {
        private let url = URL(string: "https://github.com/owner/repo/pull/42")!

        @Test(arguments: ["open", "closed", "merged"])
        func completionUsesDirectPullRequestState(_ state: String) async throws {
            let snapshot = try await LocalPullRequestAPI.cleanupState(for: url) { requestedURL, path in
                #expect(requestedURL == url)
                #expect(path == "repos/owner/repo/pulls/42")
                return response(state: state == "merged" ? "open" : state, merged: state == "merged")
            }
            #expect(snapshot.completed == (state != "open"))
            #expect(snapshot.headSHA == "0123456789abcdef0123456789abcdef01234567")
            #expect(snapshot.title == "Handle empty search results")
        }

        @Test(arguments: [
            "https://other.invalid/owner/repo/pull/42", "https://github.com/owner/repo/pull/43",
            "http://github.com/owner/repo/pull/42", "https://github.com/other/repo/pull/42",
        ])
        func completionRejectsDifferentResponseIdentity(_ returnedURL: String) async throws {
            await #expect(throws: LocalActionError.self) {
                try await LocalPullRequestAPI.cleanupState(for: url) { _, _ in
                    response(returnedURL: returnedURL)
                }
            }
        }

        @Test func completionRejectsDifferentBaseRepository() async throws {
            await #expect(throws: LocalActionError.self) {
                try await LocalPullRequestAPI.cleanupState(for: url) { _, _ in
                    response(repository: "someone/fork")
                }
            }
        }

        @Test func completionPropagatesUnavailableStatus() async throws {
            let unavailable = URLError(.userAuthenticationRequired)
            await #expect(throws: unavailable) {
                try await LocalPullRequestAPI.cleanupState(for: url) { _, _ in throw unavailable }
            }
        }

        @Test(arguments: ["{}", #"{"state":"closed","merged":true}"#])
        func completionDoesNotGuessFromIncompleteResponses(_ json: String) async throws {
            await #expect(throws: DecodingError.self) {
                try await LocalPullRequestAPI.cleanupState(for: url) { _, _ in Data(json.utf8) }
            }
        }

        @Test func completionRejectsUnknownState() async throws {
            await #expect(throws: LocalActionError.self) {
                try await LocalPullRequestAPI.cleanupState(for: url) { _, _ in response(state: "unknown") }
            }
        }

        private func response(
            state: String = "closed", merged: Bool = false,
            returnedURL: String = "https://github.com/owner/repo/pull/42", repository: String = "owner/repo"
        ) -> Data {
            Data("""
            {"html_url":"\(returnedURL)","base":{"repo":{"full_name":"\(repository)"}},"state":"\(state)","merged":\(merged),"head":{"sha":"0123456789abcdef0123456789abcdef01234567"},"title":"Handle empty search results"}
            """.utf8)
        }
    }
#endif
