import Foundation

/// Which seek owns the "in flight" flag when more than one is asked for.
///
/// The player's flag must stay up until the *latest* seek lands: an earlier seek completing must not
/// clear it, and the latest one clears it however it ended, because the step then reads the position
/// and a seek that did not land cannot confirm anything.
struct SeekOwnership {
    private(set) var latestToken = 0
    private(set) var isSeeking = false

    /// A seek was asked for; it now owns the flag.
    mutating func begin() -> Int {
        latestToken += 1
        isSeeking = true
        return latestToken
    }

    /// A seek reported back. Only the latest one decides: an earlier completion leaves the flag
    /// alone, and the latest clears it whatever its outcome.
    mutating func complete(_ token: Int) {
        guard token == latestToken else { return }
        isSeeking = false
    }

    /// The clip went away; nothing is in flight any more.
    mutating func reset() {
        latestToken += 1
        isSeeking = false
    }
}
