import XCTest
@testable import podcasts

/// Part 1 launch wiring: the onboarding voice plan (which models to fetch for this phone's
/// language) and the launch-time starter that begins the download independent of the
/// microphone permission and of voice ever being enabled.
final class OnboardingVoicePlanTests: XCTestCase {

    func test_plan_invalidManifestURL_failsInsteadOfCrashing() throws {
        let json = """
        {"version":"v9","quant":"q8","assets":{
          "model.gguf":{"url":"not a url at all","bytes":1000,"sha256":"abc"},
          "classifier.bin":{"url":"https://download.auris.fm/c.bin","bytes":1000,"sha256":"abd"},
          "label_map.json":{"url":"https://download.auris.fm/l.json","bytes":1000,"sha256":"abe"}},
         "router_input_format":"english_v1"}
        """
        let release = try parseLfmManifest(json)
        let plan = OnboardingVoicePlanProvider.plan(languageCode: "en", modelsRoot: FileManager.default.temporaryDirectory, lfmRelease: release)
        XCTAssertNil(plan, "a bad server URL must fail the plan, never crash the launch")
    }


    private var modelsRoot: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("VoicePlanTests-\(UUID().uuidString)", isDirectory: true)
    }

    // MARK: - plan provider

    func test_provider_zh_buildsSenseVoicePlan_inItsBackendDirectory() throws {
        let plan = try XCTUnwrap(OnboardingVoicePlanProvider.plan(languageCode: "zh", modelsRoot: modelsRoot))
        let names = plan.files.map(\.name)
        let expected = SenseVoiceBackend(modelDir: modelsRoot.path + "/sensevoice-model")
            .requiredModel.files.map { "sensevoice-model/\($0.filename)" }
        XCTAssertEqual(Set(names), Set(expected),
                       "the same assets the recognizer needs, installed in its directory")
        XCTAssertTrue(plan.files.allSatisfy { $0.url.absoluteString.hasPrefix("https://") })
        XCTAssertEqual(plan.totalBytes, plan.files.reduce(0) { $0 + $1.bytes })
        XCTAssertGreaterThan(plan.totalBytes, 100_000_000, "the plan carries the declared asset sizes for the free-space check")
    }

    func test_provider_fr_buildsCanaryPlan_inItsBackendDirectory() throws {
        let plan = try XCTUnwrap(OnboardingVoicePlanProvider.plan(languageCode: "fr", modelsRoot: modelsRoot))
        let names = plan.files.map(\.name)
        let expected = CanaryFlashBackend(modelDir: modelsRoot.path + "/canary-flash-model", srcLang: "fr")
            .requiredModel.files.map { "canary-flash-model/\($0.filename)" }
        XCTAssertEqual(Set(names), Set(expected),
                       "Canary for the fr/de/es family, installed in its directory")
    }

    func test_provider_unsupportedLanguage_hasNoPlan() {
        XCTAssertNil(OnboardingVoicePlanProvider.plan(languageCode: "it", modelsRoot: modelsRoot))
    }

    func test_provider_supportedLanguageFamilies_areTheEightVoiceLanguages() {
        let supported = ["en", "zh", "ja", "ko", "yue", "de", "es", "fr"]
        for lang in supported {
            XCTAssertNotNil(OnboardingVoicePlanProvider.plan(languageCode: lang, modelsRoot: modelsRoot), lang)
        }
    }

    // MARK: - launch starter

    func test_starter_start_downloadsAtLaunch_withoutAnyMicrophoneInvolvement() async {
        let starter = LaunchModelDownload(
            languageCode: "zh",
            modelsRoot: modelsRoot,
            verifiedCheck: { false },
            downloader: CountingDownloader(result: .success(()))
        )
        await starter.startAndWait()
        XCTAssertTrue(starter.didBeginDownload, "the download runs from launch alone")
        XCTAssertEqual(starter.schedulerState, ModelDownloadScheduler.State.ready)
        starter.stop()
    }

    func test_starter_unsupportedLanguage_neverDownloads() async {
        let starter = LaunchModelDownload(
            languageCode: "it",
            modelsRoot: modelsRoot,
            verifiedCheck: { false },
            downloader: CountingDownloader(result: .success(()))
        )
        await starter.startAndWait()
        XCTAssertFalse(starter.didBeginDownload)
        starter.stop()
    }

    func test_starter_verifiedModels_neverRedownload() async {
        let starter = LaunchModelDownload(
            languageCode: "en",
            modelsRoot: modelsRoot,
            verifiedCheck: { true },
            downloader: CountingDownloader(result: .success(()))
        )
        await starter.startAndWait()
        XCTAssertFalse(starter.didBeginDownload, "verified models are never redownloaded")
        starter.stop()
    }

    func test_starter_secondStart_isANoop() async {
        let starter = LaunchModelDownload(
            languageCode: "en",
            modelsRoot: modelsRoot,
            verifiedCheck: { false },
            downloader: CountingDownloader(result: .success(()))
        )
        await starter.startAndWait()
        let firstState = starter.schedulerState
        await starter.startAndWait()
        XCTAssertEqual(starter.schedulerState, firstState, "arming once only")
        starter.stop()
    }
}
