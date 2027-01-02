import Foundation
import PocketCastsUtils

/// sherpa-onnx `SherpaOnnxOfflineRecognizer` backend running SenseVoice-Small (int8).
/// CTC, non-autoregressive, native text output with built-in language identification
/// across zh/en/ja/ko/yue. No translation capability — the downstream `TranslationStage`
/// converts non-English transcripts to English.
final class SenseVoiceBackend: AsrBackend {

    private let modelDir: String
    private var recognizer: SherpaOnnxOfflineRecognizer?
    private var loadedIdentity: VoiceSharingContributionEncoder.ModelRef?
    private let loadedLock = NSLock()
    private let transcribeQueue = DispatchQueue(label: "com.auris.sensevoice", qos: .userInitiated)

    let capabilities = AsrCapabilities(
        canTranslateToEnglish: false
    )

    var requiredModel: ModelSpec {
        ModelSpec(
            id: "sensevoice",
            files: [
                ModelFile(
                    url: URL(string: "\(Self.baseURL)/\(Self.modelFilename)")!,
                    filename: Self.modelFilename,
                    // Pinned to the upstream export's bytes (the served copy is identical):
                    // an un-pinned file was trusted on existence alone, so a truncated or
                    // corrupt download survived every later launch and the recognizer failed
                    // to load its graph.
                    sha256: "c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51"
                ),
                ModelFile(
                    url: URL(string: "\(Self.baseURL)/\(Self.tokensFilename)")!,
                    filename: Self.tokensFilename,
                    sha256: "f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc"
                ),
            ],
            targetDir: "sensevoice-model"
        )
    }

    init(modelDir: String) {
        self.modelDir = modelDir
    }

    func ensureReady() async -> Result<Void, Error> {
        // Rebuild the recognizer if not present (e.g. first call, or after model dir change).
        if loadedLock.withLock({ recognizer != nil }) { return .success(()) }

        do {
            try await downloadModels()
        } catch {
            return .failure(error)
        }

        return await withCheckedContinuation { continuation in
            transcribeQueue.async { [self] in
                continuation.resume(returning: loadRecognizer())
            }
        }
    }

    private func loadRecognizer() -> Result<Void, Error> {
        if loadedLock.withLock({ recognizer != nil }) { return .success(()) }
        let encoderPath = (modelDir as NSString).appendingPathComponent(Self.modelFilename)
        let tokensPath = (modelDir as NSString).appendingPathComponent(Self.tokensFilename)
        guard FileManager.default.fileExists(atPath: encoderPath),
              FileManager.default.fileExists(atPath: tokensPath) else {
            return .failure(BackendError.modelMissing)
        }

        let config = sherpaOnnxOfflineRecognizerConfig(
            featConfig: sherpaOnnxFeatureConfig(sampleRate: 16000, featureDim: 80),
            modelConfig: sherpaOnnxOfflineModelConfig(
                tokens: tokensPath,
                numThreads: 4,
                provider: "cpu",
                senseVoice: sherpaOnnxOfflineSenseVoiceModelConfig(model: encoderPath)
            )
        )

        // Just-created local structs must be kept alive until init completes.
        var cfg = config
        let loaded = LoadedModelAssets.load(
            id: requiredModel.id,
            assets: requiredModel.files.map { ($0.filename, URL(fileURLWithPath: modelDir).appendingPathComponent($0.filename)) }) {
                SherpaOnnxOfflineRecognizer(config: &cfg)
            }
        loadedLock.withLock {
            self.recognizer = loaded.component
            self.loadedIdentity = loaded.identity
        }
        FileLog.shared.addMessage("[SenseVoice] backend ready")
        return .success(())
    }

    func transcribe(samples: [Float], sampleRateHz: Int) async -> AsrResult {
        await transcribe(samples: samples, sampleRateHz: sampleRateHz, modelUsed: { _, _ in })
    }

    func transcribe(samples: [Float], sampleRateHz: Int,
                    modelUsed: @escaping (VoiceSharingContributionEncoder.ModelRef?, Bool) -> Void) async -> AsrResult {
        // Serialize sherpa-onnx offline decode — not thread-safe across concurrent Tasks.
        return await withCheckedContinuation { continuation in
            transcribeQueue.async { [weak self] in
                guard let self else {
                    modelUsed(nil, false)
                    continuation.resume(returning: AsrResult(text: "", detectedLanguage: nil))
                    return
                }
                let loaded = self.loadedLock.withLock { (self.recognizer, self.loadedIdentity) }
                guard let rec = loaded.0 else {
                    modelUsed(nil, false)
                    continuation.resume(returning: AsrResult(text: "", detectedLanguage: nil))
                    return
                }
                modelUsed(loaded.1, false)
                do {
                    let result = rec.decode(samples: samples, sampleRate: sampleRateHz)
                    let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        continuation.resume(returning: AsrResult(text: "", detectedLanguage: nil))
                        return
                    }
                    // Prefer structured LID; normalize <|zh|> → zh so Apple Translation
                    // gets a real language code (raw tags cause translate=fail(<|zh|>)).
                    let lang = Self.resolveDetectedLanguage(
                        structuredLang: result.lang,
                        text: trimmed
                    )
                    let clean = self.stripLanguageTag(trimmed)
                    continuation.resume(returning: AsrResult(text: clean, detectedLanguage: lang))
                } catch {
                    FileLog.shared.addMessage("[SenseVoice] transcription failed: \(error)")
                    continuation.resume(returning: AsrResult(text: "", detectedLanguage: nil))
                }
            }
        }
    }

    func release() {
        loadedLock.withLock {
            recognizer = nil
            loadedIdentity = nil
        }
        FileLog.shared.addMessage("[SenseVoice] released")
    }

    deinit { release() }

    /// Model files are ready when the launch plan has them on disk; the backend itself
    /// downloads nothing. `VoiceModelGate.installedState` is a one-shot disk check (it never
    /// waits or fetches): it fails at once when the plan does not cover these files or they
    /// are not installed yet, and the caller retries on the download's ready event.
    private func downloadModels() async throws {
        let result = await VoiceModelGate.installedState(files: requiredModel.files, dir: URL(fileURLWithPath: modelDir))
        if case .failure(let error) = result {
            throw error
        }
    }

    /// Matches `<|zh|>` / `<|zh/en|>` at the start of a string (or the whole string).
    static let langTagPattern = try! NSRegularExpression(
        pattern: "^<\\|([a-zA-Z0-9]+)(?:/[a-zA-Z0-9]+)?\\|>"
    )
    private static let supportedLangs: Set<String> = ["zh", "en", "ja", "ko", "yue"]

    /// Prefer structured LID; fall back to a leading text tag, then to script
    /// detection (LID-null resilience: structured LID nulling on valid speech
    /// must not silently disable the multilingual translate path). Always
    /// returns a bare code (`zh`, `en`, …) — never the raw `<|zh|>` token sherpa
    /// puts in `result.lang`.
    static func resolveDetectedLanguage(structuredLang: String?, text: String) -> String? {
        if let normalized = normalizeLanguageCode(structuredLang) { return normalized }
        if let tagged = detectLanguage(from: text) { return tagged }
        return detectLanguageByScript(from: text)
    }

    /// Maps `<|zh|>` / `<|zh/en|>` / `zh` → `zh`; unrecognized / unsupported → nil.
    static func normalizeLanguageCode(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        let ns = trimmed as NSString
        let range = NSRange(location: 0, length: ns.length)
        if let match = langTagPattern.firstMatch(in: trimmed, range: range),
           match.range(at: 1).location != NSNotFound,
           match.range == range {
            let code = ns.substring(with: match.range(at: 1)).lowercased()
            return supportedLangs.contains(code) ? code : nil
        }
        let lower = trimmed.lowercased()
        guard lower.range(of: #"^[a-z]{2,8}$"#, options: .regularExpression) != nil else {
            return nil
        }
        return supportedLangs.contains(lower) ? lower : nil
    }

    private static func detectLanguage(from text: String) -> String? {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = langTagPattern.firstMatch(in: text, range: range),
              match.range(at: 1).location != NSNotFound else { return nil }
        let code = ns.substring(with: match.range(at: 1)).lowercased()
        return supportedLangs.contains(code) ? code : nil
    }

    /// Deterministic script-range fallback used only when structured LID and the
    /// text tag are both absent. Priority scan (not first-hit): any
    /// Hiragana/Katakana → `ja`, else any Hangul → `ko`, else any Han → `zh`
    /// (Han is shared with `yue`, which script alone cannot distinguish —
    /// structured LID or the text tag remain the only `yue` sources). The
    /// priority matters for mixed-script text: Japanese commonly leads with a
    /// Han kanji, so first-hit order would mislabel it `zh`. Latin or empty
    /// text → nil.
    static func detectLanguageByScript(from text: String) -> String? {
        var hasHan = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x309F, 0x30A0...0x30FF: return "ja" // Hiragana / Katakana anywhere → ja
            case 0xAC00...0xD7AF, 0x1100...0x11FF: return "ko" // Hangul syllables / jamo anywhere → ko
            case 0x4E00...0x9FFF, 0x3400...0x4DBF: hasHan = true // defer: check kana/hangul first
            default: continue
            }
        }
        return hasHan ? "zh" : nil
    }

    private func stripLanguageTag(_ text: String) -> String {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        return Self.langTagPattern.stringByReplacingMatches(in: text, range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // recognition-pipeline.md "ASR Model Hosting": served from our own bucket
    // (download.auris.fm), never a third-party mirror; immutable copy of the upstream
    // sherpa-onnx export at a pinned upstream revision.
    private static let baseURL = "https://download.auris.fm/asr/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/2365baeacb507f821a0c8120fcee3d484dba7a07"
    private static let modelFilename = "model.int8.onnx"
    private static let tokensFilename = "tokens.txt"

    enum BackendError: Error, LocalizedError {
        case modelMissing

        var errorDescription: String? {
            switch self {
            case .modelMissing:
                return "SenseVoice model files missing"
            }
        }
    }
}
