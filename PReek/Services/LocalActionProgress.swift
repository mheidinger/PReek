#if os(macOS)
    import SwiftUI

    enum LocalActionProgress: Equatable {
        case preparing
        case startingAgent
        case openingEditor(String)
    }

    struct LocalActionProgressView: View {
        let progress: LocalActionProgress

        private var message: Text {
            switch progress {
            case .preparing: Text("Preparing workspace…")
            case .startingAgent: Text("Starting local agent…")
            case let .openingEditor(name): Text("Opening \(name)…")
            }
        }

        var body: some View {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                message
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        }
    }
#endif
