import Foundation
import PocketCastsUtils

/// ONE actor owning the whole model lifecycle: load admission, the single
/// install writer, delete, and the join/settle ordering with the engine
/// actor. `TtsModelManager` is its file and network helper — never a second
/// owner. Delete closes admission, joins the writer, releases the resident
/// model through the engine actor (settled), and only then removes bytes.
actor TtsModelLifecycle {
    private var closed = false
    /// Lock-backed mirror of `closed` for non-actor readers (the manager's
    /// directory provider refuses to resolve files while a delete runs).
    private nonisolated(unsafe) var closedMirror = false
    private nonisolated(unsafe) let closedLock = NSLock()

    /// The install writer. Held until its terminal settle is JOINED —
    /// never cleared earlier, so a successor joins a revoked flight instead
    /// of racing the old writer's staging.
    private var writer: TtsModelManager.InFlightBox?

    /// File/network helper.
    private unowned let manager: TtsModelManager
    /// The engine-actor release path: awaited by delete BEFORE bytes move.
    private var releaseEngine: (@Sendable () async -> Void)?

    init(manager: TtsModelManager) {
        self.manager = manager
    }

    private func setClosed(_ value: Bool) {
        closed = value
        closedLock.lock()
        closedMirror = value
        closedLock.unlock()
    }

    nonisolated var loadAdmissionOpen: Bool {
        closedLock.lock(); defer { closedLock.unlock() }
        return !closedMirror
    }

    /// Called by the assembly once the routing engine exists.
    func setReleaseEngine(_ hook: @escaping @Sendable () async -> Void) {
        releaseEngine = hook
    }

    /// Single install: overlapping callers join ONE writer and inherit its
    /// outcome (`installed | revoked | failed`).
    func install() async -> TtsInstallOutcome {
        if closed { return .revoked }
        if await manager.isSupertonicModelReadyAsync() { return .installed }
        if let existing = writer {
            return await existing.task.value
        }
        guard let box = await manager.startInstallWriter() else {
            // The helper found the release already verified on disk.
            return .installed
        }
        writer = box
        let outcome = await box.task.value
        // Clear the writer ONLY after its terminal settle was observed.
        await manager.clearWriterIfCurrent(box: box)
        if writer === box { writer = nil }
        return outcome
    }

    /// One lifecycle operation: closes admission, revokes + JOINS the
    /// writer, releases the resident model through the engine actor
    /// (settled), then removes the bytes. Returns only after deletion is
    /// complete; no write can land after it.
    func delete() async {
        setClosed(true)
        defer { setClosed(false) }
        let joined = writer
        // Revoke the writer's asset loop and commit (epoch bump in the
        // helper) — the writer stays held until joined below.
        await manager.revokeInstallWriter()
        if let joined {
            _ = await joined.task.value
            await manager.clearWriterIfCurrent(box: joined)
            if writer === joined { writer = nil }
        }
        // Release through the engine actor and settle.
        await releaseEngine?()
        // Bytes move last, and this await covers removal + state settle.
        await manager.removeReleaseAndSettle()
    }
}
