import XCTest
@testable import podcasts

/// Every server answer maps to exactly one outcome, and every delete happens for a permitted reason.
final class VoiceSharingUploaderTests: XCTestCase {

    private var root: URL!
    private var log: [String]!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vsupload-\(UUID().uuidString)", isDirectory: true)
        // The queue writes into this directory, so it has to exist before the first publish.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        log = []
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    /// Each case measures one recording of its own: a shared root let a previous case's leftover
    /// satisfy the next case's "nothing remains" assertion.
    private func resetRoot() throws {
        try? FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func queue(now: @escaping () -> Date = Date.init) -> VoiceSharingQueue {
        VoiceSharingQueue(root: root, now: now, log: { [weak self] in self?.log.append($0) })
    }

    private func publish(_ queue: VoiceSharingQueue, name: String = UUID().uuidString) async throws -> VoiceSharingQueue.Entry {
        _ = await queue.publish(
            audio: Data(repeating: 7, count: 16),
            metadata: Data(#"{"enrollment_epoch":"epoch-1"}"#.utf8),
            name: name)
        let published = await queue.entries()
        return try XCTUnwrap(published.first { $0.name == name })
    }

    private func uploader(
        _ queue: VoiceSharingQueue,
        answer: @escaping (VoiceSharingQueue.Entry, @escaping () -> Bool) async -> VoiceSharingUploader.Answer,
        refresh: @escaping () async -> Bool = { true },
        identity: @escaping () -> (account: String, epoch: String)? = { ("acct-1", "epoch-1") },
        sharing: @escaping () -> Bool = { true },
        now: @escaping () -> Date = Date.init
    ) -> VoiceSharingUploader {
        VoiceSharingUploader(
            queue: queue,
            send: answer,
            refreshSignIn: refresh,
            currentIdentity: identity,
            sharingEnabled: sharing,
            now: now,
            log: { [weak self] in self?.log.append($0) })
    }

    /// OFF-IS-DELETE: an off still to be sent rides the SAME wakes as the upload pass — including
    /// while sharing is OFF, which is exactly when the pass itself is refused. A resend that only ran
    /// when uploads were authorized would never run for the state it exists to deliver.
    func test_pendingOffResend_ridesTheWakeEvenWhenSharingIsOff() async throws {
        let q = queue()
        let resent = expectation(description: "the off was resent on the wake")
        resent.assertForOverFulfill = false
        let trigger = VoiceSharingUploadTrigger(
            uploader: uploader(q, answer: { _, _ in .response(status: 200) }, sharing: { false }),
            isAuthorized: { false },
            resendPendingOff: { resent.fulfill() })
        trigger.trigger()
        await fulfillment(of: [resent], timeout: 2)
    }

    // MARK: Terms hold (accounts.md "Terms acceptance")

    /// While the account has not accepted the current terms, automatic uploads
    /// pause: an authorized-by-sharing wake drains NOTHING until terms are
    /// accepted, and the next wake after acceptance resumes. The pause is the
    /// `isAuthorized` seam, so one gate covers queue admission, collection and
    /// the upload pass itself.
    func test_termsNotCurrent_pausesAutomaticUploadsUntilAccepted() async throws {
        let q = queue()
        _ = try await publish(q)
        var termsCurrent = false
        let accepted = expectation(description: "the upload after acceptance ran")
        let trigger = VoiceSharingUploadTrigger(
            uploader: uploader(
                q,
                answer: { _, _ in
                    if termsCurrent { accepted.fulfill() }
                    return .response(status: 201)
                },
                sharing: { termsCurrent }),
            isAuthorized: { termsCurrent })

        trigger.trigger()
        for _ in 0..<40 { await Task.yield() }
        let before = await q.count()
        XCTAssertEqual(before, 1, "no upload while the terms are not current")

        termsCurrent = true
        trigger.trigger()
        await fulfillment(of: [accepted], timeout: 2)
        let after = await q.count()
        XCTAssertEqual(after, 0, "acceptance lifts the hold and the next wake uploads")
    }

    // MARK: The answer table

    func test_any2xxDeletesTheRecording() async throws {
        for status in [200, 201, 204] {
            let q = queue()
            _ = try await publish(q)
            let u = uploader(q, answer: { _, _ in .response(status: status) })
            await u.drain()
            let pendingCount = await q.count()
            XCTAssertEqual(pendingCount, 0, "\(status) is an acceptance")
        }
    }

    func test_401RefreshesSignInAndRetriesWithoutDeleting() async throws {
        let q = queue()
        _ = try await publish(q)
        var refreshed = 0
        var calls = 0
        let u = uploader(
            q,
            answer: { _, _ in
                calls += 1
                return calls == 1 ? .response(status: 401) : .response(status: 201)
            },
            refresh: { refreshed += 1; return true })
        await u.drain()

        XCTAssertEqual(refreshed, 1, "an expired sign-in is refreshed")
        let pendingCount = await q.count()
        XCTAssertEqual(pendingCount, 0, "the retry then succeeded")
    }

    func test_401ThatCannotRefreshRetainsTheRecording() async throws {
        let q = queue()
        _ = try await publish(q)
        let u = uploader(q, answer: { _, _ in .response(status: 401) }, refresh: { false })
        await u.drain()

        let pendingCount = await q.count()
        XCTAssertEqual(pendingCount, 1, "a failed refresh says nothing about the recording")
        XCTAssertFalse(log.contains { $0.hasPrefix("delete") })
    }

    func test_everyOther4xxDeletesTheRecordingAsAFinalRefusal() async throws {
        for status in [400, 403, 404, 409, 410, 413, 415, 422] {
            try resetRoot()
            let q = queue()
            _ = try await publish(q)
            let u = uploader(q, answer: { _, _ in .response(status: status) })
            await u.drain()
            let pendingCount = await q.count()
            XCTAssertEqual(pendingCount, 0, "\(status) is final")
            XCTAssertTrue(log.contains { $0.contains("delete reason=refused-\(status)") },
                          "\(status) must delete for its own reason; log=\(log!)")
        }
    }

    func test_serverFailuresRetainTheRecordingAndBackOff() async throws {
        for status in [500, 502, 503] {
            try resetRoot()
            let q = queue()
            _ = try await publish(q)
            let u = uploader(q, answer: { _, _ in .response(status: status) })
            let outcomes = await u.drain()
            let retained = await q.count()
            let retainedNames = await q.entries().map(\.name)
            XCTAssertEqual(retained, 1,
                           "\(status) is retryable; outcomes=\(outcomes) log=\(log!) "
                           + "entries=\(retainedNames)")
        }
    }

    func test_noAnswerAtAllRetainsTheRecording() async throws {
        let q = queue()
        _ = try await publish(q)
        let u = uploader(q, answer: { _, _ in .noAnswer })
        await u.drain()
        let pendingCount = await q.count()
        XCTAssertEqual(pendingCount, 1)
    }

    // MARK: The delete conditions

    func test_sharingOffDeletesEveryRecording() async throws {
        let q = queue()
        _ = try await publish(q, name: "a")
        _ = try await publish(q, name: "b")
        let u = uploader(q, answer: { _, _ in .response(status: 201) }, sharing: { false })
        await u.drain()

        let pendingCount = await q.count()
        XCTAssertEqual(pendingCount, 0)
        XCTAssertTrue(log.contains { $0.contains("delete reason=sharing-off") })
    }

    func test_aRecordingFromAnotherEpochIsDeleted() async throws {
        let q = queue()
        _ = try await publish(q)
        let u = uploader(q, answer: { _, _ in .response(status: 201) }, identity: { ("acct-1", "epoch-2") })
        await u.drain()

        let pendingCount = await q.count()
        XCTAssertEqual(pendingCount, 0)
        XCTAssertTrue(log.contains { $0.contains("delete reason=epoch-changed") })
    }

    func test_anUnreadableRecordingIsDeleted() async throws {
        let q = queue()
        let entry = try await publish(q)
        try Data("not json".utf8).write(to: entry.metadataURL)
        let u = uploader(q, answer: { _, _ in .response(status: 201) })
        await u.drain()

        let pendingCount = await q.count()
        XCTAssertEqual(pendingCount, 0)
        XCTAssertTrue(log.contains { $0.contains("delete reason=unreadable") })
    }

    // MARK: A drain cannot spin on an entry it cannot delete

    /// A FileManager whose removals always fail, so local deletion of an accepted recording breaks.
    private final class RefusingRemovalFileManager: FileManager {
        var removalAttempts = 0
        override func removeItem(at URL: URL) throws {
            removalAttempts += 1
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func test_anAcceptedRecordingWhoseRemovalFailsIsSentExactlyOncePerDrain() async throws {
        let fm = RefusingRemovalFileManager()
        let q = VoiceSharingQueue(root: root, fileManager: fm, log: { [weak self] in self?.log.append($0) })
        _ = try await publish(q, name: "stuck")
        var sends = 0
        let u = uploader(q, answer: { _, _ in
            sends += 1
            // The first send is accepted. Any further send inside this drain means the loop is
            // spinning on an entry it failed to delete; the retryable answer ends the probe.
            return sends == 1 ? .response(status: 201) : .response(status: 503)
        })
        let outcomes = await u.drain()

        XCTAssertEqual(sends, 1, "one accepted send per drain; outcomes=\(outcomes) log=\(log!)")
        XCTAssertEqual(fm.removalAttempts, 1)
        XCTAssertTrue(log.contains { $0.contains("delete-failed") && $0.contains("stuck") },
                      "the failed removal is logged with the entry name; log=\(log!)")
        let pending = await q.count()
        XCTAssertEqual(pending, 1, "the entry stays for the next drain to try removal again")
    }

    func test_retryBookkeepingIsPrunedToTheLiveQueueAtTheStartOfEachDrain() async throws {
        let q = queue()
        let entry = try await publish(q, name: "gone")
        var answers: [Int] = [503, 201]
        let u = uploader(q, answer: { _, _ in
            .response(status: answers.isEmpty ? 201 : answers.removeFirst())
        })
        // One retry (bookkeeping grows), then acceptance (the folder is deleted).
        _ = await u.attempt(entry)
        _ = await u.attempt(entry)
        let pendingAfterAccept = await q.count()
        XCTAssertEqual(pendingAfterAccept, 0, "the retry then succeeded")
        XCTAssertEqual(u.failureCounts["gone"], 1, "precondition: bookkeeping still holds the entry")

        // The next drain prunes the bookkeeping to the live folders — which no longer include it.
        _ = await u.drain()
        XCTAssertEqual(u.failureCounts as [String: Int], [:], "no bookkeeping may outlive its folder")
    }

    // MARK: Not stalling

    func test_oneFailingRecordingDoesNotBlockTheOthers() async throws {
        let q = queue()
        _ = try await publish(q, name: "first")
        _ = try await publish(q, name: "second")
        let u = uploader(q, answer: { entry, _ in
            entry.name == "first" ? .response(status: 503) : .response(status: 201)
        })
        await u.drain()

        let pendingCount = await q.count()
        XCTAssertEqual(pendingCount, 1, "only the retryable one remains")
        let pendingEntries = await q.entries()
        XCTAssertEqual(pendingEntries.first?.name, "first")
    }
}