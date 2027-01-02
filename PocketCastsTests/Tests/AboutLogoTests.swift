@testable import podcasts
import CryptoKit
import XCTest

final class AboutLogoTests: XCTestCase {
    /// visual-identity.md "Logo": the static mark is one-colour and in UI it
    /// takes the text colour. The About screen used `aurislogo`, a fixed
    /// light-blue PNG — the wrong colour rule (the launch screen still
    /// legitimately uses that set on its dark background). Red on any tree
    /// whose About screen still references `aurislogo`, whose replacement
    /// imageset is missing, does not render as a template, or is tinted with
    /// the system colour instead of the theme's text token.
    func testTheAboutScreenShowsTheOneColourCanonicalMarkAsTemplate() throws {
        let testDir = try XCTUnwrap((#filePath as NSString).deletingLastPathComponent) // .../Tests
        let testsRoot = try XCTUnwrap((testDir as NSString).deletingLastPathComponent) // .../PocketCastsTests
        let repo = try XCTUnwrap((testsRoot as NSString).deletingLastPathComponent) // checkout root

        let aboutView = try String(contentsOf: URL(fileURLWithPath: repo).appendingPathComponent("podcasts/AboutView.swift"), encoding: .utf8)
        XCTAssertFalse(aboutView.contains("aurislogo"), "About screen still references the fixed-colour aurislogo imageset")
        XCTAssertTrue(aboutView.contains("auris-symbol"), "About screen does not use the auris-symbol imageset")

        // visual-identity.md "Logo": in UI the mark takes the text colour, so it is
        // tinted with the theme's primary text token (ThemeColor.primaryText01) — not
        // the system .primary, which follows the colour scheme rather than the theme.
        XCTAssertTrue(aboutView.contains("primaryText01"), "About mark is not tinted with the theme's primary text colour token")
        XCTAssertFalse(aboutView.contains(".foregroundStyle(.primary)"), "About mark uses the system .primary instead of the theme's text colour")

        let imagesetPath = URL(fileURLWithPath: repo).appendingPathComponent("podcasts/CommonImages.xcassets/auris-symbol.imageset")
        XCTAssertTrue(FileManager.default.fileExists(atPath: imagesetPath.appendingPathComponent("Contents.json").path), "auris-symbol.imageset is missing")
        let files = try FileManager.default.contentsOfDirectory(atPath: imagesetPath.path)
        let svgs = files.filter { $0.hasSuffix(".svg") }
        XCTAssertEqual(svgs.count, 1, "auris-symbol.imageset must carry exactly one vector source")
        let svgURL = imagesetPath.appendingPathComponent(try XCTUnwrap(svgs.first))
        let svg = try String(contentsOf: svgURL, encoding: .utf8)
        XCTAssertFalse(svg.contains("gradient"), "the static mark must not carry a gradient treatment")

        // The imageset file is byte-identical to the brand source, core's
        // docs/misc/brand/symbol-navy.svg (visual-identity.md "Logo"): implementations
        // reference the source assets, they never redraw the mark. A drift from the
        // brand source fails here.
        let svgData = try Data(contentsOf: svgURL)
        let digest = SHA256.hash(data: svgData).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, "201bc3c917db951991dab9bdc8eb850d91352a3f10adf6318769f0b5ef8e7ff0", "auris-symbol.svg is not core's docs/misc/brand/symbol-navy.svg")

        let contents = try String(contentsOf: imagesetPath.appendingPathComponent("Contents.json"), encoding: .utf8)
        XCTAssertTrue(contents.contains("preserves-vector-representation"), "auris-symbol.imageset must preserve its vector source")
        XCTAssertTrue(contents.contains("template"), "auris-symbol.imageset must render as a template so the label colour tints it")
    }
}
