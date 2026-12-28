import XCTest
@testable import podcasts

/// The meter fills to the step the screen is on: a fraction of the bar, clamped to [0, 1].
final class SetupChromeTests: XCTestCase {
    func testTheMeterFillsByTheStepCountNotAFixedFour() {
        XCTAssertEqual(SetupDesign.fillFraction(stepNumber: 1, stepCount: 5), 0.2)
        XCTAssertEqual(SetupDesign.fillFraction(stepNumber: 3, stepCount: 5), 0.6)
        XCTAssertEqual(SetupDesign.fillFraction(stepNumber: 5, stepCount: 5), 1.0)
    }

    func testTheLastStepFillsTheWholeBar() {
        XCTAssertEqual(SetupDesign.fillFraction(stepNumber: 4, stepCount: 4), 1.0)
    }

    func testTheMeterNeverLeavesTheBar() {
        XCTAssertEqual(SetupDesign.fillFraction(stepNumber: 0, stepCount: 4), 0)
        XCTAssertEqual(SetupDesign.fillFraction(stepNumber: 9, stepCount: 4), 1.0)
        XCTAssertEqual(SetupDesign.fillFraction(stepNumber: 1, stepCount: 0), 0)
    }
}
