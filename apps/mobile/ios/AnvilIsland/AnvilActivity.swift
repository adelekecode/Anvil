import ActivityKit
import AppIntents
import Foundation

// Compiled into both the app and the widget extension: the app fills this in,
// the extension draws it.

/// What the Dynamic Island and lock screen show while Anvil is in the background.
@available(iOS 17.0, *)
struct AnvilActivity: ActivityAttributes {

    struct ContentState: Codable, Hashable {
        enum Kind: String, Codable {
            /// In the background, still able to receive.
            case standby
            case ringing, outgoing, call, room, message
        }

        var kind: Kind
        var title = ""
        /// For a message, its text. Never drawn on the lock screen.
        var detail = ""
        /// The peer, room or conversation this is about.
        var target = ""
        /// When the call or room began.
        var since: Date?
    }
}

/// A button press on its way to `AnvilAlerts`. `LiveActivityIntent`s run in the
/// app's process, not the extension's, so an ordinary notification reaches it.
enum AnvilIslandAction {
    static let notification = Notification.Name("dev.anvil.island-action")

    static func send(_ action: String, target: String) {
        NotificationCenter.default.post(
            name: notification,
            object: nil,
            userInfo: ["action": action, "target": target]
        )
    }
}

@available(iOS 17.0, *)
struct AnswerCallIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Answer"
    static var isDiscoverable = false
    /// iOS does not let an app in the background open the microphone.
    static var openAppWhenRun = true

    @Parameter(title: "Call") var target: String

    init() {}
    init(target: String) { self.target = target }

    @MainActor func perform() async throws -> some IntentResult {
        AnvilIslandAction.send("accept", target: target)
        return .result()
    }
}

@available(iOS 17.0, *)
struct DeclineCallIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Decline"
    static var isDiscoverable = false

    @Parameter(title: "Call") var target: String

    init() {}
    init(target: String) { self.target = target }

    @MainActor func perform() async throws -> some IntentResult {
        AnvilIslandAction.send("decline", target: target)
        return .result()
    }
}

/// Ends a call, or leaves a room.
@available(iOS 17.0, *)
struct EndCallIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "End"
    static var isDiscoverable = false

    @Parameter(title: "Call") var target: String

    init() {}
    init(target: String) { self.target = target }

    @MainActor func perform() async throws -> some IntentResult {
        AnvilIslandAction.send("end", target: target)
        return .result()
    }
}
