import XCTest
@testable import podcasts

/// The feedback report's log attachment (feedback-and-error-triage.md, "What the apps send"):
/// redacted, every line cut to 2 KiB, the newest 256 KiB, named with platform, version, build
/// and the UTC time to the minute — nothing else.
final class FeedbackLogAttachmentTests: XCTestCase {
    // MARK: Redaction

    func testTheAttachmentIsRedactedOfBearerTokensJwtShapedStringsAndEmails() {
        let log = """
        2026-12-29 06:30:00.000 [auth] Authorization: Bearer abc.def-123+xyz== for someone@example.com
        2026-12-29 06:30:01.000 [token] access=eyJhbGciOi.eyJzdWIi.sig tail
        """
        let contents = FeedbackLogAttachment.contents(from: log)

        XCTAssertFalse(contents.contains("abc.def-123"))
        XCTAssertFalse(contents.contains("someone@example.com"))
        XCTAssertFalse(contents.contains("eyJhbGciOi.eyJzdWIi.sig"))
        XCTAssertTrue(contents.contains("Bearer <redacted>"))
        XCTAssertTrue(contents.contains("<redacted-email>"))
        XCTAssertTrue(contents.contains("<redacted-jwt>"))
    }

    // MARK: Line cut

    func testALineOverTwoKiBIsCutToTwoKiBOnACharacterBoundary() {
        let long = String(repeating: "é", count: 3000) // 2 bytes each in UTF-8
        let cut = FeedbackLogAttachment.cutLine(long)

        XCTAssertLessThanOrEqual(cut.utf8.count, FeedbackLogAttachment.maxLineBytes)
        XCTAssertLessThanOrEqual(FeedbackLogAttachment.maxLineBytes - cut.utf8.count, 1, "the cut lands on the last whole character that fits")
        XCTAssertTrue(long.hasPrefix(cut))
        // 2048 bytes / 2 bytes per "é" = 1024 characters.
        XCTAssertEqual(cut.count, 1024)
    }

    func testALineAtOrUnderTwoKiBIsLeftAlone() {
        let line = String(repeating: "x", count: FeedbackLogAttachment.maxLineBytes)
        XCTAssertEqual(FeedbackLogAttachment.cutLine(line), line)
    }

    func testEveryLineOfTheAttachmentIsCut() {
        let log = [
            "short line",
            "long " + String(repeating: "y", count: 5000),
            "another short line"
        ].joined(separator: "\n")

        let lines = FeedbackLogAttachment.contents(from: log).split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0], "short line")
        XCTAssertEqual(lines[2], "another short line")
        XCTAssertLessThanOrEqual(lines[1].utf8.count, FeedbackLogAttachment.maxLineBytes)
        XCTAssertTrue(lines[1].hasPrefix("long yyy"))
    }

    // MARK: Newest 256 KiB

    func testTheAttachmentIsTheNewest256KiBStartingAtALineBoundary() {
        // ~600 KiB of numbered lines, each under the line limit.
        let lines = (0..<6000).map { "line \($0) " + String(repeating: "z", count: 80) }
        let log = lines.joined(separator: "\n")
        XCTAssertGreaterThan(log.utf8.count, FeedbackLogAttachment.maxAttachmentBytes * 2)

        let contents = FeedbackLogAttachment.contents(from: log)
        XCTAssertLessThanOrEqual(contents.utf8.count, FeedbackLogAttachment.maxAttachmentBytes)
        XCTAssertGreaterThan(contents.utf8.count, FeedbackLogAttachment.maxAttachmentBytes - 200, "it keeps as much of the newest part as fits")
        XCTAssertTrue(contents.hasSuffix("line 5999 " + String(repeating: "z", count: 80)), "the newest line is kept")
        let firstLine = contents.split(separator: "\n").first.map(String.init) ?? ""
        XCTAssertTrue(firstLine.hasPrefix("line ") && firstLine.hasSuffix(String(repeating: "z", count: 80)),
                      "the first kept line is a whole line, never a fragment: \(firstLine.prefix(30))")
        // Every kept line is one of the log's lines, in order, and the numbering is contiguous.
        let numbers = contents.split(separator: "\n").compactMap { Int($0.split(separator: " ")[1]) }
        XCTAssertEqual(numbers.last, 5999)
        XCTAssertEqual(numbers, Array(numbers.first!...5999), "contiguous lines ending at the newest")
    }

    func testALogUnderTheLimitIsKeptWhole() {
        let log = "first\nsecond\nthird"
        XCTAssertEqual(FeedbackLogAttachment.contents(from: log), log)
    }

    // MARK: File name

    func testTheFileNameIsPlatformVersionBuildAndUtcTimeToTheMinute() {
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 29
        components.hour = 6
        components.minute = 30
        components.second = 45
        components.timeZone = TimeZone(identifier: "UTC")
        let now = Calendar(identifier: .gregorian).date(from: components)!

        let name = FeedbackLogAttachment.fileName(version: "1.2.3", build: "456", now: now)

        XCTAssertEqual(name, "ios-1.2.3-456-20261229T0630Z.log", "seconds are left out: the name is to the minute, in UTC")
    }

    func testTheFileNameCarriesNoIdentifierOfTheUserOrDevice() {
        let name = FeedbackLogAttachment.fileName(version: "1.2.3", build: "456", now: Date())

        XCTAssertTrue(name.hasPrefix("ios-1.2.3-456-"))
        XCTAssertTrue(name.hasSuffix("Z.log"))
        let parts = name.dropLast(4).split(separator: "-")
        XCTAssertEqual(parts.count, 4, "only platform, version, build and time: \(name)")
    }
}
