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
    /// copy controls). Format slot: the plain-language retention duration. One
    /// source only: the localized table, whose en value IS the spec sentence — a
    /// second literal here could drift from it.
    static let englishBody: String? = {
        let localized = NSLocalizedString("voice_sharing_disclosure_body", comment: "Voice Sharing disclosure")
        return localized == "voice_sharing_disclosure_body" || localized.isEmpty ? nil : localized
    }()
}
