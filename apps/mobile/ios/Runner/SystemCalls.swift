import AVFoundation
import CallKit

/// Hands incoming calls to iOS, which then rings them like any phone call: the
/// user's own ringtone and haptics, on the lock screen, in the Dynamic Island,
/// respecting Focus and the silent switch. An app has no other way to use the
/// device's ringtone.
///
/// In return iOS decides when the app may use the microphone, so `AudioAdapter`
/// waits for it during these calls.
@MainActor
final class SystemCalls: NSObject {

    enum Outcome {
        case ringing
        /// Focus or a block list kept it quiet. That was the user's choice, so
        /// nothing else should ring either.
        case silenced
        /// CallKit is missing here. The app has to ring by itself.
        case unavailable
    }

    var onAnswer: (() -> Void)?
    var onEnd: (() -> Void)?
    var onMute: ((Bool) -> Void)?

    private let controller = CXCallController()
    private let provider: CXProvider
    private var call: UUID?
    private var isAnswered = false
    private var muted = false

    var isActive: Bool { call != nil }

    override init() {
        let configuration: CXProviderConfiguration
        if #available(iOS 14.0, *) {
            configuration = CXProviderConfiguration()
        } else {
            configuration = CXProviderConfiguration(localizedName: "Anvil")
        }
        configuration.supportsVideo = false
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.generic]
        // Who you meet offline stays out of the phone's call history, which
        // can sync to the user's other devices.
        configuration.includesCallsInRecents = false
        provider = CXProvider(configuration: configuration)
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    func ring(from name: String, then: @escaping @MainActor (Outcome) -> Void) {
        #if targetEnvironment(simulator)
        // Simulators have no Phone app to show the call. iOS takes it anyway,
        // then hangs up on the caller a moment later.
        return then(.unavailable)
        #else
        let id = UUID()
        call = id
        isAnswered = false
        muted = false
        AudioAdapter.waitForSystem()

        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: name)
        update.localizedCallerName = name
        update.hasVideo = false
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        provider.reportNewIncomingCall(with: id, update: update) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let error else { return then(.ringing) }
                NSLog("Anvil: CallKit did not take the call: \(error)")
                if self.call == id { self.call = nil }
                AudioAdapter.stopWaitingForSystem()
                let code = (error as? CXErrorCodeIncomingCallError)?.code
                let quiet = code == .filteredByDoNotDisturb || code == .filteredByBlockList
                then(quiet ? .silenced : .unavailable)
            }
        }
        #endif
    }

    /// Answered from the app's own screen: tell iOS, so it stops ringing and
    /// turns the audio on.
    func answered() {
        guard let call, !isAnswered else { return }
        isAnswered = true
        request(CXAnswerCallAction(call: call)) { AudioAdapter.stopWaitingForSystem() }
    }

    func mute(_ muted: Bool) {
        guard let call, isAnswered, self.muted != muted else { return }
        self.muted = muted
        request(CXSetMutedCallAction(call: call, muted: muted)) {}
    }

    /// Over, whoever ended it.
    func ended() {
        guard let call else { return }
        self.call = nil
        provider.reportCall(with: call, endedAt: nil, reason: isAnswered ? .remoteEnded : .unanswered)
        // An answered call hands audio back through `didDeactivate` instead.
        if !isAnswered { AudioAdapter.stopWaitingForSystem() }
    }

    private func request(_ action: CXAction, onFailure: @escaping () -> Void) {
        controller.request(CXTransaction(action: action)) { error in
            guard let error else { return }
            NSLog("Anvil: CallKit refused \(type(of: action)): \(error)")
            onFailure()
        }
    }
}

extension SystemCalls: CXProviderDelegate {

    nonisolated func providerDidReset(_ provider: CXProvider) {
        MainActor.assumeIsolated {
            guard call != nil else { return }
            call = nil
            AudioAdapter.stopWaitingForSystem()
            onEnd?()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        MainActor.assumeIsolated {
            isAnswered = true
            onAnswer?()
        }
        action.fulfill()
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        MainActor.assumeIsolated {
            call = nil
            if !isAnswered { AudioAdapter.stopWaitingForSystem() }
            onEnd?()
        }
        action.fulfill()
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        MainActor.assumeIsolated {
            muted = action.isMuted
            onMute?(action.isMuted)
        }
        action.fulfill()
    }

    nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        AudioAdapter.systemDidActivate()
    }

    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        AudioAdapter.stopWaitingForSystem()
    }
}
