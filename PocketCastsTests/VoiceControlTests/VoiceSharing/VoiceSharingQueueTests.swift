import XCTest
@testable import podcasts

/// The queue holds folders and nothing else, and deletes on exactly the conditions the spec lists.
final class VoiceSharingQueueTests: XCTestCase {

    private var root: URL!
    private var log: [String]!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vsqueue-\(UUID().uuidString)", isDirectory: true)
        // The queue writes into this directory, so it must exist before the first publish; without
        // it every publish fails and the controls below would pass on an empty queue.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        log = []
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    private func makeQueue(
        now: @escaping () -> Date = Date.init,
        canKeep: @escaping (String) -> Bool = { _ in true },
        chargeKeep: @escaping (String) -> Void = { _ in },
        stagingLayout: @escaping VoiceSharingQueue.StagingLayout = VoiceSharingQueue.defaultStaging
    ) -> VoiceSharingQueue {
        return VoiceSharingQueue(
            root: root, now: now,
            localDay: { "2026-12-20" },
            canKeep: canKeep, chargeKeep: chargeKeep,
            stagingLayout: stagingLayout,
            log: { [weak self] in self?.log.append($0) })
    }

    private func audio(_ bytes: Int = 16) -> Data { Data(repeating: 7, count: bytes) }
    private func metadata() -> Data { Data(#"{"enrollment_epoch":"epoch-1"}"#.utf8) }

    // MARK: Publishing

    func test_publishCreatesOneFolderWithBothFiles() async throws {
        let queue = makeQueue()
        let published = await queue.publish(audio: audio(), metadata: metadata())
        let name = try XCTUnwrap(published)

        let folder = root.appendingPathComponent(name, isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("audio.wav").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("metadata.json").path))
        let pendingCount = await queue.count()
        XCTAssertEqual(pendingCount, 1)
        XCTAssertFalse(
            try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".") },
            "no temporary name may survive a successful publish")
    }

    /// THE DAILY KEEP LIMIT, serialized inside the queue's publish: at 19 kept,
    /// exactly ONE more is written and charged, and the refused publication never
    /// reaches disk.
    func test_dailyKeepLimit_atNineteen_admitsExactlyOneMore() async throws {
        var kept = 19
        var charged = 0
        let queue = makeQueue(
            canKeep: { _ in kept < 20 },
            chargeKeep: { _ in charged += 1; kept += 1 })
        // The 20th keep is admitted.
        let twentieth = await queue.publish(audio: audio(), metadata: metadata())
        XCTAssertNotNil(twentieth, "keep 20 is admitted at 19 kept")
        let afterTwentieth = await queue.count()
        XCTAssertEqual(afterTwentieth, 1, "the admitted clip reached disk")
        XCTAssertEqual(charged, 1, "the successful publication charged exactly once")
        // The 21st is refused before the write.
        let refused = await queue.publish(audio: audio(), metadata: metadata())
        XCTAssertNil(refused, "keep 21 is refused")
        XCTAssertTrue(log.contains { $0.contains("drop reason=daily-keep-limit-reached") })
        let afterRefusal = await queue.count()
        XCTAssertEqual(afterRefusal, 1, "the refused clip never reached disk")
        XCTAssertEqual(charged, 1, "a refusal consumes no slot")
    }

    /// A FAILED write at 19 kept consumes no slot: the next valid clip can still
    /// take slot 20.
    func test_writeFailureAtTheLastSlot_consumesNoKeep() async throws {
        var kept = 19
        // A REGULAR FILE where the staging folder must go: createDirectory fails for
        // real, which is the write failure this control is about.
        let blocker = root.appendingPathComponent("blocker", isDirectory: false)
        try Data([0]).write(to: blocker)
        let queue = makeQueue(
            canKeep: { _ in kept < 20 },
            chargeKeep: { _ in kept += 1 },
            stagingLayout: { _, _ in blocker })
        let failed = await queue.publish(audio: audio(), metadata: metadata())
        XCTAssertNil(failed, "the write fails")
        XCTAssertEqual(kept, 19, "a failed write never charges")
        let afterFailure = await queue.count()
        XCTAssertEqual(afterFailure, 0, "nothing reached disk")
        // The next valid clip still takes slot 20.
        let next = await queue.publish(audio: audio(), metadata: metadata())
        XCTAssertNotNil(next, "the next valid clip still takes slot 20")
        XCTAssertEqual(kept, 20, "the successful clip charged slot 20")
        let afterSuccess = await queue.count()
        XCTAssertEqual(afterSuccess, 1)
    }

    /// Draining (deleting) published entries never restores a consumed slot.
    func test_drainingTheQueue_doesNotRestoreTheKeepCount() async throws {
        var kept = 0
        let queue = makeQueue(
            canKeep: { _ in kept < 20 },
            chargeKeep: { _ in kept += 1 })
        let name = await queue.publish(audio: audio(), metadata: metadata())
        XCTAssertNotNil(name)
        XCTAssertEqual(kept, 1)
        let entries = await queue.entries()
        XCTAssertEqual(entries.first?.name, name)
        await queue.delete(try XCTUnwrap(entries.first), reason: "test-drain")
        XCTAssertEqual(kept, 1, "draining never restores a charge")
        let refused = await queue.publish(audio: audio(), metadata: metadata()) // still below limit; admitted
        XCTAssertNotNil(refused)
        XCTAssertEqual(kept, 2)
    }

    /// TWO CONCURRENT publications with distinct IDs against a REAL store seeded at
    /// 19 kept: exactly one folder, and the counter reads 20.
    func test_concurrentPublications_atNineteen_produceOneFolderAndCount20() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "daily-keep-concurrency-\(UUID().uuidString)"))
        let store = VoiceSharingEnrollmentStore(
            defaults: defaults,
            accountScopeProvider: { "account-a" },
            sessionIdentityProvider: { "session-A" })
        let day = "2026-12-20"
        while store.keptCount(onLocalDay: day) < 19 {
            XCTAssertTrue(store.canKeepToday(onLocalDay: day))
            store.chargeKeep(onLocalDay: day)
        }
        let queueRootName = "dkc-\(UUID().uuidString)"
        let queue = VoiceSharingQueue(
            root: FileManager.default.temporaryDirectory.appendingPathComponent(queueRootName),
            localDay: { day },
            canKeep: { store.canKeepToday(onLocalDay: $0) },
            chargeKeep: { store.chargeKeep(onLocalDay: $0) })
        async let first: String? = queue.publish(audio: Data([1]), metadata: Data([2]), name: "clip-A")
        async let second: String? = queue.publish(audio: Data([3]), metadata: Data([4]), name: "clip-B")
        let results = await [first, second]
        XCTAssertEqual(results.compactMap { $0 }.count, 1,
                       "at 19 kept, two overlapping publications keep AT MOST one more")
        XCTAssertEqual(store.keptCount(onLocalDay: day), 20,
                       "the counter reads exactly 20")
        let names = try FileManager.default.contentsOfDirectory(
            atPath: FileManager.default.temporaryDirectory
                .appendingPathComponent(queueRootName).path)
            .filter { !$0.hasPrefix(".") }
        XCTAssertEqual(names.count, 1, "exactly one folder on disk")
    }

    // MARK: Housekeeping

    func test_anIncompleteWriteIsRemovedAtStartup() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let leftover = root.appendingPathComponent(".writing-orphan", isDirectory: true)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)

        let queue = makeQueue()
        await queue.removeTemporaryEntries()

        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path),
                       "an unpublished folder is never a valid recording")
        XCTAssertTrue(log.contains { $0.contains("reason=incomplete-write") })
    }

    // MARK: Due entries

    func test_aRecordingOlderThanSevenDaysIsDeletedNotReturned() async throws {
        // Published under the real clock, then read after the bound has passed: the recording is
        // aged by TIME, which is the condition the queue's expiry rule is about.
        let queue = makeQueue()
        let first = await queue.publish(audio: audio(), metadata: metadata())
        _ = try XCTUnwrap(first)
        let later = makeQueue(now: { Date().addingTimeInterval(VoiceSharingQueue.maximumAge + 60) })

        let retained = await later.count()
        XCTAssertEqual(retained, 1, "setup: one recording is retained")
        let offered = await later.dueEntries()
        XCTAssertTrue(offered.isEmpty, "an expired recording is not offered")
        let remaining = await later.count()
        XCTAssertEqual(remaining, 0, "expired recordings are removed, not skipped; log=\(log!)")
        XCTAssertTrue(log.contains { $0.contains("delete reason=expired") })
    }

    func test_aDeferredEntryIsNotDueUntilItsWindowPasses() async throws {
        let created = Date(timeIntervalSince1970: 1_000_000)
        var current = created
        let queue = makeQueue(now: { current })
        _ = await queue.publish(audio: audio(), metadata: metadata())
        let publishedEntries = await queue.entries()
        let entry = try XCTUnwrap(publishedEntries.first)

        await queue.deferUntil(created.addingTimeInterval(60), entry: entry)
        let insideWindow = await queue.dueEntries()
        XCTAssertTrue(insideWindow.isEmpty, "inside the backoff window the entry is not offered")

        current = created.addingTimeInterval(61)
        let afterWindow = await queue.dueEntries()
        XCTAssertEqual(afterWindow.count, 1, "after the window it is offered again")
    }

    func test_entriesAreOfferedOldestFirst() async throws {
        let base = Date(timeIntervalSince1970: 1_000_000)
        var current = base
        let queue = makeQueue(now: { current })
        _ = await queue.publish(audio: audio(), metadata: metadata(), name: "second")
        current = base.addingTimeInterval(10)
        _ = await queue.publish(audio: audio(), metadata: metadata(), name: "third")

        let due = await queue.dueEntries()
        let names = due.map(\.name)
        XCTAssertEqual(names.count, 2)
        XCTAssertLessThanOrEqual(names[0], names[1], "oldest first")
    }
}