import AVFoundation
import Foundation
import PocketCastsUtils

/// Holds the system and local TTS engines and picks one per call. Callers
/// never choose: a `speak()` in a locally voiced language with the model
/// loaded goes to the local engine; everything else — other languages, model
/// not downloaded, not loaded, released, failed, or a local failure for that
/// utterance — goes to the system engine. A local failure never blocks the
/// response: the same utterance is spoken by the system voice.
@MainActor
final class RoutingTtsEngine: TtsEngineProtocol {
    private let system: TtsEngineProtocol
    private let localEngines: [LocalVoiceModel: LocalVoiceSpeaking]
    private let modelManager: TtsModelManager?
    /// Client-owned error lines, prefilled into the phrase cache after a load.
    private let prefillLineProvider: () -> [String]
    /// Shared generation counter, touched from main and from the generation
    /// worker's supersede check, so a plain lock beats actor hops.
    private let generation = GenerationCounter()
    /// Playback delegates kept alive until their player finishes.
    private var playbackDelegates: [PlaybackFinishDelegate] = []
    /// The utterance currently playing; cancel() stops it.
    private var currentPlayer: AVAudioPlayer?
    private var memoryWarningObserver: NSObjectProtocol?

    init(
        system: TtsEngineProtocol,
        localEngines: [LocalVoiceModel: LocalVoiceSpeaking],
        modelManager: TtsModelManager? = nil,
        prefillLineProvider: @escaping () -> [String] = { [] }
    ) {
        self.system = system
        self.localEngines = localEngines
        self.modelManager = modelManager
        self.prefillLineProvider = prefillLineProvider
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.releaseLocalModel()
            }
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    /// The recognition pipeline reached `ModelsReady`: start the local voice
    /// model download when missing (never delaying ModelsReady). Voice control
    /// works on the system voice throughout the download.
    func recognitionModelsReady() {
        guard modelManager != nil else { return }
        Task.detached(priority: .utility) { [weak self] in
            _ = await self?.modelManager?.ensureSupertonicModel()
        }
    }

    func warmUp(language: String) async {
        await system.warmUp(language: language)
        // Load the local model before the first spoken line when its files are
        // on disk. The load itself runs off the main thread inside the engine.
        guard let engine = engine(for: language), engine.state == .unloaded else { return }
        await loadAndPrefill(engine: engine, language: language)
    }

    func speak(text: String, language: String) async {
        let jobGeneration = generation.bump()
        guard let engine = engine(for: language) else {
            await system.speak(text: text, language: language)
            return
        }

        // First use of an unloaded model: load before speaking (transparent to
        // the caller — the system-voice contract covers a failed load only).
        if engine.state == .unloaded || engine.state == .loading || engine.state == .released {
            let loaded = await engine.load()
            guard generation.value == jobGeneration else { return }
            if !loaded {
                await system.speak(text: text, language: language)
                return
            }
            // First load through this path: warm the fixed lines too.
            let lines = prefillLineProvider()
            if !lines.isEmpty { engine.prefill(lines: lines, language: language) }
        }
        guard engine.state == .loaded else {
            await system.speak(text: text, language: language)
            return
        }

        guard let speech = await engine.generate(text: text, language: language, isSuperseded: { [generation] in
            generation.value != jobGeneration
        }) else {
            // A superseded job produces no audio and never falls back; a failed
            // non-superseded generation hands this utterance to the system voice.
            if generation.value == jobGeneration {
                await system.speak(text: text, language: language)
            }
            return
        }
        guard generation.value == jobGeneration else { return }

        await play(speech)
    }

    func cancel() {
        generation.bump()
        // Stop local playback now: stop() triggers the player delegate with
        // success=false, which resumes the speak() waiter, so the superseded
        // utterance ends immediately and the replacement render can start.
        currentPlayer?.stop()
        currentPlayer = nil
        system.cancel()
    }

    func releaseEngine() {
        releaseLocalModel()
        system.releaseEngine()
    }

    /// Voice-control stop, Settings delete, or a memory warning: the resident
    /// model leaves memory; the system voice speaks until the next load (next
    /// `ModelsReady`, or the next `speak()` in its languages).
    func releaseLocalModel() {
        for (_, engine) in localEngines where engine.state == .loaded || engine.state == .loading {
            engine.releaseModel()
        }
    }

    private func engine(for language: String) -> LocalVoiceSpeaking? {
        guard let model = LocalVoiceCatalog.model(for: language) else { return nil }
        return localEngines[model]
    }

    private func loadAndPrefill(engine: LocalVoiceSpeaking, language: String) async {
        let loaded = await engine.load()
        guard loaded, engine.state == .loaded else { return }
        let lines = prefillLineProvider()
        guard !lines.isEmpty else { return }
        engine.prefill(lines: lines, language: language)
    }

    // MARK: - Playback

    /// Plays generated samples on the shared audio session. The renderer has
    /// already ducked playback; this await returns when playback completes.
    private func play(_ speech: GeneratedSpeech) async {
        let data = Self.wavData(samples: speech.samples, sampleRate: speech.sampleRate)
        guard let player = try? AVAudioPlayer(data: data) else {
            FileLog.shared.addMessage("[VoicePipeline] Local voice playback failed to start")
            return
        }
        currentPlayer = player
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            var registered: PlaybackFinishDelegate?
            let delegate = PlaybackFinishDelegate { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, let registered else { return }
                    self.playbackDelegates.removeAll { $0 === registered }
                    if self.currentPlayer === registered.player { self.currentPlayer = nil }
                }
                cont.resume()
            }
            registered = delegate
            delegate.player = player
            playbackDelegates.append(delegate)
            player.delegate = delegate
            player.play()
        }
    }

    /// AVAudioPlayerDelegate wrapper resuming the speak() waiter.
    final class PlaybackFinishDelegate: NSObject, AVAudioPlayerDelegate {
        private let onFinish: () -> Void
        /// The player this delegate serves, so cancel() can clear the current one.
        weak var player: AVAudioPlayer?
        init(onFinish: @escaping () -> Void) { self.onFinish = onFinish }

        func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { onFinish() }
        func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) { onFinish() }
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
