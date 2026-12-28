import XCTest
import PocketCastsUtils
@testable import podcasts

/// The "Getting voice ready · N%" line: the state decides what the line says or that it
/// says nothing at all — the line sits in the app after setup until the models are ready,
/// then it is gone.
@MainActor
final class VoiceReadyLineTests: XCTestCase {
    func testDownloadingShowsPercent() {
        XCTAssertEqual(
            VoiceReadyLineContent.text(state: .downloading, percent: 62, voiceLanguage: "en"),
            "Getting voice ready · 62%"
        )
    }

    func testReadyShowsNothing() {
        XCTAssertNil(VoiceReadyLineContent.text(state: .ready, percent: 100, voiceLanguage: "en"))
    }

    func testIdleShowsNothing() {
        XCTAssertNil(VoiceReadyLineContent.text(state: .idle, percent: 0, voiceLanguage: nil))
    }

    func testFailureWithoutChosenLanguageShowsNothing() {
        // An unsupported-language phone has no plan to fail: the launch plan is nil by design.
        XCTAssertNil(VoiceReadyLineContent.text(state: .failed(TestError()), percent: 0, voiceLanguage: nil))
    }

    func testFailureWithChosenLanguageShowsTheFailure() {
        XCTAssertNotNil(VoiceReadyLineContent.text(state: .failed(TestError()), percent: 0, voiceLanguage: "en"))
    }

    func testNeedsFreeSpaceShowsTheNeededAmount() {
        XCTAssertNotNil(VoiceReadyLineContent.text(state: .needsFreeSpace(needed: 500_000_000), percent: 0, voiceLanguage: "en"))
    }

    func testUpdateAddsThenRemovesTheLine() {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let line = VoiceReadyLineController()
        line.start(in: container) { 0 }

        line.update(state: .downloading, percent: 12, voiceLanguage: "en")
        XCTAssertTrue(lineHasLabel(in: container))

        // Ready: nothing to wait for, the line is gone.
        line.update(state: .ready, percent: 100, voiceLanguage: "en")
        XCTAssertFalse(lineHasLabel(in: container))

        // A later download starts the line again.
        line.update(state: .downloading, percent: 5, voiceLanguage: "en")
        XCTAssertTrue(lineHasLabel(in: container))
    }

    func testUpdatePinsTheLineToTheContainersBottomEdgeLiftedByTheChromeInset() {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let line = VoiceReadyLineController()
        line.start(in: container) { 83 }
        line.update(state: .downloading, percent: 12, voiceLanguage: "en")

        let label = container.subviews.first(where: { $0 is UILabel })
        XCTAssertNotNil(label)
        // The constraint is installed on the container, and targets the container's own bottom edge.
        let pin = container.constraints.first { $0.firstItem as? UIView == label && $0.firstAttribute == .bottom }
        XCTAssertEqual(pin?.secondItem as? UIView, container)
        XCTAssertEqual(pin?.constant, -(83 + VoiceReadyLineController.gap))
    }

    func testMiniPlayerOutsideTheContainerDoesNotCrashAndTheLineIsStillPlaced() {
        // iOS 26 puts the mini player's view in the tab bar's bottom accessory, and iPad regular
        // width floats the tab bar at the top: neither view is a subview of the container. The
        // line must neither constrain against them nor lose its place.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let container = UIView(frame: window.bounds)
        let miniPlayerView = UIView(frame: CGRect(x: 0, y: 691, width: 390, height: 70))
        window.addSubview(container)
        window.addSubview(miniPlayerView)

        let line = VoiceReadyLineController()
        line.start(in: container) {
            MainTabBarController.bottomChromeInset(in: container, tabBar: UITabBar(), miniPlayerView: miniPlayerView)
        }
        line.update(state: .downloading, percent: 12, voiceLanguage: "en")

        let label = container.subviews.first(where: { $0 is UILabel })
        XCTAssertNotNil(label)
        let pin = container.constraints.first { $0.firstItem as? UIView == label && $0.firstAttribute == .bottom }
        XCTAssertEqual(pin?.secondItem as? UIView, container)
        // The mini player's top is at 691 out of 844: the chrome is 153 tall.
        XCTAssertEqual(pin?.constant, -(153 + VoiceReadyLineController.gap))
    }

    func testTheBottomChromeInsetIsTheTabBarsHeightWhenItSitsAtTheBottom() {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let tabBar = UITabBar(frame: CGRect(x: 0, y: 761, width: 390, height: 83))
        container.addSubview(tabBar)

        XCTAssertEqual(MainTabBarController.bottomChromeInset(in: container, tabBar: tabBar, miniPlayerView: nil), 83)
    }

    func testTheTabBarAtTheTopDoesNotCount() {
        // iPad regular width: the tab bar floats at the top and is not part of the container.
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 844, height: 390))
        let tabBar = UITabBar(frame: CGRect(x: 0, y: 0, width: 844, height: 83))

        XCTAssertEqual(MainTabBarController.bottomChromeInset(in: container, tabBar: tabBar, miniPlayerView: nil), 0)
    }

    func testTheMiniPlayerReachingHigherThanTheTabBarWins() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let container = UIView(frame: window.bounds)
        let tabBar = UITabBar(frame: CGRect(x: 0, y: 761, width: 390, height: 83))
        let miniPlayerView = UIView(frame: CGRect(x: 0, y: 691, width: 390, height: 70))
        window.addSubview(container)
        container.addSubview(tabBar)
        window.addSubview(miniPlayerView)

        XCTAssertEqual(MainTabBarController.bottomChromeInset(in: container, tabBar: tabBar, miniPlayerView: miniPlayerView), 153)
    }

    func testAHiddenMiniPlayerDoesNotCount() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let container = UIView(frame: window.bounds)
        let miniPlayerView = UIView(frame: CGRect(x: 0, y: 691, width: 390, height: 70))
        miniPlayerView.isHidden = true
        window.addSubview(container)
        window.addSubview(miniPlayerView)

        XCTAssertEqual(MainTabBarController.bottomChromeInset(in: container, tabBar: UITabBar(), miniPlayerView: miniPlayerView), 0)
    }

    func testChoosingALanguageAfterAFailureKeepsShowingTheFailure() async throws {
        // The state stays `.failed` when a language is chosen (the plan is rebuilt behind it).
        // The failure shows as soon as the phone's EFFECTIVE voice language is supported —
        // the launch plan runs from the phone's own language without the offer ever having
        // been used — and a later choice keeps it up.
        let json = """
        {"version":"v9","quant":"q8","assets":{
          "model.gguf":{"url":"https://download.auris.fm/function-call/v9/model.gguf","bytes":10,"sha256":""},
          "classifier.bin":{"url":"https://download.auris.fm/function-call/v9/classifier.bin","bytes":5,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"},
          "label_map.json":{"url":"https://download.auris.fm/function-call/v9/label_map.json","bytes":5,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"}},
         "router_input_format":"english_v1"}
        """
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceReadyLineTests-\(UUID().uuidString)", isDirectory: true)
        let status = OnboardingDownloadStatus(modelsRoot: root, manifestData: { _ in Data(json.utf8) }, languageOverride: "zh")
        await status.retryAndWait()
        guard case .failed = status.state else {
            return XCTFail("an unpinned asset must fail to .failed, got \(status.state)")
        }

        var chosen: String?
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        // The test host's own language is a supported one (en), so with no choice made the
        // effective voice language is supported and the failure is shown immediately.
        let line = VoiceReadyLineController(status: status, chosenVoiceLanguage: { chosen })
        line.start(in: container) { 0 }
        spin { lineHasLabel(in: container) }

        chosen = "zh"
        NotificationCenter.postOnMainThread(notification: .onboardingVoiceLanguageChosen)
        spin { lineHasLabel(in: container) }
    }

    func testTheLineMovesWhenTheMiniPlayerComesAndGoes() async throws {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let line = VoiceReadyLineController(status: try await downloadingStatus())
        var inset: CGFloat = 83
        line.start(in: container) { inset }
        // The status is already `.downloading`, so its first delivery is what puts the line up
        // and keeps it there — no hand-placed line and no fixed wait.
        spin { lineHasLabel(in: container) }

        let pin = { container.constraints.first { $0.firstAttribute == .bottom } }
        XCTAssertEqual(pin()?.constant, -(83 + VoiceReadyLineController.gap))

        inset = 153
        NotificationCenter.postOnMainThread(notification: Constants.Notifications.miniPlayerDidAppear)
        spin { pin()?.constant == -(153 + VoiceReadyLineController.gap) }

        inset = 83
        NotificationCenter.postOnMainThread(notification: Constants.Notifications.miniPlayerDidDisappear)
        spin { pin()?.constant == -(83 + VoiceReadyLineController.gap) }
    }

    /// Runs the run loop until the predicate holds, failing at the timeout rather than after a
    /// fixed sleep that passes on a fast machine and flakes on a loaded CI agent.
    private func spin(until predicate: () -> Bool, timeout: TimeInterval = 2, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !predicate() {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(predicate(), "the awaited condition never held", file: file, line: line)
    }

    /// A status whose download is in flight and never finishes: its state is `.downloading`.
    private func downloadingStatus() async throws -> OnboardingDownloadStatus {
        let json = """
        {"version":"v9","quant":"q8","assets":{
          "model.gguf":{"url":"https://download.auris.fm/function-call/v9/model.gguf","bytes":10,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"},
          "classifier.bin":{"url":"https://download.auris.fm/function-call/v9/classifier.bin","bytes":5,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"},
          "label_map.json":{"url":"https://download.auris.fm/function-call/v9/label_map.json","bytes":5,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"}},
         "router_input_format":"english_v1"}
        """
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceReadyLineTests-\(UUID().uuidString)", isDirectory: true)
        let status = OnboardingDownloadStatus(
            modelsRoot: root,
            manifestData: { _ in Data(json.utf8) },
            transportOverride: SuspendingTransport(),
            languageOverride: "zh"
        )
        status.retry()
        for _ in 0..<500 {
            if case .downloading = status.state { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard case .downloading = status.state else {
            throw NSError(domain: "VoiceReadyLineTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "status never reached .downloading"])
        }
        return status
    }

    /// A fetch that stays suspended for the length of a test: the plan is in flight.
    private final class SuspendingTransport: ModelFileTransport {
        func fetchToTemporary(url: URL) async throws -> URL {
            try await Task.sleep(nanoseconds: 60_000_000_000)
            throw URLError(.timedOut)
        }
    }

    private func lineHasLabel(in container: UIView) -> Bool {
        container.subviews.contains { $0 is UILabel && !$0.isHidden }
    }

    private struct TestError: Error {}
}
