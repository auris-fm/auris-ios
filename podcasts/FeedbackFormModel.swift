import Foundation

/// The feedback form's state (feedback-and-error-triage.md, "What the apps send").
///
/// Send stays disabled until the message has text. An accepted report ends in `.sent` (the
/// SDK queues and retries while offline, so the form says it will be sent); a refusal keeps
/// the message and ends in `.failed`, and the user can send again.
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

    private let submit: @MainActor (String) async -> FeedbackReporter.Outcome

    init(submit: @escaping @MainActor (String) async -> FeedbackReporter.Outcome = { await FeedbackReporter.send(message: $0) }) {
        self.submit = submit
    }

    /// Send is enabled only while editing a message that has text.
    var canSend: Bool {
        guard state == .editing || state == .failed else { return false }
        return !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
