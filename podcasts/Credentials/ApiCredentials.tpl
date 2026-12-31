/// API Credentials. Generated on %{timestamp}
///
struct ApiCredentials {

    /// Sharing Server Secret
    ///
    static let sharingServerSecret = "%{sharing_server_secret}"

    /// Sentry Secret
    ///
    static let sentryDSN = "%{sentry_dsn}"

    /// Google Sign In
    ///
    static let googleSignInSecret = "%{google_sign_in_secret}"
    static let googleSignInServerClientId = "%{google_sign_in_server_client_id}"

    /// Instagram App ID
    ///
    static let instagramAppID = "%{instagram_app_id}"
}
