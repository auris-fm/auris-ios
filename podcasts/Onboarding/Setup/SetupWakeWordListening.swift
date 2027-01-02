import Combine
import Foundation

/// What step 3 reads "capture is actually running" from: a voice service's listening state.
protocol CaptureRunningReporting: AnyObject {
    var captureRunning: AnyPublisher<Bool, Never> { get }
}

/// What step 3 reads the microphone's live input level from (an RMS number, never audio).
protocol CaptureLevelReporting: AnyObject {
    var inputLevel: AnyPublisher<Float, Never> { get }
}

extension VoiceControlService: CaptureRunningReporting {
    var captureRunning: AnyPublisher<Bool, Never> { $isListening.eraseToAnyPublisher() }
}

extension VoiceControlService: CaptureLevelReporting {}

/// Feeds step 3's miss clock whether capture is actually running, and the wave the
/// microphone's real input level smoothed with fast attack and slow decay (0 when capture is
/// not running).
///
/// The voice service is a weak shared reference and can be built after the step is up: AppDelegate
/// assigns `VoiceControlService.shared` at launch, or later when it builds one after a voice
/// language was chosen, and posts `.voiceControlServiceDidAppear` right after. So this follows the
/// service as it appears instead of reading `VoiceControlService.shared` once: it subscribes to
/// the current service's state, and to the new one on that event.
@MainActor
final class SetupWakeWordListening {
    /// The voice service right now, nil until one is built.
    private let service: () -> (CaptureRunningReporting & CaptureLevelReporting)?
    /// Fires right after a voice service is assigned to `VoiceControlService.shared`.
    private let serviceAppears: AnyPublisher<Void, Never>
    private var appearance: AnyCancellable?
    private var runningSubscription: AnyCancellable?
    private var levelSubscription: AnyCancellable?
    private var runningCallback: ((Bool) -> Void)?
    private var levelCallback: ((Double) -> Void)?
    /// The last running value this subscription saw, so a stopped transition can be told from the
    /// initial one.
    private var lastRunning = false
    /// The smoothed level so far: each frame eases from this, so the wave falls slowly rather
    /// than jumping between raw frames.
    private var smoothedLevel = 0.0

    init(service: @escaping () -> (CaptureRunningReporting & CaptureLevelReporting)? = { VoiceControlService.shared },
         serviceAppears: AnyPublisher<Void, Never> = NotificationCenter.default
             .publisher(for: .voiceControlServiceDidAppear)
             .map { _ in () }
             .eraseToAnyPublisher()) {
        self.service = service
        self.serviceAppears = serviceAppears
    }

    /// Starts reporting whether capture is actually running, and the microphone's input level
    /// smoothed with fast attack and slow decay (0 whenever capture is not running): the current
    /// service now, the new service's state when one appears after the step is up.
    func start(onRunning: ((Bool) -> Void)? = nil, onLevel: ((Double) -> Void)? = nil) {
        runningCallback = onRunning
        levelCallback = onLevel
        subscribe(to: service())
        appearance = serviceAppears
            .sink { [weak self] in
                guard let self else { return }
                self.subscribe(to: self.service())
            }
    }

    /// A service that is not there yet reports nothing: the miss clock does not run until capture
    /// really is running, and the level stays where silence leaves it (0 unless capture runs).
    private func subscribe(to service: (CaptureRunningReporting & CaptureLevelReporting)?) {
        lastRunning = false
        smoothedLevel = 0
        // A fresh service starts from silence: the view's wave must not keep the previous
        // service's last amplitude if this one never starts capture.
        levelCallback?(0)
        runningSubscription = service?.captureRunning
            .sink { [weak self] running in
                guard let self else { return }
                self.runningCallback?(running)
                // Capture stopped: the wave falls back to its quiet floor immediately, whatever
                // the last frame said.
                if !running, self.lastRunning {
                    self.smoothedLevel = 0
                    self.levelCallback?(0)
                }
                self.lastRunning = running
            }
        // The level eases from the running state the running subscription above tracks.
        levelSubscription = service?.inputLevel
            .sink { [weak self] rms in
                guard let self else { return }
                self.smoothedLevel = MicLevelSmoother.nextLevel(
                    previous: self.smoothedLevel,
                    rms: rms,
                    capturing: self.lastRunning
                )
                self.levelCallback?(self.smoothedLevel)
            }
    }
}
