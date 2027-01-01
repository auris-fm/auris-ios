import Combine
import XCTest
@testable import podcasts

/// Step 3 follows the mic's real input level the way it follows capture state:
/// the current service's level now, the new service's level when one appears,
/// and 0 whenever capture is not running.
@MainActor
final class SetupMicLevelTests: XCTestCase {
    private final class FakeLevelService: CaptureLevelReporting, CaptureRunningReporting {
        let inputLevel: AnyPublisher<Float, Never>
        let captureRunning: AnyPublisher<Bool, Never>

        private let levelSubject = PassthroughSubject<Float, Never>()
        private let runningSubject = CurrentValueSubject<Bool, Never>(false)

        init() {
            inputLevel = levelSubject.eraseToAnyPublisher()
            captureRunning = runningSubject.eraseToAnyPublisher()
        }

        func emit(_ level: Float) { levelSubject.send(level) }
        func setRunning(_ running: Bool) { runningSubject.send(running) }
    }

    func test_levelsFromTheRunningServiceReachTheStep() {
        let service = FakeLevelService()
        let listening = SetupWakeWordListening(service: { service })
        var levels: [Double] = []
        listening.startLevel { levels.append($0) }

        service.emit(0.25)
        service.emit(0.75)
        XCTAssertEqual(levels.count, 2)
        XCTAssertEqual(levels[0], 0.25, accuracy: 0.0001)
        XCTAssertEqual(levels[1], 0.75, accuracy: 0.0001)
    }

    func test_captureStoppedForcesZero() {
        let service = FakeLevelService()
        let listening = SetupWakeWordListening(service: { service })
        var levels: [Double] = []
        listening.startLevel { levels.append($0) }

        service.setRunning(true)
        service.emit(0.9)
        service.setRunning(false)
        XCTAssertEqual(levels.last ?? -1, 0, accuracy: 0.0001)
    }

    func test_aServiceThatAppearsLaterFeedsTheStep() {
        let listening = SetupWakeWordListening(service: { nil })
        var levels: [Double] = []
        listening.startLevel { levels.append($0) }

        let service = FakeLevelService()
        listening.handleServiceAppearance()
        listening.adopt(service)
        service.emit(0.5)
        XCTAssertEqual(levels.count, 1)
        XCTAssertEqual(levels[0], 0.5, accuracy: 0.0001)
    }
}
