import Foundation
import PocketCastsUtils
#if os(iOS)
import UIKit
#elseif os(watchOS)
import WatchKit
#endif

class TokenHelper {

    static let shared = TokenHelper(urlConnection: URLConnection(handler: URLSession.shared))

    private static let renewalLock = NSLock()
    private let backgroundState: (() -> Bool)?
    private let urlConnection: URLConnection
    /// Injectable login-state check. Production reads the shared settings; tests inject a fixed
    /// answer so a request helper cannot be tipped into the acquire path by keychain or defaults
    /// state the test does not own (a persisted account uuid from the host or an earlier suite
    /// turns every renewal into an identity mismatch — a local-only failure with CI green).
    private let isLoggedIn: () -> Bool
    /// The Auris session refresh (`/api/v1/account/refresh`). Injectable for tests.
    private let accountRefresh: (String) async throws -> AuthenticationResponse
    /// The defaults domain the session's stored facts are read from: the terms
    /// fact the hold checks, the access-token expiry, and where a refresh
    /// commits its new session. Production reads the app's settings
    /// (`.standard`); a test passes its own suite so the terms fact never
    /// lands in the test host's defaults (a leftover `false` there holds every
    /// later suite's signed-in requests and cloud turns).
    private let defaults: UserDefaults

    init(urlConnection: URLConnection, backgroundState: (() -> Bool)? = nil, isLoggedIn: @escaping () -> Bool = { SyncManager.isUserLoggedIn() }, accountRefresh: @escaping (String) async throws -> AuthenticationResponse = { refreshToken in
        do {
            return AuthenticationResponse(session: try await AccountApiClient().refresh(refreshToken: refreshToken))
        } catch let error as AccountAPIError {
            throw APIError(accountError: error)
        }
    }, defaults: UserDefaults = .standard) {
        self.urlConnection = urlConnection
        self.backgroundState = backgroundState
        self.isLoggedIn = isLoggedIn
        self.accountRefresh = accountRefresh
        self.defaults = defaults
    }

    func callSecureUrl(request: URLRequest, completion: @escaping ((HTTPURLResponse?, Data?, Error?) -> Void)) {
        DispatchQueue.global().async { [weak self] in
            self?.performCallSecureUrl(request: request, retryOnUnauthorized: true, completion: completion)
        }
    }

    /// Makes an authentication URL request and returns the response and data asynchronously
    /// - Parameter request: The URLRequest to execute using URLConnection
    /// - Returns: A tuple containing the HTTPURLResponse and Data
    /// - Throws: Any error returned from the URLConnection
    func callSecureUrl(request: URLRequest) async throws -> (HTTPURLResponse?, Data?) {
        try await withCheckedThrowingContinuation { continuation in
            // Goes through the completion-handler overload so that `acquireToken()`, which blocks on
            // a semaphore, waits on a global queue thread rather than on a cooperative thread.
            callSecureUrl(request: request) { response, data, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                continuation.resume(returning: (response, data))
            }
        }
    }

    /// The session token belongs to Auris, so only the Auris API host may receive
    /// it: `syncingV2Token` holds the Auris access token since Pocket Casts
    /// sign-in was removed. An allowlist, not a list of forbidden hosts — a host
    /// nobody has thought about yet gets no credential. The allowed host is the
    /// fixed Auris upstream for this build (`api.auris.fm` in production,
    /// `api-staging.auris.fm` otherwise): never a value read from UserDefaults,
    /// so no runtime override can redirect a credential — except in DEBUG, where
    /// a local gateway override may point at the same origin family on purpose.
    /// Every other host (Pocket Casts and anything else) gets no token and never
    /// triggers a renewal.
    static func hostMayReceiveCredential(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased(), !host.isEmpty else { return false }
        let fixedUpstream = URL(string: ServerConstants.Urls.fixedAurisApiUpstream())?
            .host?.lowercased()
        var allowed: Set<String> = []
        if let fixedUpstream { allowed.insert(fixedUpstream) }
        #if DEBUG
        let override = GatewayURLProvider.shared.configuredGatewayURL().trimmingCharacters(in: .whitespacesAndNewlines)
        if !override.isEmpty, let overrideHost = URL(string: override)?.host?.lowercased() {
            allowed.insert(overrideHost)
        }
        #endif
        return allowed.contains(host)
    }

    /// The local error a held request comes back with, so its caller treats
    /// it like "not now" (the same path as offline) without any bytes leaving
    /// the device.
    nonisolated static var termsHoldError: Error {
        NSError(domain: NSURLErrorDomain, code: URLError.notConnectedToInternet.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "Terms not accepted: request held on the phone"])
    }

    private func performCallSecureUrl(request: URLRequest, retryOnUnauthorized: Bool = true, completion: @escaping ((HTTPURLResponse?, Data?, Error?) -> Void)) {
        var mutableRequest = request

        // The terms hold: while the account has not accepted the current
        // terms, a signed-in request is held on the phone — not sent at all,
        // answered locally like offline so no caller's 401/refresh/sign-out
        // path can react to it.
        if isLoggedIn(), !ServerSettings.accountTermsCurrent(defaults: defaults) {
            FileLog.shared.addMessage("TokenHelper: terms not current — request held on the phone: \(request.url?.path ?? "unknown")")
            completion(nil, nil, Self.termsHoldError)
            return
        }

        if let privateUserAgent = ServerConfig.shared.syncDelegate?.privateUserAgent() {
            mutableRequest.setValue(privateUserAgent, forHTTPHeaderField: ServerConstants.HttpHeaders.userAgent)
        }

        if !Self.hostMayReceiveCredential(request.url) {
            FileLog.shared.addMessage("TokenHelper: sending no credential to \(request.url?.host ?? "unknown"), which is not the Auris host")
            // The request itself still goes out and its answer is delivered: the
            // caller sees the upstream's real status (a Pocket Casts host that
            // needs a token answers 401, which callers handle as signed out).
            urlConnection.send(request: mutableRequest) { data, response, error in
                completion(response as? HTTPURLResponse, data, error)
            }
            return
        }

        if isLoggedIn() {
            let token: String
            if let storedToken = ServerSettings.syncingV2Token {
                token = storedToken
            } else if let newToken = acquireToken() {
                token = newToken
            } else {
                completion(nil, nil, nil)
                return
            }

            mutableRequest.setValue("Bearer \(token)", forHTTPHeaderField: ServerConstants.HttpHeaders.authorization)
        }

        urlConnection.send(request: mutableRequest) { [weak self] data, response, error in
            guard let httpResponse = response as? HTTPURLResponse else {
                completion(nil, nil, error)
                return
            }

            if httpResponse.statusCode == ServerConstants.HttpConstants.unauthorized {
                let loggedIn = self?.isLoggedIn() ?? false
                if loggedIn, retryOnUnauthorized {
                    ServerSettings.invalidateAccessToken(mutableRequest.value(forHTTPHeaderField: ServerConstants.HttpHeaders.authorization)?.replacingOccurrences(of: "Bearer ", with: ""))
                    FileLog.shared.addMessage("TokenHelper: Removed syncingV2TokenKey due to 401 unauthorized retrying url: \(request.url?.absoluteString ?? "unknown")")
                    // This closure runs on the session's serial delegate queue. The retry has no stored
                    // token, so it calls `acquireToken()`, which blocks until the token request's own
                    // completion handler has run on that same queue. Retrying here would deadlock the
                    // retry and every other request on the session, so hop off the queue first.
                    DispatchQueue.global().async {
                        self?.performCallSecureUrl(request: request, retryOnUnauthorized: false, completion: completion)
                    }
                } else {
                    completion(httpResponse, nil, error)
                }

                return
            }

            completion(httpResponse, data, error)
        }
    }

    /// The session bearer to put on an outgoing request, or nil while the
    /// terms hold applies (signed in, terms not current). This is the ONE
    /// place the bearer is handed out for a request: the `ApiBaseTask` paths
    /// (sync, up-next and the rest), background sync and the cloud credential
    /// path all read it here, so while the terms are not current every one of
    /// them behaves as signed out and nothing leaves the phone (accounts.md
    /// "Terms acceptance").
    func requestBearer() -> String? {
        guard bearerMayBeIssued() else { return nil }
        if let token = ServerSettings.syncingV2Token {
            return token
        }
        return acquireToken()
    }

    /// The stored session bearer — never acquires, never dials — or nil while
    /// held. For a caller that runs its OWN acquisition when the read is empty
    /// (the cloud token provider starts a background `acquire` on nil and must
    /// not be tipped into a synchronous refresh from a plain read).
    func storedBearer() -> String? {
        guard bearerMayBeIssued() else { return nil }
        return ServerSettings.syncingV2Token
    }

    /// While the terms are not current a signed-in session hands out no
    /// bearer at all (accounts.md "Terms acceptance").
    private func bearerMayBeIssued() -> Bool {
        !(isLoggedIn() && !ServerSettings.accountTermsCurrent(defaults: defaults))
    }

    /// `refreshIfExpired` treats a stored access token at or near its recorded
    /// expiry as missing, so the one serialized refresh path renews it
    /// (`freshAccessToken` — accept and delete while the terms hold means
    /// nothing else refreshes).
    func acquireToken(onlyIfMissingRefresh: Bool = false, refreshIfExpired: Bool = false) -> String? {
        // Query main before the renewal lock: a main-thread credential lookup may
        // need that lock while another renewal is failing. Never wait on main holding it.
        let wasBackgrounded = backgroundState?() ?? isApplicationBackgrounded()
        let observedToken = ServerSettings.syncingV2Token
        Self.renewalLock.lock()
        defer { Self.renewalLock.unlock() }
        if !onlyIfMissingRefresh, let current = ServerSettings.syncingV2Token, current != observedToken { return current }
        if refreshIfExpired, let current = ServerSettings.syncingV2Token, !current.isEmpty, !Self.accessTokenIsExpired(defaults: defaults) { return current }
        // An unattended acquire (the cloud token provider's background refresh,
        // `onlyIfMissingRefresh`) has nothing to refresh when no refresh token
        // is stored: return nothing rather than start an authentication attempt
        // whose TOKEN_DEAUTH would clean up and sign the session out.
        if onlyIfMissingRefresh, !refreshIfExpired {
            guard (try? ServerSettings.refreshToken()) != nil else { return nil }
            return ServerSettings.syncingV2Token
        }
        guard let attempt = ServerSettings.beginAuthentication(explicit: false) else { return nil }
        defer { ServerSettings.finishAuthentication(attempt) }
        let semaphore = DispatchSemaphore(value: 0)
        var refreshedToken: String? = nil
        var authentication: AuthenticationResponse?
        var error: Error? = nil

        asyncAcquireToken { result in
            switch result {
            case .success(let authenticationResponse):
                refreshedToken = authenticationResponse?.token
                authentication = authenticationResponse
            case .failure(let resultError):
                refreshedToken = nil
                error = resultError
            }
            semaphore.signal()
        }

        semaphore.wait()

        if let token = refreshedToken, !token.isEmpty {
            guard let authentication, ServerSettings.commitAuthentication(authentication, for: attempt, defaults: defaults) else { return nil }
        }
        else {
            if wasBackgrounded {
                FileLog.shared.addMessage("TokenHelper: Skipped logout in background due to error: \(String(describing: error))")
            } else {
                // if the user doesn't have an email and password or SSO token, they aren't going to be able to acquire a sync token
                switch error as? APIError {
                case APIError.TOKEN_DEAUTH?, APIError.PERMISSION_DENIED?, APIError.INCORRECT_PASSWORD?, APIError.EMAIL_NOT_FOUND?:
                    let cleanup = { ServerSettings.ifAuthenticationIsCurrent(attempt) { self.tokenCleanUp() } }
                    // Never wait on main while owning renewalLock. Revalidate when the queued
                    // effect runs so a newer login cannot be signed out by this old failure.
                    if Thread.isMainThread { cleanup() }
                    else { DispatchQueue.main.async(execute: cleanup) }
                default:
                    // Do nothing so the user is not disrupted in the case of non-auth errors
                    FileLog.shared.addMessage("TokenHelper: Unable to acquire token but avoided logout due to error: \(String(describing: error))")
                }
            }

            return nil
        }

        return refreshedToken
    }

    private func isApplicationBackgrounded() -> Bool {
        if Thread.isMainThread {
            #if os(iOS)
            return UIApplication.shared.applicationState == .background
            #elseif os(watchOS)
            return WKExtension.shared().applicationState == .background
            #endif
        }
        let semaphore = DispatchSemaphore(value: 0)
        var isBackgrounded = false

        DispatchQueue.main.async {
            #if os(iOS)
            isBackgrounded = UIApplication.shared.applicationState == .background
            #elseif os(watchOS)
            isBackgrounded = WKApplication.shared().applicationState == .background
            #endif

            semaphore.signal()
        }

        semaphore.wait()
        return isBackgrounded
    }

    func asyncAcquireToken(completion: @escaping (Result<AuthenticationResponse?, Error>) -> Void) {
        // Password sign-in is gone (accounts.md): the only credential is the
        // Auris session refresh token, exchanged through /api/v1/account/refresh.
        Task {
            do {
                let authenticationResponse = try await acquireIdentityToken()
                completion(.success(authenticationResponse))
            } catch {
                completion(.failure(error))
            }
        }
    }

    // MARK: - Auris session refresh

    /// `POST /api/v1/account/refresh` (accounts.md): the one session refresh —
    /// the same session serves sync, the cloud assistant and voice sharing.
    /// Rotation means the presented refresh token is consumed and a new one
    /// comes back; a 401 (replayed/revoked chain) answers TOKEN_DEAUTH, which
    /// the caller treats as sign-out, exactly like the old refresh grant.
    private func acquireIdentityToken() async throws -> AuthenticationResponse {
        guard let refreshToken = try ServerSettings.refreshToken(), !refreshToken.isEmpty else {
            FileLog.shared.addMessage("Unable to locate refresh token in Keychain")
            throw APIError.TOKEN_DEAUTH
        }
        return try await accountRefresh(refreshToken)
    }

    /// The access token for the routes a held person still needs — accepting
    /// the updated terms and deleting the account. While the terms are not
    /// current, held requests never reach the refresh path, so nothing would
    /// renew an expired token and "Agree" would 401 forever. This returns
    /// the stored token when it is still live, otherwise runs the ONE
    /// serialized refresh path (`acquireToken`, synchronous with its own
    /// semaphore) off the main thread — no lock is held across an `await` —
    /// and returns the token it committed.
    func freshAccessToken() async throws -> String {
        if let token = ServerSettings.syncingV2Token, !token.isEmpty, !Self.accessTokenIsExpired(defaults: defaults) {
            return token
        }
        let acquire: () -> String? = { [self] in acquireToken(refreshIfExpired: true) }
        let token = await Task.detached(priority: .userInitiated) { acquire() }.value
        guard let token, !token.isEmpty else {
            throw APIError.TOKEN_DEAUTH
        }
        return token
    }

    /// Every refreshed token is counted as expired this long before its
    /// recorded expiry, so an accept sent just before expiry does not arrive
    /// just after it.
    nonisolated static let accessTokenExpiryMargin: TimeInterval = 60

    /// Whether the stored access token is known to have expired. No stored
    /// expiry (a session committed before expiry was recorded) reads as
    /// expired: refreshing is the safe answer.
    nonisolated static func accessTokenIsExpired(now: Date = Date(), defaults: UserDefaults = .standard) -> Bool {
        guard let expiresAt = defaults.object(forKey: ServerConstants.UserDefaults.accessTokenExpiresAt) as? Double else {
            return true
        }
        return now.timeIntervalSince1970 + accessTokenExpiryMargin >= expiresAt
    }

    // MARK: Cleanup

    private func tokenCleanUp() {
        var logMessages = [String]()

        defer {
            FileLog.shared.addMessage("Acquire Token was called, however the user has \(logMessages.joined(separator: ", ")).")
        }

        if ServerSettings.syncingEmail() == nil {
            logMessages.append("no email address")
        }

        if ServerSettings.syncingPassword() == nil {
            logMessages.append("no password")
        }

        do {
            if try ServerSettings.refreshToken() == nil {
                logMessages.append("no SSO token")
            }
        } catch {
            if case let KeychainHelper.KeychainError.status(status) = error, status == errSecInteractionNotAllowed {
                logMessages.append("no SSO token")
                FileLog.shared.addMessage("Acquire Token was called, however the user has \(logMessages.joined(separator: ", ")).")
                return
            }
        }

        FileLog.shared.addMessage("Sync account is in a weird state, logging user out")
        SyncManager.signout()
    }
}
