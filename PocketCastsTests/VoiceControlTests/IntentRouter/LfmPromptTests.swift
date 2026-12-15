import XCTest
@testable import podcasts

final class LfmPromptTests: XCTestCase {
    func test_systemPrompt_isExactShortLine() {
        XCTAssertEqual(
            LfmPrompt.system,
            "You map podcast voice commands to a tool call."
        )
    }

    func test_request_doesNotDumpTools() {
        let text = LfmPrompt.render(transcript: "pause", history: [])
        XCTAssertFalse(text.contains("List of tools"))
        XCTAssertTrue(
            text.contains("<|im_start|>system\nYou map podcast voice commands to a tool call.")
        )
        XCTAssertTrue(text.hasSuffix("<|im_start|>assistant\n"))
    }

    /// Drift guard against core `training/function-call/_router.py` +
    /// `_format.py` (LFMFormat): the trained router prompt is the short system
    /// line, up to `maxHistoryTurns` history turns, then the user transcript
    /// and the open assistant turn — with no tool list anywhere. The trailing
    /// "\n" and ChatML markers come from `build_sample()`/`_LFM_TURN_RE`.
    func test_promptFormat_matchesCoreRouterPy() {
        let text = LfmPrompt.render(transcript: "skip forward", history: [
            DialogPromptTurn(role: "user", content: "pause"),
            DialogPromptTurn(role: "assistant", content: "playback(action='pause')"),
        ])
        XCTAssertEqual(
            text,
            "<|startoftext|>"
                + "<|im_start|>system\nYou map podcast voice commands to a tool call.<|im_end|>\n"
                + "<|im_start|>user\npause<|im_end|>\n"
                + "<|im_start|>assistant\nplayback(action='pause')<|im_end|>\n"
                + "<|im_start|>user\nskip forward<|im_end|>\n"
                + "<|im_start|>assistant\n"
        )
        XCTAssertFalse(text.contains("tool_call"))
        XCTAssertFalse(text.contains("List of tools"))
    }

    func test_request_includesHistoryUpToFourTurns() {
        let history = (1...5).map { index in
            DialogPromptTurn(
                role: index % 2 == 1 ? "user" : "assistant",
                content: "turn-\(index)"
            )
        }
        let text = LfmPrompt.render(transcript: "pause", history: history)
        XCTAssertFalse(text.contains("turn-1"))
        XCTAssertTrue(text.contains("turn-2"))
        XCTAssertTrue(text.contains("turn-5"))
    }
}
