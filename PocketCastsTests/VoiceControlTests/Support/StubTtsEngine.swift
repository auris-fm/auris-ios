import XCTest
@testable import podcasts

import AVFoundation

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

    func speak(text: String, language: String) async {
        speakCalls.append((text, language))
    }

    func cancel() {
        cancelCalls += 1
    }

    func releaseEngine() {
        releaseCalls += 1
    }
}

@MainActor
enum AssembledServiceStubbing {
    /// A real `AudioFeedbackRenderer` on `StubTtsEngine`, for the assembly's existing
    /// `audioFeedbackRenderer:` parameter. With it injected, the assembly builds NO
    /// routing engine and NO `TtsModelManager` (so it never creates
    /// `Application Support/Auris/Models` and never starts the Supertonic download via
    /// `localVoiceModelsReady`), and warms only this stub. Every suite that starts a
    /// service built from the assembly must pass this; only suites asserting on the
    /// real router through the assembly keep it (each with a stated reason).
    static func stubRenderer() -> AudioFeedbackRenderer {
        AudioFeedbackRenderer(earconPlayer: EarconPlayer(engine: AVAudioEngine()), ttsEngine: StubTtsEngine())
    }
}
