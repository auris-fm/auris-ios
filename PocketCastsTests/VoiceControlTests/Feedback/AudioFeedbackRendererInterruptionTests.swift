import AVFoundation
import os
import XCTest
@testable import podcasts

/// AN INTERRUPTED SPOKEN RESPONSE IS REPORTED — the renderer's own observation, on which the
/// feedback read-back's cancellation depends (`voice-intents.md` > feedback: a read-back
/// interrupted by anything other than the listener's reply cancels the pending send).
@MainActor
final class AudioFeedbackRendererInterruptionTests: XCTestCase {

    /// A newer response supersedes the one being spoken: the interrupted one is reported.
    func test_aSupersededSpokenResponse_isReportedInterrupted() {
        let tts = ParkingTtsEngine()
        let renderer = AudioFeedbackRenderer(earconPlayer: InterruptionEarconPlayer(), ttsEngine: tts, ducker: InterruptionNoOpDucker())
        var interrupted: [String] = []
        renderer.onResponseInterrupted = { response in
            if let spoken = Self.spokenText(of: response) { interrupted.append(spoken) }
        }

        renderer.render(.spoken(SpokenLine(text: "I'll send this feedback: the player stops. Send it?", language: "en")))
        XCTAssertTrue(pumpUntil { tts.started == ["I'll send this feedback: the player stops. Send it?"] })
        renderer.render(.spoken(SpokenLine(text: "next", language: "en")))
        XCTAssertTrue(pumpUntil { interrupted == ["I'll send this feedback: the player stops. Send it?"] },
                      "the superseded read-back is reported interrupted; got \(interrupted)")
    }

    /// `release()` (a session end) stops an in-progress spoken line too: it is reported interrupted.
    func test_aReleasedSpokenResponse_isReportedInterrupted() {
        let tts = ParkingTtsEngine()
        let renderer = AudioFeedbackRenderer(earconPlayer: InterruptionEarconPlayer(), ttsEngine: tts, ducker: InterruptionNoOpDucker())
        var interrupted: [String] = []
        renderer.onResponseInterrupted = { response in
            if let spoken = Self.spokenText(of: response) { interrupted.append(spoken) }
        }

        renderer.render(.spoken(SpokenLine(text: "read back", language: "en")))
        XCTAssertTrue(pumpUntil { tts.started == ["read back"] })
        renderer.release()
        XCTAssertTrue(pumpUntil { interrupted == ["read back"] }, "release reports the interrupted line; got \(interrupted)")
    }

    /// A line that finishes playing is NOT an interruption.
    func test_aCompletedSpokenResponse_isNotReportedInterrupted() {
        let tts = CompletingTtsEngine()
        let renderer = AudioFeedbackRenderer(earconPlayer: InterruptionEarconPlayer(), ttsEngine: tts, ducker: InterruptionNoOpDucker())
        var interrupted: [String] = []
        renderer.onResponseInterrupted = { response in
            if let spoken = Self.spokenText(of: response) { interrupted.append(spoken) }
        }

        renderer.render(.spoken(SpokenLine(text: "Done", language: "en")))
        XCTAssertTrue(pumpUntil { tts.started == ["Done"] })
        // Let the completed render settle; nothing is reported.
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(interrupted.isEmpty, "a line heard to the end is not an interruption; got \(interrupted)")
    }

    /// A CUE PLAYED OVER A SPOKEN RESPONSE DOES NOT INTERRUPT IT: the wake-word cue of a listener
    /// starting their reply ("Auris, yes") plays over the read-back, and the read-back is neither
    /// stopped nor reported interrupted.
    func test_aCuePlayedOverASpokenResponse_doesNotInterruptIt() {
        let tts = ParkingTtsEngine()
        let player = InterruptionEarconPlayer()
        let renderer = AudioFeedbackRenderer(earconPlayer: player, ttsEngine: tts, ducker: InterruptionNoOpDucker())
        var interrupted: [String] = []
        renderer.onResponseInterrupted = { response in
            if let spoken = Self.spokenText(of: response) { interrupted.append(spoken) }
        }

        renderer.render(.combined(earcon: .confirmRequired, spoken: SpokenLine(text: "read back", language: "en")))
        XCTAssertTrue(pumpUntil { tts.started == ["read back"] })
        let cancelsBefore = tts.cancelCount
        renderer.playEarcon(.wakeWord)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(player.played.withLock { $0 } == [.confirmRequired, .wakeWord], "the cue is heard")
        XCTAssertTrue(interrupted.isEmpty, "a cue does not supersede a spoken response; got \(interrupted)")
        XCTAssertEqual(tts.cancelCount, cancelsBefore, "the spoken line is not stopped by a cue")
    }

    /// THE ERROR EARCON IS A RESPONSE-SIDE CUE: it still renders, so it ducks and supersedes a
    /// line in progress — the line it cut off is reported interrupted.
    func test_theErrorEarcon_stillSupersedesASpokenResponse() {
        let tts = ParkingTtsEngine()
        let ducker = RecordingDucker()
        let renderer = AudioFeedbackRenderer(earconPlayer: InterruptionEarconPlayer(), ttsEngine: tts, ducker: ducker)
        var interrupted: [String] = []
        renderer.onResponseInterrupted = { response in
            if let spoken = Self.spokenText(of: response) { interrupted.append(spoken) }
        }

        renderer.render(.spoken(SpokenLine(text: "read back", language: "en")))
        XCTAssertTrue(pumpUntil { tts.started == ["read back"] })
        renderer.playEarcon(.error)
        XCTAssertTrue(pumpUntil { interrupted == ["read back"] }, "the error earcon supersedes the line; got \(interrupted)")
        XCTAssertTrue(ducker.duckCount >= 2, "the error earcon renders, and a rendered earcon ducks; ducks=\(ducker.duckCount)")
    }

    /// A CUE WITH NOTHING BEING RENDERED DUCKS AND UNDUCKS: the wake cue played on its own ducks
    /// playback for its duration and restores it.
    func test_aCueWithNothingRendering_ducksAndUnducks() {
        let player = InterruptionEarconPlayer()
        let ducker = RecordingDucker()
        let renderer = AudioFeedbackRenderer(earconPlayer: player, ttsEngine: CompletingTtsEngine(), ducker: ducker)

        renderer.playEarcon(.wakeWord)
        XCTAssertTrue(pumpUntil { player.played.withLock { $0 } == [.wakeWord] }, "the cue is heard")
        XCTAssertTrue(pumpUntil { ducker.unduckCount == 1 }, "the cue unducks after its window; ducks=\(ducker.duckCount) unducks=\(ducker.unduckCount)")
        XCTAssertEqual(ducker.duckCount, 1, "a cue at rest ducks once")
    }

    /// A CUE OVER A SPOKEN RESPONSE DOES NOT DUCK: the ducker is a plain on/off flag, so a cue's
    /// unduck during the read-back would restore the volume under it.
    func test_aCueOverASpokenResponse_doesNotTouchTheDucker() {
        let tts = ParkingTtsEngine()
        let player = InterruptionEarconPlayer()
        let ducker = RecordingDucker()
        let renderer = AudioFeedbackRenderer(earconPlayer: player, ttsEngine: tts, ducker: ducker)

        renderer.render(.spoken(SpokenLine(text: "read back", language: "en")))
        XCTAssertTrue(pumpUntil { tts.started == ["read back"] })
        let ducks = ducker.duckCount
        let unducks = ducker.unduckCount
        renderer.playEarcon(.wakeWord)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(player.played.withLock { $0 } == [.wakeWord], "the cue is heard")
        XCTAssertEqual(ducker.duckCount, ducks, "a cue over a spoken response does not duck again")
        XCTAssertEqual(ducker.unduckCount, unducks, "a cue over a spoken response does not unduck")
    }

    /// A READ-BACK THE ENGINE DID NOT FINISH IS AN INTERRUPTION even though the render task was
    /// never cancelled: `speak` says whether the line was spoken to its end, and a line the
    /// engine stopped (a synthesizer cancel, a route change, a silence give-up) is reported.
    func test_aSpokenResponseTheEngineDidNotFinish_isReportedInterrupted() {
        let tts = UnfinishedTtsEngine()
        let renderer = AudioFeedbackRenderer(earconPlayer: InterruptionEarconPlayer(), ttsEngine: tts, ducker: InterruptionNoOpDucker())
        var interrupted: [String] = []
        renderer.onResponseInterrupted = { response in
            if let spoken = Self.spokenText(of: response) { interrupted.append(spoken) }
        }

        renderer.render(.combined(earcon: .confirmRequired, spoken: SpokenLine(text: "read back", language: "en", pendingId: "p-1")))
        XCTAssertTrue(pumpUntil { interrupted == ["read back"] },
                      "a line the engine did not finish is reported interrupted; got \(interrupted)")
    }

    /// AFTER AN UNFINISHED, UNCANCELLED LINE NOTHING IS RENDERING ANY MORE: `renderInFlight` is
    /// reset for any current task, so the next wake cue ducks again instead of playing straight
    /// on the earcon player for ever.
    func test_aCueAfterAnUnfinishedLine_ducksAgain() {
        let player = InterruptionEarconPlayer()
        let ducker = RecordingDucker()
        let renderer = AudioFeedbackRenderer(earconPlayer: player, ttsEngine: UnfinishedTtsEngine(), ducker: ducker)

        renderer.render(.spoken(SpokenLine(text: "read back", language: "en")))
        XCTAssertTrue(pumpUntil { ducker.unduckCount == 1 }, "premise: the rendered line finished rendering")

        renderer.playEarcon(.wakeWord)
        XCTAssertTrue(pumpUntil { player.played.withLock { $0 } == [.wakeWord] }, "the cue is heard")
        XCTAssertTrue(pumpUntil { ducker.unduckCount == 2 },
                      "the cue after an unfinished line ducks and unducks; ducks=\(ducker.duckCount) unducks=\(ducker.unduckCount)")
        XCTAssertEqual(ducker.duckCount, 2, "a cue after an unfinished line ducks again")
    }

    private static func spokenText(of response: VoiceResponse) -> String? {
        switch response {
        case .spoken(let line): return line.text
        case .combined(_, let line): return line.text
        default: return nil
        }
    }

    @discardableResult
    private func pumpUntil(_ condition: () -> Bool, timeout: TimeInterval = 6.0) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }
}

// MARK: - Doubles

@MainActor
private final class ParkingTtsEngine: TtsEngineProtocol {
    private(set) var started: [String] = []
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    func warmUp(language: String) {}
    func speak(text: String, language: String) async -> Bool {
        started.append(text)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            waiters.append(continuation)
        }
    }
    private(set) var cancelCount = 0
    func cancel() {
        cancelCount += 1
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume(returning: false) }
    }
    func releaseEngine() {}
}

@MainActor
private final class CompletingTtsEngine: TtsEngineProtocol {
    private(set) var started: [String] = []
    func warmUp(language: String) {}
    func speak(text: String, language: String) async -> Bool { started.append(text); return true }
    func cancel() {}
    func releaseEngine() {}
}

/// A TTS engine that returns WITHOUT finishing the line — the engine stopped the utterance
/// itself (its synthesizer cancelled, or the silence window elapsed).
@MainActor
private final class UnfinishedTtsEngine: TtsEngineProtocol {
    private(set) var started: [String] = []
    func warmUp(language: String) {}
    func speak(text: String, language: String) async -> Bool { started.append(text); return false }
    func cancel() {}
    func releaseEngine() {}
}

private final class InterruptionEarconPlayer: EarconPlayer {
    let played: OSAllocatedUnfairLock<[EarconId]> = .init(initialState: [])
    init() { super.init(engine: nil) }
    override func hasEarcon(_ id: EarconId) -> Bool { true }
    override func play(_ id: EarconId) { played.withLock { $0.append(id) } }
    override func release() {}
}

private final class InterruptionNoOpDucker: AudioSessionDucking {
    func duck() {}
    func unduck() {}
}

/// Counts the ducker's two calls. The ducker is a plain on/off flag in production, so a cue
/// over a response must not touch it at all.
private final class RecordingDucker: AudioSessionDucking {
    private let state = OSAllocatedUnfairLock(initialState: (duck: 0, unduck: 0))
    var duckCount: Int { state.withLock { $0.duck } }
    var unduckCount: Int { state.withLock { $0.unduck } }
    func duck() { state.withLock { $0.duck += 1 } }
    func unduck() { state.withLock { $0.unduck += 1 } }
}
