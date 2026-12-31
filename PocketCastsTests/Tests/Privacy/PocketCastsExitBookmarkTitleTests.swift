import XCTest
import PocketCastsUtils
@testable import podcasts

/// Smart bookmark titles are on-device only now that the Pocket Casts cache-server
/// enrich fallback is gone (docs/plans/pocket-casts-exit.md). On a device without
/// the on-device model there is no enricher, so the suggestion has to be gated off
/// rather than left generating and failing on every bookmark. The manager's model
/// availability is injected here so these run on every machine.
final class PocketCastsExitBookmarkTitleTests: XCTestCase {
    /// Every failure the on-device-only path can produce names `on_device` (or `none` when no
    /// enricher exists) — never the removed `server` generator.
    func test_generateTitleOnlyReportsOnDeviceGenerators() async {
        let manager = BookmarkManager()
        do {
            let generation = try await manager.generateTitle(transcriptSnippet: "a passage from the transcript")
            XCTAssertEqual(generation.generator, "on_device")
        } catch let error as BookmarkManager.TitleGenerationError {
            XCTAssertEqual(error.generator, "on_device", "a failure can only come from the on-device model")
            XCTAssertTrue(["cancelled", "on_device_error", "on_device_unavailable"].contains(error.reason),
                          "unexpected failure reason: \(error.reason)")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    /// Without a usable enricher (no Apple Intelligence / below iOS 26) the title request has no
    /// generator at all, so it fails as unavailable and reports `none`.
    func test_generateTitleWithoutEnricherIsUnavailable() async {
        let manager = BookmarkManager(titleModelAvailable: { false })
        do {
            _ = try await manager.generateTitle(transcriptSnippet: "a passage from the transcript")
            XCTFail("title generation must not succeed without an on-device enricher")
        } catch let error as BookmarkManager.TitleGenerationError {
            XCTAssertEqual(error.reason, "on_device_unavailable")
            XCTAssertEqual(error.generator, "none")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func test_titleSuggestionGateRequiresTheOnDeviceModel() {
        let flagEnabled = FeatureFlag.smartBookmarks.enabled

        let unavailable = BookmarkManager(titleModelAvailable: { false })
        XCTAssertFalse(unavailable.isTitleSuggestionEnabled, "no model means no suggestion, whatever the flag says")

        let available = BookmarkManager(titleModelAvailable: { true })
        XCTAssertEqual(available.isTitleSuggestionEnabled, flagEnabled,
                       "the title suggestion gate must include model availability as well as the flag")
    }

    /// The static gate views check, with the real (non-injected) availability.
    func test_staticGateMatchesTheRealModelAvailability() {
        XCTAssertEqual(BookmarkManager.isTitleSuggestionEnabled,
                       FeatureFlag.smartBookmarks.enabled && BookmarkManager.systemTitleModelAvailable())
        XCTAssertEqual(BookmarkManager().isTitleSuggestionEnabled, BookmarkManager.isTitleSuggestionEnabled,
                       "a manager built with the default check agrees with the static gate")
    }
}
