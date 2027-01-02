import Foundation
import Combine
import PocketCastsUtils

/// Owns the onboarding launch download for the app process: builds the full plan (router
/// LFM + the language's ASR assets), starts it at launch independent of the microphone
/// permission, and publishes the state the "Getting voice ready · N%" line and the Voice
/// Control settings screen render. Also re-presents the background session after a relaunch
/// so a download that outlived the process finishes and verifies.
@MainActor
final class OnboardingDownloadStatus: ObservableObject {

    static let shared = OnboardingDownloadStatus()

    /// How long launch waits for the background session's task list to stop changing
    /// before planning anyway. Fresh installs stabilize at the first stable poll pair
    /// (~300 ms); a relaunch with surviving tasks waits until the list settles.
    static let sessionSettleTimeout: TimeInterval = 10

    /// Mirror of the scheduler's state for SwiftUI.
    @Published private(set) var state: ModelDownloadScheduler.State = .idle
    @Published private(set) var percent: Int = 0

    private let modelsRoot: URL
    private let manifestURL: URL
    private let manifestParser: (String) throws -> LfmRelease
    private let manifestData: ((URL) async throws -> Data)?
    /// Production defaults; injected only by tests.
    private let manifestRetryDelayNanos: UInt64
    private let transportOverride: ModelFileTransport?
    private let languageOverride: String?
    /// The onboarding choice (the offer's `choose`), read when the plan is
    /// built so a choice made after launch shapes the next plan. Injectable
    /// for tests; production reads the voice language store.
    private let chosenLanguageProvider: () -> String?
    private let appLanguageProvider: () -> String?
    /// Guards `begin()` against concurrent runs: two quick Retry taps, or a tap while the
    /// launch `begin()` is still fetching the manifest, must build one scheduler, not two.
    private var beginInFlight = false
    /// A choice that arrived while `begin()` was mid-flight: rerun once after it
    /// settles, so a tap during the manifest fetch still starts the chosen
    /// language's plan this launch. Concurrent
    /// retries keep the old semantics — they never queue a rerun.
    private var choiceRerunQueued = false
    /// Set (on the main actor) when the re-presented session's events finished before
    /// `handleBackgroundSession` stored the system's completion handler.
    private var eventsFinishedBeforeStore = false
    private var scheduler: ModelDownloadScheduler?

    init(
        modelsRoot: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!.appendingPathComponent("Auris/Models", isDirectory: true),
        manifestURL: URL = ModelManager.lfmLatestURL,
        manifestParser: @escaping (String) throws -> LfmRelease = parseLfmManifest,
        manifestData: ((URL) async throws -> Data)? = nil,
        manifestRetryDelayNanos: UInt64 = 3_000_000_000,
        transportOverride: ModelFileTransport? = nil,
        languageOverride: String? = nil,
        cachedLfmReleaseProvider: @escaping () -> LfmRelease? = { ModelManager().cachedLfmRelease() },
        chosenLanguageProvider: @escaping () -> String? = { OnboardingVoiceLanguageStore.shared.chosenVoiceLanguage },
        appLanguageProvider: @escaping () -> String? = { Locale.current.language.languageCode?.identifier },
        planProvider: @escaping (String, URL, LfmRelease?) -> ModelDownloadPlan? = {
            OnboardingVoicePlanProvider.plan(languageCode: $0, modelsRoot: $1, lfmRelease: $2)
        },
        canTranslate: Bool = VoiceLanguages.platformCanTranslate
    ) {
        self.modelsRoot = modelsRoot
        self.manifestURL = manifestURL
        self.manifestParser = manifestParser
        self.manifestData = manifestData
        self.manifestRetryDelayNanos = manifestRetryDelayNanos
        self.transportOverride = transportOverride
        self.languageOverride = languageOverride
        self.cachedLfmReleaseProvider = cachedLfmReleaseProvider
        self.chosenLanguageProvider = chosenLanguageProvider
        self.appLanguageProvider = appLanguageProvider
        self.planProvider = planProvider
        self.canTranslate = canTranslate
    }

    /// Whether this platform can run the translating languages at all (iOS 26+ for Apple's
    /// translation session). Injected for tests; production reads the platform capability.
    private let canTranslate: Bool

    /// The launch plan builder: the provider's plan when given a router release, else nil.
    /// Injectable so a test can drive the whole launch path (manifest → plan → download →
    /// Ready) with small files instead of the real 480 MB of pinned model assets.
    private let planProvider: (String, URL, LfmRelease?) -> ModelDownloadPlan?

    /// Injectable offline-cache fallback (production reads ModelManager's on-disk cache),
    /// consulted only when the manifest fetch failed — the same moment the uncached
    /// lookup happened before this seam existed.
    private let cachedLfmReleaseProvider: () -> LfmRelease?

    /// True when every plan file is on disk with a verified hash — the disk-backed Ready
    /// the voice gate reads, before any in-memory state exists.
    func isReadyFromDisk() -> Bool {
        guard let plan = activePlan ?? cachedPlan() else { return false }
        return plan.files.allSatisfy { file in
            let candidate = modelsRoot.appendingPathComponent(file.name)
            guard FileManager.default.fileExists(atPath: candidate.path) else { return false }
            return ModelVerifier.isReady(fileAt: candidate, expectedSHA256: file.sha256)
        }
    }

    /// Starts at launch. The router release comes from the live manifest (its URLs and
    /// hashes change per release); the ASR assets are pinned in the provider. Safe to call
    /// repeatedly — only the first call starts work.
    func startAtLaunch() {
        guard scheduler == nil else { return }
        // The session must exist before the first fetch: if launch is delivering pending
        // background-session events, the system holds the session's setup reply for the
        // completion handler, and a fetch-time creation would deadlock against it.
        BackgroundModelTransport.shared.representSession()
        // Close the relaunch window: plan only once the re-presented session's task
        // list has stopped changing, so the plan's enumeration sees every surviving
        // task — redelivered finished downloads AND tasks still in flight. Without
        // this the plan starts a fresh fetch of a file whose background task is alive,
        // and the same 240 MB downloads twice in parallel. Bounded: a fresh session
        // with nothing pending stabilizes at the first poll pair, so fresh installs
        // do not pay the cap.
        Task {
            // The override rides the same handshake so tests can drive it.
            if let override = transportOverride {
                await override.awaitSessionTaskListStable(timeout: Self.sessionSettleTimeout)
            } else {
                await BackgroundModelTransport.shared.awaitSessionTaskListStable(timeout: Self.sessionSettleTimeout)
            }
            await self.beginRetrying()
        }
    }

    /// Starts (or resumes) the plan for a language chosen in the onboarding
    /// offer. Idempotent: the scheduler is built once and already-verified
    /// files are skipped, so repeat calls (offer, next launch) add no work.
    func startForChosenLanguage(_ language: String) {
        FileLog.shared.addMessage("[Onboarding] voice language chosen: \(language)")
        Task { await self.beginForChoice() }
        // The offer exists only on a phone whose own language has no voice support, so
        // the assembly failed closed and there is no service yet. The observer builds it
        // now (for the chosen language) rather than on some later activation.
        NotificationCenter.default.post(name: .onboardingVoiceLanguageChosen, object: nil)
    }

    /// The choice path: unlike `retry()`, a begin that arrives mid-flight queues a
    /// rerun so the chosen language's plan is built on this launch.
    private func beginForChoice() async {
        guard !beginInFlight else {
            choiceRerunQueued = true
            return
        }
        beginInFlight = true
        defer { beginInFlight = false }
        while true {
            await beginOnce()
            guard choiceRerunQueued else { return }
            choiceRerunQueued = false
        }
    }

    /// Retry/launch path: a concurrent retry returns at once (retries must run the manifest
    /// fetch once — no rerun). A language choice that arrived while this begin was in flight
    /// is queued in `choiceRerunQueued` and handled here: it is consumed by running the
    /// begin again, so the chosen language's plan is built on this launch.
    private func beginRetrying() async {
        guard !beginInFlight else { return }
        beginInFlight = true
        defer { beginInFlight = false }
        while true {
            await beginOnce()
            guard choiceRerunQueued else { return }
            choiceRerunQueued = false
        }
    }

    /// The language whose plan is built: the voice language in use (`VoiceLanguages.current` —
    /// the onboarding choice when this phone can run it, otherwise the phone's own language).
    /// Read once the manifest has settled so a choice made mid-fetch shapes this launch's plan,
    /// and read the same way for the on-disk lookup below.
    private var currentLanguage: String {
        languageOverride ?? VoiceLanguages.current(chosenVoiceLanguage: chosenLanguageProvider(),
                                                   appLanguage: appLanguageProvider(),
                                                   canTranslate: canTranslate)
    }

    private func beginOnce() async {
        // The router release comes from the live manifest; a transient outage must not
        // stall the whole download. Retry, then fall back to the cached release, and only
        // fail outright when neither is available.
        var release: LfmRelease?
        var fetchedManifestJSON: String?
        var lastError: Error?
        for attempt in 1...3 {
            do {
                let raw: Data
                if let provider = manifestData {
                    raw = try await provider(manifestURL)
                } else {
                    raw = try await URLSession.shared.data(from: manifestURL).0
                }
                guard let json = String(data: raw, encoding: .utf8) else { throw LfmManifestError.invalidJSON }
                release = try manifestParser(json)
                fetchedManifestJSON = json
                FileLog.shared.addMessage("[Onboarding] manifest ok on attempt \(attempt)")
                break
            } catch {
                lastError = error
                FileLog.shared.addMessage("[Onboarding] manifest fetch attempt \(attempt) failed: \(error)")
                try? await Task.sleep(nanoseconds: manifestRetryDelayNanos)
            }
        }
        let resolved = release ?? cachedLfmReleaseProvider()
        // Read only once the manifest has settled: a choice made while the fetch
        // was in flight must shape THIS plan, not wait for the next launch.
        let language = currentLanguage
        // A language without voice support is NOT a failure: nothing downloads
        // there, and a `.failed` state would render "Download failed" with a
        // Retry that can never succeed. Leave the state idle; the plan is
        // simply never built.
        guard OnboardingVoicePlanProvider.isVoiceLanguage(language, canTranslate: canTranslate) else {
            FileLog.shared.addMessage("[Onboarding] no voice support for \(language): nothing to download")
            // Clear any failure an earlier begin left (a manifest error on a
            // supported language): the screen must drop "Download failed" and its
            // dead Retry, not keep it under a language that never downloads.
            state = .idle
            return
        }
        guard let resolved else {
            let error = lastError ?? LfmManifestError.invalidJSON
            FileLog.shared.addMessage("[Onboarding] launch download plan failed: \(error)")
            await MainActor.run { self.state = .failed(error) }
            return
        }
        let plan = planProvider(language, modelsRoot, resolved)
        guard let plan else {
            let error = ModelError.planBuildFailed
            FileLog.shared.addMessage("[Onboarding] launch download plan failed: \(error)")
            state = .failed(error)
            return
        }
        FileLog.shared.addMessage("[Onboarding] plan built for \(language): \(plan.files.count) files")
        // The plan installs the router's files; the manifest that pins them is written next to
        // them once the plan is Ready, so a later process knows the router release from disk
        // instead of from a network fetch (the voice start and `isReadyFromDisk` both read it).
        pendingRouterManifestJSON = fetchedManifestJSON
        let missingBytes = plan.files.reduce(UInt64(0)) { sum, file in
            let candidate = modelsRoot.appendingPathComponent(file.name)
            return sum + (FileManager.default.fileExists(atPath: candidate.path) ? 0 : file.bytes)
        }
        if missingBytes > 0 {
            let free = (try? URL(fileURLWithPath: modelsRoot.path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0) ?? 0
            FileLog.shared.addMessage("[Onboarding] free-space gate: \(free / 1_000_000) MB free, \(missingBytes / 1_000_000) MB missing")
        }
        await startWithPlan(plan, downloader: ModelDownloader(transport: transportOverride ?? BackgroundModelTransport.shared))
        FileLog.shared.addMessage("[Onboarding] launch plan settled in state \(String(describing: scheduler?.state))")
    }

    /// The plan whose files this process is installing; nil before the first begin.
    private var activePlan: ModelDownloadPlan?

    /// Starts the scheduler for `plan` with the given executor and awaits it to a settled
    /// state. Internal so tests drive the whole path with a plan of small files.
    func startWithPlan(
        _ plan: ModelDownloadPlan?,
        downloader: ModelDownloadPlanExecuting
    ) async {
        guard let plan else { return }
        activePlan = plan
        let scheduler = ModelDownloadScheduler(
            plan: plan,
            downloader: downloader,
            storageDir: modelsRoot,
            verifiedCheck: ClosureVerifiedCheck { [weak self] in self?.isReadyFromDisk() ?? false }
        )
        scheduler.stateChanged = { [weak self] state in
            Task { @MainActor in self?.apply(state) }
        }
        scheduler.percentChanged = { [weak self] percent in
            Task { @MainActor in self?.percent = percent }
        }
        self.scheduler = scheduler
        await scheduler.startAndWait()
    }

    /// Settings' Retry button. With a scheduler (a built plan) it retries the plan; with
    /// none (the manifest failed before any scheduler existed) it re-runs `begin()` — the
    /// single path: no plan is ever started without a manifest.
    func retry() {
        Task { await retryAndWait() }
    }

    /// The awaitable body of `retry()`; internal for tests.
    func retryAndWait() async {
        if let scheduler {
            await scheduler.retryAndWait()
        } else {
            await beginRetrying()
        }
    }

    /// The router manifest JSON this process fetched, written to disk when the plan that
    /// installed the router files reports Ready. Nil when the release came from the cache
    /// (its manifest is already on disk).
    private var pendingRouterManifestJSON: String?

    /// The one place the mirrored state changes: publishes it, and on Ready persists the
    /// router manifest and tells the voice pipeline the models are here.
    private func apply(_ state: ModelDownloadScheduler.State) {
        self.state = state
        guard case .ready = state else { return }
        persistRouterManifest()
        NotificationCenter.default.post(name: .onboardingModelsReady, object: nil)
    }

    private func persistRouterManifest() {
        guard let json = pendingRouterManifestJSON else { return }
        let dir = modelsRoot.appendingPathComponent("function-call", isDirectory: true)
        let file = dir.appendingPathComponent(ModelManager.lfmManifestFilename)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try json.write(to: file, atomically: true, encoding: .utf8)
            pendingRouterManifestJSON = nil
        } catch {
            FileLog.shared.addMessage("[Onboarding] could not persist the router manifest: \(error)")
        }
    }

    /// The plan as it would be built now, from the cached router manifest when present.
    /// The language is resolved like `beginOnce` (the chosen language, then the phone's), and a
    /// router release is REQUIRED: without one the plan would cover only the ASR files, and a
    /// phone whose recognizer is verified but whose router is missing would read as ready.
    func cachedPlan() -> ModelDownloadPlan? {
        guard OnboardingVoicePlanProvider.isVoiceLanguage(currentLanguage, canTranslate: canTranslate) else { return nil }
        guard let release = cachedLfmReleaseProvider() else { return nil }
        return planProvider(currentLanguage, modelsRoot, release)
    }

    // MARK: - background session relaunch

    private var backgroundCompletion: (() -> Void)?

    /// `AppDelegate.handleEventsForBackgroundURLSession`: for the model-download session,
    /// re-create it (the system re-presents its tasks to the delegate) and hold the
    /// completion handler until the session's events have been delivered. Any other
    /// identifier completes immediately — it is not ours.
    func handleBackgroundSession(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundModelFileTransport.sessionIdentifier else {
            completionHandler()
            return
        }
        // Re-create the session FIRST (the system is holding its setup reply for the
        // app's completion handler), then store the handler; `urlSessionDidFinishEvents`
        // fires it exactly once, when the re-presented session's events are delivered.
        BackgroundModelTransport.shared.representSession()
        // The events can finish before the handler is stored (the session delivers its
        // pending events right after re-presentation). Never lose the handler: if the
        // finish already happened, complete immediately — and consume the flag, so a
        // LATER wake's events are still waited for.
        if eventsFinishedBeforeStore {
            eventsFinishedBeforeStore = false
            completionHandler()
            return
        }
        backgroundCompletion = completionHandler
    }

    /// Called (hopped to the main queue) when the re-presented session's events are done.
    /// Clears the handler before invoking it, so it can never call the system's
    /// completion handler twice.
    func backgroundSessionEventsFinished() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Only park the flag when nobody is waiting: if a stored handler is here, it
            // IS this wake's completion — fire it and leave the flag false, so the next
            // wake still waits for its own events.
            guard let handler = self.backgroundCompletion else {
                self.eventsFinishedBeforeStore = true
                return
            }
            self.backgroundCompletion = nil
            handler()
        }
    }

    func installSessionDelegateBridge() {
        BackgroundModelTransport.shared.setEventsFinishedHandler { [weak self] in
            self?.backgroundSessionEventsFinished()
        }
    }
}
