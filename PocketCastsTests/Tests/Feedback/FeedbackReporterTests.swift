import XCTest
import Sentry
@testable import podcasts

/// The feedback report Sentry receives (feedback-and-error-triage.md, "What the apps send";
/// arch/ios.md, "Sentry User Feedback"): one Sentry User Feedback event with the message, the
/// redacted log attachment, and the two tags on that report only. The real sentry-cocoa SDK
/// builds the envelope; only its transport is stubbed.
@MainActor
final class FeedbackReporterTests: XCTestCase {
    private let stubDSN = "https://public@o1.ingest.us.sentry.io/1"

    override func setUp() async throws {
        try await super.setUp()
        SentrySDK.close()
        SentryEnvelopeStub.reset()
    }

    override func tearDown() async throws {
        SentrySDK.close()
        SentryEnvelopeStub.reset()
        try await super.tearDown()
    }

    /// Options the reporter starts the SDK with, pointed at the stubbed transport.
    private func stubStart(_ options: Options) {
        options.dsn = stubDSN
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SentryEnvelopeStub.self]
        options.urlSession = URLSession(configuration: configuration)
    }

    /// Sentry running with crash reporting on, so later error events are sent.
    private func startWithCrashReporting() {
        SentrySDK.start { options in
            self.stubStart(options)
            options.enableAutoSessionTracking = false
            options.enableAppHangTracking = false
            options.enableCrashHandler = false
            options.enableAutoPerformanceTracing = false
            options.enableSwizzling = false
            options.sendClientReports = false
            options.beforeSend = { $0 }
        }
    }

    private func fixedDate() -> Date {
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 29
        components.hour = 6
        components.minute = 30
        components.second = 45
        components.timeZone = TimeZone(identifier: "UTC")
        return Calendar(identifier: .gregorian).date(from: components)!
    }

    /// Waits for an envelope item of the given type (an error `event`, a `feedback` report),
    /// looking across every envelope the stub holds. The SDK delivers on its own queue, so the
    /// arrival order is not the capture order: `.last` is not a reliable way to find an item.
    private func waitForItem(_ type: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) async -> SentryEnvelopeStub.Item? {
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        while Date() < deadline {
            if let item = SentryEnvelopeStub.envelopes.flatMap(\.items).first(where: { $0.header["type"] as? String == type }) {
                return item
            }
            self.kickTransportIfWaitingSince(start)
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let types = SentryEnvelopeStub.envelopes.map { $0.items.compactMap { $0.header["type"] as? String } }
        XCTFail("expected an envelope item of type \(type), got \(types)", file: file, line: line)
        return nil
    }

    private func waitForEnvelopes(_ count: Int, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) async -> [SentryEnvelopeStub.Envelope] {
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        while Date() < deadline {
            let envelopes = SentryEnvelopeStub.envelopes
            if envelopes.count >= count { return envelopes }
            self.kickTransportIfWaitingSince(start)
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let envelopes = SentryEnvelopeStub.envelopes
        XCTFail("expected \(count) envelope(s), got \(envelopes.count)", file: file, line: line)
        return envelopes
    }

    private var lastTransportKick = Date.distantPast

    /// The SDK's transport sends envelopes on its own low-priority queue, so under load delivery
    /// can be slow. The wait is generous, and while it waits it asks the SDK to flush: `flush`
    /// re-runs the transport's send loop, so a held envelope goes out instead of the wait only
    /// watching the stub.
    private func kickTransportIfWaitingSince(_ start: Date) {
        guard SentrySDK.isEnabled,
              Date().timeIntervalSince(start) > 0.2,
              Date().timeIntervalSince(lastTransportKick) > 0.25 else { return }
        lastTransportKick = Date()
        SentrySDK.flush(timeout: 0.05)
    }

    // MARK: The report

    func testAFeedbackReportCarriesTheMessageTheRedactedLogAttachmentAndTheTwoTags() async throws {
        XCTAssertFalse(SentrySDK.isEnabled, "precondition: Sentry is not running")

        let log = """
        2026-12-29 06:30:00.000 [auth] Bearer abc.def-123 for someone@example.com
        2026-12-29 06:30:01.000 [VoicePipeline] intent playback.pause
        """
        let now = fixedDate()
        let outcome = FeedbackReporter.send(message: "It stopped playing after a phone call.",
                                             log: log,
                                             now: now,
                                             configureStart: stubStart)

        XCTAssertEqual(outcome, .accepted)
        XCTAssertTrue(SentrySDK.isEnabled)

        let envelopes = await waitForEnvelopes(1)
        let envelope = try XCTUnwrap(envelopes.first)
        XCTAssertEqual(envelope.items.count, 2, "one feedback event and its one log attachment")

        // The feedback event.
        let feedbackItem = try XCTUnwrap(envelope.items.first { $0.header["type"] as? String == "feedback" })
        let event = try XCTUnwrap(JSONSerialization.jsonObject(with: feedbackItem.payload) as? [String: Any])
        let contexts = try XCTUnwrap(event["contexts"] as? [String: Any])
        let feedback = try XCTUnwrap(contexts["feedback"] as? [String: Any])
        XCTAssertEqual(feedback["message"] as? String, "It stopped playing after a phone call.")
        XCTAssertEqual(feedback["source"] as? String, "custom")
        XCTAssertNil(feedback["name"], "the form asks for no name")
        XCTAssertNil(feedback["contact_email"], "the form asks for no email")

        let tags = try XCTUnwrap(event["tags"] as? [String: String])
        XCTAssertEqual(tags["source"], "help_feedback")
        XCTAssertEqual(tags["app_language"], Locale.current.identifier(.bcp47))
        XCTAssertEqual(tags.count, 2, "only the two spec tags: \(tags)")

        XCTAssertEqual(event["environment"] as? String, CrashLoggingDataProvider().buildType,
                       "the report names the app's Sentry environment (staging here; production for store and TestFlight builds)")

        // The attachment.
        let attachmentItem = try XCTUnwrap(envelope.items.first { $0.header["type"] as? String == "attachment" })
        XCTAssertEqual(attachmentItem.header["filename"] as? String,
                       "ios-\(Settings.appVersion())-\(Settings.buildNumber())-20261229T0630Z.log")
        XCTAssertEqual(attachmentItem.header["content_type"] as? String, "text/plain")
        let attachmentText = String(decoding: attachmentItem.payload, as: UTF8.self)
        XCTAssertEqual(attachmentText, FeedbackLogAttachment.contents(from: log))
        XCTAssertFalse(attachmentText.contains("abc.def-123"))
        XCTAssertFalse(attachmentText.contains("someone@example.com"))
        XCTAssertTrue(attachmentText.contains("intent playback.pause"), "the log itself is carried")
        XCTAssertEqual(attachmentItem.header["length"] as? Int, attachmentItem.payload.count)
    }

    func testASignedOutReporterSendsNoSentryUser() async throws {
        // Today iOS main stores no Auris account session, so the account ID is nil: signed out.
        XCTAssertNil(CrashLoggingAdapter.dataProvider.sentryUserId)

        let outcome = FeedbackReporter.send(message: "hello", log: "log line",
                                            accountUserId: nil,
                                            configureStart: stubStart)
        XCTAssertEqual(outcome, .accepted)

        let envelopes = await waitForEnvelopes(1)
        let feedbackItem = try XCTUnwrap(envelopes.first?.items.first { $0.header["type"] as? String == "feedback" })
        let event = try XCTUnwrap(JSONSerialization.jsonObject(with: feedbackItem.payload) as? [String: Any])
        let user = event["user"] as? [String: Any] ?? [:]
        XCTAssertNil(user["id"], "signed out, the report has no Sentry user — not the SDK's installation ID")
        XCTAssertNil(user["email"])
        XCTAssertNil(user["username"])
        XCTAssertNil(user["name"])
        XCTAssertTrue(user.isEmpty, "an empty user, or none at all: \(user)")
    }

    func testASignedInReporterSendsTheAurisAccountIdAsTheOnlyUserField() async throws {
        let outcome = FeedbackReporter.send(message: "hello", log: "log line",
                                            accountUserId: "acct_123",
                                            configureStart: stubStart)
        XCTAssertEqual(outcome, .accepted)

        let envelopes = await waitForEnvelopes(1)
        let feedbackItem = try XCTUnwrap(envelopes.first?.items.first { $0.header["type"] as? String == "feedback" })
        let event = try XCTUnwrap(JSONSerialization.jsonObject(with: feedbackItem.payload) as? [String: Any])
        let user = try XCTUnwrap(event["user"] as? [String: Any])
        XCTAssertEqual(user["id"] as? String, "acct_123")
        XCTAssertNil(user["email"], "no email may reach Sentry")
        XCTAssertNil(user["username"], "no name may reach Sentry")
        XCTAssertNil(user["name"])
        XCTAssertNil(user["ip_address"])
    }

    // MARK: Tags stay on the report only

    func testTagsAreRemovedFromTheScopeAfterTheReport() async throws {
        startWithCrashReporting()
        XCTAssertTrue(SentrySDK.isEnabled)

        let outcome = FeedbackReporter.send(message: "hello", log: "log line", configureStart: stubStart)
        XCTAssertEqual(outcome, .accepted)
        _ = await waitForEnvelopes(1)

        // An error captured after the report carries neither tag.
        SentrySDK.capture(error: NSError(domain: "test", code: 1))
        let foundItem = await waitForItem("event")
        let errorItem = try XCTUnwrap(foundItem)
        let event = try XCTUnwrap(JSONSerialization.jsonObject(with: errorItem.payload) as? [String: Any])
        let tags = event["tags"] as? [String: String] ?? [:]
        XCTAssertNil(tags["source"])
        XCTAssertNil(tags["app_language"])
    }

    func testTheReportCarriesNoBreadcrumbsAndTheScopesBreadcrumbsStayForLaterEvents() async throws {
        startWithCrashReporting()
        let crumb = Breadcrumb(level: .info, category: "ui.click")
        crumb.message = "tapped Play"
        SentrySDK.addBreadcrumb(crumb)
        SentrySDK.addBreadcrumb(Breadcrumb(level: .info, category: "http"))

        let outcome = FeedbackReporter.send(message: "hello", log: "log line", configureStart: stubStart)
        XCTAssertEqual(outcome, .accepted)
        _ = await waitForEnvelopes(1)

        let feedbackItem = try XCTUnwrap(SentryEnvelopeStub.envelopes.first?.items.first { $0.header["type"] as? String == "feedback" })
        let feedbackEvent = try XCTUnwrap(JSONSerialization.jsonObject(with: feedbackItem.payload) as? [String: Any])
        XCTAssertNil(feedbackEvent["breadcrumbs"], "the report carries only its own fields: no breadcrumbs")

        // The scope's breadcrumbs come back after the report: a later error still has them.
        SentrySDK.capture(error: NSError(domain: "test", code: 3))
        let foundItem = await waitForItem("event")
        let errorItem = try XCTUnwrap(foundItem)
        let errorEvent = try XCTUnwrap(JSONSerialization.jsonObject(with: errorItem.payload) as? [String: Any])
        let breadcrumbs = errorEvent["breadcrumbs"] as? [[String: Any]] ?? []
        let categories = breadcrumbs.compactMap { $0["category"] as? String }
        XCTAssertTrue(categories.contains("ui.click"), "the app's breadcrumbs survive the report: \(categories)")
        XCTAssertTrue(categories.contains("http"), "the app's breadcrumbs survive the report: \(categories)")
        XCTAssertTrue(breadcrumbs.contains { $0["message"] as? String == "tapped Play" })
    }

    func testTheScopesPreviousUserIsRestoredAfterTheReport() async throws {
        startWithCrashReporting()
        SentrySDK.setUser(User(userId: "acct_existing"))

        let outcome = FeedbackReporter.send(message: "hello", log: "log line",
                                            accountUserId: "acct_report",
                                            configureStart: stubStart)
        XCTAssertEqual(outcome, .accepted)
        let envelopes = await waitForEnvelopes(1)
        let feedbackItem = try XCTUnwrap(envelopes.first?.items.first { $0.header["type"] as? String == "feedback" })
        let feedbackEvent = try XCTUnwrap(JSONSerialization.jsonObject(with: feedbackItem.payload) as? [String: Any])
        XCTAssertEqual((feedbackEvent["user"] as? [String: Any])?["id"] as? String, "acct_report")

        // A later error carries the user the scope had before the report.
        SentrySDK.capture(error: NSError(domain: "test", code: 4))
        let foundItem = await waitForItem("event")
        let errorItem = try XCTUnwrap(foundItem)
        let errorEvent = try XCTUnwrap(JSONSerialization.jsonObject(with: errorItem.payload) as? [String: Any])
        XCTAssertEqual((errorEvent["user"] as? [String: Any])?["id"] as? String, "acct_existing")
    }

    func testTheBeforeSendHookRemovesBothTagsFromEveryOtherEvent() async throws {
        // The hook chains after the app's existing beforeSend (Tracks sets the user and tags).
        var previousRan = false
        let outcome = FeedbackReporter.send(message: "hello", log: "log line", configureStart: { options in
            self.stubStart(options)
            options.beforeSend = { event in
                previousRan = true
                return event
            }
        })
        XCTAssertEqual(outcome, .accepted)
        FeedbackReporter.installTagStrippingBeforeSend()
        // Let the report's envelope arrive before the test ends, so its delivery cannot spill
        // into the next test's stub.
        _ = await waitForItem("feedback")

        let beforeSend = try XCTUnwrap(PrivateSentrySDKOnly.options.beforeSend)
        let event = Event()
        event.tags = ["source": "help_feedback", "app_language": "en-US", "other": "kept"]
        let stripped = try XCTUnwrap(beforeSend(event))

        XCTAssertTrue(previousRan, "the existing hook still runs")
        XCTAssertNil(stripped.tags?["source"])
        XCTAssertNil(stripped.tags?["app_language"])
        XCTAssertEqual(stripped.tags?["other"] as? String, "kept")

        // The voice report's own source value is stripped too: an error captured while the
        // voice-feedback scope was on must not read as feedback.
        let voiceEvent = Event()
        voiceEvent.tags = ["source": FeedbackReporter.voiceSourceValue, "app_language": "en-US"]
        let voiceStripped = try XCTUnwrap(beforeSend(voiceEvent))
        XCTAssertNil(voiceStripped.tags?["source"])
        XCTAssertNil(voiceStripped.tags?["app_language"])

        // Watch's own `source` on an error event is not the feedback value: it stays.
        let watchEvent = Event()
        watchEvent.tags = ["source": "watch_upnext", "app_language": "en-US"]
        let watchStripped = try XCTUnwrap(beforeSend(watchEvent))
        XCTAssertEqual(watchStripped.tags?["source"] as? String, "watch_upnext")
        XCTAssertNil(watchStripped.tags?["app_language"])
    }

    func testTheBeforeSendHookKeepsTheExistingHooksVerdict() async throws {
        let outcome = FeedbackReporter.send(message: "hello", log: "log line", configureStart: { options in
            self.stubStart(options)
            options.beforeSend = { _ in nil }
        })
        XCTAssertEqual(outcome, .accepted)
        FeedbackReporter.installTagStrippingBeforeSend()
        _ = await waitForItem("feedback")

        let beforeSend = try XCTUnwrap(PrivateSentrySDKOnly.options.beforeSend)
        XCTAssertNil(beforeSend(Event()), "an event the existing hook drops stays dropped")
    }

    // MARK: Automatic crash reporting off

    func testFeedbackIsSentWithAutomaticCrashReportingOffAndNoErrorEventIs() async throws {
        XCTAssertFalse(SentrySDK.isEnabled)
        var sawCrashHandlerOff = false
        var sawSessionsOff = false
        var sawSwizzlingOff = false
        var sawAutoTrackingOff = false
        var sawClientReportsOff = false
        var sawWatchdogOff = false

        let outcome = FeedbackReporter.send(message: "still works", log: "log line", configureStart: { options in
            self.stubStart(options)
            sawCrashHandlerOff = !options.enableCrashHandler
            sawSessionsOff = !options.enableAutoSessionTracking && !options.enableAppHangTracking
            sawSwizzlingOff = !options.enableSwizzling
            sawAutoTrackingOff = !options.enableAutoPerformanceTracing && !options.enableCaptureFailedRequests
            sawClientReportsOff = !options.sendClientReports
            sawWatchdogOff = !options.enableWatchdogTerminationTracking
        })

        XCTAssertEqual(outcome, .accepted)
        XCTAssertTrue(sawCrashHandlerOff, "the feedback-only start installs no crash handler")
        XCTAssertTrue(sawSessionsOff, "no sessions or hang tracking")
        XCTAssertTrue(sawSwizzlingOff, "no swizzling")
        XCTAssertTrue(sawAutoTrackingOff, "no automatic performance or failed-request capture")
        XCTAssertTrue(sawClientReportsOff, "no client reports: nothing non-feedback may go out while crash reporting is off")
        XCTAssertTrue(sawWatchdogOff, "no watchdog-termination tracking in a feedback-only start")

        let envelopes = await waitForEnvelopes(1)
        XCTAssertEqual(envelopes.first?.items.first?.header["type"] as? String, "feedback",
                       "the feedback report goes out")

        // In this mode every other event is dropped by beforeSend: an error sends nothing.
        SentrySDK.capture(error: NSError(domain: "test", code: 2))
        SentrySDK.capture(message: "something")
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(SentryEnvelopeStub.envelopes.count, 1, "no error event is sent with automatic crash reporting off")
        XCTAssertTrue(SentrySDK.isEnabled)
    }

    // MARK: Refusal

    func testTheReportIsRefusedWhenTheSDKIsNotRunning() async throws {
        XCTAssertFalse(SentrySDK.isEnabled)

        // The SDK does not come up (start is a no-op here).
        let outcome = FeedbackReporter.send(message: "kept", log: "log line",
                                            configureStart: nil,
                                            startSDK: { _ in })

        XCTAssertEqual(outcome, .refused)
        XCTAssertFalse(SentrySDK.isEnabled)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(SentryEnvelopeStub.envelopes.isEmpty, "nothing was sent")
    }
}
