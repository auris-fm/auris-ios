import Foundation

#if STAGING
import PocketCastsUtils

/// The staging build's uploader, wired to the app's own logger (debug-log-upload.md).
///
/// Everything that decides *whether* it exists lives in the compile condition above: a store
/// release build has no sink, no route string and no code that could dial it.
enum DebugLogUpload {

    /// The route exists only on the staging deployment, so this is also the host the build talks to.
    static let routePath = "/api/v1/debug/logs"
    private static let host = "https://api-staging.auris.fm"

    private static let installIdKey = "debugLogUploadInstallId"

    /// A random id created on first launch and kept on the device — never the account id.
    static var installId: String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: installIdKey) { return existing }
        let created = UUID().uuidString.lowercased()
        defaults.set(created, forKey: installIdKey)
        return created
    }

    static var sink: DebugLogSink?

    /// Attaches the sink to `FileLog` and starts its timer. Called once, from launch.
    static func start() {
        guard sink == nil, let endpoint = URL(string: host + routePath) else { return }
        let sink = DebugLogSink(
            endpoint: endpoint,
            fields: {
                DebugLogSink.BatchFields(
                    installId: installId,
                    platform: "ios",
                    appVersion: Settings.appVersion(),
                    build: Settings.buildNumber(),
                    commit: Settings.sourceCommit()
                )
            },
            token: { await CloudTokenProviderRouter.fingerprintReferenceProvider().token() },
            // Redaction runs on the sender's queue, between the queue and the request.
            transform: { DebugLogRedactor.redact($0) }
        )
        self.sink = sink
        FileLog.shared.attach { level, tag, message in
            sink.record(level: level, tag: tag, message: message)
        }
        sink.start()
    }

    /// The app is going to the background: send what is queued now.
    static func flushForBackground() {
        sink?.flushForBackground()
    }
}
#endif
