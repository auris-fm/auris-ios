import Foundation
import PocketCastsServer

/// Configuration for the Auris cloud server the client talks to
/// (cloud assistant + fingerprint reference data).
///
/// The effective base URL is the gateway URL when cutover is active
/// ([GatewayURLProvider.isCutoverActive]). Resolution order: UserDefaults
/// `auris_cloud_base_url` override (if key present), then build-time
/// `AurisCloudBaseURL`. An empty effective URL disables cloud alignment — the
/// client degrades to the transcript-sync mapping and `client_position_ms`.
/// The kill switch `auris_gateway_direct_upstream` turns off `baseUrl` — i.e.
/// cloud alignment (assistant and fingerprint reference calls); `configuredOrigin`
/// (voice sharing) deliberately ignores it. Pocket Casts hosts are always direct.
final class CloudConfig {
    static let shared = CloudConfig()

    private let gateway: GatewayURLProvider

    init(defaults: UserDefaults = .standard, buildDefaultGatewayURL: String? = nil) {
        if let buildDefaultGatewayURL {
            gateway = GatewayURLProvider(defaults: defaults, buildDefaultGatewayURL: buildDefaultGatewayURL)
        } else {
            gateway = GatewayURLProvider(defaults: defaults)
        }
    }

    /// The CONFIGURED Auris origin, without trailing slash, independent of the assistant's cutover
    /// switch (`isCutoverActive` also honours the direct-upstream kill switch, which is a migration
    /// control, not a statement that no origin exists).
    ///
    /// Voice Sharing uses this: spec ruling requires the sharing origin to be selected
    /// independently of the assistant's flags, and inheriting `baseUrl` meant a configured deployment
    /// with cutover off made sharing look unconfigured.
    var configuredOrigin: String {
        gateway.configuredGatewayURL().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Gateway host without trailing slash when cutover is active; else empty.
    var baseUrl: String {
        guard gateway.isCutoverActive() else { return "" }
        return GatewayURLProvider.withoutTrailingSlash(gateway.configuredGatewayURL())
    }

    static let baseURLKey = GatewayURLProvider.baseURLKey
    static let directUpstreamKey = GatewayURLProvider.directUpstreamKey
}
