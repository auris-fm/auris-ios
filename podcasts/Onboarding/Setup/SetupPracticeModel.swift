import Foundation

/// The three commands of the practice step, in the order the spec fixes them, plus the state the
/// step reaches once all three are confirmed.
enum SetupPracticeCommand: CaseIterable {
    case pause
    case play
    case skipAhead
    case done

    var isPrompt: Bool { self != .done }

    var skipSeconds: Int? { self == .skipAhead ? 30 : nil }
}

/// Step 4 — practice on the bundled clip. A command is confirmed only by the player's real state,
/// so the model takes player events and decides what to show next.
struct SetupPracticeModel {
    private(set) var currentCommand: SetupPracticeCommand?
    private(set) var downloadPercent: Int?
    private(set) var movedPracticeToGuidedFirstTry = false

    private let downloadReady: Bool
    private let skipToleranceSeconds: Int

    init(downloadReady: Bool, skipToleranceSeconds: Int = 1) {
        self.downloadReady = downloadReady
        self.skipToleranceSeconds = skipToleranceSeconds
        self.currentCommand = downloadReady ? .pause : nil
    }

    // MARK: - download

    /// The practice needs the downloaded recognition and router models; until they are ready the
    /// screen shows the download and offers "Practice later".
    mutating func updateDownload(percent: Int) {
        guard !downloadReady else { return }
        downloadPercent = percent
    }

    /// "Practice later" goes to the account step and moves practice to the guided first try.
    mutating func practiceLater(in flow: inout SetupFlowModel) {
        guard !downloadReady else { return }
        movedPracticeToGuidedFirstTry = true
        // Remembered so the player offers the practice once voice can work.
        UserDefaults.standard.set(true, forKey: "onboarding_practice_deferred")
        flow.jumpTo(.account)
    }

    // MARK: - player confirmations

    mutating func playerDidPause() {
        guard currentCommand == .pause else { return }
        currentCommand = .play
    }

    mutating func playerDidPlay() {
        guard currentCommand == .play else { return }
        currentCommand = .skipAhead
    }

    mutating func playerDidSkip(by seconds: Int) {
        guard currentCommand == .skipAhead, let asked = SetupPracticeCommand.skipAhead.skipSeconds else { return }
        guard abs(seconds - asked) <= skipToleranceSeconds else { return }
        currentCommand = .done
    }

    // MARK: - finishing

    /// "Finish practice" goes on to the account step.
    mutating func finish(in flow: inout SetupFlowModel) {
        UserDefaults.standard.set(true, forKey: GuidedFirstTryPresenter.practiceDoneKey)
        flow.jumpTo(.account)
    }
}
