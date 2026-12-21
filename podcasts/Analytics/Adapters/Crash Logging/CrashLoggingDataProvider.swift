import Foundation
import PocketCastsServer
import AutomatticRemoteLogging

class CrashLoggingDataProvider: AutomatticRemoteLogging.CrashLoggingDataProvider {
    /// The Sentry user's ID source, per feedback-and-error-triage.md: the
    /// **Auris ACCOUNT ID** — the session's `account.id` (accounts.md), the
    /// token `sub` — never the trust-on-first-use device identity
    /// (`CloudIdentity`, which also creates an ID as a side effect) and never
    /// the Pocket Casts sync ID (`ServerSettings.userId`).
    ///
    /// iOS main does not store an Auris account session yet, so the default
    /// answers nil and reports carry NO Sentry user. When the accounts work
    /// adds the session, wire its `account.id` here — the only acceptable
    /// value; there is no fallback.
    private let aurisAccountId: () -> String?

    init(aurisAccountId: @escaping () -> String? = { nil }) {
        self.aurisAccountId = aurisAccountId  // RED_PROOF: ignored below
    }

    /// The Sentry user ID, or nil when there is none. No email, no name.
    var sentryUserId: String? {
        aurisAccountId()
    }

    let sentryDSN = ApiCredentials.sentryDSN
    let userHasOptedOut = false
    let shouldEnableAutomaticSessionTracking = true
    var currentUser: AutomatticTracksModel.TracksUser? {
        // The Auris account ID, or nothing — there is deliberately no fallback
        // to the device identity or the Pocket Casts sync ID.
        guard let id = sentryUserId else { return nil }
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
