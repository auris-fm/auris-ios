import Combine
import Foundation

/// Help & feedback asks voice control to release the microphone while it is on screen
/// (voice-control-core.md `NotYieldingMic`): the gate's conflicts rule sees the open request
/// and stops listening, so the keyboard's dictation can use the mic. The screen closes the
/// request on leaving (or on the app going to the background) and listening returns.
final class MicYieldRequest {
    static let shared = MicYieldRequest()

    /// The feedback form (or whichever screen needs the mic) sets this while it is visible.
    @Published var open = false
}

/// Drives the mic yield request from the feedback form's visibility and the scene phase:
/// the mic is released while the form is on screen AND the app is active — backgrounding
/// ends the request, and returning with the form still up asks again.
@MainActor
final class MicYieldDriver {
    private let micYield: MicYieldRequest
    private var visible = false
    private var active = true

    init(micYield: MicYieldRequest = .shared) {
        self.micYield = micYield
    }

    /// The form appeared (true) or left the screen (false).
    func formVisibilityChanged(_ visible: Bool) {
        self.visible = visible
        resolve()
    }

    /// The scene became active (true) or went to the background (false).
    func sceneActiveChanged(_ active: Bool) {
        self.active = active
        resolve()
    }

    private func resolve() {
        micYield.open = visible && active
    }
}
