import SwiftUI

struct LastUpdatedText: View {
    let lastUpdated: Date?

    var body: some View {
        Text("Last updated at \(lastUpdated?.formatted(date: .omitted, time: .shortened) ?? "...")")
            .foregroundStyle(.secondary)
    }
}

/// Shared timestamp and refresh controls; each screen owns its refresh operation.
struct RefreshStatusView: View {
    let lastUpdated: Date?
    let isRefreshing: Bool
    var showsLastUpdated = true
    let refresh: () -> Void

    var body: some View {
        HStack {
            if showsLastUpdated {
                LastUpdatedText(lastUpdated: lastUpdated)
            }
            Group {
                if isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button(action: refresh) {
                        Label("Refresh", systemImage: "arrow.clockwise.circle")
                            .labelStyle(.iconOnly)
                        #if os(macOS)
                            .font(.title)
                        #endif
                    }
                    .buttonStyle(.borderless)
                    .help("Refresh")
                    .keyboardShortcut("r")
                }
            }
            #if os(macOS)
            .frame(width: 25, height: 34)
            #endif
        }
        .fixedSize()
    }
}
