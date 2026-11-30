import XCTest
import AVFoundation
@testable import podcasts

/// Contract (@spec, 2026-10-18): queue emptiness is NOT proof that scheduled audio finished
/// rendering, and must not trigger a stop/rotation that discards still-pending audible work. The
/// rendering incarnation stays alive until MEASURED render progress drains its scheduled frames —
/// or an explicit stop/reset. Recorded emitted ranges are historical evidence for THAT incarnation;
/// a reset retires the current mapping, and a late position from a retired clock establishes no
/// new anchor.
final class RenderLifecycleControlTests: XCTestCase {


    /// `done` ends network delivery, not scheduled playback. The real engine renders offline so
    /// its counter advances only when this fixture renders actual scheduled PCM, without hardware.
    @MainActor
    func testServerDoneWaitsForScheduledAudioBeforeStoppingTheEngine() throws {
        try withPendingOfflineAudio { player, engine, node, output, scheduledSamples in
            controls.armPhysicalStopGate(allow: 0)
            let drainClaimed = DispatchSemaphore(value: 0)
            player.claimReached = drainClaimed
            player.finish()
            XCTAssertEqual(drainClaimed.wait(timeout: .now() + 2), .success, "premise: the runner claimed this finish")
            let pendingDeadline = Date().addingTimeInterval(0.1)
            while Date() < pendingDeadline && probe.gateArrivals == 0 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            }
            XCTAssertEqual(probe.gateArrivals, 0,
                           "server done attempted to stop with scheduled audio still unheard")
            // Advance the SAME production node through its remaining PCM, not a synthetic counter.
            let renderDeadline = Date().addingTimeInterval(2)
            while (player.renderPosition(of: node)?.renderedFrames ?? 0) < Double(scheduledSamples)
                && Date() < renderDeadline {
                XCTAssertEqual(try engine.renderOffline(1_024, to: output), .success)
            }
            let stopDeadline = Date().addingTimeInterval(2)
            while probe.gateArrivals == 0 && Date() < stopDeadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            }
            XCTAssertEqual(probe.gateArrivals, 1, "the completed render must reach a physical stop")
            let atStop = try XCTUnwrap(player.renderPosition(of: node))
            XCTAssertGreaterThanOrEqual(atStop.renderedFrames, Double(scheduledSamples))
            controls.openPhysicalStopGate()
        }
    }

    /// AUDIO SCHEDULED BEFORE THE NODE RENDERS MUST STILL BE MARKED.
    ///
    /// The position read is PURE, so it cannot be what takes the mark: the mark comes from the
    /// per-block render observation. Taking it from the read instead leaves audio scheduled
    /// entirely before the first render — the ordinary case, and what this fixture does — unmarked,
    /// reporting `first_audible=absent` for a turn the user heard.
    @MainActor
    func testAudioScheduledBeforeRenderingIsStillMarkedAudible() throws {
        try withPendingOfflineAudio { player, engine, node, output, scheduledSamples in
            // Premise: everything was scheduled before anything rendered, which is the case that
            // went unmarked. If this ever stops holding the test proves nothing.
            XCTAssertEqual(player.firstAudibleHostSeconds, nil,
                           "premise: nothing is audible before the node renders")

            // Render real PCM through the production node so its counter advances, and let the
            // player's own runner run: the mark is taken by an observation the PLAYER makes, not
            // by anything this test does. Asserting straight after rendering measured only that
            // the test had not given the player a chance to look, and failed for that reason.
            let deadline = Date().addingTimeInterval(3)
            while player.firstAudibleHostSeconds == nil && Date() < deadline {
                if (player.renderPosition(of: node)?.renderedFrames ?? 0) < 4_096 {
                    XCTAssertEqual(try engine.renderOffline(1_024, to: output), .success)
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }

            let marked = player.firstAudibleHostSeconds
            XCTAssertNotNil(
                marked,
                "audio that rendered after being scheduled was never marked audible, so the turn"
                + " reports first_audible=absent although the user heard it"
            )
            if let marked {
                XCTAssertGreaterThan(marked, 0, "the mark must be a real monotonic instant")
                XCTAssertLessThanOrEqual(
                    marked, CACurrentMediaTime(),
                    "the mark cannot be in the future"
                )
            }
            _ = scheduledSamples
        }
    }

    /// A reply's audio that renders while the DRAIN waits must be marked by the drain.
    ///
    /// A short reply is finished before its audio is heard: the runner leaves its playback loop for
    /// the drain, which waits for the node to render what was scheduled and then stops, and the stop
    /// clears the mark. The per-block observation lives in the playback loop, so while the runner
    /// sits in the drain only the drain's own wait loop can take the mark. The stop gate holds the
    /// stop open so the mark can be read before it is cleared, and the node renders only when this
    /// test renders it, so the order is fixed rather than a race.
    @MainActor
    func testTheDrainMarksAudioThatRendersWhileItWaits() throws {
        // No initial render: a render before the finish would let the playback loop mark first.
        try withPendingOfflineAudio(rendersInitialQuantum: false) { player, engine, node, output, scheduledSamples in
            XCTAssertNil(player.firstAudibleHostSeconds,
                         "premise: nothing is marked before the turn is finished")
            controls.armPhysicalStopGate(allow: 0)
            let drainClaimed = DispatchSemaphore(value: 0)
            player.claimReached = drainClaimed
            player.finish()
            XCTAssertEqual(drainClaimed.wait(timeout: .now() + 2), .success,
                           "premise: the runner left its playback loop for the drain")
            XCTAssertNil(player.firstAudibleHostSeconds,
                         "premise: nothing has rendered while the drain waits")

            let deadline = Date().addingTimeInterval(1.5)
            while player.firstAudibleHostSeconds == nil && Date() < deadline {
                if (player.renderPosition(of: node)?.renderedFrames ?? 0) < Double(scheduledSamples / 2) {
                    XCTAssertEqual(try engine.renderOffline(1_024, to: output), .success)
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }

            XCTAssertEqual(probe.gateArrivals, 0,
                           "premise: the stop is still held, so the mark was not read after it")
            XCTAssertNotNil(
                player.firstAudibleHostSeconds,
                "audio rendered while the drain waited was never marked, and the stop that follows"
                + " clears the mark, so the turn would report first_audible=absent")
            controls.openPhysicalStopGate()
        }
    }

    @MainActor
    func testCancelPreemptsFinishWhileScheduledAudioHasNotRendered() throws {
        try withPendingOfflineAudio { player, _, _, _, _ in
            controls.armPhysicalStopGate(allow: 0)
            let claimed = DispatchSemaphore(value: 0)
            player.claimReached = claimed
            let finished = player.finish()
            XCTAssertEqual(claimed.wait(timeout: .now() + 2), .success)
            let cancelled = player.cancel()
            let deadline = Date().addingTimeInterval(1)
            while probe.gateArrivals == 0 && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            }
            XCTAssertEqual(probe.gateArrivals, 1, "cancel must preempt held render progress promptly")
            controls.openPhysicalStopGate()
            while probe.lastConfirmedEpoch < cancelled && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            }
            XCTAssertGreaterThan(cancelled, finished)
            XCTAssertEqual(probe.lastConfirmedEpoch, cancelled, "cancel arriving during catch-up owns the actual stop")
            XCTAssertEqual(probe.lastPendingNotifications, 0)
        }
    }

    @MainActor
    func testFinishHasAFiniteDeadlineWhenTheRendererMakesNoProgress() throws {
        try withPendingOfflineAudio { player, _, node, _, scheduledSamples in
            controls.armPhysicalStopGate(allow: 0)
            let claimed = DispatchSemaphore(value: 0)
            player.claimReached = claimed
            player.finish()
            XCTAssertEqual(claimed.wait(timeout: .now() + 2), .success)
            let deadline = Date().addingTimeInterval(4.5)
            while probe.gateArrivals == 0 && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            }
            XCTAssertEqual(probe.gateArrivals, 1, "a renderer with no progress must not retain the drain forever")
            XCTAssertLessThan(try XCTUnwrap(player.renderPosition(of: node)).renderedFrames, Double(scheduledSamples),
                              "the fixture must genuinely leave render progress held")
            controls.openPhysicalStopGate()
        }
    }

    @MainActor
    func testTimingSeparatesEmptyQueueFromUnrenderedAudioAtCancel() throws {
        let lock = NSLock()
        var summary: CloudPlaybackTiming.Event?
        let timing = CloudPlaybackTiming(turn: "synthetic", enabled: true, minimumInterval: 0, emit: { event in
            if event.stage == "stop_requested" { lock.lock(); summary = event; lock.unlock() }
        })
        try withPendingOfflineAudio(timing: timing) { player, _, _, _, scheduledSamples in
            let cancelled = player.cancel()
            let deadline = Date().addingTimeInterval(2)
            while probe.lastConfirmedEpoch < cancelled && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            }
            lock.lock()
            let captured = summary
            lock.unlock()
            let event = try XCTUnwrap(captured)
            XCTAssertEqual(event.state.queuedBytes, 0)
            XCTAssertEqual(event.state.queuedFrames, 0)
            XCTAssertEqual(event.state.scheduledFrames, Double(scheduledSamples))
            XCTAssertLessThan(try XCTUnwrap(event.state.renderedFrames), Double(scheduledSamples))
            XCTAssertEqual(event.state.reason, "cancel")
        }
    }

    nonisolated(unsafe) private var probe: CloudAudioPlayerProbe!

    nonisolated(unsafe) private var controls: CloudAudioPlayerControls!

    private func withPendingOfflineAudio(
        timing: CloudPlaybackTiming? = nil,
        rendersInitialQuantum: Bool = true,
        naturalCatchUp: ((Double) -> Void)? = nil,
        _ body: (CloudAudioPlayer, AVAudioEngine, AVAudioPlayerNode, AVAudioPCMBuffer, Int) throws -> Void
    ) throws {
        let outputFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let engineBox = OfflineEngineBox()
        let nodeBox = OfflineNodeBox()
        let reference = PlaybackEchoReference()
        let handoff = EchoReferenceHandoff(reference: reference, capacity: 16)
        defer { withExtendedLifetime(handoff) {} }
        let probe = CloudAudioPlayerProbe()
        let controls = CloudAudioPlayerControls()
        let player = CloudAudioPlayer(
            timingEnabled: timing != nil,
            outputIsAvailable: { true },
            configureEngine: { engine in
                try engine.enableManualRenderingMode(.offline, format: outputFormat, maximumFrameCount: 4_096)
                engineBox.engine = engine
            },
            observer: probe,
            onNaturalCatchUp: naturalCatchUp,
            onEngineGraph: { _, node in nodeBox.node = node },
            controls: controls
        )
        self.probe = probe
        self.controls = controls
        player.emittedPCMReference = reference
        player.echoReferenceHandoff = handoff // Production assembly retains and wires both halves.
        // Retain the actual stop notification path so confirmation is observable without a sink.
        controls.setStopNotificationCapture({ _, confirm in confirm() })
        player.setNegotiatedCodec(CloudAudioCodec(name: "pcm_s16le@16k")!)
        defer {
            controls.openPhysicalStopGate()
            let cancelled = player.cancel()
            let cleanupDeadline = Date().addingTimeInterval(2)
            while probe.lastConfirmedEpoch < cancelled && Date() < cleanupDeadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            }
            XCTAssertGreaterThanOrEqual(probe.lastConfirmedEpoch, cancelled, "cleanup must settle before shared hooks reset")
            XCTAssertTrue(player.shutdownForTimingTesting())
        }
        let scheduledSamples = 22_400
        var data = Data()
        withUnsafeBytes(of: Int16(2_000)) { raw in
            for _ in 0..<3_200 { data.append(contentsOf: raw) }
        }
        for _ in 0..<7 {
            player.enqueue(CloudAudioFrame(data: data, timingReceipt: timing?.received(byteCount: data.count)))
        }
        let scheduledDeadline = Date().addingTimeInterval(3)
        while Date() < scheduledDeadline && reference.streamIndex < scheduledSamples {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertEqual(reference.streamIndex, scheduledSamples, "premise: the real runner scheduled every sample")
        let engine = try XCTUnwrap(engineBox.engine)
        let node = try XCTUnwrap(nodeBox.node)
        XCTAssertEqual(engine.manualRenderingMode, .offline)
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 4_096))
        if rendersInitialQuantum {
            XCTAssertEqual(try engine.renderOffline(128, to: output), .success)
            let initial = try XCTUnwrap(player.renderPosition(of: node), "premise: the real node rendered the initial quantum")
            XCTAssertLessThan(initial.renderedFrames, Double(scheduledSamples - 8_000),
                              "premise: scheduled audio remains at done")
        }
        try body(player, engine, node, output, scheduledSamples)
    }

    /// Reading the render position must not re-enter the first-audible mark.
    ///
    /// If the read took the mark, it would call `noteFirstAudibleIfRendering()`, which reads the
    /// position again through that same function. While the node has rendered but the mark is still
    /// unset, the two recurse until the stack overflows — crashing EVERY cloud answer that plays
    /// audio. Reaching it needs a control that both renders audio and then reads the position with
    /// the mark unset; this one does both, through the player's real API.
    ///
    /// The property is structural, not an ordering tweak: the read is pure and the mark has one
    /// writer, so there is no path from the read back into it. A reordered version still recurses.
    @MainActor
    func testReadingTheRenderPositionDoesNotReenterTheFirstAudibleMark() throws {
        try withPendingOfflineAudio { player, engine, node, _, _ in
            XCTAssertNil(
                player.firstAudibleHostSeconds,
                "premise: the mark must still be unset, or the re-entrancy cannot happen")

            // The precondition of the crash, stated rather than assumed: the node HAS rendered, so
            // the read returns an anchor, and the mark is still unset — the state in which a read
            // that took the mark would call back into itself.
            _ = try engine.renderOffline(1_024, to: try XCTUnwrap(
                AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!,
                                 frameCapacity: 4_096)))

            let anchor = player.renderPosition(of: node)
            XCTAssertNotNil(anchor, "premise: the real node has rendered, so the read returns a position")
        }
    }

    /// Queue emptiness must preserve the current clock while measured scheduled audio remains.
    /// After real catch-up retires that clock, its old observations must be refused.
    @MainActor
    func testQueueEmptinessDoesNotRetireRangesWithPendingAudibleWork() throws {
        let catchUpBox = CatchUpBox()
        defer { catchUpBox.release() }
        try withPendingOfflineAudio(naturalCatchUp: { position in
            catchUpBox.entered(position)
        }) { player, engine, node, output, scheduledSamples in
            let identity = probe.producerIdentity
            let handoff = try XCTUnwrap(probe.handoff)
            let reference = try XCTUnwrap(player.emittedPCMReference)
            let pending = try XCTUnwrap(player.renderPosition(of: node))
            XCTAssertLessThan(pending.renderedFrames, Double(scheduledSamples))
            XCTAssertEqual(probe.lastBuffered, 0)
            XCTAssertEqual(probe.producerIdentity, identity)
            handoff.submitRenderPosition(pending, producer: identity)
            handoff.drain()
            XCTAssertNotNil(reference.currentRenderAnchor, "the current clock's measured position must map")

            var caughtUp = pending.renderedFrames
            let renderDeadline = Date().addingTimeInterval(1)
            while caughtUp < Double(scheduledSamples)
                && Date() < renderDeadline {
                XCTAssertEqual(try engine.renderOffline(1_024, to: output), .success)
                caughtUp = try XCTUnwrap(player.renderPosition(of: node)).renderedFrames
            }
            XCTAssertEqual(catchUpBox.waitEntered(timeout: 1), .success,
                           "premise: the natural catch-up path actually entered the pre-reset hold")
            XCTAssertGreaterThanOrEqual(catchUpBox.measuredPosition ?? 0, Double(scheduledSamples))
            catchUpBox.release()
            let retirementDeadline = Date().addingTimeInterval(2)
            while probe.producerIdentity == identity && Date() < retirementDeadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            }
            XCTAssertNotEqual(probe.producerIdentity, identity)
            XCTAssertTrue(catchUpBox.wasReleased, "the measured natural stop must be released, not time out")
            reference.recordRenderPosition(nil)
            handoff.submitRenderPosition(pending, producer: identity)
            handoff.drain()
            XCTAssertNil(reference.currentRenderAnchor, "a retired clock must not reuse its old ranges")
        }
    }
}

/// Thread-safe box for the injected natural catch-up control: records the measured position,
/// signals entry, and holds the runner until released (the hold the old callback provided).
private final class CatchUpBox: @unchecked Sendable {
    private let lock = NSLock()
    private let enteredSignal = DispatchSemaphore(value: 0)
    private let releaseSignal = DispatchSemaphore(value: 0)
    private var position: Double?
    private(set) var wasReleased = false

    func entered(_ p: Double) {
        lock.lock(); position = p; lock.unlock()
        enteredSignal.signal()
        wasReleased = releaseSignal.wait(timeout: .now() + 2) == .success
    }

    func waitEntered(timeout: TimeInterval) -> DispatchTimeoutResult {
        enteredSignal.wait(timeout: .now() + timeout)
    }

    var measuredPosition: Double? {
        lock.lock(); defer { lock.unlock() }
        return position
    }

    func release() {
        releaseSignal.signal()
    }
}

/// Test-local capture of the live offline engine, taken via the injected `configureEngine`
/// hook — the probe never hands out the live graph.
private final class OfflineEngineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: AVAudioEngine?
    var engine: AVAudioEngine? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// Test-local capture of the runner-built node, taken via the injected `onEngineGraph` hook.
private final class OfflineNodeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: AVAudioPlayerNode?
    var node: AVAudioPlayerNode? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
