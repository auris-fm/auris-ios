import XCTest
import PocketCastsUtils
@testable import podcasts

/// Smart bookmark titles are on-device only now that the Pocket Casts cache-server
/// enrich fallback is gone (docs/plans/pocket-casts-exit.md). On a device without
/// the on-device model there is no enricher, so the suggestion has to be gated off
/// rather than left generating and failing on every bookmark.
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
    func test_generateTitleWithoutEnricherIsUnavailable() async throws {
        // On a simulator or a device without the on-device model this mirrors the unavailable path.
        #if os(iOS)
        if #available(iOS 26.0, *), BookmarkFoundationModelEnricher.isAvailable {
            throw XCTSkip("on-device model available here — covered by the on-device path test")
        }
        let manager = BookmarkManager()
        do {
            _ = try await manager.generateTitle(transcriptSnippet: "a passage from the transcript")
            XCTFail("title generation must not succeed without an on-device enricher")
        } catch let error as BookmarkManager.TitleGenerationError {
            XCTAssertEqual(error.reason, "on_device_unavailable")
            XCTAssertEqual(error.generator, "none")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        #endif
    }

    func test_titleSuggestionGateRequiresTheOnDeviceModel() {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            XCTAssertEqual(BookmarkManager.isTitleSuggestionEnabled,
                           FeatureFlag.smartBookmarks.enabled && BookmarkFoundationModelEnricher.isAvailable,
                           "the title suggestion gate must include model availability")
        } else {
            XCTAssertFalse(BookmarkManager.isTitleSuggestionEnabled, "no on-device model below iOS 26")
        }
        #endif
    }
}
