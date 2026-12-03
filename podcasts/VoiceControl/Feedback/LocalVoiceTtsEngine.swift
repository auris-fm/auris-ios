import AVFoundation
import Foundation
import PocketCastsUtils

/// Languages the local voice covers, matched on the primary subtag. The
/// Chinese model is a future release: `zh`/`yue` map to it once its model
/// directory exists; until then the routing engine falls back to the system
/// voice for those tags.
enum LocalVoiceCatalog {
    static let supertonicLanguages: Set<String> = ["en", "de", "es", "fr", "ja", "ko"]

    /// The local model that serves `language` (primary subtag), or nil when
    /// no local model covers it.
    static func model(for language: String) -> LocalVoiceModel? {
        let subtag = language.split(separator: "-").first.map(String.init)?.lowercased() ?? language.lowercased()
        if supertonicLanguages.contains(subtag) { return .supertonic }
        // Chinese aliases resolve to the (future) Chinese model; the routing
        // engine treats an absent model exactly like an unsupported language.
        switch subtag {
        case "zh", "cmn", "yue":
            return .chinese
        default:
            return nil
        }
    }
}

enum LocalVoiceModel: String {
    case supertonic
    case chinese
}

/// One generated phrase held by the cache.
struct CachedPhrase {
    let samples: [Float]
    let sampleRate: Int
    var bytes: Int { samples.count * MemoryLayout<Float>.size }
}

/// LRU phrase cache keyed by (model, speaker, language, text), bounded to
/// 4 MB of sample bytes, least recently used out first. Not thread-safe by
/// itself — the owning serial queue serializes access.
final class PhraseCache {
    private struct Node {
        let key: String
        let value: CachedPhrase
        var prev: Int = -1
        var next: Int = -1
    }

    private let capacityBytes: Int
    private var nodes: [Int: Node] = [:]
    private var keys: [String: Int] = [:]
    private var head = -1 // most recent
    private var tail = -1 // least recent
    private var nextId = 0
    private(set) var totalBytes = 0

    init(capacityBytes: Int = 4 * 1024 * 1024) {
        self.capacityBytes = capacityBytes
    }

    func get(model: String, speaker: Int, language: String, text: String) -> CachedPhrase? {
        let key = cacheKey(model: model, speaker: speaker, language: language, text: text)
        guard let id = keys[key] else { return nil }
        moveToHead(id)
        return nodes[id]?.value
    }

    func put(model: String, speaker: Int, language: String, text: String, value: CachedPhrase) {
        let key = cacheKey(model: model, speaker: speaker, language: language, text: text)
        if let existing = keys[key] {
            remove(existing)
        }
        // A phrase bigger than the whole cache is not cached at all.
        guard value.bytes <= capacityBytes else { return }
        while totalBytes + value.bytes > capacityBytes, tail != -1 {
            evictTail()
        }
        insert(key: key, value: value)
    }

    func removeAll() {
        nodes.removeAll()
        keys.removeAll()
        head = -1
        tail = -1
        totalBytes = 0
    }

    var count: Int { nodes.count }

    private func cacheKey(model: String, speaker: Int, language: String, text: String) -> String {
        "\(model)\u{1}\(speaker)\u{1}\(language)\u{1}\(text)"
    }

    private func insert(key: String, value: CachedPhrase) {
        let id = nextId
        nextId += 1
        nodes[id] = Node(key: key, value: value, prev: -1, next: head)
        if head != -1 { nodes[head]?.prev = id }
        head = id
        if tail == -1 { tail = id }
        keys[key] = id
        totalBytes += value.bytes
    }

    private func remove(_ id: Int) {
        guard let node = nodes.removeValue(forKey: id) else { return }
        keys.removeValue(forKey: node.key)
        totalBytes -= node.value.bytes
        if node.prev != -1 { nodes[node.prev]?.next = node.next } else { head = node.next }
        if node.next != -1 { nodes[node.next]?.prev = node.prev } else { tail = node.prev }
    }

    private func moveToHead(_ id: Int) {
        guard head != id, let node = nodes[id] else { return }
        if node.prev != -1 { nodes[node.prev]?.next = node.next } else { head = node.next }
        if node.next != -1 { nodes[node.next]?.prev = node.prev } else { tail = node.prev }
        nodes[id] = Node(key: node.key, value: node.value, prev: -1, next: head)
        if head != -1 { nodes[head]?.prev = id }
        head = id
        if tail == -1 { tail = id }
    }

    private func evictTail() {
        guard tail != -1 else { return }
        remove(tail)
    }
}

/// Generation result handed to the player.
struct GeneratedSpeech {
    let samples: [Float]
    let sampleRate: Int
    /// true when the audio came from the phrase cache (start ≈ instant).
    let fromCache: Bool
}

/// Protocol for testability: everything the routing engine needs from the
/// local engine, with model identity so a swap on language change is visible.
protocol LocalVoiceSpeaking: AnyObject {
    /// Current model state. Safe from any thread.
    var state: LocalVoiceEngineState { get }
    /// The model this engine would load, used to detect a language-driven swap.
    var model: LocalVoiceModel? { get }

    /// Loads the model off the calling thread. Returns false on failure —
    /// the caller falls back to the system voice for the utterance that hit
    /// it. Missing assets and native-init failures are both retryable: the
    /// next load attempt runs again.
    func load() async -> Bool
    /// Generates or cache-fetches audio. `isSuperseded` is checked at job
    /// admission, through the generation progress callback, and AGAIN before
    /// the result is cached; a superseded job returns nil, caches nothing,
    /// and never plays.
    func generate(text: String, language: String, isSuperseded: @escaping () -> Bool) async -> GeneratedSpeech?
    /// Releases the resident model and evicts its cache entries. Ordered on
    /// the same serial queue that owns the native handle; a load in flight is
    /// revoked at its post-init install check.
    func releaseModel()
    /// Warms the fixed confirmation lines into the cache. One phrase runs at
    /// a time BEHIND speech: each phrase checks for pending speech before it
    /// starts, and a speak() admitted while a prefill phrase generates stops
    /// it through the same supersession path.
    func prefill(lines: [String], language: String)
}

enum LocalVoiceEngineState: Equatable {
    case unloaded
    case loading
    case loaded
    case released
}

/// The Supertonic 3 engine: sherpa-onnx `OfflineTts` behind a load/generate/
/// release lifecycle. ONE serial queue owns every native interaction — load,
/// install, generate, release — so the handle is created, used and destroyed
/// on that queue alone. Speech takes the slot; prefill runs one phrase at a
/// time behind it and checks for pending speech before starting each phrase.
final class LocalVoiceTtsEngine: LocalVoiceSpeaking {
    /// Fixed speaker — a constant in each app, same ID on every platform.
    static let speakerID = 0
    private static let numThreads = 2
    private static let cacheCapacityBytes = 4 * 1024 * 1024

    let model: LocalVoiceModel?
    private let modelDirectoryProvider: () -> URL?
    /// The one queue that touches native TTS state, in order.
    private let nativeQueue: DispatchQueue
    private var wrapper: SherpaOnnxOfflineTtsWrapper?
    /// Revocation counter: bumped by releaseModel BEFORE it enqueues its own
    /// cleanup, so a load finishing after the release call observes the bump.
    private let revocation = GenerationCounter()
    /// The speech slot. Only speech generation bumps this; a prefill phrase
    /// started while a speech ticket is newer than its own start yields.
    private let speechSlot = GenerationCounter()
    /// Lock-protected state mirror, readable from any thread.
    private let stateLock = NSLock()
    private var stateValue: LocalVoiceEngineState = .unloaded
    private let cache = PhraseCache()

    init(model: LocalVoiceModel,
         modelDirectoryProvider: @escaping () -> URL?,
         nativeQueue: DispatchQueue = DispatchQueue(label: "auris.voice.tts.native", qos: .userInitiated)) {
        self.model = model
        self.modelDirectoryProvider = modelDirectoryProvider
        self.nativeQueue = nativeQueue
    }

    var state: LocalVoiceEngineState {
        stateLock.lock(); defer { stateLock.unlock() }
        return stateValue
    }

    private func setState(_ new: LocalVoiceEngineState) {
        stateLock.lock()
        stateValue = new
        stateLock.unlock()
    }

    func load() async -> Bool {
        await withCheckedContinuation { continuation in
            nativeQueue.async { [weak self] in
                guard let self else { continuation.resume(returning: false); return }
                continuation.resume(returning: self.loadOnQueue())
            }
        }
    }

    /// Runs on nativeQueue only.
    private func loadOnQueue() -> Bool {
        if state == .loaded { return true }
        if state == .loading { return false } // unreachable off this queue, kept as a guard
        // `.unloaded` and `.released` load here; native-init failure is
        // retryable — the next attempt runs again from scratch.
        guard let dir = modelDirectoryProvider() else {
            // Missing assets are NOT a failed state: stay unloaded so a later
            // verified-ready transition or speak() retries.
            setState(.unloaded)
            return false
        }
        setState(.loading)
        let myRevocation = revocation.value
        // The native init is synchronous and seconds-scale; it blocks this
        // queue, which is the lifetime contract: no generate, release or
        // second load can interleave. A release called while this runs
        // bumps `revocation` and enqueues behind us — the check below
        // revokes the install once the init returns.
        let created = Self.createWrapper(directory: dir)
        guard revocation.value == myRevocation else {
            // Released during init: the handle is destroyed by deinit as this
            // frame leaves scope; it never installs.
            setState(.released)
            FileLog.shared.addMessage("[VoicePipeline] Local voice load revoked (release won)")
            return false
        }
        guard created.tts != nil else {
            setState(.unloaded)
            FileLog.shared.addMessage("[VoicePipeline] Local voice model FAILED to load")
            return false
        }
        wrapper = created
        setState(.loaded)
        FileLog.shared.addMessage("[VoicePipeline] Local voice model loaded")
        return true
    }

    /// Synchronous native init. nativeQueue only.
    private static func createWrapper(directory: URL) -> SherpaOnnxOfflineTtsWrapper {
        let supertonic = sherpaOnnxOfflineTtsSupertonicModelConfig(
            durationPredictor: directory.appendingPathComponent("duration_predictor.int8.onnx").path,
            textEncoder: directory.appendingPathComponent("text_encoder.int8.onnx").path,
            vectorEstimator: directory.appendingPathComponent("vector_estimator.int8.onnx").path,
            vocoder: directory.appendingPathComponent("vocoder.int8.onnx").path,
            ttsJson: directory.appendingPathComponent("tts.json").path,
            unicodeIndexer: directory.appendingPathComponent("unicode_indexer.bin").path,
            voiceStyle: directory.appendingPathComponent("voice.bin").path
        )
        let modelConfig = sherpaOnnxOfflineTtsModelConfig(numThreads: numThreads, supertonic: supertonic)
        let config = sherpaOnnxOfflineTtsConfig(model: modelConfig)
        return withUnsafePointer(to: config) { pointer in
            SherpaOnnxOfflineTtsWrapper(config: pointer)
        }
    }

    func generate(text: String, language: String, isSuperseded: @escaping () -> Bool) async -> GeneratedSpeech? {
        // SPEECH takes the slot: only this entry point moves the speech slot
        // forward, so prefill phrases queued behind it observe a moved slot
        // and yield instead of running ahead of speech.
        let ticket = speechSlot.bump()
        return await withCheckedContinuation { continuation in
            nativeQueue.async { [weak self] in
                guard let self else { continuation.resume(returning: nil); return }
                continuation.resume(returning: self.generateOnQueue(text: text, language: language, ticket: ticket, baseline: nil, isSuperseded: isSuperseded))
            }
        }
    }

    /// Runs on nativeQueue only. `baseline` is a prefill phrase's speech-slot
    /// snapshot taken at ENQUEUE time on the caller's thread: a speak admitted
    /// after the phrase queued has moved the slot past it, and the phrase
    /// yields before any native work. Speech jobs pass nil.
    private func generateOnQueue(text: String, language: String, ticket: UInt64, baseline: UInt64?, isSuperseded: @escaping () -> Bool) -> GeneratedSpeech? {
        guard state == .loaded, wrapper != nil else { return nil }
        let modelKey = model?.rawValue ?? "unknown"
        let speaker = Self.speakerID
        if let cached = cache.get(model: modelKey, speaker: speaker, language: language, text: text) {
            return GeneratedSpeech(samples: cached.samples, sampleRate: cached.sampleRate, fromCache: true)
        }
        // Admission, BEFORE native work: speech yields to its caller's
        // supersede check; prefill yields when the slot moved after enqueue.
        if let baseline {
            guard speechSlot.value == baseline else { return nil }
        } else {
            guard !isSuperseded() else { return nil }
        }

        // The progress callback fires per generated chunk; returning 0 stops
        // generation. Otherwise the job runs to completion. The context box is
        // retained for the whole call and released after it returns.
        let box = SupersededBox(check: isSuperseded)
        let resident = wrapper!
        let audio = resident.generateWithCallbackWithArg(
            text: text,
            callback: { _, _, rawArg in
                let context = Unmanaged<SupersededBox>.fromOpaque(rawArg!).takeUnretainedValue()
                return context.isSuperseded() ? 0 : 1
            },
            arg: Unmanaged.passRetained(box).toOpaque(),
            sid: speaker
        )
        Unmanaged.passUnretained(box).release()

        guard audio.n > 0, audio.sampleRate > 0 else { return nil }
        let samples = audio.samples
        let sampleRate = Int(audio.sampleRate)
        // Publication, AGAIN: a job superseded while generating (speech: the
        // caller's check; prefill: a speak admitted after enqueue) discards
        // its audio entirely — never cached, never played.
        if let baseline {
            guard speechSlot.value == baseline else { return nil }
        } else {
            guard !isSuperseded() else { return nil }
        }
        cache.put(model: modelKey, speaker: speaker, language: language, text: text,
                  value: CachedPhrase(samples: samples, sampleRate: sampleRate))
        return GeneratedSpeech(samples: samples, sampleRate: sampleRate, fromCache: false)
    }

    func prefill(lines: [String], language: String) {
        // Each phrase runs as its own job on nativeQueue, one at a time behind
        // speech. The baseline is the speech slot AT ENQUEUE, captured on the
        // caller's thread — a queued phrase never adopts a slot a later speak
        // opened. The job re-checks the baseline before native work and again
        // before publication, so any speak admitted meanwhile stops it. No
        // prefill path ever bumps the slot.
        for line in lines {
            let baseline = speechSlot.value
            nativeQueue.async { [weak self] in
                guard let self else { return }
                _ = self.generateOnQueue(text: line, language: language, ticket: baseline, baseline: baseline, isSuperseded: { false })
            }
        }
    }

    func releaseModel() {
        // Bump BEFORE enqueueing so any load whose native init is still
        // running observes the revocation at its post-init install check.
        revocation.bump()
        nativeQueue.async { [weak self] in
            guard let self else { return }
            self.wrapper = nil
            self.cache.removeAll()
            self.setState(.released)
            FileLog.shared.addMessage("[VoicePipeline] Local voice model released")
        }
    }
}

/// Boxes the supersede check so the C callback can reach it through its
/// raw pointer without capturing Swift context.
private final class SupersededBox: @unchecked Sendable {
    private let check: () -> Bool
    init(check: @escaping () -> Bool) { self.check = check }
    func isSuperseded() -> Bool { check() }
}
