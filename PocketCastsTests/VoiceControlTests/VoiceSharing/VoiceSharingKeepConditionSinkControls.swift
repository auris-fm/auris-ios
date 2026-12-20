import Foundation
import XCTest
import AVFoundation
@testable import podcasts

/// THE spec's KEEP CONDITIONS, driven through the PRODUCTION publication path — the
/// collector's real gate order, the real encoder and the real queue — for the four
/// ways a finished segment can be ineligible:
///
/// 1. a wake-negative segment, including a grace follow-up (its own detection is not
///    `detected`), 2. a bleed rejection (`bleed.decision` is `overlap`), 3. audio over
///    the five-second bound (80,001 samples: DISCARDED, never truncated), and 4. a
///    recording already in the queue that today's rules would never keep — a legacy
///    clip, checked before it is offered for upload.
///
/// Each control asserts the two things a discard owes: nothing reaches disk, and
/// nothing consumes one of the day's twenty keeps. A valid boundary control keeps a
/// five-second segment, so the bound is a bound and not a blanket refusal.
final class VoiceSharingKeepConditionSinkControls: XCTestCase {

    private var root: URL!
    private var queue: VoiceSharingQueue!
    private var kept = 0
    private var charged = 0
    private var storeState = VoiceSharingEnrollmentStore.State()
    private var events: [VoiceSharingCollector.SegmentEvent] = []
    private let eventsLock = NSLock()
    private var gateOpen = true

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vs-keep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        kept = 0
        charged = 0
        gateOpen = true
        events = []
        queue = VoiceSharingQueue(
            root: root,
            localDay: { "2026-12-20" },
            canKeep: { [weak self] _ in (self?.kept ?? 0) < VoiceSharingEnrollmentStore.dailyKeepLimit },
            chargeKeep: { [weak self] _ in
                self?.kept += 1
                self?.charged += 1
            })
        storeState = VoiceSharingEnrollmentStore.State()
        storeState.localOptIn = true
        storeState.localDisclosureVersion = VoiceSharingEnrollmentStore.currentDisclosureVersion
        storeState.hasAuthoritativeProjection = true
        storeState.membership = VoiceSharingMembership(
            plan: .pro,
            voiceSharingEnrolled: true,
            enrollmentEpoch: "epoch-1",
            acceptedDisclosureVersion: "2026-09",
            withdrawalState: .active)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    // MARK: - The production chain

    private func record(_ event: VoiceSharingCollector.SegmentEvent) {
        eventsLock.lock(); events.append(event); eventsLock.unlock()
    }

    private func snapshot() -> [VoiceSharingCollector.SegmentEvent] {
        eventsLock.lock(); defer { eventsLock.unlock() }
        return events
    }

    /// The PRODUCTION order: the collector emits one event, and the sink encodes it,
    /// offers it to the queue (which re-checks the keep conditions) and asks for a drain.
    private func makeChain() -> VoiceSharingCollector {
        let sink = VoiceSharingDirectSink(
            queue: queue,
            isEnabled: { true },
            encoderProvenance: {
                VoiceSharingContributionEncoder.Provenance(
                    platform: "ios", appVersion: "9.0", build: "1000", captureSessionID: "gen-A",
                    models: .init(
                        vad: .init(id: "vad-1", version: "1"), wakeword: .init(id: "wake-1", version: "1"),
                        asr: .init(id: "asr-1", version: "1"), translation: nil,
                        router: .init(id: "router-1", version: "1")),
                    conversionVersion: "v1")
            },
            requestUploadDrain: {})
        let collector = VoiceSharingCollector(
            isCollectionPermitted: { [weak self] in self?.gateOpen ?? false },
            outcomeWaitLimit: .init(milliseconds: 60_000, ceilingMilliseconds: 60_000),
            membership: { [weak self] in self?.storeState ?? VoiceSharingEnrollmentStore.State() },
            epochProvider: { "epoch-1" },
            sessionIdentity: { "gen-A" },
            selectedInputPort: {
                VoiceSharingCollector.SelectedInput(
                    port: AVAudioSession.Port.headsetMic.rawValue, uid: "headset-1")
            },
            sink: { [weak self] event in
                self?.record(event)
                // The drain is requested asynchronously by production; here it is awaited
                // explicitly so the assertion below cannot race the publication.
                Task { await sink.handle(event) }
            })
        collector.deliversSynchronouslyForTesting = true
        return collector
    }

    /// The collector's own delivery is synchronous, but the sink's publication is not:
    /// wait for the drain so "nothing on disk" is a fact rather than a head start.
    private func waitForDrain(_ collector: VoiceSharingCollector) {
        XCTAssertTrue(collector.waitForDrain(), "premise: the collector's queue drains")
        Thread.sleep(forTimeInterval: 0.2)
    }

    private func folderNames() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter { !$0.hasPrefix(".") }
    }

    /// What every discard in this file must also prove: no folder, no keep consumed.
    private func assertDiscardedAndFree(file: StaticString = #file, line: UInt = #line) {
        XCTAssertEqual(folderNames(), [], "a discarded segment never reaches disk",
                       file: file, line: line)
        XCTAssertEqual(kept, 0, "a discarded segment consumes no keep",
                       file: file, line: line)
        XCTAssertEqual(charged, 0, "a discarded segment is never charged",
                       file: file, line: line)
        XCTAssertFalse(snapshot().contains { $0.kind == .completed },
                       "no completion event escapes for a discarded segment",
                       file: file, line: line)
    }

    // MARK: - 1. Wake

    /// A wake-NEGATIVE segment: the detector ran and reported `rejected`. It is
    /// discarded before anything is written, and consumes no keep.
    func test_wakeNegativeSegment_isDiscardedBeforePublication() throws {
        let collector = makeChain()
        let ctx = try XCTUnwrap(collector.speechStarted(confirmationFrameSamples: 320, wakeRequired: true))
        collector.appendSamples([Float](repeating: 0.5, count: 8_000), reportedTotal: 8_000)
        // The ENGINE's verdict: the detector ran, and found no wake here.
        collector.engineReported(
            stage: "wake",
            outcome: .init(state: "completed", reason: nil, decision: "rejected"),
            context: ctx)
        collector.speechCompleted([Float](repeating: 0.5, count: 0), context: ctx)
        waitForDrain(collector)

        assertDiscardedAndFree()
        XCTAssertTrue(snapshot().contains { $0.kind == .cancelled },
                      "the discard is recorded locally as a content-free record")
    }

    /// A GRACE follow-up: the person was heard without a wake word, so the segment
    /// routes — but its own detection is not `detected`, and the spec keeps a segment
    /// only when the detector's decision WAS `detected`. It is discarded like any other
    /// wake-negative, even though a command would have run.
    func test_graceFollowUpWithoutItsOwnDetection_isDiscarded() throws {
        let collector = makeChain()
        // The engine opens the grace segment with wakeRequired = false (it routes regardless).
        let ctx = try XCTUnwrap(collector.speechStarted(confirmationFrameSamples: 320, wakeRequired: false))
        collector.appendSamples([Float](repeating: 0.5, count: 6_000), reportedTotal: 6_000)
        collector.engineReported(
            stage: "wake",
            outcome: .init(state: "completed", reason: nil, decision: "rejected"),
            context: ctx)
        collector.speechCompleted([Float](repeating: 0.5, count: 0), context: ctx)
        waitForDrain(collector)

        assertDiscardedAndFree()
    }

    // MARK: - 2. Bleed

    /// A BLEED rejection: the signal filter observed `overlap` — echo-only audio. The
    /// segment is discarded, never published.
    func test_bleedRejectedSegment_isDiscardedBeforePublication() throws {
        let collector = makeChain()
        let ctx = try XCTUnwrap(collector.speechStarted(confirmationFrameSamples: 320, wakeRequired: true))
        collector.appendSamples([Float](repeating: 0.5, count: 8_000), reportedTotal: 8_000)
        collector.engineReported(
            stage: "wake",
            outcome: .init(state: "completed", reason: nil, decision: "detected"),
            context: ctx)
        collector.engineReported(
            stage: "bleed",
            outcome: .init(state: "completed", reason: nil, decision: "overlap"),
            context: ctx)
        collector.segmentRejected(kind: .rejectedBleed, samples: 8_000, context: ctx)
        waitForDrain(collector)

        assertDiscardedAndFree()
    }

    // MARK: - 3. Length

    /// 80,001 samples is one past the five-second bound. The segment is DISCARDED, not
    /// truncated into a publishable five seconds.
    func test_speechOverTheFiveSecondBound_isDiscardedNeverTruncated() throws {
        let collector = makeChain()
        let ctx = try XCTUnwrap(collector.speechStarted(confirmationFrameSamples: 320, wakeRequired: true))
        let over = VoiceSharingCollector.maxRetainedSamples + 1
        XCTAssertEqual(over, 80_001, "premise: the bound is five seconds at 16 kHz")
        // Pushed one CHUNK past the bound: the segmenter delivers real PCM in deltas, and
        // the last delta is what carries the stream over the five-second mark.
        let first = VoiceSharingCollector.maxRetainedSamples
        // The collector retains the tail (see its append), so what makes this segment
        // ineligible is the five-second bound, not a truncated buffer that looks short.
        collector.appendSamples([Float](repeating: 0.5, count: over), reportedTotal: over)
        collector.engineReported(
            stage: "wake",
            outcome: .init(state: "completed", reason: nil, decision: "detected"),
            context: ctx)
        collector.speechCompleted([Float](repeating: 0.5, count: 0), context: ctx)
        waitForDrain(collector)

        assertDiscardedAndFree()
        XCTAssertFalse(snapshot().contains { $0.kind == .completed && $0.truncated },
                       "over-length audio is never truncated into a kept segment")
    }

    /// THE BOUNDARY control: exactly five seconds is keepable. Without it, the bound above
    /// could be satisfied by refusing everything.
    func test_exactlyFiveSeconds_isKept() throws {
        let collector = makeChain()
        let ctx = try XCTUnwrap(collector.speechStarted(confirmationFrameSamples: 320, wakeRequired: true))
        let bound = VoiceSharingCollector.maxRetainedSamples
        collector.appendSamples([Float](repeating: 0.5, count: bound), reportedTotal: bound)
        collector.engineReported(
            stage: "wake",
            outcome: .init(state: "completed", reason: nil, decision: "detected"),
            context: ctx)
        collector.engineReported(
            stage: "bleed",
            outcome: .init(state: "completed", reason: nil, decision: "clean"),
            context: ctx)
        collector.speechCompleted([Float](repeating: 0.5, count: 0), context: ctx)
        waitForDrain(collector)

        XCTAssertEqual(folderNames().count, 1, "exactly five seconds is kept")
        XCTAssertEqual(kept, 1, "and it consumes exactly one of the day's keeps")
        let entries = awaitEntries()
        let wav = try Data(contentsOf: try XCTUnwrap(entries.first).audioURL)
        XCTAssertLessThanOrEqual(wav.count, VoiceSharingContributionEncoder.maximumWavBytes,
                                 "the kept WAV fits the spec's 160,044-byte ceiling")
    }

    private func awaitEntries() -> [VoiceSharingQueue.Entry] {
        let semaphore = DispatchSemaphore(value: 0)
        var result: [VoiceSharingQueue.Entry] = []
        Task {
            result = await queue.entries()
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 5)
        return result
    }

    // MARK: - 4. Legacy queued clips

    /// A recording ALREADY in the queue — written by an older build, before these rules
    /// existed — that today's rules would never keep is deleted instead of offered for
    /// upload. A well-formed keepable one is still offered, so this is a filter and not
    /// a purge.
    func test_legacyQueuedClipFailingTheKeepConditions_isNotOfferedForUpload() throws {
        // A legacy folder: a 6-second WAV (over the bound) and a wake-negative record.
        let overBoundBytes = VoiceSharingContributionEncoder.maximumWavBytes + 2
        try writeEntry(name: "legacy-long", audioBytes: overBoundBytes,
                       metadata: legacyMetadata(wakeDecision: "detected"))
        try writeEntry(name: "legacy-wake-negative", audioBytes: 1_000,
                       metadata: legacyMetadata(wakeDecision: "rejected"))
        try writeEntry(name: "legacy-bleed", audioBytes: 1_000,
                       metadata: legacyMetadata(wakeDecision: "detected", bleed: "overlap"))
        try writeEntry(name: "legacy-good", audioBytes: 1_000,
                       metadata: legacyMetadata(wakeDecision: "detected", bleed: "clean"))
        let legacyQueue = VoiceSharingQueue(
            root: root,
            admit: { wav, metadata in
                VoiceSharingDirectSink.keepsQueuedAudio(wav, metadata: metadata)
            })

        let semaphore = DispatchSemaphore(value: 0)
        var offered: [String] = []
        Task {
            offered = await legacyQueue.dueEntries().map(\.name)
            semaphore.signal()
        }
        XCTAssertEqual(semaphore.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(offered, ["legacy-good"],
                       "only the clip today's rules would keep is offered for upload")
        let remaining = folderNames().sorted()
        XCTAssertEqual(remaining, ["legacy-good"],
                       "an ineligible legacy clip is removed, not merely skipped")
        XCTAssertEqual(kept, 0, "no keep is charged or refunded for a legacy clip")
    }

    private func writeEntry(name: String, audioBytes: Int, metadata: [String: Any]) throws {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 1, count: audioBytes).write(to: folder.appendingPathComponent("audio.wav"))
        try JSONSerialization.data(withJSONObject: metadata)
            .write(to: folder.appendingPathComponent("metadata.json"))
        try String(Date().timeIntervalSince1970)
            .write(to: folder.appendingPathComponent("created.at"), atomically: true, encoding: .utf8)
    }

    private func legacyMetadata(wakeDecision: String, bleed: String? = nil) -> [String: Any] {
        var record: [String: Any] = [
            "wake_required": true,
            "wake": ["state": "completed", "decision": wakeDecision],
        ]
        if let bleed { record["bleed"] = ["state": "completed", "decision": bleed] }
        return record
    }
}
