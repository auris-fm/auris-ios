import Foundation

/// Sync cursors, per account.
///
/// `/api/v1/sync`'s cursor and Up Next's `server_modified` belong to one
/// account's data on the server (sync.md): a first sync with an account —
/// fresh install, a different account, or signing back in after deletion —
/// sends neither, and reusing another account's values would silently skip
/// records. The keys carry the signed-in user's id, so switching accounts
/// naturally lands on an absent value and the request omits the field.
public enum SyncAccountState {
    private static func key(_ base: String, defaults: UserDefaults) -> String? {
        guard let userId = ServerSettings.userId, !userId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return "\(base).\(userId)"
    }

    /// The `/api/v1/sync` cursor for the signed-in account; nil on a first sync.
    public static func syncCursor(defaults: UserDefaults = .standard) -> Int64? {
        guard let key = key("SyncServerModified", defaults: defaults),
              let stored = defaults.string(forKey: key), !stored.isEmpty,
              let value = Int64(stored) else { return nil }
        return value
    }

    public static func setSyncCursor(_ value: Int64, defaults: UserDefaults = .standard) {
        guard let key = key("SyncServerModified", defaults: defaults) else { return }
        defaults.set("\(value)", forKey: key)
    }

    /// Up Next's `server_modified` for the signed-in account; nil on a first sync.
    public static func upNextServerModified(defaults: UserDefaults = .standard) -> String? {
        guard let key = key("UpNextServerModified", defaults: defaults) else { return nil }
        let stored = defaults.string(forKey: key) ?? ""
        return stored.isEmpty ? nil : stored
    }

    public static func setUpNextServerModified(_ value: String, defaults: UserDefaults = .standard) {
        guard let key = key("UpNextServerModified", defaults: defaults) else { return }
        defaults.set(value, forKey: key)
    }
}
