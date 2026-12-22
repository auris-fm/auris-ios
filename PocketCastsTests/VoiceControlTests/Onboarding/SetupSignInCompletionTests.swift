import XCTest
@testable import podcasts
@testable import PocketCastsServer

/// The coordinator's completion is the real success path for a sign-in through setup's step 5:
/// these tests drive `startSignInFromSetup`, `signingProcessCompleted` and `handleAccountCreated`
/// themselves, not the model factory underneath.
final class SetupSignInCompletionTests: XCTestCase {
    private var scratch: UserDefaults!

    override func setUp() {
        super.setUp()
        let name = "SetupSignInCompletionTests-\(UUID().uuidString)"
        scratch = UserDefaults(suiteName: name)
        scratch.removePersistentDomain(forName: name)
        ServerSettings.setSyncingEmail(email: "sign-in-test@example.com")
    }

    override func tearDown() {
        ServerSettings.setSyncingEmail(email: nil)
        super.tearDown()
    }

    /// The Apple sheet comes back cancelled: `getToken` throws, and the coordinator's catch clears
    /// the step-5 claim — this drives that real failure path. The expectation is fulfilled when
    /// the production task reaches the stub, so the test observes the real flow, not a clock.
    /// Hands the expectation to the stub, which the protocol's `init(viewController:)` signature
    /// cannot carry.
    private final class StubHook {
        static var reached: XCTestExpectation?
    }

    private final class FailedSocialLoginStub: SocialLogin {
        private let reached: XCTestExpectation?

        required init(viewController: UIViewController) {
            reached = StubHook.reached
        }

        private struct ProviderError: Error {}

        func getToken() async throws {
            reached?.fulfill()
            throw ProviderError()
        }

        func login() async throws -> AuthenticationResponse { throw ProviderError() }
    }

    @MainActor
    func testACompletionAfterAStepFiveSignInFinishesSetup() {
        let coordinator = LoginCoordinator(setupDefaults: scratch)
        coordinator.startSignInFromSetup(.signIn(.apple))

        coordinator.signingProcessCompleted()

        XCTAssertTrue(SetupFlowModel(defaults: scratch).isDone, "the sign-in that started on step 5 finishes setup")
        XCTAssertFalse(SetupFlowModel(defaults: scratch).hasStarted, "and the resume point is wiped")
    }

    @MainActor
    func testACompletionAfterASignInFromTheLoginScreenLeavesSetupAlone() {
        let coordinator = LoginCoordinator(setupDefaults: scratch)

        coordinator.signingProcessCompleted()

        XCTAssertFalse(SetupFlowModel(defaults: scratch).isDone, "a sign-in from anywhere else must not finish setup")
    }

    /// The failure path is waited on by what it visibly does: the catch clears the claim and then
    /// reports the failure on the screen. Only after that report is up is the completion driven.
    @MainActor
    func testAFailedProviderSignInThenASignInElsewhereLeavesSetupAlone() {
        let reached = expectation(description: "the sign-in task reached the stubbed provider")
        StubHook.reached = reached
        let coordinator = LoginCoordinator(
            setupDefaults: scratch,
            makeSocialLogin: { _, vc in FailedSocialLoginStub(viewController: vc) }
        )
        // Held strongly: the coordinator only keeps a weak reference, like the real flow does.
        let navigationController = UINavigationController()
        coordinator.navigationController = navigationController

        // The error report presents on the nav, so the nav must be live on screen.
        let window = UIWindow(frame: UIScreen.main.bounds)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.present(navigationController, animated: false)
        spin { navigationController.view.window != nil }

        coordinator.startSignInFromSetup(.signIn(.apple))
        wait(for: [reached], timeout: 2)
        spin { navigationController.presentedViewController != nil }

        coordinator.signingProcessCompleted()
        StubHook.reached = nil

        XCTAssertFalse(SetupFlowModel(defaults: scratch).isDone, "a later sign-in must not finish setup on the failed one's behalf")
    }

    /// Runs the run loop until the predicate holds, failing the test at the timeout rather than
    /// after a fixed sleep that passes on a fast machine and flakes on a loaded CI agent.
    @MainActor
    private func spin(until predicate: () -> Bool, timeout: TimeInterval = 2, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !predicate() {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(predicate(), "the awaited condition never held", file: file, line: line)
    }

    @MainActor
    func testBackingOutOfTheEmailScreenThenASignInElsewhereLeavesSetupAlone() {
        let coordinator = LoginCoordinator(setupDefaults: scratch)

        coordinator.startSignInFromSetup(.email)
        coordinator.emailFlowCancelled()

        coordinator.signingProcessCompleted()

        XCTAssertFalse(SetupFlowModel(defaults: scratch).isDone, "backing out of the email screen cancels its claim on setup")
    }

    @MainActor
    func testAnEmailSignInFromStepFiveFinishesSetup() {
        let coordinator = LoginCoordinator(setupDefaults: scratch)
        coordinator.startSignInFromSetup(.email)

        coordinator.handleAccountCreated()

        XCTAssertTrue(SetupFlowModel(defaults: scratch).isDone, "an account created through step 5 is a finished setup")
    }

    @MainActor
    func testAnAccountCreatedFromTheLoginScreenLeavesSetupAlone() {
        let coordinator = LoginCoordinator(setupDefaults: scratch)

        coordinator.handleAccountCreated()

        XCTAssertFalse(SetupFlowModel(defaults: scratch).isDone)
    }

    /// Dismissing the whole onboarding sheet dismisses the nav controller, not the email screen on
    /// top of it, so the screen's own `isBeingDismissed` stays false — the check covers the nav
    /// too. Drive it through the real UIKit lifecycle, then complete a sign-in elsewhere.
    @MainActor
    func testDismissingTheWholeSheetCancelsAStepFiveEmailSignIn() {
        let coordinator = LoginCoordinator(setupDefaults: scratch)
        let emailScreen = NewEmailViewController()
        emailScreen.delegate = coordinator
        let navigationController = UINavigationController(rootViewController: emailScreen)
        coordinator.navigationController = navigationController

        // The nav has to be a presented sheet for the dismissal to be real: give it a window.
        let window = UIWindow(frame: UIScreen.main.bounds)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.present(navigationController, animated: false)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(emailScreen.viewIfLoaded?.window != nil, "premise: the email screen is on screen before the dismissal")

        coordinator.startSignInFromSetup(.email)
        // The sheet goes away with the email screen on top of the nav.
        navigationController.dismiss(animated: false)
        // viewDidDisappear fires in the dismissal's animation-completion hop; wait for it to land.
        spin { navigationController.presentedViewController == nil }

        coordinator.signingProcessCompleted()

        XCTAssertFalse(SetupFlowModel(defaults: scratch).isDone, "dismissing the sheet cancels the email screen's claim on setup")
    }
}
