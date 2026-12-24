import Foundation
import PocketCastsDataModel

/// Caches podcast-existence lookups for the sync import path: several episode
/// records for one podcast must not each pay a database hit.
class PodcastExistsHelper {
    static let shared = PodcastExistsHelper()

    private var checkedUuidsThatExist: [String] = []

    private var lock = NSLock()

    func exists(uuid: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if checkedUuidsThatExist.contains(uuid) {
            return true
        }

        let exists = DataManager.shared.findPodcast(uuid: uuid, includeUnsubscribed: true) != nil

        if exists {
            checkedUuidsThatExist.append(uuid)
        }

        return exists
    }
}
