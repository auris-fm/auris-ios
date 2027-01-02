import Combine
import Foundation
import PocketCastsUtils
import UIKit

/// Help & feedback asks voice control to release the microphone while it is on screen
/// (voice-control-core.md `NotYieldingMic`): the gate's conflicts rule sees the open request
/// and stops listening, so the keyboard's dictation can use the mic. The screen closes the
/// request on leaving (or on the app going to the background) and listening returns.
final class MicYieldRequest {
    static let shared = MicYieldRequest()

    /// The feedback form (or whichever screen needs the mic) sets this while it is visible.
    @Published var open = false

    /// The driver that most recently opened the request. A stale driver releasing after a
    /// newer one opened it must not close the newer driver's request.
    var owner: ObjectIdentifier?
}

/// Drives the mic yield request from the feedback form's visibility and the app's active
/// state: the mic is released while the form is on screen AND the app is active —
/// backgrounding ends the request, and returning with the form still up asks again.
@MainActor
final class MicYieldDriver {
    private let micYield: MicYieldRequest
    private var visible = false
    private var active = true
    private var cancellables: [AnyCancellable] = []

    /// The app's active state, injected so tests drive it directly; the default is the real
    /// UIApplication lifecycle. `formVisibilityChanged` is driven by the form's appear and
    /// disappear.
    init(micYield: MicYieldRequest = .shared,
         appActive: AnyPublisher<Bool, Never> = Publishers.Merge(
             NotificationCenter.default
                 .publisher(for: UIApplication.didBecomeActiveNotification)
                 .map { _ in true },
             NotificationCenter.default
                 .publisher(for: UIApplication.didEnterBackgroundNotification)
                 .map { _ in false }
         )
         .receive(on: DispatchQueue.main)
         .eraseToAnyPublisher()) {
        self.micYield = micYield
        appActive.sink { [weak self] active in
            self?.active = active
            self?.resolve()
        }
        .store(in: &cancellables)
    }

    /// The form appeared (true) or left the screen (false).
    func formVisibilityChanged(_ visible: Bool) {
        self.visible = visible
        resolve()
    }

    deinit {
        // Safety reset: if the hosting controller is torn down without `onDisappear`
        // (SwiftUI drops it on some hosting teardown paths), the request would latch open
        // and wake-word listening would stay dead with no log line. Only clear what this
        // driver opened: a stale driver deallocating after a newly opened form set
        // `open = true` must not close that form's request. The driver is a @State of a
        // SwiftUI view, so deinit runs on the main actor.
        MainActor.assumeIsolated {
            guard visible && active, micYield.owner == ObjectIdentifier(self) else { return }
            micYield.open = false
            micYield.owner = nil
            FileLog.shared.addMessage("[VoicePipeline] MicYield: teardown reset")
        }
    }

    private func resolve() {
        if visible && active {
            micYield.owner = ObjectIdentifier(self)
            micYield.open = true
        } else if micYield.owner == ObjectIdentifier(self) {
            micYield.owner = nil
            micYield.open = false
        }
    }
}
