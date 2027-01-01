import Foundation

@MainActor
protocol TtsEngineProtocol {
    func warmUp(language: String) async
    /// Speaks `text` and returns whether the line was spoken TO ITS END. `false` when the line
    /// did not finish: the engine was cancelled or released mid-line, a later start displaced it,
    /// the synthesizer reported a cancel, or the engine gave up on a silent synthesizer (the
    /// silence window elapsed). A read-back the listener did not hear to the end is an
    /// interruption even when the renderer's task was never cancelled.
    @discardableResult
    func speak(text: String, language: String) async -> Bool
    func cancel()
    func releaseEngine()
}
