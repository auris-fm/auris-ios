import Combine

/// Help & feedback asks voice control to release the microphone while it is on screen
/// (voice-control-core.md `NotYieldingMic`): the gate's conflicts rule sees the open request
/// and stops listening, so the keyboard's dictation can use the mic. The screen closes the
/// request on leaving (or on the app going to the background) and listening returns.
final class MicYieldRequest {
    static let shared = MicYieldRequest()

    /// The help screen (or whichever screen needs the mic) sets this while it is visible.
    @Published var open = false
}
