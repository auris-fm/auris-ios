import Foundation
import PocketCastsUtils

/// Downloads the plan's model assets: each file is fetched through the file transport (the
/// background session, which keeps a transfer alive while the app is suspended), SHA-256
/// verified against its pin, and installed with an atomic move into the plan's directory.
final class ModelDownloader {

    /// The transfer used by `download(files:progress:to:)`.
    private let fileTransport: ModelFileTransport?

    init(transport: ModelFileTransport? = nil) {
        self.fileTransport = transport
    }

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

    /// Fetches `file` into a verified temporary file. A checksum mismatch is one
    /// discarded fetch and one whole-file refetch — a resume can succeed and still be
    /// wrong (the server's resource moved, so the cached prefix and the resumed suffix
    /// came from different versions of the file); any second mismatch is a genuinely
    /// corrupt transfer. Returns nil for a still-corrupt transfer; throws when the
    /// refetch itself fails (the caller keeps the real network error), and when the
    /// temp can't be read to hash it — a read error is not a mismatch, so the temp is
    /// dropped and no refetch is attempted; the plan's retry fetches the file afresh.
    private func fetchVerified(
        file: ModelDownloadPlan.File,
        at fetched: URL,
        transport: ModelFileTransport,
        retriedWhole: inout Set<String>
    ) async throws -> URL? {
        guard let firstHash = ModelVerifier.streamedSHA256(of: fetched) else {
            try? FileManager.default.removeItem(at: fetched)
            throw ModelError.unreadableFile
        }
        if firstHash == file.sha256 { return fetched }
        try? FileManager.default.removeItem(at: fetched)
        guard !retriedWhole.contains(file.name) else { return nil }
        retriedWhole.insert(file.name)
        FileLog.shared.addMessage("[ModelDownloader] \(file.name) failed its checksum; fetching it whole")
        let fresh = try await transport.fetchToTemporary(url: file.url)
        guard let secondHash = ModelVerifier.streamedSHA256(of: fresh) else {
            try? FileManager.default.removeItem(at: fresh)
            throw ModelError.unreadableFile
        }
        guard secondHash == file.sha256 else {
            try? FileManager.default.removeItem(at: fresh)
            return nil
        }
        return fresh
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
        // Byte-weighted progress: each completed file advances the fraction by its declared
        // share of the total. Completed files are skipped, so a retried plan resumes at its
        // true position and the fraction never goes back.
        let totalBytes = max(files.reduce(0) { $0 + $1.bytes }, 1)
        let alreadyThere: Set<String> = Set(
            files.filter { file in
                let candidate = directory.appendingPathComponent(file.name)
                guard FileManager.default.fileExists(atPath: candidate.path) else { return false }
                return ModelVerifier.isReady(fileAt: candidate, expectedSHA256: file.sha256)
            }.map(\.name)
        )
        // Files whose fetched bytes failed the checksum and were re-fetched whole once.
        var retriedWhole: Set<String> = []
        var doneBytes: UInt64 = files
            .filter { alreadyThere.contains($0.name) }
            .reduce(0) { $0 + $1.bytes }
        // Byte-weighted, not per-file: the in-flight file's received bytes count too, so
        // a 239 MB file moves the line during its download, not only at completion. A
        // retried plan starts at its true position — the bytes already on disk count
        // toward the fraction and the start value is reported once up front. The handler
        // fires on the transport's session thread; the accounting is lock-guarded and only
        // ever reports forward (a relaunch adopts a task whose delta restarted at zero —
        // that must not move the line backwards).
        let accounting = ProgressAccounting(doneBytes: doneBytes, totalBytes: totalBytes, progress: progress)
        transport.bytesProgressHandler = { url, bytes in
            accounting.update(url: url, bytes: bytes)
        }
        defer { transport.bytesProgressHandler = nil }
        accounting.seedInstalled()
        let adopted = await transport.adoptInFlightTasks(matching: files.map(\.url))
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
                    // One download path: the background session. A transfer that fails
                    // in this process hands back resume data on its error; the transport
                    // keeps it and the next fetch of this URL resumes with
                    // `downloadTask(withResumeData:)`. No resume data means that file
                    // starts over.
                    tmp = try await transport.fetchToTemporary(url: file.url)
                }
                let finalURL = directory.appendingPathComponent(file.name)
                let verified: URL?
                if file.sha256.isEmpty {
                    verified = tmp
                } else {
                    do {
                        verified = try await fetchVerified(file: file, at: tmp, transport: transport,
                                                           retriedWhole: &retriedWhole)
                    } catch {
                        return .failure(error)
                    }
                }
                guard let tmp = verified else { return .failure(ModelError.downloadFailed) }
                do {
                    try install(tmp, at: finalURL)
                } catch {
                    // A verified temp is useless once its install failed: drop it rather
                    // than leaving it behind in tmp.
                    try? FileManager.default.removeItem(at: tmp)
                    return .failure(error)
                }
                if !file.sha256.isEmpty {
                    ModelVerifier.writeMarker(finalURL, sha256: file.sha256)
                }
                // Counted only once the bytes are verified and in place: a file still
                // hashing is not done, and a hash failure that triggers a whole refetch
                // must not have been counted already (it would be counted twice).
                accounting.fileCompleted(url: file.url, bytes: file.bytes)
            } catch {
                return .failure(error)
            }
        }
        accounting.markAllDone()
        return .success(())
    }

    /// Installs a verified temp file at its plan destination: creates the destination's
    /// parent (plan files are named "subdir/file" under the root, and a fresh root has no
    /// subdirectories yet), drops a stale destination, and moves the temp into place.
    private func install(_ tmp: URL, at finalURL: URL) throws {
        try FileManager.default.createDirectory(
            at: finalURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: finalURL.path) {
            try FileManager.default.removeItem(at: finalURL)
        }
        try FileManager.default.moveItem(at: tmp, to: finalURL)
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
    /// The fetched temp could not be read to hash it — not a checksum mismatch: the temp is
    /// dropped and no whole-refetch is attempted.
    case unreadableFile
    /// The server answered with a non-2xx status; the body was never a model file.
    case httpStatus(Int)
    /// Voice start while the model is not yet disk-verified Ready. Distinct from
    /// `downloadFailed`: during a normal onboarding download this is the expected
    /// transient state ("getting voice ready"), not an error the user must retry.
    case voiceNotReady
}



// MARK: - plan execution (launch scheduler)

/// The plan executor the launch scheduler drives: `download(files:progress:to:)` above is
/// the conformance — the scheduler names the directory (its storage dir), and each plan
/// file's name is its destination path relative to it (the backend's subdirectory + filename).
extension ModelDownloader: ModelDownloadPlanExecuting {}
