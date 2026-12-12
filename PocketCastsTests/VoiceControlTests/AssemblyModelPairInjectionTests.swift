import XCTest
@testable import podcasts

/// THE PAIR RULE: `inference` and `modelManager` are one coherence pair. The assembly's mixed
/// branch used to fill a missing half with a production default — `ModelManager()` reaches the
/// network on arm — so a partial injection silently bypassed an offline fixture and leaked real
/// downloads into unrelated suites (the root cause PR 139 fixed class by class). The build now
/// refuses a partial injection through `modelPairInjectionError`, the ONE production decision
/// site, which the build itself consults before any wiring. `clientFactory` and `cloudConfig`
/// are deliberately not a pair, and that is pinned through the REAL build path below.
@MainActor
final class AssemblyModelPairInjectionTests: XCTestCase {

    // MARK: - The production decision site (what the build consults)

    func test_inferenceWithoutModelManager_isRejected() {
        let error = VoiceControlAssembly.modelPairInjectionError(
            inference: FakeLfmInference(),
            modelManager: nil
        )
        XCTAssertNotNil(error, "inference injected without modelManager must be rejected")
        XCTAssertTrue(error?.contains("modelManager") ?? false, "the rejection must name the missing half")
    }

    func test_modelManagerWithoutInference_isRejected() {
        let manager = ModelManager(
            storageDir: FileManager.default.temporaryDirectory
                .appendingPathComponent("pair_check_\(UUID().uuidString)")
        )
        let error = VoiceControlAssembly.modelPairInjectionError(
            inference: nil,
            modelManager: manager
        )
        XCTAssertNotNil(error, "modelManager injected without inference must be rejected")
        XCTAssertTrue(error?.contains("inference") ?? false, "the rejection must name the missing half")
    }

    func test_bothNil_isAccepted() {
        let error = VoiceControlAssembly.modelPairInjectionError(
            inference: nil,
            modelManager: nil
        )
        XCTAssertNil(error, "no injection is the production shape and must be accepted")
    }

    func test_bothInjected_isAccepted() {
        let manager = ModelManager(
            storageDir: FileManager.default.temporaryDirectory
                .appendingPathComponent("pair_check_\(UUID().uuidString)")
        )
        let error = VoiceControlAssembly.modelPairInjectionError(
            inference: FakeLfmInference(),
            modelManager: manager
        )
        XCTAssertNil(error, "a complete offline pair must be accepted")
    }

    // MARK: - Independent cloud inputs through the REAL build path

    /// `clientFactory` alone is a legitimate offline shape (the offline fixtures on main use it):
    /// the build must go through without tripping any injection check. A trap here fails the
    /// test process, so reaching the assertion IS the proof.
    func test_buildWithClientFactoryAlone_builds() {
        let service = VoiceControlAssembly().buildVoiceControlService(capture: FakeAudioCapture(), clientFactory: { CloudRouteClient(baseURL: "127.0.0.1:1") }, audioFeedbackRenderer: AssembledServiceStubbing.stubRenderer())
        // A non-nil service proves the build passed the injection checks AND reached the
        // cloud sink wiring — a nil return from earlier setup would hide a silent refusal.
        XCTAssertNotNil(service, "an independent clientFactory must produce a built service")
        service?.stop()
    }

    /// `cloudConfig` alone feeds only the sink's `isConfigured` probe — also legitimate, and the
    /// build must accept it without requiring a clientFactory.
    func test_buildWithCloudConfigAlone_builds() {
        let config = CloudConfig(defaults: UserDefaults(suiteName: "pair_check_\(UUID().uuidString)")!)
        let service = VoiceControlAssembly().buildVoiceControlService(
            capture: FakeAudioCapture(),
            audioFeedbackRenderer: AssembledServiceStubbing.stubRenderer(),
            cloudConfig: config
        )
        XCTAssertNotNil(service, "an independent cloudConfig must produce a built service")
        service?.stop()
    }

    /// The complete offline pair goes through the real build path unchanged.
    func test_buildWithCompletePair_builds() {
        let manager = ModelManager(
            storageDir: FileManager.default.temporaryDirectory
                .appendingPathComponent("pair_check_\(UUID().uuidString)")
        )
        seedLfmAssetsForTestingForPositive(manager: manager)
        let service = VoiceControlAssembly().buildVoiceControlService(
            capture: FakeAudioCapture(),
            inference: FakeLfmInference(),
            modelManager: manager, audioFeedbackRenderer: AssembledServiceStubbing.stubRenderer() )
        XCTAssertNotNil(service, "a complete offline pair must build a service")
        service?.stop()
    }
}
