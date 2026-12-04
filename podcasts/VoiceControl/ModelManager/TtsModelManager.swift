import Foundation
import CryptoKit
import PocketCastsUtils

/// One asset of a TTS release: name, URL, byte size, SHA-256 pin.
struct TtsAsset: Equatable {
    let name: String
    let url: String
    let bytes: Int64
    let sha256: String
}

/// A parsed TTS release manifest: version + required assets.
struct TtsRelease: Equatable {
    let version: String
    let assets: [TtsAsset]
}

enum TtsManifestError: Error, LocalizedError, Equatable {
    case invalidJSON
    case missingAsset(String)
    case duplicateAsset(String)
    case invalidVersion(String)
    case invalidURL(String)
    case invalidDigest(String)
    case nonPositiveSize(String)

    var errorDescription: String? {
        switch self {
        case .invalidJSON: return "TTS manifest JSON is invalid"
        case .missingAsset(let name): return "TTS manifest must contain \(name)"
        case .duplicateAsset(let name): return "TTS manifest lists \(name) twice"
        case .invalidVersion(let v): return "TTS manifest version \(v) is not UTC YYYY-MM-DD-HHMMSS"
        case .invalidURL(let u): return "TTS manifest asset URL is not an absolute https URL: \(u)"
        case .invalidDigest(let d): return "TTS manifest digest is not 64 hex chars: \(d)"
        case .nonPositiveSize(let name): return "TTS manifest asset \(name) has no positive size"
        }
    }
}

/// The seven files of the Supertonic 3 int8 export, exactly as shipped in the
/// upstream `sherpa-onnx-supertonic-3-tts-int8-2026-05-11` release directory.
let supertonicAssetNames = [
    "duration_predictor.int8.onnx",
    "text_encoder.int8.onnx",
    "vector_estimator.int8.onnx",
    "vocoder.int8.onnx",
    "tts.json",
    "unicode_indexer.bin",
    "voice.bin",
]

/// The app pins NO hashes. Every digest is read from the served manifest
/// (latest.json is the manifest, per Core PR 287's format) and enforced for
/// that download by the pipeline downloader; the mirror publishes each file's
/// SHA-256 alongside its URL. Validation here therefore checks structure and
/// internal consistency, not specific values.
/// `releaseBase` is the configured release root (production:
/// https://download.auris.fm/tts/supertonic-3-int8; the test mirror in
/// tests). Every asset URL must be exactly `<releaseBase>/<version>/<name>`:
/// a manifest pointing anywhere else is rejected outright.
func parseTtsManifest(_ json: String, releaseBase: URL) throws -> TtsRelease {
    guard let data = json.data(using: .utf8),
          let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let version = root["version"] as? String,
          let assets = root["assets"] as? [String: Any]
    else {
        throw TtsManifestError.invalidJSON
    }
    // The mirror only publishes immutable UTC-stamped versions.
    guard version.range(of: #"^\d{4}-\d{2}-\d{2}-\d{6}$"#, options: .regularExpression) != nil else {
        throw TtsManifestError.invalidVersion(version)
    }

    var parsed: [TtsAsset] = []
    var seen = Set<String>()
    for name in supertonicAssetNames {
        guard let asset = assets[name] as? [String: Any],
              let url = asset["url"] as? String,
              let sha256 = asset["sha256"] as? String
        else {
            throw TtsManifestError.missingAsset(name)
        }
        let bytesValue = asset["bytes"]
        let bytes: Int64
        if let int = bytesValue as? Int {
            bytes = Int64(int)
        } else if let int64 = bytesValue as? Int64 {
            bytes = int64
        } else if let number = bytesValue as? NSNumber {
            bytes = number.int64Value
        } else {
            throw TtsManifestError.missingAsset(name)
        }
        guard seen.insert(name).inserted else {
            throw TtsManifestError.duplicateAsset(name)
        }
        guard let parsedURL = URL(string: url) else {
            throw TtsManifestError.invalidURL(url)
        }
        let expected = releaseBase
            .appendingPathComponent(version)
            .appendingPathComponent(name)
        guard parsedURL.scheme == expected.scheme,
              parsedURL.host == expected.host,
              parsedURL.port == expected.port,
              parsedURL.path == expected.path
        else {
            throw TtsManifestError.invalidURL(url)
        }
        guard sha256.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil else {
            throw TtsManifestError.invalidDigest(sha256)
        }
        guard bytes > 0 else {
            throw TtsManifestError.nonPositiveSize(name)
        }
        parsed.append(TtsAsset(name: name, url: url, bytes: bytes, sha256: sha256))
    }
    return TtsRelease(version: version, assets: parsed)
}

/// Download state of the local voice model, as the Settings row shows it.
enum TtsModelState: Equatable {
    case idle
    case downloading
    case ready
    case failed
}

/// Terminal result of an install attempt. Never a bare success without a
/// model: `revoked` means a newer operation (delete or a different install)
/// superseded this writer, and the caller gets NO model from it.
enum TtsInstallOutcome: Equatable {
    case installed
    case revoked
    case failed
}

struct TtsInstallError: Error, Equatable {
    let message: String
}

/// THE owner of the on-disk local voice model: discovery against the served
/// manifest, download through the recognition pipeline's downloader
/// (resumable, per-file SHA-256 verified against the manifest, atomic),
/// deletion, and published state for the Settings row.
///
/// ONE instance is created by the voice-control assembly and injected into
/// both the routing engine and the Settings row; every operation — download,
/// delete, and the state writes of either — runs on one serial queue, and
/// every operation carries an epoch so a later delete or download start
/// supersedes an earlier task's deferred state writes and progress.
final class TtsModelManager: ObservableObject {
    static let supertonicDirName = "supertonic-3-int8"
    private static let defaultLatestURL = URL(string: "https://download.auris.fm/tts/supertonic-3-int8/latest.json")!
    private static let defaultReleaseBase = URL(string: "https://download.auris.fm/tts/supertonic-3-int8")!

    private let downloader: ModelDownloader
    private let storageDir: URL
    private let session: URLSession
    private let latestURL: URL
    private let releaseBase: URL
    /// The serial queue that owns disk operations and state transitions.
    private let queue = DispatchQueue(label: "auris.voice.tts.model", qos: .utility)
    /// Bumped on delete and on every download start; completions of superseded
    /// epochs write nothing.
    private var epoch: UInt64 = 0
    /// The in-flight install, shared by every caller (recognition kick and
    /// the Settings row download the assets ONCE, together). Class wrapper so
    /// identity comparison works on the owner queue.
    final class InFlightBox {
        let task: Task<TtsInstallOutcome, Never>
        init(task: Task<TtsInstallOutcome, Never>) { self.task = task }
    }

    private var inFlight: InFlightBox?
    /// The ONE lifecycle owner (set by the assembly). When present, install
    /// and delete are delegated to it; this manager stays the file/network
    /// helper.
    weak var lifecycle: TtsModelLifecycle?
    /// Mirrors `state` for off-main reads; authoritative value is `stateState`.
    private let stateLock = NSLock()

    @Published var state: TtsModelState = .idle
    /// 0...1 download progress when `state == .downloading`.
    @Published var downloadProgress: Double = 0
    /// Set on the verified-ready transition; the routing engine observes it to
    /// load the model without blocking recognition. Cleared on delete.
    @Published var verifiedReady: Bool = false

    private var releaseRoot: URL { storageDir.appendingPathComponent("tts").appendingPathComponent(Self.supertonicDirName) }
    private var versionFile: URL { releaseRoot.appendingPathComponent("VERSION") }

    init(storageDir: URL? = nil, downloader: ModelDownloader = ModelDownloader(), session: URLSession = .shared, latestURL: URL? = nil, releaseBase: URL? = nil) {
        self.downloader = downloader
        self.session = session
        self.latestURL = latestURL ?? Self.defaultLatestURL
        self.releaseBase = releaseBase ?? Self.defaultReleaseBase
        if let storageDir {
            self.storageDir = storageDir
        } else {
            self.storageDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                .first!.appendingPathComponent("Auris/Models")
        }
        try? FileManager.default.createDirectory(at: releaseRoot, withIntermediateDirectories: true)
        // Reflect what survived the last run. Reopen trusts the downloader's
        // verified-file markers, not byte sizes: a marker exists only where
        // the full streamed hash passed.
        if cachedRelease() != nil {
            state = .ready
            verifiedReady = true
        }
    }

    // MARK: - State (thread-safe mirror for non-main readers)

    var currentState: TtsModelState {
        stateLock.lock(); defer { stateLock.unlock() }
        return state
    }

    func setState(_ new: TtsModelState, epoch myEpoch: UInt64) {
        queue.async { [weak self] in
            guard let self, self.epoch == myEpoch else { return }
            self.publishState(new)
        }
    }

    private func publishState(_ new: TtsModelState) {
        stateLock.lock()
        state = new
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.state = new
        }
    }

    // MARK: - Discovery

    /// The parsed on-disk release, or nil when absent/incomplete. A release is
    /// complete when a VERSION file names a version, the recorded manifest is
    /// valid, and every asset carries the downloader's verified-file marker —
    /// proof its full streamed hash once matched the manifest pin.
    func cachedRelease() -> TtsRelease? {
        queue.sync {
            cachedReleaseOnQueue()
        }
    }

    /// Runs on `queue` (or before the instance is shared). Reopen trusts only
    /// the downloader's verified-file markers — pin, size AND mtime — never a
    /// bare file or an empty marker, and VERSION must match the manifest.
    private func cachedReleaseOnQueue() -> TtsRelease? {
        guard let version = recordedVersion(),
              let json = try? String(contentsOf: releaseRoot.appendingPathComponent("manifest-\(version).json"), encoding: .utf8),
              let release = try? parseTtsManifest(json, releaseBase: releaseBase)
        else { return nil }
        guard version == release.version else { return nil }
        let dir = versionedDir(version)
        for asset in release.assets {
            let file = dir.appendingPathComponent(asset.name)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
                  (attrs[.size] as? Int) == Int(asset.bytes),
                  downloader.verifiedMarkerMatches(file, sha256: asset.sha256)
            else { return nil }
        }
        return release
    }

    func isSupertonicModelReady() -> Bool {
        cachedRelease() != nil
    }

    func supertonicModelDirectory() -> URL? {
        // A delete in flight owns the bytes: no load may resolve them.
        guard lifecycle?.loadAdmissionOpen != false else { return nil }
        guard let release = cachedRelease() else { return nil }
        return versionedDir(release.version)
    }

    /// Total bytes of the on-disk release, for the Settings row.
    func supertonicModelSizeBytes() -> Int64? {
        guard let release = cachedRelease() else { return nil }
        return release.assets.reduce(0) { $0 + $1.bytes }
    }

    // MARK: - Delete

    /// Deletes the model. Ordered on the owner queue: any download or state
    /// write from an earlier epoch is superseded by the bump below. The
    /// routing engine releases the resident model through its own
    /// `verifiedReady` observation; here we drop the bytes and the state.
    /// Set by the assembly to the routing engine's release path: delete
    /// calls it and AWAITS its settle, so the resident model is released
    /// through the engine actor BEFORE any byte is removed — ordering delete
    /// with the engine's own lifecycle owner, not racing it.
    var deleteReleaseHook: (@Sendable () async -> Void)?

    /// Deletes the model. The delete owns the whole lifecycle: it revokes
    /// the writer (epoch bump) and JOINS it — awaiting the writer's terminal
    /// settle — releases the resident model through the engine actor (the
    /// injected hook, awaited), and only then removes bytes and settles
    /// state. A held download can never write after delete returns; an
    /// install requested after delete never joins a revoked flight into
    /// success; a load started against files being removed fails retryably
    /// (missing assets are not a sticky state) because the engine was
    /// released first.
    func deleteSupertonicModel() async {
        // ONE lifecycle operation through the owner actor when wired.
        if let lifecycle {
            await lifecycle.delete()
            return
        }
        await legacyDelete()
    }

    /// Delete path for direct (unwired) use, e.g. focused tests.
    private func legacyDelete() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                guard let self else { continuation.resume(); return }
                self.epoch &+= 1
                let writer = self.inFlight
                self.inFlight = nil
                let hook = self.deleteReleaseHook
                Task { [weak self] in
                    // JOIN: wait for the revoked writer to reach ITS terminal
                    // settle.
                    if let writer {
                        _ = await writer.task.value
                    }
                    // RELEASE THROUGH THE ENGINE ACTOR, and settle: the hook
                    // returns only when the resident model is released.
                    await hook?()
                    await self?.finishDelete()
                    continuation.resume()
                }
            }
        }
    }

    /// Owner-task only: runs after the writer has settled.
    private func finishDelete() {
        queue.async { [weak self] in
            guard let self else { return }
            try? FileManager.default.removeItem(at: self.releaseRoot)
            try? FileManager.default.createDirectory(at: self.releaseRoot, withIntermediateDirectories: true)
            self.publishState(.idle)
            DispatchQueue.main.async { [weak self] in
                self?.downloadProgress = 0
                self?.verifiedReady = false
            }
            FileLog.shared.addMessage("[VoicePipeline] TTS model deleted")
        }
    }

    // MARK: - Download

    /// Downloads the Supertonic release unless already on disk. Single-flight
    /// per epoch; resumable, SHA-256-verified against the SERVED manifest, and
    /// atomic per file via `ModelDownloader`. Starts only when its caller
    /// decides it may (after the recognition models). Never delays anything:
    /// the whole body runs off the caller's path.
    @discardableResult
    func ensureSupertonicModel() async -> TtsInstallOutcome {
        if let lifecycle {
            return await lifecycle.install()
        }
        return await legacyEnsure()
    }

    // MARK: Lifecycle-actor helpers (the actor owns every decision)

    func isSupertonicModelReadyAsync() async -> Bool {
        isSupertonicModelReady()
    }

    /// Owner queue: nil when the release is already verified on disk;
    /// otherwise bumps the epoch, publishes `.downloading` and spawns THE
    /// writer task. The caller (the lifecycle actor) holds the box until it
    /// has joined the writer's terminal settle.
    func startInstallWriter() async -> InFlightBox? {
        await withCheckedContinuation { (continuation: CheckedContinuation<InFlightBox?, Never>) in
            queue.async { [weak self] in
                guard let self else { continuation.resume(returning: nil); return }
                // Already ON the owner queue: check readiness directly.
                if cachedReleaseOnQueue() != nil || self.inFlight != nil {
                    continuation.resume(returning: self.inFlight)
                    return
                }
                self.epoch &+= 1
                self.publishState(.downloading)
                let myEpoch = self.epoch
                let box = InFlightBox(task: Task { await self.downloadRelease(epoch: myEpoch) })
                self.inFlight = box
                continuation.resume(returning: box)
            }
        }
    }

    /// Owner queue: clears the writer box only if it is still the current
    /// one — never before the caller has joined its settle.
    func clearWriterIfCurrent(box: InFlightBox) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                if self?.inFlight === box { self?.inFlight = nil }
                continuation.resume()
            }
        }
    }

    /// Owner queue: bumps the epoch so the running writer's asset loop and
    /// commit are superseded. The box itself stays held by the lifecycle
    /// actor until joined.
    func revokeInstallWriter() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                self?.epoch &+= 1
                continuation.resume()
            }
        }
    }

    /// Removes the release bytes and settles state; awaited by delete, so
    /// deletion is COMPLETE when it returns.
    func removeReleaseAndSettle() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                guard let self else { continuation.resume(); return }
                try? FileManager.default.removeItem(at: self.releaseRoot)
                try? FileManager.default.createDirectory(at: self.releaseRoot, withIntermediateDirectories: true)
                self.publishState(.idle)
                DispatchQueue.main.async { [weak self] in
                    self?.downloadProgress = 0
                    self?.verifiedReady = false
                }
                FileLog.shared.addMessage("[VoicePipeline] TTS model deleted")
                continuation.resume()
            }
        }
    }

    /// Install path for direct (unwired) use, e.g. focused tests.
    private func legacyEnsure() async -> TtsInstallOutcome {
        if isSupertonicModelReady() { return .installed }
        return await withCheckedContinuation { (continuation: CheckedContinuation<TtsInstallOutcome, Never>) in
            queue.async { [weak self] in
                guard let self else { continuation.resume(returning: .failed); return }
                if let box = self.inFlight {
                    // Single flight: every overlapping caller awaits the ONE
                    // running install — and inherits its outcome. A caller
                    // that joined a flight the delete revoked gets `revoked`,
                    // never success without a model.
                    Task {
                        let outcome = await box.task.value
                        continuation.resume(returning: outcome)
                    }
                    return
                }
                // A download start supersedes everything earlier.
                self.epoch &+= 1
                self.publishState(.downloading)
                let myEpoch = self.epoch
                let box = InFlightBox(task: Task { await self.downloadRelease(epoch: myEpoch) })
                self.inFlight = box
                Task {
                    let outcome = await box.task.value
                    self.clearInFlight(box: box)
                    continuation.resume(returning: outcome)
                }
            }
        }
    }

    private func clearInFlight(box: InFlightBox) {
        queue.async { [weak self] in
            if self?.inFlight === box { self?.inFlight = nil }
        }
    }

    private func downloadRelease(epoch myEpoch: UInt64) async -> TtsInstallOutcome {
        // Staging tied to the VERIFIED manifest identity (the version): every
        // byte lands here, never in the live path, and a retry of the same
        // version resumes over the verified partial files the downloader left.
        var stagingURL: URL?
        do {
            let (data, _) = try await session.data(from: latestURL)
            guard let json = String(data: data, encoding: .utf8) else {
                throw TtsManifestError.invalidJSON
            }
            // Full validation before any byte is installed.
            let release = try parseTtsManifest(json, releaseBase: releaseBase)
            // Staging keyed to the VERIFIED manifest identity: version plus
            // the manifest's own digest. A different release (or manifest)
            // means a different directory — and the stale ones are swept.
            let digest8 = String(SHA256.hash(data: Data(json.utf8)).map { String(format: "%02x", $0) }.joined().prefix(8))
            let stagingKey = "staging-\(release.version)-\(digest8)"
            let staging = releaseRoot.appendingPathComponent(stagingKey)
            stagingURL = staging
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            self.sweepForeignStaging(keeping: stagingKey)

            let total = release.assets.reduce(Int64(0)) { $0 + $1.bytes }
            var done: Int64 = 0
            for asset in release.assets {
                guard let url = URL(string: asset.url) else {
                    throw ModelError.downloadFailed
                }
                // Asset lengths must match the manifest at install time.
                let bytesBefore = done
                let result = await downloader.download(
                    url: url,
                    sha256: asset.sha256,
                    to: staging,
                    progress: { [weak self] fraction in
                        // Progress is published through the owner queue: the
                        // epoch check happens there, never on the caller.
                        guard total > 0, let self else { return }
                        let overall = (Double(bytesBefore) + fraction * Double(asset.bytes)) / Double(total)
                        self.publishProgressIfCurrent(min(max(overall, 0), 1), epoch: myEpoch)
                    }
                )
                if case .failure(let error) = result {
                    // A failed asset keeps its verified siblings: the retry
                    // resumes. Only the failed file itself is dropped. A
                    // superseded attempt (delete won) leaves nothing behind.
                    self.dropUnverifiedFile(staging: staging, name: asset.name)
                    await self.discardStagingIfSuperseded(staging, epoch: myEpoch)
                    return await self.finishEpoch(myEpoch, .failed, error: error)
                }
                // Verified install requires the byte count the manifest pins.
                let file = staging.appendingPathComponent(asset.name)
                let attrs = (try? FileManager.default.attributesOfItem(atPath: file.path)) ?? [:]
                let actual = (attrs[.size] as? Int) ?? 0
                guard actual == Int(asset.bytes) else {
                    self.dropUnverifiedFile(staging: staging, name: asset.name)
                    await self.discardStagingIfSuperseded(staging, epoch: myEpoch)
                    return await self.finishEpoch(myEpoch, .failed, error: TtsManifestError.nonPositiveSize(asset.name))
                }
                done += asset.bytes
            }
            // THE COMMIT: on the owner queue, only while this epoch is still
            // current. A delete (or a newer download) that ran meanwhile
            // discards the staging directory instead.
            let committed: Result<Void, Error> = await withCheckedContinuation { continuation in
                queue.async { [weak self] in
                    guard let self else { continuation.resume(returning: .failure(ModelError.downloadFailed)); return }
                    guard self.epoch == myEpoch else {
                        self.discardStaging(staging)
                        FileLog.shared.addMessage("[VoicePipeline] TTS commit superseded (epoch \(myEpoch)); staging discarded")
                        continuation.resume(returning: .failure(TtsInstallError(message: "commit superseded")))
                        return
                    }
                    do {
                        try self.commitStaging(staging, release: release, manifestJSON: json)
                        continuation.resume(returning: .success(()))
                    } catch {
                        self.discardStaging(staging)
                        continuation.resume(returning: .failure(error))
                    }
                }
            }
            if case .failure(let error) = committed {
                if (error as? TtsInstallError) == TtsInstallError(message: "commit superseded") {
                    // Revoked: the caller's outcome is `revoked`, never success.
                    return .revoked
                }
                return await finishEpoch(myEpoch, .failed, error: error)
            }
            return await finishEpoch(myEpoch, .ready, error: nil)
        } catch {
            // Before the manifest: nothing staged worth keeping, discard.
            if let stagingURL {
                discardStaging(stagingURL)
            }
            return await finishEpoch(myEpoch, .failed, error: error)
        }
    }

    /// Drops only the file that failed (and its marker) so the next attempt
    /// re-downloads it; verified siblings stay for the resume.
    private func dropUnverifiedFile(staging: URL, name: String) {
        try? FileManager.default.removeItem(at: staging.appendingPathComponent(name))
        try? FileManager.default.removeItem(at: staging.appendingPathComponent(name).appendingPathExtension("verified"))
    }

    /// Owner queue only. Moves the staged release into place atomically per
    /// file, then writes VERSION and the manifest copy.
    private func commitStaging(_ staging: URL, release: TtsRelease, manifestJSON: String) throws {
        let dir = versionedDir(release.version)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for asset in release.assets {
            let from = staging.appendingPathComponent(asset.name)
            let to = dir.appendingPathComponent(asset.name)
            if FileManager.default.fileExists(atPath: to.path) {
                try FileManager.default.removeItem(at: to)
            }
            try FileManager.default.moveItem(at: from, to: to)
            // Move the verified marker with the file.
            let markerFrom = from.appendingPathExtension("verified")
            if FileManager.default.fileExists(atPath: markerFrom.path) {
                let markerTo = to.appendingPathExtension("verified")
                if FileManager.default.fileExists(atPath: markerTo.path) {
                    try FileManager.default.removeItem(at: markerTo)
                }
                try FileManager.default.moveItem(at: markerFrom, to: markerTo)
            }
        }
        try release.version.write(to: versionFile, atomically: true, encoding: .utf8)
        try manifestJSON.write(to: releaseRoot.appendingPathComponent("manifest-\(release.version).json"), atomically: true, encoding: .utf8)
        discardStaging(staging)
    }

    private func discardStaging(_ staging: URL) {
        try? FileManager.default.removeItem(at: staging)
    }

    /// Owner queue only. Removes every staging directory that does not match
    /// the verified manifest identity just parsed: staging from other
    /// manifests never survives a new install attempt.
    private func sweepForeignStaging(keeping key: String) {
        let contents = (try? FileManager.default.contentsOfDirectory(at: releaseRoot, includingPropertiesForKeys: nil)) ?? []
        for item in contents where item.lastPathComponent.hasPrefix("staging-") && item.lastPathComponent != key {
            try? FileManager.default.removeItem(at: item)
        }
    }

    /// Owner queue only: a superseded attempt (delete won mid-download)
    /// discards what the old writer staged, so no staging survives delete.
    private func discardStagingIfSuperseded(_ staging: URL, epoch myEpoch: UInt64) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                guard let self else { continuation.resume(); return }
                if self.epoch != myEpoch {
                    self.discardStaging(staging)
                }
                continuation.resume()
            }
        }
    }

    /// Runs the epoch check on the owner queue, then publishes on main.
    private func publishProgressIfCurrent(_ fraction: Double, epoch myEpoch: UInt64) {
        queue.async { [weak self] in
            guard let self, self.epoch == myEpoch else { return }
            DispatchQueue.main.async { [weak self] in
                self?.downloadProgress = fraction
            }
        }
    }

    /// Settles an epoch's terminal state unless a newer epoch superseded it.
    private func finishEpoch(_ myEpoch: UInt64, _ newState: TtsModelState, error: Error?) async -> TtsInstallOutcome {
        await withCheckedContinuation { (continuation: CheckedContinuation<TtsInstallOutcome, Never>) in
            queue.async { [weak self] in
                guard let self else { continuation.resume(returning: .failed); return }
                guard self.epoch == myEpoch else {
                    // A newer delete or install superseded this writer: the
                    // caller's outcome is `revoked`, never success.
                    FileLog.shared.addMessage("[VoicePipeline] TTS operation superseded (epoch \(myEpoch))")
                    continuation.resume(returning: .revoked)
                    return
                }
                self.publishState(newState)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if newState == .ready {
                        self.downloadProgress = 1
                        self.verifiedReady = true
                    }
                }
                if let error {
                    FileLog.shared.addMessage("[VoicePipeline] TTS download failed: \(error)")
                    continuation.resume(returning: .failed)
                } else {
                    FileLog.shared.addMessage("[VoicePipeline] TTS release verified and ready")
                    continuation.resume(returning: .installed)
                }
            }
        }
    }

    private func currentEpoch() async -> UInt64 {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(returning: self?.epoch ?? 0)
            }
        }
    }

    private func versionedDir(_ version: String) -> URL {
        releaseRoot.appendingPathComponent(version)
    }

    private func recordedVersion() -> String? {
        guard let raw = try? String(contentsOf: versionFile, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
