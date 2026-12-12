import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct AnvilIslandBundle: WidgetBundle {
    var body: some Widget { AnvilIsland() }
}

struct AnvilIsland: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AnvilActivity.self) { context in
            LockScreenView(state: context.state)
                .activityBackgroundTint(Color(red: 0.07, green: 0.08, blue: 0.10))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(context.state.link)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                // One full-width region: beside a timer, the centre region
                // indents itself and the name stops lining up with the rest.
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: state.kind == .message ? 2 : 8) {
                        Header(state: state)
                        if state.kind == .message {
                            Text(state.detail)
                                .font(.body)
                                .lineLimit(2)
                                // Clear of the island's rounded corners.
                                .padding(.bottom, 10)
                        } else {
                            Controls(state: state)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                Image(systemName: state.symbol).foregroundStyle(state.tint)
            } compactTrailing: {
                if state.since != nil {
                    Elapsed(state: state).font(.caption)
                } else if !state.title.isEmpty {
                    Text(state.title).font(.caption).lineLimit(1).frame(maxWidth: 64)
                }
            } minimal: {
                Image(systemName: state.symbol).foregroundStyle(state.tint)
            }
            .widgetURL(state.link)
            .keylineTint(state.tint)
        }
    }
}

/// Readable by whoever is holding the phone, so it says who but not what.
private struct LockScreenView: View {
    let state: AnvilActivity.ContentState

    var body: some View {
        VStack(spacing: 12) {
            Header(state: state)
            Controls(state: state)
        }
        .foregroundStyle(.white)
        .padding(16)
    }
}

private struct Header: View {
    let state: AnvilActivity.ContentState

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(state.heading).font(.headline).lineLimit(1)
                if let caption = state.caption {
                    Text(caption).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            Elapsed(state: state).font(.headline)
        }
    }
}

private struct Elapsed: View {
    let state: AnvilActivity.ContentState

    var body: some View {
        if let since = state.since {
            // A timer asks for all the width it might ever need.
            Text(timerInterval: since...since.addingTimeInterval(86_400), countsDown: false)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .foregroundStyle(state.tint)
                .frame(width: 52)
        }
    }
}

private struct Controls: View {
    let state: AnvilActivity.ContentState

    var body: some View {
        switch state.kind {
        case .ringing:
            HStack(spacing: 12) {
                Button(intent: DeclineCallIntent(target: state.target)) {
                    label("Decline", "phone.down.fill")
                }
                .tint(.red)
                Button(intent: AnswerCallIntent(target: state.target)) {
                    label("Answer", "phone.fill")
                }
                .tint(.green)
            }
        case .call, .outgoing, .room:
            Button(intent: EndCallIntent(target: state.target)) {
                label(state.kind == .room ? "Leave" : "End", "phone.down.fill")
            }
            .tint(.red)
        case .standby, .message:
            EmptyView()
        }
    }

    private func label(_ text: LocalizedStringKey, _ symbol: String) -> some View {
        Label(text, systemImage: symbol).frame(maxWidth: .infinity)
    }
}

private extension AnvilActivity.ContentState {
    var heading: String { kind == .standby ? "Anvil" : title }

    var caption: String? {
        switch kind {
        case .standby: "Listening for people nearby"
        case .ringing: "Incoming call"
        case .outgoing: "Calling…"
        case .call: "Encrypted call"
        case .room: detail
        case .message: nil
        }
    }

    var symbol: String {
        switch kind {
        case .standby: "dot.radiowaves.left.and.right"
        case .ringing: "phone.arrow.down.left.fill"
        case .outgoing: "phone.arrow.up.right.fill"
        case .call: "phone.fill"
        case .room: "person.2.wave.2.fill"
        case .message: "message.fill"
        }
    }

    var tint: Color {
        switch kind {
        case .ringing, .outgoing, .call, .room: .green
        case .standby, .message: Color(red: 0.66, green: 0.78, blue: 1.0)
        }
    }

    /// Opened by tapping. Widget links go only to the app that owns the widget,
    /// so there is no URL scheme for anyone else to call.
    var link: URL? {
        guard kind == .message else { return nil }
        var components = URLComponents()
        components.scheme = "anvil-island"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "key", value: target)]
        return components.url
    }
}
