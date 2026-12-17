@testable import podcasts
import XCTest

/// The two variants, read from the built artifact rather than from the build script
/// (build-variants.md, Tests). The test host is whichever variant the tests were built for, so a
/// run of this suite is a run of that variant: the Debug configuration asserts the staging
/// variant's identity, and every assertion is red on a tree that leaves Debug as production.
final class BuildVariantTests: XCTestCase {

    private var info: [String: Any] {
        get throws {
            let url = try XCTUnwrap(Bundle.main.url(forResource: "Info", withExtension: "plist"))
            let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
            return try XCTUnwrap(plist as? [String: Any])
        }
    }

    private var isStagingHost: Bool {
        #if STAGING
        true
        #else
        false
        #endif
    }

    /// The packaged build reports its name and app ID from the table.
    func testTheBuiltVariantReportsItsNameAndAppID() throws {
        let info = try info
        if isStagingHost {
            XCTAssertEqual(info["CFBundleDisplayName"] as? String, "Auris Staging")
            XCTAssertEqual(info["CFBundleIdentifier"] as? String, "fm.auris.debug")
        } else {
            XCTAssertEqual(info["CFBundleDisplayName"] as? String, "Auris")
            XCTAssertEqual(info["CFBundleIdentifier"] as? String, "fm.auris")
        }
    }

    /// The staging icon is the Amber tile and production's is the store icon, so the two installs
    /// are told apart at a glance. Read from the compiled catalog's icon name, which is what the
    /// launcher draws.
    func testTheBuiltVariantCarriesItsOwnIcon() throws {
        let info = try info
        let icons = try XCTUnwrap(info["CFBundleIcons"] as? [String: Any])
        let primary = try XCTUnwrap(icons["CFBundlePrimaryIcon"] as? [String: Any])
        XCTAssertEqual(primary["CFBundleIconName"] as? String, isStagingHost ? "StagingAppIcon" : "AppIcon")
    }

    /// The app group and the App Clip's parent identifier are derived from the app ID, so the two
    /// variants keep separate data and both can install at once. The compiled entitlements are the
    /// only proof of what the build actually asked for.
    func testTheTwoVariantsKeepSeparateAppGroups() throws {
        let entitlements = try compiledEntitlements()
        let groups = try XCTUnwrap(entitlements["com.apple.security.application-groups"] as? [String])
        let bundleId = try XCTUnwrap((try info)["CFBundleIdentifier"] as? String)
        XCTAssertTrue(
            groups.contains("group.\(bundleId)"),
            "the app group must follow the app ID; got \(groups) for \(bundleId)"
        )
        XCTAssertFalse(
            groups.contains(bundleId == "fm.auris" ? "group.fm.auris.debug" : "group.fm.auris"),
            "the staging and production builds must not share an app group"
        )
    }

    /// The staging build points at the staging cloud; production points at production.
    func testTheBuiltVariantPointsAtItsOwnCloud() throws {
        let baseURL = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "AurisCloudBaseURL") as? String)
        if isStagingHost {
            XCTAssertTrue(baseURL.contains("api-staging.auris.fm"), baseURL)
        } else {
            XCTAssertFalse(baseURL.contains("api-staging"), "a production build must not talk to staging: \(baseURL)")
        }
    }

    /// The release check from debug-log-upload.md: a production build has no uploader in it at
    /// all, not a switched-off one. The route string survives symbol stripping, so its absence
    /// from the built binary is the property to test.
    func testTheProductionBinaryHasNoLogUploader() throws {
        #if STAGING
        // Red control: the staging build DOES carry it, so the check itself is not vacuous.
        let stagingBinary = try executableBytes()
        XCTAssertTrue(
            String(decoding: stagingBinary, as: UTF8.self).contains("/api/v1/debug/logs"),
            "the staging build must carry the route path; without it this check proves nothing"
        )
        #else
        let productionBinary = try executableBytes()
        XCTAssertFalse(
            String(decoding: productionBinary, as: UTF8.self).contains("/api/v1/debug/logs"),
            "a production build must not carry the log uploader's route"
        )
        #endif
    }

    // MARK: - Helpers

    /// The code the build produced. A Debug build keeps the app's Swift in a separate
    /// `*_debug.dylib`, so the checks read every Mach-O in the bundle rather than assuming which
    /// one holds a given string; a Release build keeps it all in the executable.
    private func executableBytes() throws -> Data {
        let bundleURL = Bundle.main.bundleURL
        let executableName = Bundle.main.infoDictionary?["CFBundleExecutable"] as? String ?? "podcasts"
        var candidates = [bundleURL.appendingPathComponent(executableName)]
        if let entries = try? FileManager.default.contentsOfDirectory(at: bundleURL, includingPropertiesForKeys: nil) {
            candidates += entries.filter { $0.pathExtension == "dylib" }
        }
        var combined = Data()
        for url in candidates {
            if let data = try? Data(contentsOf: url) { combined.append(data) }
        }
        return combined
    }

    /// The entitlements the test host was signed with. On the simulator they are embedded in the
    /// binary as an XML plist (`__TEXT,__entitlements`) or exported next to it.
    private func compiledEntitlements() throws -> [String: Any] {
        let data = try executableBytes()
        // The section is stored verbatim, so the plist markup is still in the binary.
        let text = String(decoding: data, as: UTF8.self)
        let start = try XCTUnwrap(text.range(of: "<?xml version=\"1.0\""))
        let end = try XCTUnwrap(text.range(of: "</plist>", range: start.lowerBound..<text.endIndex))
        let xml = String(text[start.lowerBound..<end.upperBound])
        let plist = try PropertyListSerialization.propertyList(from: Data(xml.utf8), format: nil)
        return try XCTUnwrap(plist as? [String: Any])
    }
}
