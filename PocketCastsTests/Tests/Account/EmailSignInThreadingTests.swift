import XCTest
import Combine
import PocketCastsServer
@testable import podcasts

/// The email sign-in flow presents and dismisses UIKit (the sync-progress
/// alert) and then runs its completion — which mutates the sign-in sheet's
/// published state — all from the coordinator's sign-in task. `LoginCoordinator`
/// is @MainActor, so its task inherits the main actor and every step of the
/// flow, including the completion, runs there: a background resumption
/// presenting the alert crashed iOS 17 with
/// `NSInternalInconsistencyException: Call must be made on main thread`.
final class EmailSignInThreadingTests: XCTestCase {
    /// Answers like the server rejecting a bad code (401 + error body), after a
    /// short hop, so the flow exercises the async resumption path without any
    /// real network.
    private struct RejectedCodeConnector: AccountAPIConnecting {
        func send(request: URLRequest) async throws -> (Data?, HTTPURLResponse) {
            try? await Task.sleep(nanoseconds: 50_000_000)
            let body = try JSONSerialization.data(withJSONObject: ["error": "invalid_code"])
            return (body, HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        }
    }

    @MainActor
    func test_signInFlow_runsItsCompletionOnTheMainThread() throws {
        let client = AccountApiClient(baseURLProvider: { "https://unit.test/" }, connector: RejectedCodeConnector())
        let coordinator = LoginCoordinator(accountClient: client)
        // The flow presents onto this controller; UIKit only completes a
        // present when the presenting hierarchy is in a window, so give it one.
        let window = UIWindow(frame: UIScreen.main.bounds)
        let nav = UINavigationController()
        window.rootViewController = nav
        window.makeKeyAndVisible()
        coordinator.navigationController = nav

        var completionOnMain: Bool = false
        let completed = expectation(description: "sign-in completion ran")
        coordinator.signInWithEmail(email: "listener@example.com", code: "000000") { _ in
            completionOnMain = Thread.isMainThread
            DispatchQueue.main.async { completed.fulfill() }
        }
        wait(for: [completed], timeout: 5)

        XCTAssertTrue(completionOnMain, "sign-in completion ran off the main thread")
    }

    @MainActor
    func test_signInFlow_runsItsStateMutationsOnTheMainThread() throws {
        let client = AccountApiClient(baseURLProvider: { "https://unit.test/" }, connector: RejectedCodeConnector())
        let coordinator = LoginCoordinator(accountClient: client)
        let window = UIWindow(frame: UIScreen.main.bounds)
        let nav = UINavigationController()
        window.rootViewController = nav
        window.makeKeyAndVisible()
        coordinator.navigationController = nav
        let model = AurisEmailSignInModel(coordinator: coordinator, client: client)
        model.stage = .code
        model.code = "000000"

        var offMainMutations: [String] = []
        var subscriptions = Set<AnyCancellable>()
        model.$isBusy.sink { _ in
            if !Thread.isMainThread { offMainMutations.append("isBusy") }
        }.store(in: &subscriptions)
        model.$errorMessage.sink { _ in
            if !Thread.isMainThread { offMainMutations.append("errorMessage") }
        }.store(in: &subscriptions)

        let failed = expectation(description: "sign-in surfaced its error")
        model.$errorMessage.sink { error in
            if error != nil {
                DispatchQueue.main.async { failed.fulfill() }
            }
        }.store(in: &subscriptions)

        model.signIn()
        wait(for: [failed], timeout: 5)

        XCTAssertEqual(offMainMutations, [], "sign-in mutated \(offMainMutations) off the main thread")
    }
}
