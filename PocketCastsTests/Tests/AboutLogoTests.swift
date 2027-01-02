@testable import podcasts
import CryptoKit
import XCTest

final class AboutLogoTests: XCTestCase {
    /// visual-identity.md "Logo": the static mark is one-colour, canonical
    /// `symbol-navy.svg` geometry, and in UI it takes the text (label) colour.
    /// The About screen used `aurislogo`, a fixed light-blue PNG — wrong mark,
    /// wrong colour rule (the launch screen still legitimately uses that set on
    /// its dark background). Red on any tree whose About screen still references
    /// `aurislogo`, whose replacement imageset is missing, is not the canonical
    /// geometry, or does not render as a template.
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
        XCTAssertTrue(aboutView.contains("foregroundColor(ThemeColor.primaryText01(for: theme.activeTheme).color)"), "About mark is not tinted with the theme's primary text colour")
        XCTAssertFalse(aboutView.contains(".foregroundStyle(.primary)"), "About mark uses the system .primary instead of the theme's text colour")

        let imagesetPath = URL(fileURLWithPath: repo).appendingPathComponent("podcasts/CommonImages.xcassets/auris-symbol.imageset")
        XCTAssertTrue(FileManager.default.fileExists(atPath: imagesetPath.appendingPathComponent("Contents.json").path), "auris-symbol.imageset is missing")
        let files = try FileManager.default.contentsOfDirectory(atPath: imagesetPath.path)
        let svgs = files.filter { $0.hasSuffix(".svg") }
        XCTAssertEqual(svgs.count, 1, "auris-symbol.imageset must carry exactly one vector source")
        let svg = try String(contentsOf: imagesetPath.appendingPathComponent(try XCTUnwrap(svgs.first)), encoding: .utf8)

        // Canonical geometry from docs/misc/brand/symbol-navy.svg (core repo):
        // implementations reference these paths, they never redraw the mark.
        let canonicalPaths: Set<String> = [
            "M18 82 C28 72 36 54 46 31 C51 20 57 14 64 14 C72 14 78 22 83 33 C91 51 98 68 110 82 C99 79 91 74 84 66 C76 56 72 45 66 33 C65 31 64 30 63 30 C61 30 59 33 57 37 C50 54 43 69 31 78 C27 81 22 83 18 82 Z",
            "M31 78 C42 74 52 65 62 54 C67 49 72 48 77 51 C85 56 94 69 110 82 C96 80 85 76 76 70 C70 66 66 63 62 62 C58 61 54 64 50 68 C45 73 39 77 31 78 Z",
        ]
        for path in canonicalPaths {
            XCTAssertTrue(svg.contains(path), "auris-symbol.svg is not the canonical symbol-navy geometry (missing path \(path.prefix(24))…)")
        }
        XCTAssertFalse(svg.contains("gradient"), "the static mark must not carry a gradient treatment")

        let contents = try String(contentsOf: imagesetPath.appendingPathComponent("Contents.json"), encoding: .utf8)
        XCTAssertTrue(contents.contains("preserves-vector-representation"), "auris-symbol.imageset must preserve its vector source")
        XCTAssertTrue(contents.contains("template"), "auris-symbol.imageset must render as a template so the label colour tints it")
    }
}
