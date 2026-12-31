import XCTest
@testable import podcasts

/// The Pocket Casts exit (docs/plans/pocket-casts-exit.md): client code that still
/// talks to Pocket Casts services or surfaces Pocket Casts content has to be gone
/// from the app, not merely switched off by a flag. Each `test_` below is a scan
/// that fails while the corresponding client code still exists.
final class PocketCastsExitScanTests: XCTestCase {
    private static func repoRoot() throws -> String {
        let testFile = URL(fileURLWithPath: #filePath)
        // PocketCastsTests/Tests/Privacy/<file> → repo root
        return try XCTUnwrap(testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path, "could not locate the repo root from \(#filePath)")
    }

    private static func swiftSources(under relativePath: String) throws -> [String] {
        let root = try Self.repoRoot() + "/" + relativePath
        var files: [String] = []
        let enumerator = FileManager.default.enumerator(atPath: root)
        while let relative = enumerator?.nextObject() as? String {
            if relative.hasSuffix(".swift") { files.append(root + "/" + relative) }
        }
        return files
    }

    // MARK: - Status pings

    /// The connection-status screen checks Auris hosts only: the Pocket Casts
    /// refresh/api/static/cache checks and the podtrac sample host are removed,
    /// and the account-service check pings the Auris API health endpoint.
    func test_statusPageChecksAurisHostsOnly() {
        let bannedHostSuffixes = ["pocketcasts.com", "podtrac.com"]
        let checks = StatusPageViewModel().checks
        var offenders: [String] = []
        for check in checks {
            for url in check.urls {
                guard let host = URL(string: url)?.host else { continue }
                if bannedHostSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
                    offenders.append("\(check.title): \(url)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty, "status checks still hit Pocket Casts hosts: \(offenders.joined(separator: "; "))")

        let healthURLs = checks.flatMap(\.urls).filter { $0.hasSuffix("healthz") }
        XCTAssertFalse(healthURLs.isEmpty, "no Auris health check on the status screen")
        XCTAssertTrue(healthURLs.allSatisfy { URL(string: $0)?.host?.hasSuffix("auris.fm") ?? false },
                      "health check is not on an Auris host: \(healthURLs)")
    }

    // MARK: - What's New feed

    /// The What's New feed (catalog fetched from Pocket Casts' static host, plus the
    /// whole What's New UI) is removed from the client.
    func test_whatsNewClientCodeIsRemoved() throws {
        let root = try Self.repoRoot()
        var offenders: [String] = []
        for source in try Self.swiftSources(under: "podcasts") {
            guard !source.contains("PocketCastsExitScanTests") else { continue }
            let contents = try String(contentsOfFile: source, encoding: .utf8)
            // `deselectChapterWhatsNew` is a chapters-announcement paywall source, unrelated to the feed
            if contents.contains("WhatsNew") && !contents.contains("deselectChapterWhatsNew") {
                offenders.append(String(source.dropFirst(root.count + 1)))
            }
        }
        for source in try Self.swiftSources(under: "Modules/Sources") {
            guard !source.contains("Protobuffer") else { continue } // generated sync record keeps the server contract
            let contents = try String(contentsOfFile: source, encoding: .utf8)
            if contents.contains("WhatsNew") && !contents.contains("deselectChapterWhatsNew") {
                offenders.append(String(source.dropFirst(root.count + 1)))
            }
        }
        XCTAssertTrue(offenders.isEmpty, "What's New client code still exists in: \(offenders.joined(separator: "; "))")

        let whatsNewDir = try Self.repoRoot() + "/podcasts/Whats New"
        XCTAssertTrue(!FileManager.default.fileExists(atPath: whatsNewDir), "podcasts/Whats New still exists")
    }

    // MARK: - Pocket Casts promotions (Blaze)

    /// The Blaze promotion fetch (discover promotions.json on Pocket Casts' static
    /// host) is removed from the client.
    func test_blazePromotionClientCodeIsRemoved() throws {
        let root = try Self.repoRoot()
        var offenders: [String] = []
        for source in try Self.swiftSources(under: "podcasts") + Self.swiftSources(under: "Modules/Sources") {
            guard !source.contains("PocketCastsExitScanTests") else { continue }
            let contents = try String(contentsOfFile: source, encoding: .utf8)
            if contents.contains("Blaze") {
                offenders.append(String(source.dropFirst(root.count + 1)))
            }
        }
        XCTAssertTrue(offenders.isEmpty, "Blaze promotion client code still exists in: \(offenders.joined(separator: "; "))")
    }

    // MARK: - Bookmark title server fallback

    /// Bookmark titles are generated on device; the Pocket Casts cache-server
    /// fallback (`mobile/bookmark/enrich`) is removed.
    func test_bookmarkEnrichServerFallbackIsRemoved() throws {
        let root = try Self.repoRoot()
        var offenders: [String] = []
        for source in try Self.swiftSources(under: "podcasts") + Self.swiftSources(under: "Modules/Sources") {
            guard !source.contains("PocketCastsExitScanTests") else { continue }
            let contents = try String(contentsOfFile: source, encoding: .utf8)
            if contents.contains("enrichBookmark") || contents.contains("bookmark/enrich") {
                offenders.append(String(source.dropFirst(root.count + 1)))
            }
        }
        XCTAssertTrue(offenders.isEmpty, "bookmark enrich server fallback still exists in: \(offenders.joined(separator: "; "))")
    }

    // MARK: - Build dependencies

    /// Crash logging stays on Automattic's encrypted-logging stack (the privacy
    /// decision kept it), which ships inside the Automattic-Tracks-iOS package —
    /// so the package stays, and this pins the logging products it exists for:
    /// the `AutomatticEncryptedLogs` product stays linked to the app targets and
    /// the app still imports `AutomatticRemoteLogging` for `CrashLogging`.
    func test_crashLoggingPackageSurfaceIsUnchanged() throws {
        let packageSwift = try String(contentsOfFile: try Self.repoRoot() + "/Modules/Package.swift", encoding: .utf8)
        XCTAssertTrue(packageSwift.contains(".product(name: \"AutomatticEncryptedLogs\", package: \"Automattic-Tracks-iOS\")") || packageSwift.contains(".product(name: \"AutomatticTracks\", package: \"Automattic-Tracks-iOS\")"),
                      "the crash-logging product must stay linked: Modules/Package.swift no longer references it")
        let appSources = try Self.swiftSources(under: "podcasts") + Self.swiftSources(under: "Pocket Casts Watch App")
        let importing = try appSources.filter { source in
            let contents = try String(contentsOfFile: source, encoding: .utf8)
            return contents.contains("import AutomatticRemoteLogging")
        }
        XCTAssertFalse(importing.isEmpty, "crash-logging imports vanished from the app targets")
    }

    /// The App Store metadata download helper (Talk to Automattic-hosted services)
    /// is removed.
    func test_fastlaneMetadataDownloaderIsRemoved() throws {
        let path = try Self.repoRoot() + "/fastlane/download_metadata.swift"
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "fastlane/download_metadata.swift still exists")
    }

    /// When the app gets a real Firebase config, Firebase Analytics must not start
    /// collecting on its own: collection stays off until the app's own analytics
    /// opt-in turns it on (see docs/plans/pocket-casts-exit.md and the privacy
    /// policy). The Info.plist key pins that default.
    func test_firebaseAnalyticsCollectionIsOffByDefault() throws {
        let infoPlistURL = URL(fileURLWithPath: try Self.repoRoot() + "/podcasts/podcasts-Info.plist")
        let infoPlist = try XCTUnwrap(NSDictionary(contentsOf: infoPlistURL) as? [String: Any], "podcasts-Info.plist not readable")
        XCTAssertEqual(infoPlist["FIREBASE_ANALYTICS_COLLECTION_ENABLED"] as? Bool, false,
                       "FIREBASE_ANALYTICS_COLLECTION_ENABLED must be false so Firebase Analytics only collects after opt-in")
    }
}
