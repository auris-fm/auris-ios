import Foundation

/// The Terms of Service the app presents (accounts.md "Terms acceptance").
/// Creating an account is agreeing to the dated version the app showed, so
/// every sign-in route carries `currentVersion`; a version the server no
/// longer considers current answers `409 terms_outdated`. The dated value
/// matches the server's committed current version — a terms change is one PR
/// on the server plus the matching line here.
public enum TermsOfService {
    /// The dated version the app shows and sends with sign-in and acceptance.
    public static let currentVersion = "2026-12-21"
    /// The dated Terms page for `currentVersion` — the link the notice
    /// opens (accounts.md: "links the dated version").
    public static let datedURL = URL(string: "\(ServerConstants.Urls.termsOfUse)/\(currentVersion)")!
}
