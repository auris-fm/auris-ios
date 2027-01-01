import Foundation

/// The feedback form's state (feedback-and-error-triage.md, "What the apps send").
///
/// Send stays disabled until the message has text. An accepted report ends in `.sent` (the
/// SDK queues and retries while offline, so the form says it will be sent); a refusal keeps
/// the message and ends in `.failed`, and the user can send again.
///
/// A local build has no Sentry DSN, so `FeedbackReporter.send` can only refuse. The model
/// knows that up front (`unavailable`): the form says so above the message field, Send stays off and
/// the field is locked, instead of letting a report be typed and then refused. The note is
/// English only because these builds never ship.
@MainActor
final class FeedbackFormModel: ObservableObject {
    enum State: Equatable {
        case editing
        case sending
        /// The SDK accepted the report.
        case sent
        /// The SDK is not running — the message stays and the form says it could not be sent.
        case failed
    }

    @Published var message: String = "" {
        didSet {
            if state == .failed { state = .editing }
        }
    }

    @Published private(set) var state: State = .editing

    /// The build has no Sentry DSN, so no report can be sent from it.
    let unavailable: Bool

    /// The reason shown above the message field when `unavailable`. English only: a build without a
    /// Sentry DSN is a local developer build and never ships.
    var unavailableNote: String? {
        unavailable ? "Feedback isn't available in this build." : nil
    }

    private let submit: @MainActor (String) async -> FeedbackReporter.Outcome

    init(
        sentryDsn: String = ApiCredentials.sentryDSN,
        submit: @escaping @MainActor (String) async -> FeedbackReporter.Outcome = { await FeedbackReporter.send(message: $0) }
    ) {
        self.unavailable = sentryDsn.isEmpty
        self.submit = submit
    }

    /// Send is enabled only while editing a message that has text — and never when the build
    /// cannot send at all.
    var canSend: Bool {
        guard !unavailable else { return false }
        guard state == .editing || state == .failed else { return false }
        return !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The field accepts text only while the build can send and the report is not in flight.
    var isEditable: Bool {
        guard !unavailable else { return false }
        return state == .editing || state == .failed
    }

    func send() async {
        guard canSend else { return }
        state = .sending
        switch await submit(message) {
        case .accepted: state = .sent
        case .refused: state = .failed
        }
    }
}
