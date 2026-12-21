import Foundation
import PocketCastsUtils

/// The collector's sink: encodes one segment and publishes it straight into the queue.
///
/// This replaces the former contribution sink, whose job was to hold, bind and reconcile entries
/// against a recovery journal. With folders as the only queue state there is nothing to reconcile:
/// encode, publish, ask for a drain. A failure anywhere is logged and dropped — never into the
/// recognition pipeline.
final class VoiceSharingDirectSink {

    private let queue: VoiceSharingQueue
    private let isEnabled: () -> Bool
    /// THE KEEP CONDITIONS, expressed on the EVENT: the collector discards an
    /// ineligible segment before it reaches here, and this second check is the
    /// funnel's guarantee that no path — including a late or legacy one — writes a
    /// wake-negative, bleed-rejected or over-length recording.
    private let keepConditions: (VoiceSharingCollector.SegmentEvent) -> VoiceSharingCollector.KeepRefusal?
    private let encoderProvenance: () -> VoiceSharingContributionEncoder.Provenance
    /// Caller-supplied stage claims. The event's own engine-produced stages override these, so a
    /// caller can cover a stage the engine did not report but can never overwrite a real observation.
    /// Production passes nothing; tests use it to drive specific stage combinations.
    private let observations: () -> [String: VoiceSharingContributionEncoder.StageOutcome]
    private let requestUploadDrain: () -> Void

    /// The event-level form of the keep conditions (see the collector's `keepable`).
    ///
    /// This is the enforcement point for a segment that closes through the PRODUCTION path:
    /// `segmentationEnded` defers, the capture stays ring-resident, and the engine releases it via
    /// `finalizeDeferredCompletion`, which does not consult `keepable`. The completion-path
    /// evaluation therefore cannot be relied on here, and this predicate must stand on its own.
    static func keepRefusal(_ event: VoiceSharingCollector.SegmentEvent)
        -> VoiceSharingCollector.KeepRefusal? {
        if event.kind == .rejectedWake || event.kind == .rejectedBleed { return .signalRejected }
        // The detector's decision decides, whatever `wakeRequired` says: a grace segment routes
        // without its own wake word, but the engine still forwards what the detector observed, and
        // a segment it did not accept is not a segment this feature may share.
        if event.reportedStages["wake"]?.decision != "detected" { return .wakeNotDetected }
        if event.reportedStages["bleed"]?.decision == "overlap" { return .bleedOverlap }
        // The ORIGINAL length, not the retained buffer: `retainedSamples` and `audio.count` are both
        // already capped at the ceiling, so comparing them can never fire and an over-long segment
        // would upload as its first five seconds instead of being discarded.
        if let original = event.originalSampleCount,
           original > VoiceSharingCollector.maxRetainedSamples {
            return .tooLong
        }
        if event.retainedSamples > VoiceSharingCollector.maxRetainedSamples { return .tooLong }
        if event.audio.count > VoiceSharingCollector.maxRetainedSamples { return .tooLong }
        return nil
    }

    /// The keep conditions for a recording ALREADY IN THE QUEUE — including a folder an older
    /// build wrote before these rules existed. ONE predicate with the encoder, so the judgement a
    /// segment gets at collection and the judgement its bytes get at drain time cannot diverge.
    static func keepsQueuedAudio(_ wav: Data, metadata: Data) -> Bool {
        VoiceSharingContributionEncoder.keepRefusal(ofEncodedMetadata: metadata, wav: wav) == nil
    }

    init(queue: VoiceSharingQueue,
         isEnabled: @escaping () -> Bool,
         encoderProvenance: @escaping () -> VoiceSharingContributionEncoder.Provenance,
         observations: @escaping () -> [String: VoiceSharingContributionEncoder.StageOutcome] = { [:] },
         keepConditions: @escaping (VoiceSharingCollector.SegmentEvent)
             -> VoiceSharingCollector.KeepRefusal? = VoiceSharingDirectSink.keepRefusal,
         requestUploadDrain: @escaping () -> Void) {
        self.queue = queue
        self.isEnabled = isEnabled
        self.keepConditions = keepConditions
        self.encoderProvenance = encoderProvenance
        self.observations = observations
        self.requestUploadDrain = requestUploadDrain
    }

    func handle(_ event: VoiceSharingCollector.SegmentEvent) async {
        guard isEnabled() else { return }
        // Only a segment that actually produced a recording is published: a completed one, or one the
        // pipeline rejected (a bleed or wake refusal still analyses the audio, so the server needs the
        // record). Everything else is bookkeeping for this device alone — a started event carries no
        // audio and no stages yet, so publishing it wrote a record whose observations were only the
        // fallback claims and competed with the real record for the same capture; a cancelled one is a
        // content-free disposal notice, and publishing it would upload an empty WAV.
        switch event.kind {
        case .completed:
            break
        case .rejectedBleed, .rejectedWake, .started, .cancelled:
            // A rejection is not a keepable segment (the collector already discards
            // it); a started event carries no audio; a cancelled one is a
            // content-free disposal notice. None of them may be published.
            return
        }
        // The keep conditions, at the funnel every publication passes through.
        if let refusal = keepConditions(event) {
            FileLog.shared.addMessage(
                "[VoiceSharing] segment not published reason=\(refusal.rawValue) capture=\(event.captureID)")
            return
        }
        do {
            // ENGINE-PRODUCED observations win: the event carries the stages the recogniser
            // actually reported, and they override any caller claim for the same stage.
            var claims = observations()
            for (stage, observed) in event.reportedStages { claims[stage] = observed }
            let encoded = try VoiceSharingContributionEncoder.encode(
                event: event, provenance: encoderProvenance(), observations: claims)
            // The drain is requested only once the recording is actually on disk: asking first
            // would have the uploader look at a queue that does not yet contain this segment.
            // The capture's OWNERSHIP crosses the hop with its bytes: the sink runs off the queue's
            // actor, so an event admitted under one account can arrive when another owns the store.
            // The queue validates this identity itself, inside `publish`.
            guard await queue.publish(
                audio: encoded.wav, metadata: encoded.metadata,
                captureOwner: event.captureOwner) != nil else {
                return // the queue logs its own drop reason
            }
            requestUploadDrain()
        } catch {
            FileLog.shared.addMessage("[VoiceSharing] encode failed capture=\(event.captureID)")
        }
    }
}
