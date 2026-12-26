import XCTest
@testable import podcasts

/// Verifies the assembly honours the injected TTS engine (warm-up lands on the
/// stub, exactly once, with the app's own localization, matching the spoken
/// lines). `ttsEngine` is a REQUIRED
/// parameter of `buildVoiceControlService` — the compiler, not a grep, stops a
/// caller from forgetting it. Background: the real engine's `warmUp` reaches
/// the system speech service synchronously on a cooperative-pool worker, and a
/// suite that builds services repeatedly saturates the pool (10/10 workers
/// blocked in `stall-sample-83958.log`).
@MainActor
final class TtsEngineInjectionTests: XCTestCase {
    func testAssemblyBuildUsesInjectedTtsEngineAndWarmsIt() async throws {
        let stub = StubTtsEngine()
        let service = try XCTUnwrap(
            VoiceControlAssembly().buildVoiceControlService(ttsEngine: stub),
            "assembly failed to build a service with an injected TTS engine"
        )
        // warmUp is fired off the construction path on a MainActor task; give
        // it a short, bounded window to land on the stub.
        let deadline = Date().addingTimeInterval(5)
        while stub.warmUpCalls.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(stub.warmUpCalls, [SpokenTemplateResolver.appLocalization],
                       "assembly must warm the injected engine exactly once, with the app's localization")
        _ = service
    }
}
