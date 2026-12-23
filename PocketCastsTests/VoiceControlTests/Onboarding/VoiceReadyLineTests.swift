import XCTest
@testable import podcasts

/// The "Getting voice ready · N%" line: the state decides what the line says or that it
/// says nothing at all — the line sits in the app after setup until the models are ready,
/// then it is gone.
@MainActor
final class VoiceReadyLineTests: XCTestCase {
    func testDownloadingShowsPercent() {
        XCTAssertEqual(
            VoiceReadyLineContent.text(state: .downloading, percent: 62, chosenVoiceLanguage: "en"),
            "Getting voice ready · 62%"
        )
    }

    func testReadyShowsNothing() {
        XCTAssertNil(VoiceReadyLineContent.text(state: .ready, percent: 100, chosenVoiceLanguage: "en"))
    }

    func testIdleShowsNothing() {
        XCTAssertNil(VoiceReadyLineContent.text(state: .idle, percent: 0, chosenVoiceLanguage: nil))
    }

    func testFailureWithoutChosenLanguageShowsNothing() {
        // An unsupported-language phone has no plan to fail: the launch plan is nil by design.
        XCTAssertNil(VoiceReadyLineContent.text(state: .failed(TestError()), percent: 0, chosenVoiceLanguage: nil))
    }

    func testFailureWithChosenLanguageShowsTheFailure() {
        XCTAssertNotNil(VoiceReadyLineContent.text(state: .failed(TestError()), percent: 0, chosenVoiceLanguage: "en"))
    }

    func testNeedsFreeSpaceShowsTheNeededAmount() {
        XCTAssertNotNil(VoiceReadyLineContent.text(state: .needsFreeSpace(needed: 500_000_000), percent: 0, chosenVoiceLanguage: "en"))
    }

    func testUpdateAddsThenRemovesTheLine() {
        let container = UIView()
        let bottom = UIView()
        // The line is pinned to an anchor in the same hierarchy (the mini player or the tab bar).
        container.addSubview(bottom)
        let line = VoiceReadyLineController()
        line.start(in: container, above: bottom)

        line.update(state: .downloading, percent: 12, chosenVoiceLanguage: "en")
        XCTAssertTrue(lineHasLabel(in: container))

        // Ready: nothing to wait for, the line is gone.
        line.update(state: .ready, percent: 100, chosenVoiceLanguage: "en")
        XCTAssertFalse(lineHasLabel(in: container))

        // A later download starts the line again.
        line.update(state: .downloading, percent: 5, chosenVoiceLanguage: "en")
        XCTAssertTrue(lineHasLabel(in: container))
    }

    func testUpdatePinsTheLineAboveTheGivenAnchor() {
        let container = UIView()
        let bottom = UIView()
        container.addSubview(bottom)
        let line = VoiceReadyLineController()
        line.start(in: container, above: bottom)
        line.update(state: .downloading, percent: 12, chosenVoiceLanguage: "en")

        let label = container.subviews.first(where: { $0 is UILabel })
        XCTAssertNotNil(label)
        // A constraint between two views is installed on their common ancestor (the container).
        let pin = container.constraints.first { $0.firstItem as? UIView == label && $0.firstAttribute == .bottom }
        XCTAssertEqual(pin?.secondItem as? UIView, bottom)
        XCTAssertEqual(pin?.constant, -4)
    }

    private func lineHasLabel(in container: UIView) -> Bool {
        container.subviews.contains { $0 is UILabel && !$0.isHidden }
    }

    private struct TestError: Error {}
}
