import Foundation
import CryptoKit

enum ModelVerifier {
    static func verify(fileAt path: URL, expectedSHA256: String) -> Bool {
        guard let computed = streamedSHA256(of: path) else { return false }
        return computed == expectedSHA256
    }

    /// Streams the file's SHA-256 in 1 MiB chunks so a 240 MB model is never read into RAM
    /// whole (this runs on background wakes too). Returns nil when the file cannot be read:
    /// a read error is NOT a hash mismatch.
    static func streamedSHA256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 1 << 20)
            } catch {
                // A read error is NOT end of file: hashing a partial read would report a
                // mismatch and delete a good model. Report "couldn't read" instead.
                return nil
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().compactMap { String(format: "%02x", $0) }.joined()
    }

    static func verifyAll(models: [(path: URL, sha256: String)]) -> Bool {
        models.allSatisfy { verify(fileAt: $0.path, expectedSHA256: $0.sha256) }
    }

    // MARK: - verified-marker fast path

    /// A verified-file marker: the pin, size and modification date at the moment the file
    /// passed its hash check. On later starts a matching marker skips the full hash —
    /// hashing 239 MB on every launch would add seconds to the first voice start. Any
    /// difference (or a missing marker) falls back to the full streamed hash.
    private struct VerifiedMarker: Codable {
        let sha256: String
        let size: Int
        let mtime: TimeInterval
    }

    static func markerURL(for finalURL: URL) -> URL {
        finalURL.appendingPathExtension("verified")
    }

    static func hasMatchingMarker(_ finalURL: URL, sha256: String) -> Bool {
        guard let data = try? Data(contentsOf: markerURL(for: finalURL)),
              let marker = try? JSONDecoder().decode(VerifiedMarker.self, from: data),
              marker.sha256 == sha256,
              let attrs = try? FileManager.default.attributesOfItem(atPath: finalURL.path),
              let size = attrs[.size] as? Int, size == marker.size,
              let mtime = attrs[.modificationDate] as? Date,
              abs(mtime.timeIntervalSince1970 - marker.mtime) < 1 else { return false }
        return true
    }

    static func writeMarker(_ finalURL: URL, sha256: String) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: finalURL.path),
              let size = attrs[.size] as? Int,
              let mtime = attrs[.modificationDate] as? Date else { return }
        let marker = VerifiedMarker(sha256: sha256, size: size, mtime: mtime.timeIntervalSince1970)
        if let data = try? JSONEncoder().encode(marker) {
            try? data.write(to: markerURL(for: finalURL), options: .atomic)
        }
    }

    /// Marker fast path first, full streamed hash on any marker miss. Every disk-Ready
    /// check (gate, scheduler, plan skip) goes through this so a warm restart never
    /// re-hashes hundreds of MB.
    static func isReady(fileAt: URL, expectedSHA256: String) -> Bool {
        guard !expectedSHA256.isEmpty else { return FileManager.default.fileExists(atPath: fileAt.path) }
        if hasMatchingMarker(fileAt, sha256: expectedSHA256) { return true }
        return verify(fileAt: fileAt, expectedSHA256: expectedSHA256)
    }
}
