@testable import podcasts
import XCTest

final class AppIconTests: XCTestCase {
    /// Auris has one icon. The alternate-icon system (19 Pocket Casts icons, the
    /// in-app picker and the widget icon-publish path) was removed, so the Info.plist
    /// must declare exactly the primary icon and no alternates. Red on any tree that
    /// still carries alternate icons.
    func testTheAppDeclaresOnlyThePrimaryIcon() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "Info", withExtension: "plist"))
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])

        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            let icons = try XCTUnwrap(info[key] as? [String: Any], key)
            let primary = try XCTUnwrap(icons["CFBundlePrimaryIcon"] as? [String: Any], key)
            // Each build variant pins its own icon name (staging: StagingAppIcon); the
            // assertion is that whatever the variant pins is the only icon declared.
            let expectedIcon = Bundle.main.object(forInfoDictionaryKey: "CFBundleIconName") as? String
                ?? primary["CFBundleIconName"] as? String
            XCTAssertEqual(primary["CFBundleIconName"] as? String, expectedIcon, key)
            let alternates = icons["CFBundleAlternateIcons"] as? [String: Any]
            XCTAssertTrue(alternates?.isEmpty ?? true, "\(key) still declares alternate icons")
        }
    }

    /// The app icon must be compiled from the asset catalog appiconset, not from an
    /// Icon Composer `.icon` file. `AppIcon.icon` used to sit ahead of the appiconset
    /// in actool's inputs and still carried the old Pocket Casts art, silently
    /// overriding the appiconset. Red on any tree that still has the `.icon` source
    /// or references it from the project.
    func testTheAppIconHasNoIconComposerSource() throws {
        let testDir = try XCTUnwrap((#filePath as NSString).deletingLastPathComponent) // .../PocketCastsTests/Tests
        let testsRoot = try XCTUnwrap((testDir as NSString).deletingLastPathComponent) // .../PocketCastsTests
        let repo = try XCTUnwrap((testsRoot as NSString).deletingLastPathComponent) // checkout root
        let iconSource = URL(fileURLWithPath: repo).appendingPathComponent("podcasts/Icons/AppIcon.icon")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: iconSource.path),
            "podcasts/Icons/AppIcon.icon still exists; it overrides the appiconset with stale art"
        )
        let project = try String(contentsOf: URL(fileURLWithPath: repo).appendingPathComponent("podcasts.xcodeproj/project.pbxproj"), encoding: .utf8)
        XCTAssertFalse(project.contains("AppIcon.icon"), "project still references AppIcon.icon")
    }
}
