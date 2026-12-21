import Foundation

/// The contribution queue: one folder per recording, and nothing else.
///
/// Folders are the only state. There is no index, ledger, ownership lock, recovery pass or counter —
/// each recording is `audio.wav` plus `metadata.json` in its own directory. A recording is written
/// under a temporary name and published with a single rename, so a half-written entry is never
/// visible as ready. Anything still under a temporary name at startup is deleted.
///
/// The queue is deliberately small and boring: its job is to hold bytes that the uploader will offer,
/// and to delete them on exactly the conditions the spec lists — never to decide questions of its own.
///
/// It is an actor because three unrelated callers touch it: the collector publishes, the uploader
/// drains and deletes, and Settings and the consent-loss handler purge. Without serialization two
/// of them interleave inside a write or a listing — and a publish that removed temp folders as it
/// went could delete another publish's staging folder mid-flight.
actor VoiceSharingQueue {

    /// Recordings older than this are deleted without sending.
    static let maximumAge: TimeInterval = 7 * 24 * 60 * 60
    /// The same bound under the name the retention controls use.
    static var maxEntryAge: TimeInterval { maximumAge }

    /// Prefixes for the two temporary shapes; both are removed at startup.
    private static let writingPrefix = ".writing-"
    private static let stagedMetadata = ".metadata-"
    /// The recording's creation instant, written with the folder and published by the same rename.
    private static let creationFile = "created.at"

    /// Injected staging layout. A control uses it to force a REAL write failure
    /// (a staged file's parent is a regular file) instead of poking a knob into
    /// production behaviour. Production always uses `defaultStaging`.
    typealias StagingLayout = (_ root: URL, _ stagingName: String) -> URL
    static let defaultStaging: StagingLayout = { root, stagingName in
        root.appendingPathComponent(stagingName, isDirectory: true)
    }

    private let root: URL
    private let fileManager: FileManager
    private let now: () -> Date
    private let log: (String) -> Void
    /// THE DAILY KEEP LIMIT's two halves, asked inside the actor-isolated publish
    /// section, so check -> write -> charge is serialized per queue: a slot is
    /// consumed ONLY by a successful publication (a failed write never charges),
    /// and draining the queue never restores one. Production wires these to the
    /// enrollment store's per-account counter; tests inject their own.
    private let localDay: () -> String
    /// Both halves are asked for ONE account — the capture's — taken once before the admission and
    /// carried through to the charge. Reading the account scope twice would let an account switch in
    /// between spend one account's slot on another's recording.
    private let canKeep: (_ account: String, _ day: String) -> Bool
    private let chargeKeep: (_ account: String, _ day: String) -> Bool
    /// The account a publication is attributed to when the caller states no other.
    private let accountForPublication: () -> String
    /// WHO OWNS THE STORE right now. A publication carries the account its CAPTURE was admitted
    /// under; that identity is checked against this, inside the actor, before anything is written —
    /// with only bytes crossing the hop, an event admitted under one account could otherwise
    /// publish under another's ownership. An empty answer means "no ownership model" (tests).
    private let ownerForPublication: () -> String
    /// The KEEP CONDITIONS for a recording already held in the queue, asked against its
    /// ENCODED parts. Production supplies the rule the collector applies to a segment;
    /// tests inject their own.
    private let admit: (_ wav: Data, _ metadata: Data) -> Bool
    /// Where a publication stages; production uses the folder beside the final one.
    private let stagingLayout: StagingLayout

    /// Entries currently in their backoff window. Kept in memory only: a restart simply tries again,
    /// which is what the spec asks for and removes the durable not-before bookkeeping entirely.
    private var retryAfter: [String: Date] = [:]

    init(
        root: URL,
        fileManager: FileManager = .default,
        now: @escaping () -> Date = Date.init,
        localDay: @escaping () -> String = { "" },
        canKeep: @escaping (_ account: String, _ day: String) -> Bool = { _, _ in true },
        /// Returns whether the charge was accepted: a provider whose account has changed since the
        /// admission refuses it (returns `false`), which turns the publication into a drop.
        chargeKeep: @escaping (_ account: String, _ day: String) -> Bool = { _, _ in true },
        /// The account a publication is attributed to when the caller states none.
        accountForPublication: @escaping () -> String = { "" },
        /// The account that owns the store now, validated inside `publish`.
        ownerForPublication: @escaping () -> String = { "" },
        admit: @escaping (_ wav: Data, _ metadata: Data) -> Bool = { _, _ in true },
        stagingLayout: @escaping StagingLayout = VoiceSharingQueue.defaultStaging,
        log: @escaping (String) -> Void = { _ in }
    ) {
        self.root = root
        self.fileManager = fileManager
        self.now = now
        self.localDay = localDay
        self.canKeep = canKeep
        self.chargeKeep = chargeKeep
        self.accountForPublication = accountForPublication
        self.ownerForPublication = ownerForPublication
        self.admit = admit
        self.stagingLayout = stagingLayout
        self.log = log
    }

    /// The production queue location, beside the app's other application support data.
    static func defaultRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("VoiceContributions", isDirectory: true)
    }

    // MARK: Publication

    /// Publishes one recording. Returns the entry name on success, `nil` when the queue is full or the
    /// write failed — in both cases the recording is dropped and the drop logged, per the spec.
    ///
    /// The caller supplies already-encoded bytes; the queue never invents or validates content beyond
    /// what it needs to write a folder atomically.
    @discardableResult
    func publish(audio: Data, metadata: Data, name: String = UUID().uuidString,
                 captureOwner: String? = nil) -> String? {
        createRootIfNeeded()

        // OWNERSHIP FIRST. The capture's account rides across the hop WITH the bytes and is checked
        // against whoever owns the store now: an event admitted under one account and published
        // after another took over belongs to neither.
        let captureAccount = captureOwner ?? accountForPublication()
        let owner = ownerForPublication()
        guard owner.isEmpty || captureAccount == owner else {
            log("drop reason=stale-ownership name=\(name)")
            return nil
        }

        // THE DAILY KEEP LIMIT — check, write, charge, all inside this
        // actor-isolated section, so overlapping publications serialize: at 19
        // kept, at most ONE more is written and charged. The slot is consumed
        // only AFTER the rename succeeds; a failed write leaves the count alone,
        // so the next valid clip can still take that slot.
        // The account is fixed ONCE and carried: check and charge are for this account, no other.
        let account = captureAccount
        let day = localDay()
        guard canKeep(account, day) else {
            log("drop reason=daily-keep-limit-reached name=\(name)")
            return nil
        }

        let staging = stagingLayout(root, Self.writingPrefix + name)
        let final = root.appendingPathComponent(name, isDirectory: true)
        do {
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            try audio.write(to: staging.appendingPathComponent("audio.wav"), options: .atomic)
            // Metadata goes in last and under its own temporary name: its rename is the publish.
            let stagedMetadataURL = staging.appendingPathComponent(Self.stagedMetadata + "metadata.json")
            try metadata.write(to: stagedMetadataURL, options: .atomic)
            try fileManager.moveItem(at: stagedMetadataURL,
                                     to: staging.appendingPathComponent("metadata.json"))
            // The recording's age is stamped by the queue's own clock, so the bound is measured
            // against the same time source every read uses rather than the file system's.
            try String(Self.creationStamp(for: now())).write(
                to: staging.appendingPathComponent(Self.creationFile),
                atomically: true, encoding: .utf8)
            // ONE rename publishes the whole folder. The rename comes FIRST and the charge
            // SECOND: a name already taken on disk fails here, and a publication that never
            // reached disk must not consume one of the day's twenty.
            // Ownership is re-read at the last moment: it can change while the folder is written,
            // and nothing may be published on an account that has since lost it.
            let ownerNow = ownerForPublication()
            guard ownerNow.isEmpty || captureAccount == ownerNow else {
                log("drop reason=stale-ownership name=\(name)")
                try? fileManager.removeItem(at: staging)
                return nil
            }
            try fileManager.moveItem(at: staging, to: final)
            guard chargeKeep(account, day) else {
                // The account changed under the write. The recording belongs to an account that is
                // no longer the store's owner, so it is withdrawn again rather than left for an
                // uploader to send on someone else's authority.
                log("drop reason=stale-account name=\(name)")
                try? fileManager.removeItem(at: final)
                return nil
            }
            return name
        } catch {
            log("drop reason=write-failed name=\(name)")
            try? fileManager.removeItem(at: staging)
            return nil
        }
    }

    // MARK: Inspection

    /// Every published recording, oldest first by creation date.
    func entries() -> [Entry] {
        guard let names = try? fileManager.contentsOfDirectory(atPath: root.path) else { return [] }
        return names
            .filter { !$0.hasPrefix(".") }
            .compactMap { name -> Entry? in
                let url = root.appendingPathComponent(name, isDirectory: true)
                guard let created = creationDate(of: url) else { return nil }
                return Entry(name: name, url: url, createdAt: created)
            }
            .sorted { $0.createdAt < $1.createdAt }
    }

    func count() -> Int { entries().count }

    /// The gate every RETURNED entry passes: an entry is only ever offered for upload if its
    /// audio still satisfies the keep conditions. This covers recordings written by an older
    /// build (a legacy queue folder is just a folder), so a clip the current rules would never
    /// keep is deleted here rather than uploaded. Returns the entries that may be offered.
    ///
    /// A recording that is still being written has no readable audio yet, so it is not offered
    /// and NOT deleted: absence of a file is not a verdict about its content.
    private func admitKept(_ entries: [Entry]) -> [Entry] {
        var kept: [Entry] = []
        for entry in entries {
            guard let audio = try? Data(contentsOf: entry.audioURL) else { continue }
            guard let metadata = try? Data(contentsOf: entry.metadataURL) else { continue }
            if admit(audio, metadata) {
                kept.append(entry)
            } else {
                log("delete reason=not-keepable name=\(entry.name)")
                delete(entry, reason: "not-keepable")
            }
        }
        return kept
    }

    /// Whether the queue folder can be read at all. A count alone cannot tell "no recordings" from
    /// "could not look", and the surface must not report an unreadable device as an empty one.
    var isReadable: Bool {
        (try? fileManager.contentsOfDirectory(atPath: root.path)) != nil
    }


    /// Seconds until the earliest entry leaves its backoff window, or nil when nothing is waiting.
    /// The trigger arms ONE wake from this, so a retry happens when it is due rather than only when
    /// some unrelated event happens to nudge the app.
    func secondsUntilNextRetry() -> TimeInterval? {
        let current = now()
        let waiting = retryAfter.values.filter { $0 > current }
        guard let earliest = waiting.min() else { return nil }
        return max(0, earliest.timeIntervalSince(current))
    }

    /// Entries the uploader may offer now: not expired, not inside a backoff window.
    ///
    /// Expired recordings are not returned because they are deleted, which is a different action from
    /// being skipped — the caller must be able to tell "nothing to do" from "this was removed".
    func dueEntries() -> [Entry] {
        let cutoff = now().addingTimeInterval(-Self.maximumAge)
        let current = now()
        var due: [Entry] = []
        for entry in entries() {
            if entry.createdAt < cutoff {
                delete(entry, reason: "expired")
                continue
            }
            if let until = retryAfter[entry.name], until > current { continue }
            due.append(entry)
        }
        return admitKept(due)
    }

    // MARK: Deletion

    /// Deletes one recording. Every call logs its reason; the spec's list of reasons is exhaustive.
    ///
    /// A removal that fails is logged and reported, not swallowed: the caller must know the folder
    /// is still there so it never treats the recording as gone. The next drain tries again.
    func delete(_ entry: Entry, reason: String) {
        do {
            try fileManager.removeItem(at: entry.url)
            log("delete reason=\(reason) name=\(entry.name)")
        } catch {
            log("delete-failed reason=\(reason) name=\(entry.name)")
        }
        retryAfter[entry.name] = nil
    }

    /// Deletes every recording, keeping the queue folder itself. Returns how many were removed, so
    /// the caller can report the size of what it purged rather than only that it tried.
    @discardableResult
    func deleteAll(reason: String) -> Int {
        let all = entries()
        for entry in all { delete(entry, reason: reason) }
        return all.count
    }

    /// Records that an entry should not be offered again until `date`. Memory-only by design.
    func deferUntil(_ date: Date, entry: Entry) {
        retryAfter[entry.name] = date
    }

    // MARK: Housekeeping

    /// Removes anything left under a temporary name. Called at startup: a process that died mid-write
    /// leaves only temporary entries, which are never published and so are never valid recordings.
    func removeTemporaryEntries() {
        guard let names = try? fileManager.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where name.hasPrefix(Self.writingPrefix) {
            try? fileManager.removeItem(at: root.appendingPathComponent(name, isDirectory: true))
            log("delete reason=incomplete-write name=\(name)")
        }
    }

    private func createRootIfNeeded() {
        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func creationDate(of url: URL) -> Date? {
        if let text = try? String(contentsOf: url.appendingPathComponent(Self.creationFile),
                                  encoding: .utf8),
           let stamp = TimeInterval(text) {
            return Date(timeIntervalSince1970: stamp)
        }
        // A folder written before the stamp existed falls back to the file system's own date.
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return values?.creationDate ?? values?.contentModificationDate
    }

    static func creationStamp(for date: Date) -> TimeInterval { date.timeIntervalSince1970 }

    struct Entry: Equatable {
        let name: String
        let url: URL
        let createdAt: Date

        var audioURL: URL { url.appendingPathComponent("audio.wav") }
        var metadataURL: URL { url.appendingPathComponent("metadata.json") }
    }
}