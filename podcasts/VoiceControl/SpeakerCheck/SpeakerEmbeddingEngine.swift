import Foundation
import PocketCastsUtils

/// Loads the CAM++ speaker-embedding model through sherpa-onnx and scores one
/// utterance against the grace reference (recognition-pipeline.md "Same-speaker
/// check during grace").
///
/// The engine is created when grace opens (not at the first follow-up) so the
/// one-time model load stays out of the check. Nothing it computes reaches
/// disk: embeddings live in memory for one grace period only.
final class SpeakerEmbeddingEngine: EmbeddingPass {
    private let extractor: SherpaOnnxSpeakerEmbeddingExtractorWrapper?
    /// The extractor and its streams are not documented as thread-safe, and the
    /// opener's embedding and a follow-up's can overlap on different hops.
    private let lock = NSLock()

    /// Non-nil only when the model loaded; a nil engine means every check is
    /// an ERROR (which proceeds — a failed check must not cost the wearer a
    /// command).
    init?(modelPath: String) {
        var config = sherpaOnnxSpeakerEmbeddingExtractorConfig(
            model: modelPath,
            numThreads: 1,
            debug: 0,
            provider: "cpu"
        )
        let wrapper = SherpaOnnxSpeakerEmbeddingExtractorWrapper(config: &config)
        // The wrapper holds a NULL impl when the model fails to load; treat
        // that as engine construction failure, not as a per-check error later.
        guard wrapper.impl != nil else { return nil }
        extractor = wrapper
    }

    /// One embedding over the complete audio, in one pass.
    func embedding(_ audio: [Float]) -> [Float]? {
        embedding(for: audio)
    }

    func embedding(for samples: [Float], sampleRate: Int = 16_000) -> [Float]? {
        lock.lock()
        defer { lock.unlock() }
        guard let extractor else { return nil }
        let stream = extractor.createStream()
        stream.acceptWaveform(samples: samples, sampleRate: sampleRate)
        stream.inputFinished()
        let embedding = extractor.compute(stream: stream)
        return embedding.isEmpty ? nil : embedding
    }

    /// The score the threshold applies to: cosine similarity, nil when the
    /// embeddings are not comparable.
    static func score(reference: [Float], utterance: [Float]) -> Float? {
        cosineSimilarity(reference, utterance)
    }

    /// Cosine similarity of two embeddings — the score the threshold applies to.
    static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float? {
        guard a.count == b.count, !a.isEmpty else { return nil }
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            normA += a[i] * a[i]
            normB += b[i] * b[i]
        }
        let denominator = sqrt(normA) * sqrt(normB)
        guard denominator > 0 else { return nil }
        return dot / denominator
    }
}

/// What the controller needs from the model: one embedding over complete audio.
/// A protocol so the controller's rules are testable without the framework.
protocol EmbeddingPass: AnyObject {
    func embedding(_ audio: [Float]) -> [Float]?
}
