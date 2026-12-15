import Foundation

/// Builds the onboarding launch-download plan for the phone's voice language: exactly the
/// assets the selected ASR backend needs (SenseVoice for en/zh/ja/ko/yue, Canary for
/// de/es/fr), in the backend's own directories, so the recognizer later finds them verified
/// and short-circuits. `nil` for languages without voice — nothing downloads there.
enum OnboardingVoicePlanProvider {

    /// Declared asset sizes (bytes) for the free-space gate. These mirror the published
    /// assets; the download itself verifies the real bytes against the pinned hashes.
    private static let declaredBytes: [String: UInt64] = [
        // SenseVoice (sherpa-onnx sense-voice int8 model + tokens)
        "model.int8.onnx": 239_000_000,
        "tokens.txt": 550_000,
        // Canary flash (encoder/decoder + spm tokens)
        "encoder.int8.onnx": 175_000_000,
        "decoder.int8.onnx": 32_000_000,
    ]

    static func plan(
        languageCode: String,
        modelsRoot: URL,
        lfmRelease: LfmRelease? = nil
    ) -> ModelDownloadPlan? {
        let backend: (dir: String, spec: ModelSpec)
        switch languageCode {
        case "en", "zh", "ja", "ko", "yue":
            backend = ("sensevoice-model", SenseVoiceBackend(modelDir: "").requiredModel)
        case "de", "es", "fr":
            backend = ("canary-flash-model", CanaryFlashBackend(modelDir: "", srcLang: languageCode).requiredModel)
        default:
            return nil
        }
        // Every plan asset must carry a pinned hash (spec ruling): an unpinned file
        // could never be verified and would count as installed by mere existence.
        let backendFiles: [ModelDownloadPlan.File]? = {
            let mapped: [ModelDownloadPlan.File?] = backend.spec.files.map { file in
                guard let sha = file.sha256, !sha.isEmpty else { return nil }
                // `name` is the destination path relative to the model root, so the
                // bridge installs into the backend's own directory.
                return ModelDownloadPlan.File(
                    name: backend.dir + "/" + file.filename,
                    bytes: declaredBytes[file.filename] ?? 10_000_000,
                    url: file.url,
                    sha256: sha
                )
            }
            guard mapped.allSatisfy({ $0 != nil }) else { return nil }
            return mapped.compactMap { $0 }
        }()
        guard let backendFiles, !backendFiles.isEmpty else { return nil }
        var all = backendFiles
        if let lfmRelease {
            // The router rides the same plan (spec: router + recognizer assets): its files
            // land in the function-call directory ModelManager reads. A bad server URL
            // fails the plan — never a crash on every launch.
            for asset in lfmRelease.requiredAssets {
                guard let url = URL(string: asset.url), let scheme = url.scheme?.lowercased(),
                      scheme == "https" || scheme == "http" else { return nil }
                // Every asset must carry a pinned hash: an unpinned file could never be
                // verified, and "exists = installed" must never apply to one.
                guard !asset.sha256.isEmpty else { return nil }
                all.append(ModelDownloadPlan.File(
                    name: "function-call/" + asset.name,
                    bytes: UInt64(max(asset.bytes, 0)),
                    url: url,
                    sha256: asset.sha256
                ))
            }
        }
        return ModelDownloadPlan(files: all, verifiedAfterDownload: true)
    }

    /// The eight voice languages, mirrored from `AsrBackendSelector.select`.
    static func isVoiceLanguage(_ code: String) -> Bool {
        ["en", "zh", "ja", "ko", "yue", "de", "es", "fr"].contains(code)
    }
}

/// Starts the plan download at app launch — before any microphone prompt, before voice is
/// ever enabled. Free space, retries and the Ready gate live in `ModelDownloadScheduler`;
/// this type only decides whether and how the launch starts it.
final class LaunchModelDownload {
    private let languageCode: String
    private let modelsRoot: URL
    private let verifiedCheck: () -> Bool
    private let downloader: ModelDownloadPlanExecuting?
    private var scheduler: ModelDownloadScheduler?

    /// True once the launch actually began a download (or left it running). Test and
    /// diagnostics surface.
    private(set) var didBeginDownload = false

    init(
        languageCode: String,
        modelsRoot: URL,
        verifiedCheck: @escaping () -> Bool,
        downloader: ModelDownloadPlanExecuting? = nil
    ) {
        self.languageCode = languageCode
        self.modelsRoot = modelsRoot
        self.verifiedCheck = verifiedCheck
        self.downloader = downloader
    }

    /// Starts at launch. Safe to call more than once — arms only the first time.
    func startAndWait() async {
        guard scheduler == nil else {
            didBeginDownload = scheduler?.state != .idle
            return
        }
        guard let plan = OnboardingVoicePlanProvider.plan(languageCode: languageCode, modelsRoot: modelsRoot) else {
            return
        }
        guard !verifiedCheck() else { return }
        let check = ClosureVerifiedCheck(check: verifiedCheck)
        let executor: ModelDownloadPlanExecuting = downloader
            ?? ModelDownloader(transport: BackgroundModelTransport.shared)
        let scheduler = ModelDownloadScheduler(
            plan: plan,
            downloader: executor,
            storageDir: modelsRoot,
            verifiedCheck: check
        )
        self.scheduler = scheduler
        // A begin is a real attempt: language supported, plan exists, models not verified.
        // (The plan itself may then fail on space or network; that is the scheduler's state.)
        didBeginDownload = true
        await scheduler.startIfSupportedAndWait(languageSupported: true)
    }

    func stop() {
        scheduler?.cancel()
    }

    var schedulerState: ModelDownloadScheduler.State? {
        scheduler?.state
    }
}

/// One shared closure adapter — used by the launch starter and the status owner.
struct ClosureVerifiedCheck: ModelVerifiedChecking {
    let check: () -> Bool
    func isVerified() -> Bool { check() }
}
