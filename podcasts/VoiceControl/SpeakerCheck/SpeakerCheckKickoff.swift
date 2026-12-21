import Foundation
import PocketCastsUtils

/// One utterance's same-speaker check, started at the end-of-speech decision so
/// it runs alongside ASR (recognition-pipeline.md "Same-speaker check during
/// grace"). The decision is read only when the turn is about to route; the
/// deadline is ASR's completion, and a check that has not answered by then is an
/// ERROR — it proceeds, and the check is abandoned rather than waited for.
final class SpeakerCheckKickoff {
    private let task: CheckTask?

    private init(task: CheckTask?) {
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
        return SpeakerCheckKickoff(task: controller.startCheck(
            speechSeconds: speechSeconds,
            audio: audio,
            threshold: VoiceAsrEngine.speakerCheckThreshold
        ))
    }

    /// The decision, IF the check has already answered. A check still running at
    /// the deadline is cancelled and answers `.error` — which proceeds. Nothing
    /// here awaits the check itself.
    func decisionAtDeadline() -> SpeakerCheckDecision? {
        guard let task else { return nil }
        if let decision = task.peekResult() {
            return decision
        }
        task.cancel()
        FileLog.shared.addMessage("[VoicePipeline] speaker check → error (still running at ASR completion)")
        return .error
    }

    /// Drops the check without using its answer.
    func cancel() {
        task?.cancel()
    }
}
