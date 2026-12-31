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
        let root = try XCTUnwrap(testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path, "could not locate the repo root from \(#filePath)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/podcasts.xcodeproj"),
                      "resolved repo root \(root) has no podcasts.xcodeproj — the scan would pass vacuously")
        return root
    }

    private static func swiftSources(under relativePath: String) throws -> [String] {
        let root = try Self.repoRoot() + "/" + relativePath
        XCTAssertTrue(FileManager.default.fileExists(atPath: root), "scan root \(relativePath) does not exist")
        var files: [String] = []
        let enumerator = FileManager.default.enumerator(atPath: root)
        while let relative = enumerator?.nextObject() as? String {
            if relative.hasSuffix(".swift") { files.append(root + "/" + relative) }
        }
        XCTAssertFalse(files.isEmpty, "no Swift sources under \(relativePath) — the scan would pass vacuously")
        return files
    }

    /// Files in the app and module sources whose contents match any of `tokens` (case-insensitive),
    /// skipping the generated protobuf files and this test file.
    private static func offenders(matching tokens: [String],
                                  under roots: [String] = ["podcasts", "Modules/Sources"],
                                  exempting exemptPaths: [String] = []) throws -> [String] {
        let root = try Self.repoRoot()
        var found: [String] = []
        var sources: [String] = []
        for r in roots { sources += try Self.swiftSources(under: r) }
        for source in sources {
            guard !source.contains("PocketCastsExitScanTests"), !source.contains("Protobuffer") else { continue }
            let relativePath = String(source.dropFirst(root.count + 1))
            if exemptPaths.contains(relativePath) { continue }
            let contents = try String(contentsOfFile: source, encoding: .utf8)
            let lowered = contents.lowercased()
            if tokens.contains(where: { lowered.contains($0.lowercased()) }) {
                found.append(relativePath)
            }
        }
        return found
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
        // `SyncTask+ServerChanges.swift` keeps an empty `case .whatsNew:` for the server's sync-record
        // contract (the generated protobuf enum has the case); the scan ignores only that file's case.
        let contractExemption = "Modules/Sources/PocketCastsServer/Public/Sync/SyncTask+ServerChanges.swift"
        let offenders = try Self.offenders(matching: ["whatsnew", "whats new"], exempting: [contractExemption])
        XCTAssertTrue(offenders.isEmpty, "What's New client code still exists in: \(offenders.joined(separator: "; "))")

        let whatsNewDir = try Self.repoRoot() + "/podcasts/Whats New"
        XCTAssertTrue(!FileManager.default.fileExists(atPath: whatsNewDir), "podcasts/Whats New still exists")
    }

    // MARK: - Pocket Casts promotions (Blaze)

    /// The Blaze promotion fetch (discover promotions.json on Pocket Casts' static
    /// host) is removed from the client, along with the banner-ad views and the
    /// Plus "no banner ads" marketing row.
    func test_blazePromotionClientCodeIsRemoved() throws {
        let offenders = try Self.offenders(matching: ["bannerad", "banner ads", "bannerAds"])
        XCTAssertTrue(offenders.isEmpty, "Blaze promotion / banner ad client code still exists in: \(offenders.joined(separator: "; "))")
    }

    // MARK: - Bookmark title server fallback

    /// Bookmark titles are generated on device; the Pocket Casts cache-server
    /// fallback (`mobile/bookmark/enrich`) is removed.
    func test_bookmarkEnrichServerFallbackIsRemoved() throws {
        let offenders = try Self.offenders(matching: ["enrichBookmark", "bookmark/enrich"])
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
    /// collecting on its own: collection is pinned off in every target's Info.plist
    /// and only the app's own analytics opt-in turns it on, at launch and when the
    /// user opts in or out in Settings.
    func test_firebaseAnalyticsCollectionFollowsAppOptOut() throws {
        let root = try Self.repoRoot()
        for plist in ["podcasts/podcasts-Info.plist",
                      "Pocket Casts App Clip/Info.plist",
                      "Pocket Casts TV App/Pocket-Casts-TV-App-Info.plist"] {
            let infoPlist = try XCTUnwrap(NSDictionary(contentsOf: URL(fileURLWithPath: root + "/" + plist)) as? [String: Any], "\(plist) not readable")
            XCTAssertEqual(infoPlist["FIREBASE_ANALYTICS_COLLECTION_ENABLED"] as? Bool, false,
                           "\(plist) must set FIREBASE_ANALYTICS_COLLECTION_ENABLED=false so Firebase Analytics only collects after opt-in")
        }

        var applied: [Bool] = []
        FirebaseAnalyticsCollection.apply(optedOut: true, isConfigured: { true }) { applied.append($0) }
        FirebaseAnalyticsCollection.apply(optedOut: false, isConfigured: { true }) { applied.append($0) }
        XCTAssertEqual(applied, [false, true], "Firebase Analytics collection must follow the app's analytics opt-out state")

        // Stub-plist launches never configure Firebase, so the switch must not be touched there.
        var touched = false
        FirebaseAnalyticsCollection.apply(optedOut: false, isConfigured: { false }) { _ in touched = true }
        XCTAssertFalse(touched, "no Firebase call when Firebase was never configured")

        // The app wires it at launch and in both opt-in and opt-out paths
        let appDelegate = try String(contentsOfFile: root + "/podcasts/AppDelegate.swift", encoding: .utf8)
        XCTAssertTrue(appDelegate.contains("FirebaseAnalyticsCollection.apply(optedOut:") && appDelegate.contains("Settings.analyticsOptOut()"),
                      "AppDelegate must apply the saved opt-out state to Firebase Analytics after configuring Firebase")
        let optOut = try String(contentsOfFile: root + "/podcasts/Analytics/Analytics+OptOut.swift", encoding: .utf8)
        XCTAssertTrue(optOut.contains("FirebaseAnalyticsCollection.apply(optedOut: true)"))
        XCTAssertTrue(optOut.contains("FirebaseAnalyticsCollection.apply(optedOut: false)"))
    }
}
