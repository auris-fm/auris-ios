import Foundation
import PocketCastsUtils

/// What gets downloaded at first launch, in one unit: the plan's files, their sizes, and
/// whether the result counts as "verified models" for the Ready gate.
struct ModelDownloadPlan {
    struct File {
        let name: String
        let bytes: UInt64
        let url: URL
        let sha256: String
    }

    let files: [File]
    var totalBytes: UInt64 { files.reduce(0) { $0 + $1.bytes } }
    let verifiedAfterDownload: Bool
}

/// The download executor the scheduler drives. `ModelDownloader` conforms by wrapping a
/// `ModelDownloadPlan` into per-file downloads with fractional progress.
protocol ModelDownloadPlanExecuting {
    func download(
        files: [ModelDownloadPlan.File],
        progress: ((Double) -> Void)?
    ) async -> Result<Void, Error>
}

/// Answers "are the models verified?" so the scheduler never redownloads a good install.
protocol ModelVerifiedChecking {
    func isVerified() -> Bool
}

/// Sleeps between retry attempts; a protocol so tests can record instead of wait.
protocol BackoffClocking {
    func sleep(seconds: UInt64) async
}

struct RealBackoffClock: BackoffClocking {
    func sleep(seconds: UInt64) async {
        try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
    }
}

/// The launch-time model download per the onboarding spec: it starts at first launch on
/// voice-supported languages — before any screen asks for anything, whether or not voice is
/// enabled, and never behind the microphone permission. It refuses to start when the free
/// space does not cover the plan's total size, retries a failed plan on its own with doubling
/// backoff (no process restart needed), and reports progress as a percent of the total bytes
/// for the "Getting voice ready · N%" line and the Settings states.
final class ModelDownloadScheduler: @unchecked Sendable {

    enum State: Equatable {
        case idle
        case downloading
        case needsFreeSpace(needed: UInt64)
        case failed(Error)
        case ready

        static func == (lhs: State, rhs: State) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle), (.downloading, .downloading), (.ready, .ready):
                return true
            case let (.needsFreeSpace(a), .needsFreeSpace(b)):
                return a == b
            case let (.failed(a), .failed(b)):
                return String(describing: a) == String(describing: b)
            default:
                return false
            }
        }
    }

    private let plan: ModelDownloadPlan
    private let executor: ModelDownloadPlanExecuting
    private let storageDir: URL
    private let verifiedCheck: ModelVerifiedChecking?
    private let freeSpaceCheck: (URL) -> UInt64?
    private let clock: BackoffClocking
    private let baseBackoffSeconds: UInt64 = 3
    private let maxPlanAttempts: Int
    private let baseBackoffSecondsOverride: UInt64?

    private let stateLock = NSLock()
    private var _state: State = .idle
    private var _lastReportedPercent = 0
    private var startTask: Task<Void, Never>?

    /// The current state, safe to read from any thread.
    var state: State {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _state
    }

    /// The last progress percentage reported (0–100), for the "Getting voice ready · N%" line.
    var lastReportedPercent: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastReportedPercent
    }

    init(
        plan: ModelDownloadPlan,
        downloader: ModelDownloadPlanExecuting,
        storageDir: URL,
        verifiedCheck: ModelVerifiedChecking? = nil,
        freeSpace: ((URL) -> UInt64?)? = nil,
        clock: BackoffClocking = RealBackoffClock(),
        baseBackoffSecondsOverride: UInt64? = nil,
        maxPlanAttempts: Int = 5
    ) {
        self.plan = plan
        self.executor = downloader
        self.storageDir = storageDir
        self.verifiedCheck = verifiedCheck
        self.freeSpaceCheck = freeSpace ?? { url in
            let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            return values?.volumeAvailableCapacityForImportantUsage.map { UInt64(max(0, $0)) }
        }
        self.clock = clock
        self.maxPlanAttempts = maxPlanAttempts
        self.baseBackoffSecondsOverride = baseBackoffSecondsOverride
        // The free-space check reads the volume capacity of this directory; it must
        // exist before the first check, like ModelManager's storage setup.
        try? FileManager.default.createDirectory(at: self.storageDir, withIntermediateDirectories: true)
    }

    /// Starts the download if the phone's language has voice support and the models are not
    /// already verified. Safe to call repeatedly; only the first effective call starts work.
    func startIfSupported(languageSupported: Bool) {
        guard languageSupported else { return }
        if let verifiedCheck, verifiedCheck.isVerified() {
            setState(.ready)
            return
        }
        guard canBegin() else { return }
        startTask = Task { [weak self] in
            await self?.runPlan(attempt: 1)
        }
    }

    /// Re-runs the start checks and awaits the full plan (including retries) — for tests
    /// and for callers that need the final state synchronously.
    func retryAndWait() async {
        guard case .needsFreeSpace = state else {
            await startIfSupportedAndWait(languageSupported: true)
            return
        }
        guard canBegin() else { return }
        await runPlan(attempt: 1)
    }

    /// Same as `startIfSupported`, but awaits the full plan (including retries) — for tests
    /// and for callers that need the final state synchronously.
    func startIfSupportedAndWait(languageSupported: Bool) async {
        guard languageSupported else { return }
        if let verifiedCheck, verifiedCheck.isVerified() {
            setState(.ready)
            return
        }
        guard canBegin() else { return }
        await runPlan(attempt: 1)
    }

    /// Stops an in-flight plan (launch teardown). An interrupted download resumes on the
    /// next launch — the transport keeps its own resume data.
    func cancel() {
        startTask?.cancel()
    }

    /// Re-runs the start checks after the user fixes an obstacle (e.g. freed up space).
    func retry() {
        guard case .needsFreeSpace = state else {
            startIfSupported(languageSupported: true)
            return
        }
        guard canBegin() else { return }
        startTask = Task { [weak self] in
            await self?.runPlan(attempt: 1)
        }
    }

    /// Free-space gate: the downloader writes each file once and renames it, so the free
    /// space must cover the plan's total size before the first byte is fetched.
    /// Space is measured against the files still missing on disk (review finding 5):
    /// a resumed plan that already has the router asset must not demand room for it twice.
    private func missingFiles() -> [ModelDownloadPlan.File] {
        plan.files.filter { file in
            let candidate = storageDir.appendingPathComponent(file.name)
            guard FileManager.default.fileExists(atPath: candidate.path) else { return true }
            return !ModelVerifier.isReady(fileAt: candidate, expectedSHA256: file.sha256)
        }
    }

    /// Atomic check-and-set: two quick Retry taps must not both pass the downloading
    /// guard and start parallel plan runs. The expensive work (missing-file check, free
    /// space) runs OUTSIDE the lock — inside it only the downloading check and the state
    /// set, so a `state` read from main never blocks behind a full hash. The callback
    /// fires after unlock (setState is not reentrant).
    private func canBegin() -> Bool {
        let needed = missingFiles().reduce(0) { $0 + $1.bytes }
        let available = freeSpaceCheck(storageDir)
        if let available {
            FileLog.shared.addMessage("[Onboarding] free-space check: \(available / 1_000_000) MB available, \(needed / 1_000_000) MB needed")
        } else {
            FileLog.shared.addMessage("[Onboarding] free-space check: unavailable, \(needed / 1_000_000) MB needed — proceeding")
        }
        stateLock.lock()
        if case .downloading = _state {
            stateLock.unlock()
            return false
        }
        let allowed: Bool
        let newState: State
        if let available, available >= needed {
            allowed = true
            newState = .downloading
        } else {
            allowed = false
            newState = .needsFreeSpace(needed: needed)
        }
        _state = newState
        stateLock.unlock()
        stateChanged?(newState)
        return allowed
    }

    private func runPlan(attempt: Int) async {
        let result = await executor.download(files: plan.files, progress: { [weak self] fraction in
            let percent = Int((fraction * 100).rounded())
            self?.setPercent(percent)
        })
        switch result {
        case .success:
            setPercent(100)
            setState(.ready)
        case .failure(let error):
            if attempt >= maxPlanAttempts {
                setState(.failed(error))
                return
            }
            let base = baseBackoffSecondsOverride ?? baseBackoffSeconds
            let delay = base << UInt64(attempt - 1)
            await clock.sleep(seconds: delay)
            guard !Task.isCancelled else { return }
            setState(.downloading)
            await runPlan(attempt: attempt + 1)
        }
    }

    /// Observability for UI (Settings, the ready line). Called on state/percent changes.
    var stateChanged: ((State) -> Void)?
    var percentChanged: ((Int) -> Void)?

    private func setState(_ new: State) {
        stateChanged?(new)
        stateLock.lock()
        _state = new
        stateLock.unlock()
    }

    private func setPercent(_ value: Int) {
        stateLock.lock()
        guard value > _lastReportedPercent else {
            stateLock.unlock()
            return
        }
        _lastReportedPercent = value
        stateLock.unlock()
        // One line per whole-percent change: the downloader streams sub-percent updates
        // many times a second, and a line per callback flooded the file log (2,860 lines
        // in three minutes on a real install).
        FileLog.shared.addMessage("[Onboarding] progress \(value)%")
        percentChanged?(value)
    }
}
