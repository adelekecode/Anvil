import ActivityKit
import AudioToolbox
import Flutter
import UIKit
import UserNotifications

/// Gets the user's attention on iOS.
///
/// `alerts.dart` says what happened; this decides how to show it:
///
/// - **Incoming calls** go to CallKit, which rings them like any phone call.
///   Where it is unavailable they ring as a notification instead.
/// - **Messages** are a banner with the app in front.
/// - **With the app in the background** a Live Activity shows messages, rooms
///   and outgoing calls in the Dynamic Island, or on the lock screen of phones
///   without one. Where those are unavailable, notifications do the whole job.
///
/// Sounds are always the device's own ringtone and notification tone.
///
/// ## What iOS does not allow
///
/// A Live Activity can only be *started* with the app in front, though it can
/// be updated from the background. So one is started whenever the user leaves,
/// saying only that Anvil is listening, and becomes the call or message if one
/// comes. iOS suspends the app about 30 seconds later unless a call or room is
/// keeping audio running, and the activity is taken down then: it must not say
/// Anvil is listening when it is not.
@MainActor
final class AnvilAlerts: NSObject {

    static let shared = AnvilAlerts()

    private struct Status: Equatable {
        var kind = "idle"
        var title = ""
        var target = ""
        var detail = ""
        var muted = false

        /// Audio is running, and with it the app.
        var isLive: Bool { kind == "call" || kind == "room" }
    }

    private struct Message {
        let title: String
        let body: String
        let key: String
    }

    private static let callNotification = "anvil.call"
    private static let messageOverCall: TimeInterval = 6

    private let systemCalls = SystemCalls()
    private var channel: FlutterMethodChannel?
    private var status = Status()
    private var since: Date?
    private var message: Message?
    private var declined = false
    /// CallKit is not ringing this call, so the app is.
    private var ringsAlone = false
    private var inBackground = false
    private var vibration: Timer?
    private var messageTimeout: Timer?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    /// Waiting for the app to be in front, where it may use the microphone.
    private var pendingAnswer: String?

    private var center: UNUserNotificationCenter { .current() }

    // MARK: - Setup

    func start() {
        center.delegate = self
        systemCalls.onAnswer = { [weak self] in
            guard let self else { return }
            self.send("accept", target: self.status.target)
        }
        systemCalls.onEnd = { [weak self] in
            guard let self else { return }
            self.declined = true
            self.send(self.status.kind == "ringing" ? "decline" : "end", target: self.status.target)
        }
        systemCalls.onMute = { [weak self] muted in self?.send(muted ? "mute" : "unmute", target: "") }
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Self.callNotification,
                actions: [
                    UNNotificationAction(
                        identifier: "decline", title: "Decline", options: .destructive),
                    UNNotificationAction(
                        identifier: "accept", title: "Answer", options: .foreground),
                ],
                intentIdentifiers: []
            ),
        ])

        observe(UIApplication.willResignActiveNotification) { $0.willLeave() }
        observe(UIApplication.didEnterBackgroundNotification) { $0.didLeave() }
        observe(UIApplication.didBecomeActiveNotification) { $0.didReturn() }
        observe(UIApplication.willTerminateNotification) { $0.island.endBeforeExit() }
        NotificationCenter.default.addObserver(
            forName: AnvilIslandAction.notification, object: nil, queue: .main
        ) { [weak self] note in
            guard let action = note.userInfo?["action"] as? String,
                  let target = note.userInfo?["target"] as? String
            else { return }
            MainActor.assumeIsolated { self?.perform(action, target: target) }
        }
        // Anything left over from a run that was killed is about a call that
        // no longer exists.
        island.end()
        center.removeDeliveredNotifications(withIdentifiers: [Self.callNotification])
    }

    private func observe(
        _ name: Notification.Name, _ body: @escaping @MainActor (AnvilAlerts) -> Void
    ) {
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                body(self)
            }
        }
    }

    func connect(_ messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(name: "dev.anvil/alerts", binaryMessenger: messenger)
        self.channel = channel
        channel.setMethodCallHandler { [weak self] call, result in
            let arguments = call.arguments as? [String: String] ?? [:]
            MainActor.assumeIsolated {
                guard let self else { return }
                switch call.method {
                case "requestPermission":
                    self.center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
                case "status": self.statusChanged(arguments)
                case "message": self.messageArrived(arguments)
                case "clear": self.clearMessages(in: arguments["key"] ?? "")
                default: return result(FlutterMethodNotImplemented)
                }
                result(nil)
            }
        }
    }

    // MARK: - What happened

    private func statusChanged(_ new: [String: String]) {
        let old = status
        status = Status(
            kind: new["kind"] ?? "idle",
            title: new["title"] ?? "",
            target: new["target"] ?? "",
            detail: new["detail"] ?? "",
            muted: new["muted"] == "true"
        )
        if status.kind != old.kind { since = status.isLive ? Date() : nil }

        if status.kind == "ringing", old.kind != "ringing" {
            declined = false
            startRinging()
        } else if old.kind == "ringing", status.kind != "ringing" {
            if status.kind == "call" { systemCalls.answered() }
            stopRinging()
            if status.kind == "idle", inBackground, !declined {
                notifyMissed(from: old.title)
            }
        }
        if status.kind == "call" {
            systemCalls.mute(status.muted)
        } else if status.kind != "ringing" {
            systemCalls.ended()
        }
        if inBackground, old.isLive, !status.isLive { holdAwake() }
        // A plain update right after the one that alerts would cancel the alert.
        if !ringsAlone { refreshIsland() }
    }

    private func messageArrived(_ new: [String: String]) {
        let arrived = Message(
            title: new["title"] ?? "", body: new["body"] ?? "", key: new["key"] ?? "")
        message = inBackground ? arrived : nil

        // Two alerts for one message would be one too many. With the island
        // showing it, the notification is only the copy that stays behind.
        let onIsland = inBackground && island.isShowing && status.kind != "ringing"
        notify(
            id: new["id"] ?? UUID().uuidString,
            title: arrived.title,
            body: arrived.body,
            sound: onIsland ? nil : .default,
            thread: arrived.key,
            quiet: onIsland
        )
        refreshIsland(alert: onIsland)

        messageTimeout?.invalidate()
        if status.kind != "idle" {
            // A message interrupts a call on the island; it does not replace it.
            messageTimeout = .scheduledTimer(
                withTimeInterval: Self.messageOverCall, repeats: false
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.message = nil
                    self?.refreshIsland()
                }
            }
        }
    }

    private func clearMessages(in key: String) {
        center.getDeliveredNotifications { [center] delivered in
            center.removeDeliveredNotifications(withIdentifiers: delivered
                .filter { $0.request.content.threadIdentifier == key }
                .map(\.request.identifier))
        }
    }

    // MARK: - Ringing

    private func startRinging() {
        let target = status.target
        systemCalls.ring(from: status.title) { [weak self] outcome in
            guard let self, outcome == .unavailable,
                  self.status.kind == "ringing", self.status.target == target
            else { return }
            self.ringWithoutCallKit()
        }
    }

    /// The ringtone belongs to CallKit, so this has to make do with the
    /// notification tone. With the app in front only the sound is let through:
    /// the call screen is already showing.
    private func ringWithoutCallKit() {
        ringsAlone = true
        let onIsland = inBackground && island.isShowing
        notify(
            id: Self.callNotification,
            title: status.title,
            body: "Incoming call",
            sound: onIsland ? nil : .default,
            category: Self.callNotification,
            quiet: onIsland
        )
        refreshIsland(alert: onIsland)
        vibration?.invalidate()
        guard !inBackground else { return }
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        vibration = .scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        }
    }

    private func notifyMissed(from name: String) {
        notify(id: UUID().uuidString, title: name, body: "Missed call", sound: nil)
    }

    private func stopRinging() {
        ringsAlone = false
        vibration?.invalidate()
        vibration = nil
        center.removePendingNotificationRequests(withIdentifiers: [Self.callNotification])
        center.removeDeliveredNotifications(withIdentifiers: [Self.callNotification])
    }

    // MARK: - Coming and going

    private func willLeave() {
        // iOS is already showing this call.
        guard !systemCalls.isActive else { return }
        island.start(islandState)
    }

    private func didLeave() {
        inBackground = true
        holdAwake()
        // Ring again as a notification, which can be answered from outside.
        if ringsAlone { ringWithoutCallKit() }
    }

    private func didReturn() {
        inBackground = false
        message = nil
        messageTimeout?.invalidate()
        releaseAwake()
        island.end()
        if let target = pendingAnswer {
            pendingAnswer = nil
            send("accept", target: target)
        }
    }

    /// Asks iOS for the half minute it allows before suspending the app.
    private func holdAwake() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.ringsAlone {
                    // Nothing can answer it once the app stops running.
                    self.stopRinging()
                    self.notifyMissed(from: self.status.title)
                }
                if !self.status.isLive, !self.systemCalls.isActive { self.island.endBeforeExit() }
                self.releaseAwake()
            }
        }
    }

    private func releaseAwake() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - What the user did about it

    /// A tap on the island while it was showing a message.
    func open(_ url: URL) -> Bool {
        guard url.scheme == "anvil-island" else { return false }
        let key = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "key" }?.value
        if let key { send("open", target: key) }
        return true
    }

    private func perform(_ action: String, target: String) {
        if action == "decline" { declined = true }
        if action == "accept", UIApplication.shared.applicationState != .active {
            pendingAnswer = target
        } else {
            send(action, target: target)
        }
    }

    private func send(_ action: String, target: String) {
        channel?.invokeMethod("action", arguments: ["action": action, "target": target])
    }

    // MARK: - Notifications

    private func notify(
        id: String, title: String, body: String, sound: UNNotificationSound?,
        category: String = "", thread: String = "", quiet: Bool = false
    ) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = sound
        content.categoryIdentifier = category
        content.threadIdentifier = thread
        content.userInfo = ["target": thread.isEmpty ? status.target : thread]
        if quiet, #available(iOS 15.0, *) { content.interruptionLevel = .passive }
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    // MARK: - Dynamic Island

    private lazy var island = AnvilIslandPresenter()

    private var islandState: AnvilIslandPresenter.State {
        // One island, so leave calls iOS is showing to iOS.
        let status = systemCalls.isActive ? Status() : status
        // A ringing call outranks a message; a message briefly outranks the rest.
        if let message, status.kind != "ringing" {
            return .init(kind: "message", title: message.title, detail: message.body,
                         target: message.key)
        }
        return .init(kind: status.kind == "idle" ? "standby" : status.kind, title: status.title,
                     detail: status.detail, target: status.target, since: since)
    }

    private func refreshIsland(alert: Bool = false) {
        island.update(islandState, alert: alert)
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension AnvilAlerts: UNUserNotificationCenterDelegate {

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let isCall = notification.request.identifier == "anvil.call"
        if #available(iOS 14.0, *) {
            completionHandler(isCall ? [.sound, .list] : [.banner, .sound, .list])
        } else {
            completionHandler(isCall ? [.sound] : [.alert, .sound])
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let content = response.notification.request.content
        let target = content.userInfo["target"] as? String ?? ""
        let action = response.actionIdentifier
        let isMessage = !content.threadIdentifier.isEmpty
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                switch action {
                case "accept", "decline": self.perform(action, target: target)
                // Opening a call notification shows the call screen by itself.
                case UNNotificationDefaultActionIdentifier where isMessage:
                    self.perform("open", target: target)
                default: break
                }
            }
            completionHandler()
        }
    }
}

// MARK: - Live Activity

/// Hides that Live Activities need iOS 17 from everything above.
@MainActor
private final class AnvilIslandPresenter {

    struct State {
        var kind: String
        var title = ""
        var detail = ""
        var target = ""
        var since: Date?
    }

    private(set) var isShowing = false
    /// Updates are async and have to land in the order they were made.
    private var queue: Task<Void, Never>?

    func start(_ state: State) {
        guard #available(iOS 17.0, *), !isShowing,
              ActivityAuthorizationInfo().areActivitiesEnabled
        else { return }
        do {
            _ = try Activity.request(
                attributes: AnvilActivity(), content: content(state), pushType: nil)
            isShowing = true
        } catch {
            NSLog("Anvil: no Live Activity: \(error)")
        }
    }

    func update(_ state: State, alert: Bool) {
        guard #available(iOS 17.0, *), isShowing else { return }
        let content = content(state)
        // Shown on a paired watch. Says who, not what.
        let body: LocalizedStringResource = state.kind == "message" ? "New message" : "Incoming call"
        let configuration = alert
            ? AlertConfiguration(title: "\(state.title)", body: body, sound: .default)
            : nil
        enqueue {
            for activity in Activity<AnvilActivity>.activities where activity.activityState == .active {
                await activity.update(content, alertConfiguration: configuration)
            }
        }
    }

    func end() {
        guard #available(iOS 17.0, *) else { return }
        isShowing = false
        let ending = Activity<AnvilActivity>.activities
        enqueue {
            for activity in ending { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// Blocks until it is gone. The app is about to stop running, and anything
    /// still queued would never happen.
    func endBeforeExit() {
        guard #available(iOS 17.0, *) else { return }
        isShowing = false
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            for activity in Activity<AnvilActivity>.activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
    }

    private func enqueue(_ work: @escaping () async -> Void) {
        queue = Task { [queue] in
            await queue?.value
            await work()
        }
    }

    @available(iOS 17.0, *)
    private func content(_ state: State) -> ActivityContent<AnvilActivity.ContentState> {
        ActivityContent(
            state: .init(
                kind: .init(rawValue: state.kind) ?? .standby,
                title: state.title,
                detail: state.detail,
                target: state.target,
                since: state.since
            ),
            staleDate: nil
        )
    }
}
