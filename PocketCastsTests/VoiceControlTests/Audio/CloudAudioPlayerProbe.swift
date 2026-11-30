import AVFoundation
import XCTest
@testable import podcasts

/// Recording probe for `CloudAudioPlayerObserving`. Installed at the player's initializer, it
/// replaces the former `...ForTesting` members: the player pushes facts here and the case reads
/// them. Events fire under the player's own locks from several threads, so the probe takes its
/// own lock and never calls back into the player.
final class CloudAudioPlayerProbe: CloudAudioPlayerObserving, @unchecked Sendable {
    private let lock = NSLock()

    private(set) var cancelCount = 0
    private(set) var snapshotCount = 0
    private(set) var lastQueuedBytes = 0
    private(set) var lastNegotiatedRate: Double?
    private(set) var lastNaturalCatchUp: Double?
    private(set) var stopWaiterCount = 0
    private(set) var handoff: EchoReferenceHandoff?
    private(set) var lastProducer: EchoReferenceHandoff.ProducerIdentity?
    private(set) var settledIds: Set<Int> = []
    private(set) var lastConfirmedEpoch = 0
    private(set) var lastFramesEnqueued = 0
    private(set) var lastBuffered = 0
    private(set) var lastPendingNotifications = 0
    private(set) var playing = false
    private(set) var engine: AVAudioEngine?
    private(set) var node: AVAudioPlayerNode?
    private(set) var incarnation: UInt64 = 0
    private(set) var lastBoundaryFired = 0
    private(set) var lastBoundaryArmed = true
    private(set) var lastGateAllow = -1
    private(set) var gateArrivals = 0
    private(set) var lastGateOutcome: CloudAudioPlayer.PhysicalStopGateOutcome = .unarmed

    func cancelRequested() {
        lock.lock(); cancelCount += 1; lock.unlock()
    }

    func timingSnapshotTaken(queuedBytes: Int) {
        lock.lock(); snapshotCount += 1; lastQueuedBytes = queuedBytes; lock.unlock()
    }

    func negotiatedSampleRateChanged(rate: Double) {
        lock.lock(); lastNegotiatedRate = rate; lock.unlock()
    }

    func naturalCatchUpReached(position: Double) {
        lock.lock(); lastNaturalCatchUp = position; lock.unlock()
    }

    func stopWaitersChanged(count: Int) {
        lock.lock(); stopWaiterCount = count; lock.unlock()
    }

    func handoffWired(handoff: EchoReferenceHandoff?, producer: EchoReferenceHandoff.ProducerIdentity) {
        lock.lock(); self.handoff = handoff; lastProducer = producer; lock.unlock()
    }

    func renderPositionSubmitted(producer: EchoReferenceHandoff.ProducerIdentity) {
        lock.lock(); lastProducer = producer; lock.unlock()
    }

    func displacedIdentitiesSettled(ids: Set<Int>) {
        lock.lock(); settledIds = ids; lock.unlock()
    }

    func stopConfirmed(epoch: Int) {
        lock.lock(); lastConfirmedEpoch = epoch; lock.unlock()
    }

    func identityChanged(producer: EchoReferenceHandoff.ProducerIdentity) {
        lock.lock(); incarnation = producer.incarnation; lastProducer = producer; lock.unlock()
    }

    func bufferingChanged(framesEnqueued: Int, buffered: Int) {
        lock.lock(); lastFramesEnqueued = framesEnqueued; lastBuffered = buffered; lock.unlock()
    }

    func pendingStopNotificationsChanged(count: Int) {
        lock.lock(); lastPendingNotifications = count; lock.unlock()
    }

    func playingChanged(playing: Bool) {
        lock.lock(); self.playing = playing; lock.unlock()
    }

    func engineGraphBuilt(engine: AVAudioEngine, node: AVAudioPlayerNode, incarnation: UInt64) {
        lock.lock()
        self.engine = engine
        self.node = node
        self.incarnation = incarnation
        lock.unlock()
    }

    /// The player's current clock identity, equal to what the player submits — the probe's
    /// `incarnation` tracks the engine-graph events.
    var producerIdentity: EchoReferenceHandoff.ProducerIdentity {
        lock.lock(); defer { lock.unlock() }
        return .init(kind: .cloud, incarnation: incarnation)
    }

    func schedulingBoundary(firedCount: Int, armed: Bool) {
        lock.lock(); lastBoundaryFired = firedCount; lastBoundaryArmed = armed; lock.unlock()
    }

    func physicalStopGateChanged(
        allow: Int,
        arrivals: Int,
        outcome: CloudAudioPlayer.PhysicalStopGateOutcome
    ) {
        lock.lock()
        lastGateAllow = allow
        gateArrivals = arrivals
        lastGateOutcome = outcome
        lock.unlock()
    }
}
