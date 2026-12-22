@testable import PocketCastsServer
import XCTest
@testable import podcasts

/// The coordinator's completion is the real success path for a sign-in through setup's step 5:
/// these tests drive `signingProcessCompleted` and `handleAccountCreated` themselves, not the model
/// factory underneath.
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

    @MainActor
    func testACompletionAfterAStepFiveSignInFinishesSetup() {
        let coordinator = LoginCoordinator()
        coordinator.setupDefaults = scratch
        coordinator.signInStartedFromSetup = true

        coordinator.signingProcessCompleted()

        XCTAssertTrue(SetupFlowModel(defaults: scratch).isDone, "the sign-in that started on step 5 finishes setup")
        XCTAssertFalse(SetupFlowModel(defaults: scratch).hasStarted, "and the resume point is wiped")
    }

    @MainActor
    func testACompletionAfterASignInFromTheLoginScreenLeavesSetupAlone() {
        let coordinator = LoginCoordinator()
        coordinator.setupDefaults = scratch

        coordinator.signingProcessCompleted()

        XCTAssertFalse(SetupFlowModel(defaults: scratch).isDone, "a sign-in from anywhere else must not finish setup")
    }

    /// The Apple sheet comes back cancelled: `getToken` throws, and the coordinator's catch clears
    /// the step-5 flag — this drives that real failure path.
    private final class CancelledSocialLoginStub: SocialLogin {
        required init(viewController: UIViewController) {}
        func getToken() async throws { throw CancelledError() }
        func login() async throws -> AuthenticationResponse { throw CancelledError() }
    }

    private struct CancelledError: Error {}

    @MainActor
    func testACancelledSignInThenASignInElsewhereLeavesSetupAlone() {
        let coordinator = LoginCoordinator()
        coordinator.setupDefaults = scratch
        coordinator.makeSocialLogin = { _, _ in CancelledSocialLoginStub(viewController: UIViewController()) }
        let navigationController = UINavigationController()
        coordinator.navigationController = navigationController

        coordinator.signInStartedFromSetup = true
        coordinator.signIn(with: .apple)
        // signIn hands off to a Task; wait for the failure path to run.
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertFalse(coordinator.signInStartedFromSetup, "premise: the failure path cleared the step-5 flag")

        coordinator.signingProcessCompleted()

        XCTAssertFalse(SetupFlowModel(defaults: scratch).isDone, "a later sign-in must not finish setup on the cancelled one's behalf")
    }

    @MainActor
    func testAnAccountCreatedOnStepFiveFinishesSetup() {
        let coordinator = LoginCoordinator()
        coordinator.setupDefaults = scratch
        coordinator.signInStartedFromSetup = true

        coordinator.handleAccountCreated()

        XCTAssertTrue(SetupFlowModel(defaults: scratch).isDone, "an account created through step 5 is a finished setup")
    }

    @MainActor
    func testAnAccountCreatedFromTheLoginScreenLeavesSetupAlone() {
        let coordinator = LoginCoordinator()
        coordinator.setupDefaults = scratch

        coordinator.handleAccountCreated()

        XCTAssertFalse(SetupFlowModel(defaults: scratch).isDone)
    }
}
