import Foundation
import SwiftProtobuf
import PocketCastsDataModel
import PocketCastsUtils

class SyncTask: ApiBaseTask, @unchecked Sendable {
    private static let processDataLock = NSObject()

    lazy var importQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 6

        return queue
    }()

    var totalToImport = 0
    var upToPodcast = 0

    var status = UpdateStatus.notStarted

    private lazy var legacyLastModifiedFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withYear, .withMonth, .withDay, .withDashSeparatorInDate, .withColonSeparatorInTime, .withTime, .withFractionalSeconds]

        return formatter
    }()

    private lazy var evenMoreLegacyLastModifiedFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withYear, .withMonth, .withDay, .withDashSeparatorInDate, .withColonSeparatorInTime, .withTime]

        return formatter
    }()

    override func apiTokenAcquired(token: String) {
        performSync(token: token)
    }

    override func apiTokenAcquisitionFailed() {
        status = .failed
    }

    func incrementalSyncRequest(token: String) -> URLRequest? {
        // A first sync with an account has no cursor (sync.md): the guard that
        // used to skip full syncs here is gone — the request below simply omits
        // `lastModified` and the server returns every synced record.
        guard let url = URL(string: ServerConstants.Urls.api() + "api/v1/sync") else {
            return nil
        }

        let episodesToSync = DataManager.shared.unsyncedEpisodes(limit: ServerConstants.Limits.maxEpisodesToSync)
        guard let dataToSend = createIncrementalSyncData(episodesToSync: episodesToSync) else { return nil }

        var request = createRequest(url: url, method: "POST", token: token)
        AurisRequestID.apply(to: &request, label: "Sync")
        request.httpBody = dataToSend

        return request
    }

    /// Whether the next sync is a first sync with this account, whose single
    /// `/api/v1/sync` call sends no cursor and imports every synced record.
    static func isFullSyncPending(defaults: UserDefaults = .standard) -> Bool {
        SyncAccountState.syncCursor(defaults: defaults) == nil
    }

    private func performSync(token: String) {
        // One `/api/v1/sync` call covers both cases: with a cursor it is an
        // incremental sync, without one it is a first sync whose response
        // carries every synced record. The home-grid `user/podcast/list`
        // refresh that used to run on every sync is gone — the grid comes
        // from the sync records themselves.
        performIncrementalSync(token: token)
    }

    private func performIncrementalSync(token: String) {
        if isCancelled {
            status = .cancelled
            return
        }

        let episodesToSync = DataManager.shared.unsyncedEpisodes(limit: ServerConstants.Limits.maxEpisodesToSync)
        guard let dataToSend = createIncrementalSyncData(episodesToSync: episodesToSync) else { return }
        if isCancelled {
            status = .cancelled
            return
        }

        let url = ServerConstants.Urls.api() + "api/v1/sync"
        FileLog.shared.addMessage("[Sync] X-Request-Id \(UUID().uuidString)")
        let (data, httpStatus) = postToServer(url: url, token: token, data: dataToSend)
        status = processSyncData(data, httpStatus: httpStatus, episodesToSync: episodesToSync)
        if status == .failed {
            ServerNotificationsHelper.shared.fireSyncFailed()
            return
        }

        status = .success
    }

    func processSyncData(_ data: Data?, httpStatus: Int, episodesToSync: [Episode]) -> UpdateStatus {
        guard let responseData = data, httpStatus == ServerConstants.HttpConstants.ok else {
            FileLog.shared.addMessage("SyncTask: syncing failed with status \(httpStatus)")

            return .failed
        }

        // ensure that only one thread can be processing data at once. The code below isn't thread safe, and will lead to potential issues otherwise
        objc_sync_enter(SyncTask.processDataLock)
        defer { objc_sync_exit(SyncTask.processDataLock) }

        do {
            DataManager.shared.markAllPodcastsSynced()
            DataManager.shared.markAllPlaylistsSynced()
            DataManager.shared.markAllFoldersSynced()

            Task {
                await dataManager.bookmarks.markAllBookmarksAsSynced()
            }

            let response = try Api_SyncUpdateResponse(serializedBytes: responseData)
            processServerData(response: response)

            StatsManager.shared.setSyncStatus(.synced)

            UserDefaults.standard.set(Date(), forKey: ServerConstants.UserDefaults.lastSyncTime)
            if response.lastModified > 0 {
                SyncAccountState.setSyncCursor(response.lastModified)
            }

            return .success
        } catch {
            FileLog.shared.addMessage("SyncTask: syncing failed due to exception \(error.localizedDescription)")
            ServerNotificationsHelper.shared.fireSyncFailed()
        }

        return .failed
    }

    /// Builds the incremental sync request body from the current local
    /// changes. Internal so tests can assert the body is independent of the
    /// Plus entitlement.
    func createIncrementalSyncData(episodesToSync: [Episode]) -> Data? {
        var records = [Api_Record]()
        if let podcastChanges = changedPodcasts() {
            records += podcastChanges
        }
        if let episodeChanges = changedEpisodes(for: episodesToSync) {
            records += episodeChanges
        }
        if let filterChanges = changedPlaylists() {
            records += filterChanges
        }
        if let folderChanges = changedFolders() {
            records += folderChanges
        }
        if let statsChanges = changedStats() {
            records.append(statsChanges)
        }

        // Bookmark records would go to Pocket Casts' sync: they stay off
        // whatever the Plus entitlement says until bookmark sync moves to
        // Auris.
        if SubscriptionHelper.pocketCastsServerPathEnabled(.bookmarkSync), let bookmarks = changedBookmarks() {
            records += bookmarks
            FileLog.shared.addMessage("SyncTask: Number of changed bookmarks: \(bookmarks.count)")
        }

        FileLog.shared.addMessage("SyncTask: sending \(records.count) changed items to the server")

        do {
            var syncRequest = Api_SyncUpdateRequest()
            syncRequest.records = records
            // The cursor is per account (sync.md); a first sync with an
            // account omits it, which the protobuf default (0) encodes.
            if let lastModified = SyncAccountState.syncCursor() {
                syncRequest.lastModified = lastModified
            }
            syncRequest.deviceUtcTimeMs = TimeFormatter.currentUTCTimeInMillis()
            if let country = Locale.current.region?.identifier {
                syncRequest.country = country
            }
            syncRequest.deviceID = ServerConfig.shared.syncDelegate?.uniqueAppId() ?? ""
            syncRequest.deviceType = Google_Protobuf_Int32Value(ServerConstants.Values.deviceTypeiOS)

            return try syncRequest.serializedData()
        } catch {}

        return nil
    }
}
