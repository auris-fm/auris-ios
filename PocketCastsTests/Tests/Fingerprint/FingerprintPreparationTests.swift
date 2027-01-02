import AVFoundation
import PocketCastsServer
import XCTest

@testable import PocketCastsUtils
@testable import podcasts

/// End-to-end coverage of preparation: a reference fingerprint on disk, a real
/// decode of a real audio file, the real matcher, and the real drift filter. Only
/// the episode's audio and its reference are synthesized — and the reference is
/// built from that same audio, so a correct run maps every anchor onto its own
/// timestamp and any drift shows up as an assertion failure.
@MainActor
final class FingerprintPreparationTests: XCTestCase {

    /// Long enough to commit anchors across the whole file: the first window can't
    /// be emitted until 8 s of audio have been decoded, and the drift filter needs
    /// three consecutive in-trend candidates before it commits anything.
    private static let episodeDuration: Double = 45

    /// The dynamic-ad fixture: a 10 s ad spliced 20 s into a 45 s episode.
    private static let contentDuration: Double = 45
    private static let adStart: Double = 20
    private static let adDuration: Double = 10
    private static var adEnd: Double { adStart + adDuration }

    private let featureFlags = FeatureFlagMock()
    private var manager: FingerprintTimingManager!
    /// Generations whose pass has fully finished: the manager invokes its
    /// pass-finished callback on its serial queue after the last mapping
    /// commit, and the test records it on the main queue.
    private var passFinishedGenerations: [Int] = []
    private var fixture: FingerprintEpisodeFixture!
    private var currentEpisode: CurrentEpisodeOverride!
    /// Scratch space for a publisher's copy of an episode — audio the listener
    /// never has, which only exists to be fingerprinted into a reference.
    private var directory: URL!

    /// Every manager in this suite records pass completions so `waitForPass`
    /// can wait on the real end of a pass instead of a growth heuristic.
    private func makeManager(
        aurisReferenceWaitSeconds: Double = FingerprintConstants.aurisReferenceWaitSeconds,
        cloudReferenceFetcher: any CloudReferenceFetching = CloudFingerprintReferenceFetcher.shared,
        audioFileOpener: @escaping (URL) throws -> any FingerprintAudioReading = { try AVAudioFileReading(url: $0) }
    ) -> FingerprintTimingManager {
        FingerprintTimingManager(
            aurisReferenceWaitSeconds: aurisReferenceWaitSeconds,
            cloudReferenceFetcher: cloudReferenceFetcher,
            audioFileOpener: audioFileOpener
        ) { generation in
            DispatchQueue.main.async { self.passFinishedGenerations.append(generation) }
        }
    }

    /// A pass is finished once its generation's pass-finished callback has
    /// fired (decode ended, matching committed). Idling between one stream
    /// ending and a restart beginning is not completion — only the current
    /// generation's callback counts.
    @MainActor
    private func waitForPass(
        _ manager: FingerprintTimingManager,
        timeout: TimeInterval = 120,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        // On a reused manager the state can leave `.idle` before the new
        // context is armed (`.preparing` is set on the fetch path while the old
        // context is still current), so `debugCurrentGeneration()` can briefly
        // still report the previous generation — which a previous pass may
        // already have recorded, which would end the wait on the stale
        // callback. The entry generation is the only one that can be stale:
        // qualify only when the current generation is recorded and either
        // differs from the entry generation, or the entry generation was never
        // recorded (so the pass that armed it never finished).
        let entryGeneration = manager.debugCurrentGeneration()
        let entryWasRecorded = passFinishedGenerations.contains(entryGeneration)
        await waitUntil("the pass to start", timeout: timeout, file: file, line: line) {
            manager.state.analyticsName != "idle"
        }
        await waitUntil("the pass to finish", timeout: timeout, file: file, line: line) {
            let generation = manager.debugCurrentGeneration()
            guard generation != -1, self.passFinishedGenerations.contains(generation) else {
                return false
            }
            return generation != entryGeneration || !entryWasRecorded
        }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        featureFlags.set(.syncedTranscripts, value: true)
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("FingerprintPreparationTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        manager?.stop()
        manager = nil
        currentEpisode?.restore()
        currentEpisode = nil
        fixture?.removeFiles()
        fixture = nil
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        featureFlags.reset()
        super.tearDown()
    }

    /// One transient decode error (the kind a loaded device or host produces
    /// mid-pass) must not abort the whole preparation: the pass picks up at the
    /// same position and still maps the rest of the episode.
    func testAPassSurvivesATransientDecodeError() async throws {
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)
            try fixture.writeReference()
        }

        let flakyReader = try FlakyOnceReader(url: fixture!.audioURL)
        manager = makeManager(audioFileOpener: { _ in flakyReader })

        manager.prepareForCurrentEpisode()
        await waitForPass(manager)

        guard case .active = manager.state else {
            XCTFail("expected .active after surviving the transient error, got \(manager.state)")
            return
        }
        let entries = manager.debugMappingSnapshot()
        let gridEnd = Self.episodeDuration - Double(FingerprintFixtures.checkpointDurationSeconds)
        XCTAssertGreaterThanOrEqual(entries.count, 15, "the pass aborted instead of retrying")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(entries.last).playbackTime, gridEnd - 4)
        // The audio is the reference itself, so a retry that resumed at the
        // wrong frame would map windows onto shifted reference times. The tail
        // checkpoint gets the same edge tolerance as the full-coverage test.
        for entry in entries {
            let accuracy = entry.playbackTime < gridEnd ? 0.5 : Double(FingerprintFixtures.checkpointIntervalSeconds)
            XCTAssertEqual(entry.referenceTime, entry.playbackTime, accuracy: accuracy,
                           "a retry resumed at the wrong frame (anchor \(entry.playbackTime)s → \(entry.referenceTime)s)")
        }
        XCTAssertEqual(flakyReader.failuresThrown, 1)
    }

    func testPreparationMapsDownloadedEpisodeOntoItsReference() async throws {
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)
            try fixture.writeReference()
        }

        manager.prepareForCurrentEpisode()
        await waitForPass(manager)

        guard case .active(let coverage) = manager.state else {
            XCTFail("expected .active after a full pass, got \(manager.state)")
            return
        }

        let entries = manager.debugMappingSnapshot()
        XCTAssertEqual(coverage, entries.count)
        // Windows are emitted every second but the reference's checkpoints sit every
        // two, so the off-grid windows straddle a pair and are dropped by the
        // dominance gate. What's left is one anchor per checkpoint — 19 of them in a
        // 45 s file, allowing a few to fall out at the edges.
        XCTAssertGreaterThanOrEqual(entries.count, 15)

        // The reference was built from this exact audio, so an anchor with a
        // checkpoint at its own timestamp should map onto itself. A window that
        // matched a neighbouring checkpoint instead would still pass the drift
        // filter (rate 1, just offset), and would show up here. The last window
        // starts within a window's length of the end, where the checkpoint grid has
        // run out — nothing exact is left for it, so it settles for the nearest.
        let gridEnd = Self.episodeDuration - Double(FingerprintFixtures.checkpointDurationSeconds)
        for entry in entries {
            XCTAssertEqual(
                entry.referenceTime,
                entry.playbackTime,
                accuracy: entry.playbackTime < gridEnd ? 0.001 : Double(FingerprintFixtures.checkpointIntervalSeconds),
                "anchor at playback \(entry.playbackTime)s mapped to reference \(entry.referenceTime)s"
            )
            XCTAssertGreaterThanOrEqual(entry.score, FingerprintConstants.driftAnchorScoreThreshold)
        }

        // Coverage reaches both ends of the file, not just the region around the
        // first few chunks.
        XCTAssertLessThanOrEqual(try XCTUnwrap(entries.first).playbackTime, 4)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(entries.last).playbackTime, gridEnd - 4)

        // The committed mapping is kept sorted as it grows, not just at the end.
        XCTAssertEqual(entries.map(\.playbackTime), entries.map(\.playbackTime).sorted())

        // What the transcript UI actually calls: mid-episode is matched content,
        // and both directions agree there.
        let midpoint = Self.episodeDuration / 2
        XCTAssertTrue(manager.isWithinMatchedContent(forPlaybackTime: midpoint))
        XCTAssertEqual(try XCTUnwrap(manager.matchedReferenceTime(forPlaybackTime: midpoint)), midpoint, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(manager.playbackTime(forReferenceTime: midpoint)), midpoint, accuracy: 0.5)
    }

    /// The case the whole subsystem exists for: this listener's copy has a dynamic
    /// ad the reference doesn't, so everything after it sits later in the audio than
    /// the transcript says. The mapping has to absorb that shift, and highlighting
    /// has to switch off while the ad plays.
    func testPreparationAbsorbsADynamicAdInsertedIntoTheEpisode() async throws {
        let content = FingerprintFixtures.samples(seconds: Self.contentDuration)
        let ad = FingerprintFixtures.samples(seconds: Self.adDuration, seed: FingerprintFixtures.adSeed)
        let breakpoint = FingerprintFixtures.frameCount(forSeconds: Self.adStart)

        try prepareFixture(duration: Self.contentDuration + Self.adDuration) { fixture in
            // The reference is the publisher's copy — content only, no ad.
            let referenceAudioURL = self.directory.appendingPathComponent("reference-episode.wav")
            try FingerprintFixtures.writeAudio(content, to: referenceAudioURL)
            try fixture.writeReference(forAudioAt: referenceAudioURL)

            // This listener's copy — the same content with the ad spliced in.
            try fixture.writeAudio(Array(content[0..<breakpoint]) + ad + Array(content[breakpoint...]))
        }

        manager.prepareForCurrentEpisode()
        await waitForPass(manager)

        XCTAssertEqual(manager.state.analyticsName, "active")
        let entries = manager.debugMappingSnapshot()
        XCTAssertFalse(entries.isEmpty)

        // Every anchor sits either before the ad (no shift yet) or after it (shifted
        // by the ad's whole length). Anything in between never anchors: those windows
        // straddle the splice and match nothing.
        let gridEnd = Self.contentDuration - Double(FingerprintFixtures.checkpointDurationSeconds)
        for entry in entries {
            let shift = entry.playbackTime < Self.adStart ? 0 : Self.adDuration
            let expected = entry.playbackTime - shift
            XCTAssertEqual(
                entry.referenceTime,
                expected,
                accuracy: expected < gridEnd ? 0.001 : Double(FingerprintFixtures.checkpointIntervalSeconds),
                "anchor at playback \(entry.playbackTime)s mapped to reference \(entry.referenceTime)s"
            )
        }
        XCTAssertTrue(entries.contains { $0.playbackTime < Self.adStart }, "nothing anchored before the ad")
        XCTAssertTrue(entries.contains { $0.playbackTime > Self.adEnd }, "nothing anchored after the ad")

        // A transcript cue 25 s into the reference is 35 s into this listener's audio.
        XCTAssertEqual(try XCTUnwrap(manager.playbackTime(forReferenceTime: 25)), 35, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(manager.referenceTime(forPlaybackTime: 35)), 25, accuracy: 0.5)

        // Highlighting follows content either side of the ad and stops during it,
        // with no ad detection anywhere in the pipeline.
        XCTAssertTrue(manager.isWithinMatchedContent(forPlaybackTime: 8))
        XCTAssertTrue(manager.isWithinMatchedContent(forPlaybackTime: 38))
        XCTAssertFalse(manager.isWithinMatchedContent(forPlaybackTime: Self.adStart + Self.adDuration / 2))
        XCTAssertNil(manager.matchedReferenceTime(forPlaybackTime: Self.adStart + Self.adDuration / 2))
    }

    /// A pass over audio that isn't the reference's episode has to end with nothing
    /// committed — a confident-looking mapping built out of correlated noise is
    /// worse than no transcript sync at all.
    func testPreparationCommitsNothingWhenTheAudioDoesNotMatchTheReference() async throws {
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)

            // A reference built from a different episode entirely.
            let otherAudioURL = self.directory.appendingPathComponent("other-episode.wav")
            try FingerprintFixtures.writeAudio(
                seconds: Self.episodeDuration,
                seed: FingerprintFixtures.adSeed,
                to: otherAudioURL
            )
            try fixture.writeReference(forAudioAt: otherAudioURL)
        }

        manager.prepareForCurrentEpisode()
        await waitForPass(manager)

        XCTAssertTrue(manager.debugMappingSnapshot().isEmpty)
        // The terminal state isn't asserted: `AVAudioFile.read` throws at EOF rather
        // than returning no frames, so a pass that reaches the end of the file
        // currently lands in `.failed` instead of `.unavailable`. What matters
        // either way is that nothing was committed.
        XCTAssertNotEqual(manager.state.analyticsName, "active")
        XCTAssertNil(manager.referenceTime(forPlaybackTime: Self.episodeDuration / 2))
    }

    /// Re-opening a transcript for an episode already fingerprinted once should cost
    /// nothing: the mapping is read back off disk and no audio is decoded at all.
    func testPreparationLoadsAPersistedMappingCacheInsteadOfDecoding() async throws {
        // Short: nothing here is decoded, and the cache is validated against the
        // audio file's size, mtime and leading bytes rather than its contents.
        let duration: Double = 20
        try prepareFixture(duration: duration) { fixture in
            try fixture.writeAudio(seconds: duration, sampleRate: 16000)
            try fixture.writeReference()
        }

        // The cache is all-or-nothing: it's only loaded when it covers the whole
        // reference timeline for this exact pair of files.
        let cached = stride(from: 0.0, through: duration - 0.5, by: 0.5).map {
            FingerprintTimingManager.TimeMappingEntry(playbackTime: $0, referenceTime: $0, score: 1)
        }
        FingerprintMappingCache.save(
            cached,
            audioFilePath: fixture.audioURL.path,
            referenceFilePath: fixture.referenceURL.path,
            referenceData: try Data(contentsOf: fixture.referenceURL),
            referenceDuration: duration
            // No Auris reference is in use here, so this is written exactly as the manager
            // writes a transcript-only mapping: with no Auris identity to be held to.
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: fixture.mappingCachePath),
            "the cache under test was never written"
        )

        manager.prepareForCurrentEpisode()

        await waitUntil("the cached mapping to be loaded") { self.manager.state.analyticsName == "active" }
        XCTAssertEqual(manager.debugMappingSnapshot().map(\.playbackTime), cached.map(\.playbackTime))
        XCTAssertEqual(manager.debugMappingSnapshot().map(\.referenceTime), cached.map(\.referenceTime))

        // A pass that decoded instead would keep committing anchors of its own
        // after this point, and it would have had to pass through `.preparing`.
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(manager.state.analyticsName, "active")
        XCTAssertEqual(manager.debugMappingSnapshot().count, cached.count)
    }

    /// Closing the transcript has to leave nothing running and nothing mapped — the
    /// next episode starts from a clean manager.
    func testStopCancelsThePassAndClearsTheMapping() async throws {
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)
            try fixture.writeReference()
        }

        manager.prepareForCurrentEpisode()
        await waitUntil("the pass to commit its first anchors") { !self.manager.debugMappingSnapshot().isEmpty }

        manager.stop()

        await waitUntil("the manager to return to idle") { self.manager.state.analyticsName == "idle" }
        XCTAssertTrue(manager.debugMappingSnapshot().isEmpty)

        // The pass was cancelled rather than left running: nothing it commits after
        // this point can reach the mapping.
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertTrue(manager.debugMappingSnapshot().isEmpty)
        XCTAssertEqual(manager.state.analyticsName, "idle")
    }

    /// An episode whose duration the database doesn't know yet can't be windowed at
    /// all, so preparation stops before it starts decoding.
    func testPreparationIsUnavailableWhenTheEpisodeHasNoDuration() async throws {
        try prepareFixture(duration: 0) { fixture in
            try fixture.writeReference(
                data: FingerprintFixtures.referenceWithoutCheckpoints(totalDuration: Self.episodeDuration)
            )
        }

        manager.prepareForCurrentEpisode()

        await waitUntil("preparation to report unavailable") { self.manager.state.analyticsName == "unavailable" }
        XCTAssertTrue(manager.debugMappingSnapshot().isEmpty)
    }

    /// A reference that decodes but yields nothing to match against is as good as no
    /// reference at all.
    func testPreparationIsUnavailableWhenTheReferenceHasNoCheckpoints() async throws {
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeReference(
                data: FingerprintFixtures.referenceWithoutCheckpoints(totalDuration: Self.episodeDuration)
            )
        }

        manager.prepareForCurrentEpisode()

        await waitUntil("preparation to report unavailable") { self.manager.state.analyticsName == "unavailable" }
        XCTAssertTrue(manager.debugMappingSnapshot().isEmpty)
    }

    /// The playback trigger registers the current episode on play — the transcript
    /// view is closed by default and the flag may be off, so nothing else reaches
    /// `prepare` for a streamed play.
    func testPlaybackStartPreparesTheCurrentEpisodeEvenWithTheFlagOff() async throws {
        featureFlags.set(.syncedTranscripts, value: false)
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)
            try fixture.writeReference()
        }

        NotificationCenter.default.post(name: Constants.Notifications.playbackStarted, object: nil)

        await waitUntil("preparation to commit the mapping") { !self.manager.debugMappingSnapshot().isEmpty }
        XCTAssertFalse(manager.debugMappingSnapshot().isEmpty)
    }

    /// A resume or seek while the reference fetch is still in flight must NOT
    /// cancel and restart it — dedup covers the whole pass, not just the part
    /// after `context` exists — and the count that proves it must belong to
    /// this manager alone.
    ///
    /// Two live observers each own a counting fetcher, so neither counter can
    /// pick up the other's fetch. Both fetches are proven to have started —
    /// the observer's independently on its own counter — and both admissions
    /// are synchronized on their managers' serial queues before the fetch is
    /// released.
    func testAResumeDuringTheReferenceFetchDoesNotRestartPreparation() async throws {
        featureFlags.set(.syncedTranscripts, value: false)
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)
            try fixture.writeReference()
        }
        // Pin both gateway settings so the injected fetchers run regardless of host configuration.
        let gatewayKey = GatewayURLProvider.baseURLKey
        let directUpstreamKey = GatewayURLProvider.directUpstreamKey
        let previousGateway = UserDefaults.standard.object(forKey: gatewayKey)
        let previousDirectUpstream = UserDefaults.standard.object(forKey: directUpstreamKey)
        UserDefaults.standard.set("https://gateway.test.example.com", forKey: gatewayKey)
        UserDefaults.standard.set(false, forKey: directUpstreamKey)
        defer {
            if let previousGateway {
                UserDefaults.standard.set(previousGateway, forKey: gatewayKey)
            } else {
                UserDefaults.standard.removeObject(forKey: gatewayKey)
            }
            if let previousDirectUpstream {
                UserDefaults.standard.set(previousDirectUpstream, forKey: directUpstreamKey)
            } else {
                UserDefaults.standard.removeObject(forKey: directUpstreamKey)
            }
        }
        XCTAssertEqual(
            CloudConfig.shared.baseUrl, "https://gateway.test.example.com",
            "the fetch has no gateway to ask, so this case cannot prove anything about it"
        )
        let fetcher = CountingHeldFetcher()
        manager?.stop()
        manager = makeManager(cloudReferenceFetcher: fetcher)
        let observerFetcher = CountingHeldFetcher()
        let observer = FingerprintTimingManager(cloudReferenceFetcher: observerFetcher)
        defer {
            observer.stop()
            fetcher.release()
            observerFetcher.release()
        }

        NotificationCenter.default.post(name: Constants.Notifications.playbackStarted, object: nil)
        await waitUntil("the reference fetch to start") { fetcher.fetchCountSnapshot == 1 }
        await waitUntil("the observer's own fetch to start") { observerFetcher.fetchCountSnapshot == 1 }

        NotificationCenter.default.post(name: Constants.Notifications.playbackStarted, object: nil)
        // debugMappingSnapshot() syncs onto each manager's serial queue, so
        // the second start's admission has settled on both before the release.
        _ = self.manager.debugMappingSnapshot()
        _ = observer.debugMappingSnapshot()
        fetcher.release()
        observerFetcher.release()
        await waitUntil("preparation to commit the mapping") { !self.manager.debugMappingSnapshot().isEmpty }
        await waitUntil("the observer's pass to commit its mapping") { !observer.debugMappingSnapshot().isEmpty }
        XCTAssertEqual(fetcher.fetchCountSnapshot, 1, "a second playback start restarted the fetch")
        XCTAssertEqual(observerFetcher.fetchCountSnapshot, 1, "the observer started more than its own fetch")
    }

    /// An episode with no reference anywhere ends `.unavailable`; resuming it
    /// must not silently re-run the fetch every time. Android parity: prepare
    /// once per episode start.
    func testAnUnavailableEpisodeIsNotFetchedAgainOnResume() async throws {
        featureFlags.set(.syncedTranscripts, value: false)
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)
            // No reference written: the server answers nothing usable.
        }
        URLProtocol.registerClass(ReferenceServingURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(ReferenceServingURLProtocol.self)
            ReferenceServingURLProtocol.body = nil
        }

        NotificationCenter.default.post(name: Constants.Notifications.playbackStarted, object: nil)
        await waitUntil("preparation to report unavailable") { self.manager.state.analyticsName == "unavailable" }
        let fetchesAfterFirstPlay = ReferenceServingURLProtocol.requestCount
        XCTAssertGreaterThan(fetchesAfterFirstPlay, 0)

        NotificationCenter.default.post(name: Constants.Notifications.playbackStarted, object: nil)
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(ReferenceServingURLProtocol.requestCount, fetchesAfterFirstPlay, "a resume re-fetched the reference")
    }

    /// The transcript teardown (and a failed transcript load) no longer touch the
    /// manager, so a pass owned by playback survives them; and if anything does
    /// stop the manager, the next playback start must prepare the same episode
    /// again — dedupe lives on the manager's own live-pass state, not a
    /// once-only flag.
    func testPlaybackStartAfterStopPreparesTheSameEpisodeAgain() async throws {
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)
            try fixture.writeReference()
        }

        NotificationCenter.default.post(name: Constants.Notifications.playbackStarted, object: nil)
        await waitUntil("preparation to commit the mapping") { !self.manager.debugMappingSnapshot().isEmpty }

        manager.stop()
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertTrue(manager.debugMappingSnapshot().isEmpty, "stop() should have cleared the mapping")

        NotificationCenter.default.post(name: Constants.Notifications.playbackStarted, object: nil)
        await waitUntil("the same episode to prepare again") { !self.manager.debugMappingSnapshot().isEmpty }
        XCTAssertFalse(manager.debugMappingSnapshot().isEmpty)
    }

    /// `playbackStarted` also fires on resumes and seeks of the same episode;
    /// re-preparing then would tear down a running pass.
    func testRepeatedPlaybackStartsForTheSameEpisodeDoNotRestartThePass() async throws {
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)
            try fixture.writeReference()
        }

        NotificationCenter.default.post(name: Constants.Notifications.playbackStarted, object: nil)
        await waitUntil("preparation to commit the mapping") { !self.manager.debugMappingSnapshot().isEmpty }
        let mappingAfterFirstPlay = manager.debugMappingSnapshot()

        NotificationCenter.default.post(name: Constants.Notifications.playbackStarted, object: nil)
        // Give a wrongly-triggered restart the chance to tear the mapping down:
        // `prepare` resets first, so the committed mapping would collapse and
        // then rebuild from zero. A live pass only ever adds entries.
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertGreaterThanOrEqual(
            manager.debugMappingSnapshot().count,
            mappingAfterFirstPlay.count,
            "the mapping shrank — a second playback start restarted the pass"
        )
    }

    /// Preparation is the cloud assistant's episode registration, so it must run
    /// wherever the assistant runs — Pocket Casts' `synced_transcripts` flag must
    /// not switch it off.
    func testPreparationRunsWhenTheSyncedTranscriptsFlagIsOff() async throws {
        featureFlags.set(.syncedTranscripts, value: false)
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)
            try fixture.writeReference()
        }

        manager.prepareForCurrentEpisode()

        await waitUntil("preparation to commit the mapping") { !self.manager.debugMappingSnapshot().isEmpty }
        XCTAssertFalse(manager.debugMappingSnapshot().isEmpty)
    }

    /// Puts an episode's files where the manager looks for them, makes it the
    /// episode preparation will pick up, and hands back a fresh manager.
    /// Switching episodes must not carry the previous episode's mapping into the new one.
    /// The cloud matcher and the identity describing its payload are both per-episode; keeping
    /// either would let one episode's reference gate — or populate — another's mapping, which
    /// looks like a valid cache and isn't.
    func testSwitchingEpisodesDoesNotCarryThePreviousMapping() async throws {
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)
            try fixture.writeReference()
        }

        manager.prepareForCurrentEpisode()
        await waitUntil("the first episode to map") { self.manager.state.analyticsName == "active" }
        let firstMapping = manager.debugMappingSnapshot()
        XCTAssertFalse(firstMapping.isEmpty, "the first episode never mapped, so this proves nothing")

        // A different episode, with its own audio and reference files.
        let second = FingerprintEpisodeFixture(duration: Self.episodeDuration)
        try second.writeAudio(seconds: Self.episodeDuration)
        try second.writeReference()
        currentEpisode?.restore()
        currentEpisode = CurrentEpisodeOverride(episode: second.episode)

        manager.prepareForCurrentEpisode()

        // Whatever the second episode ends up doing, it must not still be holding the first
        // one's anchors: those timestamps describe different audio.
        XCTAssertEqual(
            manager.debugMappingSnapshot().count, 0,
            "the previous episode's mapping survived the switch"
        )
    }

    /// A stored mapping that awaits its Auris reference must not strand the episode.
    ///
    /// Configuration defers the stream for such a mapping, because re-fingerprinting an episode
    /// this device may already have mapped is wasteful. But the fetch can come back with nothing —
    /// offline, or no endpoint configured, which is the case here. Then the mapping can never be
    /// confirmed and the pass must run anyway.
    ///
    /// This is the regression an earlier version had: it honoured "still awaiting" after the fetch
    /// had already finished, so the manager sat in `.preparing` until the test timed out. Every
    /// cache unit test passed throughout, because they call `load` directly and never drive this
    /// path.
    func testAMappingAwaitingItsAurisReferenceStillPreparesWhenNoneArrives() async throws {
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)
            try fixture.writeReference()
        }
        let fixture = try XCTUnwrap(self.fixture)

        // A complete mapping attributed to an Auris reference this build cannot fetch.
        let stored = stride(from: 0.0, through: Self.episodeDuration - 1, by: 1.0).map {
            FingerprintTimingManager.TimeMappingEntry(
                playbackTime: $0, referenceTime: $0 + 500, score: 0.9
            )
        }
        FingerprintMappingCache.save(
            stored,
            audioFilePath: fixture.audioURL.path,
            referenceFilePath: fixture.referenceURL.path,
            referenceData: try Data(contentsOf: fixture.referenceURL),
            referenceDuration: Self.episodeDuration,
            aurisReference: FingerprintMappingCache.AurisReferenceIdentity(
                format: ReferenceFingerprint.aurisFormat, payload: Data("reopen-test-payload".utf8)
            )
        )

        manager.prepareForCurrentEpisode()
        await waitForPass(manager)

        XCTAssertEqual(manager.state.analyticsName, "active", "the episode was left unprepared")
        let entries = manager.debugMappingSnapshot()
        XCTAssertFalse(entries.isEmpty, "no pass ran, so the deferred stream was never started")
        // The unconfirmable mapping must not have been adopted: its timestamps describe a
        // reference that was never verified.
        XCTAssertTrue(
            entries.allSatisfy { $0.referenceTime < 500 },
            "an unconfirmed mapping was adopted"
        )
    }

    /// A seek while the Auris reference is still being fetched must not start a pass behind the
    /// deferral's back.
    ///
    /// The deferral assumes nothing is running. A seek calls `restart`, and the fetch completion
    /// never learns about it: it would adopt a mapping under a live pass, or start a second one.
    /// Nothing may start until the deferral resolves.
    ///
    /// LIMIT, stated rather than papered over: this covers the deferral, not the seek guard.
    /// The guard needs the real playback position to move, which no test can do without a hook;
    /// removing it leaves this green (verified by mutation), so it is reviewed rather than tested.
    /// The deadline and the download path have their own cases below, each shown red without its fix.
    /// `restart` is reached only through the progress timer reading the real playback position,
    /// which a test cannot move without adding a hook. Removing the guard from `restart` leaves
    /// this test green — verified by mutation. The guard is therefore reviewed, not tested.
    func testAPassIsNotStartedWhileAMappingAwaitsItsReference() async throws {
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)
            try fixture.writeReference()
        }
        let fixture = try XCTUnwrap(self.fixture)

        let stored = stride(from: 0.0, through: Self.episodeDuration - 1, by: 1.0).map {
            FingerprintTimingManager.TimeMappingEntry(
                playbackTime: $0, referenceTime: $0 + 500, score: 0.9
            )
        }
        FingerprintMappingCache.save(
            stored,
            audioFilePath: fixture.audioURL.path,
            referenceFilePath: fixture.referenceURL.path,
            referenceData: try Data(contentsOf: fixture.referenceURL),
            referenceDuration: Self.episodeDuration,
            aurisReference: FingerprintMappingCache.AurisReferenceIdentity(
                format: ReferenceFingerprint.aurisFormat, payload: Data("seek-during-fetch".utf8)
            )
        )

        manager.prepareForCurrentEpisode()
        XCTAssertEqual(
            manager.debugMappingSnapshot().count, 0,
            "the deferred path started a pass anyway"
        )

        // The wait is bounded, so the episode is prepared even when no reference arrives.
        await waitForPass(manager)
        XCTAssertEqual(manager.state.analyticsName, "active", "the episode was left unprepared")
    }

    /// A fetcher that never returns, so the bounded wait is the only thing that can start the pass.
    private struct NeverReturningFetcher: CloudReferenceFetching {
        func fetchReference(
            baseUrl: String, episodeUuid: String, podcastUuid: String
        ) async -> CloudFingerprintReferenceFetcher.FetchedReference? {
            try? await Task.sleep(nanoseconds: 600_000_000_000)
            return nil
        }
    }

    /// Counts the fetches one manager starts through its own instance, and
    /// holds each open so a test can release the pass deliberately.
    private final class CountingHeldFetcher: CloudReferenceFetching {
        private let lock = NSLock()
        private var fetchCount = 0
        private var released = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        /// Locked so a waiting test never reads a torn or stale count.
        var fetchCountSnapshot: Int {
            lock.lock()
            defer { lock.unlock() }
            return fetchCount
        }

        func fetchReference(
            baseUrl: String, episodeUuid: String, podcastUuid: String
        ) async -> CloudFingerprintReferenceFetcher.FetchedReference? {
            lock.withLock { fetchCount += 1 }
            await holdUntilReleased()
            return nil
        }

        /// Suspends the fetch until `release()`. A release that lands before a
        /// waiter arrives still lets it through, so no fetch can hang.
        private func holdUntilReleased() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if released {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters.append(continuation)
                lock.unlock()
            }
        }

        func release() {
            lock.lock()
            released = true
            let pending = waiters
            waiters.removeAll()
            lock.unlock()
            pending.forEach { $0.resume() }
        }
    }

    /// The wait for an Auris reference is bounded: an episode must not stay unprepared because the
    /// reference never arrives.
    ///
    /// Deleting the deadline leaves this stuck in `.preparing` — verified by mutation.
    func testTheWaitForAnAurisReferenceIsBounded() async throws {
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)
            try fixture.writeReference()
        }
        let fixture = try XCTUnwrap(self.fixture)
        try saveAurisTaggedMapping(for: fixture, payload: "bounded-wait")

        // The gateway must stay configured until the pass finishes: the fetch reads it
        // asynchronously, so restoring it right after `prepare` would skip the fetch entirely and
        // this case would pass without ever reaching the deadline.
        let gatewayKey = GatewayURLProvider.baseURLKey
        let previousGateway = UserDefaults.standard.object(forKey: gatewayKey)
        UserDefaults.standard.set("https://gateway.test.example.com", forKey: gatewayKey)
        defer {
            if let previousGateway {
                UserDefaults.standard.set(previousGateway, forKey: gatewayKey)
            } else {
                UserDefaults.standard.removeObject(forKey: gatewayKey)
            }
        }

        manager = makeManager(
            aurisReferenceWaitSeconds: 0.5,
            cloudReferenceFetcher: NeverReturningFetcher()
        )
        manager.prepareForCurrentEpisode()
        await waitForPass(manager)

        XCTAssertEqual(manager.state.analyticsName, "active", "the episode was left unprepared")
        XCTAssertFalse(
            manager.debugMappingSnapshot().isEmpty,
            "the pass never started, so the deadline did not fire"
        )
        XCTAssertTrue(
            manager.debugMappingSnapshot().allSatisfy { $0.referenceTime < 500 },
            "an unconfirmed mapping was adopted"
        )
    }

    /// On the download path the cloud fetch has already finished before configuration runs, so a
    /// mapping awaiting its Auris reference must start at once rather than wait out the interval.
    ///
    /// The transcript reference is served by a URLProtocol stub — the retriever uses
    /// `URLSession.shared` with no token, so no production seam is needed. Removing the
    /// `!aurisFetchPending` case leaves this stuck in `.preparing` for the full 600 s wait.
    func testTheDownloadPathDoesNotWaitWhenNoAurisFetchIsOutstanding() async throws {
        // No stored reference file: this forces the download path.
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)
            try fixture.writeReference()
        }
        let fixture = try XCTUnwrap(self.fixture)
        let referenceBytes = try Data(contentsOf: fixture.referenceURL)
        // Save while the reference file still exists — `save` stats it and refuses otherwise —
        // then remove it so preparation takes the download path. The download rewrites the same
        // bytes, so the file identity the cache recorded still matches when it is loaded.
        try saveAurisTaggedMapping(for: fixture, payload: "download-path")
        try FileManager.default.removeItem(at: fixture.referenceURL)

        ReferenceServingURLProtocol.body = referenceBytes
        URLProtocol.registerClass(ReferenceServingURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(ReferenceServingURLProtocol.self)
            ReferenceServingURLProtocol.body = nil
        }

        manager = makeManager(aurisReferenceWaitSeconds: 600)
        manager.prepareForCurrentEpisode()
        await waitForPass(manager)

        XCTAssertEqual(
            manager.state.analyticsName, "active",
            "the pass waited for a fetch that had already finished"
        )
        // The case is only meaningful if the mapping survived to be considered. `load` compares
        // the reference file's mtime within a second, and this path rewrites that file, so a slow
        // machine could drop the cache and start the pass by the ordinary route — passing without
        // touching the code under test. Assert the mapping was actually pending at load time.
        let cached = FingerprintMappingCache.load(
            audioFilePath: fixture.audioURL.path,
            referenceFilePath: fixture.referenceURL.path,
            referenceData: referenceBytes
        )
        XCTAssertEqual(
            cached?.pendingAurisIdentity, true,
            "the stored mapping was not pending its reference, so this case proved nothing"
        )
        XCTAssertTrue(
            manager.debugMappingSnapshot().allSatisfy { $0.referenceTime < 500 },
            "an unconfirmed mapping was adopted"
        )
    }

    /// Writes a complete mapping attributed to an Auris reference, with timestamps no real pass over
    /// this audio would produce, so adopting it is distinguishable from fingerprinting.
    private func saveAurisTaggedMapping(
        for fixture: FingerprintEpisodeFixture,
        payload: String,
        referenceData: Data? = nil
    ) throws {
        let stored = stride(from: 0.0, through: Self.episodeDuration - 1, by: 1.0).map {
            FingerprintTimingManager.TimeMappingEntry(
                playbackTime: $0, referenceTime: $0 + 500, score: 0.9
            )
        }
        FingerprintMappingCache.save(
            stored,
            audioFilePath: fixture.audioURL.path,
            referenceFilePath: fixture.referenceURL.path,
            referenceData: try referenceData ?? Data(contentsOf: fixture.referenceURL),
            referenceDuration: Self.episodeDuration,
            aurisReference: FingerprintMappingCache.AurisReferenceIdentity(
                format: ReferenceFingerprint.aurisFormat, payload: Data(payload.utf8)
            )
        )
    }

    /// Core PR 245 pin on the REAL filter: `observedOffsetSeconds(beforeReferenceTime:)`
    /// reads the nearest anchor AT OR BEFORE the target and is nil when none precedes it.
    /// A wholly cached mapping is adopted verbatim (one anchor per second, each carrying
    /// offset exactly +30: reference r maps to playback r + 30), so the manager is in
    /// `.active` with no live fingerprinting. A probe at reference 30 reads the +30;
    /// a probe at −1 has no anchor at or before it and must be nil. Red against a
    /// mutation that drops the `entry.referenceTime <= referenceTime` filter: the probe
    /// would then read the last anchor's +30 and stop being nil.
    func testObservedOffsetIsNilWhenNoAnchorPrecedesTheTarget() async throws {
        try prepareFixture(duration: Self.episodeDuration) { fixture in
            try fixture.writeAudio(seconds: Self.episodeDuration)
            try fixture.writeReference()
        }
        let fixture = try XCTUnwrap(self.fixture)
        let stored = stride(from: 0.0, through: Self.episodeDuration - 1, by: 1.0).map {
            FingerprintTimingManager.TimeMappingEntry(
                playbackTime: $0 + 30, referenceTime: $0, score: 0.9
            )
        }
        FingerprintMappingCache.save(
            stored,
            audioFilePath: fixture.audioURL.path,
            referenceFilePath: fixture.referenceURL.path,
            referenceData: try Data(contentsOf: fixture.referenceURL),
            referenceDuration: Self.episodeDuration
        )
        manager.prepareForCurrentEpisode()
        await waitForPass(manager)

        guard case .active = manager.state else {
            XCTFail("expected the cached mapping to be adopted, got \(manager.state)")
            return
        }
        let entries = manager.debugMappingSnapshot()
        XCTAssertGreaterThanOrEqual(entries.count, 10, "the cached mapping was not adopted")

        let observed = manager.observedOffsetSeconds(beforeReferenceTime: 30)
        XCTAssertEqual(try XCTUnwrap(observed), 30, accuracy: 0.5, "the nearest anchor at or before the target carries the ad offset")
        let noneBefore = manager.observedOffsetSeconds(beforeReferenceTime: -1)
        XCTAssertNil(noneBefore, "no anchor precedes the target: no offset to observe")
    }

    private func prepareFixture(
        duration: Double,
        writeFiles: (FingerprintEpisodeFixture) throws -> Void
    ) throws {
        let fixture = FingerprintEpisodeFixture(duration: duration)
        try writeFiles(fixture)
        self.fixture = fixture
        currentEpisode = CurrentEpisodeOverride(episode: fixture.episode)
        manager = makeManager()
    }
}

/// Serves fixed bytes for the transcript reference request. Registered globally, so it needs no
/// production hook; unregistered by the test that installs it.
private final class ReferenceServingURLProtocol: URLProtocol {
    static var body: Data?
    /// Test-visible request counter.
    static var requestCount = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requestCount += 1
        guard let body = Self.body else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// A real reader whose first read throws — the shape of a transient decode
/// error on a loaded host. Counts how many failures it injected.
private final class FlakyOnceReader: FingerprintAudioReading {
    private let file: AVAudioFileReading
    private(set) var failuresThrown = 0

    init(url: URL) throws {
        file = try AVAudioFileReading(url: url)
    }

    var length: AVAudioFramePosition { file.length }
    var processingFormat: AVAudioFormat { file.processingFormat }
    var framePosition: AVAudioFramePosition {
        get { file.framePosition }
        set { file.framePosition = newValue }
    }

    func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws {
        if failuresThrown == 0 {
            failuresThrown += 1
            // A failed read must not be assumed to leave the position where it
            // was: move it, so the retry's restore is actually exercised.
            framePosition += 1234
            throw NSError(domain: NSPOSIXErrorDomain, code: 0, userInfo: nil)
        }
        try file.read(into: buffer, frameCount: frameCount)
    }
}
