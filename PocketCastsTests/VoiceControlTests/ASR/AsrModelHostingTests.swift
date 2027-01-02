@testable import podcasts
import XCTest

/// recognition-pipeline.md "ASR Model Hosting": the ASR models are served from our
/// own bucket (https://download.auris.fm), never from a third-party mirror; each is
/// an immutable copy of the upstream sherpa-onnx export at a pinned upstream
/// revision, `asr/<model-id>/<upstream-revision>/<file>`, with the SHA-256 the apps
/// already pin. Red on any tree whose backends still point at hf-mirror / resolve/main.
final class AsrModelHostingTests: XCTestCase {
    func testTheRecognizerModelsComeFromOurHostAtAPinnedRevision() throws {
        let senseVoice = SenseVoiceBackend(modelDir: "").requiredModel
        XCTAssertEqual(senseVoice.id, "sensevoice")
        for file in senseVoice.files {
            XCTAssertEqual(file.url.host, "download.auris.fm", "\(file.filename) is not served from download.auris.fm")
            XCTAssertTrue(file.url.path.hasPrefix("/asr/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/2365baeacb507f821a0c8120fcee3d484dba7a07/"), "\(file.filename) is not at the pinned SenseVoice revision: \(file.url.path)")
            XCTAssertFalse(file.url.absoluteString.contains("resolve/main"), "\(file.filename) still points at a mutable resolve/main URL")
        }
        XCTAssertEqual(senseVoice.files.map(\.filename), ["model.int8.onnx", "tokens.txt"])
        XCTAssertEqual(senseVoice.files.map(\.sha256), [
            "c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51",
            "f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc"
        ] as [String?])

        let canary = CanaryFlashBackend(modelDir: "", srcLang: "de").requiredModel
        XCTAssertEqual(canary.id, "canary-flash")
        for file in canary.files {
            XCTAssertEqual(file.url.host, "download.auris.fm", "\(file.filename) is not served from download.auris.fm")
            XCTAssertTrue(file.url.path.hasPrefix("/asr/sherpa-onnx-nemo-canary-180m-flash-en-es-de-fr-int8/9077164e0d3dd1d5353743e89ceaa1d3a770838c/"), "\(file.filename) is not at the pinned Canary revision: \(file.url.path)")
            XCTAssertFalse(file.url.absoluteString.contains("resolve/main"), "\(file.filename) still points at a mutable resolve/main URL")
        }
        XCTAssertEqual(canary.files.map(\.filename), ["encoder.int8.onnx", "decoder.int8.onnx", "tokens.txt"])
        XCTAssertEqual(canary.files.map(\.sha256), [
            "7a75b4e2a5857a6dcc0819503bbe3fad66943db4a3ccf21d3f27c633667d303f",
            "e41a2ab9c0c2fe81a1e8ade5a45fb02a74bc4db7d1f91b89a54a25e2cf79cba2",
            "2dae6fc7815f9640645e0c765522b278ee0cef49b482d91f6913e334628d3e77"
        ] as [String?])
    }

    func testTheRecognizerSourcesAreCreditedOnTheLicencesScreen() throws {
        let testDir = try XCTUnwrap((#filePath as NSString).deletingLastPathComponent) // .../ASR
        let testsRoot = try XCTUnwrap((testDir as NSString).deletingLastPathComponent) // .../VoiceControlTests
        let unitTests = try XCTUnwrap((testsRoot as NSString).deletingLastPathComponent) // .../PocketCastsTests
        let repo = try XCTUnwrap((unitTests as NSString).deletingLastPathComponent) // checkout root
        let html = try String(contentsOf: URL(fileURLWithPath: repo).appendingPathComponent("podcasts/acknowledgements.html"), encoding: .utf8)

        XCTAssertTrue(html.contains("SenseVoiceSmall by FunAudioLLM / FunASR, Alibaba Group"), "the licences screen does not credit SenseVoiceSmall")
        XCTAssertTrue(html.contains("huggingface.co/FunAudioLLM/SenseVoiceSmall"), "the licences screen does not link SenseVoiceSmall's source")
        XCTAssertTrue(html.contains("FunASR Model Open Source License Agreement v1.1"), "the licences screen does not name SenseVoiceSmall's licence")
        XCTAssertTrue(html.contains("Canary-180m-flash by NVIDIA"), "the licences screen does not credit Canary 180M Flash")
        XCTAssertTrue(html.contains("huggingface.co/nvidia/canary-180m-flash"), "the licences screen does not link Canary's source")
        XCTAssertTrue(html.contains("Creative Commons Attribution 4.0 International"), "the licences screen does not name Canary's licence")
    }
}
