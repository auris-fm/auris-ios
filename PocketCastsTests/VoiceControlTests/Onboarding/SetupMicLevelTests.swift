import Combine
import XCTest
@testable import podcasts

/// Step 3 follows the mic's real input level the way it follows capture state:
/// the current service's level now, the new service's level when one appears,
/// normalised against full scale and eased fast-attack / slow-decay, and 0
/// whenever capture is not running.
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

    /// Holds the service the listening's closure reads, so a test can swap it after start.
    private final class ServiceBox {
        var service: (CaptureRunningReporting & CaptureLevelReporting)?
    }

    private func makeListening(box: ServiceBox) -> (SetupWakeWordListening, PassthroughSubject<Void, Never>) {
        let appears = PassthroughSubject<Void, Never>()
        let listening = SetupWakeWordListening(
            service: { box.service },
            serviceAppears: appears.eraseToAnyPublisher()
        )
        return (listening, appears)
    }

    func test_levelsAreNormalisedAndSmoothed() {
        let box = ServiceBox()
        box.service = FakeLevelService()
        let (listening, _) = makeListening(box: box)
        let fake = box.service as! FakeLevelService
        var levels: [Double] = []
        listening.start(onLevel: { levels.append($0) })

        // Capture running, then a quiet frame (1500 int16, the energy gate's speech bar):
        // normalised to 0.375 against full scale, the first tick eases half the way there.
        fake.setRunning(true)
        fake.emit(1500.0 / 32768.0)
        XCTAssertEqual(levels.last ?? -1, 0.1875, accuracy: 0.001)

        // Loud input clips at full scale and the level keeps rising towards 1.
        fake.emit(1.0)
        XCTAssertEqual(levels.last ?? -1, 0.59375, accuracy: 0.001)
    }

    func test_captureStoppedForcesZero() {
        let box = ServiceBox()
        box.service = FakeLevelService()
        let (listening, _) = makeListening(box: box)
        let fake = box.service as! FakeLevelService
        var levels: [Double] = []
        listening.start(onLevel: { levels.append($0) })

        fake.setRunning(true)
        fake.emit(1500.0 / 32768.0)
        fake.setRunning(false)
        XCTAssertEqual(levels.last ?? -1, 0, accuracy: 0.0001)
        // A frame after the stop cannot lift the level back up.
        fake.emit(1.0)
        XCTAssertEqual(levels.last ?? -1, 0, accuracy: 0.0001)
    }

    /// A NEW SERVICE STARTS FROM SILENCE: the view's wave must not keep the previous service's
    /// last amplitude when a fresh service appears (it may never start capture).
    func test_aNewServiceResetsTheLevelToZero() {
        let box = ServiceBox()
        box.service = FakeLevelService()
        let (listening, appears) = makeListening(box: box)
        let first = box.service as! FakeLevelService
        var levels: [Double] = []
        listening.start(onLevel: { levels.append($0) })

        first.setRunning(true)
        first.emit(1500.0 / 32768.0)
        XCTAssertEqual(levels.last ?? -1, 0.1875, accuracy: 0.001)

        // A fresh service appears; it never starts capture.
        box.service = FakeLevelService()
        appears.send()
        XCTAssertEqual(levels.last ?? -1, 0, accuracy: 0.0001,
                       "the level resets to 0 when a new service appears")
    }

    func test_aServiceThatAppearsLaterFeedsTheStep() {
        let box = ServiceBox()
        let (listening, appears) = makeListening(box: box)
        var levels: [Double] = []
        listening.start(onLevel: { levels.append($0) })

        box.service = FakeLevelService()
        appears.send()
        let fake = box.service as! FakeLevelService
        fake.setRunning(true)
        fake.emit(1500.0 / 32768.0)
        XCTAssertEqual(levels.last ?? -1, 0.1875, accuracy: 0.001)
        XCTAssertEqual(levels.dropLast().max() ?? 0, 0, "every level before the frame was 0")
    }
}
