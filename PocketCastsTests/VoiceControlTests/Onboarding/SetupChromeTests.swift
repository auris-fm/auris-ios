import XCTest
@testable import podcasts

/// The progress bar's segments follow the step count and the step the fraction stands for.
final class SetupChromeTests: XCTestCase {
    func testEachStepFillsItsOwnSegment() {
        XCTAssertEqual(SetupProgressStyle.filledSegments(fraction: 1.0 / 5, stepCount: 5), 1)
        XCTAssertEqual(SetupProgressStyle.filledSegments(fraction: 3.0 / 5, stepCount: 5), 3)
        XCTAssertEqual(SetupProgressStyle.filledSegments(fraction: 1, stepCount: 5), 5)
    }

    func testTheSegmentsFollowTheStepCountNotAFixedFive() {
        XCTAssertEqual(SetupProgressStyle.filledSegments(fraction: 0.5, stepCount: 4), 2)
        XCTAssertEqual(SetupProgressStyle.filledSegments(fraction: 1.0 / 3, stepCount: 3), 1)
    }
}
