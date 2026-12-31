import XCTest
@testable import podcasts

/// The feedback form's behaviour (feedback-and-error-triage.md, "What the apps send"):
/// Send is disabled until the message has text; an accepted report ends in "will be sent"
/// (the SDK queues and retries), a refused one keeps the message and says it could not be sent.
@MainActor
final class FeedbackFormModelTests: XCTestCase {
    func testSendIsDisabledUntilTheMessageHasText() async {
        let model = FeedbackFormModel { _ in .accepted }
        XCTAssertFalse(model.canSend, "nothing typed yet")
        XCTAssertEqual(model.state, .editing)

        model.message = "   \n "
        XCTAssertFalse(model.canSend, "whitespace is not text")

        model.message = "Playback stops after a call"
        XCTAssertTrue(model.canSend)
    }

    func testSendIsDisabledWhileSendingAndAfterItWasSent() async {
        var finish: ((FeedbackReporter.Outcome) -> Void)?
        let model = FeedbackFormModel { _ in
            await withCheckedContinuation { continuation in
                finish = { continuation.resume(returning: $0) }
            }
        }
        model.message = "hello"
        XCTAssertTrue(model.canSend)

        let task = Task { await model.send() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(model.state, .sending)
        XCTAssertFalse(model.canSend, "no second send while the first is in flight")

        finish?(.accepted)
        await task.value
        XCTAssertEqual(model.state, .sent)
        XCTAssertFalse(model.canSend, "nothing more to send once it is sent")
    }

    func testAnAcceptedReportEndsInSent() async {
        var sent: [String] = []
        let model = FeedbackFormModel { message in
            sent.append(message)
            return .accepted
        }
        model.message = "Playback stops after a call"

        await model.send()

        XCTAssertEqual(sent, ["Playback stops after a call"])
        XCTAssertEqual(model.state, .sent)
    }

    func testARefusedReportKeepsTheMessageAndCanBeSentAgain() async {
        var outcomes: [FeedbackReporter.Outcome] = [.refused, .accepted]
        var sent: [String] = []
        let model = FeedbackFormModel { message in
            sent.append(message)
            return outcomes.removeFirst()
        }
        model.message = "Playback stops after a call"

        await model.send()

        XCTAssertEqual(model.state, .failed, "the form says it could not be sent")
        XCTAssertEqual(model.message, "Playback stops after a call", "the message stays in the field")
        XCTAssertTrue(model.canSend, "the user can try again")

        await model.send()

        XCTAssertEqual(model.state, .sent)
        XCTAssertEqual(sent, ["Playback stops after a call", "Playback stops after a call"])
    }

    func testTypingAfterAFailureClearsTheFailure() async {
        let model = FeedbackFormModel { _ in .refused }
        model.message = "first try"
        await model.send()
        XCTAssertEqual(model.state, .failed)

        model.message = "first try, more detail"

        XCTAssertEqual(model.state, .editing)
    }

    func testAnEmptyMessageIsNeverSent() async {
        var calls = 0
        let model = FeedbackFormModel { _ in
            calls += 1
            return .accepted
        }
        model.message = "  "
        await model.send()
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(model.state, .editing)
    }
}
