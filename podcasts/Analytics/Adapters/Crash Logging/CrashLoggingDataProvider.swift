import Foundation
import PocketCastsServer
import AutomatticRemoteLogging

class CrashLoggingDataProvider: AutomatticRemoteLogging.CrashLoggingDataProvider {
    /// The Sentry user, per feedback-and-error-triage.md: the **Auris user ID**
    /// only (cloud-identity.md's `user_<uuid>`), and only while signed in to
    /// Auris. No email, no name — `ServerSettings.userId` is the Pocket Casts
    /// SYNC account ID and never reaches Sentry.
    static func sentryUserParts(signedIn: Bool, aurisUserId: String?) -> (id: String?, email: String?, username: String?)? {
        guard signedIn, let aurisUserId else { return nil }
        return (aurisUserId, nil, nil)
    }

    let sentryDSN = ApiCredentials.sentryDSN
    let userHasOptedOut = false
    let shouldEnableAutomaticSessionTracking = true
    var currentUser: AutomatticTracksModel.TracksUser? {
        // Signed in to AURIS (an account refresh token to exchange), not to
        // Pocket Casts sync. Signed-out reports carry no Sentry user at all.
        let signedIn = (try? ServerSettings.refreshToken()) != nil
        let parts = Self.sentryUserParts(signedIn: signedIn, aurisUserId: CloudIdentity.shared.userId)
        guard let parts, let id = parts.id else { return nil }
        return TracksUser(userID: id, email: nil, username: nil)
    }

    var buildType: String {
    #if STAGING
        return "staging"
    #elseif DEBUG
        return "debug"
    #else
        return "appStore"
    #endif
    }
}
