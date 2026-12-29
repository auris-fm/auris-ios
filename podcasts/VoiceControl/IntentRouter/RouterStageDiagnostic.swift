import Foundation

/// Bounded per-stage durations for one routing request (milliseconds).
/// Nil means that stage was not entered (or failed before timing started).
struct RouterStageLatencies: Equatable, Codable {
    var tokenizeMs: Double?
    var classifyMs: Double?
    var parseRepairMs: Double?
    var mapperDialogMs: Double?
}

/// One bounded, privacy-safe diagnostic per routing request.
/// Never includes transcripts, generated text, raw exception messages, or slot values.
struct RouterStageDiagnostic: Equatable {
    let modelRelease: String?
    let quant: String?
    let inputFormat: String?
    let sourceLanguage: String?
    let translationKind: String
    let classifierLabel: String?
    let finalOutcome: String
    let failedStage: String?
    let reason: String?
    let stageLatencies: RouterStageLatencies
    let totalLatencyMs: Double

    /// Compatibility alias used by pipeline latency analytics.
    var outcome: String { finalOutcome }
    var totalMs: Double { totalLatencyMs }

    static let outcomeIntent = "intent"
    static let outcomeNoIntent = "no_intent"

    static let stageBlank = "blank"
    static let stageNotReady = "not_ready"
    static let stageTokenize = "tokenize"
    static let stageClassify = "classify"
    static let stageNoMatch = "no_match"
    static let stageParseRepair = "parse_repair"
    static let stageMapperDialog = "mapper_dialog"
    static let stageException = "exception"
    static let stageUnsupportedFormat = "unsupported_format"

    static let reasonBlankTranscript = "blank_transcript"
    static let reasonModelNotLoaded = "model_not_loaded"
    static let reasonTokenizeFailed = "tokenize_failed"
    static let reasonClassifyFailed = "classify_failed"
    static let reasonNoMatch = "no_match"
    static let reasonSlotExtractionFailed = "slot_extraction_failed"
    static let reasonMapperOrDialogFailed = "mapper_or_dialog_failed"
    /// A classifier label the spec's `lfm + cloud` marks don't allow executed
    /// locally — the request was deferred to the cloud by the allowlist
    /// policy, not chosen as `cloud_route` by the model.
    static let reasonOutsideLocalPolicy = "outside_local_policy"
    static let reasonInferenceException = "inference_exception"
    static let reasonUnsupportedInputFormat = "unsupported_input_format"
}

/// Legacy name kept for call sites that still refer to metrics.
typealias RouterClassificationMetrics = RouterStageDiagnostic
