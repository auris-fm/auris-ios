import Foundation
import PocketCastsDataModel
import PocketCastsServer
import PocketCastsUtils
#if !os(watchOS)
import AuthenticationServices
#endif

class AuthenticationHelper {

    @discardableResult
    static func refreshLogin(scope: AuthenticationScope = .default) async throws -> String? {
        if let username = ServerSettings.syncingEmail(), let password = ServerSettings.syncingPassword(), !password.isEmpty {
            return try await validateLogin(username: username, password: password, scope: scope).token
        }
        else if let token = try? ServerSettings.refreshToken() {
            return try await validateLogin(identityToken: token, scope: scope).token
        }

        return nil
    }

    // MARK: Password

    static func validateLogin(username: String, password: String, scope: AuthenticationScope = .default) async throws -> AuthenticationResponse {
        let response = try await ApiServerHandler.shared.validateLogin(username: username, password: password, scope: scope.rawValue)
        await handleSuccessfulSignIn(response)

        return response
    }

    // MARK: Apple SSO

    static func validateLogin(identityToken: String, scope: AuthenticationScope = .default)  async throws -> AuthenticationResponse {
        guard let attempt = ServerSettings.beginAuthentication() else { throw APIError.UNKNOWN }
        defer { ServerSettings.finishAuthentication(attempt) }
        var response = try await ApiServerHandler.shared.validateLogin(identityToken: identityToken, scope: scope)
        guard ServerSettings.commitAuthentication(response, for: attempt) else { throw APIError.UNKNOWN }
        response.localAttempt = attempt
        await handleSuccessfulSignIn(response)

        return response
    }

    static func validateLogin(identityToken: String, provider: SocialAuthProvider)  async throws -> AuthenticationResponse {
        guard let attempt = ServerSettings.beginAuthentication() else { throw APIError.UNKNOWN }
        defer { ServerSettings.finishAuthentication(attempt) }
        var response = try await ApiServerHandler.shared.validateLogin(identityToken: identityToken, provider: provider)
        guard ServerSettings.commitAuthentication(response, for: attempt) else { throw APIError.UNKNOWN }
        response.localAttempt = attempt
        await handleSuccessfulSignIn(response)

        return response
    }

    // MARK: Auris account sign-in (`/api/v1/account/*`)

    /// Email code sign-in: the code was sent by `POST /api/v1/account/email-code`.
    static func signInWithAurisEmail(email: String, code: String, client: AccountApiClient = AccountApiClient()) async throws -> AuthenticationResponse {
        try await aurisSignIn({ try await client.signIn(email: email, code: code) })
    }

    /// Google sign-in: the `id_token` from GIDSignIn (Auris iOS client).
    static func signInWithAurisGoogle(idToken: String, client: AccountApiClient = AccountApiClient()) async throws -> AuthenticationResponse {
        try await aurisSignIn({ try await client.signInGoogle(idToken: idToken) })
    }

    /// Apple sign-in: identity token + authorization code (the server exchanges
    /// the code and stores the Apple refresh token for deletion revocation).
    static func signInWithAurisApple(identityToken: String, authorizationCode: String, client: AccountApiClient = AccountApiClient()) async throws -> AuthenticationResponse {
        try await aurisSignIn({ try await client.signInApple(identityToken: identityToken, authorizationCode: authorizationCode) })
    }

    private static func aurisSignIn(_ call: () async throws -> AccountSession) async throws -> AuthenticationResponse {
        guard let attempt = ServerSettings.beginAuthentication() else { throw APIError.UNKNOWN }
        defer { ServerSettings.finishAuthentication(attempt) }
        let session: AccountSession
        do {
            session = try await call()
        } catch let error as AccountAPIError {
            throw APIError(accountError: error)
        }
        var response = AuthenticationResponse(session: session)
        guard ServerSettings.commitAuthentication(response, for: attempt) else { throw APIError.UNKNOWN }
        response.localAttempt = attempt
        await handleSuccessfulSignIn(response)

        return response
    }

    /// Maps an account-route error onto the APIError surface the sign-in UI
    /// already renders (see `APIError.init(accountError:)`).
    static func apiError(from error: AccountAPIError) -> APIError {
        APIError(accountError: error)
    }

    // MARK: Common

    @MainActor
    private static func handleSuccessfulSignIn(_ response: AuthenticationResponse) {
        guard let attempt = response.localAttempt else { return }
        ServerSettings.withCommittedAuthentication(attempt) {
            // we've signed in, set all our existing podcasts to
            // be non synced if the user never logged in before
            if ServerSettings.lastSyncTime == nil {
                DataManager.shared.markAllPodcastsUnsynced()
            }

            SyncManager.syncReason = .login
            ServerSettings.clearLastSyncTime()

            NotificationCenter.postOnMainThread(notification: .userLoginDidChange)

            RefreshManager.shared.refreshPodcasts(forceEvenIfRefreshedRecently: true)
            Settings.promotionFinishedAcknowledged = true
            Settings.setLoginDetailsUpdated()
        }
    }

    // MARK: Code Login - For tv login using a QR Code

    @discardableResult
    static func deviceAuthorizeCode(scope: AuthenticationScope = .default) async throws -> DeviceAuthorizationResponse {
        let response = try await ApiServerHandler.shared.deviceAuthorizeRequest(scope: scope.rawValue)
        return response
    }

    @discardableResult
    static func deviceGetToken(deviceCode: String, scope: AuthenticationScope = .default) async throws -> AuthenticationResponse {
        guard let attempt = ServerSettings.beginAuthentication() else { throw APIError.UNKNOWN }
        defer { ServerSettings.finishAuthentication(attempt) }
        var response = try await ApiServerHandler.shared.deviceGetToken(deviceCode: deviceCode, scope: scope)
        guard ServerSettings.commitAuthentication(response, for: attempt) else { throw APIError.UNKNOWN }
        response.localAttempt = attempt
        await handleSuccessfulSignIn(response)

        return response
    }

    static func deviceWaitForApproval(deviceCode: String) async throws {
        var shouldContinue = true
        let sleepTime = 2
        while shouldContinue {
            try await Task.sleep(for: .seconds(sleepTime))
            do {
                let response = try await AuthenticationHelper.deviceGetToken(deviceCode: deviceCode)
                if response.token == nil { // DO we have a token?
                    throw APIError.UNKNOWN
                } else {
                    // We have a token so we can return
                    return
                }
            } catch let error as APIError {
                switch error {
                case .AUTHORIZATION_PENDING:
                    shouldContinue = true
                default:
                    throw error
                }
            }
        }
        // If we got to here it's because the max retries expired
        throw APIError.UNKNOWN
    }

    @discardableResult
    static func deviceApprove(userCode: String, approve: Bool) async throws -> DeviceApproveResult {
        let response = try await ApiServerHandler.shared.deviceApproveRequest(userCode: userCode, approve: approve)
        return response
    }
}
