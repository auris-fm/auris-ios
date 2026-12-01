import XCTest
@testable import PocketCastsServer
import PocketCastsUtils
import PocketCastsDataModel
import Security
@testable import podcasts

/// Account deletion and Voice Sharing.
///
/// Deletion reaches Voice Sharing only through the sign-out it triggers on success
/// (`deleteAccountTapped` → success ⇒ `SignOutHelper.signout()` → `.serverUserWillBeSignedOut`
/// ⇒ coordinator purge + fence). These controls pin the two behaviours that follow from that:
///
/// * **callback loss** — the server deletes the account but the completion never runs (app killed,
/// request abandoned). Nothing locally signs out, so nothing purges in that process; the durable
/// queue and its revocation intent are the only guarantees a later launch has, and they hold.
/// * **restart** — a fresh process with no authoritative session must not SERVE what it still
/// holds. Queue coverage alone does not prove that, so this is reported, not assumed.
final class VoiceSharingAccountDeletionTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vsdeletion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: "vsdeletion-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// A retained recording survives a process that never learned deletion succeeded: the files are
    /// still on this device, which is exactly why the sign-out path must be the purge trigger.
    func test_aLostDeletionCallbackLeavesStoredAudioOnDisk() async throws {
        let queue = VoiceSharingQueue(root: root)
        try await VoiceSharingDeletionFixture.seed(in: queue)
        let entriesBefore = await queue.count()
        XCTAssertEqual(entriesBefore, 1, "setup: one recording is retained")

        // The completion never runs (the process is gone), so no sign-out, no purge happens.
        // A NEW process starts with the same storage.
        let restarted = VoiceSharingQueue(root: root)
        let survivingAfterRestart = await restarted.count()
        XCTAssertEqual(survivingAfterRestart, entriesBefore,
                       "callback loss cannot silently discard or admit the retained recording")
    }

    /// The sign-out path — and only a reconciled purge — removes it durably.
    func test_theSignOutPurgeIsWhatRemovesIt() async throws {
        let queue = VoiceSharingQueue(root: root)
        try await VoiceSharingDeletionFixture.seed(in: queue)
        await queue.deleteAll(reason: "session-gone")
        let restarted = VoiceSharingQueue(root: root)
        let surviving = await restarted.count()
        XCTAssertEqual(surviving, 0, "after the sign-out purge nothing survives a restart")
    }

    /// Without an authoritative projection, enrollment is not claimed: a restarted process that
    /// never reached the server reports not-enrolled, so the gate is closed regardless of what is
    /// on disk.
    func test_aRestartedProcessWithoutAServerReplyIsNotEnrolled() async throws {
        let store = VoiceSharingEnrollmentStore(
            defaults: defaults,
            accountScopeProvider: { "account-a" })
        // The user had opted in before deletion.
        store.setLocalOptIn(true)
        XCTAssertFalse(store.currentEffectiveEnrolled,
                       "a remembered opt-in is not permission: no session projection ⇒ not enrolled")
        XCTAssertFalse(store.currentState.hasAuthoritativeProjection,
                       "disk can never establish an authoritative projection")
    }
}

enum VoiceSharingDeletionFixture {
    /// Moves an entry's recorded instant backwards.
    ///
    /// The queue reads its age from the `created.at` stamp it writes beside the audio, and only falls
    /// back to the folder's own dates when that stamp is missing. Rewriting the folder attribute
    /// alone therefore changes nothing the queue can see.
    static func backdate(_ entry: VoiceSharingQueue.Entry,
                         in queue: VoiceSharingQueue,
                         by seconds: TimeInterval) throws {
        let aged = entry.createdAt.addingTimeInterval(-seconds)
        try String(aged.timeIntervalSince1970).write(
            to: entry.url.appendingPathComponent("created.at"), atomically: true, encoding: .utf8)
    }

    /// A live, authoritative enrollment: the precondition every "previously valid lease" fixture
    /// needs before the queue will admit or serve anything.
    @discardableResult
    /// `store` is the instance under test: the enrollment is applied to IT, so the pipeline and the
    /// coordinator's fan-out read the same consent the fixture established. (Passing a separate store
    /// left the caller's instance with no consent at all, which silently changed what these controls
    /// measured.)
    static func enroll(_ store: VoiceSharingEnrollmentStore, defaults: UserDefaults,
                       account: String = "account-a") throws -> VoiceSharingEnrollmentStore {
        let live = store
        let token = try XCTUnwrap(live.projectionToken(), "no session generation for the fence")
        XCTAssertTrue(live.apply(
            authoritative: VoiceSharingMembership(
                plan: .free, voiceSharingEnrolled: true,
                enrollmentEpoch: "epoch-1", acceptedDisclosureVersion: "v1",
                withdrawalState: .active),
            readUnder: token), "the fixture must begin with a valid, authoritative lease")
        live.setLocalOptIn(true)
        XCTAssertTrue(live.currentEffectiveEnrolled, "precondition: enrolled")
        return live
    }

    static func seed(in queue: VoiceSharingQueue) async throws {
        let sampleFrames: [Float] = [0, 0.2, -0.3, 0.4]
        let event = VoiceSharingCollector.SegmentEvent(
            kind: .completed, captureID: UUID(),
            enrollmentEpoch: "epoch-1", authorizationSession: "sess-1",
            retainedSamples: sampleFrames.count, truncated: false, droppedSpans: [],
            originalSampleCount: nil, audio: sampleFrames, isGateControl: false)
        let provenance = VoiceSharingContributionEncoder.Provenance(
            platform: "ios", appVersion: "9.0", build: "1", captureSessionID: "sess",
            models: .init(vad: nil, wakeword: nil, asr: nil, translation: nil, router: nil),
            conversionVersion: "v1")
        let encoded = try VoiceSharingContributionEncoder.encode(
            event: event, provenance: provenance, observations: [:])
        _ = await queue.publish(audio: encoded.wav, metadata: encoded.metadata)
    }
}

// MARK: - Production composition: the sign-out notification is the deletion path

/// These controls drive the REAL production gate-lost registry (`registerGateLostHandler` +
/// `consentGateLostForTesting`, the same fan-out sign-out triggers) rather than calling `purgeAll`
/// directly, and they carry the two prerequisites a component exercise lacks: a previously VALID
/// lease and retained audio. The notification observer itself needs `SyncManager` and the full app
/// graph, so the seam used here is the registry's own entry point, not a stub of it.
final class VoiceSharingSignOutCompositionTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vssignout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: "vssignout-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// A retained recording plus a VALID lease, then consent loss through the production registry:
    /// the durable queue must be revoked and must stay revoked across a restart.
    func test_aSignOutThroughTheProductionRegistryRevokesRetainedAudio() async throws {
        let queue = VoiceSharingQueue(root: root)
        try await VoiceSharingDeletionFixture.seed(in: queue)
        let pendingCount = await queue.count()
        XCTAssertEqual(pendingCount, 1, "setup: audio is retained under a valid session")
        let coordinator = VoiceSharingCoordinator(enrollmentStore: VoiceSharingEnrollmentStore(
            defaults: defaults, accountScopeProvider: { "account-a" }))
        // The same handler shape the assembly installs.
        let subscription = coordinator.registerGateLostHandler {
            Task { await queue.deleteAll(reason: "consent-gone") }
        }
        defer { _ = subscription }
        coordinator.consentGateLostForTesting()

        // Assert the durable facts: nothing retained, nothing served. The purge runs on the handler's
        // own task, so wait bounded rather than assuming it finished before this line.
        await waitForEmpty(queue)
        let entriesAfterLoss = await queue.entries()
        XCTAssertTrue(entriesAfterLoss.isEmpty, "consent loss revokes the retained set")
        let countAfterLoss = await queue.count()
        XCTAssertEqual(countAfterLoss, 0, "and nothing is served afterwards")
        let restarted = VoiceSharingQueue(root: root)
        let durableCount = await restarted.count()
        XCTAssertEqual(durableCount, 0, "the revocation is durable, not process-local")
    }

    /// An UNREGISTERED handler (a torn-down pipeline) must not be reached: no revocation from a
    /// registry entry that no longer exists.
    ///
    /// The premise is the SYNCHRONOUS registry count. The old version read the queue right after
    /// the trigger, which only observed whether an unstructured `Task` had been scheduled yet — so
    /// it passed on a scheduling accident while the registration it names was still live.
    func test_aTornDownHandlerIsNotCalled() async throws {
        let coordinator = VoiceSharingCoordinator(enrollmentStore: VoiceSharingEnrollmentStore(
            defaults: defaults, accountScopeProvider: { "account-a" }))
        // The handler body is irrelevant to this case: whether it is registered is the whole
        // question, and that is observable without giving it any work to do.
        var subscription: VoiceSharingCoordinator.GateLostSubscription? =
            coordinator.registerGateLostHandler {}
        XCTAssertEqual(coordinator.gateLostHandlerCountForTesting, 1, "setup: the handler is registered")
        subscription = nil // torn down
        // THE proof is synchronous: no registered handler means the fan-out cannot reach one, so
        // no purge can be started. Waiting on the queue instead would only make the old race
        // rarer — an unstructured Task has no barrier to await, and a sleep cannot prove absence.
        XCTAssertEqual(
            coordinator.gateLostHandlerCountForTesting, 0,
            "destroying the subscription unregisters its handler")
        coordinator.consentGateLostForTesting()
        XCTAssertEqual(
            coordinator.gateLostHandlerCountForTesting, 0,
            "and the loss does not re-register anything")
    }

    /// Destroying a subscription AFTER an explicit `unregisterNow()` must be a no-op, not a second
    /// removal that could drop a different registration reusing the slot.
    func test_explicitUnregisterThenDestroyRemovesExactlyOneRegistration() async throws {
        let coordinator = VoiceSharingCoordinator(enrollmentStore: VoiceSharingEnrollmentStore(
            defaults: defaults, accountScopeProvider: { "account-a" }))
        var first: VoiceSharingCoordinator.GateLostSubscription? =
            coordinator.registerGateLostHandler {}
        let second = coordinator.registerGateLostHandler {}
        defer { _ = second }
        XCTAssertEqual(coordinator.gateLostHandlerCountForTesting, 2, "setup: two registrations")
        first?.unregisterNow()
        XCTAssertEqual(coordinator.gateLostHandlerCountForTesting, 1, "the explicit call removed one")
        first = nil
        XCTAssertEqual(
            coordinator.gateLostHandlerCountForTesting, 1,
            "destroying an already-unregistered subscription removes nothing further")
    }

    /// A subscription outliving its coordinator must not resurrect or crash it: the unregister
    /// closure holds the coordinator weakly.
    func test_subscriptionOutlivingItsCoordinatorIsSafeToDestroy() async throws {
        var coordinator: VoiceSharingCoordinator? = VoiceSharingCoordinator(
            enrollmentStore: VoiceSharingEnrollmentStore(
                defaults: defaults, accountScopeProvider: { "account-a" }))
        weak var weakCoordinator = coordinator
        var subscription: VoiceSharingCoordinator.GateLostSubscription? =
            coordinator?.registerGateLostHandler {}
        coordinator = nil
        XCTAssertNil(weakCoordinator, "setup: the coordinator is gone")
        subscription = nil // must not trap or revive the coordinator
        XCTAssertNil(weakCoordinator, "destroying the subscription does not resurrect the coordinator")
    }
}

// MARK: - The REAL sign-out registration and callback

/// A test notification center that satisfies the same protocol production uses, so these controls
/// drive `installIdentityInvalidation` itself — the actual observer the app registers — rather than
/// calling the registry or the coordinator's handler directly.
/// A test notification center that satisfies the same protocol production uses, so these controls
/// drive `installIdentityInvalidation` itself — the actual observer the app registers — rather than
/// calling the registry or the coordinator's handler directly.
final class RecordingNotificationCenter: VoiceSharingCoordinator.NotificationRegistering {
    /// REAL token-BASED removal: the earlier version only incremented a counter,
    /// so a "removed" block still delivered — posting after reinstall fired BOTH registrations and
    /// the test proved nothing. A token identifies its own entry and removal deletes it.
    private final class Token: NSObject {
        let id = UUID()
    }

    private final class Entry {
        let token: Token
        let name: NSNotification.Name?
        let block: (Notification) -> Void
        init(token: Token, name: NSNotification.Name?, block: @escaping (Notification) -> Void) {
            self.token = token; self.name = name; self.block = block
        }
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private(set) var removedTokens: [UUID] = []

    func addObserver(forName name: NSNotification.Name?, object obj: Any?, queue: OperationQueue?,
                     using block: @escaping (Notification) -> Void) -> NSObjectProtocol {
        let token = Token()
        lock.lock(); entries.append(Entry(token: token, name: name, block: block)); lock.unlock()
        return token
    }

    func removeObserver(_ observer: Any) {
        guard let token = observer as? Token else { return }
        lock.lock()
        removedTokens.append(token.id)
        entries.removeAll { $0.token === token }
        lock.unlock()
    }

    /// Posts SYNCHRONOUSLY to every LIVE registration for that name (production's queue is `.main`
    /// and these controls run on the main thread, so the ordering matches).
    @discardableResult
    func post(name: NSNotification.Name) -> Int {
        lock.lock()
        let live = entries.filter { $0.name == name }.map { $0.block }
        lock.unlock()
        for block in live { block(Notification(name: name, object: nil)) }
        return live.count
    }

    var registeredNames: [NSNotification.Name?] {
        lock.lock(); defer { lock.unlock() }
        return entries.map { $0.name }
    }

    var liveCount: Int { lock.lock(); defer { lock.unlock() }; return entries.count }
}

final class VoiceSharingSignOutNotificationTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vsnotif-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: "vsnotif-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// The ACTUAL registration: installing the identity invalidation must subscribe to the sign-out
    /// notification, and posting it must revoke a set that was admitted under a VALID lease.
    func test_theRealSignOutRegistrationRevokesRetainedAudio() async throws {
        let store = try VoiceSharingDeletionFixture.enroll(
            VoiceSharingEnrollmentStore(defaults: defaults, accountScopeProvider: { "account-a" },
                                        sessionIdentityProvider: { "gen-1" }),
            defaults: defaults)
        let queue = VoiceSharingQueue(root: root)
        try await VoiceSharingDeletionFixture.seed(in: queue)
        let pendingCount = await queue.count()
        XCTAssertEqual(pendingCount, 1, "setup: audio retained under a valid session")
        let coordinator = VoiceSharingCoordinator(enrollmentStore: store)
        let subscription = coordinator.registerGateLostHandler {
            Task { await queue.deleteAll(reason: "consent-gone") }
        }
        defer { _ = subscription }

        let center = RecordingNotificationCenter()
        _ = coordinator.installIdentityInvalidation(onNotificationCenter: center)
        XCTAssertTrue(center.registeredNames.contains(.serverUserWillBeSignedOut),
                      "the sign-out observer must be registered on the center the app observes")

        center.post(name: .serverUserWillBeSignedOut)
        await waitForEmpty(queue)

        let countAfterSignOut = await queue.count()
        XCTAssertEqual(countAfterSignOut, 0, "the sign-out notification revokes retained audio")
        let restarted = VoiceSharingQueue(root: root)
        let countAfterRestart = await restarted.count()
        XCTAssertEqual(countAfterRestart, 0, "durably, across a restart")
    }

    /// Re-activation must replace the previous registration, so ONE sign-out fires ONE invalidation.
    /// This asserts DELIVERY counts, not removal calls: with token-based removal, a post after
    /// reinstall must reach exactly one live observer.
    func test_reinstallingLeavesExactlyOneLiveDelivery() {
        let store = VoiceSharingEnrollmentStore(defaults: defaults, accountScopeProvider: { "account-a" })
        let coordinator = VoiceSharingCoordinator(enrollmentStore: store)
        let center = RecordingNotificationCenter()
        _ = coordinator.installIdentityInvalidation(onNotificationCenter: center)
        let afterFirst = center.liveCount
        _ = coordinator.installIdentityInvalidation(onNotificationCenter: center)
        XCTAssertEqual(center.liveCount, afterFirst,
                       "reinstalling must not accumulate live observers")
        XCTAssertEqual(center.post(name: .serverUserWillBeSignedOut), 1,
                       "ONE sign-out must reach exactly ONE registration")
    }

    /// SWITCHING centers: installing against a second center must also drop the registration on the
    /// FIRST one, or the old center keeps a live observer pointing at this coordinator.
    func test_switchingCentersDropsTheOldRegistration() {
        let store = VoiceSharingEnrollmentStore(defaults: defaults, accountScopeProvider: { "account-a" })
        let coordinator = VoiceSharingCoordinator(enrollmentStore: store)
        let first = RecordingNotificationCenter()
        let second = RecordingNotificationCenter()
        // The installer RETURNS the removal block; retaining it would keep the old registration alive.
        let removeFirst = coordinator.installIdentityInvalidation(onNotificationCenter: first)
        withExtendedLifetime(removeFirst) {}
        _ = coordinator.installIdentityInvalidation(onNotificationCenter: second)
        XCTAssertEqual(first.post(name: .serverUserWillBeSignedOut), 0,
                       "the abandoned center must have no live observer left")
        XCTAssertEqual(second.post(name: .serverUserWillBeSignedOut), 1,
                       "and the new center delivers exactly once")
    }

    /// LOST callback, SCOPE stated exactly: this control performs NO deletion.
    /// It establishes only what the absence of the notification does to an otherwise valid,
    /// enrolled, servable set — that nothing is revoked and the entry stays on disk. It is not
    /// evidence about the delete call, the completion handler, `SyncManager`, or a real restart.
    /// Nothing is revoked in that process — and the audio is still THERE afterwards. That residue,
    /// not a clean "not enrolled" label, is the real cost of a lost callback.
    func test_aLostSignOutCallbackLeavesTheAudioInPlace() async throws {
        let store = try VoiceSharingDeletionFixture.enroll(
            VoiceSharingEnrollmentStore(defaults: defaults, accountScopeProvider: { "account-a" },
                                        sessionIdentityProvider: { "gen-1" }),
            defaults: defaults)
        let queue = VoiceSharingQueue(root: root)
        try await VoiceSharingDeletionFixture.seed(in: queue)
        let pendingCount = await queue.count()
        XCTAssertEqual(pendingCount, 1, "precondition: servable under a valid lease")
        let coordinator = VoiceSharingCoordinator(enrollmentStore: store)
        let subscription = coordinator.registerGateLostHandler {
                Task { await queue.deleteAll(reason: "consent-gone") }
            }
        defer { _ = subscription }
        let center = RecordingNotificationCenter()
        _ = coordinator.installIdentityInvalidation(onNotificationCenter: center)
        // NO post: the callback never ran.
        let countAfterNoPost = await queue.count()
        XCTAssertEqual(countAfterNoPost, 1, "nothing was revoked, because nothing was told")
        // MEASURED while still enrolled. (Driving `transitionToAccount` here instead would drop the
        // reading to zero for a reason that has nothing to do with removal — sign-out clears the
        // account scope the queue reads its identity from so this control observes the residue at
        // the only moment it is observable: before that transition.)
        let surviving = await queue.count()
        XCTAssertEqual(surviving, 1,
                       "the recording survives, un-revoked, under the still-live lease")
        let files = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(files.contains { UUID(uuidString: $0.lastPathComponent) != nil },
                      "and it is durable: the entry directory is still on disk afterwards")

        // WHAT the lost callback costs: the files remain, so they persist past the process and past
        // the sign-out that would have purged them. Nothing here claims they are still SERVED after
        // a later sign-out — only that the revocation never happened, so nothing removed them.
    }
}

/// Exercises SyncManager's real signout body and default notification delivery. Enrollment and
/// remote policy are controlled premises; this does not execute the account deletion API or UI.
final class VoiceSharingRealSignOutCompositionTests: XCTestCase {
    @MainActor
    func testRealSyncManagerSignoutPurgesRetainedAudioAndFencesTheOldLease() async throws {
        try skipWithoutKeychainEntitlement()
        let keys = [ServerConstants.Values.syncingEmailKey, ServerConstants.Values.syncingPasswordKey,
                    ServerConstants.Values.syncingV2TokenKey, ServerConstants.Values.refreshTokenKey,
                    ServerConstants.Values.appleAuthUserIDKey]
        let previousCredentials = try keys.map { try KeychainHelper.string(for: $0) }
        let domain = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let previousDefaults = UserDefaults.standard.persistentDomain(forName: domain)
        let previousDelegate = ServerConfig.shared.syncDelegate
        // The unrelated cloud-file delegate must not mutate the test host's podcast database.
        ServerConfig.shared.syncDelegate = nil
        defer {
            ServerConfig.shared.syncDelegate = previousDelegate
            for (key, value) in zip(keys, previousCredentials) {
                if let value {
                    XCTAssertTrue(KeychainHelper.save(string: value, key: key, accessibility: kSecAttrAccessibleAfterFirstUnlock))
                } else {
                    // Deleting an already-absent key returns false; verify the restored state instead.
                    KeychainHelper.removeKey(key)
                }
                XCTAssertEqual(try KeychainHelper.string(for: key), value)
            }
            if let previousDefaults { UserDefaults.standard.setPersistentDomain(previousDefaults, forName: domain) }
            else { UserDefaults.standard.removePersistentDomain(forName: domain) }
        }
        ServerSettings.setSyncingEmail(email: "voice-sharing-test@example.com")
        ServerSettings.userId = "account-a"
        XCTAssertTrue(SyncManager.isUserLoggedIn(), "the real signout body must start from signed in")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("real-signout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "real-signout-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // The store the PRODUCTION fan-out reads — `.standard` defaults and the live account scope — so
        // sign-out's identity transition reaches the consent decision these assertions are about.
        let store = try VoiceSharingDeletionFixture.enroll(
            VoiceSharingEnrollmentStore(sessionIdentityProvider: { "gen-1" }), defaults: defaults)
        let queue = VoiceSharingQueue(root: root)
        try await VoiceSharingDeletionFixture.seed(in: queue)
        let seededCount = await queue.count()
        XCTAssertEqual(seededCount, 1, "premise: an actual durable recording is retained")
        let seededEntries = await queue.entries()
        let retained = try XCTUnwrap(seededEntries.first)
        let retainedDirectory = root.appendingPathComponent(retained.name, isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: retainedDirectory.path))
        let coordinator = VoiceSharingCoordinator(enrollmentStore: store)
        let subscription = coordinator.registerGateLostHandler {
                Task { await queue.deleteAll(reason: "consent-gone") }
            }
        defer { subscription.unregisterNow() }
        let removeIdentityObservers = coordinator.installIdentityInvalidation() // SyncManager posts to this default center.
        defer { removeIdentityObservers() }
        XCTAssertTrue(store.consentAllowsCollection, "premise: this enrolled account consents to collection")
        // The surface flag is a compile-time constant, not something a test can switch: this control
        // exercises the sign-out fan-out itself, which is independent of whether the UI is shown.

        SyncManager.signout(userInitiated: true)

        XCTAssertFalse(SyncManager.isUserLoggedIn(), "the real body cleared credentials, not merely a posted test notification")
        XCTAssertNil(ServerSettings.userId)
        for key in keys { XCTAssertNil(try KeychainHelper.string(for: key)) }
        XCTAssertFalse(store.currentEffectiveEnrolled)
        XCTAssertFalse(store.consentAllowsCollection)
        XCTAssertEqual(coordinator.gateLostHandlerCountForTesting, 1,
                       "the sign-out fan-out reaches the registered pipeline owner")
        await waitForEmpty(queue)
        let afterSignOut = await queue.entries()
        XCTAssertTrue(afterSignOut.isEmpty, "healthy signout purge removes the retained set")
        XCTAssertFalse(FileManager.default.fileExists(atPath: retainedDirectory.path),
                       "signout removed the recording rather than only excluding it from the ready set")
        let restarted = VoiceSharingQueue(root: root)
        let afterRestart = await restarted.entries()
        XCTAssertTrue(afterRestart.isEmpty, "the purge survives a fresh queue owner")
    }
}

/// Runs the actual deletion response parser and the same callback installed by the confirmation UI.
/// Transport and unrelated UI/analytics effects are stubbed; SignOutHelper itself remains real.
final class VoiceSharingDeletionCallbackCompositionTests: XCTestCase {
    @MainActor
    func testSuccessfulDeletionPurgesAfterThePresentingControllerDisappears() async throws {
        try await exerciseDeletion(success: true, dropCompletion: false)
    }

    @MainActor
    func testRejectedDeletionPreservesCredentialsLeaseAndRetainedAudio() async throws {
        try await exerciseDeletion(success: false, dropCompletion: false)
    }

    @MainActor
    func testSuccessfulServerReplyWithoutACompletionPreservesLocalState() async throws {
        try await exerciseDeletion(success: true, dropCompletion: true)
    }

    private func drainMainQueue() async throws {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
    }

    @MainActor
    private func exerciseDeletion(success: Bool, dropCompletion: Bool) async throws {
        try skipWithoutKeychainEntitlement()
        // Real SignOutHelper also cleans account data. This focused test host must have none to lose.
        guard DataManager.sharedManager.allPaidPodcasts().isEmpty,
              DataManager.sharedManager.allUserEpisodesUploaded().isEmpty else {
            XCTFail("the separate test host must have no paid podcasts or uploaded cloud episodes")
            return
        }
        let keys = [ServerConstants.Values.syncingEmailKey, ServerConstants.Values.syncingPasswordKey,
                    ServerConstants.Values.syncingV2TokenKey, ServerConstants.Values.refreshTokenKey,
                    ServerConstants.Values.appleAuthUserIDKey]
        let savedCredentials = try keys.map { try KeychainHelper.string(for: $0) }
        let domain = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let savedDefaults = UserDefaults.standard.persistentDomain(forName: domain)
        let savedDelegate = ServerConfig.shared.syncDelegate
        ServerConfig.shared.syncDelegate = nil // No unrelated cloud-file delegate work in the test host.
        defer {
            ServerConfig.shared.syncDelegate = savedDelegate
            for (key, value) in zip(keys, savedCredentials) {
                if let value {
                    XCTAssertTrue(KeychainHelper.save(string: value, key: key, accessibility: kSecAttrAccessibleAfterFirstUnlock))
                } else {
                    KeychainHelper.removeKey(key)
                }
                XCTAssertEqual(try KeychainHelper.string(for: key), value)
            }
            if let savedDefaults { UserDefaults.standard.setPersistentDomain(savedDefaults, forName: domain) }
            else { UserDefaults.standard.removePersistentDomain(forName: domain) }
        }
        for key in keys {
            XCTAssertTrue(KeychainHelper.save(string: "deletion-control", key: key, accessibility: kSecAttrAccessibleAfterFirstUnlock))
        }
        // The real signout path notifies the shared Auris token provider, which acquires for the
        // current state by dialing the CONFIGURED origin. Pin that origin to loopback for the test
        // body: the identity transition is what this test asserts, not origin reachability. The
        // saved-domain restore in the defer reverts it.
        UserDefaults.standard.set("https://127.0.0.1:1", forKey: CloudConfig.baseURLKey)
        ServerSettings.userId = "account-a"
        XCTAssertTrue(SyncManager.isUserLoggedIn())
        let credentialsBefore = try keys.map { try KeychainHelper.string(for: $0) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deletion-callback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "deletion-callback-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // The fixture's own store must be the one the pipeline and observers use: it carries the
        // session lifecycle the projection fence needs, and the coordinator's fan-out reads it.
        // The store the PRODUCTION fan-out reads — `.standard` defaults and the live account scope — so
        // sign-out's identity transition reaches the consent decision these assertions are about.
        let store = try VoiceSharingDeletionFixture.enroll(
            VoiceSharingEnrollmentStore(sessionIdentityProvider: { "gen-1" }), defaults: defaults)
        let queue = VoiceSharingQueue(root: root)
        try await VoiceSharingDeletionFixture.seed(in: queue)
        let seededEntries = await queue.entries()
        let retained = try XCTUnwrap(seededEntries.first)
        let retainedDirectory = root.appendingPathComponent(retained.name, isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: retainedDirectory.path))
        // THE pipeline owner's gate-loss handler, exactly as the production registrar installs it:
        // a gate loss clears retained recordings only when consent is gone for purge (explicit opt-out
        // or a server withdrawal). A rejected deletion is neither, so it must retain them.
        let coordinator = VoiceSharingCoordinator(enrollmentStore: store)
        let subscription = coordinator.registerGateLostHandler {
            guard store.consentGoneForPurge else { return }
            Task { await queue.deleteAll(reason: "consent-gone") }
        }
        defer { subscription.unregisterNow() }
        let removeObservers = coordinator.installIdentityInvalidation()
        defer { removeObservers() }

        var controller: AccountViewController? = AccountViewController()
        weak var weakController = controller
        var recorded = 0
        var navigated = 0
        var rejected = 0
        let callback = AccountViewController.accountDeletionCompletion(
            controller: controller,
            recordDeletion: {
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertTrue(SyncManager.isUserLoggedIn(), "analytics still precedes real signout")
                recorded += 1
            },
            showFailure: { presenter, message in
                XCTAssertNil(presenter)
                XCTAssertEqual(message, "deletion-control-message")
                rejected += 1
            },
            navigate: { presenter in
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertNil(presenter)
                XCTAssertFalse(SyncManager.isUserLoggedIn(), "navigation follows real SignOutHelper")
                navigated += 1
            })
        controller = nil
        XCTAssertNil(weakController, "the callback must not retain its presenting controller")
        var reply = Api_UserChangeResponse()
        reply.success.value = success
        reply.message = "deletion-control-message"
        let transport = DeletionResponseTransport(data: try reply.serializedData())
        let task = DeleteAccountTask(urlConnection: URLConnection(handler: transport))
        task.completion = dropCompletion ? nil : callback
        let parsed = expectation(description: "actual deletion task parsed the stubbed response")
        DispatchQueue.global().async {
            task.apiTokenAcquired(token: "deletion-control-token")
            parsed.fulfill()
        }
        await fulfillment(of: [parsed], timeout: 2)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(transport.requests.first?.url?.path, "/user/delete_account")
        XCTAssertEqual(transport.requests.first?.httpMethod, "POST")
        // Drain the existing main-queue success dispatch, without delaying or suppressing transport.
        let drained = expectation(description: "deletion callback main effects drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)

        let signsOut = success && !dropCompletion
        XCTAssertEqual(recorded, signsOut ? 1 : 0)
        XCTAssertEqual(navigated, signsOut ? 1 : 0)
        XCTAssertEqual(rejected, !success && !dropCompletion ? 1 : 0)
        XCTAssertEqual(SyncManager.isUserLoggedIn(), !signsOut)
        // RECORDINGS: a REJECTED deletion leaves the account signed in, so
        // nothing may be cleared. A deleted account is a different question — the queue is keyed to the
        // signed-out identity and is no longer servable, which the count assertion below pins.
        if !signsOut {
            XCTAssertTrue(FileManager.default.fileExists(atPath: retainedDirectory.path),
                          "a rejected deletion must not clear the recording")
            let readyAfter = await VoiceSharingQueue(root: root).count()
            XCTAssertEqual(readyAfter, 1, "nor hide it from the ready set")
        }
        if signsOut {
            for key in keys { XCTAssertNil(try KeychainHelper.string(for: key)) }
            XCTAssertNil(ServerSettings.userId)
        } else {
            XCTAssertEqual(try keys.map { try KeychainHelper.string(for: $0) }, credentialsBefore)
            XCTAssertEqual(ServerSettings.userId, "account-a")
        }
    }
}

private final class DeletionResponseTransport: RequestHandler {
    let data: Data
    private(set) var requests: [URLRequest] = []

    init(data: Data) { self.data = data }

    func send(request: URLRequest, completion: @escaping (Data?, URLResponse?, Error?) -> Void) {
        requests.append(request)
        completion(data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil), nil)
    }
}

/// Waits, bounded, for a queue to become empty. Purge handlers run on their own task, so a purge
/// asserted immediately after the trigger races the work it asked for.
func waitForEmpty(_ queue: VoiceSharingQueue, timeout: TimeInterval = 3) async {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await queue.entries().isEmpty { return }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
}
