import AVFoundation
import Combine
import Foundation
import PocketCastsUtils
import UIKit

/// Holds the system and local TTS engines and picks one per call. Callers
/// never choose: a `speak()` in a locally voiced language with the model
/// loaded goes to the local engine; everything else — other languages, model
/// not downloaded, not loaded, released, or a local failure for that
/// utterance — goes to the system engine. A local failure never blocks the
/// response: the same utterance is spoken by the system voice.
/// One started playback. Abstraction over AVAudioPlayer so tests can observe
/// admission, stops and completion; the default implementation wraps a real
/// player.
protocol LocalPlayingHandle: AnyObject {
    @discardableResult func play() -> Bool
    func stop()
    var isPlaying: Bool { get }
    var delegate: (any AVAudioPlayerDelegate)? { get set }
}

protocol LocalPlayerFactory: AnyObject {
    /// Returns nil when the audio cannot even be created (decode/format).
    func make(data: Data) -> LocalPlayingHandle?
}

final class AVAudioPlayerFactory: LocalPlayerFactory {
    init() {}
    func make(data: Data) -> LocalPlayingHandle? {
        guard let player = try? AVAudioPlayer(data: data) else { return nil }
        return AVAudioPlayingHandle(player: player)
    }
}

final class AVAudioPlayingHandle: LocalPlayingHandle {
    private let player: AVAudioPlayer
    init(player: AVAudioPlayer) { self.player = player }
    @discardableResult func play() -> Bool { player.play() }
    func stop() { player.stop() }
    var isPlaying: Bool { player.isPlaying }
    var delegate: (any AVAudioPlayerDelegate)? {
        get { player.delegate }
        set { player.delegate = newValue }
    }
}

@MainActor
final class RoutingTtsEngine: TtsEngineProtocol {
    private let system: TtsEngineProtocol
    private let localEngines: [LocalVoiceModel: LocalVoiceSpeaking]
    private let modelManager: TtsModelManager?
    /// Client-owned error lines, prefilled into the phrase cache after a load.
    private let prefillLineProvider: () -> [String]
    /// Shared generation counter for the supersede contract.
    private let generation = GenerationCounter()
    /// Playback completion gate: the exactly-once owner of the speak waiter.
    private var completion: PlaybackCompletion?
    /// The resident playback handle, if one is playing.
    private var currentPlayer: LocalPlayingHandle?
    /// Strong ref keeping the player's (weak) delegate alive through the wait.
    private var currentDelegate: PlaybackFinishDelegate?
    private let playerFactory: LocalPlayerFactory
    private var memoryWarningObserver: NSObjectProtocol?
    /// True once the recognition pipeline reached ModelsReady.
    private var recognitionReady = false
    /// Subscription to the model manager's verified-ready flag.
    private var readyCancellable: AnyCancellable?
    private var interruptionObserver: NSObjectProtocol?

    init(
        system: TtsEngineProtocol,
        localEngines: [LocalVoiceModel: LocalVoiceSpeaking],
        modelManager: TtsModelManager? = nil,
        prefillLineProvider: @escaping () -> [String] = { [] },
        playerFactory: LocalPlayerFactory = AVAudioPlayerFactory()
    ) {
        self.system = system
        self.localEngines = localEngines
        self.modelManager = modelManager
        self.prefillLineProvider = prefillLineProvider
        self.playerFactory = playerFactory
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.releaseLocalModel()
            }
        }
        if let modelManager {
            observeVerifiedReady(modelManager)
        }
        // Audio-session interruption: AVAudioPlayer does NOT call its finish
        // delegate on interruption, so the gate is settled here instead.
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] note in
            let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
            guard began else { return }
            Task { @MainActor [weak self] in
                self?.stopPlayback(reason: "interruption")
            }
        }
    }

    /// Combines the two readiness inputs and loads the local model when both
    /// hold — the production-wired absent → verified → local speech path.
    private func observeVerifiedReady(_ manager: TtsModelManager) {
        readyCancellable = manager.$verifiedReady
            .receive(on: DispatchQueue.main)
            .sink { [weak self] ready in
                guard let self else { return }
                if ready {
                    self.loadIfReady(verified: true)
                } else {
                    // Delete: drop the resident model so no local voice speaks
                    // from files the owner just removed.
                    Task { @MainActor [weak self] in await self?.releaseLocalModel() }
                }
            }
    }

    private func loadIfReady(verified: Bool) {
        guard recognitionReady, verified else { return }
        for (_, engine) in localEngines where engine.state == .unloaded || engine.state == .released {
            Task { [weak self] in
                let loaded = await engine.loadJoining()
                if loaded { self?.prefillAfterLoad(engine: engine) }
            }
        }
    }

    func loadEngineIfNeeded(_ engine: LocalVoiceSpeaking) async -> Bool {
        guard engine.state == .unloaded || engine.state == .released || engine.state == .loading else {
            return engine.state == .loaded
        }
        return await engine.loadJoining()
    }

    private func prefillAfterLoad(engine: LocalVoiceSpeaking) {
        let lines = prefillLineProvider()
        guard !lines.isEmpty else { return }
        engine.prefill(lines: lines, language: currentTemplateLanguage())
    }

    private func currentTemplateLanguage() -> String {
        Locale.current.language.languageCode?.identifier ?? "en"
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
    }

    /// The recognition pipeline reached `ModelsReady`: start the local voice
    /// model download when missing (never delaying ModelsReady) and, if the
    /// model is already verified on disk, load it. Voice control works on the
    /// system voice throughout the download; the verified-ready transition
    /// loads it without touching the recognition path.
    func recognitionModelsReady() {
        recognitionReady = true
        loadIfReady(verified: modelManager?.verifiedReady ?? false)
        guard modelManager != nil else { return }
        Task.detached(priority: .utility) { [weak self] in
            _ = await self?.modelManager?.ensureSupertonicModel()
        }
    }

    func warmUp(language: String) async {
        await system.warmUp(language: language)
        // The local model loads ONLY from the ready transition (recognition
        // ready + verified on disk) — never before, so a first install can
        // never strand the engine in a sticky state.
        guard recognitionReady,
              let engine = engine(for: language),
              engine.state == .unloaded,
              modelManager?.verifiedReady == true else { return }
        let loaded = await engine.loadJoining()
        if loaded { prefillAfterLoad(engine: engine) }
    }

    func speak(text: String, language: String) async {
        // CANCELLATION FIRST, before every branch: a cancelled caller gets
        // neither engine — including the unsupported-language system path.
        if Task.isCancelled { return }
        let jobGeneration = generation.bump()
        // A newer speak retires ANY resident playback itself — local and
        // system — no separate cancel is needed, and the old waiter settles
        // before we generate.
        stopPlayback(reason: "superseded-by-new-speak")
        system.cancel()
        guard let engine = engine(for: language) else {
            await system.speak(text: text, language: language)
            return
        }

        // The utterance's release baseline, taken at admission: a release
        // landing after this point makes the utterance released, and released
        // audio never plays — the verdict is re-checked at playback admission.
        let releaseBaseline = engine.currentReleaseEpoch
        let released = { [weak engine] in engine?.isReleased(since: releaseBaseline) ?? true }
        // Swift task cancellation: a cancelled caller gets neither engine
        // and no fallback.
        func cancelled() -> Bool { Task.isCancelled }

        // First use (or reload after a release): load before speaking. A load
        // failure — missing assets or native error — hands THIS utterance to
        // the system voice and stays retryable.
        if engine.state != .loaded {
            // Load admission lives INSIDE the engine actor: while a delete
            // runs the load is refused, and a load already running is joined
            // by the delete, so native init never outlives it.
            let loaded = await engine.loadJoining()
            guard generation.value == jobGeneration, !cancelled() else { return }
            if !loaded {
                await system.speak(text: text, language: language)
                return
            }
            prefillAfterLoad(engine: engine)
        }

        // The C generation callback polls this verdict too, so a released or
        // superseded job stops synthesizing and caches nothing.
        guard let speech = await engine.generate(text: text, language: language, isSuperseded: { [generation, released] in
            generation.value != jobGeneration || released()
        }) else {
            // Verdict for a nil result: superseded or caller-cancelled
            // does nothing; released-and-current and a genuine failure hand
            // the utterance to the system voice.
            if generation.value == jobGeneration, !cancelled() {
                await system.speak(text: text, language: language)
            }
            return
        }
        // PLAYBACK ADMISSION, same verdict: superseded or caller-cancelled
        // suppresses; a release after generation but before admission means
        // released audio must not play — released-and-current falls back.
        guard generation.value == jobGeneration, !cancelled() else { return }
        if released() {
            await system.speak(text: text, language: language)
            return
        }

        // Real playback failure is a failed utterance, not a silent success:
        // hand it to the system voice while this generation is still current.
        let played = await play(speech, engine: engine, releaseBaseline: releaseBaseline)
        if !played, generation.value == jobGeneration, !cancelled() {
            await system.speak(text: text, language: language)
        }
    }

    func cancel() {
        generation.bump()
        stopPlayback(reason: "cancel")
        system.cancel()
    }

    func releaseEngine() {
        Task { @MainActor [weak self] in await self?.releaseLocalModel() }
        stopPlayback(reason: "release")
        system.releaseEngine()
    }

    /// Stops resident playback and settles its gate exactly once. Idempotent:
    /// clears state only while it is still THIS gate's turn.
    private func stopPlayback(reason: String) {
        currentPlayer?.stop()
        currentPlayer = nil
        currentDelegate = nil
        // A stop/interruption is not an utterance failure: record success.
        completion?.finish(successfully: true, reason: reason)
        completion = nil
    }

    /// Voice-control stop, Settings delete, or a memory warning: the resident
    /// model leaves memory; the system voice speaks until the next load (next
    /// verified-ready, or the next `speak()` in its languages).
    func releaseLocalModel() async {
        // REVOKE FIRST: a speak already generating would otherwise pass its
        // release checks while this call is suspended in releaseModel and
        // then start audio as the bytes go. Bumping the epoch here makes it
        // `released` at playback admission; then stop resident playback and
        // release the model.
        for (_, engine) in localEngines {
            engine.revokeForRelease()
        }
        stopPlayback(reason: "release")
        // Unconditional: a load may be queued behind this call even when the
        // engine still reads unloaded; releaseModel revokes it by epoch.
        for (_, engine) in localEngines {
            await engine.releaseModel()
        }
        // A speak that started playing between the revoke and the stop is
        // retired here too, so no audio outlives the release.
        stopPlayback(reason: "release")
    }

    private func engine(for language: String) -> LocalVoiceSpeaking? {
        guard let model = LocalVoiceCatalog.model(for: language) else { return nil }
        return localEngines[model]
    }

    // MARK: - Playback

    /// Plays generated samples on the shared audio session. The renderer has
    /// already ducked playback; this await returns exactly once — on finish,
    /// on cancel/stop, or on a start failure (`play()` returning false) — and
    /// never leaves a waiter or ducking behind.
    /// Plays generated samples; returns true when playback ran through its
    /// terminal path successfully, false on any start/decode failure. A false
    /// return makes the utterance failed and the caller falls back.
    private func play(_ speech: GeneratedSpeech, engine: LocalVoiceSpeaking, releaseBaseline: UInt64) async -> Bool {
        let data = Self.wavData(samples: speech.samples, sampleRate: speech.sampleRate)
        guard let handle = playerFactory.make(data: data) else {
            FileLog.shared.addMessage("[VoicePipeline] Local voice playback failed to start")
            return false
        }
        let gate = PlaybackCompletion()
        completion = gate
        currentPlayer = handle
        // The delegate is weak on the player: THIS strong reference must live
        // through the whole wait or the finish callback never fires.
        let delegate = PlaybackFinishDelegate { [gate] flag in
            // A finish that reports failure is a failed utterance. The gate
            // records the terminal outcome exactly once; late or conflicting
            // callbacks cannot change it.
            gate.finish(successfully: flag, reason: flag ? "finish" : "finish-failed")
        }
        currentDelegate = delegate
        handle.delegate = delegate
        // THE start decision: the release check and play() run under the
        // engine's slot lock, so a release cannot land between the check and
        // the audio starting. play() can still fail synchronously (route
        // lost, format error): the failed outcome settles the gate here.
        let started = engine.playAdmitting(releaseBaseline: releaseBaseline) { handle.play() }
        if !started {
            FileLog.shared.addMessage("[VoicePipeline] Local voice playback refused at admission or failed to start")
            gate.finish(successfully: false, reason: "play-refused")
        }
        await gate.wait()
        // Only the gate that is still current clears shared state; an older
        // waiter resumed by a replacement must not clobber the new one.
        guard completion === gate else { return gate.outcome ?? true }
        currentPlayer = nil
        currentDelegate = nil
        completion = nil
        return gate.outcome ?? false
    }

    /// Exactly-once completion for finish, stop, interruption and failure.
    /// The TERMINAL OUTCOME lives here: the first callback to finish() wins
    /// and every later one is a no-op, so a late delegate callback can never
    /// flip a settled result.
    private final class PlaybackCompletion {
        private let lock = NSLock()
        private var continuations: [CheckedContinuation<Void, Never>] = []
        private var settled = false
        private var succeeded = false

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if settled {
                    lock.unlock()
                    continuation.resume()
                } else {
                    continuations.append(continuation)
                    lock.unlock()
                }
            }
        }

        /// Records the terminal outcome exactly once. Returns false when the
        /// gate was already settled (the caller lost the race).
        @discardableResult
        func finish(successfully: Bool, reason: String) -> Bool {
            lock.lock()
            guard !settled else {
                lock.unlock()
                return false
            }
            settled = true
            succeeded = successfully
            let pending = continuations
            continuations = []
            lock.unlock()
            FileLog.shared.addMessage("[VoicePipeline] Local voice playback ended (\(reason))")
            for continuation in pending {
                continuation.resume()
            }
            return true
        }

        /// nil until settled.
        var outcome: Bool? {
            lock.lock(); defer { lock.unlock() }
            return settled ? succeeded : nil
        }
    }

    /// AVAudioPlayerDelegate wrapper feeding the completion gate.
    final class PlaybackFinishDelegate: NSObject, AVAudioPlayerDelegate {
        let onFinish: (Bool) -> Void
        init(onFinish: @escaping (Bool) -> Void) { self.onFinish = onFinish }

        func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { onFinish(flag) }
        func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) { onFinish(false) }
    }

    /// Little-endian mono PCM16 WAV around the generated samples.
    nonisolated static func wavData(samples: [Float], sampleRate: Int) -> Data {
        var data = Data()
        let dataSize = samples.count * 2
        func append32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        append32(UInt32(36 + dataSize))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append32(16)
        append16(1) // PCM
        append16(1) // mono
        append32(UInt32(sampleRate))
        append32(UInt32(sampleRate * 2))
        append16(2) // block align
        append16(16) // bits per sample
        data.append(contentsOf: Array("data".utf8))
        append32(UInt32(dataSize))
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            append16(UInt16(bitPattern: Int16(clamped * 32767.0)))
        }
        return data
    }
}

/// Thread-safe generation counter for the supersede contract.
final class GenerationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt64 = 0

    @discardableResult
    func bump() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        current &+= 1
        return current
    }

    var value: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return current
    }
}
