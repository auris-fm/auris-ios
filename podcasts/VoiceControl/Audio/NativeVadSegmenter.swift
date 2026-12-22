import QuartzCore
import Foundation
import Accelerate
import PocketCastsUtils

class NativeVadSegmenter {
    /// The level this segmenter treats as speech.
    ///
    /// It decides where an utterance starts and ends — not whether a command
    /// follows the wake. The wake trimmer does not read it: a positive detection
    /// and its window do not establish that nothing was said after it, so no
    /// consumer may use this level to discard a transcript.
    let threshold: Float
    private let silenceTimeoutMs: Int
    private let minSpeechFrames: Int
    /// Decides whether one tap buffer contains speech. Injected so the energy rule can be
    /// replaced by a classifier without this type owning model assets or their lifecycle.
    private let speechClassifier: SpeechFrameClassifier
    private var buffer: [Float] = []
    private var speechActive = false
    private var silenceStart: Date?
    /// The number of retained samples at the instant the current silence run opened — the
    /// capture-domain twin of `silenceStart`.
    ///
    /// The retained buffer INCLUDES the hangover (every silent frame is appended), so its total
    /// length marks the end of the hangover, not the end of speech. The sample count at the first
    /// silent frame is the acoustic end of speech; without it a latency figure measured from the
    /// buffer's end would be short by the whole `silenceTimeoutMs`.
    private var silenceStartSampleCount: Int?

    /// Whether the early wake-scoring prefix has already been emitted for this utterance.
    private var wakeScorablePrefixEmitted = false

    /// The wake result computed from the CURRENT utterance's early-scored prefix, if any.
    ///
    /// Owned here because this is where the utterance lifecycle is known: it is cleared when the
    /// utterance is delivered, abandoned, or the session resets. The engine's capture callback
    /// launches an asynchronous task, so an engine-side slot could be overwritten by the next
    /// utterance before that task read it — one command's score addressing another's audio.
    var earlyWakeResultForCurrentUtterance: WakeWordResult?

    /// The tag of the connection opened for the utterance now being spoken, minted at its trailing
    /// silence and delivered with it. Cleared on delivery and on every reset, so abandonment cannot
    /// leave a tag behind for the next utterance to inherit.
    private var earlyConnectionTagForCurrentUtterance: String?
    private var speechFrameCount = 0
    /// How many samples at the FRONT of `preRoll` precede the CURRENT consecutive run of speech.
    /// They are the only part of the held audio that precedes the utterance's onset, so they are
    /// what a consumer keeping the segment from its onset drops.
    ///
    /// It tracks the RUN, not the first speech frame ever seen: an isolated positive followed by
    /// silence invalidates the run (`speechFrameCount` goes back to zero), and the audio before the
    /// run that eventually confirms is pre-roll again. Leaving the count latched at the first
    /// positive would retain that earlier audio — and the silence after it — inside a clip that is
    /// supposed to start at speech.
    private var preRollLeadingNonSpeechSamples = 0
    /// Audio that arrived while the classifier had not yet reported speech.
    ///
    /// A windowed classifier cannot report speech until it has judged a full window, and Silero
    /// additionally requires `minSpeechDuration` (100 ms) of confirmed speech before it reports
    /// any. Frames arriving inside that latency are real captured speech, not silence, so they
    /// are held here and prepended when the utterance is confirmed. Measured before this: a
    /// command starting at capture sample zero lost its first 3_840 samples (240 ms) — the
    /// entire attack of its first word.
    private var preRoll: [Float] = []
    /// Capture instant of the earliest frame held in `preRoll`.
    ///
    /// The utterance's start is the start of `preRoll`, not of the frame that confirmed it, so
    /// this is carried through promotion. Without it the utterance is reported as beginning up
    /// to `maxPreRollSamples` later than its first sample, which misplaces the segment against
    /// the emitted reference the echo filter uses.
    private var preRollCapturedAt: MonotonicTime?

    /// Capture session these samples belong to, if the caller supplies one.
    private(set) var currentSession: Int?
    /// Continuous-speech bound that marks a stuck detector. See `defaultStuckActiveMs`.
    private let stuckActiveSamples: Int
    /// Samples of continuously-active speech since it began, used for the stuck check.
    private(set) var activeSamples = 0
    /// SPEECH seconds in the segment most recently emitted — the leading
    /// non-speech pre-roll and the trailing hangover excluded, every frame the
    /// classifier called speech counted. Read at the close, for the check's rule.
    private(set) var lastSpeechSeconds: Double = 0
    /// Capture instant of each sample in `preRoll`, parallel to it — one entry per SAMPLE, not
    /// per frame. Trimming evicts the OLDEST samples, so the instant of the first retained
    /// sample moves forward with them. Keeping a single start instant while dropping samples
    /// would name a moment that is no longer in the buffer, and keeping only frame-level
    /// instants would misalign the parallel arrays when trimming lands mid-frame.
    private var preRollInstants: [MonotonicTime?] = []
    /// Offset, in pre-roll samples, of the first frame the classifier called speech whose run
    /// had not confirmed yet. Those frames are speech the user said: the utterance's span for
    /// `lastSpeechSeconds` opens there, not where the confirming run begins, so an interrupted
    /// run is counted rather than misread as leading silence. Nil while no held frame is
    /// speech. Shifts under pre-roll eviction; cleared where the pre-roll is cleared.
    private var preRollFirstSpeechOffset: Int?
    /// The utterance-buffer offset the pre-roll's first held speech frame landed at once the
    /// pre-roll was inserted (the pre-roll starts at buffer index 0, so this equals the pre-roll
    /// offset captured at confirmation). Nil when the confirming run itself is the first speech.
    private var utteranceFirstSpeechOffset: Int?
    /// The retained utterance's leading NON-SPEECH run: the pre-roll's leading non-speech frames
    /// at confirmation (what the confirming run's insert carried in front of it). Held for the
    /// emission's `lastSpeechSeconds`, since the pre-roll tally is reused by the next pre-roll.
    private var utteranceLeadingNonSpeechSamples = 0
    /// Retains at most this much pre-confirmation audio. 0.5 s covers the classifier's window
    /// plus `minSpeechDuration` with margin while bounding memory when a room never confirms.
    static let maxPreRollSamples = 8000

    /// Capture rate used to convert a sample index into an instant offset.
    static let captureSampleRate = 16_000
    /// Capture instant of the first retained sample, preserved across the buffers that
    /// make up one utterance.
    private var utteranceCapturedAt: MonotonicTime?

    /// Delivers the completed utterance with the instant its **first retained sample** was
    /// captured, and the wake result computed from that same utterance's prefix while it was still
    /// being spoken (nil when the utterance was too short to score early).
    ///
    /// The result travels WITH the utterance rather than through a slot the engine shares with
    /// these callbacks. The engine launches an asynchronous task from this callback, so a shared
    /// slot could be overwritten by the next utterance's prefix before that task read it — an
    /// utterance addressed by another utterance's audio. Carrying it here makes the pairing
    /// structural instead of a timing assumption.
    ///
    /// Preserved through buffering: the segmenter appends several tap buffers before it
    /// emits, so the utterance's start is not the start of the buffer that completed it.
    /// Carrying the first buffer's instant is what lets the echo filter place the segment
    /// against the emitted reference; using the completing buffer's time would shift it by
    /// the segment's own length.
    /// `speechEndedAt` is the instant the utterance's last SPEECH frame was captured, derived from
    /// the retained audio's own sample instants rather than from the processing clock: the
    /// endpoint fires a hangover later, and the user stopped talking at the end of speech, not
    /// when the client noticed. It is what a latency record must subtract from.
    var onUtterance: (([Float], MonotonicTime?, WakeWordResult?, String?, MonotonicTime) -> Void)?

    /// Delivers the audio of an in-progress utterance once enough exists to score the wake word
    /// definitively, so detection can run while the user is still speaking.
    ///
    /// The detector only scores classifier windows that end within the eligible span after onset —
    /// about 1.96s. Once that much speech has been captured, every window that could contribute
    /// exists, so scoring this prefix yields exactly the maximum the finished segment would. This
    /// callback carries exactly that prefix: onset through the eligible span, including the
    /// retained pre-speech context that `onUtterance` would have carried.
    ///
    /// It fires at most once per utterance. A shorter utterance never reaches the threshold and is
    /// scored at end of speech, as before.
    var onWakeScorablePrefix: (([Float]) -> Void)?

    /// Called once when trailing silence begins on an utterance that has active speech — the
    /// moment the user appears to have finished talking, before the hangover elapses and before the
    /// utterance closes.
    ///
    /// Deliberately carries no wake information: the segmenter does not know whether an utterance
    /// is addressed, and giving it that judgement would put routing semantics inside audio
    /// segmentation. The consumer decides using its own state.
    /// Returns the tag of the connection opened for this utterance, if one was opened.
    ///
    /// Runs on the audio thread, so it must not block or assume a main actor.
    var onTrailingSilenceBegan: (() -> String?)?

    /// True while an utterance is open and its trailing silence has begun but not yet ended.
    ///
    /// Exposed so a consumer that only becomes able to open a connection LATER in the silence — a
    /// short utterance whose wake result is not final at onset — can tell whether it is already
    /// too late to wait for another onset. Without this it would wait for an event that has
    /// already happened and never open at all.
    var isInTrailingSilence: Bool { speechActive && silenceStart != nil }

    /// Called when continuously-classified speech reaches the supported duration ceiling.
    ///
    /// `recognition-pipeline.md`: "A detector stuck active is a surfaced segmentation fault, not
    /// ordinary long speech." The fault is a **persistent** state, not an event:
    ///
    /// - The utterance is never dispatched. A fragment must not reach ASR.
    /// - The segmenter does not rearm on its own. Rearming immediately would treat the tail of
    /// the *same* still-spoken request as a brand-new command, which is the very failure this
    /// state exists to prevent.
    /// - It leaves the faulty state only on genuine silence (`process` sees enough
    /// non-speech to establish the utterance ended) or an explicit `clearStuckActiveFault`.
    var onStuckActiveFault: ((StuckActiveFault) -> Void)?

    /// True while the segmenter is in the surfaced stuck-active state. Nothing is dispatched and
    /// no audio accumulates while set.
    private(set) var isStuckActive = false

    struct StuckActiveFault: Equatable {
        /// Samples discarded without being dispatched. Reported so the loss is measurable.
        let discardedSamples: Int
        /// How long the detector had been continuously reporting speech when it tripped.
        let elapsedMs: Int
    }

    /// Set when no speech classifier is available at all.
    ///
    /// This is not a fallback condition. The energy rule is what made a noisy room's ambient
    /// noise look like unending speech, so silently running it would restore the exact defect
    /// while reporting normal listening. Unavailability is surfaced instead, and the segmenter
    /// dispatches nothing: with no classifier there is no trustworthy endpoint.
    private(set) var isClassifierUnavailable = false

    /// The reason recorded when classification became unavailable, retained so a late observer
    /// can still learn about it.
    ///
    /// Assembly decides availability at construction, before the engine installs its forwarding.
    /// An event that fires only at that moment is lost, which is why unavailability is held as
    /// state as well as delivered as an event.
    private(set) var classifierUnavailableReason: String?

    struct ClassifierUnavailableFault: Equatable {
        let reason: String
    }

    /// Announces that a fault ended, so a listener can clear the interruption.
    var onRecoveredFromFault: (() -> Void)?

    /// Delivers unavailability. Setting it replays the current reason if classification is
    /// ALREADY unavailable, because the condition is decided at construction and an observer
    /// installed afterwards would otherwise never hear about it.
    var onClassifierUnavailable: ((ClassifierUnavailableFault) -> Void)? {
        didSet {
            if let reason = classifierUnavailableReason, onClassifierUnavailable != nil {
                onClassifierUnavailable?(ClassifierUnavailableFault(reason: reason))
            }
        }
    }

    /// Reports that speech classification cannot run, so capture must not pretend to work.
    func reportClassifierUnavailable(_ reason: String) {
        guard !isClassifierUnavailable else { return }
        isClassifierUnavailable = true
        classifierUnavailableReason = reason
        FileLog.shared.addMessage("[VoicePipeline] vad classifier unavailable: \(reason); not falling back to the energy rule")
        onClassifierUnavailable?(ClassifierUnavailableFault(reason: reason))
    }

    /// Leaves the stuck-active state deliberately (for example when listening is restarted).
    ///
    /// Not called from `process`: an automatic exit is what would convert the tail of one
    /// request into a second command.
    func clearStuckActiveFault() {
        guard isStuckActive else { return }
        isStuckActive = false
        reset()
    }

    /// Resets all segmentation state at a real session boundary (stop/restart).
    ///
    /// Unlike `clearStuckActiveFault` this is not guarded on `isStuckActive`: an ordinary
    /// partially buffered utterance would otherwise survive a restart, letting PCM from the old
    /// session concatenate with the new one and be dispatched as a single command. Classifier
    /// unavailability is deliberately not reset — it describes the assembled pipeline, not a
    /// session, and clearing it would let listening resume with no classifier to segment it.
    func resetForNewSession() {
        reset()
    }

    // MARK: - Contribution observation hooks (observe-only)
    //
    // The Voice Sharing collector needs three signals that `onUtterance` cannot provide, because completion
    // arrives after wake/bleed rejection and only for segments that reach an endpoint:
    //
    // * `capture_id` must be minted at confirmed speech start, before any rejection decision exists — a
    // bleed- or wake-rejected segment is still collectable audio (spec), and rejections are silent
    // `return`s downstream, so a completion-only view never sees them at all.
    // * Long in-progress speech must be admitted against clip ceilings before completion, otherwise a
    // segment whose completion never arrives (permission closes mid-speech) has already exceeded its
    // memory/disk bound.
    // * A reset while speech is active is a CANCELLATION, not a completion: the partial contribution is
    // discarded rather than finalized.
    //
    // These fire alongside the existing logic and read state only. Nothing here appends to, trims, or
    // reorders `buffer`, and no hook return value influences recognition. Retention behaviour stays pinned by
    // NativeAudioCaptureTests.

    /// Fires once when speech is CONFIRMED (the frame that reaches `minSpeechFrames`), not on pending energy:
    /// an unconfirmed burst is discarded by design and must not open a contribution.
    /// Carries the confirming frame's REAL samples and its capture instant alongside the count:
    /// the barge-in onset gate correlates these against the playback echo reference, which needs
    /// audio to compare and an instant to place it. Both are nil-safe for existing consumers.
    var onSpeechStarted: ((_ initialSamples: [Float], _ capturedAt: MonotonicTime?, _ confirmationFrameSamples: Int) -> Void)?
    /// How many samples of the inserted pre-roll came BEFORE the speech that confirmed the
    /// utterance — i.e. where speech really began. The buffer also holds the frames that satisfied
    /// `minSpeechFrames`; those are speech, so they are part of the segment and are NOT reported
    /// here. A consumer that keeps the segment from its onset subtracts exactly this much.
    var onPreRollInserted: ((_ leadingNonSpeechSamples: Int) -> Void)?

    /// Fires per retained frame while a segment is active, reporting the total samples retained so far. Lets a
    /// consumer enforce a ceiling during the utterance instead of discovering overshoot after it ends.
    /// Carries the REAL new PCM since the previous call (not a copy of the whole buffer, not a count).
    /// The contribution consumer appends exactly these bytes to its own bounded copy, so what it claims to
    /// hold is what actually arrived. Kept separate from `onUtterance` so in-progress bounds hold even if
    /// the utterance is never emitted.
    var onSpeechAccumulated: ((_ newSamples: ArraySlice<Float>, _ capturedAt: MonotonicTime?, _ bufferCount: Int) -> Void)?

    /// Fires when `reset` interrupts ACTIVE speech. Not fired on a natural end or on a reset with nothing
    /// open, so a cancelled partial is never confused with a completed utterance.
    var onSpeechCancelled: (() -> Void)?

    /// - Parameters:
    /// - threshold: RMS energy threshold above which audio is considered speech (energy
    /// classifier only; the injected classifier decides when one is supplied)
    /// - silenceTimeoutMs: milliseconds of silence before ending an utterance
    /// - minSpeechFrames: minimum consecutive speech frames before triggering
    static let defaultThreshold: Float = 0.002

    /// How long the segmenter waits after the last speech before emitting.
    ///
    /// Only this segmenter's own timing needs it; nothing outside reads it to
    /// discount the hangover, because the hangover cannot be separated from a
    /// quietly spoken word by a consumer that only has the buffer.
    static let defaultSilenceTimeoutMs = 500

    /// The span after onset within which a classifier window's final embedding must fall for the
    /// window to be eligible. Every window that can affect the wake maximum ends inside it, so
    /// audio past this point cannot change the result. 2 seconds at the capture rate.
    static let wakeEligibleSpanSamples = 32_000

    /// The supported utterance-duration ceiling, in milliseconds.
    ///
    /// `arch/ios.md` ("Speech classification mapping"): "The iOS safety ceiling is 240 seconds,
    /// matching the supported Android ceiling; reaching it surfaces an explicit duration-limit
    /// interruption under the linked utterance lifecycle, rather than classifying the input as
    /// noise or emitting a completed command. Retain an inspectable fault state and suppress the
    /// continuing tail until a genuine silence boundary or explicit listening restart."
    ///
    /// It is a safety ceiling, not a command-length policy: reaching it says only that the
    /// supported limit was exceeded, never that the audio was noise.
    static let defaultStuckActiveMs = 240_000

    init(threshold: Float = NativeVadSegmenter.defaultThreshold, silenceTimeoutMs: Int = NativeVadSegmenter.defaultSilenceTimeoutMs, minSpeechFrames: Int = 5, stuckActiveMs: Int = NativeVadSegmenter.defaultStuckActiveMs, classifier: SpeechFrameClassifier? = nil) {
        self.threshold = threshold
        self.silenceTimeoutMs = silenceTimeoutMs
        self.minSpeechFrames = minSpeechFrames
        self.speechClassifier = classifier ?? EnergySpeechFrameClassifier(threshold: threshold)
        self.stuckActiveSamples = stuckActiveMs * 16000 / 1000
    }

    func process(_ samples: [Float], capturedAt: MonotonicTime? = nil, session: Int? = nil) {
        // Recorded so a fault raised by THESE samples can be attributed to the capture session
        // that produced them. `capture.stop` does not drain already-queued callbacks, so the
        // session that ends can differ from the one delivering the notification.
        currentSession = session
        if isClassifierUnavailable {
            // Nothing may be dispatched without a classifier: an energy decision here is the
            // defect this change exists to remove.
            return
        }
        // Speech classification, not a fixed level: a room whose ambient noise exceeds the
        // threshold makes every frame "speech" under the energy rule, so no silence endpoint
        // ever arrives and the utterance never closes.
        if speechClassifier.isSpeech(samples) {
            if isStuckActive {
                // Still the same unending request: keep discarding, do not accumulate.
                //
                // The silence interval must be cleared here. Leaving it running while speech
                // continues would let two brief gaps, separated by a long positive tail, add up to
                // one elapsed time and clear the fault from inside a still-speaking request —
                // rearm through the back door, which is what this state exists to prevent.
                silenceStart = nil
                silenceStartSampleCount = nil
                return
            }
            if buffer.isEmpty { utteranceCapturedAt = capturedAt }
            if !speechActive { activeSamples = 0 }
            buffer.append(contentsOf: samples)
            speechFrameCount += 1
            let wasActive = speechActive
            if !speechActive && speechFrameCount >= minSpeechFrames {
                speechActive = true
                // The inserted pre-roll is everything held before this confirming frame. Its
                // leading NON-SPEECH run is where the utterance really begins; any speech frames
                // among it belong to the segment.
                // The leading run reported to consumers (clip onset trim): an abandoned
                // unconfirmed candidate is dropped by design, so this is the full held pre-roll
                // when a held speech run was interrupted. `lastSpeechSeconds` separately counts
                // that run's frames as speech via `preRollFirstSpeechOffset`.
                let leadingNonSpeech = preRollLeadingNonSpeechSamples
                if !preRoll.isEmpty {
                    // Confirmed: the held audio precedes this frame and belongs to the command.
                    // The utterance therefore starts when the earliest held frame was captured,
                    // not when this frame was.
                    buffer.insert(contentsOf: preRoll, at: 0)
                    utteranceCapturedAt = preRollCapturedAt ?? utteranceCapturedAt
                    utteranceFirstSpeechOffset = preRollFirstSpeechOffset
                    preRollFirstSpeechOffset = nil
                    // The retained buffer's speech starts after the pre-roll's leading
                    // NON-SPEECH run (or at a held speech frame that preceded it); that run
                    // now describes the UTTERANCE's front, so it is kept for the emission.
                    utteranceLeadingNonSpeechSamples = leadingNonSpeech
                    preRoll.removeAll(keepingCapacity: true)
                    preRollInstants.removeAll()
                    preRollCapturedAt = nil
                }
                onPreRollInserted?(leadingNonSpeech)
            } else if !speechActive, !preRoll.isEmpty || preRollCapturedAt == nil {
                // Still unconfirmed: keep holding this frame with the earlier ones so ordering
                // is preserved, and let the buffer stay empty until confirmation.
                buffer.removeAll(keepingCapacity: true)
                let heldBefore = preRoll.count
                appendPreRoll(samples, capturedAt: capturedAt, wasSpeech: true)
                if preRollFirstSpeechOffset == nil { preRollFirstSpeechOffset = heldBefore }
                return
            }
            if speechActive {
                if !wasActive {
                    onSpeechStarted?(samples, capturedAt, samples.count)
                    onSpeechAccumulated?(buffer[...], capturedAt, buffer.count)
                } else {
                    onSpeechAccumulated?(buffer.suffix(samples.count), capturedAt, buffer.count)
                }
            }
            silenceStart = nil
            silenceStartSampleCount = nil
            if checkRetainedCeiling() { return }
            emitWakeScorablePrefixIfReady()
        } else if speechActive || isStuckActive {
            if silenceStart == nil {
                silenceStart = Date()
                // Fires once per silence run, not once per silent frame: the flag above is what
                // makes the consumer see the BEGINNING of the silence rather than a steady stream
                // of "still silent" notifications.
                // The tag identifies the connection this speech's turn will use. Minted HERE, on
                // the audio thread, and stored with the utterance: the consumer hands it to a
                // different thread, so anything read later from a shared slot could already
                // belong to the next utterance.
                //
                // Only the FIRST pause of an utterance opens. Speech that resumes and pauses
                // again is the same utterance still being spoken, and its connection is already
                // in flight: opening again would replace a handshake the turn is about to use and
                // pay for it twice. The tag is cleared when the utterance is delivered, so the
                // next utterance starts without one.
                if earlyConnectionTagForCurrentUtterance == nil {
                    earlyConnectionTagForCurrentUtterance = onTrailingSilenceBegan?()
                }
            }
            // While stuck-active nothing accumulates: the audio is discarded, not dispatched.
            if !isStuckActive {
                // Taken BEFORE this frame joins the buffer: the first silent frame marks where the
                // speech run ended, and that index is what the acoustic end of speech is read from.
                // The retained buffer keeps growing past it with the rest of the hangover.
                if silenceStartSampleCount == nil { silenceStartSampleCount = buffer.count }
                buffer.append(contentsOf: samples)
                // Hangover frames are retained audio and count toward the ceiling. Checking only
                // on positive classification would let a long hangover cross the bound and then
                // be emitted by the endpoint without any interruption.
                if checkRetainedCeiling() { return }
                onSpeechAccumulated?(buffer.suffix(samples.count), capturedAt, buffer.count)
            }
            if let start = silenceStart,
               Date().timeIntervalSince(start) * 1000 > Double(silenceTimeoutMs) {
                if isStuckActive {
                    // Genuine silence ended the request: leave the faulty state without
                    // dispatching anything from it. Recovery is announced so an observer can
                    // clear the interruption instead of leaving it presented forever.
                    FileLog.shared.addMessage("[VoicePipeline] vad duration-limit interruption cleared after silence; nothing dispatched")
                    isStuckActive = false
                    reset()
                    onRecoveredFromFault?()
                } else {
                    // The first silent frame is the acoustic end of speech; the emission happens a
                    // whole hangover later. They are different instants and the log must not merge
                    // them, or the endpoint decision looks instantaneous and the configured wait
                    // disappears into the segment length.
                    emitUtterance(silenceObserved: start)
                }
            }
        } else if !speechActive {
            // Unconfirmed: the consecutive count is invalidated, but the AUDIO is not.
            // A frame the classifier has not yet called speech may still be the opening of the
            // command, so it is held as pre-roll and prepended on confirmation.
            speechFrameCount = 0
            silenceStart = nil
            silenceStartSampleCount = nil
            appendPreRoll(samples, capturedAt: capturedAt, wasSpeech: false)
            // The interrupted run is over: every sample held so far now precedes whatever run
            // comes next, and so the tally re-anchors to the whole pre-roll (the abandoned
            // candidate is dropped from a shared clip by design).
            preRollLeadingNonSpeechSamples = preRoll.count
        } else {
            // Active utterance: a sub-threshold frame is part of the utterance (silence inside
            // or after the command) and is retained for the endpoint decision above.
            buffer.append(contentsOf: samples)
        }
    }

    /// Hold unconfirmed audio, keeping its capture instants aligned under eviction.
    /// Enforces the supported ceiling against the RETAINED utterance.
    ///
    /// Must be called after every append that grows the retained buffer, in both the positive and
    /// negative branches: pre-roll prepended on confirmation and hangover frames kept inside the
    /// utterance are audio the user genuinely spoke. Counting only post-confirmation positives —
    /// or checking only when a positive frame arrives — lets the emitted utterance exceed the
    /// ceiling the platform promises, with no interruption.
    ///
    /// - Returns: true when the fault tripped and the caller must stop processing this frame.
    @discardableResult
    private func checkRetainedCeiling() -> Bool {
        guard speechActive, !isStuckActive else { return false }
        activeSamples = buffer.count
        guard activeSamples >= stuckActiveSamples else { return false }

        let discarded = buffer.count
        let elapsedMs = activeSamples / 16
        FileLog.shared.addMessage("[VoicePipeline] vad duration-limit interruption: \(elapsedMs)ms retained; discarded \(discarded) samples without dispatching; staying in the fault state until silence")
        isStuckActive = true
        // The utterance is abandoned, so a prefix score already computed for it must go with it.
        // Keeping it would let a long positive utterance that is never dispatched lend its score to
        // the next short utterance — a command addressed by audio that was discarded.
        earlyWakeResultForCurrentUtterance = nil
        // The connection opened for this utterance goes with it too: the next utterance must open
        // its own rather than pin a tag belonging to audio that was thrown away.
        earlyConnectionTagForCurrentUtterance = nil
        // Discard the captured audio and refuse to dispatch any of it.
        buffer.removeAll(keepingCapacity: true)
        preRoll.removeAll(keepingCapacity: true)
        preRollInstants.removeAll()
        preRollLeadingNonSpeechSamples = 0
        preRollFirstSpeechOffset = nil
        utteranceFirstSpeechOffset = nil
        utteranceLeadingNonSpeechSamples = 0
        preRollCapturedAt = nil
        utteranceCapturedAt = nil
        speechFrameCount = 0
        silenceStart = nil
        silenceStartSampleCount = nil
        onStuckActiveFault?(StuckActiveFault(discardedSamples: discarded, elapsedMs: elapsedMs))
        return true
    }

    /// Holds unconfirmed audio with a per-sample capture instant.
    ///
    /// `capturedAt` is the instant of the buffer's FIRST sample, so each sample's instant is that
    /// offset forward by its position at the capture rate. Storing one instant per frame would be
    /// wrong as soon as trimming cuts inside a frame: the first retained sample would be reported
    /// at the frame's start rather than its own position. Copying a value per sample costs memory
    /// only inside the bounded pre-roll window.
    /// `wasSpeech` is the classification the CALLER already made for these samples. It is passed in
    /// rather than recomputed here: the classifier is consulted once per frame, and a scripted or
    /// stateful classifier would answer differently to a second call.
    private func appendPreRoll(_ samples: [Float], capturedAt: MonotonicTime?, wasSpeech: Bool) {
        // Non-speech extends the run of audio that precedes speech; a positive frame does not, and
        // neither does anything held after one — the utterance's onset is where the confirming run
        // begins, and the caller resets this tally when a run is interrupted.
        if !wasSpeech {
            preRollLeadingNonSpeechSamples += samples.count
        }
        preRoll.append(contentsOf: samples)
        if let base = capturedAt {
            preRollInstants.append(contentsOf: (0..<samples.count).map { index in
                base + Double(index) / Double(Self.captureSampleRate)
            })
        } else {
            preRollInstants.append(contentsOf: repeatElement(nil, count: samples.count))
        }
        if preRoll.count > Self.maxPreRollSamples {
            let excess = preRoll.count - Self.maxPreRollSamples
            preRoll.removeFirst(excess)
            preRollInstants.removeFirst(excess)
            // Evicted samples are gone from the buffer too, so the run of leading non-speech
            // samples it describes shrinks with them.
            preRollLeadingNonSpeechSamples = max(preRollLeadingNonSpeechSamples - excess, 0)
            if let first = preRollFirstSpeechOffset {
                preRollFirstSpeechOffset = first >= excess ? first - excess : nil
            }
        }
        // The buffer's start is the instant of the oldest retained SAMPLE, not of its frame.
        // flatMap flattens the double optional (first gives MonotonicTime??). Written this
        // way because SwiftFormat rewrites `?? nil` here, which does not compile.
        preRollCapturedAt = preRollInstants.first.flatMap { $0 }
    }

    /// Emits the preamble for early wake scoring, once, when the prefix that can affect the result
    /// is complete.
    ///
    /// The threshold is the eligible span itself, expressed in samples at the capture rate. Using
    /// samples rather than elapsed wall-clock time is deliberate: the comparison must be exact, and
    /// a clock-based test could fire a frame early or late depending on scheduling, which would
    /// make the early score differ from the finished-segment score for a reason unrelated to the
    /// detector.
    private func emitWakeScorablePrefixIfReady() {
        guard !wakeScorablePrefixEmitted, let onWakeScorablePrefix else { return }
        guard buffer.count >= Self.wakeEligibleSpanSamples else { return }
        wakeScorablePrefixEmitted = true
        // The prefix, not the whole buffer: only the eligible span can affect the maximum, and
        // handing over the full in-progress buffer would make the early run depend on how long the
        // user happened to keep talking.
        onWakeScorablePrefix(Array(buffer.prefix(Self.wakeEligibleSpanSamples)))
    }

    private func emitUtterance(silenceObserved: Date?) {
        let utterance = Array(buffer)
        let durationMs = Int(Float(utterance.count) / 16.0)
        // Two distinct events, reported as two, and named for what they actually measure rather
        // than for the nearest capture concept.
        //
        // `silenceObserved` is the instant VAD first PROCESSED a frame as silence. It is not the
        // instant of the last captured speech sample: the two differ by the capture-to-process
        // latency, which this file does not measure. The interval below is therefore the
        // process-side dwell in silence, which is what the endpoint logic actually waits on.
        // Calling it the acoustic end of speech would claim a capture-domain measurement that does
        // not exist here — the per-sample capture instants are monotonic and are not mixed into
        // this wall-clock interval.
        let dwellMs = silenceObserved.map { Int((Date().timeIntervalSince($0) * 1000).rounded()) }
        FileLog.shared.addMessage(
            "[VoicePipeline] vad ~\(durationMs)ms (\(utterance.count) samples) silenceDwell=\(dwellMs.map { "\($0)" } ?? "?")ms hangoverLimit=\(silenceTimeoutMs)ms endpointDecision"
        )
        // Read BEFORE the clears below, which drop the silence run this utterance ended on. The
        // acoustic end of speech is only recoverable from that run's opening sample count.
        let endedAt = speechEndedAt(sampleCount: utterance.count)
        // How much non-speech the retained buffer opens with: the run the confirmation inserted
        // in front of its run (held at confirmation; the pre-roll tally has moved on to the next
        // utterance by now).
        let preRollLeadingNonSpeechStart = utteranceLeadingNonSpeechSamples
        // SPEECH, not segment: the retained buffer also carries the PRE-ROLL in front of
        // the utterance and the trailing hangover behind it, and the same-speaker
        // check's 1.2 s rule is about speech (recognition-pipeline.md "Same-speaker
        // check during grace"). Frames the classifier called speech count — including
        // the confirming frame and any speech frames held inside the pre-roll; only the
        // leading NON-SPEECH run at the front of that pre-roll and the trailing hangover
        // are excluded.
        let speechEnd = min(silenceStartSampleCount ?? utterance.count, utterance.count)
        // SPEECH, not segment. The span opens at the first frame the classifier called speech:
        // after the leading non-speech run, or at the first held speech frame when a run was
        // interrupted before it could confirm — its frames are speech and stay in the count.
        // The span closes at the first silence (the trailing hangover is excluded).
        // The utterance's first speech frame is where the classifier first said speech: after
        // the leading non-speech run of the inserted pre-roll, or at the held speech frames of
        // an interrupted run if that came earlier.
        let speechStart = min(preRollLeadingNonSpeechStart, utteranceFirstSpeechOffset ?? speechEnd, speechEnd)
        lastSpeechSeconds = Double(max(0, speechEnd - speechStart)) / Double(Self.captureSampleRate)
        // A windowed classifier carries state across frames; clearing it here keeps the next
        // utterance from being biased by the one that just closed.
        speechClassifier.reset()
        preRoll.removeAll()
        preRollInstants.removeAll()
        // The tally describes the buffer just discarded. Left set, it is reported for the next
        // utterance that opens directly with speech (which never passes the non-speech branch that
        // re-anchors it), and the sharing path drops the front of a real clip.
        preRollLeadingNonSpeechSamples = 0
        preRollFirstSpeechOffset = nil
        utteranceFirstSpeechOffset = nil
        utteranceLeadingNonSpeechSamples = 0
        preRollCapturedAt = nil
        buffer.removeAll()
        speechActive = false
        silenceStart = nil
        silenceStartSampleCount = nil
        speechFrameCount = 0
        // The next utterance scores early again. Without this only the first command in a session
        // would ever get an early wake result, and every later one would silently fall back to
        // end-of-speech scoring — the regression the whole item exists to avoid, and invisible
        // because the fallback still works.
        wakeScorablePrefixEmitted = false
        // Delivered with its own result, then cleared: the value leaves with the utterance it
        // describes, so nothing can be inherited by the next one.
        let carriedWakeResult = earlyWakeResultForCurrentUtterance
        earlyWakeResultForCurrentUtterance = nil
        // Same rule as the wake result: the tag leaves with the utterance it describes, so nothing
        // can be inherited by the next one.
        let carriedEarlyConnectionTag = earlyConnectionTagForCurrentUtterance
        earlyConnectionTagForCurrentUtterance = nil
        onUtterance?(
            utterance,
            utteranceCapturedAt,
            carriedWakeResult,
            carriedEarlyConnectionTag,
            endedAt
        )
    }

    /// The instant the last SPEECH sample of the utterance was captured.
    ///
    /// The retained buffer includes the trailing hangover — every silent frame is appended so the
    /// endpoint can decide on it — so its TOTAL length would place this instant `silenceTimeoutMs`
    /// after the user actually stopped. The speech sub-run is what precedes the final silence run,
    /// whose opening sample count is recorded with `silenceStart`; speech samples end there. That
    /// difference is the acoustic end of speech, and it is what a latency figure must subtract from.
    ///
    /// Falls back to the processing clock only when the capture instants are unknown (a caller that
    /// supplied none), the one case where no capture-domain instant exists to report.
    private func speechEndedAt(sampleCount: Int) -> MonotonicTime {
        guard let start = utteranceCapturedAt else { return CACurrentMediaTime() }
        let speechSamples = silenceStartSampleCount.map { min($0, sampleCount) } ?? sampleCount
        return start + Double(speechSamples) / Double(Self.captureSampleRate)
    }

    func reset() {
        let wasActive = speechActive
        speechClassifier.reset()
        activeSamples = 0
        isStuckActive = false
        wakeScorablePrefixEmitted = false
        earlyWakeResultForCurrentUtterance = nil
        earlyConnectionTagForCurrentUtterance = nil
        preRoll.removeAll()
        preRollInstants.removeAll()
        preRollLeadingNonSpeechSamples = 0
        preRollFirstSpeechOffset = nil
        utteranceFirstSpeechOffset = nil
        utteranceLeadingNonSpeechSamples = 0
        preRollCapturedAt = nil
        buffer.removeAll()
        utteranceCapturedAt = nil
        speechActive = false
        silenceStart = nil
        silenceStartSampleCount = nil
        speechFrameCount = 0
        if wasActive { onSpeechCancelled?() }
    }

    /// Root-mean-square energy of the signal.
    /// Uses vDSP for vectorized computation.
    private func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var meanSq: Float = 0
        vDSP_measqv(samples, 1, &meanSq, vDSP_Length(samples.count))
        return sqrt(meanSq)
    }
}
