import Combine
import UIKit
import XCTest
@testable import podcasts

/// The conversation card cycles on its own every few seconds and loops; tapping a tab
/// shows that item and stops the cycling (spec step 2).
///
/// Deterministic: the injected sleep parks on a gate; each `release()` lets exactly one
/// interval elapse, i.e. exactly one advance.
@MainActor
final class ConversationCardModelTests: XCTestCase {
    /// The card's player row draws the Auris mark; a missing imageset ships a blank
    /// space in a clean build, so the app bundle must carry it.
    func test_conversationCard_aurisMarkExistsInTheBundle() {
        XCTAssertNotNil(UIImage(named: "auris-symbol-small"),
                        "auris-symbol-small.imageset is missing from the app bundle")
    }


    private final class Gate {
        private var pending: [CheckedContinuation<Void, Never>] = []
        private var waiters = 0

        func wait() async {
            await withCheckedContinuation { continuation in
                pending.append(continuation)
            }
        }

        /// Resumes one parked wait.
        func release() {
            guard !pending.isEmpty else { return }
            pending.removeFirst().resume()
        }
    }

    private var gate: Gate!

    override func setUp() {
        super.setUp()
        gate = Gate()
    }

    private func makeModel(initialTab: OnboardingConversationTab = .ask) -> ConversationCardModel {
        ConversationCardModel(initialTab: initialTab, advanceIntervalNanos: 1, sleep: { [gate] _ in
            await gate?.wait()
        })
    }

    private func settle() async {
        for _ in 0..<30 { await Task.yield() }
    }

    func test_start_advancesToTheNextTab() async throws {
        let model = makeModel()
        model.start()
        await settle() // let the cycle task park on the gate
        gate.release()
        await settle()
        XCTAssertEqual(model.currentTab, .jump)
        XCTAssertEqual(model.isCycling, true)
        model.pause()
    }

    func test_start_loopsPastFindBackToAsk() async throws {
        let model = makeModel(initialTab: .find)
        model.start()
        await settle()
        gate.release()
        await settle()
        XCTAssertEqual(model.currentTab, .ask, "find must loop back to ask")
        model.pause()
    }

    func test_select_showsThatTab_andStopsCycling() async throws {
        let model = makeModel()
        model.start()
        await settle()
        model.select(.find)
        XCTAssertEqual(model.currentTab, .find)
        XCTAssertEqual(model.isCycling, false)
        gate.release() // would have advanced if still cycling
        await settle()
        XCTAssertEqual(model.currentTab, .find, "no further advance after a tap")
    }

    func test_stop_doesNotAdvance() async throws {
        let model = makeModel()
        model.start()
        await settle()
        model.pause()
        gate.release()
        await settle()
        XCTAssertEqual(model.currentTab, .ask)
    }

    func test_start_afterStop_cyclesAgain() async throws {
        let model = makeModel()
        model.start()
        await settle()
        model.pause()
        model.start()
        await settle()
        gate.release()
        await settle()
        XCTAssertEqual(model.currentTab, .jump)
        model.pause()
    }
}

// MARK: pausing and resuming the conversation

extension ConversationCardModelTests {
    func test_select_thenPause_thenStart_neverResumesCycling() async throws {
        let model = makeModel()
        model.start()
        await settle()
        model.select(.find) // the user's tap: cycling stops for good
        model.pause()       // screen goes away
        model.start()       // screen appears again
        await settle()
        gate.release()
        await settle()
        XCTAssertEqual(model.currentTab, .find, "a user tap stops the cycling permanently")
        XCTAssertEqual(model.isCycling, false)
    }

    func test_model_deallocates_whenReleased() async throws {
        weak var weakModel: ConversationCardModel?
        autoreleasepool {
            let model = makeModel()
            model.start()
            weakModel = model
        }
        await settle()
        XCTAssertNil(weakModel, "the driver must not keep the model alive after release")
    }
}
