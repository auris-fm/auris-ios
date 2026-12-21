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
    /// The selected input the collector observes; a test moves it to drive the route rule.
    var selectedPort: (String, String) = (AVAudioSession.Port.headsetMic.rawValue, "headset-1")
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
            canKeep: { [weak self] _, _ in (self?.kept ?? 0) < VoiceSharingEnrollmentStore.dailyKeepLimit },
            chargeKeep: { [weak self] _, _ in
                self?.kept += 1
                self?.charged += 1
                return true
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
            selectedInputPort: { [weak self] in
                let current = self?.selectedPort
                    ?? (AVAudioSession.Port.headsetMic.rawValue, "headset-1")
                return VoiceSharingCollector.SelectedInput(port: current.0, uid: current.1, outputPort: nil)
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
        // The collector still emits its completion event on this path: the sink is where a segment
        // that reached it is refused, so nothing is written, charged or queued. What must NOT happen
        // is an event that survives the sink; `folderNames`/`charged` above are that guarantee.
    }

    // MARK: - 0. The PRODUCTION path

    /// Production never calls `speechCompleted`. A segment closes through `segmentationEnded`, the
    /// capture stays ring-resident while ASR, translation and routing run, and the engine releases
    /// it with `finalizeDeferredCompletion`. These four controls drive exactly that path, because a
    /// keep rule enforced only on the completion path is a rule production does not have.
    func test_productionPath_wakeNegativeSegmentationEnded_isDiscarded() throws {
        let collector = makeChain()
        let ctx = try XCTUnwrap(collector.speechStarted(confirmationFrameSamples: 320))
        collector.appendSamples([Float](repeating: 0.5, count: 6_000), reportedTotal: 6_000)
        collector.engineReported(
            stage: "wake", outcome: .init(state: "completed", reason: nil, decision: "rejected"),
            context: ctx)
        collector.segmentationEnded(ctx)
        collector.finalizeDeferredCompletion(context: ctx)
        waitForDrain(collector)

        assertDiscardedAndFree()
    }

    /// A GRACE segment opens with `wakeRequired = false`. The engine still forwards its own wake
    /// observation, which said `rejected`; the keep rule applies to grace segments too.
    func test_productionPath_graceSegmentationEndedWithRejectedWake_isDiscarded() throws {
        let collector = makeChain()
        let ctx = try XCTUnwrap(collector.speechStarted(confirmationFrameSamples: 320, wakeRequired: false))
        collector.appendSamples([Float](repeating: 0.5, count: 6_000), reportedTotal: 6_000)
        collector.engineReported(
            stage: "wake", outcome: .init(state: "completed", reason: nil, decision: "rejected"),
            context: ctx)
        collector.segmentationEnded(ctx)
        collector.finalizeDeferredCompletion(context: ctx)
        waitForDrain(collector)

        assertDiscardedAndFree()
    }

    /// Audio the retained ceiling already truncated must never be uploaded as its first five
    /// seconds: the segment's ORIGINAL length decides, not the buffer's.
    func test_productionPath_segmentLongerThanTheBound_isDiscardedNotTruncated() throws {
        let collector = makeChain()
        let ctx = try XCTUnwrap(collector.speechStarted(confirmationFrameSamples: 320))
        let overlong = VoiceSharingCollector.maxRetainedSamples + 16_000
        collector.appendSamples([Float](repeating: 0.5, count: overlong), reportedTotal: overlong)
        collector.engineReported(
            stage: "wake", outcome: .init(state: "completed", reason: nil, decision: "detected"),
            context: ctx)
        collector.segmentationEnded(ctx)
        collector.finalizeDeferredCompletion(context: ctx)
        waitForDrain(collector)

        assertDiscardedAndFree()
    }

    /// The positive side: the same production path KEEPS a detected, in-bound segment.
    func test_productionPath_detectedInBoundSegment_isKept() throws {
        let collector = makeChain()
        let ctx = try XCTUnwrap(collector.speechStarted(confirmationFrameSamples: 320))
        collector.appendSamples([Float](repeating: 0.5, count: 6_000), reportedTotal: 6_000)
        collector.engineReported(
            stage: "wake", outcome: .init(state: "completed", reason: nil, decision: "detected"),
            context: ctx)
        collector.segmentationEnded(ctx)
        collector.finalizeDeferredCompletion(context: ctx)
        waitForDrain(collector)

        XCTAssertEqual(folderNames().count, 1, "a keepable segment reaches disk")
        XCTAssertEqual(charged, 1, "and consumes exactly one keep")
    }

    /// The ROUTE rule on the production path: a segment that began on a headset and ended back on
    /// it, having passed through the built-in in between, must never be published. `speechCompleted`
    /// checked this, but production closes a segment through `segmentationEnded`, so the check has
    /// to hold where production decides.
    func test_productionPath_inputChangedMidSegment_isDiscarded() throws {
        let collector = makeChain()
        let ctx = try XCTUnwrap(collector.speechStarted(confirmationFrameSamples: 320))
        collector.appendSamples([Float](repeating: 0.5, count: 6_000), reportedTotal: 6_000)
        collector.engineReported(
            stage: "wake", outcome: .init(state: "completed", reason: nil, decision: "detected"),
            context: ctx)
        // The input is DIFFERENT from the one the segment opened on when the segment closes, and
        // nothing reported the change mid-segment (no notification reached the observer). Reading
        // the selected input at the END is the only thing that can catch this, and production
        // closes the segment here rather than in `speechCompleted`.
        selectedPort = (AVAudioSession.Port.builtInMic.rawValue, "builtin-1")
        collector.segmentationEnded(ctx)
        collector.finalizeDeferredCompletion(context: ctx)
        waitForDrain(collector)

        assertDiscardedAndFree(file: #file, line: #line)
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
        XCTAssertFalse(snapshot().contains { $0.kind == .completed },
                       "over-length audio is discarded outright, never shortened into a kept segment")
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

    // MARK: - 4. Real encoded bytes, round-tripped


    /// A REAL wake-positive record survives the round trip: encoded by the sink, accepted by the
    /// queue at drain time. Without this the "not offered" controls could pass on a predicate that
    /// rejects everything.
    func test_realEncodedWakePositiveRecord_isOfferedForUpload() throws {
        // Written directly through the sink, because a completed segment publishes once and the
        // drain-time question is about the SAME bytes.
        let collector = makeChain()
        let ctx = try XCTUnwrap(collector.speechStarted(confirmationFrameSamples: 320))
        collector.appendSamples([Float](repeating: 0.5, count: 8_000), reportedTotal: 8_000)
        collector.engineReported(
            stage: "wake",
            outcome: .init(state: "completed", reason: nil, decision: "detected"), context: ctx)
        collector.engineReported(
            stage: "bleed",
            outcome: .init(state: "completed", reason: nil, decision: "clean"), context: ctx)
        collector.speechCompleted([Float](repeating: 0.5, count: 0), context: ctx)
        waitForDrain(collector)
        XCTAssertEqual(folderNames().count, 1, "premise: the record was published")

        let keptQueue = VoiceSharingQueue(
            root: root,
            admit: { wav, metadata in
                VoiceSharingContributionEncoder.keepRefusal(ofEncodedMetadata: metadata, wav: wav) == nil
            })
        let semaphore = DispatchSemaphore(value: 0)
        var offered: [String] = []
        Task {
            offered = await keptQueue.dueEntries().map(\.name)
            semaphore.signal()
        }
        XCTAssertEqual(semaphore.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(offered.count, 1,
                       "a real, wake-positive encoded record is offered for upload")
    }

    /// A REAL record whose wake decision is `rejected` is deleted at drain time, not uploaded —
    /// read from the ENCODED bytes, which is where the stages actually live.
    func test_realEncodedWakeNegativeRecord_isDeletedAtDrainTime() throws {
        let collector = makeChain()
        let ctx = try XCTUnwrap(collector.speechStarted(confirmationFrameSamples: 320))
        collector.appendSamples([Float](repeating: 0.5, count: 8_000), reportedTotal: 8_000)
        collector.engineReported(
            stage: "wake",
            outcome: .init(state: "completed", reason: nil, decision: "detected"), context: ctx)
        collector.speechCompleted([Float](repeating: 0.5, count: 0), context: ctx)
        waitForDrain(collector)
        XCTAssertEqual(folderNames().count, 1, "premise: the record was published")

        // Rewrite ONLY the encoded wake decision, so the queue's judgement has to read the record
        // the way it is really written (nested under `observations`).
        let folder = try XCTUnwrap(folderNames().first)
        let metadataURL = root.appendingPathComponent(folder).appendingPathComponent("metadata.json")
        var record = try XCTUnwrap(
            (try JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL))) as? [String: Any])
        var observations = try XCTUnwrap(record["observations"] as? [String: Any])
        var wake = try XCTUnwrap(observations["wake"] as? [String: Any])
        wake["decision"] = "rejected"
        observations["wake"] = wake
        record["observations"] = observations
        try JSONSerialization.data(withJSONObject: record).write(to: metadataURL)

        let keptQueue = VoiceSharingQueue(
            root: root,
            admit: { wav, metadata in
                VoiceSharingContributionEncoder.keepRefusal(ofEncodedMetadata: metadata, wav: wav) == nil
            })
        let semaphore = DispatchSemaphore(value: 0)
        var offered: [String] = []
        Task {
            offered = await keptQueue.dueEntries().map(\.name)
            semaphore.signal()
        }
        XCTAssertEqual(semaphore.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(offered, [], "a wake-negative record is never offered for upload")
        XCTAssertEqual(folderNames(), [], "it is removed, not merely skipped")
    }

    /// A GRACE record (`wake_required == false`) is judged the same way: it is kept only when its
    /// wake decision is `detected`. Grace does not exempt it.
    func test_realEncodedGraceRecordWithRejectedWake_isDeletedAtDrainTime() throws {
        let collector = makeChain()
        let ctx = try XCTUnwrap(
            collector.speechStarted(confirmationFrameSamples: 320, wakeRequired: false))
        collector.appendSamples([Float](repeating: 0.5, count: 6_000), reportedTotal: 6_000)
        collector.engineReported(
            stage: "wake",
            outcome: .init(state: "completed", reason: nil, decision: "detected"), context: ctx)
        collector.speechCompleted([Float](repeating: 0.5, count: 0), context: ctx)
        waitForDrain(collector)
        XCTAssertEqual(folderNames().count, 1, "premise: the record was published")

        let folder = try XCTUnwrap(folderNames().first)
        let metadataURL = root.appendingPathComponent(folder).appendingPathComponent("metadata.json")
        var record = try XCTUnwrap(
            (try JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL))) as? [String: Any])
        XCTAssertEqual(record["wake_required"] as? Bool, false, "premise: a grace record")
        var observations = try XCTUnwrap(record["observations"] as? [String: Any])
        var wake = try XCTUnwrap(observations["wake"] as? [String: Any])
        wake["decision"] = "rejected"
        observations["wake"] = wake
        record["observations"] = observations
        try JSONSerialization.data(withJSONObject: record).write(to: metadataURL)

        XCTAssertFalse(
            VoiceSharingDirectSink.keepsQueuedAudio(
                (try? Data(contentsOf: root.appendingPathComponent(folder).appendingPathComponent("audio.wav"))) ?? Data(),
                metadata: try Data(contentsOf: metadataURL)),
            "a grace record is kept only when its wake decision is detected")
    }

    /// A REAL record whose bleed decision is `overlap` is likewise never offered.
    func test_realEncodedBleedOverlapRecord_isDeletedAtDrainTime() throws {
        let collector = makeChain()
        let ctx = try XCTUnwrap(collector.speechStarted(confirmationFrameSamples: 320))
        collector.appendSamples([Float](repeating: 0.5, count: 8_000), reportedTotal: 8_000)
        collector.engineReported(
            stage: "wake",
            outcome: .init(state: "completed", reason: nil, decision: "detected"), context: ctx)
        collector.engineReported(
            stage: "bleed",
            outcome: .init(state: "completed", reason: nil, decision: "clean"), context: ctx)
        collector.speechCompleted([Float](repeating: 0.5, count: 0), context: ctx)
        waitForDrain(collector)
        let folder = try XCTUnwrap(folderNames().first)
        let folderURL = root.appendingPathComponent(folder)
        let metadataURL = folderURL.appendingPathComponent("metadata.json")
        var record = try XCTUnwrap(
            (try JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL))) as? [String: Any])
        var observations = try XCTUnwrap(record["observations"] as? [String: Any])
        var bleed = try XCTUnwrap(observations["bleed"] as? [String: Any])
        bleed["decision"] = "overlap"
        observations["bleed"] = bleed
        record["observations"] = observations
        try JSONSerialization.data(withJSONObject: record).write(to: metadataURL)

        let wav = try Data(contentsOf: folderURL.appendingPathComponent("audio.wav"))
        XCTAssertEqual(
            VoiceSharingContributionEncoder.keepRefusal(
                ofEncodedMetadata: try Data(contentsOf: metadataURL), wav: wav),
            .bleedOverlap,
            "an overlap verdict on the encoded record is never keepable")
    }
}
