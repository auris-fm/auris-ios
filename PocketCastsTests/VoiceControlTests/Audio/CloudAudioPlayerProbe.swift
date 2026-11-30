import AVFoundation
import XCTest
@testable import podcasts

/// Recording probe for `CloudAudioPlayerObserving`. Installed at the player's initializer, it
/// replaces the former `...ForTesting` members: the player pushes facts here and the case reads
/// them. Events fire under the player's own locks from several threads, so the probe takes its
/// own lock for every read and write — cases that poll from the test thread are synchronized
/// with the event writers (TSan-clean).
final class CloudAudioPlayerProbe: CloudAudioPlayerObserving, @unchecked Sendable {
    private let lock = NSLock()

    private var _cancelCount = 0
    private var _snapshotCount = 0
    private var _lastQueuedBytes = 0
    private var _lastNegotiatedRate: Double?
    private var _lastNaturalCatchUp: Double?
    private var _stopWaiterCount = 0
    private var _handoff: EchoReferenceHandoff?
    private var _lastProducer: EchoReferenceHandoff.ProducerIdentity?
    private var _settledIds: Set<Int> = []
    private var _lastConfirmedEpoch = 0
    private var _lastFramesEnqueued = 0
    private var _lastBuffered = 0
    private var _lastPendingNotifications = 0
    private var _playing = false
    private var _incarnation: UInt64 = 0
    private var _lastBoundaryFired = 0
    private var _lastBoundaryArmed = true
    private var _lastGateAllow = -1
    private var _gateArrivals = 0
    private var _lastGateOutcome: CloudAudioPlayer.PhysicalStopGateOutcome = .unarmed

    /// TSan-clean reads: every accessor synchronizes with the event writes.
    var cancelCount: Int { lock.lock(); defer { lock.unlock() }; return _cancelCount }
    var snapshotCount: Int { lock.lock(); defer { lock.unlock() }; return _snapshotCount }
    var lastQueuedBytes: Int { lock.lock(); defer { lock.unlock() }; return _lastQueuedBytes }
    var lastNegotiatedRate: Double? { lock.lock(); defer { lock.unlock() }; return _lastNegotiatedRate }
    var lastNaturalCatchUp: Double? { lock.lock(); defer { lock.unlock() }; return _lastNaturalCatchUp }
    var stopWaiterCount: Int { lock.lock(); defer { lock.unlock() }; return _stopWaiterCount }
    var handoff: EchoReferenceHandoff? { lock.lock(); defer { lock.unlock() }; return _handoff }
    var lastProducer: EchoReferenceHandoff.ProducerIdentity? { lock.lock(); defer { lock.unlock() }; return _lastProducer }
    var settledIds: Set<Int> { lock.lock(); defer { lock.unlock() }; return _settledIds }
    var lastConfirmedEpoch: Int { lock.lock(); defer { lock.unlock() }; return _lastConfirmedEpoch }
    var lastFramesEnqueued: Int { lock.lock(); defer { lock.unlock() }; return _lastFramesEnqueued }
    var lastBuffered: Int { lock.lock(); defer { lock.unlock() }; return _lastBuffered }
    var lastPendingNotifications: Int { lock.lock(); defer { lock.unlock() }; return _lastPendingNotifications }
    var playing: Bool { lock.lock(); defer { lock.unlock() }; return _playing }
    var incarnation: UInt64 { lock.lock(); defer { lock.unlock() }; return _incarnation }
    var lastBoundaryFired: Int { lock.lock(); defer { lock.unlock() }; return _lastBoundaryFired }
    var lastBoundaryArmed: Bool { lock.lock(); defer { lock.unlock() }; return _lastBoundaryArmed }
    var lastGateAllow: Int { lock.lock(); defer { lock.unlock() }; return _lastGateAllow }
    var gateArrivals: Int { lock.lock(); defer { lock.unlock() }; return _gateArrivals }
    var lastGateOutcome: CloudAudioPlayer.PhysicalStopGateOutcome {
        lock.lock(); defer { lock.unlock() }; return _lastGateOutcome
    }

    func cancelRequested() {
        lock.lock(); _cancelCount += 1; lock.unlock()
    }

    func timingSnapshotTaken(queuedBytes: Int) {
        lock.lock(); _snapshotCount += 1; _lastQueuedBytes = queuedBytes; lock.unlock()
    }

    func negotiatedSampleRateChanged(rate: Double) {
        lock.lock(); _lastNegotiatedRate = rate; lock.unlock()
    }

    func naturalCatchUpReached(position: Double) {
        lock.lock(); _lastNaturalCatchUp = position; lock.unlock()
    }

    func stopWaitersChanged(count: Int) {
        lock.lock(); _stopWaiterCount = count; lock.unlock()
    }

    func handoffWired(handoff: EchoReferenceHandoff?, producer: EchoReferenceHandoff.ProducerIdentity) {
        lock.lock(); _handoff = handoff; _lastProducer = producer; lock.unlock()
    }

    func renderPositionSubmitted(producer: EchoReferenceHandoff.ProducerIdentity) {
        lock.lock(); _lastProducer = producer; lock.unlock()
    }

    func displacedIdentitiesSettled(ids: Set<Int>) {
        lock.lock(); _settledIds = ids; lock.unlock()
    }

    func stopConfirmed(epoch: Int) {
        lock.lock(); _lastConfirmedEpoch = epoch; lock.unlock()
    }

    func identityChanged(producer: EchoReferenceHandoff.ProducerIdentity) {
        lock.lock(); _incarnation = producer.incarnation; _lastProducer = producer; lock.unlock()
    }

    func bufferingChanged(framesEnqueued: Int, buffered: Int) {
        lock.lock(); _lastFramesEnqueued = framesEnqueued; _lastBuffered = buffered; lock.unlock()
    }

    func pendingStopNotificationsChanged(count: Int) {
        lock.lock(); _lastPendingNotifications = count; lock.unlock()
    }

    func playingChanged(playing: Bool) {
        lock.lock(); _playing = playing; lock.unlock()
    }

    func engineGraphBuilt(incarnation: UInt64) {
        lock.lock(); _incarnation = incarnation; lock.unlock()
    }

    /// The player's current clock identity, equal to what the player submits — the probe's
    /// `incarnation` tracks the engine-graph events. The live engine and node are never
    /// handed out; a test that must render offline captures the engine via the injected
    /// `configureEngine` hook and takes the node from the engine's attached nodes.
    var producerIdentity: EchoReferenceHandoff.ProducerIdentity {
        lock.lock(); defer { lock.unlock() }
        return .init(kind: .cloud, incarnation: _incarnation)
    }

    func schedulingBoundary(firedCount: Int, armed: Bool) {
        lock.lock(); _lastBoundaryFired = firedCount; _lastBoundaryArmed = armed; lock.unlock()
    }

    func physicalStopGateChanged(
        allow: Int,
        arrivals: Int,
        outcome: CloudAudioPlayer.PhysicalStopGateOutcome
    ) {
        lock.lock()
        _lastGateAllow = allow
        _gateArrivals = arrivals
        _lastGateOutcome = outcome
        lock.unlock()
    }
}
