import Foundation
import Combine
import PocketCastsUtils

/// Owns the onboarding launch download for the app process: builds the full plan (router
/// LFM + the language's ASR assets), starts it at launch independent of the microphone
/// permission, and publishes the state the "Getting voice ready · N%" line and the Voice
/// Control settings screen render. Also re-presents the background session after a relaunch
/// so a download that outlived the process finishes and verifies.
final class OnboardingDownloadStatus: ObservableObject {

    static let shared = OnboardingDownloadStatus()

    /// Mirror of the scheduler's state for SwiftUI.
    @Published private(set) var state: ModelDownloadScheduler.State = .idle
    @Published private(set) var percent: Int = 0

    private let modelsRoot: URL
    private let manifestURL: URL
    private let manifestParser: (String) throws -> LfmRelease
    private let manifestData: ((URL) async throws -> Data)?
    private var scheduler: ModelDownloadScheduler?

    init(
        modelsRoot: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!.appendingPathComponent("Auris/Models", isDirectory: true),
        manifestURL: URL = ModelManager.lfmLatestURL,
        manifestParser: @escaping (String) throws -> LfmRelease = parseLfmManifest,
        manifestData: ((URL) async throws -> Data)? = nil
    ) {
        self.modelsRoot = modelsRoot
        self.manifestURL = manifestURL
        self.manifestParser = manifestParser
        self.manifestData = manifestData
    }

    /// True when every plan file is on disk with a verified hash — the disk-backed Ready
    /// the voice gate reads, before any in-memory state exists.
    func isReadyFromDisk() -> Bool {
        guard let plan = activePlan ?? cachedPlan() else { return false }
        return plan.files.allSatisfy { file in
            let candidate = modelsRoot.appendingPathComponent(file.name)
            guard FileManager.default.fileExists(atPath: candidate.path) else { return false }
            return ModelVerifier.verify(fileAt: candidate, expectedSHA256: file.sha256)
        }
    }

    /// Starts at launch. The router release comes from the live manifest (its URLs and
    /// hashes change per release); the ASR assets are pinned in the provider. Safe to call
    /// repeatedly — only the first call starts work.
    func startAtLaunch() {
        guard scheduler == nil else { return }
        Task {
            await self.begin()
        }
    }

    private func begin() async {
        let language = Locale.current.language.languageCode?.identifier ?? ""
        let manager = ModelManager()
        do {
            let raw: Data
            if let provider = manifestData {
                raw = try await provider(manifestURL)
            } else {
                raw = try await URLSession.shared.data(from: manifestURL).0
            }
            guard let json = String(data: raw, encoding: .utf8) else { throw LfmManifestError.invalidJSON }
            let release = try manifestParser(json)
            await startWithPlan(
                OnboardingVoicePlanProvider.plan(
                    languageCode: language,
                    modelsRoot: modelsRoot,
                    lfmRelease: release
                ),
                downloader: ModelDownloader(transport: BackgroundModelTransport.shared)
            )
            _ = manager // reserved for later settings actions
        } catch {
            FileLog.shared.addMessage("[Onboarding] launch download plan failed: \(error)")
            await MainActor.run { self.state = .failed(error) }
        }
    }

    /// Test seam: start with an explicit plan and executor.
    private var activePlan: ModelDownloadPlan?

    func startWithPlan(
        _ plan: ModelDownloadPlan?,
        downloader: ModelDownloadPlanExecuting,
        baseBackoffSeconds: UInt64? = nil
    ) async {
        guard let plan else { return }
        activePlan = plan
        let scheduler = ModelDownloadScheduler(
            plan: plan,
            downloader: downloader,
            storageDir: modelsRoot,
            verifiedCheck: ClosureVerifiedCheck { [weak self] in self?.isReadyFromDisk() ?? false },
            baseBackoffSecondsOverride: baseBackoffSeconds
        )
        scheduler.stateChanged = { [weak self] state in
            Task { @MainActor in self?.state = state }
        }
        scheduler.percentChanged = { [weak self] percent in
            Task { @MainActor in self?.percent = percent }
        }
        self.scheduler = scheduler
        await scheduler.startIfSupportedAndWait(languageSupported: true)
    }

    /// Settings' Retry button: re-runs the checks (space freed, network back).
    func retry() {
        Task {
            guard let scheduler else { return }
            await scheduler.retryAndWait()
        }
    }

    /// True when the active (or cached) launch plan carries these files. The backend's
    /// dir path ends with the plan's subdirectory, so relative names line up.
    func covers(files: [ModelFile], under dir: URL) -> Bool {
        guard let plan = activePlan ?? cachedPlan(),
              let subdirectory = plan.files.first?.name.split(separator: "/").first
        else { return false }
        let rootPath = modelsRoot.standardizedFileURL.path
        let dirPath = dir.standardizedFileURL.path
        guard dirPath == rootPath.appending("/" + subdirectory) else { return false }
        let planNames = Set(plan.files.map { ($0.name as NSString).lastPathComponent })
        return files.allSatisfy { planNames.contains($0.filename) }
    }

    /// Suspends until the scheduler reaches a terminal state; returns at once when no
    /// scheduler is running (nothing to wait for).
    func waitUntilSettled() async {
        guard let scheduler else { return }
        while true {
            switch scheduler.state {
            case .downloading, .needsFreeSpace:
                try? await Task.sleep(nanoseconds: 500_000_000)
            default:
                return
            }
        }
    }

    /// The plan as it would be built now, from the cached router manifest when present.
    func cachedPlan() -> ModelDownloadPlan? {
        let language = Locale.current.language.languageCode?.identifier ?? ""
        let release = ModelManager().cachedLfmRelease()
        return OnboardingVoicePlanProvider.plan(languageCode: language, modelsRoot: modelsRoot, lfmRelease: release)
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
        backgroundCompletion = completionHandler
        BackgroundModelTransport.shared.representSession()
    }

    /// Called by the transport's delegate when the re-presented session's events are done.
    func backgroundSessionEventsFinished() {
        backgroundCompletion?()
        backgroundCompletion = nil
    }

    func installSessionDelegateBridge() {
        BackgroundModelTransport.shared.setEventsFinishedHandler { [weak self] in
            self?.backgroundSessionEventsFinished()
        }
    }
}

