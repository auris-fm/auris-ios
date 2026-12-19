import Foundation

/// Activation-slice disclosure facts.
///
/// The version is the exact server-supported disclosure token (`voice-sharing-v2`,
/// the only one the server accepts — enrollments under the older version were
/// withdrawn server-side); the body is the
/// user-facing copy surfaced before the first opt-in. The copy states WHAT is
/// shared, the PURPOSE, the limits, the bystander obligation, and that turning
/// sharing off deletes — plainly, with no storage-infrastructure names.
enum VoiceSharingDisclosure {
    /// Exact server-supported disclosure token (`accepted_disclosure_version`).
    static let version = "voice-sharing-v2"

    /// The production wiring's disclosure version (kept as a named indirection so
    /// the assembly site reads as a decision, not a literal).
    static let productionVersion: String? = version

    /// English disclosure body (single source for the settings dialog and the
    /// copy controls). Format slot: the plain-language retention duration. Reads
    /// the localized table when the key exists; otherwise the fallback literal
    /// keeps the copy truthful even before localization ships.
    static let englishBody: String? = {
        let fallback = "Automatically share short recordings of your commands to Auris, with the recognized text and what Auris did, to train Auris' voice recognition. When Auris thinks it heard “Auris” through a wired or Bluetooth microphone, including a car mic, it may share up to 5 seconds of audio, up to 20 times a day. Mistakes can capture nearby voices or podcast audio. Before sharing, tell everyone the mic could pick up that Auris will record and upload clips to train speech recognition. Share only if everyone agrees. If anyone joins or you're unsure, keep sharing off. Recordings are kept for up to 365 days; turning sharing off deletes them."
        let key = "voice_sharing_disclosure_body"
        let localized = NSLocalizedString(key, comment: "Voice Sharing disclosure")
        return localized == key || localized.isEmpty ? fallback : localized
    }()
}
