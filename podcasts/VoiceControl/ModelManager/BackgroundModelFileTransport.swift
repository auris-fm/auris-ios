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

    /// Reports currently-alive tasks whose request URL matches one of `urls`, mapped to
    /// their transport identifiers. A download that outlives the process is adopted, not
    /// refetched (the relaunch must not start a second fetch for bytes already streaming).
    func inFlightTaskIdentifiers(matching urls: [URL]) async -> [URL: Int]

    /// Byte progress within a file: called with the URL and the bytes received so far for
    /// that fetch (excluding any bytes a resume data carried in from an earlier attempt —
    /// those never arrive here, so a resumed file is never counted twice).
    var bytesProgressHandler: ((URL, Int64) -> Void)? { get set }

    /// Waits for the adopted task's completion through the same install-and-verify path
    /// as a normal fetch. Throws when the adopted task failed or was already gone.
    func awaitAdoptedTask(url: URL, identifier: Int) async throws -> URL

    /// Returns the parked temp file of a task that ALREADY FINISHED for `url` (a download
    /// that completed while the app was dead; the system redelivers its bytes on
    /// re-presentation). Consumes the parked result; nil when none is parked.
    func claimFinishedDownload(url: URL) async -> URL?

    /// End-of-plan cleanup: removes any temp files parked by unclaimed finished tasks.
    func discardUnclaimedResults() async

    /// Resolves when the re-presented session's task list has stopped changing, so a
    /// relaunch plans only after the system has finished handing back the surviving
    /// tasks (redelivered finished downloads, in-flight tasks). Bounded by `timeout`:
    /// a fresh session with nothing pending resolves at the first stable pair.
    func awaitSessionTaskListStable(timeout: TimeInterval) async
}

/// Default implementations: a transport with no surviving-task support adopts nothing.
extension ModelFileTransport {
    func inFlightTaskIdentifiers(matching urls: [URL]) async -> [URL: Int] { [:] }

    func awaitAdoptedTask(url: URL, identifier: Int) async throws -> URL {
        throw ModelError.downloadFailed
    }

    func claimFinishedDownload(url: URL) async -> URL? { nil }

    func discardUnclaimedResults() async {}

    func awaitSessionTaskListStable(timeout: TimeInterval) async {}

    var bytesProgressHandler: ((URL, Int64) -> Void)? {
        get { nil }
        set {} // no-op: this transport cannot report within-file progress
    }
}

/// The shared configuration for the model-download background session. One identifier, so
/// the AppDelegate's `backgroundSessionCompletionHandler` contract recognizes the session
/// the system re-presents after a suspension.
enum BackgroundModelFileTransport {
    static let sessionIdentifier = "fm.auris.model-downloads"

    static func makeSession() -> URLSession {
        URLSession(configuration: sessionConfiguration(),
                   delegate: BackgroundModelFileTransportDelegate(), delegateQueue: nil)
    }

    static func sessionConfiguration(identifier: String = sessionIdentifier) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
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
    /// Results that arrived before `awaitAdoptedTask` registered (the adopted task can
    /// finish between the `inFlightTaskIdentifiers` match and the registration, likely at
    /// relaunch). Claimed on registration under the same lock, so nothing is dropped.
    private var unclaimed: [Int: Result<URL, Error>] = [:]
    /// Same parked results keyed by request URL: a task that finished while the app was
    /// dead is redelivered by identifier, but the plan matches by URL — claiming by URL
    /// is what prevents a second full fetch of already-downloaded bytes.
    private var unclaimedByURL: [URL: Result<URL, Error>] = [:]
    /// Links a parked identifier to its request URL, so claiming one way clears the
    /// other entry too and a stale path can never be handed out twice.
    private var urlByIdentifier: [Int: URL] = [:]
    private var bytesByURL: [URL: Int64] = [:]
    private var _bytesHandler: ((URL, Int64) -> Void)?
    private let lock = NSLock()
    /// The single session; injected (tests) or created lazily for the background
    /// identifier.
    private var session: URLSession?
    private var resumeDataByRequest: [URL: Data] = [:]

    init(session: URLSession? = nil, identifier: String = BackgroundModelFileTransport.sessionIdentifier) {
        self.session = session
        self.sessionIdentifier = identifier
    }
    private let sessionIdentifier: String
    var eventsFinished: (() -> Void)? {
        get { lock.withLock { _eventsFinished } }
        set { lock.withLock { _eventsFinished = newValue } }
    }
    private var _eventsFinished: (() -> Void)?

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let handler = lock.withLock { _eventsFinished }
        handler?()
    }

    /// See `ModelFileTransport.awaitSessionTaskListStable`: polls the session's task
    /// count until two consecutive polls agree (the reconnection handshake has handed
    /// back everything it is going to), at most `timeout` seconds.
    func awaitSessionTaskListStable(timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        var lastCount: Int?
        while Date() < deadline {
            let count = await withCheckedContinuation { (continuation: CheckedContinuation<Int, Never>) in
                makeSession().getAllTasks { tasks in continuation.resume(returning: tasks.count) }
            }
            if let lastCount, lastCount == count { return }
            lastCount = count
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    /// The single session for this delegate. Re-creating it with the same identifier
    /// re-attaches to the system's copy of the session, which is how a relaunch after the
    /// app was killed picks up an in-flight background download.
    func sessionForTests() -> URLSession? {
        lock.withLock { session }
    }

    func invalidateSession() {
        let s: URLSession? = lock.withLock {
            let s = session
            session = nil
            return s
        }
        s?.finishTasksAndInvalidate()
    }

    func makeSession() -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        if let session { return session }
        let s = URLSession(configuration: BackgroundModelFileTransport.sessionConfiguration(identifier: sessionIdentifier),
                           delegate: self, delegateQueue: nil)
        session = s
        return s
    }

    /// Byte progress within a file.
    var bytesProgressHandler: ((URL, Int64) -> Void)? {
        get { lock.withLock { _bytesHandler } }
        set { lock.withLock { _bytesHandler = newValue } }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let url = downloadTask.originalRequest?.url else { return }
        let handler: ((URL, Int64) -> Void)? = lock.withLock {
            bytesByURL[url, default: 0] += bytesWritten
            return _bytesHandler
        }
        let soFar: Int64 = lock.withLock { bytesByURL[url] ?? 0 }
        handler?(url, soFar)
    }

    func fetchToTemporary(url: URL) async throws -> URL {
        let session = makeSession()
        let task: URLSessionDownloadTask
        lock.lock()
        // Remove the entry as it is consumed: one stale entry must not fail every retry.
        let saved = resumeDataByRequest.removeValue(forKey: url)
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
        // An HTTP error body is not a model file: fail with the real status instead of
        // reporting a hash mismatch downstream.
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            if let url = downloadTask.originalRequest?.url {
                lock.lock()
                resumeDataByRequest.removeValue(forKey: url)
                bytesByURL.removeValue(forKey: url)
                lock.unlock()
            }
            try? FileManager.default.removeItem(at: location)
            finish(downloadTask.taskIdentifier, url: downloadTask.originalRequest?.url, .failure(ModelError.httpStatus(http.statusCode)))
            return
        }
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-dl-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: target)
            clearBytes(for: downloadTask.originalRequest?.url)
            finish(downloadTask.taskIdentifier, url: downloadTask.originalRequest?.url, .success(target))
        } catch {
            finish(downloadTask.taskIdentifier, url: downloadTask.originalRequest?.url, .failure(error))
        }
    }

    private func clearBytes(for url: URL?) {
        guard let url else { return }
        lock.withLock { bytesByURL.removeValue(forKey: url) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return } // success path handled by didFinishDownloadingTo
        let resume = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        if let resume, let request = task.originalRequest?.url {
            lock.lock()
            resumeDataByRequest[request] = resume
            // The retry's deltas start fresh at the resume point; keeping these bytes
            // would count them twice.
            bytesByURL.removeValue(forKey: request)
            lock.unlock()
        }
        finish(task.taskIdentifier, url: task.originalRequest?.url, .failure(error))
    }

    // MARK: - surviving-task adoption

    /// Maps alive download tasks matching `urls` to their identifiers. Called once at
    /// relaunch, before the plan fetches; a match means the bytes are already streaming.
    func inFlightTaskIdentifiers(matching urls: [URL]) async -> [URL: Int] {
        let session = makeSession()
        let set = Set(urls)
        return await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in
                var found: [URL: Int] = [:]
                for task in tasks {
                    guard let download = task as? URLSessionDownloadTask,
                          let url = download.originalRequest?.url, set.contains(url) else { continue }
                    // A task reconnected after a relaunch arrives SUSPENDED, not running:
                    // the bytes keep flowing in nsurlsessiond, but in-process the task
                    // waits for the app to resume it. Treating only .running as alive
                    // missed it, and the plan fetched the same 240 MB a second time.
                    if download.state == .suspended { download.resume() }
                    guard download.state == .running else { continue }
                    found[url] = task.taskIdentifier
                }
                continuation.resume(returning: found)
            }
        }
    }

    /// Registers a continuation on the adopted task; the delegate callbacks resolve it
    /// through the same `finish` path as a fresh fetch. A task that finished between the
    /// match and this call has its result parked in `unclaimed` — claimed here, so there
    /// is no hang. A task that no longer exists at all fails at once.
    func awaitAdoptedTask(url: URL, identifier: Int) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let parked = unclaimed.removeValue(forKey: identifier) {
                if let url = urlByIdentifier.removeValue(forKey: identifier) {
                    unclaimedByURL.removeValue(forKey: url)
                }
                lock.unlock()
                continuation.resume(with: parked)
                return
            }
            pendings[identifier] = Pending(continuation: continuation)
            lock.unlock()
            Task {
                if await !self.liveTaskIdentifiers().contains(identifier) {
                    self.failIfStillPending(identifier, ModelError.downloadFailed)
                }
            }
        }
    }

    /// Overridable for tests: the identifiers of tasks the system still holds.
    func liveTaskIdentifiers() async -> Set<Int> {
        guard let session else { return [] }
        return await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in
                continuation.resume(returning: Set(tasks.map(\.taskIdentifier)))
            }
        }
    }

    func claimFinishedDownload(url: URL) async -> URL? {
        let parked: Result<URL, Error>? = lock.withLock {
            let parked = unclaimedByURL.removeValue(forKey: url)
            if let id = urlByIdentifier.first(where: { $0.value == url })?.key {
                unclaimed.removeValue(forKey: id)
                urlByIdentifier.removeValue(forKey: id)
            }
            return parked
        }
        guard case .success(let file)? = parked else { return nil }
        return file
    }

    func discardUnclaimedResults() async {
        let files: [URL] = lock.withLock {
            unclaimed.removeAll()
            let files = unclaimedByURL.compactMap { _, result -> URL? in
                if case .success(let file) = result { return file } else { return nil }
            }
            unclaimedByURL.removeAll()
            urlByIdentifier.removeAll()
            return files
        }
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    /// Drops a stale failure: only fails the wait if the continuation is still registered
    /// AND no real result arrived meanwhile (a completion racing the liveness check must
    /// win).
    func failIfStillPending(_ identifier: Int, _ error: Error) {
        lock.lock()
        if unclaimed[identifier] != nil {
            lock.unlock()
            return
        }
        guard let pending = pendings.removeValue(forKey: identifier) else {
            lock.unlock()
            return
        }
        lock.unlock()
        pending.continuation.resume(throwing: error)
    }

    private func finish(_ identifier: Int, url: URL?, _ result: Result<URL, Error>) {
        lock.lock()
        let pending = pendings.removeValue(forKey: identifier)
        if pending == nil {
            unclaimed[identifier] = result
            if let url, case .success = result {
                unclaimedByURL[url] = result
                urlByIdentifier[identifier] = url
            }
        }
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

    /// Tests give each instance its own session identifier: one live session per
    /// identifier is a process-wide system rule, so two tests sharing the production
    /// identifier deadlock the second one.
    init(identifier: String = BackgroundModelFileTransport.sessionIdentifier) {
        delegate = BackgroundModelFileTransportDelegate(identifier: identifier)
    }
    private let delegate: BackgroundModelFileTransportDelegate

    /// Set by `OnboardingDownloadStatus` so the AppDelegate's background-session
    /// completion handler fires once the re-presented session's events are delivered.
    /// The delegate is a reference type, so this works through the shared `let` struct.
    func setEventsFinishedHandler(_ handler: (() -> Void)?) {
        delegate.eventsFinished = handler
    }

    var bytesProgressHandler: ((URL, Int64) -> Void)? {
        get { delegate.bytesProgressHandler }
        set { delegate.bytesProgressHandler = newValue }
    }

    func claimFinishedDownload(url: URL) async -> URL? {
        await delegate.claimFinishedDownload(url: url)
    }

    /// Exposed for tests: the live session, so a test can cancel an in-flight task
    /// the way the system does (`cancel(byProducingResumeData:)`).
    func activeSessionForTests() -> URLSession? {
        delegate.sessionForTests()
    }

    /// Exposed for tests: one live session per identifier is a process-wide rule;
    /// tearDown must release it or the next test's re-creation deadlocks.
    func invalidateSessionForTests() {
        delegate.invalidateSession()
    }

    func discardUnclaimedResults() async {
        await delegate.discardUnclaimedResults()
    }

    /// Re-creates (or re-attaches to) the session after a relaunch. With the same
    /// identifier the system hands the surviving tasks to the delegate again.
    func representSession() {
        _ = delegate.makeSession()
    }

    func awaitSessionTaskListStable(timeout: TimeInterval) async {
        await delegate.awaitSessionTaskListStable(timeout: timeout)
    }

    func inFlightTaskIdentifiers(matching urls: [URL]) async -> [URL: Int] {
        await delegate.inFlightTaskIdentifiers(matching: urls)
    }

    func awaitAdoptedTask(url: URL, identifier: Int) async throws -> URL {
        try await delegate.awaitAdoptedTask(url: url, identifier: identifier)
    }

    func fetchToTemporary(url: URL) async throws -> URL {
        try await delegate.fetchToTemporary(url: url)
    }

    // Exposed for tests: the session's configuration is asserted directly.
    static func makeSession() -> URLSession {
        BackgroundModelFileTransport.makeSession()
    }
}
