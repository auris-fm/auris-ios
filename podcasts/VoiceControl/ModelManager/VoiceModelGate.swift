import Foundation

/// Voice never downloads on its own (onboarding review, blocker 1 second half): the
/// launch scheduler is the only downloader. A voice start performs a pure disk check —
/// success when every file is already disk-verified Ready, an instant `voiceNotReady`
/// failure otherwise. No waiting, no fallback fetch, no direct install.
enum VoiceModelGate {

    /// Pure disk check: success only when every file is already disk-verified Ready.
    /// Checked synchronously, never waiting, never fetching — the spec's single
    /// downloader is the launch scheduler, and voice does not participate in it.
    static func installedState(
        files: [ModelFile],
        dir: URL
    ) async -> Result<Void, Error> {
        if files.allSatisfy({ Self.isInstalled($0, dir: dir) }) {
            return .success(())
        }
        return .failure(ModelError.voiceNotReady)
    }

    static func isInstalled(_ file: ModelFile, dir: URL) -> Bool {
        let candidate = dir.appendingPathComponent(file.filename)
        guard FileManager.default.fileExists(atPath: candidate.path), let sha = file.sha256 else { return false }
        return ModelVerifier.verify(fileAt: candidate, expectedSHA256: sha)
    }
}
