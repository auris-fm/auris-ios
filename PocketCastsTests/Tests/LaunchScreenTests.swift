@testable import podcasts
import CryptoKit
import XCTest

final class LaunchScreenTests: XCTestCase {
    /// The first thing a new user sees must be Auris. The launch screen used to
    /// reference the `splashlogo` imageset, which still carries the Pocket Casts
    /// rings drawn at 10% alpha — a black-and-white Pocket Casts ghost on launch.
    /// Red on any tree whose launch screen still references `splashlogo`, dims it,
    /// or whose replacement imageset is missing or still holds the old glyph.
    func testTheLaunchScreenShowsTheAurisMarkAtFullOpacity() throws {
        let testDir = try XCTUnwrap((#filePath as NSString).deletingLastPathComponent) // .../Tests
        let testsRoot = try XCTUnwrap((testDir as NSString).deletingLastPathComponent) // .../PocketCastsTests
        let repo = try XCTUnwrap((testsRoot as NSString).deletingLastPathComponent) // checkout root

        let xib = try String(contentsOf: URL(fileURLWithPath: repo).appendingPathComponent("podcasts/Launch Screen.xib"), encoding: .utf8)
        XCTAssertFalse(xib.contains("splashlogo"), "launch screen still references the Pocket Casts splashlogo imageset")

        let imagesetPath = URL(fileURLWithPath: repo).appendingPathComponent("podcasts/CommonImages.xcassets/aurislogo.imageset")
        XCTAssertTrue(FileManager.default.fileExists(atPath: imagesetPath.appendingPathComponent("Contents.json").path), "aurislogo.imageset is missing")

        // The old Pocket Casts glyph, by content hash — the replacement must be
        // different art, not the same PNG under a new name.
        let staleHashes: Set<String> = [
            "0ed2c63dfbe7c8e3971e3ef1f1b5d7c7", // launchscreenlogo@2x
            "c97424c968aa0923e12723e79d3ff730", // launchscreenlogo@3x
        ]
        let files = try FileManager.default.contentsOfDirectory(atPath: imagesetPath.path)
        let pngs = files.filter { $0.hasSuffix(".png") }
        XCTAssertFalse(pngs.isEmpty, "aurislogo.imageset has no PNGs")
        for png in pngs {
            let data = try Data(contentsOf: imagesetPath.appendingPathComponent(png))
            let digest = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
            XCTAssertFalse(staleHashes.contains(digest), "\(png) still carries the Pocket Casts glyph")
        }

        // Transparent corners: the art is the dark icon's MARK, cut out — not the whole
        // opaque icon square, which would show as a cream tile on the charcoal launch
        // background. The first PNG pixel must carry no alpha at all. Red on
        // `a06151a011`, whose PNGs were the opaque icon square.
        for png in pngs {
            let image = try XCTUnwrap(UIImage(contentsOfFile: imagesetPath.appendingPathComponent(png).path), png)
            guard let cg = image.cgImage else { return XCTFail("\(png) has no cgImage") }
            let corner = try XCTUnwrap(cg.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1)), "\(png) corner crop failed")
            let pixel = UnsafeMutablePointer<UInt8>.allocate(capacity: 4)
            defer { pixel.deallocate() }
            let ctx = try XCTUnwrap(CGContext(data: pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
            ctx.draw(corner, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            XCTAssertEqual(pixel[3], 0, "\(png) is opaque at its corner: the whole icon square came along instead of the cut-out mark")
        }

        // Full opacity: the mark must not be washed out to near-invisible gray.
        XCTAssertFalse(xib.contains("alpha=\"0.1"), "launch screen logo is drawn dimmed")
    }
}
