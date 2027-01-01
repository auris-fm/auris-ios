import Foundation

/// One app-owned confirmation the app is holding: the exact operation the cloud proposed, the
/// message it asks the listener to confirm, and the read-back line it spoke.
///
/// The record IS the binding the spec requires ("Confirmation binds the exact target, arguments,
/// operation and current pending state"): an execution goes through this record's own operation and
/// arguments, never through a re-derived or re-arrived value, and a resolution is accepted only
/// against this record's `pendingId`.
struct PendingConfirmation: Equatable {
    /// Minted when the confirmation BEGINS, carried on every cloud turn while it is pending.
    let pendingId: String
    /// `{tool, action}` of the operation the app will execute on confirm — e.g. `feedback.send`.
    let tool: String
    let action: String
    /// The operation's EXACT arguments, as the cloud sent them (for `feedback.send`: `{message}`).
    let arguments: [String: CloudRouteJSONValue]
    /// The app's own confirmation question (what it spoke), carried as `pending_confirmation.question`.
    let question: String
    /// The language the read-back was spoken in, so the result line speaks the same one.
    let languageTag: String
    /// The utterance's language as the turn carried it, kept for the record only.
    let sourceLanguage: String?

    /// The `pending_confirmation` wire object this record becomes (`cloud-assistant.md` > Turn
    /// control fields): `{pending_id, operation: {tool, action, arguments}, question}`.
    var wireValue: CloudPendingConfirmation {
        CloudPendingConfirmation(
            pendingId: pendingId,
            tool: tool,
            action: action,
            arguments: arguments,
            question: question
        )
    }
}

/// The app's live app-owned confirmation (`voice-intents.md` > Multi-Turn and Confirmation;
/// `cloud-assistant.md` > Confirmation and clarification ownership).
///
/// ONE pending confirmation at a time, owned by the app: begun when a cloud `action` names an
/// operation that requires confirmation (the app does not execute it), carried on every cloud turn
/// while it lives, and ended by exactly one settlement — a matching `pending_resolution`
/// (`confirm`, `deny`, `cancel`, `new_command`), a turn that carried it and ended without a
/// matching resolution, a preempting local control, a turn whose reply could not reach the cloud,
/// or the end of the voice conversation / an interrupted read-back. Every other path CLEARS it
/// without executing, so nothing can later execute from a stale reply.
///
/// Thread-safe by a lock: the sink settles it from the turn's task and the service/engine read it
/// from the recognition path.
final class PendingConfirmationStore: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: PendingConfirmation?

    /// The live pending confirmation, or nil.
    func current() -> PendingConfirmation? {
        lock.lock(); defer { lock.unlock() }
        return pending
    }

    /// Begins a pending confirmation for `tool`/`action` with the cloud's exact `arguments` and the
    /// app's read-back `question`. A previous pending confirmation, if any, is replaced — the newer
    /// proposal is the one the listener is being asked about now.
    @discardableResult
    func begin(
        tool: String,
        action: String,
        arguments: [String: CloudRouteJSONValue],
        question: String,
        languageTag: String,
        sourceLanguage: String? = nil
    ) -> PendingConfirmation {
        let record = PendingConfirmation(
            pendingId: UUID().uuidString.lowercased(),
            tool: tool,
            action: action,
            arguments: arguments,
            question: question,
            languageTag: languageTag,
            sourceLanguage: sourceLanguage
        )
        lock.lock()
        pending = record
        lock.unlock()
        return record
    }

    /// Takes the pending confirmation IF `pendingId` matches the live record, atomically: a
    /// resolution for a different (stale, superseded) record takes nothing and leaves the live one
    /// alone. The caller decides what the outcome means; `confirm` is the only outcome that executes.
    func takeMatching(_ pendingId: String) -> PendingConfirmation? {
        lock.lock()
        let live: PendingConfirmation?
        if let stored = pending, stored.pendingId == pendingId {
            pending = nil
            live = stored
        } else {
            live = nil
        }
        lock.unlock()
        return live
    }

    /// Cancels the live pending confirmation, if any. Returns the cancelled record.
    @discardableResult
    func cancel() -> PendingConfirmation? {
        lock.lock()
        let live = pending
        pending = nil
        lock.unlock()
        return live
    }

    /// Cancels the live pending confirmation IF its own read-back `question` is the line that
    /// was interrupted — a read-back that did not finish playing cancels the pending flow
    /// (voice-intents.md > feedback: "If the read-back is interrupted ... the pending send is
    /// cancelled and nothing is sent"). Matching on the question means an interruption of some
    /// OTHER spoken line never cancels the confirmation. A successor reading back the SAME text
    /// (the same message proposed again) matches too: it is the same read-back question, and the
    /// listener heard it cut off.
    @discardableResult
    func cancelIfQuestion(_ question: String) -> PendingConfirmation? {
        lock.lock()
        let live: PendingConfirmation?
        if let stored = pending, stored.question == question {
            pending = nil
            live = stored
        } else {
            live = nil
        }
        lock.unlock()
        return live
    }

    /// Cancels only `pendingId`'s record if it is still the live one — a settlement for an older
    /// record must not cancel a successor's confirmation.
    @discardableResult
    func cancelIfMatching(_ pendingId: String) -> PendingConfirmation? {
        lock.lock()
        let live: PendingConfirmation?
        if let stored = pending, stored.pendingId == pendingId {
            pending = nil
            live = stored
        } else {
            live = nil
        }
        lock.unlock()
        return live
    }
}
