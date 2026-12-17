import Foundation

#if STAGING
import PocketCastsUtils

/// The staging build's uploader, wired to the app's own logger (debug-log-upload.md).
///
/// Everything that decides *whether* it exists lives in the compile condition above: a store
/// release build has no sink, no route string and no code that could dial it.
enum DebugLogUpload {

    /// The route exists only on the staging deployment; the host is the build's own cloud base
    /// URL (`AurisCloudBaseURL` from Info.plist), which the Debug configuration points at staging.
    static let routePath = "/api/v1/debug/logs"
    private static var host: String? {
        let url = (Bundle.main.object(forInfoDictionaryKey: "AurisCloudBaseURL") as? String) ?? ""
        return url.isEmpty ? nil : url
    }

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
        guard sink == nil, let host, let endpoint = URL(string: host + routePath) else { return }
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
            token: { forceRefresh in
                let provider = CloudTokenProviderRouter.debugLogProvider()
                if forceRefresh {
                    // The cached token was just refused (401); the provider must mint a new one.
                    await provider.handleUnauthorized()
                }
                return await provider.token()
            },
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
    static func flushForBackground(completion: (() -> Void)? = nil) {
        guard let sink else {
            Task { @MainActor in completion?() }
            return
        }
        sink.flushForBackground(completion: completion)
    }

    /// Tags the log lines produced while a voice turn is live with that turn's `request_id`.
    /// Called at the turn's admission, and with nil at each of its settles.
    static func setActiveRequestId(_ requestId: String?) {
        sink?.setCurrentRequestId(requestId)
    }

    static func clearActiveRequestId(if requestId: String?) {
        guard let requestId else { return }
        sink?.clearCurrentRequestId(if: requestId)
    }
}
#endif
