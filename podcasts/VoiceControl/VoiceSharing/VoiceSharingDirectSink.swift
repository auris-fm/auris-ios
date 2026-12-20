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
    static func keepRefusal(_ event: VoiceSharingCollector.SegmentEvent)
        -> VoiceSharingCollector.KeepRefusal? {
        if event.kind == .rejectedWake || event.kind == .rejectedBleed { return .signalRejected }
        if event.keepEvent { return nil }
        let wake = event.reportedStages["wake"]
        if event.wakeRequired, wake?.decision != "detected" { return .wakeNotDetected }
        if event.reportedStages["bleed"]?.decision == "overlap" { return .bleedOverlap }
        if event.retainedSamples > VoiceSharingCollector.maxRetainedSamples { return .tooLong }
        if event.audio.count > VoiceSharingCollector.maxRetainedSamples { return .tooLong }
        return nil
    }

    /// The keep conditions for audio ALREADY IN THE QUEUE — including a folder an older build
    /// wrote before these rules existed. The queue holds the ENCODED WAV, so the bound is the
    /// spec's byte ceiling; the metadata makes the same wake/bleed judgement the event did.
    static func keepsQueuedAudio(_ wav: Data, metadata: Data) -> Bool {
        guard wav.count <= VoiceSharingContributionEncoder.maximumWavBytes else { return false }
        guard let record = try? JSONSerialization.jsonObject(with: metadata) as? [String: Any] else {
            return false
        }
        func stage(_ name: String) -> [String: Any]? { record[name] as? [String: Any] }
        if (stage("bleed")?["decision"] as? String) == "overlap" { return false }
        let wakeRequired = (record["wake_required"] as? Bool) ?? true
        if wakeRequired, (stage("wake")?["decision"] as? String) != "detected" { return false }
        return true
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
            guard await queue.publish(audio: encoded.wav, metadata: encoded.metadata) != nil else {
                return // the queue logs its own drop reason
            }
            requestUploadDrain()
        } catch {
            FileLog.shared.addMessage("[VoiceSharing] encode failed capture=\(event.captureID)")
        }
    }
}
