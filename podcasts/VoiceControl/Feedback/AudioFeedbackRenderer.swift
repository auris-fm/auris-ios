import Foundation

/// Main-actor isolated so that `cancel` completes before `render` creates the
/// replacement task. A queued cancel landing after its replacement has started
/// would stop the very utterance it was meant to precede.
@MainActor
class AudioFeedbackRenderer {
    private let earconPlayer: EarconPlayer
    private let ttsEngine: TtsEngineProtocol
    private let ducker: any AudioSessionDucking
    private var renderTask: Task<Void, Never>?

    init(earconPlayer: EarconPlayer, ttsEngine: TtsEngineProtocol, ducker: any AudioSessionDucking = AudioSessionDucker()) {
        self.earconPlayer = earconPlayer
        self.ttsEngine = ttsEngine
        self.ducker = ducker
    }

    /// Cancels whatever is being rendered or about to be: no spoken line may start after this
    /// returns, and an in-progress line is stopped. Used when a read-back is interrupted (the
    /// pending confirmation it read back ends with it — voice-intents.md > Multi-turn and
    /// Confirmation).
    func cancel() {
        renderTask?.cancel()
        renderTask = nil
        ttsEngine.cancel()
    }

    /// Called when a response's output was INTERRUPTED before it finished playing: superseded by a
    /// newer response, cancelled by a session end, or the renderer released mid-flight. A spoken
    /// reply the listener never heard to the end is a fact its owner may need — the feedback
    /// read-back's interruption cancels the pending confirmation it belongs to (voice-intents.md >
    /// feedback). Reported at most once per render, on the main actor.
    var onResponseInterrupted: ((VoiceResponse) -> Void)?

    func render(_ response: VoiceResponse) {
        // Cancel any in-progress render before starting a new one
        renderTask?.cancel()
        ttsEngine.cancel()

        renderTask = Task {
            await perform(response)
            // The render was cancelled — superseded, `cancel()` or `release()` — before its line
            // finished playing: the listener did not hear it to the end.
            if Task.isCancelled {
                onResponseInterrupted?(response)
            }
        }
    }

    private func perform(_ response: VoiceResponse) async {
        switch response {
        case .silent:
            break
        case .earcon(let id):
            guard earconPlayer.hasEarcon(id) else { break }
            ducker.duck()
            earconPlayer.play(id)
            // Earcon playback is synchronous and short; unduck after a brief delay
            try? await Task.sleep(nanoseconds: 200_000_000) // 0.2s
            ducker.unduck()
        case .spoken(let line):
            guard !Task.isCancelled else { return }
            ducker.duck()
            await ttsEngine.speak(text: line.text, language: line.language)
            ducker.unduck()
        case .combined(let earcon, let spoken):
            guard !Task.isCancelled else { return }
            ducker.duck()
            earconPlayer.play(earcon)
            await ttsEngine.speak(text: spoken.text, language: spoken.language)
            ducker.unduck()
        }
    }

    /// Observer for the earcon request, so a control can assert the presentation the user would
    /// hear without the production renderer retaining a history.
    ///
    /// Deliberately not a stored array: nothing in production needs the history, and an unbounded
    /// one would grow for the life of the process purely to satisfy tests.
    var earconObserverForTesting: ((EarconId) -> Void)?

    /// A CUE IS NOT A RESPONSE: the wake word heard and listening started are short cues that
    /// sound while the microphone is open, and they neither supersede a spoken line nor report
    /// one interrupted. A wake word spoken over the feedback read-back is the listener STARTING
    /// THEIR REPLY — "Auris, yes" answers the confirmation — so the cue plays over the read-back
    /// and the read-back keeps playing until that reply is answered. Plays straight on the
    /// earcon player, as Android's `submitEarcon` does.
    func playEarcon(_ id: EarconId) {
        earconObserverForTesting?(id)
        guard earconPlayer.hasEarcon(id) else { return }
        earconPlayer.play(id)
    }

    func release() {
        renderTask?.cancel()
        ttsEngine.cancel()
        ttsEngine.releaseEngine()
        earconPlayer.release()
    }
}
