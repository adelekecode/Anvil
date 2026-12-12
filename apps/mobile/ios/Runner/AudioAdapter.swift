import AVFoundation

/// Microphone capture and speaker playback on iOS.
///
/// ## Session configuration
///
/// ```swift
/// try session.setCategory(
///     .playAndRecord,
///     mode: .voiceChat,              // enables echo cancellation
///     options: [.allowBluetooth, .defaultToSpeaker]
/// )
/// try session.setPreferredSampleRate(48_000)
/// try session.setPreferredIOBufferDuration(0.02)   // 20ms
/// ```
///
/// `.voiceChat` mode is what turns on the platform's echo canceller. Anvil rooms
/// are frequently speakerphone rooms — the participants are in the same physical
/// space — so without it the first thing anyone hears is feedback.
///
/// ## Interruptions are not edge cases
///
/// A phone call, a timer, Siri, or another app taking the session will all
/// interrupt audio mid-room. `AVAudioSession.interruptionNotification` must be
/// observed and forwarded as `AudioInterrupted`, and capture restarted on
/// `.ended` with the `.shouldResume` option. An app that does not handle this
/// goes permanently silent after the first interruption, and the user has no way
/// to tell why.
///
/// ## Background audio
///
/// The `audio` background mode in Info.plist keeps the session alive when the
/// app is backgrounded. It does *not* keep Wi-Fi Aware discovery running, which
/// is a separate and much more restricted question.
///
/// ## Not Anvil's transport
///
/// `.allowBluetooth` here is about the user's headset (§87). It has nothing to
/// do with which radio carries the room.
///
/// PHASE1.
final class AudioAdapter {

    private let emit: (PlatformEvent) -> Void
    /// Owns everything below. The core calls in from its engine thread and must
    /// not wait there: opening the microphone can take seconds.
    private let queue = AudioAdapter.queue
    private static let queue = DispatchQueue(label: "dev.anvil.audio")

    /// During a CallKit call iOS turns the session on and off, not us. Doing it
    /// ourselves fails from the lock screen and leaves the call silent.
    private enum SystemHold { case none, waiting, active }
    private static var systemHold = SystemHold.none
    private static weak var current: AudioAdapter?

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var sessionActive = false
    private var capture: CaptureFramer?
    private var playbackFormat: AVAudioFormat?
    private var configurationObserver: NSObjectProtocol?

    init(emit: @escaping (PlatformEvent) -> Void) {
        self.emit = emit
        engine.attach(player)
        Self.queue.async { [weak self] in Self.current = self }
        // Plugging in headphones, or anything else that changes the hardware
        // format, stops the engine. Without this the call goes silent for good.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.queue.async {
                guard let self, self.capture != nil || self.playbackFormat != nil,
                      !self.engine.isRunning
                else { return }
                self.restartEngine()
            }
        }
    }

    deinit {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
    }

    static func hasMicrophonePermission() -> Bool {
        if #available(iOS 17.0, *) {
            return AVAudioApplication.shared.recordPermission == .granted
        }
        return AVAudioSession.sharedInstance().recordPermission == .granted
    }

    func startCapture(sampleRateHz: Int, channels: Int, frameMillis: Int) {
        queue.async { [self] in
            guard capture == nil else { return }
            capture = CaptureFramer(
                sampleRate: sampleRateHz,
                channels: channels,
                frameSamples: sampleRateHz * frameMillis / 1_000,
                emit: emit
            )
            restartEngine()
        }
    }

    func stopCapture() {
        queue.async { [self] in
            guard capture != nil else { return }
            engine.inputNode.removeTap(onBus: 0)
            capture = nil
            stopEngineIfUnused()
        }
    }

    func startPlayback(sampleRateHz: Int, channels: Int) {
        queue.async { [self] in
            guard playbackFormat == nil else { return }
            playbackFormat = AVAudioFormat(
                standardFormatWithSampleRate: Double(sampleRateHz),
                channels: AVAudioChannelCount(channels)
            )
            restartEngine()
        }
    }

    func stopPlayback() {
        queue.async { [self] in
            guard playbackFormat != nil else { return }
            player.stop()
            playbackFormat = nil
            stopEngineIfUnused()
        }
    }

    func play(_ samples: [Int16]) {
        queue.async { [self] in
            // Scheduling on a stopped engine only builds up a backlog that
            // would then play late.
            guard engine.isRunning,
                  let format = playbackFormat,
                  let buffer = AVAudioPCMBuffer(
                    pcmFormat: format,
                    frameCapacity: AVAudioFrameCount(samples.count / Int(format.channelCount))
                  ),
                  let target = buffer.floatChannelData
            else { return }
            let channels = Int(format.channelCount)
            buffer.frameLength = buffer.frameCapacity
            for channel in 0..<channels {
                for frame in 0..<Int(buffer.frameLength) {
                    target[channel][frame] =
                        Float(samples[frame * channels + channel]) / Float(Int16.max)
                }
            }
            player.scheduleBuffer(buffer)
        }
    }

    // --- CallKit ------------------------------------------------------------

    /// A CallKit call is ringing. Audio asked for from here on starts once iOS
    /// says so. A room that is already running carries on.
    static func waitForSystem() {
        queue.async { systemHold = .waiting }
    }

    static func systemDidActivate() {
        queue.async {
            systemHold = .active
            current?.sessionActive = false
            current?.restartIfWanted()
        }
    }

    /// The call is over, or iOS never took it. Anything still wanting audio,
    /// such as a room, goes back to running its own session.
    static func stopWaitingForSystem() {
        queue.async {
            guard systemHold != .none else { return }
            systemHold = .none
            current?.sessionActive = false
            current?.restartIfWanted()
        }
    }

    private func restartIfWanted() {
        guard capture != nil || playbackFormat != nil else { return }
        restartEngine()
    }

    // --- engine, always on `queue` ------------------------------------------

    /// Bring the engine up with whatever is currently wanted from it.
    ///
    /// The order is the point. The session has to allow recording before the
    /// engine runs at all: changing its category under a running engine stops
    /// the engine and leaves the microphone with no valid format for a moment,
    /// and installing a tap then aborts the whole app.
    private func restartEngine() {
        engine.stop()
        guard activateSession() else { return }

        if let capture {
            let input = engine.inputNode
            input.removeTap(onBus: 0)
            let format = input.outputFormat(forBus: 0)
            if format.sampleRate > 0, format.channelCount > 0 {
                input.installTap(
                    onBus: 0,
                    bufferSize: AVAudioFrameCount(format.sampleRate * 0.02),
                    format: format
                ) { buffer, _ in capture.accept(buffer) }
            } else {
                // Hearing the call is better than closing the app.
                NSLog("Anvil: no usable microphone, continuing without it")
            }
        }
        if let playbackFormat {
            engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            NSLog("Anvil: AVAudioEngine failed to start: \(error)")
            return
        }
        if playbackFormat != nil { player.play() }
    }

    private func activateSession() -> Bool {
        guard !sessionActive else { return true }
        guard Self.systemHold != .waiting else { return false }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .voiceChat,
                options: [.allowBluetoothHFP, .defaultToSpeaker]
            )
            try session.setPreferredSampleRate(48_000)
            try session.setPreferredIOBufferDuration(0.02)
            if Self.systemHold == .none { try session.setActive(true) }
            sessionActive = true
        } catch {
            NSLog("Anvil: audio session setup failed: \(error)")
        }
        return sessionActive
    }

    /// Let go of the microphone once nothing needs it. A running engine keeps
    /// it open, and iOS keeps showing the user that it is.
    private func stopEngineIfUnused() {
        guard capture == nil, playbackFormat == nil else { return }
        engine.stop()
        sessionActive = false
        guard Self.systemHold == .none else { return }
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Turns whatever the microphone delivers into the frames the core expects.
///
/// The hardware picks its own rate (44.1 kHz on some devices, 16 kHz on many
/// Bluetooth headsets), so it is converted rather than assumed. Used only from
/// the tap, which calls back on one thread at a time.
private final class CaptureFramer {

    private let channels: Int
    private let frameSamples: Int
    private let target: AVAudioFormat?
    private let emit: (PlatformEvent) -> Void
    private var converter: AVAudioConverter?
    private var samples: [Int16] = []
    private var timestamp: UInt64 = 0

    init(
        sampleRate: Int,
        channels: Int,
        frameSamples: Int,
        emit: @escaping (PlatformEvent) -> Void
    ) {
        self.channels = channels
        self.frameSamples = frameSamples
        self.emit = emit
        target = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false
        )
    }

    func accept(_ buffer: AVAudioPCMBuffer) {
        guard let target else { return }
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
            converter?.channelMap = [0]
        }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let converter,
              let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)
        else { return }

        var supplied = false
        converter.convert(to: converted, error: nil) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard let data = converted.int16ChannelData else { return }
        samples.append(contentsOf: UnsafeBufferPointer(
            start: data[0],
            count: Int(converted.frameLength)
        ))

        while samples.count >= frameSamples {
            emit(
                .audioCaptured(
                    samples: Array(samples.prefix(frameSamples)),
                    sampleRate: Int(target.sampleRate),
                    channels: channels,
                    timestamp: timestamp
                )
            )
            samples.removeFirst(frameSamples)
            timestamp = (timestamp + UInt64(frameSamples)) & 0xFFFF_FFFF
        }
    }
}
