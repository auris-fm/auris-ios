import Foundation

/// One utterance's same-speaker check, started at the end-of-speech decision so
/// it runs alongside ASR (recognition-pipeline.md "Same-speaker check during
/// grace"). The decision is awaited before anything routes; the deadline is
/// ASR's completion, and an unwritten task object gives a check that misses it
/// no standing afterwards.
final class SpeakerCheckKickoff {
    private let task: Task<SpeakerCheckDecision, Never>?

    private init(task: Task<SpeakerCheckDecision, Never>?) {
        self.task = task
    }

    /// Starts the check for one utterance. Returns an inert source when the
    /// check does not apply (a wake-positive utterance, no grace, or the check
    /// disabled) — the caller then routes exactly as before.
    static func start(
        enabled: Bool,
        speechSeconds: Double,
        audio: [Float],
        controller: SpeakerCheckController?
    ) -> SpeakerCheckKickoff {
        guard enabled, let controller else { return SpeakerCheckKickoff(task: nil) }
        let task = Task {
            await controller.checkFollowUp(
                speechSeconds: speechSeconds,
                audio: audio,
                threshold: VoiceAsrEngine.speakerCheckThreshold
            )
        }
        return SpeakerCheckKickoff(task: task)
    }

    /// The decision, if the check has answered by the time ASR completed.
    /// A check still running IS the error case: it is logged, counts as
    /// `.error` (which proceeds), and is abandoned.
    func decisionAtDeadline() async -> SpeakerCheckDecision? {
        guard let task else { return nil }
        if task.isCancelled { return .error }
        switch await task.result {
        case .success(let decision):
            return decision
        case .failure:
            return .error
        }
    }

    /// Drops the check without using its answer.
    func cancel() {
        task?.cancel()
    }
}
