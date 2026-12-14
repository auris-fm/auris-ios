import Foundation

/// Voice never downloads on its own (onboarding review, blocker 1 second half): when the
/// launch plan covers a backend's files, the backend waits for the launch scheduler's
/// outcome instead of issuing its own fetch. Only when the files are still missing after
/// the scheduler settled — plan absent, scheduler failed, or a non-plan path — does the
/// direct download fallback run.
enum VoiceModelGate {

    /// Returns success only when every file is already disk-verified Ready — checked
    /// synchronously, never waiting, never fetching. Voice does not participate in the
    /// download (the spec's "Model download" is the one launch scheduler): a voice start
    /// while not Ready returns blocked at once, and after repeated failures Settings →
    /// Voice Control shows the error with a Retry button.
    static func awaitInstalled(
        files: [ModelFile],
        dir: URL
    ) async -> Result<Void, Error> {
        if files.allSatisfy({ Self.isInstalled($0, dir: dir) }) {
            return .success(())
        }
        return .failure(ModelError.downloadFailed)
    }

    static func isInstalled(_ file: ModelFile, dir: URL) -> Bool {
        let candidate = dir.appendingPathComponent(file.filename)
        guard FileManager.default.fileExists(atPath: candidate.path), let sha = file.sha256 else { return false }
        return ModelVerifier.verify(fileAt: candidate, expectedSHA256: sha)
    }
}
