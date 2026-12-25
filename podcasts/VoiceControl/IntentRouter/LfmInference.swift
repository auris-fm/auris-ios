import Foundation

protocol LfmInference: AnyObject {
    var lastError: String { get }
    func load(modelPath: String, classifierPath: String, labelMapPath: String, nCtx: Int) -> Bool
    func tokenize(_ text: String, addBos: Bool) throws -> [Int]
    func classify(promptTokenIds: [Int], poolStart: Int, poolEnd: Int) throws -> String
    func reset()
    func release()
}

final class LfmNativeInference: LfmInference {
    private let bridge = LfmRuntimeBridge()

    var lastError: String { bridge.lastError }

    func load(modelPath: String, classifierPath: String, labelMapPath: String, nCtx: Int) -> Bool {
        do {
            try bridge.load(
                withModelPath: modelPath,
                classifierPath: classifierPath,
                labelMapPath: labelMapPath,
                nCtx: nCtx
            )
            return true
        } catch {
            return false
        }
    }

    func tokenize(_ text: String, addBos: Bool) throws -> [Int] {
        let tokens = try bridge.tokenize(text, addBos: addBos)
        return tokens.map { $0.intValue }
    }

    func classify(promptTokenIds: [Int], poolStart: Int, poolEnd: Int) throws -> String {
        let numbers = promptTokenIds.map { NSNumber(value: $0) }
        return try bridge.classifyPromptTokenIds(numbers, poolStart: poolStart, poolEnd: poolEnd)
    }

    func reset() {
        bridge.reset()
    }

    func release() {
        bridge.releaseRuntime()
    }
}

// Moved back beside the protocol they describe (review round 1, layout).
enum LfmTokenSpan {
    static func lastUserTokenSpan(promptTokenIds: [Int], userTokenIds: [Int]) throws -> (start: Int, end: Int) {
        guard !promptTokenIds.isEmpty else { throw LfmInferenceError.emptyPrompt }
        guard !userTokenIds.isEmpty else { throw LfmInferenceError.emptyUserTokens }
        var start = -1
        let userCount = userTokenIds.count
        if promptTokenIds.count >= userCount {
            for index in 0...(promptTokenIds.count - userCount) {
                if Array(promptTokenIds[index..<(index + userCount)]) == userTokenIds {
                    start = index
                    break
                }
            }
        }
        guard start >= 0 else { throw LfmInferenceError.userSpanNotFound }
        return (start, start + userCount - 1)
    }
}
enum LfmInferenceError: Error, LocalizedError {
    case invalidLabel(String)
    case emptyPrompt
    case emptyUserTokens
    case userSpanNotFound
    case notReady
    case loadFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidLabel(let label): return "invalid label \(label)"
        case .emptyPrompt: return "prompt must not be empty"
        case .emptyUserTokens: return "user utterance must not be empty"
        case .userSpanNotFound: return "user utterance tokens not found in prompt"
        case .notReady: return "LFM runtime is not ready"
        case .loadFailed(let message): return message
        }
    }
}
