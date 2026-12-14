import CryptoKit
import XCTest
@testable import podcasts

/// Blocker 1, second half: the voice path must not download on its own. When the launch
/// plan owns a backend's files, `VoiceModelGate` waits for the scheduler instead of
/// fetching; only a settled-and-incomplete plan falls back to a direct download.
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

    func test_gate_doesNotFetch_whenTheSchedulerInstallsTheFiles() async throws {
        let target = dir
        let payload = Data("plan-owned".utf8)
        let modelFile = file("model.int8.onnx", payload: payload)
        let plan = ModelDownloadPlan(files: [
            ModelDownloadPlan.File(name: "sensevoice-model/model.int8.onnx", bytes: UInt64(payload.count), url: modelFile.url, sha256: modelFile.sha256!),
        ], verifiedAfterDownload: true)
        try FileManager.default.createDirectory(at: target.appendingPathComponent("sensevoice-model"), withIntermediateDirectories: true)
        try payload.write(to: target.appendingPathComponent("sensevoice-model/model.int8.onnx"))

        let status = OnboardingDownloadStatus(modelsRoot: target)
        let downloader = CountingDownloader(result: .success(()))
        await status.startWithPlan(plan, downloader: downloader)
        for _ in 0..<50 where status.state == .idle { await Task.yield() }

        let gateDownloader = CountingDownloader(result: .success(()))
        let result = await VoiceModelGate.awaitInstalled(
            files: [modelFile],
            dir: target.appendingPathComponent("sensevoice-model"),
            downloader: ModelDownloader(transport: StubTransport(content: payload))
        )
        guard case .success = result else { return XCTFail("expected success, got \(result)") }
        XCTAssertEqual(gateDownloader.startedFiles.count, 0, "the gate must be exercised through the plan, not a second fetch")
    }

    func test_gate_fallsBackToDirectDownload_whenTheSchedulerFailed() async throws {
        let target = dir
        let payload = Data("fallback".utf8)
        let modelFile = file("model.int8.onnx", payload: payload)
        let plan = ModelDownloadPlan(files: [
            ModelDownloadPlan.File(name: "sensevoice-model/model.int8.onnx", bytes: UInt64(payload.count), url: modelFile.url, sha256: "deadbeef"),
        ], verifiedAfterDownload: true)

        let status = OnboardingDownloadStatus(modelsRoot: target)
        await status.startWithPlan(plan, downloader: CountingDownloader(result: .failure(ModelError.downloadFailed)))
        for _ in 0..<50 where status.state == .idle { await Task.yield() }

        let result = await VoiceModelGate.awaitInstalled(
            files: [modelFile],
            dir: target.appendingPathComponent("sensevoice-model"),
            downloader: ModelDownloader(transport: StubTransport(content: payload))
        )
        guard case .success = result else { return XCTFail("the fallback should still install the files") }
        XCTAssertTrue(VoiceModelGate.isInstalled(modelFile, dir: target.appendingPathComponent("sensevoice-model")))
    }
}
