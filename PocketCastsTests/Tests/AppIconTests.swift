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
            XCTAssertEqual(primary["CFBundleIconName"] as? String, "AppIcon", key)
            let alternates = icons["CFBundleAlternateIcons"] as? [String: Any]
            XCTAssertTrue(alternates?.isEmpty ?? true, "\(key) still declares alternate icons")
        }
    }
}
