import SwiftUI

struct PullRequestsDisclosureGroupList: View {
    var pullRequests: [PullRequest]
    var setRead: (PullRequest.ID, Bool) -> Void
    var viewerLogin: String? = nil

    @FocusState private var focusedPullRequest: PullRequest.ID?

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                // Inline ForEach + Divider (instead of DividedView) keeps the LazyVStack genuinely
                // lazy: DividedView's _VariadicView reads all children up front, which forces every
                // row to be realized on each list update (e.g. filter toggles).
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(pullRequests) { pullRequest in
                        PullRequestDisclosureGroup(
                            pullRequest,
                            setRead: setRead,
                            viewerLogin: viewerLogin
                        )
                        .equatable()
                        .focused($focusedPullRequest, equals: pullRequest.id)

                        if pullRequest.id != pullRequests.last?.id {
                            Divider()
                        }
                    }
                    // Pin to the stable outer width (not the ScrollView's content width) so the
                    // list doesn't shift when the vertical scroll bar appears.
                    // 23 = 3pt leading padding (below) + ~20pt trailing margin to clear the scroll bar.
                    .frame(width: geometry.size.width - 23)
                }
                .padding(.leading, 3)
                .padding(.vertical, 5)
            }
        }
        .defaultFocus($focusedPullRequest, pullRequests.first?.id)
    }
}

#Preview {
    PullRequestsDisclosureGroupList(
        pullRequests: [
            PullRequest.preview(id: "1", title: "short"),
            PullRequest.preview(id: "2", title: "long long long long long long long long long long long long long long long long long long long"),
            PullRequest.preview(id: "3", lastUpdated: Calendar.current.date(byAdding: .day, value: -1, to: Date())!),
            PullRequest.preview(id: "4", lastUpdated: Calendar.current.date(byAdding: .day, value: -3, to: Date())!),
            PullRequest.preview(id: "5"),
            PullRequest.preview(id: "6"),
            PullRequest.preview(id: "7"),
            PullRequest.preview(id: "8"),
            PullRequest.preview(id: "9"),
            PullRequest.preview(id: "10"),
            PullRequest.preview(id: "11"),
            PullRequest.preview(id: "12"),
            PullRequest.preview(id: "13"),
            PullRequest.preview(id: "14"),
            PullRequest.preview(id: "15"),
            PullRequest.preview(id: "16"),
            PullRequest.preview(id: "17"),
            PullRequest.preview(id: "18"),
        ],
        setRead: { _, _ in }
    )
}
