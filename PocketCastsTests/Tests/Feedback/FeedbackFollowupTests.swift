import XCTest
@testable import podcasts

/// Follow-up from the feedback PR's review: the dissatisfaction tap must not
/// dismiss the survey view itself (the manager owns that dismissal, and a
/// second dismiss mid-animation can race the feedback form it presents), and
/// the winback support source is gone (nothing reaches it).
final class FeedbackFollowupTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func read(_ relative: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(relative), encoding: .utf8)
    }

    func test_dissatisfiedTap_leavesDismissalToTheManager() throws {
        let view = try read("podcasts/UserSatisfactionSurveyView.swift")
        let range = try XCTUnwrap(view.range(of: "handleResponse(.no)"))
        let tail = view[range.upperBound...].prefix(120)
        XCTAssertNil(tail.range(of: "dismiss()"),
                     "the .no action still calls dismiss(); the manager owns that dismissal")
        let yesRange = try XCTUnwrap(view.range(of: "handleResponse(.yes)"))
        let yesTail = view[yesRange.upperBound...].prefix(120)
        XCTAssertNil(yesTail.range(of: "dismiss()"),
                     "the .yes action still calls dismiss(); the manager owns that dismissal")
    }

    func test_winbackSupportSource_isGone() throws {
        let controller = try read("podcasts/OnlineSupportController.swift")
        XCTAssertNil(controller.range(of: "case winback"), "OnlineSupportController.Source still has winback")
        XCTAssertNil(controller.range(of: "winbackScreenShown"), "OnlineSupportController still tracks winback show")
        XCTAssertNil(controller.range(of: "winbackScreenDismissed"), "OnlineSupportController still tracks winback dismiss")

        let status = try read("podcasts/StatusPageView.swift")
        XCTAssertNil(status.range(of: "case .winback"), "StatusPageView still branches on winback")
        XCTAssertNil(status.range(of: "winbackScreenShown"), "StatusPageView still tracks winback show")
        XCTAssertNil(status.range(of: "winbackScreenDismissed"), "StatusPageView still tracks winback dismiss")
    }
}
