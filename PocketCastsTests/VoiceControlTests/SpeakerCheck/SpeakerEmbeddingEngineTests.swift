import XCTest
@testable import podcasts

/// The engine wrapper's pure parts, testable without the ONNX model: the
/// cosine score the threshold applies to, and the failure answers.
final class SpeakerEmbeddingEngineTests: XCTestCase {
    func test_cosineSimilarity_ofIdenticalVectorsIsOne() {
        XCTAssertEqual(SpeakerEmbeddingEngine.cosineSimilarity([1, 0, 2], [1, 0, 2]) ?? 0, 1.0, accuracy: 0.0001)
    }

    func test_cosineSimilarity_ofOrthogonalVectorsIsZero() {
        XCTAssertEqual(SpeakerEmbeddingEngine.cosineSimilarity([1, 0], [0, 1]) ?? 0, 0.0, accuracy: 0.0001)
    }

    func test_cosineSimilarity_ofMismatchedOrEmptyVectorsIsNil() {
        XCTAssertNil(SpeakerEmbeddingEngine.cosineSimilarity([1], [1, 2]))
        XCTAssertNil(SpeakerEmbeddingEngine.cosineSimilarity([], []))
        XCTAssertNil(SpeakerEmbeddingEngine.cosineSimilarity([0, 0], [0, 0]), "a zero vector has no direction")
    }

    func test_aMissingModelFile_failsEngineConstruction() {
        // The engine refuses to exist rather than answering scores from a
        // broken extractor: every check against a missing model is an ERROR.
        XCTAssertNil(SpeakerEmbeddingEngine(modelPath: "/nonexistent/campplus.onnx"))
    }
}
