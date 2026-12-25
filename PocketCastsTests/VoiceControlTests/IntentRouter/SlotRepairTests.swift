import XCTest
@testable import podcasts

final class SlotRepairTests: XCTestCase {
    /// The extract entry point: slots come from the transcript alone, given
    /// the classified (tool, action). Nil is a slot failure — the caller
    /// defers to the cloud, never no_match.
    private func extract(_ tool: String, _ action: String, _ transcript: String) -> ToolCall? {
        SlotRepair.extract(tool: tool, action: action, transcript: transcript)
    }
    func test_collapseRepetition_collapsesRepeatedSuffix() {
        XCTAssertEqual(
            SlotRepair.collapseRepetition("the turning point the turning point"),
            "the turning point"
        )
    }

    func test_extract_relativeSeek_spokenAmountAndDirection() {
        let call = extract("playback", "seek_relative", "go back thirty seconds")
        XCTAssertEqual(call?.name, "playback")
        XCTAssertEqual(call?.arguments["delta_seconds"] as? Int, -30)
        let forward = extract("playback", "seek_relative", "skip twenty seconds")
        XCTAssertEqual(forward?.arguments["delta_seconds"] as? Int, 20)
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
    }

    func test_extract_bookmarkAdd_quotedTitleFromTranscript() {
        let call = extract("bookmark", "add", "bookmark this as \"Key Insight\"")
        XCTAssertEqual(call?.arguments["title"] as? String, "Key Insight")
    }

}
