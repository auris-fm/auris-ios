import XCTest
@testable import podcasts

/// The deadline every wait in the same-speaker check tests shares.
let speakerCheckWait: TimeInterval = 10

/// Waits until `condition` holds, and fails the test when the deadline runs out.
/// Sleeps 1 ms between reads so the consumer whose work the condition observes
/// gets the CPU. NOT a count of yields or sleeps: a loaded host can spend those
/// in a few milliseconds while the consumer has not been scheduled yet — a
/// timing failure of the kind these waits exist to remove.
func awaitCondition(_ what: String, within seconds: TimeInterval = speakerCheckWait, _ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() >= deadline {
            XCTFail("\(what) within \(Int(seconds)) s")
            return
        }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
}

/// Waits for an answer the controller's consumer records — a probe's — read the
/// way production reads answers: through `Answer.read()`, never through queue
/// introspection.
func awaitAnswer(_ probe: Answer, within seconds: TimeInterval = speakerCheckWait) async {
    await awaitCondition("the same-speaker check did not answer", within: seconds) {
        probe.read() != nil
    }
}
