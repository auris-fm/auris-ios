import Foundation
import PocketCastsDataModel
import PocketCastsServer
import PocketCastsUtils

enum SignOutHelper {
    static func signout() {
        let paidPodcasts = DataManager.shared.allPaidPodcasts()
        UserDefaults.standard.removeObject(forKey: Constants.UserDefaults.supportName)
        UserDefaults.standard.removeObject(forKey: Constants.UserDefaults.supportEmail)
        SyncManager.signout(userInitiated: true)
        // accounts.md "After Not now": a later hold must start with a clean slate — the
        // one-shot notification allowance does not survive sign-out (or an account switch).
        TermsRecoveryNotifier.clearNotified()
        UserEpisodeManager.cleanupCloudOnlyFiles()
        Settings.setLoginDetailsUpdated()
        paidPodcasts.forEach { PodcastManager.shared.unsubscribe(podcast: $0) }

        NotificationCenter.postOnMainThread(notification: ServerNotifications.subscriptionStatusChanged)
        NotificationCenter.postOnMainThread(notification: .userLoginDidChange)
    }
}
