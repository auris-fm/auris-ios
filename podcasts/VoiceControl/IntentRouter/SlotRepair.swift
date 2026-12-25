import Foundation

/// Lightweight port of training `_slot_repair.py` / Android `SlotRepair`.
enum SlotRepair {
    /// Extract a call from the transcript alone, given the classified
    /// (tool, action). The product path (classify-then-extract): no model
    /// output is consulted. Returns nil for a slot failure — the caller
    /// defers to the cloud; it is never mapped to `no_match`.
    static func extract(tool: String, action: String, transcript: String) -> ToolCall? {
        if tool == "no_match" {
            return ToolCall(name: "no_match", arguments: [:])
        }
        if isDeferredCondition(transcript: transcript, tool: tool, action: action) {
            return nil
        }

        let utterance = transcript
        var params: [String: Any] = [:]

        if action == "adjust_volume" || action == "adjust_speed" {
            guard let delta = extractAdjustDelta(action: action, utterance: utterance) else {
                return nil
            }
            params["delta"] = delta
        } else {
            params = repairNumericParams(tool: tool, action: action, params: params, utterance: utterance)
            params = repairStringParams(tool: tool, action: action, params: params, utterance: utterance)
        }

        if tool == "dialog_control", action == "provide_slot" {
            repairProvideSlotValue(&params, utterance: utterance, quotes: quotedSpans(utterance))
        }

        // Fill string slots from the transcript alone: a quoted span names
        // the slot ("bookmark this as \"Key Insight\""); nothing is guessed.
        let allowed = allowedParams(tool: tool, action: action)
        let quotes = quotedSpans(utterance)
        if let quote = quotes.last {
            for key in stringKeys where allowed.contains(key) && params[key] == nil {
                params[key] = quote
            }
        }

        guard let finalParams = fillSeekRelativeDefault(tool: tool, action: action, params: params, utterance: utterance) else {
            return nil
        }
        params = finalParams

        var arguments = params
        if !action.isEmpty {
            arguments["action"] = action
        }
        return ToolCall(name: tool, arguments: arguments)
    }

    /// A command conditioned on when to act ("when this ends, rewind ten
    /// seconds") is a slot failure with or without an amount: executing now
    /// ignores the condition. The sleep timer's end-of-episode and
    /// end-of-chapter settings are their own actions, not conditions.
    private static let conditionRegex = try! NSRegularExpression(
        pattern: #"\b(when|after|once)\s+(this|it|the\s+episode|the\s+chapter)\s+(ends|is\s+over|finishes|completes|concludes)\b"#,
        options: [.caseInsensitive]
    )
    private static func isDeferredCondition(transcript: String, tool: String, action: String) -> Bool {
        if tool == "sleep", action == "end_of_episode" || action == "end_of_chapter" {
            return false
        }
        let range = NSRange(transcript.startIndex..., in: transcript)
        return conditionRegex.firstMatch(in: transcript, options: [], range: range) != nil
    }

    /// `adjust_volume` / `adjust_speed`: `delta` is always signed and
    /// non-zero. A stated in-bound amount and direction give that signed
    /// amount; a direction without an amount gives the signed default step
    /// (volume 2, speed 0.25); no stated direction is a slot failure; a
    /// stated amount outside the bound is a slot failure.
    private static func extractAdjustDelta(action: String, utterance: String) -> Double? {
        let lower = utterance.lowercased()
        let range = NSRange(lower.startIndex..., in: lower)
        let upRegex = try! NSRegularExpression(pattern: #"\b(up|increase|louder|raise|higher|faster|speed\s*it\s*up|speed\s*up)\b"#)
        let downRegex = try! NSRegularExpression(pattern: #"\b(down|decrease|lower|quieter|reduce|slower|slow\s*(it\s*)?down)\b"#)
        let up = upRegex.firstMatch(in: lower, options: [], range: range) != nil
        let down = downRegex.firstMatch(in: lower, options: [], range: range) != nil
        guard up != down else { return nil } // no stated direction (or ambiguous both)

        let bound: Double = action == "adjust_volume" ? 100 : 4.5
        let defaultStep: Double = action == "adjust_volume" ? 2 : 0.25

        // A stated amount: bare number or a number with a unit. Hedges bind
        // the number to its amount, not to the unit search.
        var amount: Double?
        let nsRange = NSRange(utterance.startIndex..., in: utterance)
        numberRegex.enumerateMatches(in: utterance, options: [], range: nsRange) { match, _, _ in
            guard amount == nil, let match,
                  let numberRange = Range(match.range, in: utterance),
                  let value = parseNumberPhrase(String(utterance[numberRange]))
            else { return }
            amount = value.doubleValue
        }
        guard let amount else { return up ? defaultStep : -defaultStep }
        guard amount <= bound else { return nil }
        return up ? amount : -amount
    }

    static func repair(
        raw: String,
        utterance: String,
        tool: String,
        action: String
    ) -> ToolCall? {
        guard !tool.isEmpty else { return nil }
        if tool == "no_match" {
            return ToolCall(name: "no_match", arguments: [:])
        }

        let parsed = LfmToolCallParser.parse(raw)
        var params = parsed?.arguments ?? [:]
        params = sanitizeParams(tool: tool, action: action, params: params)
        params = dropNoneLike(params)
        params = repairNumericParams(tool: tool, action: action, params: params, utterance: utterance)
        params = repairStringParams(tool: tool, action: action, params: params, utterance: utterance)
        params = sanitizeParams(tool: tool, action: action, params: params)
        params = dropNoneLike(params)
        guard let finalParams = fillSeekRelativeDefault(tool: tool, action: action, params: params, utterance: utterance) else {
            // Unsupported spoken amount — no repaired call.
            return nil
        }
        params = finalParams

        var arguments = params
        if !action.isEmpty {
            arguments["action"] = action
        }
        return ToolCall(name: tool, arguments: arguments)
    }

    static func collapseRepetition(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var previous: String?
        var out = text
        while previous != out {
            previous = out
            out = replace(wordRepeatRegex, in: out, with: "$1")
            out = replace(threeWordRepeatRegex, in: out, with: "$1")
            out = replace(twoWordRepeatRegex, in: out, with: "$1")
        }
        return out
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
    }

    private static let stringKeys: Set<String> = [
        "episode", "podcast", "title", "ref", "query", "request", "value",
        "timeframe", "tier", "sort_order", "mode", "slot", "target_tool", "target_action",
        "period",
    ]

    // Must cover every (tool, action) ToolCallMapper / ToolSchema can dispatch so
    // sanitizeParams does not strip legitimate generated slots.
    private static let actionParams: [String: [String: Set<String>]] = [
        "playback": [
            "pause": [],
            "resume": [],
            // `direction` is accepted when the model emits it for a
            // direction-only request, but it is not part of the trained tool
            // schema (ToolSchema), so the utterance is the only guaranteed
            // source of direction.
            "seek_relative": ["delta_seconds", "direction"],
            "seek_to": ["position_seconds"],
            "next_episode": [],
        ],
        "effects": [
            "set_speed": ["speed"],
            "adjust_speed": ["delta"],
            "set_trim_mode": ["mode"],
            "set_volume_boost": ["enabled"],
            "query": [],
        ],
        "volume": [
            "set_volume": ["volume"],
            "adjust_volume": ["delta"],
            "query": [],
        ],
        "sleep": [
            "set": ["minutes"],
            "end_of_episode": [],
            "end_of_chapter": [],
            "add_time": ["minutes"],
            "cancel": [],
            "query": [],
        ],
        "chapter": [
            "next": [],
            "previous": [],
            "by_index": ["index"],
            "by_title": ["query"],
            "open_link": ["index", "query"],
            "query_list": [],
            "query_current": [],
            "query_count": [],
            "query_next": [],
        ],
        "bookmark": [
            "add": ["title"],
            "rename": ["ref", "title"],
            "play": ["ref"],
            "delete": ["ref"],
            "delete_all": [],
            "query_list": [],
            "query_count": [],
            "query_nearby": [],
        ],
        "queue": [
            "add_top": ["episode"],
            "add_bottom": ["episode"],
            "remove": ["episode"],
            "move_to_top": ["episode"],
            "move_to_bottom": ["episode"],
            "clear": [],
            "remove_by_podcast": ["podcast"],
            "sort": ["sort_order"],
            "query_contents": [],
            "query_next": [],
            "query_length": [],
            "query_is_queued": ["episode"],
        ],
        "playback_query": [
            "whats_playing": [],
            "position": [],
            "time_remaining": [],
            "current_podcast": [],
            "episode_duration": [],
            "publish_date": [],
            "episode_description": [],
            "download_status": [],
            "episode_title": [],
        ],
        "stats_query": [
            "listening_time": ["period"],
            "top_podcasts": ["period"],
            "episodes_finished": ["period"],
            "listening_streak": [],
            "subscription_count": [],
            "unplayed_total": [],
            "download_stats": [],
            "new_episodes": ["timeframe"],
            "time_since_last_listen": [],
        ],
        "cloud_route": [
            "route": ["request", "tier"],
        ],
        "dialog_control": [
            "begin": ["target_tool", "target_action"],
            "provide_slot": ["target_tool", "target_action", "slot", "value"],
            "confirm": [],
            "deny": [],
            "cancel": [],
            "new_command": ["value"],
        ],
        "no_match": [
            "": [],
        ],
    ]

    private static func allowedParams(tool: String, action: String) -> Set<String> {
        actionParams[tool]?[action] ?? []
    }

    private static func sanitizeParams(
        tool: String,
        action: String,
        params: [String: Any]
    ) -> [String: Any] {
        let allowed = allowedParams(tool: tool, action: action)
        return params.filter { allowed.contains($0.key) }
    }

    private static func dropNoneLike(_ params: [String: Any]) -> [String: Any] {
        params.filter { _, value in
            if let string = value as? String {
                return !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && string.compare("none", options: .caseInsensitive) != .orderedSame
            }
            return true
        }
    }

    private static func repairNumericParams(
        tool: String,
        action: String,
        params: [String: Any],
        utterance: String
    ) -> [String: Any] {
        let allowed = allowedParams(tool: tool, action: action)
        var out = params
        for (key, value) in extractNumericSlots(tool: tool, action: action, utterance: utterance) {
            if allowed.contains(key) {
                // `extractNumericSlots` returns the spoken value with the sign
                // the utterance states ("rewind fifteen seconds" ⇒ -15), so the
                // utterance is authoritative whenever it yields a number; the
                // model's own sign is not consulted here. A direction-only
                // utterance (no amount) is handled in
                // `fillSeekRelativeDefault`, which has no number to work from.
                out[key] = value
            }
        }
        return out
    }

    private static func extractNumericSlots(
        tool: String,
        action: String,
        utterance: String
    ) -> [String: Any] {
        let allowed = allowedParams(tool: tool, action: action)
        var out: [String: Any] = [:]
        if allowed.contains("delta_seconds"), let delta = extractDeltaSeconds(utterance) {
            out["delta_seconds"] = delta
        }
        return out
    }

    /// Fill genuinely absent defaults for `seek_relative`.
    ///
    /// Per the recovery contract (PR 59, cloud-seek-relative):
    /// - The mapper must NOT manufacture a delta for a direction-only call.
    ///   The sink owns the app's configurable seek interval and applies it in
    ///   the request's direction.
    /// - A direction the utterance states decides the sign. When the utterance
    ///   also states an amount, `repairNumericParams` has already replaced the
    ///   magnitude with the spoken one ("rewind fifteen seconds" ⇒ -15). When it
    ///   states a direction alone, the model's magnitude is kept and only the
    ///   sign is corrected ("go back" with a produced `+30` ⇒ `-30`).
    /// - A produced `0` is not a stated amount — when no spoken amount
    ///   appears in the utterance, zero is dropped so the sink receives
    ///   `null` and applies its interval in the stated direction.
    /// - The mapper may fill direction when neither delta nor direction is
    ///   stated — defaults to forward (the only defaulting case).
    /// - Returns nil when the resulting amount exceeds ±1 hour (the contract
    ///   constraint), producing no repaired call at all. Checks both the
    ///   utterance-extracted amount and any produced nonzero delta.
    private static func fillSeekRelativeDefault(
        tool: String,
        action: String,
        params: [String: Any],
        utterance: String
    ) -> [String: Any]? {
        guard tool == "playback", action == "seek_relative" else { return params }

        // Range guard on the resulting amount: a hallucinated two-hour delta
        // or an out-of-range spoken amount must both be rejected.
        if let resultingDelta = params["delta_seconds"] as? Int, resultingDelta != 0 {
            if !isValidDelta(resultingDelta) {
                return nil
            }
        }

        // Never manufacture a delta: the sink owns the app's default interval
        // and applies it in the request's direction.
        // A produced `0` is not a stated amount. When the utterance states
        // no amount, drop the zero so the sink receives `null` and applies
        // its interval. When the utterance states an amount, the repair step
        // (run earlier) has already replaced the zero with the spoken value.
        var out = params
        if let delta = params["delta_seconds"] as? Int, delta == 0 {
            if let spokenDelta = extractDeltaSeconds(utterance) {
                // Utterance states an amount — check it is within range.
                if !isValidDelta(spokenDelta) {
                    // Unsupported spoken amount — no repaired call.
                    return nil
                }
                // If utterance states an amount, keep the repaired value from the
                // earlier repair step (it replaced 0 with the spoken signed amount).
            } else {
                // No spoken amount — drop the zero as unstated.
                out.removeValue(forKey: "delta_seconds")
            }
        }
        if let delta = out["delta_seconds"] as? Int, delta != 0 {
            // A stated direction with no stated amount: "go back" with a
            // produced `+30` must seek backward the model's amount, not forward
            // — the direction is the one thing the utterance states, and the
            // magnitude is the one thing the model produced. Consulting the
            // utterance only when it also names an amount left this case
            // seeking the wrong way.
            if let utteranceDirection = extractDirection(utterance) {
                let negative = utteranceDirection == "backward"
                if (delta < 0) != negative {
                    out["delta_seconds"] = -delta
                }
            }
            return out
        }

        if out["delta_seconds"] != nil { return out }

        // Never overwrite an existing direction with a direction derived from
        // the utterance text — the model's intent is authoritative.
        if out["direction"] != nil { return out }
        // Extract direction from the utterance when the model omitted it.
        // "go back" ⇒ BACKWARD, "skip ahead" ⇒ FORWARD, etc.
        // This is the fixture's bare-zero case: dropping zero leaves an
        // empty call and the utterance-stated direction must survive.
        // Ambiguous words like "skip" alone do not produce a direction; the
        // mapper fills the forward default when the sink needs one.
        if let utteranceDirection = extractDirection(utterance) {
            out["direction"] = utteranceDirection
            return out
        }
        // Neither delta nor direction stated — do not fill a default here.
        // The mapper adds forward only when it needs one for the sink.
        return out
    }

    /// Check if a delta value is within the contract constraint (±1 hour).
    private static func isValidDelta(_ seconds: Int) -> Bool {
        return seconds >= -3600 && seconds <= 3600
    }

    /// Extract direction from utterance text.
    /// Returns "backward" for backward cues, "forward" for forward cues.
    private static func extractDirection(_ utterance: String) -> String? {
        let lower = utterance.lowercased()
        if backRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil {
            return "backward"
        }
        if aheadRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil {
            return "forward"
        }
        return nil
    }

    private static func extractDeltaSeconds(_ utterance: String) -> Int? {
        let lower = utterance.lowercased()

        // "a minute", "an hour": the article is the number one.
        let articleRange = NSRange(lower.startIndex..., in: lower)
        let normalized = articleUnitRegex.stringByReplacingMatches(
            in: lower, options: [], range: articleRange, withTemplate: "one $2"
        )
        var pairs = durationPairs(normalized)

        // Alternatives and self-corrections take the last stated amount:
        // "skip ten or twenty seconds" and "skip ten, no, twenty seconds"
        // give twenty. A compound duration (no "or"/"no" between the pairs)
        // still sums — "one minute thirty seconds" is one amount.
        if pairs.count >= 2,
           let firstRange = alternativeSpanRange(pairs: pairs, in: normalized),
           alternativeJoinRegex.firstMatch(in: normalized, options: [], range: firstRange) != nil
        {
            pairs = [pairs.last!]
        }

        var seconds: Int
        if let fromPairs = secondsFromPairs(pairs) {
            seconds = fromPairs
        } else if pairs.isEmpty, aMinuteRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil {
            seconds = 60
        } else {
            return nil
        }

        // "a minute and a half": the trailing half is half the last unit.
        let lowerNormalized = NSRange(normalized.startIndex..., in: normalized)
        if andAHalfRegex.firstMatch(in: normalized, options: [], range: lowerNormalized) != nil,
           let last = pairs.last {
            seconds += Int((toSeconds(last.0.doubleValue, unit: last.1) / 2).rounded())
        }
        if backRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil {
            return -seconds
        }
        return seconds
    }

    private static func durationPairs(_ utterance: String) -> [(NSNumber, String)] {
        var pairs: [(NSNumber, String)] = []
        let nsRange = NSRange(utterance.startIndex..., in: utterance)
        numberRegex.enumerateMatches(in: utterance, options: [], range: nsRange) { match, _, _ in
            guard let match, let numberRange = Range(match.range, in: utterance) else { return }
            let numberText = String(utterance[numberRange])
            guard let value = parseNumberPhrase(numberText) else { return }
            let afterNumber = match.range.location + match.range.length
            let unitSearch = NSRange(location: afterNumber, length: utterance.utf16.count - afterNumber)
            // unitRegex has a leading \s* to allow a single space between
            // number and unit. The whitespace offset must be 0 or 1 to
            // prevent binding unrelated numbers to later units.
            // `NSRange.location` is already `Int`, so no cast is needed and the
            // offset cannot be negative for a match inside `unitSearch`.
            // A hedge between the number and the unit ("ten or so seconds",
            // "about ten seconds") binds the pair anyway — a hedged amount is
            // that amount, never a direction-only seek. The window is bounded
            // so an unrelated later number does not bind to this unit.
            guard let unitMatch = hedgeUnitRegex.firstMatch(in: utterance, options: [], range: unitSearch),
                  let unitRange = Range(unitMatch.range(at: unitMatch.numberOfRanges - 1), in: utterance),
                  (unitMatch.range(at: 0).location - afterNumber) <= hedgeWindow
            else { return }
            pairs.append((value, String(utterance[unitRange]).lowercased()))
        }
        return pairs
    }

    private static func secondsFromPairs(_ pairs: [(NSNumber, String)]) -> Int? {
        guard !pairs.isEmpty else { return nil }
        var total = 0.0
        for (value, unit) in pairs {
            total += toSeconds(value.doubleValue, unit: unit)
        }
        return Int(total)
    }

    private static func toSeconds(_ value: Double, unit: String) -> Double {
        if unit.hasPrefix("hour") || unit == "hr" || unit == "hrs" {
            return value * 3600
        }
        if unit.hasPrefix("min") {
            return value * 60
        }
        return value
    }

    private static func parseNumberPhrase(_ text: String) -> NSNumber? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: " ")
        if let int = Int(raw) { return NSNumber(value: int) }
        if let double = Double(raw) { return NSNumber(value: double) }
        let parts = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        if parts.count == 2, let tens = tensMap[parts[0]], let ones = ones1to9[parts[1]] {
            return NSNumber(value: tens + ones)
        }
        guard parts.count == 1 else { return nil }
        if let ones = onesMap[parts[0]] { return NSNumber(value: ones) }
        if let tens = tensMap[parts[0]] { return NSNumber(value: tens) }
        return nil
    }

    private static let onesMap: [String: Int] = [
        "zero": 0, "oh": 0, "one": 1, "two": 2, "three": 3, "four": 4,
        "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
        "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]
    private static let ones1to9: [String: Int] = onesMap.filter {
        ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine"].contains($0.key)
    }
    private static let tensMap: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]

    private static func repairStringParams(
        tool: String,
        action: String,
        params: [String: Any],
        utterance: String
    ) -> [String: Any] {
        let quotes = quotedSpans(utterance)
        let allowed = allowedParams(tool: tool, action: action)
        var out = params
        if action == "provide_slot", allowed.contains("value") {
            repairProvideSlotValue(&out, utterance: utterance, quotes: quotes)
        }
        for key in Array(out.keys) {
            guard stringKeys.contains(key), let value = out[key] as? String else { continue }
            if let repaired = repairOneString(key: key, value: value, utterance: utterance, quotes: quotes) {
                out[key] = repaired
            }
        }
        return out
    }

    private static func repairProvideSlotValue(
        _ params: inout [String: Any],
        utterance: String,
        quotes: [String]
    ) {
        switch params["slot"] as? String {
        case "title":
            if let quote = quotes.last {
                params["value"] = quote
            } else {
                let cleaned = utterance
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: ".?! "))
                if !cleaned.isEmpty {
                    params["value"] = cleaned
                }
            }
        case "ref":
            if thisOneRegex.firstMatch(
                in: utterance,
                range: NSRange(utterance.startIndex..., in: utterance)
            ) != nil {
                params["value"] = "this"
            }
        default:
            break
        }
    }

    private static func repairOneString(
        key: String,
        value: String,
        utterance: String,
        quotes: [String]
    ) -> String? {
        let cleaned = collapseRepetition(value.trimmingCharacters(in: .whitespacesAndNewlines))
        if key == "title", let quote = quotes.last {
            if looksGarbled(cleaned) || isBrokenCopy(cleaned, quote) {
                return quote
            }
        }
        if ["title", "value", "ref"].contains(key), !quotes.isEmpty {
            let quote = quotes.count == 1 ? quotes[0] : quotes.last!
            if isBrokenCopy(cleaned, quote) {
                return quote
            }
        }
        return cleaned != value ? cleaned : nil
    }

    static func quotedSpans(_ utterance: String) -> [String] {
        var spans: [String] = []
        let nsRange = NSRange(utterance.startIndex..., in: utterance)
        doubleQuoteRegex.enumerateMatches(in: utterance, options: [], range: nsRange) { match, _, _ in
            guard let match, let range = Range(match.range(at: 1), in: utterance) else { return }
            spans.append(String(utterance[range]))
        }

        var index = utterance.startIndex
        while index < utterance.endIndex {
            if utterance[index] != "'" {
                index = utterance.index(after: index)
                continue
            }
            let prev = index > utterance.startIndex ? utterance[utterance.index(before: index)] : nil
            let next = utterance.index(after: index) < utterance.endIndex
                ? utterance[utterance.index(after: index)]
                : nil
            if let prev, prev.isLetter, let next, next.isLetter {
                index = utterance.index(after: index)
                continue
            }

            var cursor = utterance.index(after: index)
            var buffer = ""
            var closed = false
            while cursor < utterance.endIndex {
                if utterance[cursor...].lowercased().hasPrefix("'n'") {
                    let end = utterance.index(cursor, offsetBy: 3)
                    buffer += String(utterance[cursor..<end])
                    cursor = end
                    continue
                }
                let char = utterance[cursor]
                if char != "'" {
                    buffer.append(char)
                    cursor = utterance.index(after: cursor)
                    continue
                }
                let prevChar = cursor > utterance.startIndex ? utterance[utterance.index(before: cursor)] : nil
                let nextChar = utterance.index(after: cursor) < utterance.endIndex
                    ? utterance[utterance.index(after: cursor)]
                    : nil
                if prevChar?.lowercased() == "n", nextChar?.lowercased() == "t" {
                    buffer.append("'")
                    cursor = utterance.index(after: cursor)
                    continue
                }
                if let prevChar, prevChar.isLetter, let nextChar, nextChar.isLetter {
                    buffer.append("'")
                    cursor = utterance.index(after: cursor)
                    continue
                }
                if buffer.trimmingCharacters(in: .whitespacesAndNewlines).count >= 3 {
                    spans.append(buffer)
                }
                index = utterance.index(after: cursor)
                closed = true
                break
            }
            if !closed { break }
        }
        return spans
    }

    static func looksGarbled(_ value: String?) -> Bool {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return true
        }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.compare("none", options: .caseInsensitive) == .orderedSame
            || text.compare("null", options: .caseInsensitive) == .orderedSame
        {
            return true
        }
        let full = NSRange(text.startIndex..., in: text)
        if waitLoopRegex.firstMatch(in: text, range: full) != nil { return true }
        if wordRepeatRegex.firstMatch(in: text, range: full) != nil { return true }
        let collapsed = collapseRepetition(text)
        return text.count >= 20 && Double(collapsed.count) < Double(text.count) * 0.8
    }

    static func isBrokenCopy(_ pred: String, _ target: String) -> Bool {
        if pred.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return false
        }
        let predLower = pred.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let targetLower = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if predLower == targetLower { return false }
        if predLower.count >= 6,
           targetLower.hasPrefix(predLower),
           targetLower.count > predLower.count + 1
        {
            return true
        }
        let ratio = sequenceSimilarity(predLower, targetLower)
        if ratio >= 0.78 { return true }
        if ratio >= 0.62, shareContentToken(predLower, targetLower) { return true }
        return editDistance(predLower, targetLower) <= max(2, targetLower.count / 8)
    }

    private static func shareContentToken(_ left: String, _ right: String) -> Bool {
        let stop: Set<String> = [
            "the", "a", "an", "of", "and", "to", "in", "for", "on",
            "episode", "from", "that", "this",
        ]
        let tokenRegex = try! NSRegularExpression(pattern: #"[A-Za-z0-9']+"#)
        func tokens(_ text: String) -> Set<String> {
            var out = Set<String>()
            let range = NSRange(text.startIndex..., in: text)
            tokenRegex.enumerateMatches(in: text, options: [], range: range) { match, _, _ in
                guard let match, let tokenRange = Range(match.range, in: text) else { return }
                let token = String(text[tokenRange]).lowercased()
                if !stop.contains(token), token.count >= 4 {
                    out.insert(token)
                }
            }
            return out
        }
        return !tokens(left).intersection(tokens(right)).isEmpty
    }

    private static func sequenceSimilarity(_ left: String, _ right: String) -> Double {
        if left == right { return 1.0 }
        let maxLen = max(left.count, right.count)
        if maxLen == 0 { return 1.0 }
        return 1.0 - Double(editDistance(left, right)) / Double(maxLen)
    }

    private static func editDistance(_ left: String, _ right: String) -> Int {
        if left == right { return 0 }
        if left.isEmpty { return right.count }
        if right.isEmpty { return left.count }
        let leftChars = Array(left)
        let rightChars = Array(right)
        var prev = Array(0...rightChars.count)
        for i in leftChars.indices {
            var current = Array(repeating: 0, count: rightChars.count + 1)
            current[0] = i + 1
            for j in rightChars.indices {
                let cost = leftChars[i] == rightChars[j] ? 0 : 1
                current[j + 1] = min(
                    prev[j + 1] + 1,
                    current[j] + 1,
                    prev[j] + cost
                )
            }
            prev = current
        }
        return prev[rightChars.count]
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    private static let wordRepeatRegex = try! NSRegularExpression(
        pattern: #"\b(\w+)(?:[\s,]+\1){2,}\b"#,
        options: [.caseInsensitive]
    )
    private static let threeWordRepeatRegex = try! NSRegularExpression(
        pattern: #"\b(\w+\s+\w+\s+\w+)(?:[\s,]+\1)+\b"#,
        options: [.caseInsensitive]
    )
    private static let twoWordRepeatRegex = try! NSRegularExpression(
        pattern: #"\b(\w+\s+\w+)(?:[\s,]+\1)+\b"#,
        options: [.caseInsensitive]
    )
    private static let aMinuteRegex = try! NSRegularExpression(pattern: #"\ba\s+minute\b"#)
    // "a minute", "an hour": the article is the number one. Group 2 is the unit.
    private static let articleUnitRegex = try! NSRegularExpression(
        pattern: #"\b(a|an)(\s+(?:seconds?|secs?|minutes?|mins?|hours?|hrs?))\b"#,
        options: [.caseInsensitive]
    )
    // "… and a half": half of the last stated unit.
    private static let andAHalfRegex = try! NSRegularExpression(
        pattern: #"\band\s+a\s+half\b"#, options: [.caseInsensitive]
    )
    // Alternatives ("or") and self-corrections ("no,"): the last amount wins.
    private static let alternativeJoinRegex = try! NSRegularExpression(
        pattern: #"\b(or|no)\b"#, options: [.caseInsensitive]
    )
    // A hedge between the number and its unit still binds the pair; the
    // window bounds the gap so an unrelated later number does not bind.
    private static let hedgeUnitRegex = try! NSRegularExpression(
        pattern: #"\s*(?:(?:or\s+(?:so|about|thereabouts)|about|roughly|approximately|around|some)\s*)?(seconds?|secs?|minutes?|mins?|hours?|hrs?)\b"#,
        options: [.caseInsensitive]
    )
    private static let hedgeWindow = 11

    /// The range in the normalized text from just after the first duration
    /// pair's number to the last pair's number — where an "or"/"no" decides
    /// between a compound duration and alternatives.
    private static func alternativeSpanRange(pairs: [(NSNumber, String)], in text: String) -> NSRange? {
        guard pairs.count >= 2 else { return nil }
        // Find the first and last number+unit positions by rescanning.
        let range = NSRange(text.startIndex..., in: text)
        var positions: [Int] = []
        numberRegex.enumerateMatches(in: text, options: [], range: range) { match, _, _ in
            guard let match else { return }
            positions.append(match.range.location)
        }
        guard positions.count >= 2 else { return nil }
        let start = positions[0]
        let end = positions.last!
        return NSRange(location: start, length: end - start)
    }
    // Include backward/backwards — `\bback\b` does not match inside those words.
    private static let backRegex = try! NSRegularExpression(pattern: #"\b(back|backward|backwards|rewind|behind)\b"#)
    // Forward direction cues — ahead, forward, skip ahead, next.
    private static let aheadRegex = try! NSRegularExpression(pattern: #"\b(ahead|forward|skip\s*ahead|next|advance)\b"#)
    // The app's default seek interval is owned by the playback sink
    // (`PlaybackManagerSink`), not by the repair step; a constant here would be
    // a second source of truth and is dead code.
    private static let numberRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z])(?:\d+(?:\.\d+)?|(?:twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)(?:[-\s](?:one|two|three|four|five|six|seven|eight|nine))?|(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|zero|oh))(?![A-Za-z])"#,
        options: [.caseInsensitive]
    )
    private static let thisOneRegex = try! NSRegularExpression(
        pattern: #"\bthis one\b"#,
        options: [.caseInsensitive]
    )
    private static let doubleQuoteRegex = try! NSRegularExpression(pattern: #""([^"]{1,80})""#)
    private static let waitLoopRegex = try! NSRegularExpression(
        pattern: #"\bwait(?:[\s,]+wait){2,}\b"#,
        options: [.caseInsensitive]
    )
}
