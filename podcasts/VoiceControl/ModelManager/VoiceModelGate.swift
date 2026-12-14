import Foundation

/// Voice never downloads on its own (onboarding review, blocker 1 second half): when the
/// launch plan covers a backend's files, the backend waits for the launch scheduler's
/// outcome instead of issuing its own fetch. Only when the files are still missing after
/// the scheduler settled — plan absent, scheduler failed, or a non-plan path — does the
/// direct download fallback run.
enum VoiceModelGate {

    /// Returns success once every file is installed (verified on disk). When the launch
    /// plan owns these files there is exactly one downloader (the launch scheduler, per
    /// the spec's "Model download"): the gate waits for its outcome and never fetches.
    /// Voice stays blocked until Ready — after repeated failures, Settings → Voice Control
    /// shows the error with a Retry button.
    static func awaitInstalled(
        files: [ModelFile],
        dir: URL
    ) async -> Result<Void, Error> {
        let status = OnboardingDownloadStatus.shared
        if status.covers(files: files, under: dir) {
            await status.waitUntilSettled()
            if files.allSatisfy({ Self.isInstalled($0, dir: dir) }) {
                return .success(())
            }
            return .failure(ModelError.downloadFailed)
        }
        // No launch plan covers these files (non-plan path): install them directly.
        let downloader = ModelDownloader()
        let planFiles = files.map {
            ModelDownloadPlan.File(name: $0.filename, bytes: 0, url: $0.url, sha256: $0.sha256 ?? "")
        }
        return await downloader.download(files: planFiles, to: dir)
    }

    static func isInstalled(_ file: ModelFile, dir: URL) -> Bool {
        let candidate = dir.appendingPathComponent(file.filename)
        guard FileManager.default.fileExists(atPath: candidate.path), let sha = file.sha256 else { return false }
        return ModelVerifier.verify(fileAt: candidate, expectedSHA256: sha)
    }
}
