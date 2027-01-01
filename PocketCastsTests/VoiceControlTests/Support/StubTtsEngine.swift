import XCTest
@testable import podcasts

import Foundation

/// Test double for the assembly's local TTS engine. The real `AVSpeechTtsEngine`
/// reaches the system speech service synchronously during `warmUp`, blocking a
/// cooperative-pool worker per call (see BK 558's stall sample); tests must
/// never trigger that, so every assembly-built service in tests injects this.
@MainActor
final class StubTtsEngine: TtsEngineProtocol {
    private(set) var warmUpCalls: [String] = []
    private(set) var speakCalls: [(text: String, language: String)] = []
    private(set) var cancelCalls = 0
    private(set) var releaseCalls = 0

    func warmUp(language: String) async {
        warmUpCalls.append(language)
    }

    func speak(text: String, language: String) async -> Bool {
        speakCalls.append((text, language))
        return true
    }

    func cancel() {
        cancelCalls += 1
    }

    func releaseEngine() {
        releaseCalls += 1
    }
}
