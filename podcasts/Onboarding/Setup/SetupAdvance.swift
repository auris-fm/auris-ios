import Foundation

/// What the setup view asks when a stage ends. The view reports the event; this decides where the
/// flow goes and what has to be written, so "no voice" is one function rather than a line in a
/// SwiftUI closure.
struct SetupAdvance {
    var flow: SetupFlowModel
    var settings: VoiceSettings

    /// Step 1's "Listen without voice" or step 2's denied microphone: voice is off from here on and
    /// the flow lands on step 5, which still has to finish at the player.
    mutating func voiceTurnedOff() {
        settings.setVoiceEnabled(false)
        flow.jumpTo(.account)
    }

    /// Step 4 finished; the account step is next, whatever comes before it.
    mutating func practiceFinished() {
        flow.jumpTo(.account)
    }

    /// Step 1's language offer (a phone whose language has no voice support): a language was
    /// chosen and its download has started, so step 2 (the microphone) is next.
    mutating func languageChosen() {
        flow.advance()
    }
}