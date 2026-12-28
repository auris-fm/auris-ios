import CryptoKit
import XCTest
@testable import podcasts

final class ModelVerifierTests: XCTestCase {

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func test_verify_nonexistentFile_returnsFalse() {
        let path = URL(fileURLWithPath: "/tmp/auris_test_nonexistent.bin")
        XCTAssertFalse(ModelVerifier.verify(fileAt: path, expectedSHA256: "abc"))
    }

    func test_verifyAll_emptyList_returnsTrue() {
        XCTAssertTrue(ModelVerifier.verifyAll(models: []))
    }

    func test_streamedSHA256_hashesByteIdenticallyToDataHash() throws {
        // Larger than one 1 MiB read chunk, so the chunk loop is exercised.
        let data = Data((0..<(2_400_000)).map { UInt8($0 % 251) })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("verify-streamed-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        XCTAssertEqual(ModelVerifier.streamedSHA256(of: url), sha256Hex(data))
    }

    func test_streamedSHA256_unreadableFile_returnsNil() {
        XCTAssertNil(ModelVerifier.streamedSHA256(of: URL(fileURLWithPath: "/nonexistent/auris_test.bin")))
    }

    func test_isReady_matchingMarkerSkipsTheHash() throws {
        let payload = Data("marked".utf8)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("verify-marker-\(UUID().uuidString).bin")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: ModelVerifier.markerURL(for: url))
        }
        try payload.write(to: url)
        ModelVerifier.writeMarker(url, sha256: sha256Hex(payload))
        XCTAssertTrue(ModelVerifier.hasMatchingMarker(url, sha256: sha256Hex(payload)))
    }

    /// A file changed after its marker was written no longer matches the marker, so the
    /// full hash runs and fails its pin.
    func test_isReady_staleMarkerFallsBackToTheHash() throws {
        let payload = Data("original".utf8)
        let corrupt = Data("tampered-and-longer".utf8)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("verify-stale-\(UUID().uuidString).bin")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: ModelVerifier.markerURL(for: url))
        }
        try payload.write(to: url)
        ModelVerifier.writeMarker(url, sha256: sha256Hex(payload))
        try corrupt.write(to: url)
        XCTAssertFalse(ModelVerifier.hasMatchingMarker(url, sha256: sha256Hex(payload)))
        XCTAssertFalse(ModelVerifier.isReady(fileAt: url, expectedSHA256: sha256Hex(payload)))
    }
}
