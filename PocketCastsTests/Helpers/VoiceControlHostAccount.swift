import Foundation
import PocketCastsServer
import PocketCastsUtils
import XCTest

/// The service reads the app's own account for its signed-out predicate, and it reads the
/// predicate LIVE at route time — a turn can arrive seconds after the build call. This host
/// is signed out (the simulator container holds only what a manual app launch left behind),
/// and the voice controls drive routing rather than sign-in, so an account is installed for
/// the WHOLE test and restored afterwards.
///
/// Install ONCE per test, in `setUp`. The helper registers its own teardown block, captures
/// whatever it overwrote in locals, and is idempotent: a second call in the same test does
/// nothing, so the original host state is what gets restored — never the account this
/// helper installed. A plain install around a single call ends before the turn's async hop
/// and leaves the route reading a signed-out host, so there is deliberately no
/// scope-guarded variant to call mid-test.
func installHostAccount(for testCase: XCTestCase) {
    guard !installed else { return }
    installed = true

    let previousEmail = ServerSettings.syncingEmail()
    let previousUserId = ServerSettings.userId
    // Another suite's credential clear can leave the "credential write in progress"
    // marker set in the host's standard defaults, which makes every account getter
    // read as unavailable — i.e. signed out — no matter what the keychain holds.
    // This helper exists to put the host in a signed-in state, so the marker must
    // be clear for the whole test; capture and restore it like the other state.
    let previousIncompleteWrite = UserDefaults.standard.bool(forKey: "AurisIncompleteCredentialWrite")
    UserDefaults.standard.set(false, forKey: "AurisIncompleteCredentialWrite")
    ServerSettings.setSyncingEmail(email: "voice-control-control@example.invalid")
    ServerSettings.userId = "voice-control-control"

    testCase.addTeardownBlock {
        ServerSettings.setSyncingEmail(email: previousEmail)
        ServerSettings.userId = previousUserId
        UserDefaults.standard.set(previousIncompleteWrite, forKey: "AurisIncompleteCredentialWrite")
        installed = false
    }
}

/// In-memory so a crashed or killed run cannot persist it: a persisted marker would
/// silently disable every later install on this simulator.
private var installed = false
