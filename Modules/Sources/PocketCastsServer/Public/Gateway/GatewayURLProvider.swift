import Foundation
import PocketCastsUtils

/// Holds the configured Auris gateway URL and the direct-upstream kill switch.
/// Read only by [CloudConfig] for the voice/fingerprint cloud client: the base
/// URL resolution order is the UserDefaults `auris_cloud_base_url` override,
/// then the build-time `AurisCloudBaseURL`; the kill switch
/// (`auris_gateway_direct_upstream`) turns the resolved base URL off. Pocket
/// Casts hosts, including [ServerConstants.Urls.api], are always direct.
public final class GatewayURLProvider {
    public static var shared = GatewayURLProvider()

    /// Runtime override / configured gateway URL (same key as `CloudConfig`).
    public static let baseURLKey = "auris_cloud_base_url"
    /// Local-first kill switch: force direct upstream without reinstalling.
    public static let directUpstreamKey = "auris_gateway_direct_upstream"

    private let defaults: UserDefaults
    private let buildDefaultGatewayURL: String

    public init(
        defaults: UserDefaults = .standard,
        buildDefaultGatewayURL: String = GatewayURLProvider.buildTimeDefault()
    ) {
        self.defaults = defaults
        self.buildDefaultGatewayURL = buildDefaultGatewayURL
    }

    /// Build-time default from Info.plist (`AurisCloudBaseURL`), else empty.
    public static func buildTimeDefault() -> String {
        (Bundle.main.object(forInfoDictionaryKey: "AurisCloudBaseURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// Gateway URL from UserDefaults override (if key present) or build default.
    public func configuredGatewayURL() -> String {
        if defaults.object(forKey: Self.baseURLKey) != nil {
            return defaults.string(forKey: Self.baseURLKey) ?? ""
        }
        return buildDefaultGatewayURL
    }

    public func isDirectUpstreamForced() -> Bool {
        defaults.bool(forKey: Self.directUpstreamKey)
    }

    public func isCutoverActive() -> Bool {
        !configuredGatewayURL().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isDirectUpstreamForced()
    }

    public static func withoutTrailingSlash(_ url: String) -> String {
        url.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
