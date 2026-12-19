import XCTest
@testable import podcasts

/// The consent record's disclosure version and the copy it names are the two
/// faces of one decision. The server accepts only `voice-sharing-v2` — the copy
/// below, quoted exactly from the spec — so the client must send that token and
/// show that text, or a person consents to words they were never shown.
final class VoiceSharingDisclosureTests: XCTestCase {
    /// The exact pre-opt-in copy, quoted from the spec (voice-recording-uploads.md, Settings).
    static let specCopy = """
    Automatically share short recordings of your commands to Auris, with the recognized text and what Auris did, to train Auris' voice recognition. When Auris thinks it heard “Auris” through a wired or Bluetooth microphone, including a car mic, it may share up to 5 seconds of audio, up to 20 times a day. Mistakes can capture nearby voices or podcast audio. Before sharing, tell everyone the mic could pick up that Auris will record and upload clips to train speech recognition. Share only if everyone agrees. If anyone joins or you're unsure, keep sharing off. Recordings are kept for up to 365 days; turning sharing off deletes them.
    """

    func test_disclosureVersion_isV2() {
        XCTAssertEqual(VoiceSharingDisclosure.version, "voice-sharing-v2")
        XCTAssertEqual(VoiceSharingDisclosure.productionVersion, "voice-sharing-v2")
    }

    func test_disclosureBody_isTheSpecCopy() {
        XCTAssertEqual(VoiceSharingDisclosure.englishBody, Self.specCopy)
    }
}
