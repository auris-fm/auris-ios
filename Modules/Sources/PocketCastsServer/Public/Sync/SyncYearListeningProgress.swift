import Foundation
import Combine

/// Progress of the (now local-only) End of Year listening-data preparation.
/// The `history/year` server sync it used to report is gone (sync plan):
/// the stories build from local data, so the progress stays at zero.
public class SyncYearListeningProgress: ObservableObject {
    public static var shared = SyncYearListeningProgress()

    @Published public var progress: Double = 0

    var episodesToSync: Double = 0

    var syncedEpisodes: Double = 0

    @MainActor
    func episodeSynced() {
        syncedEpisodes += 1
        // There are a few additional requests after syncing episodes, so we hang on 95%
        progress = min(syncedEpisodes / episodesToSync, 0.95)
    }

    @MainActor
    public func reset() {
        progress = 0
        episodesToSync = 0
        syncedEpisodes = 0
    }
}
