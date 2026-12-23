import XCTest
import AVFoundation
@testable import podcasts

/// The opening has no buttons: the clip reaching its end must not be the only way off it.
@MainActor
final class SetupOpeningPlayerTests: XCTestCase {
    private var window: UIWindow!

    override func setUp() {
        super.setUp()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
    }

    override func tearDown() {
        window.isHidden = true
        window = nil
        super.tearDown()
    }

    func testTheClipReachingItsEndEndsTheOpening() {
        let view = SetupOpeningPlayerUIView(fallbackDelay: 60)
        var ends = 0
        view.onEnded = { ends += 1 }
        window.addSubview(view)

        let item = playerItem(in: view)
        XCTAssertNotNil(item, "the view plays the bundled clip")
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item)

        XCTAssertEqual(ends, 1)
    }

    func testAClipThatNeverEndsStillAdvancesAfterTheGrace() {
        let view = SetupOpeningPlayerUIView(fallbackDelay: 0.05)
        var ended = false
        view.onEnded = { ended = true }
        window.addSubview(view)

        spin { ended }
    }

    func testTheOpeningEndsOnlyOnceWhicheverComesFirst() {
        let view = SetupOpeningPlayerUIView(fallbackDelay: 0.2)
        var ends = 0
        view.onEnded = { ends += 1 }
        window.addSubview(view)

        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: playerItem(in: view))

        let secondEnd = expectation(description: "nothing ends the opening a second time")
        secondEnd.isInverted = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            if ends > 1 { secondEnd.fulfill() }
        }
        wait(for: [secondEnd], timeout: 0.3)

        XCTAssertEqual(ends, 1)
    }

    func testLeavingTheWindowStopsListeningAndWaiting() {
        let view = SetupOpeningPlayerUIView(fallbackDelay: 0.05)
        var ended = false
        view.onEnded = { ended = true }
        window.addSubview(view)
        let item = playerItem(in: view)

        view.removeFromSuperview()
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item)

        let anyEnd = expectation(description: "nothing ends an opening that left the window")
        anyEnd.isInverted = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            if ended { anyEnd.fulfill() }
        }
        wait(for: [anyEnd], timeout: 0.3)

        XCTAssertFalse(ended)
    }

    func testReEnteringTheWindowStartsCleanAndStillEnds() {
        let view = SetupOpeningPlayerUIView(fallbackDelay: 0.05)
        var ended = false
        view.onEnded = { ended = true }
        window.addSubview(view)
        view.removeFromSuperview()

        window.addSubview(view)

        XCTAssertNotNil(playerItem(in: view), "a view back in the window plays the clip again")
        spin { ended }
    }

    private func playerItem(in view: UIView) -> AVPlayerItem? {
        let playerLayer = view.layer.sublayers?.compactMap { $0 as? AVPlayerLayer }.first
        return playerLayer?.player?.currentItem
    }

    private func spin(until predicate: () -> Bool, timeout: TimeInterval = 2, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !predicate() {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(predicate(), "the awaited condition never held", file: file, line: line)
    }
}
