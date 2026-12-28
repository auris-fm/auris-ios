import Combine
import Foundation

/// What step 3 reads "capture is actually running" from: a voice service's listening state.
protocol CaptureRunningReporting: AnyObject {
    var captureRunning: AnyPublisher<Bool, Never> { get }
}

extension VoiceControlService: CaptureRunningReporting {
    var captureRunning: AnyPublisher<Bool, Never> { $isListening.eraseToAnyPublisher() }
}

/// Feeds step 3's miss clock whether capture is actually running.
///
/// The voice service is a weak shared reference and can be built after the step is up: AppDelegate
/// assigns `VoiceControlService.shared` at launch, or later when it builds one after a voice
/// language was chosen, and posts `.voiceControlServiceDidAppear` right after. So this follows the
/// service as it appears instead of reading `VoiceControlService.shared` once: it subscribes to
/// the current service's listening state, and to the new one on that event.
@MainActor
final class SetupWakeWordListening {
    /// The voice service right now, nil until one is built.
    private let service: () -> CaptureRunningReporting?
    /// Fires right after a voice service is assigned to `VoiceControlService.shared`.
    private let serviceAppears: AnyPublisher<Void, Never>
    private var appearance: AnyCancellable?
    private var currentService: AnyCancellable?

    init(service: @escaping () -> CaptureRunningReporting? = { VoiceControlService.shared },
         serviceAppears: AnyPublisher<Void, Never> = NotificationCenter.default
             .publisher(for: .voiceControlServiceDidAppear)
             .map { _ in () }
             .eraseToAnyPublisher()) {
        self.service = service
        self.serviceAppears = serviceAppears
    }

    /// Starts reporting whether capture is actually running: the current service's state now,
    /// and the new service's state when one appears after the step is up.
    func start(onRunning: @escaping (Bool) -> Void) {
        subscribe(to: service(), onRunning: onRunning)
        appearance = serviceAppears
            .sink { [weak self] in
                guard let self else { return }
                self.subscribe(to: self.service(), onRunning: onRunning)
            }
    }

    /// A service that is not there yet reports nothing: the miss clock does not run until capture
    /// really is running.
    private func subscribe(to service: CaptureRunningReporting?, onRunning: @escaping (Bool) -> Void) {
        currentService = service?.captureRunning
            .sink { running in onRunning(running) }
    }
}
