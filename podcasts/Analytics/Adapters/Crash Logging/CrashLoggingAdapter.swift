import Foundation
import AutomatticRemoteLogging
import Sentry

class CrashLoggingAdapter: AnalyticsAdapter {
    let crashLogging: CrashLogging?
    /// The one provider of the Sentry user the app sends: the Auris account ID when signed in,
    /// nothing when signed out. `FeedbackReporter` reads it too (feedback-and-error-triage.md).
    static let dataProvider = CrashLoggingDataProvider()

    static var shared: CrashLoggingAdapter?

    init() {
        self.crashLogging = try? CrashLogging(dataProvider: Self.dataProvider).start()
        Self.shared = self
        // Keeps the feedback report's two tags off every other event: the SDK's
        // beforeSend now also strips them (arch/ios.md, Sentry User Feedback).
        if SentrySDK.isEnabled {
            FeedbackReporter.installTagStrippingBeforeSend()
        }
    }

    func track(name: String, properties: [String: Sendable]) async { }
}
