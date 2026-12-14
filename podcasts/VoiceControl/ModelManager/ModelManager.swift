import Foundation
import CryptoKit
import PocketCastsUtils

struct LfmAsset: Equatable {
    let name: String
    let url: String
    let bytes: Int64
    let sha256: String
}

struct LfmRelease: Equatable {
    let version: String
    let quant: String?
    let requiredAssets: [LfmAsset]
    /// Manifest `router_input_format`. Missing → `.englishV1`; never inferred from version.
    let routerInputFormat: RouterInputFormat
}

enum LfmManifestError: Error, LocalizedError, Equatable {
    case missingAsset(String)
    case invalidJSON
    case unsupportedInputFormat(String)

    var errorDescription: String? {
        switch self {
        case .missingAsset(let name): return "LFM manifest must contain \(name)"
        case .invalidJSON: return "LFM manifest JSON is invalid"
        case .unsupportedInputFormat(let format): return "Unsupported router_input_format: \(format)"
        }
    }
}

func parseLfmManifest(_ json: String) throws -> LfmRelease {
    guard let data = json.data(using: .utf8),
          let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let version = root["version"] as? String,
          let assets = root["assets"] as? [String: Any]
    else {
        throw LfmManifestError.invalidJSON
    }

    let requiredNames = [
        ModelManager.lfmModelFilename,
        ModelManager.lfmClassifierFilename,
        ModelManager.lfmLabelMapFilename,
    ]
    let requiredAssets: [LfmAsset] = try requiredNames.map { name in
        guard let asset = assets[name] as? [String: Any],
              let url = asset["url"] as? String,
              let sha256 = asset["sha256"] as? String
        else {
            throw LfmManifestError.missingAsset(name)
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
            throw LfmManifestError.missingAsset(name)
        }
        return LfmAsset(name: name, url: url, bytes: bytes, sha256: sha256)
    }
    let format = RouterInputFormat.parse(root["router_input_format"] as? String)
    let quantRaw = root["quant"] as? String
    let quant = quantRaw.flatMap { value in
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    return LfmRelease(
        version: version,
        quant: quant,
        requiredAssets: requiredAssets,
        routerInputFormat: format
    )
}

class ModelManager: ObservableObject {
    static let lfmModelFilename = "model.gguf"
    static let lfmClassifierFilename = "classifier.bin"
    static let lfmLabelMapFilename = "label_map.json"
    private static let lfmManifestFilename = "manifest.json"
    static let lfmLatestURL = URL(string: "https://download.auris.fm/function-call/latest.json")!

    private let downloader: ModelDownloader
    private let storageDir: URL
    private let session: URLSession

    var lfmDir: URL { storageDir.appendingPathComponent("function-call") }
    var lfmModelFile: URL { lfmDir.appendingPathComponent(Self.lfmModelFilename) }
    var lfmClassifierFile: URL { lfmDir.appendingPathComponent(Self.lfmClassifierFilename) }
    var lfmLabelMapFile: URL { lfmDir.appendingPathComponent(Self.lfmLabelMapFilename) }
    private var lfmManifestFile: URL { lfmDir.appendingPathComponent(Self.lfmManifestFilename) }
    var lfmManifestURL: URL { lfmManifestFile }

    init(
        storageDir: URL? = nil,
        downloader: ModelDownloader = ModelDownloader(),
        session: URLSession = .shared
    ) {
        self.downloader = downloader
        self.session = session
        if let storageDir {
            self.storageDir = storageDir
        } else {
            self.storageDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                .first!.appendingPathComponent("Auris/Models")
        }
        try? FileManager.default.createDirectory(at: self.storageDir, withIntermediateDirectories: true)
    }

    func isLfmModelReady() -> Bool {
        guard let release = cachedLfmRelease(),
              release.routerInputFormat.isReadyForInference
        else {
            return false
        }
        return release.requiredAssets.allSatisfy { asset in
            let file = lfmDir.appendingPathComponent(asset.name)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let size = attrs[.size] as? NSNumber,
                  size.int64Value == asset.bytes
            else {
                return false
            }
            return lfmAssetLooksIntact(name: asset.name, file: file)
        }
    }

    /// Parsed on-disk release when the manifest is present and valid JSON; nil otherwise.
    func cachedLfmRelease() -> LfmRelease? {
        guard FileManager.default.fileExists(atPath: lfmManifestFile.path),
              let json = try? String(contentsOf: lfmManifestFile, encoding: .utf8),
              let release = try? parseLfmManifest(json)
        else {
            return nil
        }
        return release
    }

    /// Deletes on-disk LFM assets so the next `ensureLfmModel` re-downloads.
    /// Used when size-ok files still fail native load (corrupt-but-same-size).
    func invalidateLfmModel() {
        let names = [
            Self.lfmModelFilename,
            Self.lfmClassifierFilename,
            Self.lfmLabelMapFilename,
            Self.lfmManifestFilename,
        ]
        for name in names {
            let url = lfmDir.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: url)
        }
    }

    func lfmReleaseVersion() -> String? {
        cachedLfmRelease()?.version
    }

    func lfmRouterInputFormat() -> RouterInputFormat? {
        cachedLfmRelease()?.routerInputFormat
    }

    func lfmQuant() -> String? {
        cachedLfmRelease()?.quant
    }

    func ensureLfmModel() async -> Result<Void, Error> {
        if isLfmModelReady() { return .success(()) }
        do {
            try FileManager.default.createDirectory(at: lfmDir, withIntermediateDirectories: true)
            let (data, _) = try await session.data(from: Self.lfmLatestURL)
            guard let manifest = String(data: data, encoding: .utf8) else {
                throw LfmManifestError.invalidJSON
            }
            let release = try parseLfmManifest(manifest)
            if !release.routerInputFormat.isReadyForInference {
                return .failure(LfmManifestError.unsupportedInputFormat(release.routerInputFormat.wireName))
            }
            // Voice never downloads on its own: the launch plan carries the router when
            // it is running; this path only fetches what the scheduler left missing.
            let modelFiles = release.requiredAssets.map { asset in
                ModelFile(url: URL(string: asset.url) ?? URL(fileURLWithPath: "/dev/null"),
                          filename: asset.name,
                          sha256: asset.sha256)
            }
            let gateResult = await VoiceModelGate.awaitInstalled(files: modelFiles, dir: lfmDir, downloader: downloader)
            if case .failure(let error) = gateResult {
                return .failure(error)
            }
            try manifest.write(to: lfmManifestFile, atomically: true, encoding: .utf8)
            FileLog.shared.addMessage("[VoicePipeline] Release \(release.version) ready")
            return .success(())
        } catch {
            FileLog.shared.addMessage("[VoicePipeline] Download failed: \(error)")
            return .failure(error)
        }
    }

    /// Cheap integrity beyond byte-size: classifier magic + parseable label map.
    /// GGUF relies on native load failure → `invalidateLfmModel` re-download.
    private func lfmAssetLooksIntact(name: String, file: URL) -> Bool {
        switch name {
        case Self.lfmClassifierFilename:
            guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
            defer { try? handle.close() }
            let magic = handle.readData(ofLength: 4)
            return magic == Data("LFMC".utf8)
        case Self.lfmLabelMapFilename:
            guard let data = try? Data(contentsOf: file),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["labels"] as? [Any] != nil
            else {
                return false
            }
            return true
        default:
            return true
        }
    }
}
