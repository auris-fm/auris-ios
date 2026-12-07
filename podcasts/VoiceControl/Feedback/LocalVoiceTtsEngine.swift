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

/// A created, ready-to-use native TTS session (the loaded model handle).
/// Protocol so tests can inject a successful session and distinguish revoked
/// publication from an ordinary init failure.
protocol NativeTtsSession: AnyObject, Sendable {
    /// true when the underlying native object constructed successfully.
    var isReady: Bool { get }
    /// Blocking synthesis. Called on the engine's dedicated native queue only.
    /// `isSuperseded` is polled through the generation progress callback; a
    /// superseded job returns nil instead of finishing into the void.
    func generate(text: String, speaker: Int, isSuperseded: @escaping () -> Bool) -> GeneratedSpeech?
}

/// The real sherpa-onnx offline TTS session.
final class SherpaTtsSession: NativeTtsSession, @unchecked Sendable {
    private let wrapper: SherpaOnnxOfflineTtsWrapper

    init?(directory: URL, numThreads: Int) {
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
        let created = withUnsafePointer(to: config) { pointer in
            SherpaOnnxOfflineTtsWrapper(config: pointer)
        }
        guard created.tts != nil else { return nil }
        self.wrapper = created
    }

    var isReady: Bool { true }

    func generate(text: String, speaker: Int, isSuperseded: @escaping () -> Bool) -> GeneratedSpeech? {
        let box = SupersededBox(check: isSuperseded)
        let audio = wrapper.generateWithCallbackWithArg(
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
        return GeneratedSpeech(samples: audio.samples, sampleRate: Int(audio.sampleRate), fromCache: false)
    }
}

/// Boxes the supersede check so the C callback can reach it through its
/// raw pointer without capturing Swift context.
final class SupersededBox: @unchecked Sendable {
    private let check: () -> Bool
    init(check: @escaping () -> Bool) { self.check = check }
    func isSuperseded() -> Bool { check() }
}

/// Lock-backed speech-slot and release counters. The owning engine actor is
/// the ONLY writer (so ownership stays with one actor); the lock exists so
/// the native progress callback can read the verdict from the C thread.
final class SpeechSlots: @unchecked Sendable {
    private let lock = NSLock()
    private var speech = 0 as UInt64
    private var release = 0 as UInt64

    @discardableResult func bumpSpeech() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        speech &+= 1
        return speech
    }

    func bumpRelease() {
        lock.lock(); defer { lock.unlock() }
        release &+= 1
    }

    var speechValue: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return speech
    }

    var releaseValue: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return release
    }

    /// THE final playback-start decision: the release check and `start()`
    /// run under the SAME lock as `bumpRelease`, so a release cannot land
    /// between the check and the audio starting. `start` must not block.
    func playIfCurrent(releaseBaseline: UInt64, start: () -> Bool) -> Bool {
        lock.lock()
        guard release == releaseBaseline else {
            lock.unlock()
            return false
        }
        let started = start()
        lock.unlock()
        return started
    }
}

/// The verdict gate for one generation job, live across the whole native
/// call: speech yields to its caller's supersede check or a release that
/// lands mid-synthesis; prefill yields when a speak moved the slot past the
/// enqueue baseline, or a release landed. Reads only lock-protected slots,
/// so it is safe from the C callback thread.
final class VerdictGate: @unchecked Sendable {
    private let slots: SpeechSlots
    private let speechBaseline: UInt64?   // prefill: the slot at enqueue
    private let releaseBaseline: UInt64   // the release counter at admission
    private let callerSuperseded: () -> Bool

    init(slots: SpeechSlots, speechBaseline: UInt64?, releaseBaseline: UInt64, callerSuperseded: @escaping () -> Bool) {
        self.slots = slots
        self.speechBaseline = speechBaseline
        self.releaseBaseline = releaseBaseline
        self.callerSuperseded = callerSuperseded
    }

    func isSuperseded() -> Bool {
        if let speechBaseline {
            return slots.speechValue != speechBaseline || slots.releaseValue != releaseBaseline
        }
        return callerSuperseded() || slots.releaseValue != releaseBaseline
    }
}

/// Dedicated serial queue for the seconds-scale blocking native calls. The
/// engine actor owns every decision; this queue only runs the blocking work.
private final class NativeWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "auris.voice.tts.native", qos: .userInitiated)

    func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: work())
            }
        }
    }
}

/// Protocol for testability: everything the routing engine needs from the
/// local engine, with model identity so a swap on language change is visible.
protocol LocalVoiceSpeaking: AnyObject {
    /// Current model state. Safe from any thread.
    var state: LocalVoiceEngineState { get }
    /// The model this engine would load, used to detect a language-driven swap.
    var model: LocalVoiceModel? { get }
    /// The release counter's current value, for verdicts taken at admission.
    /// Safe from any thread.
    var currentReleaseEpoch: UInt64 { get }
    /// True when the model was released AFTER `epoch` was taken: utterances
    /// admitted before the release must not play released audio.
    func isReleased(since epoch: UInt64) -> Bool
    /// THE playback-admission step: runs `start` only if the release
    /// counter still equals `releaseBaseline`, atomically with respect to
    /// release — the check and the audio start serialize with `releaseModel`.
    func playAdmitting(releaseBaseline: UInt64, start: @escaping () -> Bool) -> Bool

    /// Loads the model off the calling thread. Returns false on failure —
    /// the caller falls back to the system voice for the utterance that hit
    /// it. Missing assets and native-init failures are both retryable: the
    /// next load attempt runs again.
    func load() async -> Bool
    /// Load with the flight recorded in the actor BEFORE it suspends: a
    /// delete that starts while the load runs joins it, so native init never
    /// outlives a delete.
    func loadJoining() async -> Bool
    /// Bumps the release epoch WITHOUT tearing the session down: a release
    /// in progress makes every in-flight utterance `released` at playback
    /// admission, so none can start audio while the bytes go.
    func revokeForRelease()
    /// Generates or cache-fetches audio. `isSuperseded` is checked at job
    /// admission, through the generation progress callback, and AGAIN before
    /// the result is cached; a superseded job returns nil, caches nothing,
    /// and never plays. A cache hit passes the same admission check.
    func generate(text: String, language: String, isSuperseded: @escaping () -> Bool) async -> GeneratedSpeech?
    /// Releases the resident model and evicts its cache entries. Confined to
    /// the owning actor: publication and teardown serialize with load.
    func releaseModel() async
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
/// release lifecycle. ONE ACTOR owns every lifecycle decision — load
/// admission, handle publication, generation verdicts, release teardown — so
/// release cannot interleave with publication: a load's final ticket check
/// and handle assignment are one actor-isolated operation with no await
/// between them, and a released ticket frees the created handle inside the
/// actor. The seconds-scale blocking native calls run on a dedicated serial
/// queue the actor awaits; speech takes the slot, prefill runs one phrase at
/// a time behind it and yields to any newer speak.
actor LocalVoiceTtsEngine: LocalVoiceSpeaking {
    /// Fixed speaker — a constant in each app, same ID on every platform.
    static let speakerID = 0
    private static let numThreads = 2
    private static let cacheCapacityBytes = 4 * 1024 * 1024

    nonisolated let model: LocalVoiceModel?
    private let modelDirectoryProvider: @Sendable () -> URL?
    /// Lock-backed slots: written only inside the actor, read from the C
    /// callback thread through the verdict gate.
    private let slots = SpeechSlots()
    /// Actor-confident native handle. Never assigned after a failed ticket
    /// check: the check and this assignment are one isolated step.
    private var session: NativeTtsSession?
    private let cache = PhraseCache()
    private let worker = NativeWorker()
    /// The file/network helper the lifecycle operations use. Strong: install
    /// and delete run inside THIS actor.
    final let modelManager: TtsModelManager?
    /// Retires active playback, then the session (the router path). Wired
    /// once at assembly time; delete AWAITS it.
    nonisolated(unsafe) private(set) var releaseRouterHook: (@Sendable () async -> Void)?

    // MARK: Lifecycle state (install writer, load flight, shared delete)

    /// THE single install writer. Recorded in the actor before it suspends.
    private var installFlight: InstallFlight?
    /// THE stored load flight: delete joins it, so no native init outlives a
    /// delete.
    private var loadFlight: LoadFlight?
    /// THE shared delete; concurrent callers join it.
    private var deleteFlight: Task<Void, Never>?
    /// Class box so identity (`===`) works for load-flight clearing.
    final class LoadFlight {
        let task: Task<Bool, Never>
        init(task: Task<Bool, Never>) { self.task = task }
    }

    /// One install flight: recorded in the actor as THE writer before the
    /// actor suspends.
    struct InstallFlight {
        let id: UUID
        let token: UInt64
        let task: Task<TtsInstallOutcome, Never>
    }
    /// Lock-backed mirrors: read from the worker queue (install loop) and
    /// from nonisolated callers (the router's entry checks).
    nonisolated(unsafe) private let admissionLock = NSLock()
    nonisolated(unsafe) private var admissionOpenValue = true
    nonisolated(unsafe) private let revokedLock = NSLock()
    /// Install tokens: each install flight gets a fresh monotonically
    /// increasing token; delete records "revoked through the current token".
    /// A POST-delete install gets a NEW token above that line, so deleting
    /// the voice never disables downloading it again.
    nonisolated(unsafe) private var installTokenValue: UInt64 = 0
    nonisolated(unsafe) private var revokedThroughInstallToken: UInt64 = 0

    /// Closed while a delete runs: no load or install may be admitted.
    nonisolated var loadAdmissionOpen: Bool {
        admissionLock.lock(); defer { admissionLock.unlock() }
        return admissionOpenValue
    }

    /// True when this install token is above the revocation line: a delete
    /// revokes only the flights that existed when it started. The install
    /// loop observes this on every asset and before the commit.
    nonisolated func isInstallCurrent(_ token: UInt64) -> Bool {
        revokedLock.lock(); defer { revokedLock.unlock() }
        return token > revokedThroughInstallToken
    }

    /// The next install token. Called inside the actor before the flight is
    /// recorded, so the token is unique per flight.
    private func nextInstallToken() -> UInt64 {
        revokedLock.lock()
        installTokenValue &+= 1
        let token = installTokenValue
        revokedLock.unlock()
        return token
    }

    /// True when the model bytes are present and no delete is running — the
    /// single directory gate for loads.
    nonisolated func resolvedModelDirectory() -> URL? {
        guard loadAdmissionOpen else { return nil }
        return modelDirectoryProvider()
    }

    /// The native session factory. Injectable so tests can hold the native
    /// boundary and observe actual inits; production default builds the real
    /// sherpa session.
    typealias NativeFactory = @Sendable (URL) -> NativeTtsSession?
    private let nativeFactory: NativeFactory

    /// Lock-protected state mirror, readable from any thread; written only
    /// inside the actor.
    private nonisolated(unsafe) var stateValue: LocalVoiceEngineState = .unloaded
    private nonisolated(unsafe) let stateLock = NSLock()

    init(model: LocalVoiceModel,
         modelDirectoryProvider: @escaping @Sendable () -> URL?,
         modelManager: TtsModelManager? = nil,
         nativeFactory: NativeFactory? = nil) {
        self.model = model
        self.modelDirectoryProvider = modelDirectoryProvider
        self.modelManager = modelManager
        self.nativeFactory = nativeFactory ?? { directory in
            SherpaTtsSession(directory: directory, numThreads: Self.numThreads)
        }
    }

    /// Wires the router release path once the router exists. Delete awaits it
    /// so active playback is retired before the session goes away.
    nonisolated func setReleaseRouter(_ hook: @escaping @Sendable () async -> Void) {
        releaseRouterHook = hook
    }

    nonisolated var state: LocalVoiceEngineState {
        stateLock.lock(); defer { stateLock.unlock() }
        return stateValue
    }

    nonisolated var currentReleaseEpoch: UInt64 {
        slots.releaseValue
    }

    nonisolated func isReleased(since epoch: UInt64) -> Bool {
        slots.releaseValue != epoch
    }

    nonisolated func playAdmitting(releaseBaseline: UInt64, start: @escaping () -> Bool) -> Bool {
        slots.playIfCurrent(releaseBaseline: releaseBaseline, start: start)
    }

    private func setState(_ new: LocalVoiceEngineState) {
        stateLock.lock()
        stateValue = new
        stateLock.unlock()
    }

    /// Loads the model. The ticket is the release counter read at THIS actor
    /// entry; the final check and the handle assignment below are one
    /// actor-isolated operation — release (also actor-confined) cannot
    /// interleave with publication, so no recheck-after-await window exists.
    func load() async -> Bool {
        let ticket = slots.releaseValue
        if session != nil { return true }
        // Admission: a delete owns the bytes while it runs.
        guard loadAdmissionOpen else { return false }
        guard let dir = resolvedModelDirectory() else {
            // Missing assets are NOT a failed state: stay unloaded so a later
            // verified-ready transition or speak() retries.
            setState(.unloaded)
            return false
        }
        setState(.loading)
        let factory = nativeFactory
        let created = await worker.run { factory(dir) }
        // ONE ISOLATED STEP: ticket check + publication. A release that ran
        // while native init blocked the worker queue has moved the counter
        // here; the created handle is freed in this actor frame and never
        // becomes visible.
        if slots.releaseValue != ticket {
            setState(.released)
            FileLog.shared.addMessage("[VoicePipeline] Local voice load revoked at publication; handle freed")
            return false
        }
        guard let created, created.isReady else {
            setState(.unloaded)
            FileLog.shared.addMessage("[VoicePipeline] Local voice model FAILED to load")
            return false
        }
        session = created
        setState(.loaded)
        FileLog.shared.addMessage("[VoicePipeline] Local voice model loaded")
        return true
    }

    /// Joinable load: the flight is stored BEFORE the actor suspends, so a
    /// delete that starts afterwards joins it and no native init outlives
    /// the delete.
    func loadJoining() async -> Bool {
        if let existing = loadFlight { return await existing.task.value }
        if session != nil, loadAdmissionOpen { return true }
        let flight = LoadFlight(task: Task { await self.load() })
        loadFlight = flight
        let loaded = await flight.task.value
        if loadFlight === flight { loadFlight = nil }
        return loaded
    }

    func generate(text: String, language: String, isSuperseded: @escaping () -> Bool) async -> GeneratedSpeech? {
        // SPEECH takes the slot: only this entry point moves the speech slot
        // forward, so prefill phrases queued behind it observe a moved slot
        // and yield instead of running ahead of speech.
        _ = slots.bumpSpeech()
        return await generate(text: text, language: language, callerSuperseded: isSuperseded)
    }

    /// Shared body for speech and prefill jobs. `speechBaseline` is nil for
    /// speech (the slot was just bumped for it) and set for prefill phrases.
    private func generate(text: String, language: String, callerSuperseded: @escaping () -> Bool, speechBaseline: UInt64? = nil) async -> GeneratedSpeech? {
        let releaseBaseline = slots.releaseValue
        let superseded: () -> Bool = speechBaseline == nil
            ? { callerSuperseded() || self.slots.releaseValue != releaseBaseline }
            : { self.slots.speechValue != speechBaseline! || self.slots.releaseValue != releaseBaseline }
        // Admission, before ANY work — cache hits included: a superseded or
        // released utterance produces nothing, cached or not.
        guard !superseded() else { return nil }
        guard let resident = session else { return nil }
        let modelKey = model?.rawValue ?? "unknown"
        let speaker = Self.speakerID
        if let cached = cache.get(model: modelKey, speaker: speaker, language: language, text: text) {
            return GeneratedSpeech(samples: cached.samples, sampleRate: cached.sampleRate, fromCache: true)
        }
        let gate = VerdictGate(slots: slots, speechBaseline: speechBaseline, releaseBaseline: releaseBaseline, callerSuperseded: callerSuperseded)
        let audio = await worker.run {
            resident.generate(text: text, speaker: speaker, isSuperseded: { gate.isSuperseded() })
        }
        // Publication: the same verdict, atomic in the actor — a job
        // superseded or released while generating discards its audio
        // entirely: never cached, never played.
        guard !superseded(), let audio else { return nil }
        cache.put(model: modelKey, speaker: speaker, language: language, text: text,
                  value: CachedPhrase(samples: audio.samples, sampleRate: audio.sampleRate))
        return audio
    }

    nonisolated func prefill(lines: [String], language: String) {
        // Each phrase runs as its own job on the actor, one at a time behind
        // speech. The baseline is the speech slot AT ENQUEUE, captured here on
        // the caller's thread — a queued phrase never adopts a slot a later
        // speak opened. The job re-checks the baseline before native work and
        // again before publication, so any speak admitted meanwhile stops it.
        // No prefill path ever bumps the slot.
        for line in lines {
            let baseline = slots.speechValue
            let language = language
            Task { [weak self] in
                await self?.prefillPhrase(line, language: language, baseline: baseline)
            }
        }
    }

    private func prefillPhrase(_ line: String, language: String, baseline: UInt64) async {
        guard baseline == slots.speechValue else { return } // a speak superseded this phrase before it started
        _ = await generate(text: line, language: language, callerSuperseded: { false }, speechBaseline: baseline)
    }

    /// Confined to the actor: teardown serializes with load publication, so a
    /// released engine can never publish a handle afterwards.
    func releaseModel() {
        releaseResident()
    }

    nonisolated func revokeForRelease() {
        slots.bumpRelease()
    }
}

// MARK: - Lifecycle: install and delete (ONE actor)

extension LocalVoiceTtsEngine {
    /// Install through the single writer. The flight is recorded as THE
    /// writer in the same actor step that starts it — before any suspension —
    /// so a concurrent delete cannot miss it.
    func lifecycleInstall() async -> TtsInstallOutcome {
        if deleteFlight != nil || !loadAdmissionOpen { return .revoked }
        if let existing = installFlight { return await existing.task.value }
        guard let modelManager else { return .failed }
        if modelManager.isSupertonicModelReady() { return .installed }
        let token = nextInstallToken()
        // Cancellation reaches the loop because it runs in THIS flight task:
        // a delete cancels the flight, and the loop's downloadExclusive byte
        // stream inherits that cancellation. Not because of any main-thread
        // isolation — TtsModelManager is not MainActor-isolated.
        let task = Task { [modelManager] in
            await modelManager.downloadSupertonicRelease(token: token)
        }
        let flight = InstallFlight(id: UUID(), token: token, task: task)
        installFlight = flight
        let outcome = await flight.task.value
        if installFlight?.id == flight.id { installFlight = nil }
        return outcome
    }

    /// ONE shared delete: concurrent callers join the running one. Closes load
    /// admission, joins the stored writer and load, releases through the
    /// router (retiring active playback) and tears the session down, removes
    /// the bytes, then reopens admission.
    func lifecycleDelete() async {
        if let running = deleteFlight {
            await running.value
            return
        }
        setAdmission(open: false)
        let task = Task { await self.performDelete() }
        deleteFlight = task
        await task.value
        deleteFlight = nil
        setAdmission(open: true)
    }

    private func performDelete() async {
        // Revoke and JOIN the stored writer: revoke first (the loop observes
        // it on every asset and before the commit), cancel the task (a large
        // asset download stops instead of finishing), then await the settle.
        setInstallRevokedThroughCurrentToken()
        if let flight = installFlight {
            flight.task.cancel()
            _ = await flight.task.value
        }
        installFlight = nil
        // JOIN the stored load: a native init already running finishes, and
        // its handle is torn down below, inside the actor.
        if let load = loadFlight {
            _ = await load.task.value
        }
        loadFlight = nil
        // Release: the router retires active playback, then the session.
        await releaseRouterHook?()
        releaseResident()
        // Bytes move only after every join above completed.
        await modelManager?.removeSupertonicRelease()
    }

    /// Releases the resident session and its cache. Confined to the actor, so
    /// a load cannot publish a handle afterwards.
    private func releaseResident() {
        slots.bumpRelease()
        session = nil
        cache.removeAll()
        setState(.released)
        FileLog.shared.addMessage("[VoicePipeline] Local voice model released")
    }

    private func setAdmission(open: Bool) {
        admissionLock.lock()
        admissionOpenValue = open
        admissionLock.unlock()
    }

    private func setInstallRevokedThroughCurrentToken() {
        revokedLock.lock()
        revokedThroughInstallToken = installTokenValue
        revokedLock.unlock()
    }
}
