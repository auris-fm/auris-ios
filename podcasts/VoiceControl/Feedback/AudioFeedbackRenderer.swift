import Foundation

/// Main-actor isolated so that a cancellation completes before `render` creates the
/// replacement task. A queued cancel landing after its replacement has started
/// would stop the very utterance it was meant to precede.
@MainActor
class AudioFeedbackRenderer {
    private let earconPlayer: EarconPlayer
    private let ttsEngine: TtsEngineProtocol
    private let ducker: any AudioSessionDucking
    private var renderTask: Task<Void, Never>?
    /// A rendered response is still playing (its task has not finished). A cue asks this so it
    /// ducks only when nothing is being rendered.
    private var renderInFlight = false

    init(earconPlayer: EarconPlayer, ttsEngine: TtsEngineProtocol, ducker: any AudioSessionDucking = AudioSessionDucker()) {
        self.earconPlayer = earconPlayer
        self.ttsEngine = ttsEngine
        self.ducker = ducker
    }

    /// Called when a response's output was INTERRUPTED before it finished playing: superseded by a
    /// newer response, the renderer released mid-flight, or the engine did not speak the line to
    /// its end (cancelled, displaced, cancelled by the synthesizer, or given up on after a silent
    /// synthesizer). A spoken reply the listener never heard to the end is a fact its owner may
    /// need — the feedback read-back's interruption cancels the pending confirmation it names
    /// (voice-intents.md > feedback). Reported at most once per render, on the main actor.
    var onResponseInterrupted: ((VoiceResponse) -> Void)?

    func render(_ response: VoiceResponse) {
        // Cancel any in-progress render before starting a new one
        renderTask?.cancel()
        ttsEngine.cancel()
        renderInFlight = true

        renderTask = Task {
            let lineFinished = await perform(response)
            // The render was cancelled — superseded or released — before its line finished
            // playing, or the engine did not speak the line to its end: the listener did not
            // hear it to the end.
            if !lineFinished || Task.isCancelled {
                onResponseInterrupted?(response)
            }
            // A finished render IS the current one until superseded: nothing is playing any more.
            // A superseded task leaves the flag to the response that displaced it.
            if !Task.isCancelled {
                renderInFlight = false
            }
        }
    }

    /// Performs a response and answers whether its output finished: an earcon-only response or
    /// a silent one finishes trivially; a spoken line finishes only when the engine spoke it to
    /// its end (`speak` returns true).
    private func perform(_ response: VoiceResponse) async -> Bool {
        switch response {
        case .silent:
            return true
        case .earcon(let id):
            guard earconPlayer.hasEarcon(id) else { return true }
            ducker.duck()
            earconPlayer.play(id)
            // Earcon playback is synchronous and short; unduck after a brief delay
            try? await Task.sleep(nanoseconds: 200_000_000) // 0.2s
            ducker.unduck()
            return true
        case .spoken(let line):
            guard !Task.isCancelled else { return false }
            ducker.duck()
            let finished = await ttsEngine.speak(text: line.text, language: line.language)
            ducker.unduck()
            return finished
        case .combined(let earcon, let spoken):
            guard !Task.isCancelled else { return false }
            ducker.duck()
            earconPlayer.play(earcon)
            let finished = await ttsEngine.speak(text: spoken.text, language: spoken.language)
            ducker.unduck()
            return finished
        }
    }

    /// Observer for the earcon request, so a control can assert the presentation the user would
    /// hear without the production renderer retaining a history.
    ///
    /// Deliberately not a stored array: nothing in production needs the history, and an unbounded
    /// one would grow for the life of the process purely to satisfy tests.
    var earconObserverForTesting: ((EarconId) -> Void)?

    /// Plays an earcon outside a response. The `.error` earcon is a RESPONSE-side cue — it ducks
    /// playback and supersedes a line in progress — so it renders like any response.
    ///
    /// The WAKE and LISTENING cues are not responses: they sound while the microphone is open,
    /// and they neither supersede a spoken line nor report one interrupted. A wake word spoken
    /// over the feedback read-back is the listener STARTING THEIR REPLY — "Auris, yes" answers
    /// the confirmation — so the cue plays over the read-back and the read-back keeps playing
    /// until that reply is answered. With nothing being rendered the cue ducks and plays like a
    /// rendered earcon; over a response in progress it plays straight on the earcon player with
    /// no ducking (the ducker is a plain on/off flag, so a cue's unduck would restore the volume
    /// under the line).
    func playEarcon(_ id: EarconId) {
        earconObserverForTesting?(id)
        if id == .error || !renderInFlight {
            render(.earcon(id))
            return
        }
        guard earconPlayer.hasEarcon(id) else { return }
        earconPlayer.play(id)
    }

    func release() {
        renderTask?.cancel()
        renderInFlight = false
        ttsEngine.cancel()
        ttsEngine.releaseEngine()
        earconPlayer.release()
    }
}
