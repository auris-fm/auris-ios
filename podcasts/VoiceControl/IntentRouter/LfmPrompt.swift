import Foundation

/// The classifier's wire label: `tool:action`.
enum LfmLabel {
    static func parse(_ label: String) throws -> (tool: String, action: String) {
        guard let separator = label.firstIndex(of: ":") else {
            throw LfmInferenceError.invalidLabel(label)
        }
        let tool = String(label[..<separator])
        let action = String(label[label.index(after: separator)...])
        return (tool, action)
    }
}


/// Renders the LFM classify-then-generate ChatML prompt contract.
enum LfmPrompt {
    static let system = "You map podcast voice commands to a tool call."

    private static let startOfText = "<|startoftext|>"
    private static let imStart = "<|im_start|>"
    private static let imEnd = "<|im_end|>"

    /// One user turn: system line, the transcript, the open assistant turn.
    /// There is no dialog turn history — nothing keeps a dialog pending.
    static func render(transcript: String) -> String {
        var prompt = ""
        prompt += startOfText
        prompt += imStart
        prompt += "system\n"
        prompt += system
        prompt += imEnd
        prompt += "\n"
        prompt += imStart
        prompt += "user\n"
        prompt += transcript
        prompt += imEnd
        prompt += "\n"
        prompt += imStart
        prompt += "assistant\n"
        return prompt
    }
}
