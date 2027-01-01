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

    func render(_ response: VoiceResponse) {
        // Cancel any in-progress render before starting a new one
        renderTask?.cancel()
        ttsEngine.cancel()

        renderTask = Task {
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
    }

    /// Observer for the earcon request, so a control can assert the presentation the user would
    /// hear without the production renderer retaining a history.
    ///
    /// Deliberately not a stored array: nothing in production needs the history, and an unbounded
    /// one would grow for the life of the process purely to satisfy tests.
    var earconObserverForTesting: ((EarconId) -> Void)?

    func playEarcon(_ id: EarconId) {
        earconObserverForTesting?(id)
        render(.earcon(id))
    }

    func release() {
        renderTask?.cancel()
        ttsEngine.cancel()
        ttsEngine.releaseEngine()
        earconPlayer.release()
    }
}
