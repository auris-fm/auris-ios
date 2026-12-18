import Foundation
import CryptoKit
import PocketCastsUtils

/// Downloads model assets with the spec's download contract: resumable HTTP (Range header
/// against an existing `.tmp`, appending partial bytes), SHA-256 verification **when a hash is
/// pinned**, and an atomic `.tmp` → final rename.
///
/// SHA-256 is enforced whenever `sha256` is non-empty; every remote model asset carries a
/// pin. An empty pin keeps resumable + atomic semantics without an integrity check.
final class ModelDownloader {

    /// A single session shared by every `ModelDownloader` instance. Model downloads happen
    /// while the app is foregrounded (during `ensureReady`), so a regular (non-background)
    /// session is used; a background config is not needed and its streaming is unsupported.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.isDiscretionary = false
        config.allowsCellularAccess = true
        config.timeoutIntervalForRequest = 60
        return URLSession(configuration: config)
    }()

    private let sessionOverride: URLSession?

    /// The transfer used by the plan-driven path (`download(files:progress:to:)`); the
    /// background transport keeps a download running while the app is suspended.
    private let fileTransport: ModelFileTransport?

    init(session: URLSession? = nil, transport: ModelFileTransport? = nil) {
        self.sessionOverride = session
        self.fileTransport = transport
    }

    private var session: URLSession { sessionOverride ?? Self.session }

    /// Plan-driven download (onboarding spec): each file is fetched via the file transport
    /// (the background session), hash-verified when pinned, and installed with an atomic
    /// rename. Reports fractional progress across all files when a handler is given.
    ///
    /// Every exit — success or failure — passes through the discard at the end, so a
    /// failed plan never leaves a parked temp behind.
    func download(
        files: [ModelDownloadPlan.File],
        progress: ((Double) -> Void)? = nil,
        to directory: URL
    ) async -> Result<Void, Error> {
        let transport = fileTransport ?? BackgroundModelTransport.shared
        let result = await downloadPlan(files: files, progress: progress, to: directory, transport: transport)
        // Nothing claimed a parked temp? Delete it — never leak 239 MB in tmp.
        await transport.discardUnclaimedResults()
        return result
    }

    private func downloadPlan(
        files: [ModelDownloadPlan.File],
        progress: ((Double) -> Void)?,
        to directory: URL,
        transport: ModelFileTransport
    ) async -> Result<Void, Error> {
        var transport = transport
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return .failure(error)
        }
        // Byte-weighted progress (review finding 2): each completed file advances the
        // fraction by its declared share of the total. Completed files are skipped, so a
        // retried plan resumes at its true position and the fraction never goes back.
        let totalBytes = max(files.reduce(0) { $0 + $1.bytes }, 1)
        let alreadyThere: Set<String> = Set(
            files.filter { file in
                let candidate = directory.appendingPathComponent(file.name)
                guard FileManager.default.fileExists(atPath: candidate.path) else { return false }
                return ModelVerifier.isReady(fileAt: candidate, expectedSHA256: file.sha256)
            }.map(\.name)
        )
        // A retried plan starts at its true position: the bytes already on disk count
        // toward the fraction, and the start value is reported once up front so the line
        // never goes backwards.
        // Files whose resumed bytes failed the checksum and were re-fetched whole once.
        var retriedWhole: Set<String> = []
        var doneBytes: UInt64 = files
            .filter { alreadyThere.contains($0.name) }
            .reduce(0) { $0 + $1.bytes }
        // Byte-weighted, not per-file: the in-flight file's received bytes count too, so
        // a 239 MB file moves the line during its download, not only at completion. The
        // handler fires on the transport's session thread; the accounting is lock-guarded
        // and only ever reports forward (a relaunch adopts a task whose delta restarted
        // at zero — that must not move the line backwards).
        let accounting = ProgressAccounting(doneBytes: doneBytes, totalBytes: totalBytes, progress: progress)
        transport.bytesProgressHandler = { url, bytes in
            accounting.update(url: url, bytes: bytes)
        }
        defer { transport.bytesProgressHandler = nil }
        accounting.seedInstalled()
        let adopted = await transport.inFlightTaskIdentifiers(matching: files.map(\.url))
        for file in files where !alreadyThere.contains(file.name) {
            do {
                var tmp: URL
                // A download that finished while the app was dead arrives as a parked
                // result redelivered by identifier — matched here by URL, so the bytes
                // are installed without a second fetch.
                if let parked = await transport.claimFinishedDownload(url: file.url) {
                    tmp = parked
                } else if let identifier = adopted[file.url] {
                    tmp = try await transport.awaitAdoptedTask(url: file.url, identifier: identifier)
                } else {
                    tmp = try await resumeOrFetch(
                        file: file,
                        partial: directory.appendingPathComponent(file.name + Self.partialSuffix)
                    )
                }
                accounting.fileCompleted(url: file.url, bytes: file.bytes)
                let finalURL = directory.appendingPathComponent(file.name)
                if !file.sha256.isEmpty && !ModelVerifier.verify(fileAt: tmp, expectedSHA256: file.sha256) {
                    try? FileManager.default.removeItem(at: tmp)
                    // A resume can succeed and still be wrong: the server's resource moved
                    // between runs, so the partial and the suffix came from different
                    // versions of the file. Discard it and fetch THIS file whole once. Any
                    // later mismatch is a real corrupt transfer and fails the plan.
                    guard !retriedWhole.contains(file.name) else {
                        return .failure(ModelError.downloadFailed)
                    }
                    retriedWhole.insert(file.name)
                    FileLog.shared.addMessage("[ModelDownloader] resumed \(file.name) failed its checksum; fetching it whole")
                    do {
                        let fresh = try await (fileTransport ?? BackgroundModelTransport.shared).fetchToTemporary(url: file.url)
                        guard ModelVerifier.verify(fileAt: fresh, expectedSHA256: file.sha256) else {
                            try? FileManager.default.removeItem(at: fresh)
                            return .failure(ModelError.downloadFailed)
                        }
                        tmp = fresh
                    } catch {
                        return .failure(error)
                    }
                }
                // Plan files are named "subdir/file" under the root; a fresh root has
                // no subdirectories yet, so create the destination's parent before the move.
                do {
                    try FileManager.default.createDirectory(
                        at: finalURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                } catch {
                    try? FileManager.default.removeItem(at: tmp)
                    return .failure(error)
                }
                if FileManager.default.fileExists(atPath: finalURL.path) {
                    try FileManager.default.removeItem(at: finalURL)
                }
                try FileManager.default.moveItem(at: tmp, to: finalURL)
                if !file.sha256.isEmpty {
                    ModelVerifier.writeMarker(finalURL, sha256: file.sha256)
                }
            } catch {
                return .failure(error)
            }
            // Completion accounting (and the report) happens in ProgressAccounting, so
            // the in-flight bytes are moved to done instead of counted twice.
        }
        accounting.markAllDone()
        return .success(())
    }

    /// Suffix of a partial plan file: the bytes of a download that did not finish, kept in
    /// the plan root so the next run resumes the SAME file instead of starting at 0%.
    static let partialSuffix = ".part"

    /// Resumes `file` from its partial when one exists, else fetches the whole file. The
    /// resumed transfer REQUIRES `206` + a matching `Content-Range`: a server that answers
    /// `200` restarts that file from scratch, and `416` (the partial is already whole)
    /// falls through as an empty completion. The caller's SHA-256 check still gates the
    /// install, so a wrong or truncated resume can never place a corrupt model.
    private func resumeOrFetch(file: ModelDownloadPlan.File, partial: URL) async throws -> URL {
        let existing = (try? partial.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard existing > 0, file.bytes == 0 || UInt64(existing) <= file.bytes else {
            try? FileManager.default.removeItem(at: partial)
            return try await (fileTransport ?? BackgroundModelTransport.shared).fetchToTemporary(url: file.url)
        }
        let url = file.url
        var request = URLRequest(url: url)
        request.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range")
        var fetched: URL
        do {
            fetched = try await fetchStreamed(request: request, into: partial, resumingAt: UInt64(existing))
        } catch ModelError.rangeNotSatisfiable {
            // The partial already holds every byte: hand it over as the completion.
            let completed = partial.deletingLastPathComponent()
                .appendingPathComponent("model-resume-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: partial, to: completed)
            return completed
        } catch {
            FileLog.shared.addMessage("[ModelDownloader] resume of \(file.name) from \(existing) bytes failed: \(error); falling back to a full fetch")
            throw error
        }
        return fetched
    }

    /// Streams `request` into `partial` at `offset`. `206` appends; `200` truncates and
    /// rewrites from zero (the server ignored the Range); any other status fails.
    private func fetchStreamed(request: URLRequest, into partial: URL, resumingAt offset: UInt64) async throws -> URL {
        if !FileManager.default.fileExists(atPath: partial.path) {
            FileManager.default.createFile(atPath: partial.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw ModelError.downloadFailed }
        if http.statusCode == 416 { throw ModelError.rangeNotSatisfiable }
        guard http.statusCode == 200 || http.statusCode == 206 else { throw ModelError.downloadFailed }
        var writeOffset = offset
        if http.statusCode == 200 {
            try handle.truncate(atOffset: 0)
            writeOffset = 0
        } else if let range = http.value(forHTTPHeaderField: "Content-Range"),
                  !range.hasPrefix("bytes \(offset)-") {
            // A resume that starts somewhere else than we asked for is not our file.
            try handle.truncate(atOffset: 0)
            throw ModelError.downloadFailed
        }
        try handle.seek(toOffset: writeOffset)
        var buffer = Data()
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 1_048_576 {
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if !buffer.isEmpty { try handle.write(contentsOf: buffer) }
        try handle.close()
        let written = (try? partial.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if written == 0 { throw ModelError.downloadFailed }
        return partial
    }

    /// Downloads every file in `files` into `directory` (creating it if needed), applying the
    /// per-file download contract above. Short-circuits on the first failure.
    func download(files: [ModelFile], to directory: URL) async -> Result<Void, Error> {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return .failure(error)
        }
        for file in files {
            let result = await download(url: file.url, sha256: file.sha256 ?? "", to: directory)
            if case .failure = result { return result }
        }
        return .success(())
    }

    /// One in-flight download per final path: concurrent callers for the same asset await the
    /// running task instead of starting a second writer on the same `.tmp`. Different assets
    /// download in parallel. An actor (not a lock) because the work spans `await`s.
    private actor PathDownloads {
        static let shared = PathDownloads()
        private var running: [String: Task<Result<Void, Error>, Never>] = [:]

        func run(path: String, _ work: @escaping @Sendable () async -> Result<Void, Error>) async -> Result<Void, Error> {
            // Chain onto whatever is running for this path. Each caller registers ITS OWN
            // task (which first awaits the predecessor, then does the work), so a later
            // arrival always sees a registered task and never starts a parallel writer —
            // even when the predecessor failed. The earlier while-loop-await version hung
            // both concurrency tests: a livelock — a waiter could resume on the actor before
            // the predecessor's run() cleared running[path], then spin awaiting an already
            // finished task without suspending, never yielding the actor for that cleanup.
            // Chaining never waits in a loop on the actor, so it cannot spin that way.
            let previous = running[path]
            let task = Task { () -> Result<Void, Error> in
                if let previous { _ = await previous.value }
                return await work()
            }
            running[path] = task
            let result = await task.value
            // Remove only our own entry: a later caller may already have chained theirs.
            if running[path] == task { running[path] = nil }
            return result
        }
    }

    /// Streams the file's SHA-256 in 1 MiB chunks so a 239 MB model is never read into RAM
    /// whole. Returns nil when the file cannot be read.
    private func streamedSHA256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 1 << 20)
            } catch {
                // A read error is NOT end of file: hashing a partial read would report a
                // mismatch and delete a good model. Report "couldn't read" instead.
                return nil
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().compactMap { String(format: "%02x", $0) }.joined()
    }


    /// Reads `finalURL` and checks it against `sha256` when a hash is pinned. An un-pinned
    /// asset cannot be verified, so it reports valid. A matching verified-marker skips the
    /// hash; otherwise the file is hashed in full and a fresh marker written on success.
    /// Three outcomes: verified (skip), mismatch (delete + re-download), unreadable (fail
    /// this start WITHOUT deleting — a read error is not evidence the file is bad).
    private enum ExistingCheck { case verified, mismatch, unreadable }

    private func checkExistingFile(_ finalURL: URL, sha256: String) -> ExistingCheck {
        if sha256.isEmpty { return .verified }
        if ModelVerifier.hasMatchingMarker(finalURL, sha256: sha256) { return .verified }
        let start = Date()
        let computed = streamedSHA256(of: finalURL)
        let elapsed = Date().timeIntervalSince(start)
        FileLog.shared.addMessage(String(format: "[ModelDownloader] hashed existing %@ in %.2f s",
                                         finalURL.lastPathComponent, elapsed))
        guard let computed else { return .unreadable }
        guard computed == sha256 else {
            FileLog.shared.addMessage("[ModelDownloader] pin mismatch for \(finalURL.lastPathComponent): expected \(sha256), computed \(computed)")
            return .mismatch
        }
        ModelVerifier.writeMarker(finalURL, sha256: sha256)
        return .verified
    }

    func download(url: URL, sha256: String, to directory: URL) async -> Result<Void, Error> {
        let tmpURL = directory.appendingPathComponent(url.lastPathComponent + ".tmp")
        let finalURL = directory.appendingPathComponent(url.lastPathComponent)
        return await PathDownloads.shared.run(path: finalURL.path) { [weak self] in
            guard let self else { return .failure(ModelError.hashMismatch) }
            return await self.downloadOne(url: url, sha256: sha256, tmpURL: tmpURL, finalURL: finalURL, directory: directory)
        }
    }

    private func downloadOne(url: URL, sha256: String, tmpURL: URL, finalURL: URL, directory: URL) async -> Result<Void, Error> {
        // Skip when the final file is already present AND good. A pinned asset is verified
        // against its hash; a corrupt or truncated file is deleted and re-downloaded instead
        // of being trusted forever. Un-pinned assets keep the old trust behaviour.
        if FileManager.default.fileExists(atPath: finalURL.path) {
            switch checkExistingFile(finalURL, sha256: sha256) {
            case .verified:
                return .success(())
            case .unreadable:
                // Could not read the file to verify it: fail this start, keep the file.
                return .failure(ModelError.downloadFailed)
            case .mismatch:
                // The marker describes the OLD file; it must not sit next to its replacement.
                try? FileManager.default.removeItem(at: ModelVerifier.markerURL(for: finalURL))
                try? FileManager.default.removeItem(at: finalURL)
            }
        }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return .failure(error)
        }

        // Resumable download: if a `.tmp` already exists, request the remaining bytes from the
        // server and append to the existing partial file.
        var resumeOffset: UInt64 = 0
        if let size = (try? tmpURL.resourceValues(forKeys: [.fileSizeKey]).fileSize), size > 0 {
            resumeOffset = UInt64(size)
        }

        do {
            do {
                try await downloadResumable(url: url, tmpURL: tmpURL, resumeOffset: resumeOffset)
            } catch ModelError.rangeNotSatisfiable {
                // The `.tmp` is already at (or past) the full length — a kill between the
                // download and the rename leaves exactly this state. The bytes on disk are
                // the whole asset; fall through to the hash check instead of retrying a
                // Range request the server will keep answering with 416. Without a pin there
                // is no check to fall through to: delete the unverifiable `.tmp` and download
                // from scratch, so it installs as a normal unpinned download — keeping it
                // would fail identically on every start (the stuck-forever case).
                if sha256.isEmpty {
                    try? FileManager.default.removeItem(at: tmpURL)
                    try await downloadResumable(url: url, tmpURL: tmpURL, resumeOffset: 0)
                }
            }

            // SHA-256 verify. An empty pin (no hash yet) is intentionally allowed so the
            // download still proceeds with resumable + atomic semantics; pin hashes for
            // assets that have one so integrity is enforced.
            if !sha256.isEmpty {
                let computed = streamedSHA256(of: tmpURL)
                if computed != sha256 {
                    FileLog.shared.addMessage("[ModelDownloader] download hash mismatch for \(tmpURL.lastPathComponent): expected \(sha256), computed \(computed ?? "unreadable")")
                    try? FileManager.default.removeItem(at: tmpURL)
                    // A full-size but corrupt `.tmp` (the 416 fall-through) is re-downloaded
                    // from scratch once, not kept and failed forever.
                    if resumeOffset > 0 {
                        try await downloadResumable(url: url, tmpURL: tmpURL, resumeOffset: 0)
                        guard streamedSHA256(of: tmpURL) == sha256 else {
                            try? FileManager.default.removeItem(at: tmpURL)
                            throw ModelError.hashMismatch
                        }
                    } else {
                        throw ModelError.hashMismatch
                    }
                }
            }

            // Atomic rename. Any stale marker goes first so it never describes the new file.
            try? FileManager.default.removeItem(at: ModelVerifier.markerURL(for: finalURL))
            if FileManager.default.fileExists(atPath: finalURL.path) {
                try FileManager.default.removeItem(at: finalURL)
            }
            try FileManager.default.moveItem(at: tmpURL, to: finalURL)
            // The bytes were just hashed above, so the marker is written right here — the
            // first start after install adds no extra hash.
            if !sha256.isEmpty { ModelVerifier.writeMarker(finalURL, sha256: sha256) }
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    /// Streams `url` into `tmpURL`, resuming from `resumeOffset` when > 0. Retries transient
    /// failures with a small backoff, mirroring the Android `ModelManager.downloadFile`.
    private func downloadResumable(url: URL, tmpURL: URL, resumeOffset: UInt64) async throws {
        var offset = resumeOffset
        var attempts = 0
        while attempts < 5 {
            attempts += 1
            do {
                try await streamOnce(url: url, tmpURL: tmpURL, offset: offset)
                return
            } catch ModelError.rangeNotSatisfiable {
                throw ModelError.rangeNotSatisfiable
            } catch {
                if attempts >= 5 {
                    throw error
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                offset = (try? tmpURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(UInt64.init) ?? offset
            }
        }
    }

    private func streamOnce(url: URL, tmpURL: URL, offset: UInt64) async throws {
        if !FileManager.default.fileExists(atPath: tmpURL.path) {
            FileManager.default.createFile(atPath: tmpURL.path, contents: nil)
        }
        let fileHandle = try FileHandle(forWritingTo: tmpURL)
        defer { try? fileHandle.close() }

        var request = URLRequest(url: url)
        if offset > 0 {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw ModelError.downloadFailed }
        let code = http.statusCode
        if code == 416 { throw ModelError.rangeNotSatisfiable }
        guard code == 200 || code == 206 else { throw ModelError.downloadFailed }
        let isRange = code == 206

        // If the server ignored our Range (200), restart the file from scratch.
        var writeOffset = offset
        if offset > 0 && !isRange {
            try fileHandle.truncate(atOffset: 0)
            writeOffset = 0
        }
        try fileHandle.seek(toOffset: writeOffset)

        // Buffer into 1 MiB chunks to avoid a per-byte syscall.
        var buffer = Data()
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 1_048_576 {
                try fileHandle.write(buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if !buffer.isEmpty {
            try fileHandle.write(buffer)
        }
    }
}

/// Lock-guarded sum of installed and in-flight bytes feeding one monotonic fraction.
/// Session-thread callbacks and the fetch loop both mutate under the same lock, so the
/// reported value never tears and never goes backwards.
final class ProgressAccounting {
    private let lock = NSLock()
    private let totalBytes: UInt64
    private let progress: ((Double) -> Void)?
    private var doneBytes: UInt64
    private var inflightBytes: [URL: Int64] = [:]
    private var lastReportedBytes: UInt64

    init(doneBytes: UInt64, totalBytes: UInt64, progress: ((Double) -> Void)?) {
        self.doneBytes = doneBytes
        self.totalBytes = max(totalBytes, 1)
        self.progress = progress
        self.lastReportedBytes = doneBytes
    }

    /// The initial position: already-installed files' bytes, reported once so a retried
    /// plan starts at (or above) the last reported value.
    func seedInstalled() {
        guard doneBytes > 0 else { return }
        report(doneBytes)
    }

    /// The plan finished: report exactly 100% once.
    func markAllDone() {
        maybeReport(totalBytes)
    }

    func update(url: URL, bytes: Int64) {
        lock.lock()
        inflightBytes[url] = bytes
        let done = doneBytes + UInt64(max(0, inflightBytes.values.reduce(0, +)))
        lock.unlock()
        maybeReport(done)
    }

    /// A file finished: its bytes move from in-flight to done, so it is never counted
    /// twice.
    func fileCompleted(url: URL, bytes: UInt64) {
        lock.lock()
        inflightBytes.removeValue(forKey: url)
        doneBytes += bytes
        let done = doneBytes
        lock.unlock()
        maybeReport(done)
    }

    private func maybeReport(_ done: UInt64) {
        // Compare-and-set in ONE lock section: the session thread and the fetch loop can
        // both report, and an older value must never win.
        let fire: Bool = lock.withLock {
            guard done > lastReportedBytes else { return false }
            lastReportedBytes = done
            return true
        }
        // Clamped at the source: a retry race must never move the line past 100%.
        if fire { progress?(min(1, Double(done) / Double(totalBytes))) }
    }

    private func report(_ done: UInt64) {
        maybeReport(done)
    }
}

enum ModelError: Error {
    case hashMismatch
    case downloadFailed
    case planBuildFailed
    /// The server answered with a non-2xx status; the body was never a model file.
    case httpStatus(Int)
    /// Voice start while the model is not yet disk-verified Ready. Distinct from
    /// `downloadFailed`: during a normal onboarding download this is the expected
    /// transient state ("getting voice ready"), not an error the user must retry.
    case voiceNotReady
    case rangeNotSatisfiable
}

// MARK: - plan execution (launch scheduler)

/// Bridges the plan executor's shape onto `download(files:progress:to:)`. The launch plan
/// installs into the shared model root; each plan file's name is its destination path
/// relative to that root (the backend's subdirectory + filename).
extension ModelDownloader: ModelDownloadPlanExecuting {
    func download(
        files: [ModelDownloadPlan.File],
        progress: ((Double) -> Void)?
    ) async -> Result<Void, Error> {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!.appendingPathComponent("Auris/Models", isDirectory: true)
        return await download(files: files, progress: progress, to: root)
    }
}
