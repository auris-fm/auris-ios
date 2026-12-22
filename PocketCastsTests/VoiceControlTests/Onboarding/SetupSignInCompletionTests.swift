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

    private final class CancelledSocialLoginStub: SocialLogin {
        private let reached: XCTestExpectation?

        required init(viewController: UIViewController) {
            reached = StubHook.reached
        }

        func getToken() async throws {
            reached?.fulfill()
            throw SocialLoginError.canceled
        }

        func login() async throws -> AuthenticationResponse { throw SocialLoginError.canceled }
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

    /// Blocking wait on purpose: spinning the main run loop is what lets the sign-in task — a
    /// main-actor job — run its failure path before the completion is driven.
    @MainActor
    func testACancelledProviderSignInThenASignInElsewhereLeavesSetupAlone() {
        let reached = expectation(description: "the sign-in task reached the stubbed provider")
        StubHook.reached = reached
        let coordinator = LoginCoordinator(
            setupDefaults: scratch,
            makeSocialLogin: { _, vc in CancelledSocialLoginStub(viewController: vc) }
        )
        // Held strongly: the coordinator only keeps a weak reference, like the real flow does.
        let navigationController = UINavigationController()
        coordinator.navigationController = navigationController

        coordinator.startSignInFromSetup(.signIn(.apple))
        wait(for: [reached], timeout: 2)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        coordinator.signingProcessCompleted()
        StubHook.reached = nil

        XCTAssertFalse(SetupFlowModel(defaults: scratch).isDone, "a later sign-in must not finish setup on the cancelled one's behalf")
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
}
