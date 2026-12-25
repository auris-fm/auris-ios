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
        let text = LfmPrompt.render(transcript: "pause")
        XCTAssertFalse(text.contains("List of tools"))
        XCTAssertTrue(
            text.contains("<|im_start|>system\nYou map podcast voice commands to a tool call.")
        )
        XCTAssertTrue(text.hasSuffix("<|im_start|>assistant\n"))
    }

    /// Drift guard against core `training/function-call/_router.py` +
    /// `_format.py` (LFMFormat): the trained router prompt is the short system
    /// line, then the user transcript and the open assistant turn — with no
    /// tool list anywhere and no dialog history (nothing keeps a dialog
    /// pending). The trailing "\n" and ChatML markers come from
    /// `build_sample()`/`_LFM_TURN_RE`.
    func test_promptFormat_matchesCoreRouterPy() {
        let text = LfmPrompt.render(transcript: "skip forward")
        XCTAssertEqual(
            text,
            "<|startoftext|>"
                + "<|im_start|>system\nYou map podcast voice commands to a tool call.<|im_end|>\n"
                + "<|im_start|>user\nskip forward<|im_end|>\n"
                + "<|im_start|>assistant\n"
        )
        XCTAssertFalse(text.contains("List of tools"))
    }
}
