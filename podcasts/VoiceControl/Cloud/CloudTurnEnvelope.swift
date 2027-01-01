import Foundation

/// Item 5 (iOS half) — the per-logical-turn envelope for `GET /api/v1/assistant/turn`.
///
/// Contract (`docs/specs/cloud-assistant.md` → "Turn control fields"):
/// - `request_id`: client-assigned UUID, stable for the logical turn, reused
///   across transport attempts; a server-assigned id must never be auto-retried.
/// - `capabilities`: advertise `search_results_v1` only when the client can
///   render the structured `result` event (see `CloudClientCapabilities`).
/// - `route_hint`: `{operation, arguments}` supplied only by typed UI flows or a
///   validated upstream parser — never synthesized from free text.
/// - There is NO `context.recent_conversation`: the envelope never carried one on the wire
///   and the never-serialized field (with its provider plumbing) is deleted (monthly review
///   core#157). Conversation history stays server-side, reachable through the conversation id.
/// One app-owned confirmation the app is holding, as the turn frame carries it
/// (`pending_confirmation`, cloud-assistant.md > Turn control fields): `{pending_id, operation:
/// {tool, action, arguments}, question}`. Typed CURRENT STATE, not conversation history: the
/// operation is the exact one the app began, so the server resolves the listener's reply against
/// it and never has to reconstruct what was pending. `question` is the app's own confirmation
/// line (what it spoke).
struct CloudPendingConfirmation: Equatable {
    let pendingId: String
    let tool: String
    let action: String
    let arguments: [String: CloudRouteJSONValue]
    let question: String
}

struct CloudTurnEnvelope: Equatable {
    let requestId: String
    let capabilities: [String]
    let routeHint: CloudRouteHint?
    /// The conversation identity this turn carries. Required by the admission contract on
    /// every turn; nothing is sent when it is absent, so a caller that forgets it produces a
    /// frame the server must refuse rather than a silently stateless turn.
    let conversation: CloudPreparedConversation?
    /// The app-owned confirmation this turn answers, while one is pending. Nil for an ordinary
    /// turn, and then omitted from the frame (byte-identical to the frame before the field).
    let pendingConfirmation: CloudPendingConfirmation?

    /// Builds the envelope for one logical turn. The prepared conversation is REQUIRED: the
    /// envelope's single identity IS the admitted utterance's `requestId` — the id the ASR
    /// pipeline minted at admission and the manager prepared. There is no fallback mint here:
    /// a turn without an admitted identity is refused upstream (sink), never re-identifed.
    /// Keeping ONE identity on the type means every consumer — wire frame, socket/result
    /// registration, bind callbacks, diagnostics — binds the same value (reviewer 9ab31c6d).
    static func make(
        capabilities: [String],
        routeHint: CloudRouteHint?,
        conversation: CloudPreparedConversation,
        pendingConfirmation: CloudPendingConfirmation? = nil
    ) -> CloudTurnEnvelope {
        CloudTurnEnvelope(
            requestId: conversation.requestId,
            capabilities: capabilities,
            routeHint: routeHint,
            conversation: conversation,
            pendingConfirmation: pendingConfirmation
        )
    }
}

/// Client capabilities the server negotiates against. Advertise a capability
/// only when the client implements its side of the contract.
enum CloudClientCapabilities {
    static let searchResultsV1 = "search_results_v1"

    /// - Parameter rendersStructuredResults: true only once the iOS renderer
    ///   handles the result/empty/unavailable states, scope, and play/seek
    ///   eligibility (`search_results_v1`). Until then the server falls back to
    ///   deterministic short `token` text plus `done`.
    static func advertised(rendersStructuredResults: Bool) -> [String] {
        rendersStructuredResults ? [searchResultsV1] : []
    }
}

/// A structured, validated route hint. Constructed only by typed UI flows or a
/// validated upstream parser — free-text turns pass `nil` and keep today's
/// `cloud_route` interpretation path.
struct CloudRouteHint: Equatable {
    let operation: String
    let arguments: [String: CloudRouteJSONValue]
}

/// Builds the turn envelope — the per-turn fields the server contracts on
/// (`request_id`, `capabilities` gating, typed-only `route_hint`; conversation
/// history is server-side and never client-supplied).
///
/// This is the **single** place that asserts the envelope's shape: the WebSocket
/// authenticate frame is built from it, and the contract tests pin it through
/// that frame. It previously duplicated the frame assembly as a POST-body
/// builder that no production path called, which meant the tests could pass while
/// the shipped frame drifted from what they pinned.
enum CloudRouteRequestBuilder {
    /// The transport-neutral envelope, as the frame/body merges it.
    static func envelope(
        request: String,
        context: CloudRouteContext,
        turn: CloudTurnEnvelope,
        sourceTranscript: String? = nil,
        sourceLanguage: String? = nil,
        uiLanguage: String? = nil
    ) -> [String: Any] {
        // SOURCE-FIRST RUNTIME REQUEST (core b6eafe25): the runtime `request` carries the complete
        // wake-trimmed SOURCE utterance when one is available — the English routing translation
        // selects the action but never REPLACES the original the model answers. When no original
        // exists (backend translate exposes English only), the available text is used without
        // fabricating an original.
        let runtimeRequest = sourceTranscript?.isEmpty == false ? sourceTranscript! : request
        // Omitted when absent, never invented. The owning contract scopes the episode and its
        // position to "when a current episode exists" and forbids inventing either: an empty
        // `episode_id` is an ID that names nothing, and a zero position is a measurement the
        // client did not make. Both read as real to the server, so the discovery turn — the
        // app's normal first interaction, with nothing playing — must send neither.
        var contextObject: [String: Any] = [:]
        // EVERY playback-position key is omitted when there is no episode context — not just
        // the id and the client position. `recent_reference_positions` is a position key too:
        // sending an empty array still asserts that the client has a position history for a
        // turn where no current episode exists, and the contract says to omit playback positions
        // entirely in that case. An empty array is not "absent" on the wire.
        if let episodeId = context.episodeId {
            contextObject["episode_id"] = episodeId
            contextObject["recent_reference_positions"] = context.recentReferencePositions
        }
        if let clientPositionMs = context.clientPositionMs {
            contextObject["client_position_ms"] = clientPositionMs
        }
        if let podcastId = context.podcastId { contextObject["podcast_id"] = podcastId }
        if let referencePositionMs = context.referencePositionMs { contextObject["reference_position_ms"] = referencePositionMs }
        if let previousReferencePositionMs = context.previousReferencePositionMs { contextObject["previous_reference_position_ms"] = previousReferencePositionMs }

        // No `recent_conversation`. The owning paragraph retains conversation history
        // SERVER-side and forbids client-supplied history in the frame, so sending ours
        // would offer the model text the server never authenticated. Local memory stays
        // local; the conversation identity below is what makes the server's own history
        // reachable.

        var payload: [String: Any] = [
            "request": runtimeRequest,
            "context": contextObject,
            // The turn's ONE identity: the admitted utterance id the envelope was built with.
            // A retry of the same logical turn must present the same `request_id`, so minting
            // a fresh one here would make the server see a second logical turn.
            "request_id": turn.requestId,
        ]
        // The admission contract requires both on EVERY turn, first included. Carried at
        // the top level rather than inside `context`, and independent of episode
        // availability: a conversation is not a property of what is playing.
        if let conversation = turn.conversation {
            payload["conversation_id"] = conversation.conversationId
            payload["conversation_mode"] = conversation.mode
        }
        // Omitted (not empty) when nothing is advertised: the server's fallback
        // path is the absence of the capability.
        if !turn.capabilities.isEmpty {
            payload["capabilities"] = turn.capabilities
        }
        // OPTIONAL source_language: the ASR pipeline's actual LID when it detected one. Unknown
        // is OMITTED, never invented (not the OS locale, not a default "en"): the wire field's
        // whole value is that it states what the pipeline measured. Preserves yue vs zh.
        if let sourceLanguage, !sourceLanguage.isEmpty {
            payload["source_language"] = sourceLanguage
        }
        // OPTIONAL ui_language: the primary language subtag of the app's current UI locale
        // (cloud-assistant.md > API). Omitted when unknown, never invented; the server treats a
        // malformed value as absent. Checked with the same bounded-tag shape as source_language.
        if let uiLanguage, !uiLanguage.isEmpty, Self.isBoundedLanguageTag(uiLanguage) {
            payload["ui_language"] = uiLanguage
        }
        // PENDING CONFIRMATION: typed current state, sent on EVERY turn while the app holds one,
        // and omitted entirely when it holds none.
        if let pending = turn.pendingConfirmation {
            payload["pending_confirmation"] = [
                "pending_id": pending.pendingId,
                "operation": [
                    "tool": pending.tool,
                    "action": pending.action,
                    "arguments": encodeJSONValues(pending.arguments),
                ],
                "question": pending.question,
            ]
        }
        if let routeHint = turn.routeHint {
            payload["route_hint"] = [
                "operation": routeHint.operation,
                "arguments": encodeJSONValues(routeHint.arguments),
            ]
        }
        return payload
    }

    /// The bounded language-tag shape `source_language` and `ui_language` share: a 2–8 letter
    /// primary subtag followed by optional 1–8 character alphanumeric subtags, at most 35 ASCII
    /// characters (cloud-assistant.md > API).
    static func isBoundedLanguageTag(_ tag: String) -> Bool {
        guard !tag.isEmpty, tag.count <= 35, tag.allSatisfy({ $0.isASCII }) else { return false }
        let parts = tag.split(separator: "-", omittingEmptySubsequences: false)
        guard let primary = parts.first, (2...8).contains(primary.count),
              primary.allSatisfy({ $0.isASCII && $0.isLetter })
        else { return false }
        return parts.dropFirst().allSatisfy { part in
            (1...8).contains(part.count) && part.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        }
    }

    private static func encodeJSONValues(_ values: [String: CloudRouteJSONValue]) -> [String: Any] {
        values.mapValues { encodeJSONValue($0) }
    }

    private static func encodeJSONValue(_ value: CloudRouteJSONValue) -> Any {
        switch value {
        case .string(let string): return string
        case .int(let int): return int
        case .double(let double): return double
        case .bool(let bool): return bool
        case .null: return NSNull()
        case .object(let object): return encodeJSONValues(object)
        case .array(let array): return array.map { encodeJSONValue($0) }
        }
    }
}
