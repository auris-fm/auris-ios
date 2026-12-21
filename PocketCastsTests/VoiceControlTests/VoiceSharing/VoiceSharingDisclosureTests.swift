import XCTest
@testable import podcasts

/// The consent record's disclosure version and the copy it names are the two
/// faces of one decision. The server accepts only `voice-sharing-v2` — the copy
/// below, quoted exactly from the spec — so the client must send that token and
/// show that text, or a person consents to words they were never shown.
final class VoiceSharingDisclosureTests: XCTestCase {
    /// The exact pre-opt-in copy, quoted from the spec (voice-recording-uploads.md, Settings).
    static let specCopy = """
    Automatically share short recordings of your commands to Auris, with the recognized text and what Auris did, to train Auris' voice recognition. When Auris thinks it heard “Auris” through an external microphone, it may share up to 5 seconds of audio, up to 20 times a day. Mistakes can capture nearby voices or podcast audio. Before sharing, tell everyone the mic could pick up that Auris will record and upload clips to train speech recognition. Share only if everyone agrees. If anyone joins or you're unsure, keep sharing off. Recordings are kept for up to 365 days; turning sharing off deletes them.
    """

    func test_disclosureVersion_isV2() {
        XCTAssertEqual(VoiceSharingDisclosure.version, "voice-sharing-v2")
        XCTAssertEqual(VoiceSharingDisclosure.productionVersion, "voice-sharing-v2")
    }

    func test_disclosureBody_isTheSpecCopy() {
        XCTAssertEqual(VoiceSharingDisclosure.englishBody, Self.specCopy)
    }

    /// The consent screen refuses opt-in when the body is missing, so a shipped
    /// table without the key could lock everyone out of sharing — but silently
    /// showing a shorter disclosure would be worse. The key must exist in the
    /// shipped en table.
    func test_disclosureKey_shipsInTheEnTable() {
        let localized = Bundle(for: IOSAudioRouteMonitor.self)
            .localizedString(forKey: "voice_sharing_disclosure_body", value: nil, table: "Localizable")
        XCTAssertNotEqual(localized, "voice_sharing_disclosure_body", "the key must resolve in the shipped table")
    }

    /// The disclosure is English-only by spec: `englishBody` reads the English
    /// table EXPLICITLY, so a user with any other preferred localization still
    /// sees the exact spec sentence rather than a missing key.
    func test_disclosureBody_readsTheEnglishTable_regardlessOfPreferredLocalization() {
        XCTAssertNotEqual(Locale.preferredLanguages.first, "en", "premise: this suite runs under a non-English localization")
        XCTAssertEqual(VoiceSharingDisclosure.englishBody, Self.specCopy)
    }

    /// (a) With a nil body, the section shows only the "unavailable" line and
    /// NEVER the one-sentence substitute: consent to a shorter text is not the
    /// consent the spec requires.
    func test_aNilBodyShowsNoSubstituteSentence() {
        let lines = VoiceSharingAccountSections.disclosureTexts(body: nil, enrollmentAvailable: true)
        XCTAssertEqual(lines, [L10n.voiceSharingAccountDisclosureUnavailable])
        XCTAssertFalse(lines.contains(L10n.voiceSharingAccountBackgroundSpeech),
                       "no view may show the one-sentence substitute")
    }

    func test_aPresentBodyRendersAsTheParagraph_withNoUnavailableLineWhenEnrollmentIsAvailable() {
        XCTAssertEqual(
            VoiceSharingAccountSections.disclosureTexts(body: "some body", enrollmentAvailable: true),
            ["some body"])
        XCTAssertEqual(
            VoiceSharingAccountSections.disclosureTexts(body: "some body", enrollmentAvailable: false),
            ["some body", L10n.voiceSharingAccountDisclosureUnavailable])
    }

    /// (b) An enrolled user with controls available can always toggle — the
    /// predicate has no disclosure input, so withdrawal never depends on it.
    func test_aNilBodyStillAllowsTurningSharingOff() {
        XCTAssertFalse(
            VoiceSharingAccountSections.enrollToggleDisabled(
                controlsAvailable: true, busy: false, locallyOptedIn: true),
            "an enrolled user must be able to withdraw even without a disclosure")
        XCTAssertTrue(
            VoiceSharingAccountSections.enrollToggleDisabled(
                controlsAvailable: false, busy: false, locallyOptedIn: nil),
            "the ordinary disable conditions still hold")
    }
}
