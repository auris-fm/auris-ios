import GRDB
import XCTest

@testable import PocketCastsDataModel
@testable import PocketCastsServer
@testable import podcasts
import PocketCastsUtils

/// Accounts task 1: Plus is unlocked for everyone through one central switch,
/// while the paths that call Pocket Casts' servers stay off whatever the
/// entitlement says (files, generated transcripts, bookmark sync to Pocket
/// Casts, End of Year ratings sync).
final class PlusUnlockTests: XCTestCase {
    private var originalDataManager: DataManager!
    private var dataManager: DataManager!
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()

        UserDefaults.standard.removeObject(forKey: ServerConstants.UserDefaults.subscriptionPaid)
        UserDefaults.standard.removeObject(forKey: ServerConstants.UserDefaults.subscriptionTier)

        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        originalDataManager = DataManager.shared
        dataManager = DataManager(dbQueue: GRDBQueue(dbPool: try DatabasePool(path: directory.appendingPathComponent("podcasts.sqlite").path)))
        DataManager.shared = dataManager
        // Restored in a teardown block, so the network guard's end-of-test
        // leftover check (its own teardown block, registered first and therefore
        // run last) sees the host as this class found it.
        addTeardownBlock { [originalDataManager, directory] in
            ServerSettings.syncingV2Token = nil
            DataManager.shared = originalDataManager!
            try? FileManager.default.removeItem(at: directory!)
            UserDefaults.standard.removeObject(forKey: ServerConstants.UserDefaults.subscriptionPaid)
            UserDefaults.standard.removeObject(forKey: ServerConstants.UserDefaults.subscriptionTier)
        }
    }

    override func tearDownWithError() throws {
        try super.tearDownWithError()
    }

    // MARK: - The central grant

    func testHasActiveSubscriptionAlwaysGrants() {
        UserDefaults.standard.set(false, forKey: ServerConstants.UserDefaults.subscriptionPaid)

        XCTAssertTrue(SubscriptionHelper.hasActiveSubscription(), "Plus is granted to everyone, signed in or not")
    }

    func testHasActiveSubscriptionGrantsWithStoredPaidFlag() {
        UserDefaults.standard.set(true, forKey: ServerConstants.UserDefaults.subscriptionPaid)

        XCTAssertTrue(SubscriptionHelper.hasActiveSubscription())
    }

    func testPaidFeaturesAreUnlockedSignedOut() {
        UserDefaults.standard.set(false, forKey: ServerConstants.UserDefaults.subscriptionPaid)

        XCTAssertTrue(PaidFeature.bookmarks.isUnlocked)
        XCTAssertTrue(PaidFeature.deselectChapters.isUnlocked)
        XCTAssertTrue(PaidFeature.slumber.isUnlocked)
    }

    // MARK: - Server paths stay off

    func testEveryPocketCastsServerPathStaysOff() {
        for path in [SubscriptionHelper.PocketCastsServerPath.cloudFiles,
                     .generatedTranscripts,
                     .generatedChapters,
                     .bookmarkSync,
                     .endOfYearRatingsSync] {
            XCTAssertFalse(SubscriptionHelper.pocketCastsServerPathEnabled(path), "\(path) calls Pocket Casts' servers and stays off whatever the entitlement says")
        }
    }

    @MainActor
    func testGeneratedTranscriptsNeverBypassTheOverlayWhenEnabled() async throws {
        UserDefaults.standard.set(true, forKey: ServerConstants.UserDefaults.subscriptionPaid)
        ServerSettings.syncingV2Token = "token"

        XCTAssertFalse(TranscriptViewController.generatedTranscriptsRequirePlus,
                       "generated transcripts are never put behind a paywall: while their Pocket Casts path is off they are unavailable, not purchasable")
        UserDefaults.standard.set(true, forKey: ServerConstants.UserDefaults.subscriptionPaid)

        let generatedChapters = try await ShowInfoCoordinator().loadChapters(podcastUuid: "p", episodeUuid: "e").2
        XCTAssertNil(generatedChapters, "generated chapters come from Pocket Casts' show-notes service and stay off whatever the entitlement says")

        let transcripts = try await ShowInfoCoordinator().loadTranscriptsMetadata(podcastUuid: "p", episodeUuid: "e")
        XCTAssertFalse(transcripts.hasGeneratedTranscripts, "generated transcript text comes from Pocket Casts' show-notes service and stays off whatever the entitlement says")
        XCTAssertFalse(transcripts.isDisplayingGeneratedTranscript, "a generated transcript is never offered while that path is off")
    }

    // MARK: - Sync request body is independent of the entitlement

    func testSyncRequestBodyDoesNotChangeWithEntitlement() async throws {
        dataManager.bookmarks.add(episodeUuid: "plus-unlock-seed-episode", podcastUuid: "plus-unlock-seed-podcast", title: "Plus unlock seed", time: 12)

        UserDefaults.standard.set(false, forKey: ServerConstants.UserDefaults.subscriptionPaid)
        let recordsWithout = try incrementalSyncRecords()

        UserDefaults.standard.set(true, forKey: ServerConstants.UserDefaults.subscriptionPaid)
        let recordsWith = try incrementalSyncRecords()

        XCTAssertEqual(recordsWithout, recordsWith,
                       "the sync request body must be identical with the entitlement granted and not granted")
        // Whatever else changes, no record may carry a bookmark payload while
        // bookmark sync to Pocket Casts is off.
        for record in recordsWithout {
            let parsed = try Api_Record(serializedBytes: record)
            if case .bookmark = parsed.record {
                XCTFail("bookmark records stay out of the sync body while bookmark sync to Pocket Casts is off")
            }
        }
    }

    func testSyncRequestTargetsTheAurisApiHost() throws {
        UserDefaults.standard.set(true, forKey: ServerConstants.UserDefaults.subscriptionPaid)

        let request = try XCTUnwrap(SyncTask().incrementalSyncRequest(token: "token"))

        XCTAssertEqual(request.url?.host, URL(string: ServerConstants.Urls.api())?.host,
                       "the sync call goes to the Auris API host: Pocket Casts' sync never sees the bookmark records")
    }

    private func incrementalSyncRecords() throws -> [Data] {
        let task = SyncTask()
        let data = try XCTUnwrap(task.createIncrementalSyncData(episodesToSync: []), "the sync body builder returned no data")
        let request = try Api_SyncUpdateRequest(serializedBytes: data)
        return try request.records.map { try $0.serializedBytes() }
    }
}
