import Foundation
import PocketCastsServer
import PocketCastsUtils
import UserNotifications

/// accounts.md "After Not now": in the background the app posts at most one
/// notification that opens the notice, until the user opens the notice or agrees; with
/// notification permission off it posts none (the Settings row and the next-launch notice
/// still lead back).
enum TermsRecoveryNotifier {
    /// The one-shot flag: set once the notification was posted, cleared when the notice is
    /// opened or the terms are agreed.
    static let notifiedKey = "aurisTermsRecoveryNotified"
    /// Fixed identifier: posting again replaces the pending request, so at most one exists.
    static let requestIdentifier = "auris.terms-recovery"
    /// Deep link the notification carries — `/terms` opens the notice (see
    /// `AppDelegate.setupRoutes`).
    static let deepLink = "pktc://terms"

    /// Whether a notification is due: the session is held, permission is on, and none was
    /// posted since the notice was last opened or the terms agreed.
    static func shouldPost(isHeld: Bool, authorized: Bool, alreadyNotified: Bool) -> Bool {
        isHeld && authorized && !alreadyNotified
    }

    /// One app-level observer spends the allowance where the session ends, whatever screen
    /// is alive: agreeing (`accountTermsAccepted`) and any sign-out — user-initiated or
    /// forced (`userLoginDidChange`).
    private static var observers: [NSObjectProtocol] = []

    static func observeSessionChanges(defaults: UserDefaults = .standard,
                                      center: NotificationCenter = .default) {
        guard observers.isEmpty else { return }
        observers.append(center.addObserver(
            forName: .accountTermsAccepted, object: defaults, queue: .main
        ) { _ in clearNotified(defaults: defaults) })
        observers.append(center.addObserver(
            forName: .userLoginDidChange, object: nil, queue: .main
        ) { _ in clearNotified(defaults: defaults) })
    }

    /// Test seam: drop the installed observers so a case can install its own on a private
    /// center and suite without disturbing the app's.
    static func stopObservingSessionChanges(center: NotificationCenter = .default) {
        for token in observers { center.removeObserver(token) }
        observers.removeAll()
    }

    static func wasNotified(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: notifiedKey)
    }

    static func markNotified(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: notifiedKey)
    }

    /// Cleared when the user opens the notice or agrees — the next background refusal may
    /// post one again.
    static func clearNotified(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: notifiedKey)
    }

    /// The notification content: the copy, the deep-link destination and the deepLink
    /// category — without that category the tap goes to the episode handler and the link
    /// never fires (`NotificationsHelper.didReceive` dispatches on it). Built apart from
    /// the posting so a test can pin both.
    static func notificationContent() -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = L10n.termsRecoveryNotificationTitle
        content.body = L10n.termsRecoveryNotificationBody
        content.categoryIdentifier = NotificationsHelper.NotificationsCategory.deepLink.rawValue
        content.userInfo = ["destination_url": deepLink]
        return content
    }

    /// Posts the one allowed notification if due. Checks the system permission first;
    /// with notifications off nothing is posted and the flag is untouched.
    static func postIfDue(defaults: UserDefaults = .standard,
                          isHeld: Bool? = nil,
                          center: UNUserNotificationCenter = .current()) {
        let held = isHeld ?? TermsRecovery.isHeld(isSignedIn: SyncManager.isUserLoggedIn(),
                                                  termsCurrent: ServerSettings.accountTermsCurrent(defaults: defaults))
        guard held, !wasNotified(defaults: defaults) else { return }
        center.getNotificationSettings { settings in
            let authorized = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            guard shouldPost(isHeld: held, authorized: authorized, alreadyNotified: wasNotified(defaults: defaults)) else {
                return
            }
            let content = notificationContent()
            // The flag is set BEFORE the add, not in its completion — two held background
            // turns closing together would both pass the check otherwise. A failed add clears
            // the flag, so the next refusal retries.
            markNotified(defaults: defaults)
            let request = UNNotificationRequest(identifier: requestIdentifier, content: content, trigger: nil)
            center.add(request) { error in
                if let error {
                    FileLog.shared.addMessage("[TermsRecovery] notification not scheduled: \(error)")
                    clearNotified(defaults: defaults)
                }
            }
        }
    }
}
