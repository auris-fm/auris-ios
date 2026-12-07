import AutomatticEncryptedLogs
import Foundation
import PocketCastsUtils
import SwiftUI

struct EventLoggingDataProvider: EventLoggingDataSource {
    let loggingEncryptionKey = ApiCredentials.loggingEncryptionKey
    let loggingAuthenticationToken = ApiCredentials.dotcomSecret
    let logUploadFile: URL?

    func logFilePath(forErrorLevel: EventLoggingErrorType, at date: Date) -> URL? {
        logUploadFile
    }
}

/// Lets a caller wait for a queued log upload to finish, keyed by the log's UUID.
///
/// An upload is registered with `expect` before it's queued, so a result that arrives before `wait` starts isn't lost.
/// Results for uploads nobody is expecting, such as a duplicate or one that arrives after the wait timed out, are dropped.
final class LogUploadWaiters: @unchecked Sendable {
    static let shared = LogUploadWaiters()

    private enum State {
        case expected
        case finished(succeeded: Bool)
        case waiting(CheckedContinuation<Bool, Never>)
    }

    private let lock = NSLock()
    private var uploads: [String: State] = [:]

    func expect(_ uuid: String) {
        lock.lock()
        uploads[uuid] = .expected
        lock.unlock()
    }

    func forget(_ uuid: String) {
        lock.lock()
        uploads[uuid] = nil
        lock.unlock()
    }

    /// Returns `true` once the upload finishes, or `false` if it fails, doesn't finish within `timeout`, or was never expected.
    func wait(for uuid: String, timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            switch uploads[uuid] {
            case .finished(let succeeded):
                uploads[uuid] = nil
                lock.unlock()
                continuation.resume(returning: succeeded)
            case .expected:
                uploads[uuid] = .waiting(continuation)
                lock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.complete(uuid, succeeded: false)
                }
            case .waiting, nil:
                lock.unlock()
                continuation.resume(returning: false)
            }
        }
    }

    func uploadFinished(_ uuid: String, succeeded: Bool) {
        complete(uuid, succeeded: succeeded)
    }

    private func complete(_ uuid: String, succeeded: Bool) {
        lock.lock()
        switch uploads[uuid] {
        case .expected:
            uploads[uuid] = .finished(succeeded: succeeded)
            lock.unlock()
        case .waiting(let continuation):
            uploads[uuid] = nil
            lock.unlock()
            continuation.resume(returning: succeeded)
        case .finished, nil:
            lock.unlock()
        }
    }
}

extension FileLog: @retroactive EventLoggingDelegate {
    fileprivate func queueFileUpload(_ filePath: String) throws -> String {
        let logFilePath = URL(fileURLWithPath: filePath)
        let dataProvider = EventLoggingDataProvider(logUploadFile: logFilePath)
        let logFile = LogFile(url: logFilePath)
        LogUploadWaiters.shared.expect(logFile.uuid)
        do {
            let eventLogging = EventLogging(dataSource: dataProvider, delegate: self)
            try eventLogging.enqueueLogForUpload(log: logFile)
        } catch {
            LogUploadWaiters.shared.forget(logFile.uuid)
            addMessage("FileLog: failed to queue \(logFilePath.lastPathComponent) for upload: \(error)")
            throw LogError.logGenerationFailed
        }

        addMessage("FileLog: queued \(logFilePath.lastPathComponent) for upload as \(logFile.uuid)")
        return logFile.uuid
    }

    /// Queues the file for encrypted upload and waits for it to finish. Returns the log's UUID, or `nil` if it
    /// couldn't be queued, the upload failed, or it didn't finish within `timeout`.
    /// Refusal lives here, taking the key it will actually seal with, so a control can drive
    /// it with an unusable key without needing real credentials in the test build.
    static func assertUsableEncryptionKey(_ key: String) throws {
        guard LogUploadCredentials.isUsableEncryptionKey(key) else {
            FileLog.shared.addMessage("Log upload skipped: no usable log encryption key configured")
            throw LogError.logGenerationFailed
        }
    }

    func uploadLog(atPath filePath: String, timeout: TimeInterval) async -> String? {
        guard let uuid = try? queueFileUpload(filePath) else {
            return nil
        }

        guard await LogUploadWaiters.shared.wait(for: uuid, timeout: timeout) else {
            addMessage("FileLog: log \(uuid) wasn't uploaded: the upload failed or took longer than \(Int(timeout))s")
            return nil
        }
        return uuid
    }

    /// Uploads the app's debug log and waits for it to finish, as `uploadLog(atPath:timeout:)`.
    func uploadDebugLog(timeout: TimeInterval) async -> String? {
        do {
            // Refuse before generating: merging the logs is work whose result would be discarded,
            // and it leaves the merged file behind for a build that can never upload it.
            try Self.assertUsableEncryptionKey(ApiCredentials.loggingEncryptionKey)
            return await uploadLog(atPath: try await logFileForUpload(), timeout: timeout)
        } catch {
            addMessage("FileLog: failed to generate the log for upload: \(error)")
            return nil
        }
    }

    /// What asking the watch for its log produced.
    enum WatchLogUploadOutcome {
        /// The watch has no log to give.
        case noLogs
        /// The encryption key cannot seal an upload; the watch was not asked.
        case refused
        /// The watch gave a log and it was queued; `uuid` is nil when the upload failed or timed out.
        case attempted(uuid: String?)
    }

    /// Writes the watchOS log to a file to be enqueued for upload, returning the path it was written
    /// to, or `nil` if the watch had no logs to give.
    func watchLogFileForUpload(requestLog: () async -> String? = { await WatchManager.shared.requestLogFile() }) async throws -> String? {
        guard let wearableLog = await requestLog() else {
            return nil
        }

        let file = LogFilePaths.watchUploadLog
        do {
            try wearableLog.write(toFile: file, atomically: true, encoding: .utf8)
        } catch {
            throw LogError.logGenerationFailed
        }

        return file
    }

    /// Uploads the watchOS log and waits for it to finish, as `uploadDebugLog(timeout:)` does for
    /// the app's log. The refusal precedes the watch request: asking the paired watch for its log
    /// is the generation this build could never upload, and it spends a round-trip whose result
    /// would be discarded. The request comes in through the caller, so a test constructs this with
    /// a spy and proves the refusal happens before the ask.
    func uploadWatchLog(timeout: TimeInterval, requestLog: @escaping () async -> String? = { await WatchManager.shared.requestLogFile() }) async -> WatchLogUploadOutcome {
        do {
            try Self.assertUsableEncryptionKey(ApiCredentials.loggingEncryptionKey)
        } catch {
            return .refused
        }

        guard let path = try? await watchLogFileForUpload(requestLog: requestLog) else {
            return .noLogs
        }
        return .attempted(uuid: await uploadLog(atPath: path, timeout: timeout))
    }

    /// Returns the watchOS log contents as a string, using the same flow as support uploads
    func watchLogFileAsString() async -> String? {
        await WatchManager.shared.requestLogFile()
    }

    // MARK: - EventLoggingDelegate

    public var shouldUploadLogFiles: Bool {
        FileManager.default.fileExists(atPath: LogFilePaths.debugUploadLog) || FileManager.default.fileExists(atPath: LogFilePaths.watchUploadLog)
    }

    public func didFinishUploadingLog(_ log: LogFile) {
        addMessage("FileLog: uploaded log \(log.uuid)")
        LogUploadWaiters.shared.uploadFinished(log.uuid, succeeded: true)
        try? FileManager.default.removeItem(at: log.url)
    }

    public func uploadFailed(_ log: LogFile) {
        addMessage("FileLog: failed to upload log \(log.uuid)")
        LogUploadWaiters.shared.uploadFinished(log.uuid, succeeded: false)
        try? FileManager.default.removeItem(at: log.url)
    }

    public func logError(_ error: Error, userInfo: [String: Any]?) {
        addMessage("FileLog: log upload error: \(error)")
    }
}

/// Uploads the watch log, constructed with the pieces a test controls: the watch request itself
/// (so the refusal test injects a spy and proves the refusal happens before the ask) and the
/// encryption key it would seal with. The refusal precedes the watch request: asking the paired
/// watch for its log is the generation this build could never upload, and it spends a round-trip
/// whose result would be discarded.
struct WatchLogUploader {
    var requestLog: () async -> String?
    var encryptionKey: () -> String

    init(
        requestLog: @escaping () async -> String? = { await WatchManager.shared.requestLogFile() },
        encryptionKey: @escaping () -> String = { ApiCredentials.loggingEncryptionKey }
    ) {
        self.requestLog = requestLog
        self.encryptionKey = encryptionKey
    }

    /// What asking the watch for its log produced.
    enum Outcome {
        /// The watch has no log to give.
        case noLogs
        /// The encryption key cannot seal an upload; the watch was not asked.
        case refused
        /// The watch gave a log and it was queued; `uuid` is nil when the upload failed or timed out.
        case attempted(uuid: String?)
    }

    func upload(timeout: TimeInterval) async -> Outcome {
        do {
            try FileLog.assertUsableEncryptionKey(encryptionKey())
        } catch {
            return .refused
        }

        guard let path = try? await FileLog.shared.watchLogFileForUpload(requestLog: requestLog) else {
            return .noLogs
        }
        return .attempted(uuid: await FileLog.shared.uploadLog(atPath: path, timeout: timeout))
    }
}
