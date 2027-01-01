import XCTest
@testable import podcasts

/// The feedback form's behaviour (feedback-and-error-triage.md, "What the apps send"):
/// Send is disabled until the message has text; an accepted report ends in "will be sent"
/// (the SDK queues and retries), a refused one keeps the message and says it could not be sent.
@MainActor
final class FeedbackFormModelTests: XCTestCase {
    /// A build with Sentry configured: the send-flow tests below exercise the editable form.
    /// (A build without a DSN is `unavailable` — see `testABuildWithoutSentryDsnIsUnavailable`.)
    private let dsn = "https://key@sentry.example/1"

    func testSendIsDisabledUntilTheMessageHasText() async {
        let model = FeedbackFormModel(sentryDsn: dsn) { _ in .accepted }
        XCTAssertFalse(model.canSend, "nothing typed yet")
        XCTAssertEqual(model.state, .editing)

        model.message = "   \n "
        XCTAssertFalse(model.canSend, "whitespace is not text")

        model.message = "Playback stops after a call"
        XCTAssertTrue(model.canSend)
    }

    func testSendIsDisabledWhileSendingAndAfterItWasSent() async {
        var finish: ((FeedbackReporter.Outcome) -> Void)?
        let model = FeedbackFormModel(sentryDsn: dsn) { _ in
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
        let model = FeedbackFormModel(sentryDsn: dsn) { message in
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
        let model = FeedbackFormModel(sentryDsn: dsn) { message in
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
        let model = FeedbackFormModel(sentryDsn: dsn) { _ in .refused }
        model.message = "first try"
        await model.send()
        XCTAssertEqual(model.state, .failed)

        model.message = "first try, more detail"

        XCTAssertEqual(model.state, .editing)
    }

    func testAnEmptyMessageIsNeverSent() async {
        var calls = 0
        let model = FeedbackFormModel(sentryDsn: dsn) { _ in
            calls += 1
            return .accepted
        }
        model.message = "  "
        await model.send()
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(model.state, .editing)
    }

    /// A local build has no Sentry DSN (`ApiCredentials.sentryDSN` is empty), so the reporter
    /// can never send. The form says so up front instead of letting a report be typed and then
    /// refused: Send stays off and the field is locked.
    func testABuildWithoutSentryDsnIsUnavailable() async {
        var calls = 0
        let model = FeedbackFormModel(sentryDsn: "") { _ in
            calls += 1
            return .accepted
        }
        XCTAssertTrue(model.unavailable, "the build has no DSN to send with")
        XCTAssertEqual(model.unavailableNote, "Feedback isn't available in this build.")
        XCTAssertFalse(model.canSend, "Send is off however much text is typed")
        XCTAssertFalse(model.isEditable, "the field is locked so no report is typed only to be refused")

        model.message = "Playback stops after a call"
        XCTAssertFalse(model.canSend)
        await model.send()
        XCTAssertEqual(calls, 0, "an unavailable build never reaches the reporter")
    }

    func testABuildWithSentryDsnIsEditableAndOffersNoUnavailableNote() {
        let model = FeedbackFormModel(sentryDsn: dsn) { _ in .accepted }
        XCTAssertFalse(model.unavailable)
        XCTAssertNil(model.unavailableNote)
        XCTAssertTrue(model.isEditable)
        model.message = "hello"
        XCTAssertTrue(model.canSend)
    }

    /// The default initializer reads the build's real DSN through the same `FeedbackReporter`
    /// source every other Sentry path uses.
    func testTheDefaultReadsTheBuildsSentryDsn() {
        let model = FeedbackFormModel()
        XCTAssertEqual(model.unavailable, ApiCredentials.sentryDSN.isEmpty)
    }
}
