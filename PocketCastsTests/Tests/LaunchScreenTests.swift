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
        // The mark is cut out of the icon: not just the corner, every EDGE MIDPOINT and
        // the corner must be fully transparent. A rounded or inset opaque tile passes a
        // corner-only check, so all five points are sampled. Red on `a06151a011`, whose
        // PNGs were the whole opaque icon square.
        for png in pngs {
            let image = try XCTUnwrap(UIImage(contentsOfFile: imagesetPath.appendingPathComponent(png).path), png)
            guard let cg = image.cgImage else { return XCTFail("\(png) has no cgImage") }
            let w = cg.width, h = cg.height
            let samples: [(String, CGRect)] = [
                ("corner", CGRect(x: 0, y: 0, width: 1, height: 1)),
                ("left edge midpoint", CGRect(x: 0, y: h / 2, width: 1, height: 1)),
                ("right edge midpoint", CGRect(x: w - 1, y: h / 2, width: 1, height: 1)),
                ("top edge midpoint", CGRect(x: w / 2, y: 0, width: 1, height: 1)),
                ("bottom edge midpoint", CGRect(x: w / 2, y: h - 1, width: 1, height: 1)),
            ]
            let pixel = UnsafeMutablePointer<UInt8>.allocate(capacity: 4)
            defer { pixel.deallocate() }
            for (what, rect) in samples {
                let crop = try XCTUnwrap(cg.cropping(to: rect), "\(png) \(what) crop failed")
                let ctx = try XCTUnwrap(CGContext(data: pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                ctx.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
                ctx.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                XCTAssertEqual(pixel[3], 0, "\(png) is opaque at its \(what): the icon square came along instead of the cut-out mark")
            }
        }

        // Full opacity, stated positively: the logo view carries the aurislogo image and
        // NO alpha attribute at all — a dimmed variant (0.1, 0.4, anything) fails.
        let logoViewPattern = try NSRegularExpression(pattern: "<imageView[^>]*>", options: [])
        let views = try XCTUnwrap(logoViewPattern.matches(in: xib, range: NSRange(xib.startIndex..., in: xib))
            .compactMap { Range($0.range, in: xib).map { String(xib[$0]) } },
            "launch screen xib has no imageView")
        let logoViews = views.filter { $0.contains("image=\"aurislogo\"") }
        XCTAssertGreaterThanOrEqual(logoViews.count, 1, "launch screen xib never references the aurislogo image")
        for view in logoViews {
            XCTAssertNil(view.range(of: "alpha="), "launch screen logo is drawn dimmed: \(view)")
        }
    }
}
