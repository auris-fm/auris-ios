import CryptoKit
import XCTest
@testable import podcasts

/// Blocker 1, final shape: voice has exactly one downloader (the launch scheduler) and
/// never participates in it. A voice start checks disk-verified Ready and returns blocked
/// at once when it isn't Ready — no waiting, no fetching. And every file a backend can
/// load is in the launch plan for its language.
final class VoiceModelGateTests: XCTestCase {

    private var dir: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("VoiceGateTests-\(UUID().uuidString)", isDirectory: true)
    }

    private func file(_ name: String, payload: Data) -> ModelFile {
        ModelFile(
            url: URL(string: "https://example.invalid/\(name)")!,
            filename: name,
            sha256: CryptoKit.SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        )
    }

    func test_voiceStart_whenReady_returnsSuccessWithoutAnyDownload() async throws {
        let target = dir.appendingPathComponent("sensevoice-model")
        let payload = Data("ready-on-disk".utf8)
        let modelFile = file("model.int8.onnx", payload: payload)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try payload.write(to: target.appendingPathComponent("model.int8.onnx"))

        let started = Date()
        let result = await VoiceModelGate.awaitInstalled(files: [modelFile], dir: target)
        guard case .success = result else { return XCTFail("installed files read as Ready") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "no waiting: Ready is a disk check")
    }

    func test_voiceStart_whenNotReady_returnsBlockedAtOnce_zeroDownloads() async throws {
        let target = dir.appendingPathComponent("sensevoice-model")
        let modelFile = file("model.int8.onnx", payload: Data("missing".utf8))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)

        let started = Date()
        let result = await VoiceModelGate.awaitInstalled(files: [modelFile], dir: target)
        guard case .failure = result else { return XCTFail("missing files must block voice") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "blocked at once, with no waiting and no download")
    }

    func test_everyBackendFileIsInTheLaunchPlan_forItsLanguage() throws {
        for language in ["en", "zh", "ja", "ko", "yue"] {
            let backend = SenseVoiceBackend(modelDir: "").requiredModel
            let plan = try XCTUnwrap(OnboardingVoicePlanProvider.plan(languageCode: language, modelsRoot: FileManager.default.temporaryDirectory))
            let planNames = Set(plan.files.map { ($0.name as NSString).lastPathComponent })
            for file in backend.files {
                XCTAssertTrue(planNames.contains(file.filename), "\(file.filename) missing from the \(language) plan")
            }
        }
        for language in ["de", "es", "fr"] {
            let backend = CanaryFlashBackend(modelDir: "", srcLang: language).requiredModel
            let plan = try XCTUnwrap(OnboardingVoicePlanProvider.plan(languageCode: language, modelsRoot: FileManager.default.temporaryDirectory))
            let planNames = Set(plan.files.map { ($0.name as NSString).lastPathComponent })
            for file in backend.files {
                XCTAssertTrue(planNames.contains(file.filename), "\(file.filename) missing from the \(language) plan")
            }
        }
    }
}
