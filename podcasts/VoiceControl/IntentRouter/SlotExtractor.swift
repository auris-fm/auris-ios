import Foundation

/// Lightweight port of the Python slot extractor (`extract_call`) / Android
/// `SlotExtractor`.
enum SlotExtractor {
    /// Extract a call from the transcript alone, given the classified
    /// (tool, action). The product path (classify-then-extract): no model
    /// output is consulted. Returns nil for a slot failure — the caller
    /// defers to the cloud; it is never mapped to `no_match`.
    static func extract(tool: String, action: String, transcript: String) -> ToolCall? {
        guard !tool.isEmpty else { return nil }
        if tool == "no_match" {
            return ToolCall(name: "no_match", arguments: [:])
        }
        if isDeferredCondition(transcript: transcript, tool: tool, action: action) {
            return nil
        }
        // Negated commands ("don't skip 30 seconds") and context-referencing
        // amounts ("Alice's speaking duration", "the same amount") need
        // state the extractor does not have: they refuse, never execute.
        if negationRegex.firstMatch(
            in: transcript, options: [],
            range: NSRange(transcript.startIndex..., in: transcript)
        ) != nil || dialogReferenceRegex.firstMatch(
            in: transcript, options: [],
            range: NSRange(transcript.startIndex..., in: transcript)
        ) != nil {
            return nil
        }
        // An ordinal tens+second before a position noun ("the thirty second
        // minute") is not a duration: no action reads it as 30 s.
        if ordinalPositionRegex.firstMatch(
            in: transcript, options: [],
            range: NSRange(transcript.startIndex..., in: transcript)
        ) != nil {
            return nil
        }
        // A bare "again"/"once more" repeats the previous call: dialog state
        // the extractor does not have. With a stated direction ("skip ahead
        // once again") the direction still reads normally.
        if let m = bareAgainRegex.firstMatch(
            in: transcript, options: [],
            range: NSRange(transcript.startIndex..., in: transcript)
        ), m.range == NSRange(transcript.startIndex..., in: transcript) {
            return nil
        }
        // A scale word on a duration action composes only through the
        // number tables; a scale word after a scale word ("five hundred
        // thousand") is bigger than the reader composes: fail, never the
        // partial (Python reads the same rule in extract_call).
        if readsDurations(tool: tool, action: action),
           scaleAfterScaleRegex.firstMatch(
               in: transcript, options: [],
               range: NSRange(transcript.startIndex..., in: transcript)
           ) != nil
        {
            return nil
        }
        // A second step — a "then" after a stated duration that introduces
        // another amount ("skip thirty seconds then two minutes") — has no
        // summing rule and acting on the first amount alone is not what was
        // said: refuse, so the request defers to the cloud.
        if readsDurations(tool: tool, action: action),
           statesASecondStep(transcript, tool: tool, action: action)
        {
            return nil
        }

        // Corrections take the last stated amount: one central rewrite of
        // the amount spans before any extractor reads the text.
        let utterance = correctedRequest(transcript)
        var params: [String: Any] = [:]

        // A stated but unreadable or out-of-bound amount is a slot failure —
        // it must not fall back to a direction-only call (Python
        // `numeric_slots_supported` fails the call, it does not drop the slot).
        if tool == "playback", action == "seek_relative",
           let extracted = tryExtractDeltaSeconds(transcript),
           extracted == nil
        {
            return nil
        }
        // A negated-only direction on a seek ("not fast forward") is a slot
        // failure, never an empty call the mapper could default.
        if tool == "playback", action == "seek_relative",
           negatedOnlyDirection(utterance.lowercased())
        {
            return nil
        }

        if action == "adjust_volume" || action == "adjust_speed" {
            guard let delta = extractAdjustDelta(action: action, utterance: utterance) else {
                return nil
            }
            params["delta"] = delta
        } else {
            params = extractNumericSlots(tool: tool, action: action, utterance: utterance)
        }

        let allowed = allowedParams(tool: tool, action: action)

        // cloud_route carries the preserved transcript as the request — the
        // user's own words, never router output.
        if tool == "cloud_route", allowed.contains("request") {
            let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { params["request"] = trimmed }
        }

        // Quoted spans fill string slots one per span, in order: the first
        // quote names the first allowed key ("rename 'Intro' to 'Key
        // point'" sets ref=Intro, title=Key point), the second the next.
        let quotes = quotedSpans(transcript)
        let orderedStringKeys = stringKeys.filter { allowed.contains($0) }
        for (key, quote) in zip(orderedStringKeys, quotes) where params[key] == nil {
            params[key] = quote
        }

        // A stated stats period/timeframe is filled even though the slot is
        // optional: a query that names "this week" carries it, and the
        // Python reference's patterns decide the label. `period` is one
        // shared vocabulary (the last stated phrase wins); `timeframe`
        // keeps a quoted span and only falls back to the pattern.
        if allowed.contains("period"), let period = matchedPeriod(transcript) {
            params["period"] = period
        }
        if allowed.contains("timeframe"), params["timeframe"] == nil,
           let timeframe = extractedTimeframe(transcript) {
            params["timeframe"] = timeframe
        }

        // Fractional chapter indexes ("chapter 3.5", "three point five",
        // "three quarters") are unreadable: a stated but invalid index fails
        // the call even though open_link's index is optional.
        if tool == "chapter",
           let fractional = fractionalChapterRegex.firstMatch(
               in: utterance, options: [],
               range: NSRange(utterance.startIndex..., in: utterance)
           ),
           let span = Range(fractional.range(at: 1), in: utterance),
           let value = parseNumberPhrase(String(utterance[span]))?.doubleValue,
           value.truncatingRemainder(dividingBy: 1) != 0
        {
            return nil
        }

        // Queue placement: the unquoted name directly before "after this
        // one/episode/the current one" names the episode (narrow: only on
        // queue add/move, only those placement phrases).
        if tool == "queue",
           queuePlacementActions.contains(action),
           params["episode"] == nil,
           let mention = queueMentionRegex.firstMatch(
               in: utterance, options: [],
               range: NSRange(utterance.startIndex..., in: utterance)
           ),
           let nameRange = Range(mention.range(at: 1), in: utterance)
        {
            var name = String(utterance[nameRange]).trimmingCharacters(in: .whitespaces)
            if let strip = queueNameTailRegex.firstMatch(
                in: name, options: [],
                range: NSRange(name.startIndex..., in: name)
            ), let stripRange = Range(strip.range, in: name) {
                name = String(name[..<stripRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            if !name.isEmpty,
               genericQueueNameRegex.firstMatch(
                   in: name, options: [],
                   range: NSRange(name.startIndex..., in: name)
               ) == nil
            {
                params["episode"] = name
            }
        }

        // A classified action whose slot the transcript never states (or
        // states out of bound) is a slot failure: the mapper could not
        // dispatch it, so the request defers to the cloud instead.
        if tool != "cloud_route" {
            for key in allowedParams(tool: tool, action: action)
            where params[key] == nil && isRequired(tool, action, key: key) {
                return nil
            }
        }

        guard let finalParams = fillSeekRelativeDefault(tool: tool, action: action, params: params, utterance: utterance) else {
            return nil
        }
        params = finalParams

        // A stated scale word must be part of what was read ("six hundred
        // and five" -> 605): a ones-digit read beside it is the leftover-
        // number failure, never a smaller amount. The magnitude counts —
        // "skip back six hundred seconds" is −600 — and the minutes slot is
        // checked too ("set a sleep timer for two hundred minutes").
        if readsDurations(tool: tool, action: action),
           scaleWordRegex.firstMatch(in: transcript, options: [], range: NSRange(transcript.startIndex..., in: transcript)) != nil
        {
            var v: Double?
            for key in ["delta_seconds", "position_seconds", "minutes", "speed", "volume"] {
                if let n = params[key] as? NSNumber { v = n.doubleValue; break }
            }
            guard let value = v, abs(value) >= 100 else { return nil }
        }

        var arguments = params
        if !action.isEmpty {
            arguments["action"] = action
        }
        return ToolCall(name: tool, arguments: arguments)
    }

    /// True when the action's slots include a duration ("delta_seconds" for
    /// the seeks, "minutes" for the sleep timer): only those actions can hit
    /// a second-step utterance.
    private static func readsDurations(tool: String, action: String) -> Bool {
        let allowed = allowedParams(tool: tool, action: action)
        return allowed.contains("delta_seconds") || allowed.contains("minutes")
    }

    /// True for a second step: a "then" (with or without "and", after a
    /// comma or a period, or bare) that comes after a stated duration and
    /// introduces another amount. A "then" before the first duration ("ok,
    /// then skip thirty seconds") or one that leads a command for a
    /// different slot ("then play episode two", "then turn the volume to 5")
    /// is not a second step: the first command stands.
    private static func statesASecondStep(
        _ transcript: String,
        tool: String,
        action: String
    ) -> Bool {
        let text = transcript
        let range = NSRange(text.startIndex..., in: text)
        var matches: [NSTextCheckingResult] = []
        thenRegex.enumerateMatches(in: text, options: [], range: range) { match, _, _ in
            if let match { matches.append(match) }
        }
        for match in matches {
            guard let thenRange = Range(match.range, in: text) else { continue }
            let before = String(text[..<thenRange.lowerBound])
            let after = String(text[thenRange.upperBound...])
            // A seek after "then" is a command of the seek's slot. When this
            // call is not a seek, whatever follows the "then" is that seek's
            // business, not more amount for this slot.
            let afterHasSeekVerb = seekVerbRegex.firstMatch(
                in: after, options: [],
                range: NSRange(after.startIndex..., in: after)
            ) != nil
            // Only a stated duration before the "then" makes this a second
            // step; a lead-in number ("ok so 3 things, then skip thirty
            // seconds") is not an amount.
            guard statesDuration(before) else { continue }
            if !allowedParams(tool: tool, action: action).contains("delta_seconds"), afterHasSeekVerb {
                continue
            }
            if hasDurationPairs(after) || continuesAmount(after) {
                return true
            }
            // A "then" leading another same-slot command with a bare amount
            // ("skip thirty, then go back ten") is also a second step.
            if allowedParams(tool: tool, action: action).contains("delta_seconds"),
               afterHasSeekVerb, hasBareAmount(after)
            {
                return true
            }
        }
        return false
    }

    /// True when the text states an amount: a duration with a unit, or a
    /// bare amount on a seek command ("skip ten then twenty").
    private static func statesDuration(_ text: String) -> Bool {
        !durationPairs(text).isEmpty || statesBareAmount(text)
    }

    private static func hasDurationPairs(_ text: String) -> Bool {
        !durationPairs(text).isEmpty
    }

    /// True when the text is just a bare amount ("then twenty", "then
    /// another twenty seconds"); a number inside a different command ("then
    /// play episode two") is not a second step.
    private static func continuesAmount(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?"))
        return continuesAmountRegex.firstMatch(
            in: trimmed, options: [],
            range: NSRange(trimmed.startIndex..., in: trimmed)
        ) != nil
    }


    // MARK: Conditions on when to act

    /// A command conditioned on when to act is a slot failure, with or
    /// without an amount: executing now ignores the condition. The shared
    /// condition vocabulary: a clause starting with "when", "once",
    /// "after", "as soon as", "until", "in <duration>" or "if". Not
    /// conditions: a seek target (the condition word directly follows "to",
    /// "back to" or "the part"), politeness ("if you can", "if possible",
    /// "if you don't mind", "if that's okay", "when you get a chance"), and
    /// the sleep timer, whose delay is its own slot.
    private static let conditionMarkersRegex = try! NSRegularExpression(
        pattern: #"\b(when|once(?!\s+(?:more|again|twice))|after|as\s+soon\s+as|until|if)\b"#,
        options: [.caseInsensitive]
    )
    // Negated commands: "don't skip 30 seconds" must not execute as +30.
    private static let negationRegex = try! NSRegularExpression(
        pattern: #"\b(?:don't|do not|no need to|never)\b[^,!.?]{0,30}?\b(?:skip|jump|rewind|back|forward|ahead)\b|\bstop\s+(?:\w+\s+){0,1}(?:skip|jump|rewind|seek|advanc|go|back|fast[- ]?forward)\w*ing\b"#,
        options: [.caseInsensitive]
    )
    // Context-referencing amounts need dialog state the extractor lacks.
    private static let dialogReferenceRegex = try! NSRegularExpression(
        pattern: #"\b(?:whichever|combined|median|strictly between|speaking duration|the shorter of|the longer of|half the length of|my (?:first|last|most recent|previous|earlier) (?:request|movement|skip|command)|that movement|the same|use my)\b"#,
        options: [.caseInsensitive]
    )
    // A stated scale word ("six hundred", "two thousand", "a hundred"): on
    // a duration action it must be part of what was read, never left over.
    private static let scaleWordRegex = try! NSRegularExpression(
        pattern: #"\b(?:hundred|thousand|million|dozen)s?\b"#,
        options: [.caseInsensitive]
    )
    // Scale words repeated ("hundred thousand") do not compose.
    private static let scaleAfterScaleRegex = try! NSRegularExpression(
        pattern: #"\b(?:hundred|thousand|million)\s+(?:hundred|thousand|million)\b"#,
        options: [.caseInsensitive]
    )
    // Ordinal tens+second before a position noun.
    private static let ordinalPositionRegex = try! NSRegularExpression(
        pattern: #"\b(?:twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)\s+second\s+(?:minute|mark|episode|chapter|track|part)\b"#,
        options: [.caseInsensitive]
    )
    // A bare repeat request, anchored to the whole utterance.
    private static let bareAgainRegex = try! NSRegularExpression(
        pattern: #"^\s*(?:once\s+more|one\s+more\s+time|again)[!.?\s]*$"#,
        options: [.caseInsensitive]
    )
    // A "then" with an optional leading comma/period and "and".
    private static let thenRegex = try! NSRegularExpression(
        pattern: #"(?:[,.]?\s*(?:and\s+)?)\bthen\b"#,
        options: [.caseInsensitive]
    )
    // A bare amount that continues a prior amount after "then": an optional
    // "another", the number, an optional unit, an optional "more", nothing
    // else ("then twenty", "then another twenty seconds").
    private static let continuesAmountRegex = try! NSRegularExpression(
        pattern: #"^(?:another\s+)?(?:\d+(?:\.\d+)?|(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|zero|oh|hundred)(?:\s+hundred)?)(?:\s+(?:seconds?|minutes?|hours?))?(?:\s+more)?$"#,
        options: [.caseInsensitive]
    )
    private static let inDurationRegex = try! NSRegularExpression(
        pattern: #"\bin\s+(?:(?:about|roughly|around|approximately|some|or\s+so)\s+)?(?:half(?:\s+an?)?|a|an|\d+|(?:twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)(?:[-\s](?:one|two|three|four|five|six|seven|eight|nine))?|(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|zero|oh))\b.{0,16}?\b(seconds?|secs?|minutes?|mins?|hours?|hrs?)\b"#,
        options: [.caseInsensitive]
    )
    // "start of minute twelve" / "beginning of the minute five".
    private static let startOfMinuteRegex = try! NSRegularExpression(
        pattern: #"\b(?:start|beginning)\s+of\s+(?:the\s+)?minute\s+((?:\d+(?:\.\d+)?|(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)(?:[-\s](?:one|two|three|four|five|six|seven|eight|nine))?))\b"#,
        options: [.caseInsensitive]
    )
    // An hour quantity directly before the mark phrase ("go to the 1-hour
    // 10-minute mark").
    private static let hourPrefixRegex = try! NSRegularExpression(
        pattern: #"\b((?:\d+|(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)))\s*(?:hours?|hrs?)\s*(?:and\s+)?$"#,
        options: [.caseInsensitive]
    )
    private static let seekTargetRegex = try! NSRegularExpression(
        pattern: #"(?:\bto|\bback\s+to|\bthe\s+part)\s*$"#,
        options: [.caseInsensitive]
    )
    private static let politenessRegex = try! NSRegularExpression(
        pattern: #"^\s*(?:if\s+you\s+can|if\s+possible|if\s+you\s+don'?t\s+mind|if\s+that'?s\s+okay|when\s+you\s+get\s+a\s+chance)\b"#,
        options: [.caseInsensitive]
    )

    static func isDeferredCondition(transcript: String, tool: String, action: String) -> Bool {
        // Actions whose trigger is part of the action are not conditions:
        // the sleep timer's end-of-episode and end-of-chapter settings are
        // their own actions, and a sleep delay is the slot itself.
        if tool == "sleep" {
            return false
        }
        // The rule is for commands that execute now; questions and cloud
        // requests are not deferred by a condition word.
        if tool == "playback_query" || tool == "stats_query" || tool == "cloud_route"
            || action.hasPrefix("query")
        {
            return false
        }
        // Queue placement: for queue add/move, "after this one/episode/the
        // current one" IS the placement, not a trigger.
        var text = transcript
        if tool == "queue",
           queuePlacementActions.contains(action),
           let placement = queuePlacementRegex.firstMatch(
               in: text, options: [], range: NSRange(text.startIndex..., in: text)
           ), let placementRange = Range(placement.range, in: text)
        {
            text = text.replacingCharacters(in: placementRange, with: " ")
        }
        let range = NSRange(text.startIndex..., in: text)
        if inDurationRegex.firstMatch(in: text, options: [], range: range) != nil {
            return true
        }
        var deferred = false
        conditionMarkersRegex.enumerateMatches(in: text, options: [], range: range) { match, _, _ in
            guard let match, let matchRange = Range(match.range, in: text) else { return }
            let rest = String(text[matchRange.lowerBound...])
            if politenessRegex.firstMatch(in: rest, options: [], range: NSRange(rest.startIndex..., in: rest)) != nil {
                return
            }
            let before = String(text[..<matchRange.lowerBound])
            let beforeRange = NSRange(before.startIndex..., in: before)
            if seekTargetRegex.firstMatch(in: before, options: [], range: beforeRange) != nil {
                return
            }
            deferred = true
        }
        return deferred
    }

    // MARK: Corrections

    /// Corrections take the last stated amount. Markers: "no", "rather",
    /// "instead", "actually", "I mean", "sorry", "no wait", "make that".
    /// Contrast alternatives ("rather than five", "instead of the intro")
    /// name rejected values, not replacement requests, so their amount is
    /// stripped. A bare numeric restatement borrows the abandoned span's
    /// unit ("skip ten seconds, actually twenty" reads "twenty seconds").
    private static let correctionMarkersRegex = try! NSRegularExpression(
        pattern: #"\b(no\s+wait|make\s+that|i\s+mean|no|rather|instead|actually|sorry)\b"#,
        options: [.caseInsensitive]
    )
    private static let contrastPhraseRegex = try! NSRegularExpression(
        pattern: #"\b(?:rather\s+than|instead\s+of)\s+(?:[a-z0-9.]+(?:\s+[a-z]+)?)"#,
        options: [.caseInsensitive]
    )

    static func correctedRequest(_ utterance: String) -> String {
        var text = replace(contrastPhraseRegex, in: utterance, with: "")
        // Apply the last correction first, then re-scan, so earlier
        // corrections' positions stay valid as the text shrinks.
        while let marker = lastCorrectionMarker(in: text) {
            guard let markerRange = Range(marker, in: text) else { break }
            let prefix = String(text[..<markerRange.lowerBound])
            var replacement = String(text[markerRange.upperBound...])
            // "of" / "than" continues a contrast phrase, not a correction.
            if replacement.range(of: #"^\s*(?:of|than)\b"#, options: .regularExpression) != nil {
                break
            }
            guard let previous = firstQuantitySpan(in: prefix) else { break }
            let replacementCore = replacement.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n,.!?"))
            guard firstNumberSpan(in: replacementCore) != nil else { break }
            // A bare numeric restatement keeps the explicitly stated unit.
            let unit = unitAfterNumber(in: prefix, span: previous)
            if let unit,
               replacementCore.range(of: #"^[a-z0-9.]+$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                replacement = " " + replacementCore + " " + unit
            }
            text = String(prefix[..<previous.lowerBound]) + replacement
        }
        return text
    }

    /// The last correction marker's range in the text, or nil.
    private static func lastCorrectionMarker(in text: String) -> NSRange? {
        let range = NSRange(text.startIndex..., in: text)
        return correctionMarkersRegex.matches(in: text, options: [], range: range).last?.range
    }

    /// The first stated-quantity span in the text, or nil: a number
    /// phrase, and also the named quantities Python's `first_quantity` reads
    /// — "a minute" (article + time unit), a chapter ordinal, a named speed.
    /// The correction cut starts at the earliest of them so "a minute and a
    /// half, no, thirty seconds" drops the whole abandoned amount, not only
    /// its trailing number.
    private static func firstQuantitySpan(in text: String) -> Range<String.Index>? {
        let full = NSRange(text.startIndex..., in: text)
        var starts: [String.Index] = []
        if let match = numberRegex.firstMatch(in: text, options: [], range: full),
           let range = Range(match.range, in: text) {
            starts.append(range.lowerBound)
        }
        let refs: [(NSRegularExpression, Int)] = [
            (articleDurationRegex, 0),
            (ordinalBeforeChapterRegex, 1),
            (namedSpeedRegex, 0),
        ]
        for (regex, group) in refs {
            if let match = regex.firstMatch(in: text, options: [], range: full),
               match.numberOfRanges > group,
               let range = Range(match.range(at: group), in: text) {
                starts.append(range.lowerBound)
            }
        }
        guard let start = starts.min() else { return nil }
        // End of the earliest span: prefer a number span at that start, else
        // the named-quantity span at that start.
        if let match = numberRegex.firstMatch(in: text, options: [], range: full),
           let range = Range(match.range, in: text), range.lowerBound == start {
            return range
        }
        for (regex, group) in refs {
            if let match = regex.firstMatch(in: text, options: [], range: full),
               match.numberOfRanges > group,
               let range = Range(match.range(at: group), in: text),
               range.lowerBound == start {
                return range
            }
        }
        return nil
    }

    private static let articleDurationRegex = try! NSRegularExpression(
        pattern: #"\ban?(?=\s+(?:seconds?|minutes?|hours?)\b)"#, options: [.caseInsensitive]
    )
    private static let namedSpeedRegex = try! NSRegularExpression(
        pattern: #"\b(?:normal speed|maximum(?: speed)?)\b"#, options: [.caseInsensitive]
    )

    /// The first number-phrase span in the text, or nil.
    private static func firstNumberSpan(in text: String) -> Range<String.Index>? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = numberRegex.firstMatch(in: text, options: [], range: range),
              let numberRange = Range(match.range, in: text)
        else { return nil }
        return numberRange
    }

    /// The stated unit directly after a number span: a time unit or a rate
    /// unit ("seconds", "percent", "x", "times"). Nil when the number is bare.
    private static func unitAfterNumber(in text: String, span: Range<String.Index>) -> String? {
        let after = String(text[span.upperBound...])
        let range = NSRange(after.startIndex..., in: after)
        guard let match = hedgeUnitRegex.firstMatch(in: after, options: [], range: range),
              let unitRange = Range(match.range(at: match.numberOfRanges - 1), in: after),
              (match.range(at: 0).location) <= hedgeWindow
        else { return nil }
        return String(after[unitRange]).lowercased()
    }

    // MARK: Numeric slots

    private static func extractNumericSlots(
        tool: String,
        action: String,
        utterance: String
    ) -> [String: Any] {
        let allowed = allowedParams(tool: tool, action: action)
        var out: [String: Any] = [:]
        if allowed.contains("position_seconds"), let position = extractPositionSeconds(utterance) {
            out["position_seconds"] = position
        }
        if allowed.contains("delta_seconds"), let delta = extractDeltaSeconds(utterance) {
            out["delta_seconds"] = delta
        }
        if allowed.contains("minutes"), let minutes = extractMinutes(utterance) {
            out["minutes"] = minutes
        }
        if allowed.contains("speed"), let speed = extractSpeed(utterance) {
            out["speed"] = speed
        }
        if allowed.contains("volume"), let volume = extractVolume(utterance) {
            out["volume"] = volume
        }
        if allowed.contains("index"), let index = extractChapterIndex(utterance) {
            out["index"] = index
        }
        return out
    }

    /// `seek_to`: a stated position in seconds. "restart"/"beginning" is 0;
    /// "ten minutes before the end" is negative; otherwise the stated
    /// duration is the offset from the start. No stated position is a slot
    /// failure.
    private static let restartRegex = try! NSRegularExpression(
        pattern: #"\b(restart|beginning|start\s+of|from\s+the\s+start)\b"#, options: [.caseInsensitive]
    )
    private static let beforeEndRegex = try! NSRegularExpression(
        pattern: #"\b(?:(?:before|from)\s+(?:the\s+)?(?:end|last)|from\s+the\s+end)\b"#, options: [.caseInsensitive]
    )
    private static let minuteMarkRegex = try! NSRegularExpression(
        pattern: #"\bminutes?\s+((?:\d+(?:\.\d+)?|\w+\s+point\s+\w+|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty))\b"#,
        options: [.caseInsensitive]
    )
    private static let queuePlacementActions: Set<String> = ["add_top", "add_bottom", "move_to_top", "move_to_bottom"]
    private static let queuePlacementRegex = try! NSRegularExpression(
        pattern: #"\bafter\s+(?:this\s+(?:one|episode)|the\s+current\s+(?:one|episode))\b"#,
        options: [.caseInsensitive]
    )
    private static let queueMentionRegex = try! NSRegularExpression(
        pattern: #"^(?:play|add|queue\s+up|move)\s+(.+?)\s+(?:to\s+(?:my\s+|the\s+)?queue\s+)?after\s+(?:this\s+(?:one|episode)|the\s+current\s+(?:one|episode))\b"#,
        options: [.caseInsensitive]
    )
    /// Pronouns and generic episode words are not names: "play this after
    /// this one" states no episode, so it stays a slot failure.
    private static let genericQueueNameRegex = try! NSRegularExpression(
        pattern: #"^(?:this|it|that|the\s+(?:episode|one|current\s+one|podcast|show))$"#,
        options: [.caseInsensitive]
    )
    private static let queueNameTailRegex = try! NSRegularExpression(
        pattern: #"\s+to\s+(?:my\s+|the\s+)?queue$"#,
        options: [.caseInsensitive]
    )

    private static let fractionalChapterRegex = try! NSRegularExpression(
        pattern: #"\bchapters?\s+((?:\d+(?:\.\d+)?|\w+\s+point\s+\w+|\w+\s+quarters?))\b"#,
        options: [.caseInsensitive]
    )

    /// "the ten minute thirty mark": the mark phrase leads with the
    /// minutes and then a second number (unit-less "thirty", or with
    /// "seconds"); both required. A bare "ten minute mark" does not match
    /// here and falls through to the duration path instead.
    private static let leadingMarkRegex = try! NSRegularExpression(
        pattern: #"\b((?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|\d+))\s+minutes?\s+((?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|\d+))(?:\s+seconds?)?\s+mark\b"#,
        options: [.caseInsensitive]
    )
    /// An optional trailing seconds word after a minute mark ("minute ten
    /// thirty"); bounded so "minute ten" stops at ten.
    private static let secondsWordRegex = try! NSRegularExpression(
        pattern: #"^\s+((?:(?:oh|zero)\s+)?(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty)(?:\s+(?:one|two|three|four|five|six|seven|eight|nine))?)\b"#,
        options: [.caseInsensitive]
    )

    private static func extractPositionSeconds(_ utterance: String) -> Int? {
        let lower = utterance.lowercased()
        let lowerRange = NSRange(lower.startIndex..., in: lower)
        // "the start of minute twelve" is 12:00 elapsed: the gold convention
        // reads minute N as N minutes (720 for twelve).
        if let startMatch = startOfMinuteRegex.firstMatch(in: lower, options: [], range: lowerRange),
           let numberRange = Range(startMatch.range(at: 1), in: lower),
           let value = parseNumberPhrase(String(lower[numberRange]))?.doubleValue
        {
            return Int(value * 60)
        }
        if restartRegex.firstMatch(in: lower, options: [], range: lowerRange) != nil {
            return 0
        }
        let normalized = normalizedAmountText(lower)
        if let mark = leadingMarkSeconds(normalized) ?? minuteMarkSeconds(normalized) {
            // "the 1-hour 10-minute mark": an hour part before the minute
            // phrase counts too, or 1:10 reads as 600 (missing the hour).
            var total = mark
            let markStart = normalized.range(of: "(?:the\\s+)?\\d", options: .regularExpression)?.lowerBound
            if let markStart {
                let before = String(normalized[..<markStart])
                if let hourMatch = hourPrefixRegex.firstMatch(
                    in: before, options: [],
                    range: NSRange(before.startIndex..., in: before)
                ), let hourRange = Range(hourMatch.range(at: 1), in: before),
                   let hours = parseNumberPhrase(String(before[hourRange]))?.doubleValue
                {
                    total += Int(hours * 3600)
                }
            }
            return total
        }
        guard let seconds = durationSeconds(normalized) else { return nil }
        if beforeEndRegex.firstMatch(in: lower, options: [], range: lowerRange) != nil {
            return -seconds
        }
        return seconds
    }

    /// `sleep.set` / `sleep.add_time`: the stated delay in whole minutes.
    /// Whole minutes within the sleep bound (1–1440). A non-whole number of
    /// minutes ("a minute and a half", "90 seconds") is a slot failure, not
    /// a truncation.
    private static func extractMinutes(_ utterance: String) -> Int? {
        // The minutes slot is the sleep timer, not a seek: a negated direction
        // word ("sleep timer 10 minutes, not behind") says nothing about the
        // amount, so no negation masking or failing here.
        let normalized = normalizedAmountText(durationClause(utterance.lowercased()))
        let pairs = durationPairs(normalized)
        guard !pairs.isEmpty else { return nil }
        var total = 0.0
        for (value, unit) in pairs {
            total += toMinutes(value.doubleValue, unit: unit)
        }
        guard total.truncatingRemainder(dividingBy: 1) == 0 else { return nil }
        let minutes = Int(total)
        return minutes >= 1 && minutes <= 1440 ? minutes : nil
    }

    private static func toMinutes(_ value: Double, unit: String) -> Double {
        if unit.hasPrefix("hour") || unit == "hr" || unit == "hrs" {
            return value * 60
        }
        if unit.hasPrefix("sec") {
            return value / 60
        }
        return value
    }

    /// Number-kind context of the text right after a number span: "duration"
    /// (a time unit follows), "rate" (percent / x / times follows), or nil.
    private static func quantityContext(_ text: String, after span: Range<String.Index>) -> String? {
        let unit = unitAfterNumber(in: text, span: span)
        guard let unit else { return nil }
        if unit.hasPrefix("sec") || unit.hasPrefix("min") || unit.hasPrefix("hour") || unit == "hr" || unit == "hrs" {
            return "duration"
        }
        return "rate"
    }

    /// `set_speed`: "1.5x", "two times", a plain 0.5–5.0 number ("set speed
    /// to 1.5"), "maximum speed" is 5.0, "normal speed" is 1.0. Numbers
    /// that state a duration are not speeds. The last stated value wins.
    private static let attachedXRegex = try! NSRegularExpression(
        pattern: #"(\d+(?:\.\d+)?)\s*x\b"#, options: [.caseInsensitive]
    )
    private static let maxSpeedRegex = try! NSRegularExpression(
        pattern: #"\b(max(?:imum)?(?:\s+speed)?|maximum\s+speed)\b"#, options: [.caseInsensitive]
    )
    private static let normalSpeedRegex = try! NSRegularExpression(
        pattern: #"\bnormal\s+speed\b"#, options: [.caseInsensitive]
    )

    private static func extractSpeed(_ utterance: String) -> Double? {
        let lower = utterance.lowercased()
        let range = NSRange(lower.startIndex..., in: lower)
        if let attached = attachedXRegex.firstMatch(in: lower, options: [], range: range),
           let valueRange = Range(attached.range(at: 1), in: lower),
           let value = Double(lower[valueRange])
        {
            return value
        }
        var candidate: Double?
        let hasSpeedWord = lower.contains("speed")
        numberRegex.enumerateMatches(in: lower, options: [], range: range) { match, _, _ in
            guard let match, let span = Range(match.range, in: lower),
                  let value = parseNumberPhrase(String(lower[span]))?.doubleValue
            else { return }
            if quantityContext(lower, after: span) == "duration" { return }
            let after = String(lower[span.upperBound...]).trimmingCharacters(in: .whitespaces)
            if after.hasPrefix("x") || after.hasPrefix("times") {
                candidate = value
                return
            }
            if value >= 0.5, value <= 5.0, value.truncatingRemainder(dividingBy: 1) != 0 || hasSpeedWord {
                candidate = value
            }
        }
        if let candidate { return candidate }
        if maxSpeedRegex.firstMatch(in: lower, options: [], range: range) != nil {
            return 5.0
        }
        if normalSpeedRegex.firstMatch(in: lower, options: [], range: range) != nil {
            return 1.0
        }
        return nil
    }

    /// `set_volume`: a stated level 0–100. Numbers that state a duration or
    /// a rate are not levels; counts of things ("episode 5") are not levels.
    /// The last stated value wins.
    private static let countingNounRegex = try! NSRegularExpression(
        pattern: #"\b(?:episodes?|chapters?|books?|shows?|podcasts?|parts?|tracks?)\s+$"#,
        options: [.caseInsensitive]
    )
    /// The noun AFTER the number ("rewind two chapters"): a count, not a
    /// number of seconds or a level.
    private static let countingNounAfterRegex = try! NSRegularExpression(
        pattern: #"^[\s-]+(?:episodes?|chapters?|books?|shows?|podcasts?|parts?|tracks?)\b"#,
        options: [.caseInsensitive]
    )

    /// True for a number that counts a noun, before it ("chapter 3") or
    /// after it ("two chapters").
    private static func countsANoun(_ text: String, span: Range<String.Index>) -> Bool {
        let before = String(text[..<span.lowerBound])
        if countingNounRegex.firstMatch(
            in: before,
            options: [],
            range: NSRange(before.startIndex..., in: before)
        ) != nil { return true }
        let after = String(text[span.upperBound...])
        return countingNounAfterRegex.firstMatch(
            in: after,
            options: [],
            range: NSRange(after.startIndex..., in: after)
        ) != nil
    }

    /// The alternatives chain ("A or B" between amount spans) reduces to its
    /// last member, mirroring Python's _alternatives_reduction for the slot
    /// readers that scan first-wins. Bounded: a hedge separator ("ten or so
    /// seconds") is not an alternative.
    private static func alternativesChainReduction(_ utterance: String) -> String {
        let nsText = utterance as NSString
        var matches: [NSTextCheckingResult] = []
        numberRegex.enumerateMatches(in: utterance, options: [], range: NSRange(location: 0, length: nsText.length)) { match, _, _ in
            if let match { matches.append(match) }
        }
        guard matches.count >= 2 else { return utterance }
        var lastOfChain: (match: NSTextCheckingResult, start: Int)?
        for i in 1..<matches.count {
            let gapStart = NSMaxRange(matches[i - 1].range)
            let gapEnd = matches[i].range.location
            guard gapEnd > gapStart else { continue }
            let gap = nsText.substring(with: NSRange(location: gapStart, length: gapEnd - gapStart))
            // Only an alternative join (plus percent wording) between the
            // two amounts.
            let cleaned = gap.replacingOccurrences(
                of: #"[\s%]|percent(?:age)?"#, with: "",
                options: .regularExpression
            )
            if cleaned == "or" {
                let firstStart: Int
                if let prev = lastOfChain, prev.match == matches[i - 1] {
                    firstStart = prev.start  // contiguous chain: keep its start
                } else {
                    firstStart = matches[i - 1].range.location
                }
                lastOfChain = (matches[i], firstStart)
            }
        }
        guard let chain = lastOfChain else { return utterance }
        // Replace the chain region with the last member (+ any unit riding it).
        let afterStart = NSMaxRange(chain.match.range)
        var unitEnd = afterStart
        if let unit = hedgeUnitRegex.firstMatch(
            in: utterance, options: [],
            range: NSRange(location: afterStart, length: nsText.length - afterStart)
        ), unit.range.location - afterStart <= 1 {
            unitEnd = NSMaxRange(unit.range)
        }
        let prefix = nsText.substring(to: chain.start)
        let lastStart = chain.match.range.location
        let winner = nsText.substring(with: NSRange(location: lastStart, length: unitEnd - lastStart))
        let suffix = nsText.substring(from: unitEnd)
        return prefix + winner + suffix
    }

    private static func extractVolume(_ utterance: String) -> Int? {
        let lower = utterance.lowercased()
        let range = NSRange(lower.startIndex..., in: lower)
        // The FIRST stated level wins (Python reads the first number in
        // 0..100): "volume to 5 then skip ten" is 5 — the "ten" belongs to
        // the seek after "then". An alternatives chain is reduced first
        // (Python's _alternatives_reduction): "40 percent or 50 percent"
        // keeps the chain's last member before the first-win read.
        let reduced = alternativesChainReduction(lower)
        let scanTarget = reduced
        let scanRange = NSRange(scanTarget.startIndex..., in: scanTarget)
        var candidate: Int?
        numberRegex.enumerateMatches(in: scanTarget, options: [], range: scanRange) { match, _, stop in
            guard let match, let span = Range(match.range, in: scanTarget),
                  let value = parseNumberPhrase(String(scanTarget[span]))?.doubleValue
            else { return }
            if quantityContext(scanTarget, after: span) == "duration" { return }
            if countsANoun(scanTarget, span: span) { return }
            // A percent is the volume's own unit ("volume 40 percent").
            if value >= 0, value <= 100, value.truncatingRemainder(dividingBy: 1) == 0 {
                candidate = Int(value)
                stop.pointee = true
            }
        }
        return candidate
    }

    /// `chapter.by_index`: "chapter three", "chapter 7", "the third
    /// chapter". A non-integer chapter ("chapter 3.5") is a slot failure.
    private static func extractChapterIndex(_ utterance: String) -> Int? {
        let lower = utterance.lowercased()
        let range = NSRange(lower.startIndex..., in: lower)
        var index: Int?
        chapterWordRegex.enumerateMatches(in: lower, options: [], range: range) { match, _, _ in
            guard index == nil, let match else { return }
            let utf16End = match.range.upperBound
            guard utf16End < lower.utf16.count else { return }
            let afterStart = lower.index(lower.startIndex, offsetBy: utf16End)
            let rest = String(lower[afterStart...]).trimmingCharacters(in: .whitespaces)
            let restRange = NSRange(rest.startIndex..., in: rest)
            if let number = numberRegex.firstMatch(in: rest, options: [], range: restRange),
               let numberRange = Range(number.range, in: rest),
               let value = parseNumberPhrase(String(rest[numberRange]))
            {
                let double = value.doubleValue
                if double.truncatingRemainder(dividingBy: 1) == 0, double > 0 {
                    index = Int(double)
                } else {
                    index = -1 // stated but not a valid chapter number
                }
                return
            }
            if let ordinal = ordinalRegex.firstMatch(in: rest, options: [], range: restRange),
               let ordinalRange = Range(ordinal.range, in: rest),
               let value = ordinalMap[String(rest[ordinalRange])]
            {
                index = value
            }
        }
        if index == -1 { return nil }
        if index == nil {
            // "the third chapter": the ordinal names the chapter.
            let beforeRange = NSRange(lower.startIndex..., in: lower)
            if let ordinal = ordinalBeforeChapterRegex.firstMatch(in: lower, options: [], range: beforeRange),
               let ordinalRange = Range(ordinal.range(at: 1), in: lower),
               let value = ordinalMap[String(lower[ordinalRange])]
            {
                index = value
            }
        }
        return index
    }

    private static let ordinalBeforeChapterRegex = try! NSRegularExpression(
        pattern: #"\b(?:the\s+)?(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|eleventh|twelfth|thirteenth|fourteenth|fifteenth|twentieth|thirtieth|fortieth|fiftieth|sixtieth)\s+chapter\b"#,
        options: [.caseInsensitive]
    )

    private static let chapterWordRegex = try! NSRegularExpression(
        pattern: #"\bchapter\s+"#, options: [.caseInsensitive]
    )
    private static let ordinalRegex = try! NSRegularExpression(
        pattern: #"\b(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|eleventh|twelfth|thirteenth|fourteenth|fifteenth|twentieth|thirtieth|fortieth|fiftieth|sixtieth)\b"#,
        options: [.caseInsensitive]
    )
    private static let ordinalMap: [String: Int] = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5,
        "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9, "tenth": 10,
        "eleventh": 11, "twelfth": 12, "thirteenth": 13, "fourteenth": 14,
        "fifteenth": 15, "twentieth": 20, "thirtieth": 30, "fortieth": 40,
        "fiftieth": 50, "sixtieth": 60,
    ]

    // MARK: Adjust delta

    /// `adjust_volume` / `adjust_speed`: `delta` is always signed and
    /// non-zero. A stated in-bound amount and direction give that signed
    /// amount (the last stated amount wins); a direction without an amount
    /// gives the signed default step (volume 2, speed 0.25); no stated
    /// direction is a slot failure; a stated amount outside the bound is a
    /// slot failure.
    private static func extractAdjustDelta(action: String, utterance: String) -> Double? {
        let lower = utterance.lowercased()
        let range = NSRange(lower.startIndex..., in: lower)
        let up = upRegex.firstMatch(in: lower, options: [], range: range) != nil
        let down = downRegex.firstMatch(in: lower, options: [], range: range) != nil
        guard up != down else { return nil } // no stated direction (or ambiguous both)

        let bound: Double = action == "adjust_volume" ? 100 : 4.5
        let defaultStep: Double = action == "adjust_volume" ? 2 : 0.25

        // The last stated amount; a number that counts a noun ("chapter 3")
        // is not an adjustment amount, and one that states a duration
        // ("five minutes") is not either.
        var amount: Double?
        numberRegex.enumerateMatches(in: lower, options: [], range: range) { match, _, _ in
            guard let match, let span = Range(match.range, in: lower),
                  let value = parseNumberPhrase(String(lower[span]))?.doubleValue
            else { return }
            if quantityContext(lower, after: span) != nil { return }
            if countsANoun(lower, span: span) { return }
            amount = value
        }
        guard let amount else { return up ? defaultStep : -defaultStep }
        guard amount <= bound else { return nil }
        return up ? amount : -amount
    }

    // MARK: Relative seek

    /// Fill `direction` for a direction-only `seek_relative`. The sink owns
    /// the app's configurable seek interval, so no delta is ever
    /// manufactured here: an extracted delta (already validated in range by
    /// the extractor's bound) is passed through as stated; a direction-only
    /// utterance carries just the stated direction; neither stated means an
    /// empty argument set and the mapper fills the forward default when the
    /// sink needs one.
    private static func fillSeekRelativeDefault(
        tool: String,
        action: String,
        params: [String: Any],
        utterance: String
    ) -> [String: Any]? {
        guard tool == "playback", action == "seek_relative" else { return params }

        var out = params
        if let delta = out["delta_seconds"] as? Int {
            guard delta != 0, isValidDelta(delta) else { return nil }
            return out
        }
        // A direction the utterance states decides the sign. "skip" alone
        // states no direction; the mapper fills forward only when the sink
        // needs one.
        if let direction = extractDirection(utterance) {
            out["direction"] = direction
        }
        return out
    }

    /// Check if a delta value is within the contract constraint (±1 hour).
    private static func isValidDelta(_ seconds: Int) -> Bool {
        return seconds >= -3600 && seconds <= 3600
    }

    /// Extract direction from utterance text.
    /// Returns "backward" for backward cues, "forward" for forward cues.
    private static func extractDirection(_ utterance: String) -> String? {
        // Negated direction words state nothing: match on the masked text.
        let lower = maskNegatedDirections(utterance.lowercased())
        let range = NSRange(lower.startIndex..., in: lower)
        if seekCorrectionRegex.firstMatch(in: lower, options: [], range: range) != nil {
            return "forward"
        }
        if backRegex.firstMatch(in: lower, range: range) != nil {
            return "backward"
        }
        if aheadRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil {
            return "forward"
        }
        return nil
    }

    /// Fold "<x> <unit> and a half" into "(x + 0.5) <unit>" ("two minutes
    /// and a half" reads "2.5 minutes", "an hour and a half" reads "1.5
    /// hour"). Nil when the text carries no such phrase.
    private static func foldAndAHalf(_ text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = andAHalfRegex.firstMatch(in: text, options: [], range: range),
              let matchRange = Range(match.range, in: text)
        else { return nil }
        let prefix = String(text[..<matchRange.lowerBound])
        let suffix = String(text[matchRange.upperBound...])
        guard let number = numberRegex.matches(in: prefix, options: [], range: NSRange(prefix.startIndex..., in: prefix)).last,
              let numberRange = Range(number.range, in: prefix),
              let value = parseNumberPhrase(String(prefix[numberRange]))?.doubleValue
        else { return nil }
        // The unit rides the number ("one minute and a half") or follows the
        // marker ("fifteen and a half seconds").
        let unitWord: String
        if let stated = unitAfterNumber(in: prefix, span: numberRange) {
            unitWord = String(prefix[numberRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard !unitWord.isEmpty else { return nil }
            if stated != unitWord { return nil }
            return String(prefix[..<numberRange.lowerBound])
                + "\(value + 0.5) " + unitWord + suffix
        }
        let unit = unitAfterNumber(in: suffix, span: suffix.startIndex..<suffix.startIndex)
        guard let unit else { return nil }
        _ = unit
        if let unitMatch = hedgeUnitRegex.firstMatch(
            in: suffix,
            options: [],
            range: NSRange(suffix.startIndex..., in: suffix)
        ), let unitRange = Range(unitMatch.range, in: suffix) {
            return String(prefix[..<numberRange.lowerBound])
                + "\(value + 0.5) " + unit
                + suffix[unitRange.upperBound...]
        }
        return nil
    }

    /// Run the delta extractor, distinguishing "nothing stated" (the
    /// direction-only fallback applies) from "stated but unreadable or out of
    /// bound" (a slot failure).
    private static func tryExtractDeltaSeconds(_ transcript: String) -> Int?? {
        let normalized = normalizedAmountText(transcript.lowercased())
        guard durationPairs(normalized).isEmpty else {
            return .some(extractDeltaSeconds(transcript))
        }
        return nil
    }

    private static func extractDeltaSeconds(_ utterance: String) -> Int? {
        // Mask negated direction words on the FULL utterance before the clause
        // cut, and fail a negated-only sentence outright: "skip thirty
        // seconds, not forward" must not reach the skip-verb fallback with
        // its negated direction hidden by the cut.
        let full = utterance.lowercased()
        if negatedOnlyDirection(full) {
            return nil
        }
        let lower = maskNegatedDirections(full)
        let normalized = normalizedAmountText(durationClause(lower))
        var pairs = durationPairs(normalized)

        // Alternatives and self-corrections take the last stated amount:
        // "skip ten or twenty seconds" and "skip ten, no, twenty seconds"
        // give twenty. The winner is the whole phrase after the last join
        // that states an amount, so a compound winner sums — "skip two
        // minutes or one minute thirty seconds" is 90, not the trailing
        // pair's 30, and a trailing marker ("…, sorry") does not steal the
        // winner. A compound duration with no alternative join between the
        // spans still sums — "one minute thirty seconds" is one amount.
        if pairs.count >= 2,
           let firstRange = alternativeSpanRange(pairs: pairs, in: normalized),
           alternativeJoinRegex.firstMatch(in: normalized, options: [], range: firstRange) != nil
        {
            let joinMatches = alternativeJoinRegex.matches(
                in: normalized, options: [], range: NSRange(normalized.startIndex..., in: normalized)
            ).reversed()
            var winner: [(NSNumber, String)] = []
            for join in joinMatches {
                guard let joinRange = Range(join.range, in: normalized) else { continue }
                let suffix = String(normalized[joinRange.upperBound...])
                let suffixPairs = durationPairs(suffix)
                if !suffixPairs.isEmpty {
                    winner = suffixPairs
                    break
                }
            }
            pairs = winner.isEmpty ? [pairs.last!] : winner
        }

        let totalSeconds: Double? = secondsFromPairsAsDouble(pairs) ?? bareNumberSeconds(normalized).map(Double.init)
        guard var statedSeconds = totalSeconds, statedSeconds != 0 else {
            return nil
        }

        // A fraction of a second is not a readable seek amount; the amount
        // must stay within ±1 hour.
        guard statedSeconds.truncatingRemainder(dividingBy: 1) == 0 else { return nil }
        let seconds = Int(statedSeconds)
        guard seconds != 0, isValidDelta(seconds) else { return nil }
        // The direction the utterance states decides the sign. With neither
        // a direction word nor a directional verb, a bare amount states no
        // direction ("30 seconds"): forward is a guess, so the seek fails.
        switch extractDirection(lower) {
        case "backward":
            return -seconds
        case "forward":
            return seconds
        default:
            let range = NSRange(lower.startIndex..., in: lower)
            return seekVerbRegex.firstMatch(in: lower, options: [], range: range) != nil ? seconds : nil
        }
    }

    /// The command's duration clause: the comma-separated segments up to and
    /// including the first one that states a duration (or a seek's bare
    /// amount). A later segment is a different statement, not part of the
    /// amount ("rewind two minutes or thirty seconds, the intro is one
    /// minute long" seeks thirty seconds). Clauses before the amount still
    /// count ("when you get a chance, skip thirty seconds"). A "then" that
    /// leads a seek command starts that seek's clause even without a comma
    /// ("sleep in 30 minutes then skip ahead 2 minutes" cuts at "then").
    private static func durationClause(_ utterance: String) -> String {
        var text = utterance
        let range = { NSRange(text.startIndex..., in: text) }
        if let then = thenRegex.firstMatch(in: text, options: [], range: range()),
           let thenRange = Range(then.range, in: text) {
            let before = String(text[..<thenRange.lowerBound])
            let after = String(text[thenRange.upperBound...])
            let beforeHasDuration = !durationPairs(before).isEmpty
            let afterHasSeekVerb = seekVerbRegex.firstMatch(
                in: after, options: [],
                range: NSRange(after.startIndex..., in: after)
            ) != nil
            if beforeHasDuration && afterHasSeekVerb {
                text = before
            }
        }
        let segments = text.components(separatedBy: ",").filter {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        guard segments.count > 1 else { return text }
        var kept: [String] = []
        var rank = ["h": 2, "m": 1, "s": 0]
        var index = 0
        while index < segments.count {
            let segment = segments[index]
            kept.append(segment)
            let pairs = durationPairs(segment)
            let statesAmount = !pairs.isEmpty || statesBareAmount(segment)
            guard statesAmount else { index += 1; continue }
            var lastRank = pairs.last.map { rank[String($0.1.prefix(1))] ?? 0 } ?? 0
            var cursor = index
            while cursor + 1 < segments.count {
                guard let continuation = durationContinuation(segments[cursor + 1]),
                      (rank[String(continuation.unit.prefix(1))] ?? 0) < lastRank
                else { break }
                kept.append(segments[cursor + 1])
                lastRank = rank[String(continuation.unit.prefix(1))] ?? 0
                cursor += 1
            }
            break
        }
        return kept.joined(separator: ",")
    }

    /// A segment that opens with just a duration in a smaller unit continues
    /// the previous amount ("skip one minute, thirty seconds" is 90 — ASR
    /// commas split compounds).
    private static func durationContinuation(_ segment: String) -> (value: NSNumber, unit: String)? {
        let trimmed = segment.trimmingCharacters(in: .whitespaces)
        guard let andRange = trimmed.range(of: #"^and\s+"#, options: .regularExpression) else {
            guard let pair = durationPairs(trimmed).first,
                  let firstMatch = numberRegex.firstMatch(
                    in: trimmed, options: [],
                    range: NSRange(trimmed.startIndex..., in: trimmed)
                  ),
                  let span = Range(firstMatch.range, in: trimmed)
            else { return nil }
            _ = span
            return pair
        }
        let rest = String(trimmed[andRange.upperBound...])
        return durationPairs(rest).first
    }

    /// True when the segment holds a seek verb and states a bare amount:
    /// a seek's bare number is seconds, so it ends the clause.
    private static func statesBareAmount(_ segment: String) -> Bool {
        let range = NSRange(segment.startIndex..., in: segment)
        guard seekVerbRegex.firstMatch(in: segment, options: [], range: range) != nil else {
            return false
        }
        return hasBareAmount(segment)
    }

    /// True when the segment states a number that is an amount, not a count
    /// ("skip ten" yes, "episode five" no).
    private static func hasBareAmount(_ segment: String) -> Bool {
        var found = false
        numberRegex.enumerateMatches(
            in: segment, options: [],
            range: NSRange(segment.startIndex..., in: segment)
        ) { match, _, _ in
            guard let match, !found, let span = Range(match.range, in: segment),
                  !countsANoun(segment, span: span)
            else { return }
            found = true
        }
        return found
    }

    /// The last bare number phrase in the text, as seconds — a number with
    /// no unit is seconds ("skip ten"), never the sink's default interval.
    /// A number that counts a noun ("rewind two chapters") states no
    /// duration: the count is not a seek amount, so the call stays
    /// direction-only.
    private static func bareNumberSeconds(_ text: String) -> Int? {
        let range = NSRange(text.startIndex..., in: text)
        var last: NSNumber?
        numberRegex.enumerateMatches(in: text, options: [], range: range) { match, _, _ in
            guard let match, let numberRange = Range(match.range, in: text) else { return }
            if countsANoun(text, span: numberRange) { return }
            last = parseNumberPhrase(String(text[numberRange]))
        }
        return last?.intValue
    }

    /// Prepare an amount-bearing text for the pair-based extractors: "a
    /// minute" becomes "one minute" (the article is the number one), and a
    /// bare number that an alternative join ties to an earlier stated unit
    /// borrows that unit ("skip ten seconds or twenty" reads "twenty
    /// seconds"), so the pair logic sees every stated span.
    /// A bare number right after a stated unit is the next smaller unit
    /// ("two minutes ten" is two minutes ten seconds, "one hour ten" is one
    /// hour ten minutes). A number that already carries a unit is not bare,
    /// seconds have no smaller unit to lend, and a number that counts
    /// something ("30 minutes 2 episodes") is not bare either. One pass,
    /// like the Python reader's _BARE_TAIL_RE.sub.
    private static func lendBareTailUnits(_ text: String) -> String {
        var replacements: [(NSRange, String)] = []
        let nsText = text as NSString
        numberRegex.enumerateMatches(in: text, options: [], range: NSRange(location: 0, length: nsText.length)) { match, _, _ in
            guard let match else { return }
            let numberRange = match.range
            // The unit directly after the number ("two minutes").
            let unitSearch = NSRange(location: NSMaxRange(numberRange),
                                     length: nsText.length - NSMaxRange(numberRange))
            guard let unitMatch = hedgeUnitRegex.firstMatch(in: text, options: [], range: unitSearch),
                  (unitMatch.range.location - NSMaxRange(numberRange)) <= hedgeWindow,
                  let unitRange = Range(unitMatch.range(at: unitMatch.numberOfRanges - 1), in: text),
                  let unit = String(text[unitRange]).lowercased().first,
                  ["h", "m"].contains(unit)
            else { return }
            // A bare number right after the unit (an optional "and" in
            // between), inside a bounded window.
            let afterStart = NSMaxRange(unitMatch.range)
            let window = NSRange(location: afterStart, length: min(48, nsText.length - afterStart))
            let windowText = nsText.substring(with: window)
            guard let gap = windowText.range(
                of: #"^\s+(?:and\s+)?"#,
                options: .regularExpression
            ) else { return }
            let rest = windowText[gap.upperBound...]
            guard let next = numberRegex.firstMatch(
                in: String(rest), options: [],
                range: NSRange(rest.startIndex..., in: rest)
            ), next.range.location == 0 else { return }
            let numberText = String(rest[Range(next.range, in: rest)!])
            guard parseNumberPhrase(numberText) != nil else { return }
            let restNS = rest as NSString
            let afterNumber = NSRange(location: next.range.location + next.range.length,
                                      length: restNS.length - next.range.location - next.range.length)
            if afterNumber.length > 0 {
                let afterText = restNS.substring(with: afterNumber)
                // Not bare when a unit follows, it counts a noun, or a
                // fraction word rides it.
                if afterText.range(
                    of: #"[\s-]*(?:seconds?|secs?|minutes?|mins?|hours?|hrs?)\b"#,
                    options: .regularExpression
                ) != nil { return }
                if afterText.range(of: #"^[\s-]*(?:episodes?|chapters?|books?|shows?|podcasts?|parts?|tracks?)\b"#, options: .regularExpression) != nil { return }
                if afterText.contains("half") || afterText.contains("quarter") || afterText.contains("third") { return }
            }
            let insertionUTF16 = afterStart
                + windowText.distance(from: windowText.startIndex, to: gap.upperBound)
                + next.range.location + next.range.length
            replacements.append((NSRange(location: insertionUTF16, length: 0), unit == "h" ? " minutes" : " seconds"))
        }
        guard !replacements.isEmpty else { return text }
        var out = text
        for (range, unit) in replacements.reversed() {
            if let idx = Range(range, in: out)?.lowerBound {
                out.insert(contentsOf: unit, at: idx)
            }
        }
        return out
    }

    private static func normalizedAmountText(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        // "half a minute" is a fraction of the unit; fold it before the
        // article rule claims the "a" as the number one.
        let withFractions = replace(fractionArticleRegex, in: text, with: "$1 $3")
        let withArticles = replace(articleUnitRegex, in: withFractions, with: "one$2")
        var out = lendBareTailUnits(withArticles)
        if let folded = foldAndAHalf(out) ?? foldFractionCompound(out) {
            out = folded
        }
        var borrowed: [(NSRange, String)] = []
        let outRange = { NSRange(out.startIndex..., in: out) }
        let matches = numberRegex.matches(in: out, options: [], range: outRange())
        for (position, match) in matches.enumerated() where position > 0 {
            guard let span = Range(match.range, in: out) else { continue }
            if unitAfterNumber(in: out, span: span) != nil { continue }
            // Look back for the previous stated unit and an alternative join.
            let previous = matches[position - 1]
            guard let previousSpan = Range(previous.range, in: out),
                  let unit = unitAfterNumber(in: out, span: previousSpan)
            else { continue }
            let between = String(out[previousSpan.upperBound..<span.lowerBound])
            let betweenRange = NSRange(between.startIndex..., in: between)
            if alternativeJoinRegex.firstMatch(in: between, options: [], range: betweenRange) == nil { continue }
            borrowed.append((match.range, unit))
        }
        for (span, unit) in borrowed.reversed() {
            guard let swiftRange = Range(span, in: out) else { continue }
            out.insert(contentsOf: " " + unit, at: swiftRange.upperBound)
        }
        return out
    }

    /// "go to minute ten thirty" is 10:30 = 630 s; "go to minute 1.5" is
    /// 90 s. The mark reads the minutes (fractional included) plus an
    /// optional trailing seconds word.
    private static func minuteMarkSeconds(_ text: String) -> Int? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = minuteMarkRegex.firstMatch(in: text, options: [], range: range),
              let numberRange = Range(match.range(at: 1), in: text),
              let minutes = parseNumberPhrase(String(text[numberRange]))?.doubleValue
        else { return nil }
        var seconds = Int((minutes * 60).rounded())
        let after = String(text[numberRange.upperBound...])
        if let secMatch = secondsWordRegex.firstMatch(
            in: after, options: [],
            range: NSRange(after.startIndex..., in: after)
        ), let secRange = Range(secMatch.range(at: 1), in: after),
           let sec = parseNumberPhrase(String(after[secRange]))?.doubleValue
        {
            seconds += Int(sec)
        }
        return seconds
    }

    /// "the ten minute thirty mark" / "the ten minutes thirty seconds
    /// mark": the mark phrase leads with the minutes, then seconds (both
    /// required by the regex). One position, 630 s — never the compound
    /// duration 1800.
    private static func leadingMarkSeconds(_ text: String) -> Int? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = leadingMarkRegex.firstMatch(in: text, options: [], range: range),
              let minutesRange = Range(match.range(at: 1), in: text),
              let minutes = parseNumberPhrase(String(text[minutesRange]))?.doubleValue
        else { return nil }
        var seconds = Int((minutes * 60).rounded())
        // The seconds group is required by the regex.
        if let secRange = Range(match.range(at: 2), in: text),
           let sec = parseNumberPhrase(String(text[secRange]))?.doubleValue
        {
            seconds += Int(sec)
        }
        return seconds
    }

    private static func firstMatchNumber(_ regex: NSRegularExpression, in text: String) -> Int? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let numberRange = Range(match.range(at: 1), in: text),
              let value = parseNumberPhrase(String(text[numberRange]))
        else { return nil }
        return Int(value.doubleValue)
    }

    /// Sum of a compound duration, or nil when no number+unit pair appears.
    private static func durationSeconds(_ text: String) -> Int? {
        guard let total = secondsFromPairsAsDouble(durationPairs(text)) else { return nil }
        guard total.truncatingRemainder(dividingBy: 1) == 0 else { return nil }
        return Int(total)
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

    private static func secondsFromPairsAsDouble(_ pairs: [(NSNumber, String)]) -> Double? {
        guard !pairs.isEmpty else { return nil }
        var total = 0.0
        for (value, unit) in pairs {
            total += toSeconds(value.doubleValue, unit: unit)
        }
        return total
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
        // Spoken decimals chain fraction digits: "one point two five" is
        // 1.25, not 1.2 followed by a stray five.
        if parts.count >= 3, parts[1] == "point",
           let whole = onesMap[parts[0]],
           let digits = fractionDigits(from: Array(parts.dropFirst(2)))
        {
            return NSNumber(value: Double(whole) + digits)
        }
        // A bare fraction compound states a precise quantity without a unit
        // ("one and a half pace" is 1.5).
        if parts.count == 4, parts[1] == "and", parts[2] == "a", parts[3] == "half",
           let whole = onesMap[parts[0]] ?? tensMap[parts[0]]
        {
            return NSNumber(value: Double(whole) + 0.5)
        }
        // "oh five"/"zero five" is a two-digit reading with a leading zero
        // ("go to minute one oh five" is 1:05).
        if parts.count == 2, parts[0] == "oh" || parts[0] == "zero",
           let ones = ones1to9[parts[1]]
        {
            return NSNumber(value: ones)
        }
        if parts.count == 2, let tens = tensMap[parts[0]], let ones = ones1to9[parts[1]] {
            return NSNumber(value: tens + ones)
        }
        // Scale words compose left-to-right: "five hundred thousand" is
        // 500000, "two thousand five hundred" is 2500.
        if parts.contains("hundred") || parts.contains("thousand") {
            var total = 0.0
            var rest = parts
            var scale = 1
            var ok = true
            while ok, !rest.isEmpty,
                  rest.contains("thousand") || rest.contains("hundred")
            {
                if let idx = rest.firstIndex(of: "thousand") {
                    let left = rest[..<idx]
                    let multiplier = left.isEmpty
                        ? 1
                        : (left.count == 1 ? onesMap[left[0]] ?? tensMap[left[0]] : nil)
                    guard let multiplier else { ok = false; break }
                    total += Double(multiplier) * 1000 * Double(scale)
                    scale = 1
                    rest = Array(rest[(rest.index(after: idx))...])
                } else if let idx = rest.firstIndex(of: "hundred") {
                    let left = rest[..<idx]
                    let multiplier = left.isEmpty
                        ? 1
                        : (left.count == 1 ? onesMap[left[0]] ?? tensMap[left[0]] : nil)
                    guard let multiplier else { ok = false; break }
                    total += Double(multiplier) * 100 * Double(scale)
                    rest = Array(rest[(rest.index(after: idx))...])
                } else {
                    break
                }
                // A scale word directly after another scale word without a
                // number is out of the tables ("hundred thousand" composed
                // here is fine: multiplier default 1).
            }
            if ok {
                let tailWords = rest.filter { $0 != "and" }
                var tail = 0.0
                if tailWords.count == 1, let v = onesMap[tailWords[0]] ?? tensMap[tailWords[0]] {
                    tail = Double(v)
                } else if tailWords.count == 2, let tens = tensMap[tailWords[0]], let ones = ones1to9[tailWords[1]] {
                    tail = Double(tens + ones)
                } else if !tailWords.isEmpty {
                    return nil
                }
                return NSNumber(value: total + tail)
            }
            return nil
        }
        if parts.count == 1, raw == "half" { return NSNumber(value: 0.5) }
        if parts.count == 1, raw == "quarter" { return NSNumber(value: 0.25) }
        if parts.count == 2, parts[1] == "quarters", let numerator = onesMap[parts[0]], numerator >= 1, numerator <= 3 {
            return NSNumber(value: Double(numerator) * 0.25)
        }
        guard parts.count == 1 else { return nil }
        if let ones = onesMap[parts[0]] { return NSNumber(value: ones) }
        if let tens = tensMap[parts[0]] { return NSNumber(value: tens) }
        return nil
    }

    /// Fraction digits after "point": each following word is one decimal
    /// digit ("two five" is 0.25). Nil when any word is not a digit.
    private static func fractionDigits(from words: [String]) -> Double? {
        guard !words.isEmpty else { return nil }
        var value = 0.0
        for (offset, word) in words.enumerated() {
            guard let digit = onesMap[word] else { return nil }
            value += Double(digit) / pow(10, Double(offset + 1))
        }
        return value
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

    // MARK: String slots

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

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    // MARK: Patterns and word lists

    /// Canonical slot order the quoted spans fill, one per span.
    private static let stringKeys: [String] = [
        "episode", "podcast", "ref", "title", "query", "request", "value",
        "timeframe", "tier", "sort_order", "mode", "slot", "target_tool", "target_action",
        "period",
    ]

    // The per-(tool, action) slot vocabulary ToolCallMapper / ToolSchema
    // dispatch on; extraction fills only these keys from the transcript.
    private static let actionParams: [String: [String: Set<String>]] = [
        "playback": [
            "pause": [],
            "resume": [],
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
        "no_match": [
            "": [],
        ],
    ]

    private static func allowedParams(tool: String, action: String) -> Set<String> {
        actionParams[tool]?[action] ?? []
    }

    /// Slots without which the action cannot dispatch; a missing one is a
    /// slot failure, not an argumentless call. Everything in `actionParams`
    /// is required except these actions' slots (tool_contracts
    /// OPTIONAL_PARAM_ACTIONS) and seek_relative's direction, which the
    /// mapper fills forward when the sink needs one.
    /// Params an action tolerates omitting even when otherwise required.
    private static let optionalParams: [String: Set<String>] = [
        "cloud_route:route": ["request"],
        "stats_query:listening_time": ["period"],
        "stats_query:top_podcasts": ["period"],
        "stats_query:episodes_finished": ["period"],
        "stats_query:new_episodes": ["timeframe"],
    ]

    private static let optionalParamActions: Set<String> = [
        "playback:seek_relative", "sleep:add_time", "chapter:open_link",
        "bookmark:add", "stats_query:listening_time", "stats_query:top_podcasts",
        "stats_query:episodes_finished", "stats_query:new_episodes",
    ]

    private static func isRequired(_ tool: String, _ action: String, key: String) -> Bool {
        guard key != "direction" else { return false }
        if optionalParamActions.contains("\(tool):\(action)") { return false }
        return optionalParams["\(tool):\(action)"]?.contains(key) != true
    }

    // "half an hour", "quarter of a minute": the fraction is the number.
    private static let fractionArticleRegex = try! NSRegularExpression(
        pattern: #"\b(half|(?:one|two|three)\s+quarters?)(?:\s+of)?\s+a(n)?\s+(seconds?|secs?|minutes?|mins?|hours?|hrs?)\b"#,
        options: [.caseInsensitive]
    )
    // "a minute", "an hour": the article is the number one. Group 2 is the unit.
    private static let articleUnitRegex = try! NSRegularExpression(
        pattern: #"\b(a|an)(\s+(?:seconds?|secs?|minutes?|mins?|hours?|hrs?))\b"#,
        options: [.caseInsensitive]
    )
    // "… and a half": half of the last stated unit.
    private static let andAHalfRegex = try! NSRegularExpression(
        pattern: #"\band\s+a\s+half\b"#, options: [.caseInsensitive]
    )
    // "… and three quarters"/"… and two thirds": a fraction compound of the
    // stated unit, read whole ("a minute and three quarters" is 105 s).
    private static func foldFractionCompound(_ text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = fractionCompoundRegex.firstMatch(in: text, options: [], range: range),
              let matchRange = Range(match.range, in: text)
        else { return nil }
        let prefix = String(text[..<matchRange.lowerBound])
        let suffix = String(text[matchRange.upperBound...])
        guard let number = numberRegex.matches(in: prefix, options: [], range: NSRange(prefix.startIndex..., in: prefix)).last,
              let numberRange = Range(number.range, in: prefix),
              let value = parseNumberPhrase(String(prefix[numberRange]))?.doubleValue
        else { return nil }
        guard let numeratorRange = Range(match.range(at: 1), in: text),
              let numerator = onesMap[String(text[numeratorRange])],
              let denominatorRange = Range(match.range(at: 2), in: text)
        else { return nil }
        let denominatorWord = String(text[denominatorRange])
        let fraction: Double
        if denominatorWord.hasPrefix("quarter") { fraction = Double(numerator) * 0.25 }
        else if denominatorWord.hasPrefix("third") { fraction = Double(numerator) / 3.0 }
        else { return nil }
        // The unit rides the number.
        let unitWord = String(prefix[numberRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !unitWord.isEmpty else { return nil }
        return String(prefix[..<numberRange.lowerBound])
            + "\(value + fraction) " + unitWord + suffix
    }
    private static let fractionCompoundRegex = try! NSRegularExpression(
        pattern: #"\band\s+(one|two|three)\s+(quarters?|thirds?)\b"#,
        options: [.caseInsensitive]
    )
    // Alternatives ("or") and corrections ("no"): the last amount wins.
    private static let alternativeJoinRegex = try! NSRegularExpression(
        pattern: #"\b(or|no|actually|rather|instead|sorry)\b"#, options: [.caseInsensitive]
    )
    // A hedge between the number and its unit still binds the pair; the
    // window bounds the gap so an unrelated later number does not bind.
    private static let hedgeUnitRegex = try! NSRegularExpression(
        pattern: #"\s*(?:(?:or\s+(?:so|about|thereabouts)|about|roughly|approximately|around|some)\s*)?(seconds?|secs?|minutes?|mins?|hours?|hrs?|percent|%|x|times)\b"#,
        options: [.caseInsensitive]
    )
    private static let hedgeWindow = 11

    /// The range in the normalized text from just after the first duration
    /// pair's number to the last pair's number — where an "or"/"no" decides
    /// between a compound duration and alternatives.
    private static func alternativeSpanRange(pairs: [(NSNumber, String)], in text: String) -> NSRange? {
        guard pairs.count >= 2 else { return nil }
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

    // Shared seek direction vocabulary, mirroring the Python reader's
    // _SEEK_BACKWARD/_SEEK_FORWARD. "rewind\w*" catches "rewinding";
    // "revers\w*" catches "reverse"/"reversing"; "ago" and removal wording
    // ("take fifteen seconds off the current spot") read backward.
    private static let seekBackwardPattern =
        #"back(?:ward|wards)?|rewind\w*|revers\w*|retreat|behind|ago|off\s+the\s+(?:current\s+)?(?:spot|position|place|moment)"#
    private static let seekForwardPattern =
        #"forward|forwards|ahead|advance|fast[\s-]*forward"#
    // Negated direction words ("not forward", "never (to) back", any
    // whitespace between) state nothing: they are masked out of the text so
    // no later step reads them as a stated direction or a directional verb.
    // The mask runs on the FULL utterance before any clause cut: ASR often
    // emits a comma before "not", and the cut would otherwise hide it
    // (", not forward" would otherwise read +30 through the skip verb).
    private static let negatedDirectionRegex = try! NSRegularExpression(
        pattern: "\\b(?:not|never)\\s+(?:to\\s+)?(?:" + seekForwardPattern + "|" + seekBackwardPattern + ")\\b",
        options: [.caseInsensitive])

    private static func maskNegatedDirections(_ utterance: String) -> String {
        let range = NSRange(utterance.startIndex..., in: utterance)
        return negatedDirectionRegex.stringByReplacingMatches(
            in: utterance, options: [], range: range, withTemplate: " ")
    }

    /// True when every direction word in the utterance is negated ("skip 30
    /// seconds not back"): such a sentence states no usable direction, so the
    /// seek fails instead of guessing.
    private static func negatedOnlyDirection(_ utterance: String) -> Bool {
        let range = NSRange(utterance.startIndex..., in: utterance)
        guard negatedDirectionRegex.firstMatch(in: utterance, options: [], range: range) != nil else {
            return false
        }
        let masked = maskNegatedDirections(utterance)
        return backRegex.firstMatch(in: masked, options: [], range: NSRange(masked.startIndex..., in: masked)) == nil
            && aheadRegex.firstMatch(in: masked, options: [], range: NSRange(masked.startIndex..., in: masked)) == nil
    }

    // Include backward/backwards — `\bback\b` does not match inside those words.
    private static let backRegex = try! NSRegularExpression(
        pattern: "\\b(?:" + seekBackwardPattern + ")\\b", options: [.caseInsensitive])
    // Forward direction cues — ahead, forward, skip ahead, next.
    private static let aheadRegex = try! NSRegularExpression(
        pattern: "\\b(?:ahead|forward|skip\\s*ahead|next|advance)\\b", options: [.caseInsensitive])
    // Directional verbs: a bare amount ("30 seconds") next to one of these
    // reads forward; without any direction cue it refuses. Negated direction
    // words are masked out of the text before this runs, so "not forward"
    // neither names a direction nor counts as a directional verb.
    private static let seekVerbRegex = try! NSRegularExpression(
        pattern: "\\b(?:skip|jump|" + seekBackwardPattern + "|" + seekForwardPattern + ")\\b",
        options: [.caseInsensitive])
    // A correction that names the other direction wins ("back—sorry, forward
    // twenty seconds"; the negated form is already blanked by the masking):
    // the later stated direction is the user's. Runs on the masked text, so
    // no negator guard is needed here.
    private static let seekCorrectionRegex = try! NSRegularExpression(
        pattern: "\\b(?:(?:sorry|no|actually|never\\s+mind)\\b\\s+(?:to\\s+)?(?:" + seekBackwardPattern + ")\\b[^.!?]{0,40}?\\b(?:" + seekForwardPattern + ")\\b"
            + "|(?:" + seekBackwardPattern + ")\\b[^.!?]{0,40}?\\b(?:sorry|no|actually|never\\s+mind)\\b[^.!?]{0,40}?\\b(?:" + seekForwardPattern + ")\\b)",
        options: [.caseInsensitive])
    private static let upRegex = try! NSRegularExpression(pattern: #"\b(up|increase|louder|raise|higher|faster|speed\s*it\s*up|speed\s*up)\b"#)
    private static let downRegex = try! NSRegularExpression(pattern: #"\b(down|decrease|lower|quieter|reduce|slower|slow\s*(it\s*)?down)\b"#)
    private static let numberRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z])((?:\d+|(?:one|two|three|four|five|six|seven|eight|nine)|(?:twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety))\s+and\s+a\s+half|(?:\d+(?:\.\d+)?|(?:twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)(?:[-\s](?:one|two|three|four|five|six|seven|eight|nine))?)|\w+(?:\s+\w+){0,3}\s+point\s+\w+(?:\s+\w+){0,2}|(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|zero|oh|hundred)(?:\s+(?:hundred|thousand))?(?:\s+(?:hundred|thousand))?(?!\s+quarters)|half|quarter|(?:one|two|three)\s+quarters)(?![A-Za-z])"#,
        options: [.caseInsensitive]
    )
    private static let doubleQuoteRegex = try! NSRegularExpression(pattern: #""([^"]{1,80})""#)

    // MARK: Stats periods and timeframes

    /// The stats `period` labels the Python reference reads from the
    /// utterance, in order: the first matching phrase decides. "this week"
    /// never becomes a bare "week"; "total" only at the end of the sentence.
    private static let periodPatterns: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            (#"\bthis (?:current\s+)?week\b"#, "this week"),
            (#"\bthis (?:current\s+)?month\b"#, "this month"),
            (#"\btoday\b"#, "today"),
            (#"\ball time\b"#, "all time"),
            (#"\boverall\b"#, "all time"),
            (#"\bever\b"#, "all time"),
            (#"\bin total\b"#, "all time"),
            (#"\bacross all\b"#, "all time"),
            (#"\btotal[.?!]?$"#, "all time"),
        ]
        return specs.map { (try! NSRegularExpression(pattern: $0.0, options: [.caseInsensitive]), $0.1) }
    }()

    private static func matchedPeriod(_ utterance: String) -> String? {
        let range = NSRange(utterance.startIndex..., in: utterance)
        for (pattern, label) in periodPatterns
        where pattern.firstMatch(in: utterance, options: [], range: range) != nil {
            return label
        }
        return nil
    }

    /// `new_episodes`' timeframe: a stated phrase ("this week", "today") or a
    /// bare "new episode(s)" read as "recently".
    private static let timeframePatterns: [NSRegularExpression] = [
        #"\b(since midnight)\b"#,
        #"\b(since I last [^?.!]+)"#,
        #"\b(last few days)\b"#,
        #"\b(this week)\b"#,
        #"\b(this month)\b"#,
        #"\b(today)\b"#,
        #"\b(recently)\b"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static let newEpisodesRegex = try! NSRegularExpression(
        pattern: #"\bnew episodes?\b"#, options: [.caseInsensitive]
    )

    private static func extractedTimeframe(_ utterance: String) -> String? {
        let range = NSRange(utterance.startIndex..., in: utterance)
        for pattern in timeframePatterns {
            if let match = pattern.firstMatch(in: utterance, options: [], range: range),
               match.numberOfRanges > 1,
               let span = Range(match.range(at: 1), in: utterance) {
                return String(utterance[span]).trimmingCharacters(in: .whitespaces)
            }
        }
        if newEpisodesRegex.firstMatch(in: utterance, options: [], range: range) != nil {
            return "recently"
        }
        return nil
    }
}
