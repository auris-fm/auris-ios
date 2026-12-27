import XCTest
@testable import PocketCastsServer
import PocketCastsUtils

/// The host app's signed-in session — the stored credential items and the
/// account id — captured so a test can put back exactly what it found.
struct HostSessionSnapshot: Equatable {
    let syncingEmail: String?
    let syncingPassword: String?
    let accessToken: String?
    let refreshToken: String?
    let appleAuthUserID: String?
    let userId: String?

    private static let keychainKeys: [(key: String, value: KeyPath<HostSessionSnapshot, String?>)] = [
        (ServerConstants.Values.syncingEmailKey, \.syncingEmail),
        (ServerConstants.Values.syncingPasswordKey, \.syncingPassword),
        (ServerConstants.Values.syncingV2TokenKey, \.accessToken),
        (ServerConstants.Values.refreshTokenKey, \.refreshToken),
        (ServerConstants.Values.appleAuthUserIDKey, \.appleAuthUserID),
    ]

    /// Captures the host's values straight from the stores that hold them (the
    /// keychain items raw, so an incomplete-write marker cannot hide one).
    static func capture() -> HostSessionSnapshot {
        HostSessionSnapshot(
            syncingEmail: try? KeychainHelper.string(for: ServerConstants.Values.syncingEmailKey),
            syncingPassword: try? KeychainHelper.string(for: ServerConstants.Values.syncingPasswordKey),
            accessToken: try? KeychainHelper.string(for: ServerConstants.Values.syncingV2TokenKey),
            refreshToken: try? KeychainHelper.string(for: ServerConstants.Values.refreshTokenKey),
            appleAuthUserID: try? KeychainHelper.string(for: ServerConstants.Values.appleAuthUserIDKey),
            userId: ServerSettings.userId)
    }

    /// Writes back exactly the captured values: keychain items with production's
    /// accessibility, and the account id set or removed.
    func restore() {
        for (key, path) in Self.keychainKeys {
            if let value = self[keyPath: path] {
                KeychainHelper.save(string: value, key: key, accessibility: kSecAttrAccessibleAfterFirstUnlock)
            } else {
                KeychainHelper.removeKey(key)
            }
        }
        ServerSettings.userId = userId
    }
}

extension XCTestCase {
    /// Captures the host's signed-in session (syncing email, password, access and
    /// refresh token, account id) and registers ONE teardown block that writes back
    /// exactly those values. Call it at the top of `setUp`, before the class changes
    /// any of them — or at the top of a test method that changes them itself.
    ///
    /// A teardown block runs before `tearDown()`; the network guard's end-of-test
    /// leftover check runs in its own block, registered first (in `testCaseWillStart`)
    /// and therefore run last, so it sees the host after this restore and never
    /// names a class that restores this way. A restore written in `tearDown()` is
    /// too late for that check.
    @discardableResult
    func restoreHostSessionAfterThisTest() -> HostSessionSnapshot {
        let snapshot = HostSessionSnapshot.capture()
        addTeardownBlock { snapshot.restore() }
        return snapshot
    }
}
