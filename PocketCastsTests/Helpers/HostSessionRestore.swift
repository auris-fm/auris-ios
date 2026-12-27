import XCTest
@testable import PocketCastsServer
import PocketCastsUtils

/// One stored host-session item as the snapshot found it: its value, confirmed
/// absent, or unreadable (a real keychain error, not `errSecItemNotFound`).
enum HostSessionItem: Equatable {
    case value(String)
    case absent
    case unreadable(String)

    var describedValue: String {
        switch self {
        case .value(let value): return "value \(value)"
        case .absent: return "absent"
        case .unreadable(let error): return "unreadable (\(error))"
        }
    }
}

/// The host app's signed-in session — the stored credential items and the
/// account id — captured so a test can put back exactly what it found.
struct HostSessionSnapshot: Equatable {
    let syncingEmail: HostSessionItem
    let syncingPassword: HostSessionItem
    let accessToken: HostSessionItem
    let refreshToken: HostSessionItem
    let appleAuthUserID: HostSessionItem
    let userId: String?

    private static let keychainKeys: [(key: String, value: KeyPath<HostSessionSnapshot, HostSessionItem>)] = [
        (ServerConstants.Values.syncingEmailKey, \.syncingEmail),
        (ServerConstants.Values.syncingPasswordKey, \.syncingPassword),
        (ServerConstants.Values.syncingV2TokenKey, \.accessToken),
        (ServerConstants.Values.refreshTokenKey, \.refreshToken),
        (ServerConstants.Values.appleAuthUserIDKey, \.appleAuthUserID),
    ]

    /// Captures the host's values straight from the stores that hold them (the
    /// keychain items raw, so an incomplete-write marker cannot hide one). A
    /// read error is recorded as `.unreadable`, never folded into "absent".
    static func capture() -> HostSessionSnapshot {
        func read(_ key: String) -> HostSessionItem {
            do {
                if let value = try KeychainHelper.string(for: key) {
                    return .value(value)
                }
                return .absent
            } catch {
                return .unreadable(String(describing: error))
            }
        }
        return HostSessionSnapshot(
            syncingEmail: read(ServerConstants.Values.syncingEmailKey),
            syncingPassword: read(ServerConstants.Values.syncingPasswordKey),
            accessToken: read(ServerConstants.Values.syncingV2TokenKey),
            refreshToken: read(ServerConstants.Values.refreshTokenKey),
            appleAuthUserID: read(ServerConstants.Values.appleAuthUserIDKey),
            userId: ServerSettings.userId)
    }

    /// Writes back exactly the captured values: keychain items with production's
    /// accessibility, and the account id set or removed. An item the capture
    /// could not read is left untouched and the failure is recorded; a failed
    /// save or remove is recorded too. Every failure is an issue raised from the
    /// teardown block that runs this restore — `restoreHostSessionAfterThisTest()`
    /// registers it — so a restore that did not put the host back can never pass
    /// silently, including for the items the guard does not watch (password,
    /// refresh token, Apple auth user id).
    func restore() {
        for (key, path) in Self.keychainKeys {
            switch self[keyPath: path] {
            case .value(let value):
                if !KeychainHelper.save(string: value, key: key, accessibility: kSecAttrAccessibleAfterFirstUnlock) {
                    XCTFail("host session restore could not save \(key) back: \(self[keyPath: path].describedValue)")
                }
            case .absent:
                if !KeychainHelper.removeKey(key) {
                    XCTFail("host session restore could not remove \(key)")
                }
            case .unreadable(let error):
                XCTFail("host session restore left \(key) untouched: the capture could not read it (\(error))")
            }
        }
        ServerSettings.userId = userId
    }
}

extension XCTestCase {
    /// Captures the host's signed-in session — syncing email, password, access
    /// and refresh token, Apple auth user id and account id (`ServerSettings.userId`)
    /// — and registers ONE teardown block that writes back exactly those values
    /// and records an issue if any read, save or remove failed. Call it at the
    /// top of `setUp`, before the class changes any of them — or at the top of
    /// a test method that changes them itself.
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
