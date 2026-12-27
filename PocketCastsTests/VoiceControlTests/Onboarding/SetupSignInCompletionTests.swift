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
        restoreHostSessionAfterThisTest()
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
        static var shape: FailureShape?
        /// Set by the stub as `getToken` throws: the sheet-closed signal the cancel test waits on.
        static var tokenThrown = false
    }

    /// Where the sign-in goes wrong. `.sheet` is the Apple sheet failing without a token, so
    /// `getToken` throws and the loading alert was never shown; `.sheetCanceled` is the person
    /// backing out after the token arrived, with the loading alert on screen; `.login` is a
    /// server-side failure, same screen state.
    private enum FailureShape {
        case sheet
        case sheetCanceled
        case login
    }

    private final class FailingSocialLoginStub: SocialLogin {
        private struct ProviderError: Error {}

        private let shape: FailureShape
        private let reached: XCTestExpectation?

        required init(viewController: UIViewController) {
            shape = StubHook.shape ?? .sheet
            reached = StubHook.reached
        }

        /// Main-actor on purpose: the coordinator's sign-in task is main-actor too, so the throw
        /// and the catch that clears the claim run in one main-actor job. `tokenThrown`, set in the
        /// defer, then becomes visible to the main-actor spin only after that job — catch
        /// included — has finished, which is what makes the spin a real condition.
        @MainActor
        func getToken() async throws {
            reached?.fulfill()
            switch shape {
            case .sheet:
                // The sheet closed without a token: the provider itself failed.
                throw ProviderError()
            case .sheetCanceled:
                // The person closed the sheet — the common cancel. The signal goes up as the
                // error is already in flight, so the wait is on the throw having happened.
                defer { StubHook.tokenThrown = true }
                throw SocialLoginError.canceled
            case .login:
                return
            }
        }

        func login() async throws -> AuthenticationResponse {
            switch shape {
            case .sheet, .login:
                throw ProviderError()
            case .sheetCanceled:
                throw SocialLoginError.canceled
            }
        }
    }

    /// The failure report the catch shows once the loading alert is out of the way.
    private var errorAlertTitle: String { L10n.accountSsoFailed }

    /// Puts the nav on screen and marks it when the stub is reached. Returns (window, root) for
    /// the caller to hold — the coordinator only keeps the nav weakly.
    @MainActor
    @discardableResult
    private func present(_ navigationController: UINavigationController, reached: XCTestExpectation, shape: FailureShape) -> (UIWindow, UIViewController) {
        StubHook.reached = reached
        StubHook.shape = shape
        let window = UIWindow(frame: UIScreen.main.bounds)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.present(navigationController, animated: false)
        spin { navigationController.view.window != nil }
        return (window, root)
    }

    @MainActor
    private func spinForErrorAlert(on navigationController: UINavigationController) {
        spin { (navigationController.presentedViewController as? UIAlertController)?.title == errorAlertTitle }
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

    /// Puts the nav on screen and marks it when the stub is reached. Returns (window, root) —
    /// held by the caller, since the coordinator only keeps the nav weakly.
    @MainActor
    @discardableResult
    private func present(_ coordinator: LoginCoordinator, on navigationController: UINavigationController, reached: XCTestExpectation, shape: FailureShape) -> (UIWindow, UIViewController) {
        StubHook.reached = reached
        StubHook.shape = shape
        let window = UIWindow(frame: UIScreen.main.bounds)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.present(navigationController, animated: false)
        spin { navigationController.view.window != nil }
        return (window, root)
    }

    /// A provider failure — the sheet closed without a token — clears the step-5 claim, reports on
    /// screen, and a later sign-in elsewhere must not finish setup on its behalf.
    @MainActor
    func testAFailedProviderSignInThenASignInElsewhereLeavesSetupAlone() {
        let reached = expectation(description: "the sign-in task reached the stubbed provider")
        let coordinator = LoginCoordinator(
            setupDefaults: scratch,
            makeSocialLogin: { _, vc in FailingSocialLoginStub(viewController: vc) }
        )
        let navigationController = UINavigationController()
        coordinator.navigationController = navigationController
        present(navigationController, reached: reached, shape: .sheet)

        coordinator.startSignInFromSetup(.signIn(.apple))
        wait(for: [reached], timeout: 2)
        spinForErrorAlert(on: navigationController)
        StubHook.reached = nil

        coordinator.signingProcessCompleted()

        XCTAssertFalse(SetupFlowModel(defaults: scratch).isDone, "a later sign-in must not finish setup on the failed one's behalf")
    }

    /// The same failure after the loading alert is up: the loading alert goes first, then the
    /// report. The test waits for the report, not for the hop in between.
    @MainActor
    func testAFailedLoginAfterTheLoadingAlertShowsItsError() {
        let reached = expectation(description: "the sign-in task reached the stubbed provider")
        let coordinator = LoginCoordinator(
            setupDefaults: scratch,
            makeSocialLogin: { _, vc in FailingSocialLoginStub(viewController: vc) }
        )
        let navigationController = UINavigationController()
        coordinator.navigationController = navigationController
        present(navigationController, reached: reached, shape: .login)

        coordinator.startSignInFromSetup(.signIn(.apple))
        wait(for: [reached], timeout: 2)
        spinForErrorAlert(on: navigationController)
        StubHook.reached = nil

        coordinator.signingProcessCompleted()

        XCTAssertFalse(SetupFlowModel(defaults: scratch).isDone, "a later sign-in must not finish setup on the failed one's behalf")
    }

    /// The common cancel: the Apple sheet closes and `getToken` throws before any loading alert
    /// appears. Nothing may show, and a later sign-in elsewhere leaves setup untouched. The test
    /// waits on the stub signalling that `getToken` threw, then gives the run loop, bounded, to
    /// the catch that clears the claim before completing.
    @MainActor
    func testACancelledSheetThenASignInElsewhereLeavesSetupAlone() {
        let reached = expectation(description: "the sign-in task reached the stubbed provider")
        let coordinator = LoginCoordinator(
            setupDefaults: scratch,
            makeSocialLogin: { _, vc in FailingSocialLoginStub(viewController: vc) }
        )
        let navigationController = UINavigationController()
        coordinator.navigationController = navigationController
        present(navigationController, reached: reached, shape: .sheetCanceled)

        coordinator.startSignInFromSetup(.signIn(.apple))
        wait(for: [reached], timeout: 2)
        spin { StubHook.tokenThrown }

        coordinator.signingProcessCompleted()
        StubHook.reached = nil
        StubHook.tokenThrown = false

        XCTAssertFalse(SetupFlowModel(defaults: scratch).isDone, "a later sign-in must not finish setup on the cancelled one's behalf")
        XCTAssertNil(navigationController.presentedViewController, "a cancelled sheet shows nothing")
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

    /// Dismissing the whole onboarding sheet dismisses the nav controller, not the email screen
    /// on top of it. Drive the real step-5 email entry through the real UIKit lifecycle, then
    /// complete a sign-in elsewhere.
    @MainActor
    func testDismissingTheWholeSheetCancelsAStepFiveEmailSignIn() {
        let coordinator = LoginCoordinator(setupDefaults: scratch)
        let navigationController = UINavigationController()
        coordinator.navigationController = navigationController

        // The nav has to be a presented sheet for the dismissal to be real: give it a window.
        let window = UIWindow(frame: UIScreen.main.bounds)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.present(navigationController, animated: false)

        coordinator.startSignInFromSetup(.email)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        let emailScreen = navigationController.topViewController
        guard emailScreen != nil else {
            XCTFail("premise: the step-5 email entry pushed the email screen")
            return
        }
        XCTAssertTrue(emailScreen!.viewIfLoaded?.window != nil, "premise: the email screen is on screen before the dismissal")

        // The sheet goes away with the email screen on top of the nav.
        navigationController.dismiss(animated: false)
        // viewDidDisappear fires in the dismissal's animation-completion hop; wait for it to
        // land, then let the screen's onDisappear hop drain too.
        spin { navigationController.presentedViewController == nil }
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        coordinator.signingProcessCompleted()

        XCTAssertFalse(SetupFlowModel(defaults: scratch).isDone, "dismissing the sheet cancels the email screen's claim on setup")
    }
}
