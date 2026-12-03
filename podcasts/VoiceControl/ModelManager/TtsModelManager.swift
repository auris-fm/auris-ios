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

    var errorDescription: String? {
        switch self {
        case .invalidJSON: return "TTS manifest JSON is invalid"
        case .missingAsset(let name): return "TTS manifest must contain \(name)"
        case .duplicateAsset(let name): return "TTS manifest lists \(name) twice"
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

func parseTtsManifest(_ json: String) throws -> TtsRelease {
    guard let data = json.data(using: .utf8),
          let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let version = root["version"] as? String,
          let assets = root["assets"] as? [String: Any]
    else {
        throw TtsManifestError.invalidJSON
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

/// Owns the on-disk local voice model: discovery against `latest.json`,
/// download through the recognition pipeline's downloader (resumable,
/// SHA-256-pinned, atomic), verification, deletion, and its published state
/// for the Settings row. Storage layout mirrors the release hosting:
/// `<storage>/tts/supertonic-3-int8/<version>/<files>`.
final class TtsModelManager: ObservableObject {
    static let supertonicDirName = "supertonic-3-int8"
    private static let latestURL = URL(string: "https://download.auris.fm/tts/supertonic-3-int8/latest.json")!

    private let downloader: ModelDownloader
    private let storageDir: URL
    private let session: URLSession

    /// Serialized downloads: one ensure-model chain at a time, so a Settings
    /// re-tap and the post-`ModelsReady` kick can never interleave writers.
    private var ensureTask: Task<Result<Void, Error>, Never>?

    @Published var state: TtsModelState = .idle
    /// 0...1 download progress when `state == .downloading`.
    @Published var downloadProgress: Double = 0

    private var releaseRoot: URL { storageDir.appendingPathComponent("tts").appendingPathComponent(Self.supertonicDirName) }
    private var versionFile: URL { releaseRoot.appendingPathComponent("VERSION") }

    private let latestURL: URL

    init(storageDir: URL? = nil, downloader: ModelDownloader = ModelDownloader(), session: URLSession = .shared, latestURL: URL? = nil) {
        self.downloader = downloader
        self.session = session
        self.latestURL = latestURL ?? Self.latestURL
        if let storageDir {
            self.storageDir = storageDir
        } else {
            self.storageDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                .first!.appendingPathComponent("Auris/Models")
        }
        try? FileManager.default.createDirectory(at: releaseRoot, withIntermediateDirectories: true)
        // Reflect what survived the last run: a complete release dir shows ready.
        if cachedRelease() != nil {
            state = .ready
        }
    }

    /// The parsed on-disk release, or nil when absent/incomplete. A release is
    /// complete when a VERSION file names a version and every Supertonic asset
    /// of the recorded manifest sits in that version's directory with the
    /// manifest's byte size.
    func cachedRelease() -> TtsRelease? {
        guard let version = recordedVersion(),
              let json = try? String(contentsOf: releaseRoot.appendingPathComponent("manifest-\(version).json"), encoding: .utf8),
              let release = try? parseTtsManifest(json)
        else { return nil }
        let dir = versionedDir(version)
        for asset in release.assets {
            let file = dir.appendingPathComponent(asset.name)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let size = attrs[.size] as? NSNumber,
                  size.int64Value == asset.bytes
            else { return nil }
        }
        return release
    }

    func isSupertonicModelReady() -> Bool {
        cachedRelease() != nil
    }

    func supertonicModelDirectory() -> URL? {
        guard let release = cachedRelease() else { return nil }
        return versionedDir(release.version)
    }

    /// Total bytes of the on-disk release, for the Settings row.
    func supertonicModelSizeBytes() -> Int64? {
        guard let release = cachedRelease() else { return nil }
        return release.assets.reduce(0) { $0 + $1.bytes }
    }

    /// Deletes the model. `LocalVoiceTtsEngine` releases the resident model
    /// through the routing engine; here we drop the bytes and the state.
    func deleteSupertonicModel() {
        ensureTask?.cancel()
        ensureTask = nil
        try? FileManager.default.removeItem(at: releaseRoot)
        try? FileManager.default.createDirectory(at: releaseRoot, withIntermediateDirectories: true)
        state = .idle
        downloadProgress = 0
        FileLog.shared.addMessage("[VoicePipeline] TTS model deleted")
    }

    /// Downloads the Supertonic release unless already on disk. Single-flight;
    /// resumable, SHA-256-verified, atomic per file via `ModelDownloader`.
    /// The recognition pipeline's downloader does the network policy; this
    /// starts only when its caller decides it may (after recognition models).
    @discardableResult
    func ensureSupertonicModel() async -> Result<Void, Error> {
        if isSupertonicModelReady() { return .success(()) }
        if let running = ensureTask {
            return await running.value
        }
        let task = Task<Result<Void, Error>, Never> { [weak self] in
            guard let self else { return .success(()) }
            defer { self.ensureTask = nil }
            return await self.downloadRelease()
        }
        ensureTask = task
        return await task.value
    }

    private func downloadRelease() async -> Result<Void, Error> {
        await MainActor.run {
            state = .downloading
            downloadProgress = 0
        }
        do {
            let (data, _) = try await session.data(from: latestURL)
            guard let json = String(data: data, encoding: .utf8) else {
                throw TtsManifestError.invalidJSON
            }
            let release = try parseTtsManifest(json)
            let dir = versionedDir(release.version)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            let total = release.assets.reduce(Int64(0)) { $0 + $1.bytes }
            var done: Int64 = 0
            for asset in release.assets {
                guard let url = URL(string: asset.url) else {
                    throw ModelError.downloadFailed
                }
                let bytesBefore = done
                let result = await downloader.download(
                    url: url,
                    sha256: asset.sha256,
                    to: dir,
                    progress: { [weak self] fraction in
                        guard total > 0 else { return }
                        let overall = (Double(bytesBefore) + fraction * Double(asset.bytes)) / Double(total)
                        Task { @MainActor in
                            self?.downloadProgress = min(max(overall, 0), 1)
                        }
                    }
                )
                if case .failure(let error) = result {
                    await MainActor.run { state = .failed }
                    FileLog.shared.addMessage("[VoicePipeline] TTS download failed: \(error)")
                    return .failure(error)
                }
                done += asset.bytes
            }
            try release.version.write(to: versionFile, atomically: true, encoding: .utf8)
            try json.write(to: releaseRoot.appendingPathComponent("manifest-\(release.version).json"), atomically: true, encoding: .utf8)
            await MainActor.run {
                state = .ready
                downloadProgress = 1
            }
            FileLog.shared.addMessage("[VoicePipeline] TTS release \(release.version) ready")
            return .success(())
        } catch {
            await MainActor.run { state = .failed }
            FileLog.shared.addMessage("[VoicePipeline] TTS download failed: \(error)")
            return .failure(error)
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
