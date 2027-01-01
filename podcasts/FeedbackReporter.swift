import Foundation
import PocketCastsUtils
import Sentry

/// Sends a feedback report to Sentry (feedback-and-error-triage.md, "What the apps send";
/// arch/ios.md, "Sentry User Feedback").
///
/// The report is one Sentry User Feedback event: the message and the redacted log attachment,
/// tagged `source: help_feedback` and `app_language` on that report only. The tags go on the
/// scope right before `SentrySDK.capture(feedback:)` and come off right after; `beforeSend`
/// strips both from every other event, covering anything captured in that window.
enum FeedbackReporter {
    /// The tag value that marks a report as feedback from this form.
    static let sourceValue = "help_feedback"
    /// The tag value that marks a report as voice feedback confirmed in the assistant
    /// (voice-intents.md > feedback: tagged `source: voice_feedback` instead of `help_feedback`).
    static let voiceSourceValue = "voice_feedback"
    static let sourceKey = "source"
    static let appLanguageKey = "app_language"

    enum Outcome: Equatable {
        /// The SDK accepted the report (it queues and retries while offline).
        case accepted
        /// The SDK is not running, so nothing was sent.
        case refused
    }

    /// What a VOICE feedback send reports back (voice-intents.md > feedback): the SDK accepted
    /// it, refused it (not running), or the send did not complete. All but `accepted` speak the
    /// couldn't-be-sent line; none is retried.
    enum VoiceOutcome: Equatable {
        case accepted
        case refused
        case failed
    }

    /// The app language as BCP 47 (`en-US`, `zh-Hant-TW`), the `app_language` tag's value.
    static func appLanguage() -> String {
        Locale.current.identifier(.bcp47)
    }

    /// Sends one report from the form. Reads `FileLog`'s main log file for the attachment.
    @MainActor
    static func send(message: String) async -> Outcome {
        let log = await FileLog.shared.mainLogFileAsString()
        return send(message: message, log: log)
    }

    /// Sends one VOICE feedback report confirmed in the assistant: the same path the form uses
    /// with the redacted log attached, tagged `source: voice_feedback` instead of
    /// `help_feedback`. Never retried; the message is not logged.
    @MainActor
    static func sendVoiceFeedback(message: String) async -> VoiceOutcome {
        let log = await FileLog.shared.mainLogFileAsString()
        return sendVoiceFeedback(message: message, log: log)
    }

    /// The voice feedback send with the log text supplied (tests, and the async entry above).
    /// `.refused` when the SDK cannot run (never started); `.failed` is for a send that did not
    /// complete — the SDK's capture API is non-throwing, so nothing else is observable here.
    @MainActor
    static func sendVoiceFeedback(
        message: String,
        log: String,
        now: Date = Date(),
        accountUserId: String? = CrashLoggingAdapter.dataProvider.sentryUserId,
        configureStart: ((Options) -> Void)? = nil,
        startSDK: (@escaping (Options) -> Void) -> Void = { SentrySDK.start(configureOptions: $0) }
    ) -> VoiceOutcome {
        let outcome = send(
            message: message, log: log, now: now, accountUserId: accountUserId,
            configureStart: configureStart, startSDK: startSDK, source: voiceSourceValue
        )
        return outcome == .accepted ? .accepted : .refused
    }

    /// Sends one report with the given log text. Returns `.refused` when the SDK is not running
    /// and cannot be started — the form then keeps the message and says so.
    @MainActor
    @discardableResult
    static func send(message: String,
                     log: String,
                     now: Date = Date(),
                     accountUserId: String? = CrashLoggingAdapter.dataProvider.sentryUserId,
                     configureStart: ((Options) -> Void)? = nil,
                     startSDK: (@escaping (Options) -> Void) -> Void = { SentrySDK.start(configureOptions: $0) },
                     source: String = FeedbackReporter.sourceValue) -> Outcome {
        if !SentrySDK.isEnabled {
            startSDK { options in
                Self.configureFeedbackOnly(options)
                configureStart?(options)
            }
        }
        guard SentrySDK.isEnabled else { return .refused }

        let fileName = FeedbackLogAttachment.fileName(now: now)
        let data = Data(FeedbackLogAttachment.contents(from: log).utf8)
        let attachment = Attachment(data: data, filename: fileName, contentType: "text/plain")
        let feedback = SentryFeedback(message: message, name: nil, email: nil, source: .custom, attachments: [attachment])

        // The scope as it stands, to put back after the capture: the report carries only its own
        // fields (feedback-and-error-triage.md), so its breadcrumbs (which can hold request URLs
        // and screen names) and its user are the report's own, not the app's.
        var previousUser: User?
        var previousBreadcrumbs: [Breadcrumb] = []

        SentrySDK.configureScope { scope in
            let serialized = scope.serialize()
            if let user = serialized["user"] as? [String: Any] {
                previousUser = PrivateSentrySDKOnly.user(with: user)
            }
            if let breadcrumbs = serialized["breadcrumbs"] as? [[String: Any]] {
                previousBreadcrumbs = breadcrumbs.map { PrivateSentrySDKOnly.breadcrumb(with: $0) }
            }
            scope.clearBreadcrumbs()
            scope.setTag(value: source, key: Self.sourceKey)
            scope.setTag(value: Self.appLanguage(), key: Self.appLanguageKey)
            // The report's user is the Auris account ID, and nothing else. Signed out, the user
            // is empty: the SDK would otherwise put its own installation ID in `user.id`, which
            // is not the Auris user ID and not a field a report carries.
            scope.setUser(Self.reportUser(accountUserId: accountUserId))
        }
        defer {
            SentrySDK.configureScope { scope in
                scope.removeTag(key: Self.sourceKey)
                scope.removeTag(key: Self.appLanguageKey)
                scope.setUser(previousUser)
                for breadcrumb in previousBreadcrumbs {
                    scope.addBreadcrumb(breadcrumb)
                }
            }
        }
        SentrySDK.capture(feedback: feedback)
        return .accepted
    }

    /// The Sentry user a report carries: the Auris account ID, with no email or name, or an
    /// empty user when signed out.
    static func reportUser(accountUserId: String?) -> User {
        let user = User()
        if let accountUserId, !accountUserId.isEmpty {
            user.userId = accountUserId
        }
        return user
    }

    /// Starts the SDK for feedback only, when automatic crash reporting is off and Sentry is not
    /// running: no crash handler, no sessions, no performance, and `beforeSend` drops every
    /// event, so the feedback report goes out and no error events do.
    static func configureFeedbackOnly(_ options: Options) {
        options.dsn = ApiCredentials.sentryDSN
        // The same Sentry environment the crash-reporting start sets (production for store and
        // TestFlight builds, staging for staging, development for debug): triage reads
        // `production` only.
        options.environment = CrashLoggingAdapter.dataProvider.buildType
        options.enableCrashHandler = false
        options.enableAutoSessionTracking = false
        options.enableAppHangTracking = false
        options.enableCaptureFailedRequests = false
        options.enableAutoPerformanceTracing = false
        options.enableNetworkTracking = false
        options.enableFileIOTracing = false
        options.enableCoreDataTracing = false
        options.enableSwizzling = false
        options.enableAutoBreadcrumbTracking = false
        options.attachStacktrace = false
        // No non-feedback traffic while crash reporting is off: no client reports (counts of the
        // events beforeSend drops) and no watchdog-termination tracking (app state recorded, and
        // a watchdog-termination event would feed the client report).
        options.sendClientReports = false
        options.enableWatchdogTerminationTracking = false
        options.beforeSend = { _ in nil }
    }

    /// Wraps the SDK's `beforeSend` so `source` and `app_language` never reach Sentry on an
    /// error or crash event. It runs after the existing hook (Tracks' `beforeSend` sets the
    /// user and tags), and keeps that hook's verdict: nil stays nil.
    ///
    /// Only the feedback `source` value is stripped: the app tags a few error events with a
    /// `source` of their own (Watch's `watch_upnext`), and those keep it.
    static func installTagStrippingBeforeSend() {
        let options = PrivateSentrySDKOnly.options
        let previous = options.beforeSend
        options.beforeSend = { event in
            guard let event = previous?(event) else { return nil }
            var tags = event.tags ?? [:]
            tags.removeValue(forKey: Self.appLanguageKey)
            if (tags[Self.sourceKey] as? String) == Self.sourceValue {
                tags.removeValue(forKey: Self.sourceKey)
            }
            event.tags = tags
            return event
        }
    }
}
