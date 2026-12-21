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
    /// The command the person actually said, which is the only thing a player state may confirm.
    /// A pause from anywhere else (headset out, an interruption) leaves this unset.
    private(set) var commanded: SetupPracticeCommand?

    /// Whether the models practice needs are on disk. Until they are, the step shows the download
    /// and "Practice later" instead of the commands; a download that finishes while the person is on
    /// the step starts practice.
    private(set) var downloadReady: Bool
    private let skipToleranceSeconds: Int
    private let defaults: UserDefaults

    init(downloadReady: Bool, skipToleranceSeconds: Int = 1, defaults: UserDefaults = .standard) {
        self.downloadReady = downloadReady
        self.skipToleranceSeconds = skipToleranceSeconds
        self.defaults = defaults
        self.currentCommand = downloadReady ? .pause : nil
    }

    // MARK: - download

    /// The practice needs the downloaded recognition and router models; until they are ready the
    /// screen shows the download and offers "Practice later".
    mutating func updateDownload(percent: Int) {
        guard !downloadReady else { return }
        downloadPercent = percent
    }

    /// The download finished while the person was on the step: practice can begin.
    mutating func downloadBecameReady() {
        guard !downloadReady else { return }
        downloadReady = true
        downloadPercent = nil
        currentCommand = .pause
    }

    /// "Practice later" goes to the account step and leaves practice to the guided first try. It is
    /// not a finish: reaching the player later is what offers the practice again.
    mutating func practiceLater(in flow: inout SetupFlowModel) {
        guard !downloadReady else { return }
        movedPracticeToGuidedFirstTry = true
        flow.jumpTo(.account)
    }

    // MARK: - player confirmations

    /// The practice took a spoken command for the step on screen.
    mutating func record(_ command: SetupPracticeCommand) {
        guard command == currentCommand else { return }
        commanded = command
    }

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

    /// All three commands done: practice is finished, so the player need not offer it again.
    mutating func finish(in flow: inout SetupFlowModel) {
        defaults.set(true, forKey: GuidedFirstTryPresenter.practiceDoneKey)
        flow.jumpTo(.account)
    }
}
