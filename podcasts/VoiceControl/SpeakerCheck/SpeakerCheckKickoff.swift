import Foundation
import PocketCastsUtils

/// One utterance's same-speaker check. It takes its place in the controller's
/// order at the moment it starts, and runs alongside ASR (recognition-pipeline.md "Same-speaker check during
/// grace"). The decision is read only when the turn is about to route; the
/// deadline is ASR's completion, and a check that has not answered by then is an
/// ERROR — it proceeds, and the check is abandoned rather than waited for.
final class SpeakerCheckKickoff {
    private let task: CheckTask
    /// Whether the decision read at the deadline was a different-speaker drop.
    /// False for a check abandoned by an early exit: it was started, counted
    /// once, and cancelled without a verdict.
    private var dropped = false

    private init(task: CheckTask) {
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
    ) -> SpeakerCheckKickoff? {
        guard enabled, let controller else { return nil }
        return SpeakerCheckKickoff(task: controller.startCheck(
            speechSeconds: speechSeconds,
            audio: audio,
            threshold: VoiceAsrEngine.speakerCheckThreshold
        ))
    }

    /// The decision, IF the check has already answered. A check still running at
    /// the deadline is cancelled and answers `.error` — which proceeds. Nothing
    /// here awaits the check itself.
    func decisionAtDeadline() -> SpeakerCheckDecision {
        if let decision = task.peekResult() {
            dropped = decision == .differentSpeaker
            if decision == .differentSpeaker {
                dropScore = task.peekScore()
            }
            return decision
        }
        task.cancel()
        FileLog.shared.addMessage("[VoicePipeline] speaker check → error (still running at ASR completion)")
        return .error
    }

    /// Whether this check's one count reports a drop: true only when the
    /// decision read at the deadline said different speaker.
    func concludedDrop() -> Bool { dropped }

    /// The similarity score of a different-speaker drop read at the deadline —
    /// what the drop log line prints. Nil otherwise.
    private(set) var dropScore: Float?

    /// Drops the check without using its answer.
    func cancel() {
        task.cancel()
    }
}
