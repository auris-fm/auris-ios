import AVFoundation
import PocketCastsUtils

/// Boundary over the shared `AVAudioSession` used by capture. The
/// ownership-sensitive teardown goes through this seam so a unit test can prove
/// that a session playback owns is never deactivated.
protocol CaptureAudioSession: AnyObject {
    /// Configure the shared session for simultaneous input and output.
    func configureForCapture() throws
    /// Restore the playback-friendly category. This is safe even while playback
    /// owns the session; it does not deactivate it.
    func restorePlaybackCategory()
    /// Activate or deactivate the session.
    func setActive(_ active: Bool, notifyOthers: Bool) throws
    /// The shared session's current hardware sample rate. Logged at capture
    /// start next to the node format so a mislabelled route is visible in a
    /// device log (a mismatch means the buffers' format lies).
    var currentSampleRate: Double { get }
}

/// The microphone source the ASR engine consumes.
///
/// Extracted so a test can substitute capture and drive the REAL start/input path — the service
/// reaches `start(in:)` only through its gate, and `start(in:)` begins capture, so without this
/// seam a caller-level control cannot run without opening the microphone. Substituting is
/// behaviourally what the production object does; nothing about the listening or provenance
/// semantics changes.
protocol AudioCaptureSource: AnyObject {
    /// The engine died without a route change or user action — an
    /// `AVAudioEngineConfigurationChange` or a media-services reset. The
    /// reason string is `engine_configuration_change` or `media_services_reset`;
    /// the session is the one the report belongs to, snapshotted at observer
    /// registration the same way the tap stamps its buffers, so the owner can
    /// drop a report queued by a capture that has already been stopped and
    /// replaced (the fence mirrors `onCapturedSamples`). Fired only while
    /// capture runs.
    var onCaptureInterrupted: ((String, Int) -> Void)? { get set }
    /// Session the next installed tap belongs to; set by the engine when capture starts.
    var tapSession: Int { get set }

    /// Carries the session of the tap that produced these samples.
    ///
    /// The session must travel WITH the buffer rather than be read from a property at delivery:
    /// capture `stop()` does not drain buffers the tap already queued, so a property would hold
    /// the restarted session's value by the time an old buffer is delivered and the old audio
    /// would pass as new.
    var onCapturedSamples: (([Float], MonotonicTime?, Int) -> Void)? { get set }
    /// Each converted buffer's RMS (a level number, never audio), delivered on the processing
    /// queue alongside the samples.
    var onInputLevel: ((Float) -> Void)? { get set }
    func start() throws
    func stop(keepSession: Bool)
}


/// Live `AVAudioSession` adapter for capture.
final class RealCaptureAudioSession: CaptureAudioSession {
    private var session: AVAudioSession { AVAudioSession.sharedInstance() }

    func configureForCapture() throws {
        // defaultToSpeaker: ensure audio plays through the main speaker, not the
        // earpiece, so podcast playback isn't silenced when VoiceControl is active.
        // mixWithOthers: allow other app audio to play alongside wake-word listening.
        // allowBluetooth: support Bluetooth headsets with built-in mics.
        try session.setCategory(.playAndRecord, options: [.mixWithOthers, .allowBluetooth, .defaultToSpeaker])
        try session.setMode(.default)
    }

    func restorePlaybackCategory() {
        // Match `PlaybackManager.setAudioSessionProperties`, which selects `.spokenAudio`: restoring
        // `.default` here would silently change the mode of a live playback session.
        try? session.setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio)
    }

    func setActive(_ active: Bool, notifyOthers: Bool) throws {
        if notifyOthers {
            try session.setActive(active, options: .notifyOthersOnDeactivation)
        } else {
            try session.setActive(active)
        }
    }

    var currentSampleRate: Double { session.sampleRate }
}

class NativeAudioCapture: AudioCaptureSource {
    let engine = AVAudioEngine()
    private let sampleRate = 16000.0
    private var energyLogged = false
    private var tapInstalled = false
    /// Periodic capture telemetry.
    ///
    /// `First buffer` is logged once per process and the VAD logs only when an utterance is
    /// emitted, so after the first buffer nothing reports whether samples still arrive. A user
    /// reporting "everything is ready but still no wake word" could not be diagnosed from the log
    /// at all: a quiet room, a level under the VAD threshold, and a dead tap all produce silence
    /// (#core:25b91a1b `98ba5c48`). This reports buffer arrival and the peak level against the
    /// threshold, throttled so a healthy pipeline does not flood the log.
    ///
    /// This accumulator is OWNED PER TAP: a fresh `CaptureTelemetry` is created where the tap is
    /// installed, not shared across taps. A restart's already-queued blocks would otherwise race
    /// the new tap's counters on this property (log-only skew, but still a data race).
    private static let telemetryInterval: TimeInterval = 5
    private let session: CaptureAudioSession
    /// Live playback-ownership signal, re-read at teardown. Deactivating a
    /// session playback owns would stop the user's podcast, so only a session
    /// capture itself activated may be deactivated.
    private let isPlaybackActive: () -> Bool
    /// Delivers converted samples with the instant the hardware captured them (from the
    /// buffer's own `AVAudioTime`), or nil when that host time is invalid on the route, plus the
    /// session of the tap that produced them.
    var onCapturedSamples: (([Float], MonotonicTime?, Int) -> Void)?
    var onInputLevel: ((Float) -> Void)?

    /// See `AudioCaptureSource.onCaptureInterrupted`. Reported on no
    /// particular thread; the owner hops itself.
    var onCaptureInterrupted: ((String, Int) -> Void)?

    /// Observation tokens for the two engine-death notifications, live only
    /// between `registerInterruptionObservers()` and
    /// `removeInterruptionObservers()`.
    private var interruptionObservers: [NSObjectProtocol] = []

    /// Session of the currently installed tap; see `AudioCaptureSource.onCapturedSamples`.
    var tapSession: Int = 0

    init(
        session: CaptureAudioSession = RealCaptureAudioSession(),
        isPlaybackActive: @escaping () -> Bool = { PlaybackManager.shared.isAudioSessionInUse }
    ) {
        self.session = session
        self.isPlaybackActive = isPlaybackActive
    }

    /// The callback BOUNDARY: maps the tap buffer's own time to a capture instant.
    /// A valid host time IS the hardware capture moment; an invalid one yields nil so
    /// the consumer declines to align rather than guessing from arrival time.
    static func captureInstant(when: AVAudioTime) -> MonotonicTime? {
        when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : nil
    }

    /// Delivers one tap buffer to the subscribed consumer with its capture instant and the
    /// session of the tap that produced it.
    ///
    /// The tap calls THIS, and a control observes the same function, so the boundary under test
    /// is the one production runs — not a parallel copy of its arithmetic. `when` is the
    /// buffer's own capture time, not this call's arrival; on a route whose host time is invalid
    /// the instant is nil and the echo filter declines to align rather than guessing.
    ///
    /// `tapSession` must be the value captured when the tap was installed. Reading the mutable
    /// property here would report whatever session is current at delivery, which is precisely the
    /// relabelling the fence exists to prevent.
    func deliver(_ samples: [Float], when: AVAudioTime, tapSession: Int) {
        onCapturedSamples?(samples, Self.captureInstant(when: when), tapSession)
    }

    func start() throws {
        try session.configureForCapture()
        // NOTE: Do NOT call setPreferredSampleRate — it locks the hardware to one
        // rate and breaks playback at other rates. The resample below handles any
        // rate mismatch between hardware input and the model's 16kHz requirement.
        try session.setActive(true, notifyOthers: false)

        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        let formatDescription = inputFormat.description  // includes commonFormat, sampleRate, channelCount

        // Tap receives audio on the real-time audio thread. Copy samples off
        // immediately and dispatch to a processing queue — Swift Task {} and
        // FileLog silently fail on the real-time thread.
        let bufferSize: AVAudioFrameCount = 1024
        let processingQueue = DispatchQueue(label: "fm.auris.audio.processing", qos: .userInitiated)

        // On real iOS devices the input format is always Float32, but the simulator
        // may deliver Int16 PCM from the Mac's audio hardware. When floatChannelData
        // is nil (non-float format), fall back to int16ChannelData and convert.
        var formatWarningLogged = false
        // Capture the session ONCE, when this tap is installed. Every buffer this tap queues
        // carries it, so a buffer released after a restart still reports the session that
        // produced it rather than the session that happens to be current.
        let tapSessionCapturedAtInstall = self.tapSession
        // One accumulator per installed tap: queued blocks from a previous tap can never
        // interleave with this tap's counters (see the telemetry note above).
        var tapTelemetry = CaptureTelemetry()
        // One monitor per installed tap, captured by this tap's closure — the same
        // ownership as `tapTelemetry`. A fresh monitor per install holds by
        // construction: a queued block from an older tap can only ever feed the
        // older tap's monitor, never this one's cadence.
        let tapRateMonitor = CaptureRateMonitor()
        inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: nil) { [weak self] buf, when in
            guard let self else { return }
            let frameLength = Int(buf.frameLength)
            let nativeRate = buf.format.sampleRate

            let rawSamples: [Float]
            if let channelData = buf.floatChannelData {
                rawSamples = Array(UnsafeBufferPointer(start: channelData[0], count: frameLength))
            } else if let channelData = buf.int16ChannelData {
                // Simulator / Mac hardware often delivers Int16. Convert to float
                // normalized to [-1, 1] and warn once so the format is visible in logs.
                rawSamples = UnsafeBufferPointer(start: channelData[0], count: frameLength).map { Float($0) / Float(Int16.max) }
                if !formatWarningLogged {
                    formatWarningLogged = true
                    processingQueue.async {
                        FileLog.shared.addMessage("[VoicePipeline] Input format is Int16 (not Float32) — converting. Format: \(formatDescription)")
                    }
                }
            } else {
                // Unknown / unsupported format — log once and drop this buffer.
                if !formatWarningLogged {
                    formatWarningLogged = true
                    processingQueue.async {
                        FileLog.shared.addMessage("[VoicePipeline] Unsupported audio format — dropping buffers. Format: \(formatDescription)")
                    }
                }
                return
            }

            processingQueue.async { [weak self] in
                guard let self else { return }
                // The per-buffer conversion step, shared with the tests: the tap reads
                // the label and the host-time stamp and this decides which rate the
                // resampler treats as the source.
                let converted = self.convertBuffer(
                    rawSamples,
                    labeledRate: nativeRate,
                    hostTime: when.isHostTimeValid ? when.hostTime : 0,
                    monitor: tapRateMonitor
                )
                // Log first buffer to confirm tap is delivering audio
                if !self.energyLogged {
                    self.energyLogged = true
                    let maxVal = converted.max() ?? 0
                    let minVal = converted.min() ?? 0
                    FileLog.shared.addMessage("[VoicePipeline] First buffer: \(converted.count) samples, min=\(String(format: "%.6f", minVal)) max=\(String(format: "%.6f", maxVal))")
                    FileLog.shared.forceFlush()
                }
                let bufferRMS = CaptureTelemetry.rms(of: converted)
                tapTelemetry.record(rms: bufferRMS)
                if let onInputLevel = self.onInputLevel {
                    onInputLevel(bufferRMS)
                }
                if let report = tapTelemetry.takeReport(
                    now: Date(),
                    interval: Self.telemetryInterval
                ) {
                    FileLog.shared.addMessage(report)
                    // FORCE THE FLUSH. `FileLog` holds entries in memory until 100 accumulate
                    // (`bufferThreshold`), so a buffered line is invisible for minutes and is lost
                    // entirely if the process is terminated first. The whole point of this line is
                    // to be readable WHILE capture is running — a buffered diagnostic is no better
                    // than the silence it replaces. `First buffer` already forces its flush for
                    // exactly this reason.
                    FileLog.shared.forceFlush()
                }
                self.deliver(converted, when: when, tapSession: tapSessionCapturedAtInstall)
            }
        }
        tapInstalled = true

        registerInterruptionObservers()
        engine.prepare()
        try engine.start()
        FileLog.shared.addMessage("[VoicePipeline] Audio engine started (input: \(formatDescription) → \(sampleRate)Hz; session sampleRate \(session.currentSampleRate))")
    }

    /// `keepSession` leaves the audio session input-capable and active: the
    /// owner restarts capture and keeps the acquisition it made, so tearing
    /// the session down here would strip the route the restart still needs.
    func stop(keepSession: Bool) {
        removeInterruptionObservers()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
        if !keepSession {
            teardownSession()
        }
    }

    /// Observes the two notifications that kill the engine without any route
    /// change or user action. Registered while capture runs, so a notification
    /// from an older engine can never interrupt a session that is not
    /// capturing. Reported, not handled here: the owner owns the teardown and
    /// the restart rule, and one path (its `stop`) owns the engine.
    func registerInterruptionObservers() {
        removeInterruptionObservers()
        // Stamp each closure with THIS registration's session as a CONSTANT,
        // exactly as the tap is stamped at install (`tapSessionCapturedAtInstall`):
        // the engine sets `tapSession` before `start()`, so the value here is the
        // session whose engine we watch. Reading it at FIRE time would be an
        // unsynchronized cross-thread read that reports the REPLACING session
        // once a stop+restart has re-registered — the stale death would then
        // pass both session fences under the new identity. A closure only ever
        // reports the session it was registered for.
        let session = tapSession
        let center = NotificationCenter.default
        interruptionObservers = [
            center.addObserver(
                forName: NSNotification.Name.AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { [weak self] _ in
                self?.engineConfigurationDidChange(session: session)
            },
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.mediaServicesWereReset(session: session)
            },
        ]
    }

    func removeInterruptionObservers() {
        for token in interruptionObservers {
            NotificationCenter.default.removeObserver(token)
        }
        interruptionObservers = []
    }

    deinit {
        removeInterruptionObservers()
    }

    /// The engine was reconfigured under a live capture (the system stopped
    /// it). `session` is the registration stamp the delivering closure
    /// carries; the owner's session fences drop the report if a stop+restart
    /// has superseded that session. Not stopped here — the engine is dead
    /// either way; the report is what matters, and the owner's `stop` owns
    /// the engine.
    func engineConfigurationDidChange(session: Int) {
        FileLog.shared.addMessage("[VoicePipeline] engine configuration changed — capture interrupted")
        onCaptureInterrupted?("engine_configuration_change", session)
    }

    /// mediaserverd restarted: the shared session is invalidated (category,
    /// activation, taps all gone) and the engine is dead. The next capture
    /// start reconfigures the session through the normal path.
    func mediaServicesWereReset(session: Int) {
        FileLog.shared.addMessage("[VoicePipeline] media services were reset — capture interrupted")
        onCaptureInterrupted?("media_services_reset", session)
    }

    /// Ownership-aware session teardown. Restoring the playback-friendly category
    /// is always safe; deactivating is not — a session playback owns must be left
    /// active or the user's podcast stops. Playback ownership is re-read live here
    /// because it can begin while capture is running.
    func teardownSession() {
        session.restorePlaybackCategory()
        // Only a session capture itself activated may be deactivated. When
        // playback owns the shared session, deactivating it would stop the
        // user's podcast; leave it active. Ownership is re-read live here
        // because playback can begin while capture is running.
        guard !isPlaybackActive() else { return }
        try? session.setActive(false, notifyOthers: true)
    }

    /// Downsample from `from` Hz to `to` Hz using linear interpolation.
    private func resample(_ samples: [Float], from: Double, to: Double) -> [Float] {
        let outputCount = Int(Double(samples.count) * to / from)
        guard outputCount > 1 else { return [] }
        var result = [Float](repeating: 0, count: outputCount)
        for i in 0..<outputCount {
            let pos = Double(i) * (Double(samples.count) - 1) / Double(outputCount - 1)
            let idx = Int(pos)
            let frac = Float(pos - Double(idx))
            let a = samples[min(idx, samples.count - 1)]
            let b = samples[min(idx + 1, samples.count - 1)]
            result[i] = a + (b - a) * frac
        }
        return result
    }
}

extension NativeAudioCapture {
    /// The tap's per-buffer conversion step: label + stamp + frames → the
    /// samples delivered at 16 kHz. `CaptureRateMonitorTests` calls this exact
    /// function so the tests exercise the production wiring (rate decision and
    /// resample branch), not a copy of it.
    ///
    /// - Parameters:
    ///   - rawSamples: one buffer's samples at the buffer's own (possibly
    ///     mislabelled) rate.
    ///   - labeledRate: the rate the buffer's format claims.
    ///   - hostTime: the buffer's capture stamp; 0 when host time is invalid.
    ///   - monitor: the installed tap's monitor (one per tap install).
    /// - Returns: samples at `sampleRate` (16 kHz).
    func convertBuffer(
        _ rawSamples: [Float],
        labeledRate: Double,
        hostTime: UInt64,
        monitor: CaptureRateMonitor
    ) -> [Float] {
        let sourceRate = monitor.effectiveRate(
            frameCount: rawSamples.count,
            labeledRate: labeledRate,
            hostTime: hostTime
        )
        if abs(sourceRate - sampleRate) < 1 {
            return rawSamples
        }
        return resample(rawSamples, from: sourceRate, to: sampleRate)
    }
}
