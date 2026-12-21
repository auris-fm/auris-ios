import AVFAudio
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

    /// Set by the check seam and consumed by the charge seam: the account switch that must not
    /// leak into the charge.
    private var pendingSwitch = false
    private var accountAfterCheck: String?

    private func makeQueue(
        now: @escaping () -> Date = Date.init,
        canKeep: @escaping (String, String) -> Bool = { _, _ in true },
        chargeKeep: @escaping (String, String) -> Bool = { _, _ in true },
        accountForPublication: @escaping () -> String = { "" },
        ownerForPublication: @escaping () -> String = { "" },
        stagingLayout: @escaping VoiceSharingQueue.StagingLayout = VoiceSharingQueue.defaultStaging
    ) -> VoiceSharingQueue {
        return VoiceSharingQueue(
            root: root, now: now,
            localDay: { "2026-12-20" },
            canKeep: canKeep, chargeKeep: chargeKeep,
            accountForPublication: accountForPublication,
            ownerForPublication: ownerForPublication,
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
            canKeep: { _, _ in kept < 20 },
            chargeKeep: { _, _ in charged += 1; kept += 1; return true })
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
            canKeep: { _, _ in kept < 20 },
            chargeKeep: { _, _ in kept += 1; return true },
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
            canKeep: { _, _ in kept < 20 },
            chargeKeep: { _, _ in kept += 1; return true })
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
        // Seeded under the account the queue publishes as: the counter is per account, so seeding a
        // different one would leave this account at zero and prove nothing.
        let account = "account-a"
        while store.keptCount(forAccount: account, onLocalDay: day) < 19 {
            XCTAssertTrue(store.canKeepToday(forAccount: account, onLocalDay: day))
            store.chargeKeep(forAccount: account, onLocalDay: day)
        }
        let queueRootName = "dkc-\(UUID().uuidString)"
        let queue = VoiceSharingQueue(
            root: FileManager.default.temporaryDirectory.appendingPathComponent(queueRootName),
            localDay: { day },
            canKeep: { account, day in store.canKeepToday(forAccount: account, onLocalDay: day) },
            chargeKeep: { account, day in store.chargeKeep(forAccount: account, onLocalDay: day) },
            accountForPublication: { account })
        async let first: String? = queue.publish(audio: Data([1]), metadata: Data([2]), name: "clip-A")
        async let second: String? = queue.publish(audio: Data([3]), metadata: Data([4]), name: "clip-B")
        let results = await [first, second]
        XCTAssertEqual(results.compactMap { $0 }.count, 1,
                       "at 19 kept, two overlapping publications keep AT MOST one more")
        XCTAssertEqual(store.keptCount(forAccount: account, onLocalDay: day), 20,
                       "the counter reads exactly 20")
        let names = try FileManager.default.contentsOfDirectory(
            atPath: FileManager.default.temporaryDirectory
                .appendingPathComponent(queueRootName).path)
            .filter { !$0.hasPrefix(".") }
        XCTAssertEqual(names.count, 1, "exactly one folder on disk")
    }

    /// THE account-switch control, in two halves.
    ///
    /// The QUEUE half: the account is read once, before the admission, and carried to the charge —
    /// every seam call for one publication names the SAME account, so a store whose account changes
    /// in between cannot be charged for the wrong one.
    func test_aPublicationAsksEverySeamForOneAccount() async throws {
        var askedFor: [String] = []
        var liveAccount = "account-a"
        let queue = makeQueue(
            canKeep: { account, _ in askedFor.append("check:\(account)"); return true },
            chargeKeep: { account, _ in askedFor.append("charge:\(account)"); return true },
            accountForPublication: { liveAccount },
            // The staging path runs AFTER the admission and BEFORE the charge: the account switching
            // here is exactly the gap the reviewer named.
            stagingLayout: { root, name in
                liveAccount = "account-b"
                return VoiceSharingQueue.defaultStaging(root, name)
            })
        let name = await queue.publish(audio: audio(), metadata: metadata())
        XCTAssertNotNil(name)
        XCTAssertEqual(askedFor, ["check:account-a", "charge:account-a"],
                       "the account is read ONCE and carried: the switch mid-publication does not leak into the charge")
        XCTAssertEqual(liveAccount, "account-b", "premise: the account really did change mid-publication")
    }

    /// The STORE half: a charge names its account explicitly, and a charge for an account that no
    /// longer owns the store is refused — never silently applied to the account that replaced it.
    func test_storeChargeForAccount_isAppliedToThatAccountAndRefusedWhenStale() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "keep-scope-\(UUID().uuidString)"))
        var current = "account-a"
        let store = VoiceSharingEnrollmentStore(
            defaults: defaults,
            accountScopeProvider: { current },
            sessionIdentityProvider: { "session-A" })
        let day = "2026-12-20"

        // A charge for the CURRENT account is applied to it.
        XCTAssertTrue(store.chargeKeep(forAccount: "account-a", onLocalDay: day))
        XCTAssertEqual(store.keptCount(forAccount: "account-a", onLocalDay: day), 1)

        // A switches away; a charge naming A is now STALE and is refused.
        current = "account-b"
        XCTAssertFalse(store.chargeKeep(forAccount: "account-a", onLocalDay: day),
                       "a charge for an account that no longer owns the store is refused")
        XCTAssertEqual(store.keptCount(forAccount: "account-a", onLocalDay: day), 1,
                       "the stale charge changed nothing")
        XCTAssertEqual(store.keptCount(forAccount: "account-b", onLocalDay: day), 0,
                       "and the account that replaced it was never charged")

        // B has its own cap, unaffected by A's count.
        while store.canKeepToday(forAccount: "account-b", onLocalDay: day) {
            store.chargeKeep(forAccount: "account-b", onLocalDay: day)
        }
        XCTAssertEqual(store.keptCount(forAccount: "account-b", onLocalDay: day),
                       VoiceSharingEnrollmentStore.dailyKeepLimit,
                       "B fills its own twenty, not A's remainder")
        XCTAssertLessThanOrEqual(store.keptCount(forAccount: "account-a", onLocalDay: day),
                                 VoiceSharingEnrollmentStore.dailyKeepLimit)
    }

    /// A refused charge fails the publication: the recording belongs to an account that can no
    /// longer be charged, and nothing is left on disk for the account that replaced it.
    func test_chargeRefusedForAStaleAccount_doesNotPublish() async throws {
        let queueRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dks-stale-\(UUID().uuidString)")
        let queue = VoiceSharingQueue(
            root: queueRoot,
            canKeep: { _, _ in true },
            chargeKeep: { _, _ in false })
        let published = await queue.publish(audio: audio(), metadata: metadata(), name: "clip-A")
        XCTAssertNil(published, "a publication whose charge was refused is not published")
        let onDisk = (try? FileManager.default.contentsOfDirectory(atPath: queueRoot.path)) ?? []
        XCTAssertEqual(onDisk, [], "nothing is left on disk, staged or published")
    }

    /// The charge follows the RENAME, never precedes it. Two publications with the SAME name: the
    /// second cannot create its folder (the name is taken), so it must not consume a slot. Charging
    /// first would spend two of the day's twenty on one recording.
    func test_publishingTwiceWithTheSameName_chargesOnlyOnce() async throws {
        var kept = 0
        let queue = makeQueue(
            canKeep: { _, _ in kept < 20 },
            chargeKeep: { _, _ in kept += 1; return true })
        let first = await queue.publish(audio: audio(), metadata: metadata(), name: "dup")
        XCTAssertEqual(first, "dup")
        let second = await queue.publish(audio: audio(), metadata: metadata(), name: "dup")
        XCTAssertNil(second, "the second publication cannot take a name that is already on disk")
        XCTAssertEqual(kept, 1, "only the recording that actually published spent a slot")
        let count = await queue.count()
        XCTAssertEqual(count, 1)
    }

    /// A refused charge leaves nothing behind: the staged folder is removed and no entry exists.
    func test_aRefusedChargeRemovesTheStagedEntry() async throws {
        let queue = makeQueue(chargeKeep: { _, _ in false })
        let name = await queue.publish(audio: audio(), metadata: metadata(), name: "clip-A")
        XCTAssertNil(name)
        let count = await queue.count()
        XCTAssertEqual(count, 0)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        XCTAssertEqual(leftovers, [], "neither a published nor a staged folder is left behind")
    }

    /// THE ownership control the reviewer named: only bytes cross the actor hop today, so an event
    /// admitted under account A can sit behind a queue operation and reach `publish` when B owns the
    /// store — and today both the admission and the charge would then be B's. The capture's
    /// ownership rides WITH the publication and is validated inside `publish`, against the owner at
    /// that moment, before anything is written.
    func test_aPublicationWhoseCaptureOwnershipIsStale_isNotWritten() async throws {
        var owner = "account-b"
        var charged = 0
        let queue = makeQueue(
            canKeep: { _, _ in true },
            chargeKeep: { _, _ in charged += 1; return true },
            ownerForPublication: { owner })
        // Captured under A, while B owns the store by the time it publishes.
        let published = await queue.publish(
            audio: audio(), metadata: metadata(), captureOwner: "account-a")
        XCTAssertNil(published, "a capture owned by an account that no longer owns the store is dropped")
        XCTAssertEqual(charged, 0, "nothing is charged for it")
        let count = await queue.count()
        XCTAssertEqual(count, 0, "nothing reaches disk")
    }

    /// The same control at the moment of ownership change DURING the write: the account was the
    /// owner when `publish` began and is not by the time the folder is ready to rename.
    func test_ownershipChangingDuringTheWrite_stillPreventsThePublication() async throws {
        var owner = "account-a"
        var charged = 0
        let queue = makeQueue(
            canKeep: { _, _ in true },
            chargeKeep: { _, _ in charged += 1; return true },
            ownerForPublication: { owner },
            stagingLayout: { root, name in
                owner = "account-b" // A signs out mid-write
                return VoiceSharingQueue.defaultStaging(root, name)
            })
        let published = await queue.publish(
            audio: audio(), metadata: metadata(), captureOwner: "account-a")
        XCTAssertNil(published)
        XCTAssertEqual(charged, 0)
        let count = await queue.count()
        XCTAssertEqual(count, 0)
    }

    /// A capture whose owner still owns the store publishes normally: without this the two
    /// controls above could pass on a queue that refuses everything.
    func test_aPublicationWhoseCaptureOwnershipIsCurrent_isWritten() async throws {
        var charged = 0
        let queue = makeQueue(
            chargeKeep: { _, _ in charged += 1; return true },
            ownerForPublication: { "account-a" })
        let published = await queue.publish(
            audio: audio(), metadata: metadata(), captureOwner: "account-a")
        XCTAssertEqual(published, published, "a current owner publishes")
        XCTAssertNotNil(published)
        XCTAssertEqual(charged, 1)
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

    // MARK: - Capture ownership end to end

    /// The ownership a capture ADOPTS at speech admission rides with the event, and a publication
    /// whose capture belongs to a former owner is REFUSED — never charged, never written. Nothing
    /// here injects `captureOwner`: the collector is driven exactly as production does it, the sink
    /// hands the event on, and only the store's account changes in between.
    func test_aCaptureWhoseAccountLostTheStoreIsRefusedAtPublication() async throws {
        var storeAccount = "account-a"
        var chargedAccounts: [String] = []
        var deliveredOwners: [String?] = []
        let queue = makeQueue(
            canKeep: { _, _ in true },
            chargeKeep: { account, _ in chargedAccounts.append(account); return true },
            accountForPublication: { storeAccount },
            ownerForPublication: { storeAccount })
        let sink = VoiceSharingDirectSink(
            queue: queue, isEnabled: { true },
            encoderProvenance: {
                VoiceSharingContributionEncoder.Provenance(
                    platform: "ios", appVersion: "9.0", build: "1000", captureSessionID: "gen-A",
                    models: .init(vad: nil, wakeword: nil, asr: nil, translation: nil, router: nil),
                    conversionVersion: "v1")
            },
            keepConditions: { _ in nil },
            requestUploadDrain: {})
        let collector = VoiceSharingCollector(
            isCollectionPermitted: { true },
            outcomeWaitLimit: .init(milliseconds: 60_000, ceilingMilliseconds: 60_000),
            membership: { VoiceSharingEnrollmentStore.State() },
            epochProvider: { "epoch-1" }, sessionIdentity: { "gen-A" },
            selectedInputPort: {
                VoiceSharingCollector.SelectedInput(
                    port: AVAudioSession.Port.headsetMic.rawValue, uid: "headset-1", outputPort: nil)
            },
            currentOwner: { storeAccount },
            sink: { event in
                deliveredOwners.append(event.captureOwner)
                let done = DispatchSemaphore(value: 0)
                Task { await sink.handle(event); done.signal() }
                _ = done.wait(timeout: .now() + 10)
            })
        collector.deliversSynchronouslyForTesting = true
        let segmenter = NativeVadSegmenter(threshold: 0.5, silenceTimeoutMs: -1, minSpeechFrames: 2)
        let engine = VoiceAsrEngine(
            capture: OwnershipSilentCapture(), segmenter: segmenter,
            backend: OwnershipStubBackend(), signalFilter: SignalFilter(),
            wakeWordDetector: OwnershipDetectedWake(),
            gracePeriodSignal: GracePeriodSignal(), translationStage: nil)
        engine.contributionCollector = collector
        XCTAssertTrue(engine.start(), "premise: engine started")
        defer { engine.stop(keepSession: false) }

        let frame = [Float](repeating: 0.8, count: 320)
        segmenter.process(frame)
        segmenter.process(frame)

        // B now owns the store. The capture was admitted under A, so its ownership no longer
        // matches: publication is refused rather than charged to either account.
        storeAccount = "account-b"

        let context = try XCTUnwrap(collector.currentCaptureContextForTesting,
                                    "premise: a capture is open")
        collector.engineReported(
            stage: "wake", outcome: .init(state: "completed", reason: nil, decision: "detected"),
            context: context)
        collector.speechCompleted(frame, context: context)

        XCTAssertEqual(deliveredOwners.last ?? nil, "account-a",
                       "the capture carries the account it was ADMITTED under, not a later one")
        XCTAssertEqual(chargedAccounts, [],
                       "a capture whose account no longer owns the store is refused BEFORE the charge")
        let queued = await queue.count()
        XCTAssertEqual(queued, 0, "and nothing is written")
    }

    /// The other side of the same guard: when the capture's account still owns the store, the
    /// publication goes through and is charged to it EXACTLY once. Without this, a guard that
    /// refused everything would satisfy the refusal control above.
    func test_aCaptureWhoseAccountStillOwnsTheStorePublishesAndIsChargedOnce() async throws {
        var storeAccount = "account-a"
        var chargedAccounts: [String] = []
        var deliveredOwners: [String?] = []
        let queue = makeQueue(
            canKeep: { _, _ in true },
            chargeKeep: { account, _ in chargedAccounts.append(account); return true },
            accountForPublication: { storeAccount },
            ownerForPublication: { storeAccount })
        let sink = VoiceSharingDirectSink(
            queue: queue, isEnabled: { true },
            encoderProvenance: {
                VoiceSharingContributionEncoder.Provenance(
                    platform: "ios", appVersion: "9.0", build: "1000", captureSessionID: "gen-A",
                    models: .init(vad: nil, wakeword: nil, asr: nil, translation: nil, router: nil),
                    conversionVersion: "v1")
            },
            keepConditions: { _ in nil },
            requestUploadDrain: {})
        let collector = VoiceSharingCollector(
            isCollectionPermitted: { true },
            outcomeWaitLimit: .init(milliseconds: 60_000, ceilingMilliseconds: 60_000),
            membership: { VoiceSharingEnrollmentStore.State() },
            epochProvider: { "epoch-1" }, sessionIdentity: { "gen-A" },
            selectedInputPort: {
                VoiceSharingCollector.SelectedInput(
                    port: AVAudioSession.Port.headsetMic.rawValue, uid: "headset-1", outputPort: nil)
            },
            currentOwner: { storeAccount },
            sink: { event in
                deliveredOwners.append(event.captureOwner)
                let done = DispatchSemaphore(value: 0)
                Task { await sink.handle(event); done.signal() }
                _ = done.wait(timeout: .now() + 10)
            })
        collector.deliversSynchronouslyForTesting = true
        let segmenter = NativeVadSegmenter(threshold: 0.5, silenceTimeoutMs: -1, minSpeechFrames: 2)
        let engine = VoiceAsrEngine(
            capture: OwnershipSilentCapture(), segmenter: segmenter,
            backend: OwnershipStubBackend(), signalFilter: SignalFilter(),
            wakeWordDetector: OwnershipDetectedWake(),
            gracePeriodSignal: GracePeriodSignal(), translationStage: nil)
        engine.contributionCollector = collector
        XCTAssertTrue(engine.start(), "premise: engine started")
        defer { engine.stop(keepSession: false) }

        let frame = [Float](repeating: 0.8, count: 320)
        segmenter.process(frame)
        segmenter.process(frame)

        let context = try XCTUnwrap(collector.currentCaptureContextForTesting,
                                    "premise: a capture is open")
        collector.engineReported(
            stage: "wake", outcome: .init(state: "completed", reason: nil, decision: "detected"),
            context: context)
        collector.speechCompleted(frame, context: context)

        XCTAssertEqual(deliveredOwners.last ?? nil, "account-a")
        XCTAssertEqual(chargedAccounts, ["account-a"],
                       "the publication is charged to the account once, not twice")
        let queued = await queue.count()
        XCTAssertEqual(queued, 1, "the capture reaches disk")
    }
}

/// Stubs for the ownership control: silent capture, a backend that never runs, and a wake detector
/// that reports a positive verdict (the keep conditions require one).
private final class OwnershipSilentCapture: NativeAudioCapture {
    var isRunning: Bool = false
    func start(onSamples: @escaping ([Float]) -> Void, onError: @escaping (Error) -> Void) -> Bool {
        isRunning = true
        return true
    }
    func stop() { isRunning = false }
}

private final class OwnershipStubBackend: AsrBackend {
    func ensureReady() async -> Result<Void, Error> { .success(()) }
    func transcribe(samples: [Float], sampleRateHz: Int) async -> AsrResult {
        AsrResult(text: "", detectedLanguage: nil)
    }
    var requiredModel: ModelSpec {
        ModelSpec(id: "stub", files: [], targetDir: NSTemporaryDirectory())
    }
    var capabilities: AsrCapabilities { AsrCapabilities(canTranslateToEnglish: false) }
    func release() {}
}

private final class OwnershipDetectedWake: WakeWordDetectorProtocol {
    func detect(samples: [Float], sampleRate: Int) -> WakeWordResult {
        .detected(confidence: 1, completionSample: samples.count)
    }
    func release() {}
}
