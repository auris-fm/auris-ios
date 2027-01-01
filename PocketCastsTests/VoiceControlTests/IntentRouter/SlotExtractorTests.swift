import XCTest
@testable import podcasts

final class SlotExtractorTests: XCTestCase {
    /// The extract entry point: slots come from the transcript alone, given
    /// the classified (tool, action). Nil is a slot failure — the caller
    /// defers to the cloud, never no_match.
    private func extract(_ tool: String, _ action: String, _ transcript: String) -> ToolCall? {
        SlotExtractor.extract(tool: tool, action: action, transcript: transcript)
    }

    // MARK: Absolute slots

    func test_extract_seekTo_absolutePosition() {
        XCTAssertEqual(extract("playback", "seek_to", "go to minute ten")?.arguments["position_seconds"] as? Int, 600)
        XCTAssertEqual(extract("playback", "seek_to", "jump to twenty minutes")?.arguments["position_seconds"] as? Int, 1200)
        XCTAssertEqual(extract("playback", "seek_to", "restart")?.arguments["position_seconds"] as? Int, 0)
        XCTAssertEqual(extract("playback", "seek_to", "ten minutes before the end")?.arguments["position_seconds"] as? Int, -600)
        XCTAssertNil(extract("playback", "seek_to", "skip ahead"), "no position stated")
    }

    func test_extract_setVolume_absolute() {
        XCTAssertEqual(extract("volume", "set_volume", "set the volume to 40")?.arguments["volume"] as? Int, 40)
        XCTAssertEqual(extract("volume", "set_volume", "set volume to forty percent")?.arguments["volume"] as? Int, 40,
                       "a percent is the volume's own unit")
        XCTAssertEqual(extract("volume", "set_volume", "set the volume to one hundred")?.arguments["volume"] as? Int, 100)
        XCTAssertNil(extract("volume", "set_volume", "set the volume to 140"), "out of bound is a slot failure")
    }

    func test_extract_setSpeed_absolute() {
        XCTAssertEqual(extract("effects", "set_speed", "set speed to 1.5")?.arguments["speed"] as? Double, 1.5)
        XCTAssertEqual(extract("effects", "set_speed", "two times speed")?.arguments["speed"] as? Double, 2.0)
        XCTAssertEqual(extract("effects", "set_speed", "set speed to two times")?.arguments["speed"] as? Double, 2.0)
        XCTAssertEqual(extract("effects", "set_speed", "maximum speed")?.arguments["speed"] as? Double, 5.0)
        XCTAssertEqual(extract("effects", "set_speed", "normal speed")?.arguments["speed"] as? Double, 1.0)
    }

    func test_extract_sleepSet_minutes() {
        XCTAssertEqual(extract("sleep", "set", "sleep in thirty minutes")?.arguments["minutes"] as? Int, 30)
        XCTAssertEqual(extract("sleep", "set", "stop playing in an hour")?.arguments["minutes"] as? Int, 60)
        XCTAssertEqual(extract("sleep", "set", "set a sleep timer for ten minutes")?.arguments["minutes"] as? Int, 10)
    }

    func test_extract_chapterByIndex() {
        XCTAssertEqual(extract("chapter", "by_index", "chapter three")?.arguments["index"] as? Int, 3)
        XCTAssertEqual(extract("chapter", "by_index", "go to the third chapter")?.arguments["index"] as? Int, 3)
        XCTAssertEqual(extract("chapter", "by_index", "chapter 7")?.arguments["index"] as? Int, 7)
        XCTAssertNil(extract("chapter", "by_index", "chapter 3.5"), "a non-integer chapter is a slot failure")
    }

    // MARK: Conditions

    func test_extract_conditionMarkers_defer() {
        let deferred: [(String, String, String)] = [
            ("playback", "seek_relative", "when this ends rewind ten seconds"),
            ("playback", "seek_relative", "rewind ten seconds when the ad starts"),
            ("playback", "seek_relative", "in five minutes skip thirty seconds"),
            ("playback", "seek_relative", "once the intro is over skip thirty seconds"),
            ("playback", "seek_relative", "after this chapter skip ahead a minute"),
            ("playback", "seek_relative", "as soon as it starts skip ten seconds"),
            ("playback", "seek_relative", "until the song ends skip thirty seconds"),
            ("playback", "seek_relative", "if the ads are over skip thirty seconds"),
            ("playback", "pause", "pause in five minutes"),
            ("playback", "seek_relative", "when this ends, rewind"),
        ]
        for (tool, action, text) in deferred {
            XCTAssertNil(extract(tool, action, text), "expected deferral: \(text)")
        }
    }

    func test_extract_conditionExceptions_execute() {
        XCTAssertEqual(extract("playback", "seek_relative", "skip, if you can, thirty seconds")?.arguments["delta_seconds"] as? Int, 30)
        XCTAssertEqual(extract("playback", "seek_relative", "when you get a chance, skip thirty seconds")?.arguments["delta_seconds"] as? Int, 30)
        XCTAssertEqual(extract("playback", "seek_relative", "if possible skip thirty seconds")?.arguments["delta_seconds"] as? Int, 30)
        XCTAssertEqual(extract("playback", "seek_relative", "if you don't mind, rewind ten seconds")?.arguments["delta_seconds"] as? Int, -10)
        XCTAssertEqual(extract("playback", "seek_relative", "if that's okay, skip thirty seconds")?.arguments["delta_seconds"] as? Int, 30)
        XCTAssertFalse(SlotExtractor.isDeferredCondition(transcript: "go back to when they said hello", tool: "playback", action: "seek_to"),
                       "a seek target naming a when is routing, not a condition")
        XCTAssertFalse(SlotExtractor.isDeferredCondition(transcript: "jump to the part after the intro", tool: "playback", action: "seek_to"))
        XCTAssertEqual(extract("sleep", "set", "stop playing in thirty minutes")?.arguments["minutes"] as? Int, 30,
                       "the sleep delay is the slot, not a condition")
    }

    // MARK: Corrections / alternatives

    func test_extract_correctionMarkers_takeTheLastSpan() {
        XCTAssertEqual(extract("playback", "seek_relative", "skip ten, no, twenty seconds")?.arguments["delta_seconds"] as? Int, 20)
        XCTAssertEqual(extract("playback", "seek_relative", "skip ten seconds, actually twenty")?.arguments["delta_seconds"] as? Int, 20)
        XCTAssertEqual(extract("playback", "seek_relative", "skip ten rather than five seconds")?.arguments["delta_seconds"] as? Int, 10,
                       "rather-than names the rejected value, not the replacement")
        XCTAssertEqual(extract("effects", "set_speed", "set speed to 1.25, no, 1.5")?.arguments["speed"] as? Double, 1.5)
        XCTAssertEqual(extract("effects", "set_speed", "set speed to 1.5 or 2")?.arguments["speed"] as? Double, 2.0)
        XCTAssertEqual(extract("volume", "set_volume", "set the volume to 30, sorry, 50")?.arguments["volume"] as? Int, 50)
        XCTAssertEqual(extract("playback", "seek_relative", "listen, go back ten, no, twenty seconds")?.arguments["delta_seconds"] as? Int, -20)
        XCTAssertEqual(extract("playback", "seek_relative", "skip ten seconds or twenty")?.arguments["delta_seconds"] as? Int, 20,
                       "the last span borrows the earlier span's unit")
        XCTAssertEqual(extract("playback", "seek_relative", "skip thirty seconds or a minute")?.arguments["delta_seconds"] as? Int, 60)
        XCTAssertEqual(extract("playback", "seek_relative", "skip a minute or thirty seconds")?.arguments["delta_seconds"] as? Int, 30)
        XCTAssertEqual(extract("effects", "adjust_speed", "speed up by 0.25 or 0.5")?.arguments["delta"] as? Double, 0.5)
        XCTAssertEqual(extract("volume", "adjust_volume", "volume up five, no, ten")?.arguments["delta"] as? Double, 10)
        XCTAssertEqual(extract("playback", "seek_relative", "go back one minute thirty seconds or two minutes")?.arguments["delta_seconds"] as? Int, -120)
        XCTAssertEqual(extract("chapter", "by_index", "chapter five, no wait, three")?.arguments["index"] as? Int, 3)
        // A correction cancels the WHOLE amount span before it, not just its
        // first number: "a minute and a half" is one amount, and "no, thirty
        // seconds" replaces all of it.
        XCTAssertEqual(extract("playback", "seek_relative", "skip a minute and a half, no, thirty seconds")?.arguments["delta_seconds"] as? Int, 30)
        XCTAssertEqual(extract("playback", "seek_relative", "go back a minute and a half, sorry, two minutes")?.arguments["delta_seconds"] as? Int, -120)
        XCTAssertEqual(extract("volume", "set_volume", "set the volume to 60, I mean, 40")?.arguments["volume"] as? Int, 40)
        XCTAssertEqual(extract("volume", "set_volume", "volume 20, make that 70")?.arguments["volume"] as? Int, 70)
    }

    // MARK: Shared slot rules

    func test_extract_conditionsOnlyApplyToExecutingActions() {
        // Questions and cloud requests are not deferred by a condition word.
        XCTAssertNotNil(extract("chapter", "query_next", "what comes after this chapter"))
        XCTAssertNotNil(extract("queue", "query_next", "what's playing after this"))
        XCTAssertNotNil(extract("playback_query", "time_remaining", "how long until this ends"))
        XCTAssertNotNil(extract("stats_query", "listening_time", "how much did I listen when I was traveling"))
        XCTAssertNotNil(extract("cloud_route", "route", "if the host is wrong, what's the real answer"))
        XCTAssertNotNil(extract("playback_query", "publish_date", "when was this recorded"))
        // Executing actions still defer.
        XCTAssertNil(extract("playback", "seek_relative", "in five minutes skip thirty seconds"))
    }

    func test_extract_fractionDurations() {
        XCTAssertEqual(extract("sleep", "set", "sleep timer for half an hour")?.arguments["minutes"] as? Int, 30)
        XCTAssertEqual(extract("sleep", "set", "sleep in an hour and a half")?.arguments["minutes"] as? Int, 90)
        XCTAssertEqual(extract("playback", "seek_relative", "rewind half a minute")?.arguments["delta_seconds"] as? Int, -30)
        XCTAssertEqual(extract("playback", "seek_relative", "go forward two minutes and a half")?.arguments["delta_seconds"] as? Int, 150)
        // A fraction of a second, or a non-whole minute, is not readable.
        XCTAssertNil(extract("playback", "seek_relative", "rewind fifteen and a half seconds"))
        XCTAssertNil(extract("playback", "seek_relative", "go back half a second"))
        XCTAssertNil(extract("sleep", "set", "sleep timer 90 seconds"), "a non-whole number of minutes fails, not truncates")
        XCTAssertNil(extract("sleep", "set", "set a sleep timer for 25 hours"), "out of the sleep bound")
    }

    func test_extract_volumePercentIsItsOwnUnit() {
        XCTAssertEqual(extract("volume", "set_volume", "volume 40 percent")?.arguments["volume"] as? Int, 40)
        XCTAssertEqual(extract("volume", "set_volume", "set the volume to 40%")?.arguments["volume"] as? Int, 40)
        XCTAssertNil(extract("volume", "set_volume", "set the volume to one point five"), "a non-integer level is unreadable")
    }

    func test_extract_requiredStringSlots() {
        XCTAssertNil(extract("queue", "add_top", "play the daily next"), "no episode named")
        XCTAssertNotNil(extract("queue", "add_top", "queue up 'The Daily'"))
        XCTAssertNil(extract("bookmark", "rename", "rename it"), "rename needs ref and title")
    }

    func test_extract_mapperFailure_keepsRouterDiagnostic() {
        // queue:sort with an unknown sort_order value passes extraction but
        // the mapper rejects it — the router reports the mapper stage.
        let call = extract("queue", "sort", "sort the queue \"zebra\"")
        XCTAssertEqual(call?.arguments["sort_order"] as? String, "zebra")
    }

    func test_extract_adjust_ignoresCountingNumbers() {
        XCTAssertEqual(extract("volume", "adjust_volume", "turn it up, this is episode 5")?.arguments["delta"] as? Double, 2.0,
                       "a number that counts a noun is not an adjustment amount")
    }

    // MARK: Quoted strings fill one slot per span

    func test_extract_quotedStrings_fillInOrder() {
        let call = extract("bookmark", "rename", "rename \"Intro\" to \"Key point\"")
        XCTAssertEqual(call?.arguments["ref"] as? String, "Intro")
        XCTAssertEqual(call?.arguments["title"] as? String, "Key point")
        let one = extract("bookmark", "add", "bookmark this as \"Key Insight\"")
        XCTAssertEqual(one?.arguments["title"] as? String, "Key Insight")
        XCTAssertNil(one?.arguments["ref"])
    }

    func test_extract_relativeSeek_spokenAmountAndDirection() {
        let call = extract("playback", "seek_relative", "go back thirty seconds")
        XCTAssertEqual(call?.name, "playback")
        XCTAssertEqual(call?.arguments["delta_seconds"] as? Int, -30)
        let forward = extract("playback", "seek_relative", "skip twenty seconds")
        XCTAssertEqual(forward?.arguments["delta_seconds"] as? Int, 20)
    }

    func test_extract_relativeSeek_negatedDirectionWordStatesNothing() {
        // "not forward" states nothing, so the utterance falls through to "back" (core bot
        // round 2: a direction word directly after a negator is dropped before matching).
        let negatedForward = extract("playback", "seek_relative", "go back thirty seconds not forward")
        XCTAssertEqual(negatedForward?.arguments["delta_seconds"] as? Int, -30)
        let negatedBack = extract("playback", "seek_relative", "go forward thirty seconds not back")
        XCTAssertEqual(negatedBack?.arguments["delta_seconds"] as? Int, 30)
        // A sentence whose only direction words are negated states no usable direction, so the
        // seek fails (core 0905574d1, guru's rule) — even with a skip verb present, and even
        // when a comma puts the negation outside the clause cut (core f558c13e7: the mask runs
        // on the full utterance before the cut).
        let negatedOnly = extract("playback", "seek_relative", "not forward thirty seconds")
        XCTAssertNil(negatedOnly)
        let negatedWithVerb = extract("playback", "seek_relative", "skip thirty seconds not forward")
        XCTAssertNil(negatedWithVerb)
        let negatedWithComma = extract("playback", "seek_relative", "jump thirty seconds, not forward")
        XCTAssertNil(negatedWithComma)
        // But an un-negated direction word keeps the sentence usable, and wins when it comes last.
        let negatedThenLive = extract("playback", "seek_relative", "skip thirty seconds not forward; forward please")
        XCTAssertEqual(negatedThenLive?.arguments["delta_seconds"] as? Int, 30)
        let correction = extract("playback", "seek_relative", "not back; forward twenty seconds")
        XCTAssertEqual(correction?.arguments["delta_seconds"] as? Int, 20)
        let guardPair = extract("playback", "seek_relative", "skip forward 30 seconds, not 40")
        XCTAssertEqual(guardPair?.arguments["delta_seconds"] as? Int, 30)
        // Hyphen/space combos of "fast forward": a direction word, negatable.
        let hyphen = extract("playback", "seek_relative", "fast-forward 30 seconds")
        XCTAssertEqual(hyphen?.arguments["delta_seconds"] as? Int, 30)
        // A direction-only seek whose only direction word is negated fails instead of returning an
        // empty call (core 50ac8d10d); plain "skip" alone still yields the empty call.
        XCTAssertNil(extract("playback", "seek_relative", "not fast forward"))
        XCTAssertNil(extract("playback", "seek_relative", "not back"))
        let skipAlone = extract("playback", "seek_relative", "skip")
        XCTAssertEqual(skipAlone?.name, "playback")
        XCTAssertNotNil(skipAlone, "a bare skip still yields a call (not the negated-only failure)")
        // The minutes slot is the sleep timer, not a seek: a negated direction word does not fail it.
        let sleepTimer = extract("sleep", "add_time", "sleep timer 10 minutes, not behind")
        XCTAssertEqual((sleepTimer?.arguments["minutes"] as? NSNumber)?.intValue, 10)
        // Gold: the negated fast forward after a stated back amount still reads −30.
        let backNotFastForward = extract("playback", "seek_relative", "go back thirty seconds, not fast forward")
        XCTAssertEqual(backNotFastForward?.arguments["delta_seconds"] as? Int, -30)
    }

    func test_extract_scaleWordAmountsReadTheMagnitude() {
        // A stated scale word must be part of what was read; the magnitude counts
        // ("skip back six hundred seconds" is −600), and the minutes slot is checked too.
        let back = extract("playback", "seek_relative", "skip back six hundred seconds")
        XCTAssertEqual(back?.arguments["delta_seconds"] as? Int, -600)
        let rewind = extract("playback", "seek_relative", "rewind six hundred seconds")
        XCTAssertEqual(rewind?.arguments["delta_seconds"] as? Int, -600)
        let sleepTimer = extract("sleep", "add_time", "set a sleep timer for two hundred minutes")
        XCTAssertEqual((sleepTimer?.arguments["minutes"] as? NSNumber)?.intValue, 200)
        XCTAssertNil(extract("playback", "seek_relative", "five hundred thousand seconds"),
                     "a scale word after a scale word still fails")
    }

    func test_extract_relativeSeek_compoundDurationIsOneAmount() {
        let compound = extract("playback", "seek_relative", "skip a minute and a half")
        XCTAssertEqual(compound?.arguments["delta_seconds"] as? Int, 90)
        let descending = extract("playback", "seek_relative", "go back one minute thirty seconds")
        XCTAssertEqual(descending?.arguments["delta_seconds"] as? Int, -90)
    }

    func test_extract_relativeSeek_hedgeIsTheAmount() {
        let hedged = extract("playback", "seek_relative", "skip ten or so seconds")
        XCTAssertEqual(hedged?.arguments["delta_seconds"] as? Int, 10,
                       "a hedge between the number and the unit reads as N — never a direction-only seek")
        let about = extract("playback", "seek_relative", "go back about ten seconds")
        XCTAssertEqual(about?.arguments["delta_seconds"] as? Int, -10)
    }

    func test_extract_relativeSeek_alternativesAndCorrectionsTakeTheLastAmount() {
        let alternative = extract("playback", "seek_relative", "skip ten or twenty seconds")
        XCTAssertEqual(alternative?.arguments["delta_seconds"] as? Int, 20)
        let repeatedUnit = extract("playback", "seek_relative", "skip ten seconds or twenty seconds")
        XCTAssertEqual(repeatedUnit?.arguments["delta_seconds"] as? Int, 20,
                       "\"or\" with a repeated unit is alternatives, not the compound sum")
        let correction = extract("playback", "seek_relative", "skip ten, no, twenty seconds")
        XCTAssertEqual(correction?.arguments["delta_seconds"] as? Int, 20)
    }

    /// The alternative winner is the winner's whole phrase, not its last
    /// pair: a compound duration after the join sums — "skip two minutes or
    /// one minute thirty seconds" is 90 (the last alternative), not 30 (the
    /// winner's trailing seconds word). "and" inside the winner keeps it a
    /// compound, not a correction marker.
    func test_extract_relativeSeek_alternativeWinnerKeepsItsCompoundTail() {
        let compound = extract("playback", "seek_relative", "skip two minutes or one minute thirty seconds")
        XCTAssertEqual(compound?.arguments["delta_seconds"] as? Int, 90)
        let compoundAnd = extract("playback", "seek_relative", "skip two minutes or one minute and thirty seconds")
        XCTAssertEqual(compoundAnd?.arguments["delta_seconds"] as? Int, 90)
        let reversed = extract("playback", "seek_relative", "rewind one minute thirty seconds or two minutes")
        XCTAssertEqual(reversed?.arguments["delta_seconds"] as? Int, -120)
        // Contrast phrases name rejected values: stripped before the pair
        // logic, so the kept compound is the only amount left.
        let contrast = extract("playback", "seek_relative", "skip one minute thirty seconds rather than two minutes")
        XCTAssertEqual(contrast?.arguments["delta_seconds"] as? Int, 90)
        let contrastInstead = extract("playback", "seek_relative", "skip one minute thirty seconds instead of two minutes")
        XCTAssertEqual(contrastInstead?.arguments["delta_seconds"] as? Int, 90)
        // Corrections cut the whole abandoned amount, so the correction's
        // compound is the winner.
        let correctionCompound = extract("playback", "seek_relative", "skip two minutes, no, one minute thirty seconds")
        XCTAssertEqual(correctionCompound?.arguments["delta_seconds"] as? Int, 90)
        let correctionCompoundAnd = extract("playback", "seek_relative", "skip two minutes, actually one minute and thirty seconds")
        XCTAssertEqual(correctionCompoundAnd?.arguments["delta_seconds"] as? Int, 90)
        // A trailing marker after the winner does not steal it: the winner is
        // the phrase after the last join that states an amount.
        let trailingSorry = extract("playback", "seek_relative", "skip two minutes or one minute thirty seconds, sorry")
        XCTAssertEqual(trailingSorry?.arguments["delta_seconds"] as? Int, 90)
        let trailingInstead = extract("playback", "seek_relative", "skip two minutes or one minute thirty seconds, instead")
        XCTAssertEqual(trailingInstead?.arguments["delta_seconds"] as? Int, 90)
        let trailingOrSo = extract("playback", "seek_relative", "skip two minutes or one minute thirty seconds, or so")
        XCTAssertEqual(trailingOrSo?.arguments["delta_seconds"] as? Int, 90)
        let trailingActually = extract("playback", "seek_relative", "skip two minutes or one minute thirty seconds, actually")
        XCTAssertEqual(trailingActually?.arguments["delta_seconds"] as? Int, 90)
    }

    func test_extract_conditionOnWhenToActIsASlotFailure() {
        XCTAssertNil(extract("playback", "seek_relative", "when this ends, rewind ten seconds"),
                     "executing now ignores the condition — defer")
        XCTAssertNil(extract("playback", "seek_relative", "when this ends, rewind"),
                     "a condition with no amount is a slot failure too")
    }

    func test_extract_sleepEndOfEpisodeIsNotACondition() {
        let call = extract("sleep", "end_of_episode", "when this ends, set a sleep timer")
        XCTAssertEqual(call?.name, "sleep",
                       "the sleep timer's end-of-episode setting is its own action, not a condition")
    }

    func test_extract_relativeSeek_bareNumberIsSeconds() {
        let call = extract("playback", "seek_relative", "skip ten")
        XCTAssertEqual(call?.arguments["delta_seconds"] as? Int, 10,
                       "a number with no unit is seconds — not the default interval")
        let back = extract("playback", "seek_relative", "go back fifteen")
        XCTAssertEqual(back?.arguments["delta_seconds"] as? Int, -15)
        let correction = extract("playback", "seek_relative", "skip ten, no, twenty")
        XCTAssertEqual(correction?.arguments["delta_seconds"] as? Int, 20)
    }

    /// A seek by count ("rewind two chapters") states a direction and no
    /// duration: the count is not a number of seconds, so the call is
    /// direction-only and the sink picks its own chapter step.
    func test_extract_relativeSeek_countingNounIsNotSeconds() {
        let back = extract("playback", "seek_relative", "rewind two chapters")
        XCTAssertEqual(back?.arguments["direction"] as? String, "backward")
        XCTAssertNil(back?.arguments["delta_seconds"], "two chapters is a count, not two seconds")
        let forward = extract("playback", "seek_relative", "skip ahead two episodes")
        XCTAssertEqual(forward?.arguments["direction"] as? String, "forward")
        XCTAssertNil(forward?.arguments["delta_seconds"], "two episodes is a count, not two seconds")
    }

    func test_extract_adjustVolume_directionOnlyGivesTheSignedDefault() {
        let up = extract("volume", "adjust_volume", "turn it up")
        XCTAssertEqual(up?.arguments["delta"] as? Double, 2)
        let down = extract("volume", "adjust_volume", "lower the volume")
        XCTAssertEqual(down?.arguments["delta"] as? Double, -2)
    }

    func test_extract_adjustVolume_statedAmountAndDirection() {
        let call = extract("volume", "adjust_volume", "turn it up by ten")
        XCTAssertEqual(call?.arguments["delta"] as? Double, 10)
    }

    func test_extract_adjustVolume_noDirectionIsASlotFailure() {
        XCTAssertNil(extract("volume", "adjust_volume", "volume ten"),
                     "a stated amount with no stated direction is a slot failure, never a guessed sign")
    }

    func test_extract_adjustVolume_outOfBoundAmountIsASlotFailure() {
        XCTAssertNil(extract("volume", "adjust_volume", "raise the volume by 200"),
                     "a stated amount outside the bound is a slot failure, never clamped")
        XCTAssertNil(extract("effects", "adjust_speed", "speed it up by 5"),
                     "speed bound is ±4.5; +5 defers")
    }

    func test_extract_adjustSpeed_directionOnlyGivesTheSignedDefault() {
        let up = extract("effects", "adjust_speed", "speed it up")
        XCTAssertEqual(up?.arguments["delta"] as? Double, 0.25)
        let down = extract("effects", "adjust_speed", "slow it down")
        XCTAssertEqual(down?.arguments["delta"] as? Double, -0.25)
    }

    func test_extract_relativeSeek_outOfContractAmountIsASlotFailure() {
        XCTAssertNil(extract("playback", "seek_relative", "skip two hours"),
                     "two hours against the one-hour bound defers, never clamps")
        XCTAssertNil(extract("playback", "seek_relative", "go back half a second"),
                     "a fraction of a second is not a readable seek amount")
        XCTAssertNil(extract("playback", "seek_relative", "rewind fifteen and a half seconds"),
                     "a non-whole stated amount defers, never truncates")
        XCTAssertNotNil(extract("playback", "seek_relative", "rewind"),
                        "nothing stated keeps the direction-only fallback")
    }

    func test_extract_bookmarkAdd_quotedTitleFromTranscript() {
        let call = extract("bookmark", "add", "bookmark this as \"Key Insight\"")
        XCTAssertEqual(call?.arguments["title"] as? String, "Key Insight")
    }

    // MARK: Shared-rule amendments

    func test_extract_onceMoreIsNotACondition() {
        XCTAssertFalse(SlotExtractor.isDeferredCondition(transcript: "skip ahead once more", tool: "playback", action: "seek_relative"),
                       "\"once more\" repeats the request, it does not defer it")
        XCTAssertEqual(extract("playback", "seek_relative", "skip ahead once more")?.arguments["direction"] as? String, "forward")
        XCTAssertNotNil(extract("playback", "seek_relative", "do that once again"))
        XCTAssertTrue(SlotExtractor.isDeferredCondition(transcript: "skip ahead after this chapter", tool: "playback", action: "seek_relative"),
                      "\"after this\" away from queue placement still defers")
    }

    func test_extract_fractionWordsReadAsFractions() {
        XCTAssertEqual(extract("effects", "adjust_speed", "speed up three quarters")?.arguments["delta"] as? NSNumber, NSNumber(value: 0.75),
                       "three quarters is 0.75, not the numerator")
        XCTAssertEqual(extract("playback", "seek_relative", "skip ahead three quarters of a minute")?.arguments["delta_seconds"] as? Int, 45)
        XCTAssertEqual(extract("playback", "seek_to", "go to minute 1.5")?.arguments["position_seconds"] as? Int, 90,
                       "a fractional minute mark reads as 90 s, not its whole part")
    }

    func test_extract_minuteMarkCompoundReadsMinutesAndSeconds() {
        XCTAssertEqual(extract("playback", "seek_to", "go to minute ten thirty")?.arguments["position_seconds"] as? Int, 630)
        XCTAssertEqual(extract("playback", "seek_to", "go to minute ten")?.arguments["position_seconds"] as? Int, 600)
    }

    func test_extract_markPositions_leadWithMinutes() {
        XCTAssertEqual(extract("playback", "seek_to", "the ten minute thirty mark")?.arguments["position_seconds"] as? Int, 630)
        XCTAssertEqual(extract("playback", "seek_to", "go to the ten minutes thirty seconds mark")?.arguments["position_seconds"] as? Int, 630)
        // An ordinal tens+second before a position noun ("thirty second
        // mark") is not a duration: core PR 476 reads it as a slot failure.
        XCTAssertNil(extract("playback", "seek_to", "go to the ten minutes thirty second mark"))
        XCTAssertEqual(extract("playback", "seek_to", "the ten minute mark")?.arguments["position_seconds"] as? Int, 600)
    }

    func test_extract_hedgedAndArticleDelaysDefer() {
        XCTAssertTrue(SlotExtractor.isDeferredCondition(transcript: "in half an hour, skip ahead", tool: "playback", action: "seek_relative"),
                      "a hedged article delay defers like a plain one")
        XCTAssertTrue(SlotExtractor.isDeferredCondition(transcript: "in about ten minutes, skip ahead", tool: "playback", action: "seek_relative"))
        XCTAssertTrue(SlotExtractor.isDeferredCondition(transcript: "in around 10 minutes, skip ahead", tool: "playback", action: "seek_relative"))
        XCTAssertNil(extract("playback", "seek_relative", "in half an hour, skip ahead"),
                     "the delay defers the request; no call is made")
    }

    func test_extract_queueFill_rejectsGenericAndUnanchoredNames() {
        XCTAssertNil(extract("queue", "add_top", "play this after this one"),
                     "a pronoun is not an episode name")
        XCTAssertNil(extract("queue", "add_top", "play it after this episode"),
                     "a pronoun is not an episode name")
        XCTAssertNil(extract("queue", "add_top", "next play the daily after this one"),
                     "the fill is anchored at the utterance start")
        XCTAssertNil(extract("queue", "add_top", "can you play the daily after this one"),
                     "the fill is anchored at the utterance start")
    }

    func test_extract_queuePlacementAfterThisOneIsNotACondition() {
        XCTAssertEqual(extract("queue", "add_top", "play the daily after this one")?.arguments["episode"] as? String, "the daily",
                       "queue placement \"after this one\" is the placement, not a trigger")
        XCTAssertEqual(extract("queue", "add_top", "queue up 'The Daily' after this episode")?.arguments["episode"] as? String, "The Daily")
        XCTAssertFalse(SlotExtractor.isDeferredCondition(transcript: "add the daily to the queue after this one", tool: "queue", action: "add_bottom"),
                       "placement exemption applies on add_bottom too")
        XCTAssertEqual(extract("queue", "move_to_top", "move the daily after the current one")?.arguments["episode"] as? String, "the daily")
        XCTAssertEqual(extract("queue", "add_top", "play the daily after the current episode")?.arguments["episode"] as? String, "the daily",
                       "\"after the current episode\" is queue placement too")
    }

    /// Spec 411's required-slot rule: every allowed slot is required except on
    /// relative seek, sleep.add_time, chapter.open_link, bookmark.add and the
    /// four optional stats queries. So a bookmark rename with only a ref is a
    /// slot failure, and the two effects actions always defer (extraction
    /// never fills their slot).
    func test_extract_requiredSlotsPerSpec411() {
        XCTAssertNil(extract("bookmark", "rename", "rename 'Intro'"), "rename needs title too")
        XCTAssertNotNil(extract("bookmark", "rename", "rename 'Intro' to 'Key point'"))
        XCTAssertNil(extract("effects", "set_trim_mode", "set trim mode to silence"), "mode is never filled")
        XCTAssertNil(extract("effects", "set_volume_boost", "boost the volume"), "enabled is never filled")
        XCTAssertNotNil(extract("bookmark", "add", "bookmark this"), "bookmark add takes a bare title")
        XCTAssertNotNil(extract("playback", "seek_relative", "go back"), "direction-only seek is valid")
        XCTAssertNotNil(extract("sleep", "add_time", "add more time"), "add_time keeps its default")
    }

    /// A stated stats period/timeframe is filled even though the slot is
    /// optional: "this week" → period, the last stated phrase wins, and a
    /// bare "new episodes" reads "recently".
    func test_extract_statsQueries_fillStatedPeriod() {
        XCTAssertEqual(extract("stats_query", "listening_time", "how much did I listen this week")?.arguments["period"] as? String, "this week")
        XCTAssertEqual(extract("stats_query", "listening_time", "how much did I listen today")?.arguments["period"] as? String, "today")
        XCTAssertEqual(extract("stats_query", "listening_time", "listening time this month")?.arguments["period"] as? String, "this month")
        XCTAssertEqual(extract("stats_query", "listening_time", "listening time all time")?.arguments["period"] as? String, "all time")
        XCTAssertEqual(extract("stats_query", "top_podcasts", "what were my top podcasts this week")?.arguments["period"] as? String, "this week")
        XCTAssertEqual(extract("stats_query", "top_podcasts", "top podcasts today")?.arguments["period"] as? String, "today")
        XCTAssertEqual(extract("stats_query", "episodes_finished", "how many episodes did I finish this week")?.arguments["period"] as? String, "this week")
        XCTAssertEqual(extract("stats_query", "episodes_finished", "episodes finished today")?.arguments["period"] as? String, "today")
        XCTAssertEqual(extract("stats_query", "new_episodes", "any new episodes this week")?.arguments["timeframe"] as? String, "this week")
        XCTAssertEqual(extract("stats_query", "new_episodes", "new episodes today")?.arguments["timeframe"] as? String, "today")
        // No stated period: the slot stays absent (it is optional).
        let bare = extract("stats_query", "listening_time", "how much did I listen")
        XCTAssertNotNil(bare)
        XCTAssertNil(bare?.arguments["period"])
        // "yesterday" is not one of the period labels; "in total"/"overall"
        // and "across all" read all time; a bare "new episodes" reads "recently".
        XCTAssertNil(extract("stats_query", "listening_time", "how much did I listen yesterday")?.arguments["period"])
        XCTAssertEqual(extract("stats_query", "listening_time", "how much have I listened in total")?.arguments["period"] as? String, "all time")
        XCTAssertEqual(extract("stats_query", "top_podcasts", "my top podcasts across all shows")?.arguments["period"] as? String, "all time")
        XCTAssertEqual(extract("stats_query", "new_episodes", "any new episodes")?.arguments["timeframe"] as? String, "recently")
    }
}
