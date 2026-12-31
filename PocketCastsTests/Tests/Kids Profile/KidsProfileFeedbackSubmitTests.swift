import XCTest

@testable import podcasts

/// The kids-profile sheet collects a message; it must not end in a silent
/// no-op. Its submit hands the text to the app's feedback form (injected via
/// `onFeedbackSubmit`), and without a sink the form cannot be submitted.
final class KidsProfileFeedbackSubmitTests: XCTestCase {

    @MainActor
    func test_submit_handsMessageToTheSink_andLeavesTheExitToIt() {
        let viewModel = KidsProfileSheetViewModel()
        var received: [String] = []
        var dismissed = 0
        viewModel.onFeedbackSubmit = { message in received.append(message) }
        viewModel.onDismissScreenTap = { dismissed += 1 }
        viewModel.textToSend = "  the kids section is great  "

        viewModel.submitFeedback()

        XCTAssertEqual(received, ["  the kids section is great  "],
                       "the sheet's message must reach the feedback form")
        XCTAssertEqual(dismissed, 0,
                       "the sink dismisses the sheet itself; submit must not issue a second dismiss")
    }

    /// Without a sink the submit is unavailable (the button is disabled and
    /// the action does nothing): no text may disappear without a destination.
    @MainActor
    func test_submit_withoutASink_doesNothing() {
        let viewModel = KidsProfileSheetViewModel()
        var dismissed = 0
        viewModel.onDismissScreenTap = { dismissed += 1 }
        viewModel.textToSend = "hello"

        XCTAssertFalse(viewModel.canSendFeedback, "no sink must disable the send button")
        viewModel.submitFeedback()

        XCTAssertEqual(dismissed, 0, "nothing is dismissed when there is nowhere for the text to go")
    }

    /// Empty or whitespace-only text never submits, even with a sink.
    @MainActor
    func test_submit_blankText_isNotSendable() {
        let viewModel = KidsProfileSheetViewModel()
        var received: [String] = []
        viewModel.onFeedbackSubmit = { received.append($0) }
        viewModel.textToSend = "  \n "

        XCTAssertFalse(viewModel.canSendFeedback)
        viewModel.submitFeedback()
        XCTAssertTrue(received.isEmpty)
    }
}
