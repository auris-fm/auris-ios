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
    /// the step-5 claim — this drives that real failure path.
    private final class CancelledSocialLoginStub: SocialLogin {
        required init(viewController: UIViewController) {}
        func getToken() async throws { throw SocialLoginError.canceled }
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

    @MainActor
    func testACancelledProviderSignInThenASignInElsewhereLeavesSetupAlone() async throws {
        let coordinator = LoginCoordinator(
            setupDefaults: scratch,
            makeSocialLogin: { _, _ in CancelledSocialLoginStub(viewController: UIViewController()) }
        )
        // Held strongly: the coordinator only keeps a weak reference, like the real flow does.
        let navigationController = UINavigationController()
        coordinator.navigationController = navigationController

        let signInTask = await coordinator.startSignInFromSetup(.signIn(.apple))
        await signInTask?.value
        XCTAssertTrue(!coordinator.hasASignInInFlightFromSetup, "the cancelled sign-in gave up its claim on setup")

        coordinator.signingProcessCompleted()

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
