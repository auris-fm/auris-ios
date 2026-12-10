import XCTest
@testable import podcasts

/// Verifies the assembly honours the injected TTS engine (warm-up lands on the
/// stub, exactly once, with the device language). This is not a completeness
/// guard: it cannot catch a new test that forgets to inject and silently builds
/// the real `AVSpeechTtsEngine` — that is left to review (a CI check on
/// `buildVoiceControlService(` calls without `ttsEngine:` would be the real
/// guard if we want one). Background: the real engine's `warmUp` reaches the
/// system speech service synchronously on a cooperative-pool worker, and a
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
        XCTAssertEqual(stub.warmUpCalls, [Locale.current.language.languageCode?.identifier ?? "en"],
                       "assembly must warm the injected engine exactly once, with the device language")
        _ = service
    }
}
