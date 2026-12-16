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
    }

    override func tearDownWithError() throws {
        ServerSettings.syncingV2Token = nil
        DataManager.shared = originalDataManager
        try FileManager.default.removeItem(at: directory)
        UserDefaults.standard.removeObject(forKey: ServerConstants.UserDefaults.subscriptionPaid)
        UserDefaults.standard.removeObject(forKey: ServerConstants.UserDefaults.subscriptionTier)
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

    func testCloudFilesFeatureStaysOff() {
        XCTAssertFalse(SubscriptionHelper.cloudFilesFeatureEnabled(), "files call Pocket Casts storage and stay off whatever the entitlement says")
    }

    func testGeneratedTranscriptsServerPathStaysOff() {
        XCTAssertFalse(SubscriptionHelper.generatedTranscriptsServerEnabled(), "generated transcripts are fetched from Pocket Casts and stay off whatever the entitlement says")
    }

    @MainActor
    func testGeneratedTranscriptsNeverBypassTheOverlayWhenEnabled() {
        UserDefaults.standard.set(true, forKey: ServerConstants.UserDefaults.subscriptionPaid)
        ServerSettings.syncingV2Token = "token"

        XCTAssertEqual(TranscriptViewController.generatedTranscriptsRequirePlus, FeatureFlag.generatedTranscripts.enabled,
                       "with the flag on, generated transcripts stay behind the paywall overlay even for a signed-in Plus user, because their text comes from Pocket Casts")
    }

    // MARK: - Sync request body is independent of the entitlement

    func testSyncRequestBodyDoesNotChangeWithEntitlement() throws {
        dataManager.bookmarks.add(episodeUuid: "plus-unlock-seed-episode", podcastUuid: "plus-unlock-seed-podcast", title: "Plus unlock seed", time: 12)

        UserDefaults.standard.set(false, forKey: ServerConstants.UserDefaults.subscriptionPaid)
        let recordsWithout = try incrementalSyncRecords()

        UserDefaults.standard.set(true, forKey: ServerConstants.UserDefaults.subscriptionPaid)
        let recordsWith = try incrementalSyncRecords()

        XCTAssertEqual(recordsWithout, recordsWith,
                       "the sync request body must be identical with the entitlement granted and not granted")
    }

    private func incrementalSyncRecords() throws -> [Data] {
        let task = SyncTask()
        let data = try XCTUnwrap(task.createIncrementalSyncData(episodesToSync: []), "the sync body builder returned no data")
        let request = try Api_SyncUpdateRequest(serializedBytes: data)
        return try request.records.map { try $0.serializedBytes() }
    }
}
