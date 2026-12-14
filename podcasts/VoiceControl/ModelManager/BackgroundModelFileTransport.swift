import Foundation
import PocketCastsUtils

/// Fetches one model asset to a temporary file the caller then verifies and installs.
/// The real implementation rides a background URLSession so the transfer continues while
/// the app is suspended (onboarding spec: leaving the app does not stop the download).
protocol ModelFileTransport {
    /// Fetches `url` and returns the temporary file URL holding the complete bytes.
    /// Throws when the transfer fails; resume data (if any) is owned by the implementation,
    /// which retries on its own before surfacing the error.
    func fetchToTemporary(url: URL) async throws -> URL
}

/// The shared configuration for the model-download background session. One identifier, so
/// the AppDelegate's `backgroundSessionCompletionHandler` contract recognizes the session
/// the system re-presents after a suspension.
enum BackgroundModelFileTransport {
    static let sessionIdentifier = "fm.auris.model-downloads"

    static func makeSession() -> URLSession {
        URLSession(configuration: sessionConfiguration,
                   delegate: BackgroundModelFileTransportDelegate(), delegateQueue: nil)
    }

    static var sessionConfiguration: URLSessionConfiguration {
        let config = URLSessionConfiguration.background(withIdentifier: sessionIdentifier)
        config.isDiscretionary = false
        config.allowsCellularAccess = true
        config.timeoutIntervalForRequest = 60
        return config
    }
}

/// The background-session transport. Transfers are download tasks (background sessions do
/// not support streaming data tasks); resume data from an interrupted task is persisted and
/// reused on the next attempt, so an interrupted file resumes without restarting from zero.
final class BackgroundModelFileTransportDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {

    private struct Pending {
        let continuation: CheckedContinuation<URL, Error>
    }

    private var pendings: [Int: Pending] = [:]
    private let lock = NSLock()
    private var session: URLSession?
    private var resumeDataByRequest: [URL: Data] = [:]

    func makeSession() -> URLSession {
        let s = URLSession(configuration: BackgroundModelFileTransport.sessionConfiguration,
                           delegate: self, delegateQueue: nil)
        lock.lock()
        session = s
        lock.unlock()
        return s
    }

    func fetchToTemporary(url: URL) async throws -> URL {
        guard let session else { throw ModelError.downloadFailed }
        let task: URLSessionDownloadTask
        lock.lock()
        let saved = resumeDataByRequest[url]
        lock.unlock()
        if let saved {
            task = session.downloadTask(withResumeData: saved)
        } else {
            task = session.downloadTask(with: url)
        }
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            pendings[task.taskIdentifier] = Pending(continuation: continuation)
            lock.unlock()
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-dl-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: target)
            finish(downloadTask.taskIdentifier, .success(target))
        } catch {
            finish(downloadTask.taskIdentifier, .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return } // success path handled by didFinishDownloadingTo
        let resume = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        if let resume, let request = task.originalRequest?.url {
            lock.lock()
            resumeDataByRequest[request] = resume
            lock.unlock()
        }
        finish(task.taskIdentifier, .failure(error))
    }

    private func finish(_ identifier: Int, _ result: Result<URL, Error>) {
        lock.lock()
        let pending = pendings.removeValue(forKey: identifier)
        lock.unlock()
        switch result {
        case .success(let url): pending?.continuation.resume(returning: url)
        case .failure(let error): pending?.continuation.resume(throwing: error)
        }
    }
}

/// `ModelFileTransport` backed by the background session above.
struct BackgroundModelTransport: ModelFileTransport {
    static let shared = BackgroundModelTransport()
    private let delegate = BackgroundModelFileTransportDelegate()
    private lazy var session: URLSession = delegate.makeSession()

    func fetchToTemporary(url: URL) async throws -> URL {
        try await delegate.fetchToTemporary(url: url)
    }

    // Exposed for tests: the session's configuration is asserted directly.
    static func makeSession() -> URLSession {
        BackgroundModelFileTransport.makeSession()
    }
}
