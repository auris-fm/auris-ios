import Combine
import XCTest
@testable import podcasts

/// Step 3's miss clock is fed whether capture is actually running. The voice service is a weak
/// shared reference that can be built after the step is up (AppDelegate assigns it later and posts
/// `.voiceControlServiceDidAppear`), so the listening follows the service as it appears.
@MainActor
final class SetupWakeWordListeningTests: XCTestCase {
    func testAServiceAppearingAfterTheStepIsUpStillDrivesTheCount() {
        var clock = TestClock()
        var model = SetupWakeWordModel(now: { clock.now })
        let center = NotificationCenter()
        var service: (CaptureRunningReporting & CaptureLevelReporting)?
        let listening = SetupWakeWordListening(
            service: { service },
            serviceAppears: center.publisher(for: .voiceControlServiceDidAppear)
                .map { _ in () }
                .eraseToAnyPublisher()
        )
        listening.start { running in model.captureChanged(running: running) }

        // No service yet: nothing runs, so nothing counts.
        clock.advance(by: 30)
        model.tick()
        XCTAssertFalse(model.retryHintShown, "the miss clock does not run without a service")

        // The service appears after the step is up.
        service = FakeCaptureService(listening: true)
        center.post(name: .voiceControlServiceDidAppear, object: nil)

        clock.advance(by: 8)
        model.tick()
        XCTAssertTrue(model.retryHintShown, "the appearing service's listening state reaches the count")
    }

    func testTheCurrentServiceDrivesTheCountAndItsStopsHoldIt() {
        var clock = TestClock()
        var model = SetupWakeWordModel(now: { clock.now })
        let service = FakeCaptureService(listening: true)
        let listening = SetupWakeWordListening(
            service: { service },
            serviceAppears: Empty<Void, Never>().eraseToAnyPublisher()
        )
        listening.start { running in model.captureChanged(running: running) }

        // 5 active seconds, then capture is blocked for 20 s: blocked time does not count.
        clock.advance(by: 5)
        model.tick()
        service.setListening(false)
        clock.advance(by: 20)
        model.tick()
        XCTAssertFalse(model.retryHintShown)

        service.setListening(true)
        clock.advance(by: 3)
        model.tick()
        XCTAssertTrue(model.retryHintShown, "5 s + 3 s of active listening is the miss")
    }

    // MARK: - helpers

    private final class TestClock {
        private(set) var now: TimeInterval = 1_000
        func advance(by seconds: TimeInterval) { now += seconds }
    }

    /// A voice service whose listening state the test moves.
    private final class FakeCaptureService: CaptureRunningReporting, CaptureLevelReporting {
        private let levelSubject = PassthroughSubject<Float, Never>()
        var inputLevel: AnyPublisher<Float, Never> { levelSubject.eraseToAnyPublisher() }
        private let subject: CurrentValueSubject<Bool, Never>

        init(listening: Bool) { subject = CurrentValueSubject(listening) }

        var captureRunning: AnyPublisher<Bool, Never> { subject.eraseToAnyPublisher() }

        func setListening(_ listening: Bool) { subject.send(listening) }
    }
}
