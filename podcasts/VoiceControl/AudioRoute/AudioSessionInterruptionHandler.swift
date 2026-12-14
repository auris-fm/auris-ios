import AVFoundation
import Combine
import PocketCastsUtils

class AudioSessionInterruptionHandler: ObservableObject {
    @Published var isInterrupted = false

    /// An `ended` interruption the system sent WITHOUT `shouldResume`. The gate
    /// input stays closed after such an ended (the system declined resume, so the
    /// app must not seize the microphone on its own); the service releases the
    /// hold on the next unrelated input emission, which is what the app did
    /// before the interruption became a gate input: nothing on `ended` itself,
    /// resume only through a later state change.
    @Published private(set) var endedWithoutResume = false

    /// Releases a stale no-resume hold. Called by the service when a gate
    /// emission arrives that is still closed by the interruption but whose
    /// interruption has already ended without resume. The `isInterrupted` flip
    /// re-runs the gate through the normal path.
    ///
    /// `releasedBy` identifies the triggering emission and the gate state at
    /// release time, so a log can attribute the release to its emission. The
    /// flip's re-entrant gate emission logs its own `Gate:` transition — if no
    /// such line follows this one, the re-entrant delivery was dropped, which
    /// is the stale-posture shape BK 659 hinted at.
    func releaseEndedWithoutResumeHold(releasedBy: String) {
        guard endedWithoutResume else { return }
        endedWithoutResume = false
        isInterrupted = false
        FileLog.shared.addMessage("[VoicePipeline] Ended-without-resume hold released (\(releasedBy)); next applied gate follows")
    }

    private var cancellables = Set<AnyCancellable>()

    /// Called when interruption begins — stop capture, discard segment.
    ///
    /// Main-actor-typed on purpose: the system posts interruption notifications on
    /// an arbitrary thread, so the guarantee has to come from the type. Anyone
    /// assigning or invoking this from off-main is a compile error rather than a
    /// race. The one call site below hops.
    @MainActor var onInterruptionBegan: (@MainActor () -> Void)?

    /// Called when interruption ends with shouldResume — reactivate session, recompute mode.
    ///
    /// Main-actor for the same reason as `onInterruptionBegan`: it reactivates the
    /// audio session and recomputes the mode, both main-actor work, and it is
    /// invoked from the same arbitrarily-threaded notification.
    /// Throwing: a failed session reactivation must NOT clear the gate input.
    /// The sink records a hold instead, and the gate reopens on the next
    /// unrelated emission - the same defer-to-lateral-change behaviour as an
    /// ended without `shouldResume`.
    @MainActor var onInterruptionEnded: (@MainActor () throws -> Void)?

    init() {
        NotificationCenter.default
            .publisher(for: AVAudioSession.interruptionNotification)
            // Hop at the SOURCE, where the system notification arrives, so the
            // `isInterrupted` writes and both callbacks run together on main and in
            // emission order. Hopping only the callbacks would leave the published
            // state being written on the posting thread.
            .receive(on: DispatchQueue.main)
            .sink { @MainActor [weak self] notification in
                guard let self,
                      let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let interruptionType = AVAudioSession.InterruptionType(rawValue: type)
                else { return }

                switch interruptionType {
                case .began:
                    FileLog.shared.addMessage("[VoicePipeline] Began — stopping capture, discarding segment")
                    // One ordered stop: the service's own callback stops capture
                    // (and cancels acquisition) FIRST, so its `wasCapturing` read
                    // still sees the live capture and emits the
                    // `audio_session_reclaimed` diagnostic. The gate input closes
                    // after; the resulting closed emission stops nothing new.
                    self.onInterruptionBegan?()
                    self.endedWithoutResume = false
                    self.isInterrupted = true

                case .ended:
                    let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    let shouldResume = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
                    FileLog.shared.addMessage("[VoicePipeline] Ended (shouldResume: \(shouldResume))")
                    if shouldResume {
                        // Supported resume path FIRST: reactivate the session, and
                        // only then reopen the gate. The gate subscription
                        // delivers synchronously, so flipping before reactivation
                        // would let `start(in:)` run against a session the app
                        // has not taken back yet.
                        do {
                            try self.onInterruptionEnded?()
                            self.isInterrupted = false
                        } catch {
                            FileLog.shared.addMessage(
                                "[VoicePipeline] Ended — reactivation failed; holding the gate closed until the next unrelated emission"
                            )
                            self.endedWithoutResume = true
                        }
                    } else {
                        self.endedWithoutResume = true
                    }

                @unknown default:
                    break
                }
            }
            .store(in: &cancellables)
    }

}
