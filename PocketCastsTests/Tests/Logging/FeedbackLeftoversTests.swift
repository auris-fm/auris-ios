import XCTest

/// The four leftovers from the debug-log-upload history check: nothing of the
/// removed upload path may remain, and the kids-profile sheet must not send its
/// text to the Pocket Casts API.
final class FeedbackLeftoversTests: XCTestCase {

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // .../Tests/Logging
            .deletingLastPathComponent() // .../Tests
            .deletingLastPathComponent() // PocketCastsTests
            .deletingLastPathComponent() // repo root
    }

    private func read(_ relativePath: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }

    /// The `FileLog.attach` receiver hook was added for the debug-log uploader;
    /// only tests used it, and the uploader is gone. The hook goes with it, and
    /// the tests that observed log lines through it read the log file instead.
    ///
    /// Red: `FileLog.swift` still declares `attach` and the receivers list.
    func test_fileLog_hasNoAttachHook() throws {
        let text = try read("Modules/Sources/PocketCastsUtils/Logging/FileLog.swift")
        XCTAssertNil(text.range(of: "func attach"),
                     "FileLog still exposes the attach() receiver hook")
        XCTAssertNil(text.range(of: "receivers"),
                     "FileLog still carries the receivers list for the hook")
    }

    /// The empty project group that used to hold the upload helpers is gone.
    ///
    /// Red: the pbxproj still defines the group and lists it as a child.
    func test_project_hasNoZendeskGroup() throws {
        let text = try read("podcasts.xcodeproj/project.pbxproj")
        XCTAssertNil(text.range(of: "/* Zendesk */"),
                     "project.pbxproj still carries the Zendesk group")
    }

    /// The watch-logs feature flag comment describes exporting the file, not
    /// sending it to a support desk.
    ///
    /// Red: the comment still names Zendesk.
    func test_featureFlagWatchLogsComment_noZendesk() throws {
        let text = try read("Modules/Sources/PocketCastsUtils/Feature Flags/FeatureFlag.swift")
        XCTAssertNil(text.range(of: "Zendesk"),
                     "FeatureFlag.swift still mentions Zendesk")
    }

    /// The kids-profile sheet is the one feedback path that still sent its text
    /// to the Pocket Casts API; feedback goes through Sentry now.
    ///
    /// Red: the view model still calls `sendFeedback`.
    func test_kidsProfileSheet_noServerFeedbackCall() throws {
        let text = try read("podcasts/Kids Profile/KidsProfileSheetViewModel.swift")
        XCTAssertNil(text.range(of: "ApiServerHandler"),
                     "KidsProfileSheetViewModel still reaches the server API")
        XCTAssertNil(text.range(of: "kidsProfileSubmitSuccess"),
                     "KidsProfileSheetViewModel still pretends the server accepted the text")
    }
}
