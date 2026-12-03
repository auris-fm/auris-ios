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
        let detached = Node(key: node.key, value: node.value, prev: -1, next: node.next)
        // Unlink first, then relink at the head.
        if node.prev != -1 { nodes[node.prev]?.next = node.next } else { head = node.next }
        if node.next != -1 { nodes[node.next]?.prev = node.prev } else { tail = node.prev }
        nodes[id] = Node(key: detached.key, value: detached.value, prev: -1, next: head)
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
    /// Current model state.
    var state: LocalVoiceEngineState { get }
    /// The model this engine would load, used to detect a language-driven swap.
    var model: LocalVoiceModel? { get }

    /// Loads the model off the calling thread. Returns false on failure
    /// (missing files, native init error) — the caller falls back to the
    /// system voice for the utterance that hit it.
    func load() async -> Bool
    /// Generates or cache-fetches audio. `isSuperseded` is checked at job
    /// admission (before the worker picks the job up) and through the
    /// generation progress callback; a superseded job returns nil and its
    /// audio never plays.
    func generate(text: String, language: String, isSuperseded: @escaping () -> Bool) async -> GeneratedSpeech?
    /// Releases the resident model and evicts its cache entries. Revokes any
    /// load in flight on the same serial queue that owns the native handle.
    func releaseModel()
    /// Warms the fixed confirmation lines into the cache in the background,
    /// one phrase per task so a real speak() overtakes them.
    func prefill(lines: [String], language: String)
}

enum LocalVoiceEngineState: Equatable {
    case unloaded
    case loading
    case loaded
    case failed
    case released
}

/// The Supertonic 3 engine: sherpa-onnx `OfflineTts` behind a load/generate/
/// release lifecycle. ONE serial queue owns every native interaction — load,
/// install, generate, release — so the native handle is created, used and
/// destroyed on that queue alone, never during a competing operation, and a
/// release or delete revokes any load in flight. One phrase per job; the
/// newest speak() supersedes older queued work at admission.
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
    /// Monotonic handle generation: bumped by releaseModel so a load finishing
    /// after a release can tell it was revoked.
    private var handleGeneration: UInt64 = 0
    private(set) var state: LocalVoiceEngineState = .unloaded
    private let cache = PhraseCache()
    /// Job admission: the newest speak() bumps this; older queued jobs check
    /// their ticket before starting and during generation.
    private let admission = GenerationCounter()

    init(model: LocalVoiceModel,
         modelDirectoryProvider: @escaping () -> URL?,
         nativeQueue: DispatchQueue = DispatchQueue(label: "auris.voice.tts.native", qos: .userInitiated)) {
        self.model = model
        self.modelDirectoryProvider = modelDirectoryProvider
        self.nativeQueue = nativeQueue
    }

    func load() async -> Bool {
        let ticket = admission.bump()
        return await withCheckedContinuation { continuation in
            nativeQueue.async { [weak self] in
                guard let self else { continuation.resume(returning: false); return }
                continuation.resume(returning: self.loadOnQueue(ticket: ticket))
            }
        }
    }

    /// Runs on nativeQueue only.
    private func loadOnQueue(ticket: UInt64) -> Bool {
        if state == .loaded { return true }
        // `.released` reloads here: the next speak() after a release re-loads.
        // A queued load while another is mid-init waits on this serial queue
        // and then sees the settled state.
        if state == .loading { return false }
        if state == .failed { return false }
        guard let dir = modelDirectoryProvider() else {
            state = .failed
            return false
        }
        state = .loading
        let myHandle = handleGeneration
        // The native init is synchronous and seconds-scale; it blocks this
        // queue, which is exactly the serialization the lifetime contract
        // wants: no generate, release or second load can interleave.
        let created = Self.createWrapper(directory: dir)
        guard admission.value == ticket, handleGeneration == myHandle else {
            // A release (or a superseding load) revoked this load while the
            // native init ran: the handle is destroyed by deinit as it leaves scope.
            state = .released
            FileLog.shared.addMessage("[VoicePipeline] Local voice load revoked (release won)")
            return false
        }
        guard created.tts != nil else {
            state = .failed
            FileLog.shared.addMessage("[VoicePipeline] Local voice model FAILED to load")
            return false
        }
        wrapper = created
        state = .loaded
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
        let ticket = admission.bump()
        return await withCheckedContinuation { continuation in
            nativeQueue.async { [weak self] in
                guard let self else { continuation.resume(returning: nil); return }
                continuation.resume(returning: self.generateOnQueue(text: text, language: language, ticket: ticket, isSuperseded: isSuperseded))
            }
        }
    }

    /// Runs on nativeQueue only.
    private func generateOnQueue(text: String, language: String, ticket: UInt64, isSuperseded: @escaping () -> Bool) -> GeneratedSpeech? {
        guard state == .loaded, let wrapper else { return nil }
        let modelKey = model?.rawValue ?? "unknown"
        let speaker = Self.speakerID
        if let cached = cache.get(model: modelKey, speaker: speaker, language: language, text: text) {
            return GeneratedSpeech(samples: cached.samples, sampleRate: cached.sampleRate, fromCache: true)
        }
        // Supersession at admission: a newer job (or a cancel) already bumped
        // the counter past this ticket, so this job starts nothing.
        guard admission.value == ticket, !isSuperseded() else { return nil }

        // The progress callback fires per generated chunk; returning 0 stops
        // generation. Otherwise the job runs to completion.
        let audio = wrapper.generateWithCallbackWithArg(
            text: text,
            callback: { _, _, rawArg in
                let box = Unmanaged<SupersededBox>.fromOpaque(rawArg!).takeUnretainedValue()
                return box.isSuperseded() ? 0 : 1
            },
            arg: Unmanaged.passUnretained(SupersededBox(check: isSuperseded)).toOpaque(),
            sid: speaker
        )
        guard audio.n > 0, audio.sampleRate > 0 else { return nil }
        let samples = audio.samples
        let sampleRate = Int(audio.sampleRate)
        cache.put(model: modelKey, speaker: speaker, language: language, text: text,
                  value: CachedPhrase(samples: samples, sampleRate: sampleRate))
        return GeneratedSpeech(samples: samples, sampleRate: sampleRate, fromCache: false)
    }

    /// The job currently holding nativeQueue is THIS generate; a prefill only
    /// queues when nothing is loaded-and-idle, and each prefill phrase is one
    /// admitted job, so a speak() admitted later supersedes every not-yet-
    /// started prefill phrase and stops the running one through its callback.
    func prefill(lines: [String], language: String) {
        // One phrase per task: each prefill phrase is its own admitted job, so
        // a real speak() admitted later either supersedes the still-queued
        // prefills instantly (they return nil at admission) or at worst waits
        // behind the single prefill phrase already running on nativeQueue.
        for line in lines {
            Task.detached(priority: .utility) { [weak self] in
                _ = await self?.generate(text: line, language: language) { false }
            }
        }
    }

    func releaseModel() {
        nativeQueue.async { [weak self] in
            guard let self else { return }
            self.handleGeneration &+= 1
            self.wrapper = nil
            self.cache.removeAll()
            self.state = .released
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
