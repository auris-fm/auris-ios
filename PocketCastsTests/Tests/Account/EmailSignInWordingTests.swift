import XCTest
import PocketCastsServer
@testable import podcasts

/// The email sign-in must not tell the user a code was sent for an address
/// that could never receive one, and the "code sent" copy must not assert
/// delivery for a well-formed address either — the server answers the same
/// whether or not an account exists (accounts.md), so the app cannot know.
final class EmailSignInWordingTests: XCTestCase {
    @MainActor
    func test_badEmailFormat_isRejectedOnDeviceBeforeAnyRequest() async throws {
        // A connector that records calls: a badly formatted address must not
        // reach the network at all.
        final class RecordingConnector: AccountAPIConnecting, @unchecked Sendable {
            var calls = 0
            func send(request: URLRequest) async throws -> (Data?, HTTPURLResponse) {
                calls += 1
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 202, httpVersion: nil, headerFields: nil)!)
            }
        }
        let connector = RecordingConnector()
        let client = AccountApiClient(baseURLProvider: { "https://unit.test/" }, connector: connector)
        let coordinator = LoginCoordinator()
        let model = AurisEmailSignInModel(coordinator: coordinator, client: client)
        model.email = "not-an-email"

        model.sendCode()
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(connector.calls, 0, "an invalid address was sent to the server")
        XCTAssertNotNil(model.errorMessage, "an invalid address should show an inline error")
        XCTAssertEqual(model.stage, .email, "the flow must not advance to the code step for an invalid address")
    }

    @MainActor
    func test_codeSentCopy_doesNotAssertDelivery() throws {
        let subtitle = L10n.aurisEmailCodeSubtitle("listener@example.com")
        XCTAssertFalse(subtitle.contains("We sent a 6-digit code to"),
                       "the copy still asserts a code was delivered: \(subtitle)")
    }
}
