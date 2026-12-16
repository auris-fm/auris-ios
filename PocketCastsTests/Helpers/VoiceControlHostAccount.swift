import Foundation
import PocketCastsServer
import PocketCastsUtils

/// The service reads the app's own account for its signed-out predicate, and it reads the
/// predicate LIVE at route time — a turn can arrive seconds after the build call. This host
/// is signed out (the simulator container holds only what a manual app launch left behind),
/// and these controls drive routing rather than sign-in, so an account is installed for the
/// WHOLE test (not just the build) and removed afterwards.
///
/// Install once per TEST (`setUp`), not around a single call: the sink's closures capture no
/// reference to this helper, so a scope that ends before the turn's async hop leaves the
/// route reading a signed-out host.
func installHostAccount() {
    previousEmail = ServerSettings.syncingEmail()
    previousUserId = ServerSettings.userId
    // Another suite's credential clear can leave the "credential write in progress"
    // marker set in the host's standard defaults, which makes every account getter
    // read as unavailable — i.e. signed out — no matter what the keychain holds.
    // This helper exists to put the host in a signed-in state, so the marker must
    // be clear for the whole test; capture and restore it like the other state.
    previousIncompleteWrite = UserDefaults.standard.bool(forKey: "AurisIncompleteCredentialWrite")
    UserDefaults.standard.set(false, forKey: "AurisIncompleteCredentialWrite")
    ServerSettings.setSyncingEmail(email: "voice-control-control@example.invalid")
    ServerSettings.userId = "voice-control-control"
}

func removeHostAccount() {
    ServerSettings.setSyncingEmail(email: previousEmail)
    ServerSettings.userId = previousUserId
    UserDefaults.standard.set(previousIncompleteWrite, forKey: "AurisIncompleteCredentialWrite")
    previousEmail = nil
    previousUserId = nil
    previousIncompleteWrite = false
}

private var previousEmail: String?
private var previousUserId: String?
private var previousIncompleteWrite = false

/// Convenience for expression-position wraps that DO cover the whole turn.
func withHostAccount<T>(_ body: () -> T) -> T {
    installHostAccount()
    defer { removeHostAccount() }
    return body()
}
