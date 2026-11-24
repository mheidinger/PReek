#if os(macOS)
    import Foundation

    /// Pull-request details shared by editor workspaces and agent context preparation.
    enum LocalPullRequestAPI {
        struct Details: Decodable {
            struct Ref: Decodable {
                struct Repository: Decodable {
                    let fullName: String

                    private enum CodingKeys: String, CodingKey {
                        case fullName = "full_name"
                    }
                }

                let sha: String
                let ref: String
                let repository: Repository?

                private enum CodingKeys: String, CodingKey {
                    case sha, ref
                    case repository = "repo"
                }
            }

            let title: String
            let body: String?
            let url: URL
            let head: Ref
            let base: Ref

            private enum CodingKeys: String, CodingKey {
                case title, body, head, base
                case url = "html_url"
            }
        }

        static func metadata(for url: URL) async throws -> LocalWorkspaceService.Metadata {
            let details = try await details(for: url)
            return LocalWorkspaceService.Metadata(
                headSHA: details.head.sha,
                baseSHA: details.base.sha,
                title: details.title,
                pushDestination: details.head.repository.map {
                    .init(repository: $0.fullName, branch: details.head.ref)
                }
            )
        }

        static func details(for url: URL) async throws -> Details {
            let identity = try LocalWorkspaceService.identity(for: url)
            let repository = "\(identity.owner)/\(identity.repository)"
            let (data, _) = try await GitHubService.localActionRequest(
                pullRequestURL: url,
                path: "repos/\(repository)/pulls/\(identity.number)"
            )
            let details = try JSONDecoder().decode(Details.self, from: data)
            try validateIdentity(url: details.url, repository: details.base.repository?.fullName, expected: url, identity: identity)
            return details
        }

        static func cleanupState(for url: URL) async throws -> (completed: Bool, headSHA: String?, title: String?) {
            try await cleanupState(for: url) { url, path in
                let (data, _) = try await GitHubService.localActionRequest(pullRequestURL: url, path: path)
                return data
            }
        }

        /// The injectable transport keeps lifecycle responses testable without account credentials.
        static func cleanupState(
            for url: URL, request: (URL, String) async throws -> Data
        ) async throws -> (completed: Bool, headSHA: String?, title: String?) {
            struct Completion: Decodable {
                struct Base: Decodable {
                    let repo: Details.Ref.Repository?
                }

                struct Head: Decodable {
                    let sha: String?
                }

                let html_url: URL
                let base: Base
                let head: Head?
                let state: String
                let merged: Bool
                let title: String?
            }
            let identity = try LocalWorkspaceService.identity(for: url)
            let data = try await request(url, "repos/\(identity.owner)/\(identity.repository)/pulls/\(identity.number)")
            let completion = try JSONDecoder().decode(Completion.self, from: data)
            try validateIdentity(url: completion.html_url, repository: completion.base.repo?.fullName, expected: url, identity: identity)
            guard ["open", "closed"].contains(completion.state) else {
                throw LocalActionError(message: String(localized: "GitHub returned an unknown pull request state."))
            }
            return (completion.state == "closed" || completion.merged, completion.head?.sha, completion.title)
        }

        private static func validateIdentity(
            url: URL, repository: String?, expected: URL, identity: LocalWorkspaceService.Identity
        ) throws {
            guard url.scheme == "https", url.user == nil, url.password == nil,
                  url.host?.lowercased() == expected.host?.lowercased(),
                  url.port == expected.port,
                  normalizedPath(url) == normalizedPath(expected),
                  repository?.lowercased() == "\(identity.owner)/\(identity.repository)"
            else {
                throw LocalActionError(message: String(localized: "GitHub returned a different repository or pull request. Check the repository mapping."))
            }
        }

        /// Complete issue discussion is also explicit association evidence, not a key search.
        static func associationDiscussion(for url: URL) async throws -> String {
            struct Body: Decodable { let body: String? }
            let identity = try LocalWorkspaceService.identity(for: url)
            let path = "repos/\(identity.owner)/\(identity.repository)/issues/\(identity.number)/comments"
            var next: URL?
            var seen = Set<URL>()
            var bodies: [String] = []
            repeat {
                let (data, response) = try await GitHubService.localActionRequest(pullRequestURL: url, path: path, pageURL: next)
                bodies += try JSONDecoder().decode([Body].self, from: data).compactMap(\.body)
                next = GitHubService.localActionNextPage(response)
                if let next, !seen.insert(next).inserted {
                    throw LocalActionError(message: String(localized: "GitHub repeated a discussion pagination URL."))
                }
            } while next != nil
            return bodies.joined(separator: "\n")
        }

        private static func normalizedPath(_ url: URL) -> String {
            url.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
    }
#endif
