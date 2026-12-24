import XCTest
@testable import PocketCastsUtils

class FeatureFlagTests: XCTestCase {
    var store: FeatureFlagOverrideStore!

    private var suiteName: String!

    override func setUp() {
        // A UNIQUE per-run suite: `UserDefaults(suiteName:)` plists persist in the test host's
        // container across runs, and the old name space (`Int.random(in: 0..<1000)`) collided —
        // an earlier run's `ff-override-*` entry in the same-numbered suite survived here and
        // failed the XCTAssertNil on a "fresh" store.
        suiteName = "FeatureFlagTests-\(UUID().uuidString)"
        store = FeatureFlagOverrideStore(store: UserDefaults(suiteName: suiteName)!)
    }

    override func tearDown() {
        // Remove the domain so even a unique suite never accumulates across runs.
        UserDefaults().removePersistentDomain(forName: suiteName)
        store = nil
        suiteName = nil
    }

    func testEnabledFeatureFlagValueIsOverridden() {
        let flag = MockFeatureFlag.enabledFeature

        XCTAssertNil(store.overriddenValue(for: flag))
        try? store.override(flag, withValue: false)

        let value = store.overriddenValue(for: flag)
        XCTAssertNotNil(value)
        XCTAssert(value == false)
    }

    func testDisabledFeatureFlagValueIsOverridden() {
        let flag = MockFeatureFlag.disabledFeature

        XCTAssertNil(store.overriddenValue(for: flag))
        try? store.override(flag, withValue: true)

        let value = store.overriddenValue(for: flag)
        XCTAssertNotNil(value)
        XCTAssert(value == true)
    }

    func testNonOverrideableFeatureFlagCannotBeOverridden() {
        let flag = MockFeatureFlag.nonOverrideableFeature

        try? store.override(flag, withValue: false)
        XCTAssertFalse(store.isOverridden(flag))
    }

    func testEnabledFeatureFlagValueIsNotOverriddenWhenResetToNormalState() {
        let flag = MockFeatureFlag.enabledFeature

        XCTAssertFalse(store.isOverridden(flag))

        try? store.override(flag, withValue: false)
        XCTAssertTrue(store.isOverridden(flag))

        try? store.override(flag, withValue: true)
        XCTAssertFalse(store.isOverridden(flag))
    }

    func testDisabledFeatureFlagValueIsNotOverriddenWhenResetToNormalState() {
        let flag = MockFeatureFlag.disabledFeature

        XCTAssertFalse(store.isOverridden(flag))

        try? store.override(flag, withValue: true)
        XCTAssertTrue(store.isOverridden(flag))

        try? store.override(flag, withValue: false)
        XCTAssertFalse(store.isOverridden(flag))
    }

    func testPlayback2026RemoteKeyMatchesAndroid() {
        XCTAssertEqual(FeatureFlag.playback2026.remoteKey, "playback_2026")
    }
}

enum MockFeatureFlag: OverrideableFlag {
    case enabledFeature
    case disabledFeature
    case nonOverrideableFeature

    var enabled: Bool {
        switch self {
        case .enabledFeature:
            return true
        case .disabledFeature:
            return false
        case .nonOverrideableFeature:
            return true
        }
    }

    var canOverride: Bool {
        return self != .nonOverrideableFeature
    }

    var description: String {
        switch self {
        case .enabledFeature:
            return "Enabled feature"
        case .disabledFeature:
            return "Disabled feature"
        case .nonOverrideableFeature:
            return "Non overrideable feature"
        }
    }
}

