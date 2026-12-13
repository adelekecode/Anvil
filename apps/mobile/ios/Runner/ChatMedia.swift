import AVFoundation
import Flutter
import QuickLook
import UIKit

/// Records and plays voice notes, and opens files people send.
///
/// Separate from `AudioAdapter`, which carries live calls. Both want the audio
/// session, so the Dart side never uses this during a call or in a room.
final class ChatMedia: NSObject {

    private var channel: FlutterMethodChannel?
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var playingPath: String?
    private var timer: Timer?
    private var preview: PreviewItem?

    func connect(_ messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(name: "dev.anvil/media", binaryMessenger: messenger)
        self.channel = channel
        channel.setMethodCallHandler { [weak self] call, result in
            self?.handle(call, result)
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(interrupted),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
    }

    private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        let arguments = call.arguments as? [String: Any] ?? [:]
        let path = arguments["path"] as? String ?? ""
        switch call.method {
        case "startRecording": startRecording(result)
        case "stopRecording": result(stopRecording())
        case "play":
            play(path, from: arguments["positionMs"] as? Int ?? 0, result)
        case "pause":
            pause()
            result(nil)
        case "open": open(path, name: arguments["name"] as? String ?? "", result)
        default: result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - Recording

    private func startRecording(_ result: @escaping FlutterResult) {
        // The newer API only exists from iOS 17, and this still works there.
        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .granted: break
        case .undetermined:
            // Whoever was holding the button let go to answer, so do not start.
            session.requestRecordPermission { granted in
                DispatchQueue.main.async { result(granted ? "asked" : "denied") }
            }
            return
        default:
            result("denied")
            return
        }
        pause()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-\(UUID().uuidString).m4a")
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [
                .allowBluetoothHFP, .defaultToSpeaker,
            ])
            try session.setActive(true)
            let recorder = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 48_000,
            ])
            recorder.isMeteringEnabled = true
            guard recorder.record() else { throw CocoaError(.fileWriteUnknown) }
            self.recorder = recorder
        } catch {
            NSLog("Anvil: could not record a voice note: \(error)")
            releaseSession()
            result("failed")
            return
        }
        every(0.1) { [weak self] in
            guard let recorder = self?.recorder else { return }
            recorder.updateMeters()
            self?.channel?.invokeMethod(
                "level", arguments: Double(recorder.averagePower(forChannel: 0))
            )
        }
        result("recording")
    }

    private func stopRecording() -> [String: Any]? {
        guard let recorder else { return nil }
        self.recorder = nil
        let duration = recorder.currentTime
        recorder.stop()
        stopTimer()
        releaseSession()
        return ["path": recorder.url.path, "durationMs": Int(duration * 1_000)]
    }

    // MARK: - Playback

    private func play(_ path: String, from positionMs: Int, _ result: FlutterResult) {
        do {
            if playingPath != path || player == nil {
                player = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
                player?.delegate = self
                playingPath = path
            }
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
        } catch {
            NSLog("Anvil: could not play a voice note: \(error)")
            player = nil
            result(false)
            return
        }
        player?.currentTime = Double(positionMs) / 1_000
        player?.play()
        every(0.05) { [weak self] in self?.reportPosition() }
        result(true)
    }

    private func pause() {
        guard let player, player.isPlaying else { return }
        player.pause()
        stopTimer()
        releaseSession()
    }

    private func reportPosition() {
        guard let player, player.isPlaying else { return }
        channel?.invokeMethod("position", arguments: Int(player.currentTime * 1_000))
    }

    /// A phone call, Siri or an alarm has taken the audio.
    @objc private func interrupted(_ notification: Notification) {
        guard let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              type == AVAudioSession.InterruptionType.began.rawValue
        else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.recorder != nil || self.timer != nil else { return }
            self.channel?.invokeMethod("interrupted", arguments: nil)
        }
    }

    private func every(_ interval: TimeInterval, _ action: @escaping () -> Void) {
        stopTimer()
        let timer = Timer(timeInterval: interval, repeats: true) { _ in action() }
        // Common, so the waveform keeps moving while the user scrolls.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    /// Lets music that was playing carry on.
    private func releaseSession() {
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Opening files

    private func open(_ path: String, name: String, _ result: FlutterResult) {
        let item = PreviewItem(url: URL(fileURLWithPath: path), name: name)
        let root = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.rootViewController
        guard let root, FileManager.default.fileExists(atPath: path) else {
            result(false)
            return
        }
        preview = item
        let controller = QLPreviewController()
        controller.dataSource = self
        root.present(controller, animated: true)
        result(true)
    }
}

extension ChatMedia: AVAudioPlayerDelegate {
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        stopTimer()
        releaseSession()
        channel?.invokeMethod("finished", arguments: nil)
    }
}

extension ChatMedia: QLPreviewControllerDataSource {
    func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
        preview == nil ? 0 : 1
    }

    func previewController(
        _ controller: QLPreviewController, previewItemAt index: Int
    ) -> QLPreviewItem {
        preview ?? PreviewItem(url: URL(fileURLWithPath: "/"), name: "")
    }
}

/// Received files are stored under an id, so the title has to be given.
private final class PreviewItem: NSObject, QLPreviewItem {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(url: URL, name: String) {
        previewItemURL = url
        previewItemTitle = name
    }
}
