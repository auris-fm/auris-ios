import Combine
import Foundation

/// What the practice step needs to know about the models download: how far along it is, and whether
/// it is done. Subscribed while the step is open and cancelled with it.
///
/// `updates` must deliver on the main thread: the session is `@MainActor` and every subscriber here
/// is one, so a source that publishes elsewhere says so in its own queue rather than making every
/// consumer hop.
@MainActor
protocol DownloadReadinessSource {
    var updates: AnyPublisher<DownloadReadinessUpdate, Never> { get }
}

struct DownloadReadinessUpdate {
    let percent: Int
    let isReady: Bool
}

/// The app's launch download, as the practice step sees it.
@MainActor
final class LiveDownloadReadinessSource: DownloadReadinessSource {
    static let shared = LiveDownloadReadinessSource()

    var updates: AnyPublisher<DownloadReadinessUpdate, Never> {
        OnboardingDownloadStatus.shared.$percent
            .receive(on: RunLoop.main)
            .map { percent in
                DownloadReadinessUpdate(
                    percent: percent,
                    isReady: OnboardingDownloadStatus.shared.isReadyFromDisk()
                )
            }
            .eraseToAnyPublisher()
    }
}

/// One run of the practice step: the clip, the player driving it, the commands it confirms, and the
/// voice intents it takes while it is on screen.
///
/// Both places that run practice — step 4 of setup and the guided first try over the player — use
/// this one object, so they cannot drift apart. It holds the single copy of the step's model and
/// writes it in place, so a download that finishes and a command that lands never overwrite each
/// other.
@MainActor
final class PracticeSession: ObservableObject {
    /// The person's player, told to stop before the clip starts so the two never play together.
    private let pauseTheirPlayback: () -> Void
    private let makePlayer: () -> SetupPracticePlayer?

    @Published private(set) var model: SetupPracticeModel
    @Published private(set) var liveLine = ""

    private(set) var player: SetupPracticePlayer?
    private var bridge: SetupPracticePlayerBridge?
    private var session: AnyCancellable?
    private var isRunning: Bool { bridge != nil }

    /// The guide's voice handoff is installed only while practice runs, and removed with it.
    private let handoff: PracticePlaybackHandoff

    /// Where "is the download done" comes from. Production reads the shared status; the whole
    /// subscription is started by `begin` and cancelled by `end`, so a download that finishes after
    /// the step is gone starts nothing.
    private let downloadSource: DownloadReadinessSource?
    private var downloadSubscription: AnyCancellable?

    init(model: SetupPracticeModel,
         handoff: PracticePlaybackHandoff = .shared,
         pauseTheirPlayback: @escaping () -> Void,
         makePlayer: @escaping () -> SetupPracticePlayer?,
         downloadSource: DownloadReadinessSource? = nil) {
        self.model = model
        self.handoff = handoff
        self.pauseTheirPlayback = pauseTheirPlayback
        self.makePlayer = makePlayer
        self.downloadSource = downloadSource
    }

    /// A session over the bundled clip, which is what both screens play.
    convenience init(model: SetupPracticeModel,
                     handoff: PracticePlaybackHandoff = .shared,
                     pauser: PlaybackManagerPracticePauser = LivePlaybackManagerPauser.live,
                     downloadSource: DownloadReadinessSource = LiveDownloadReadinessSource.shared) {
        self.init(
            model: model,
            handoff: handoff,
            pauseTheirPlayback: { pauser.pause() },
            makePlayer: { ClipPracticePlayer() },
            downloadSource: downloadSource
        )
    }

    // MARK: - finishing

    /// All three commands done: practice is finished, so the player need not offer it again, and the
    /// flow goes on to the account step.
    func finish(_ flow: inout SetupFlowModel) {
        model.finish(in: &flow)
    }

    /// "Practice later": the flow goes to the account step and the practice stays on offer for the
    /// guided first try.
    func practiceLater(_ flow: inout SetupFlowModel) {
        model.practiceLater(in: &flow)
    }

    // MARK: - the step

    /// The step appeared. Practice starts as soon as it can run: at once when the models are here,
    /// otherwise when the download finishes.
    func begin(downloadPercent: Int?) {
        if let downloadPercent {
            model.updateDownload(percent: downloadPercent)
        }
        observeDownload()
        startClipIfPossible()
    }

    func updateDownload(percent: Int) {
        model.updateDownload(percent: percent)
    }

    /// The models finished downloading while the person waited on the step.
    func downloadBecameReady() {
        model.downloadBecameReady()
        startClipIfPossible()
    }

    /// Keeps the clock line current and notices a seek that landed: the clip's player posts no
    /// notification of its own.
    func tick() {
        refreshLiveLine()
        guard isRunning, var bridge, player?.isSeeking == false else { return }
        bridge.playerStateChanged(in: &model)
        self.bridge = bridge
    }

    /// Follows the download while the step is on screen. Cancelled with the session.
    private func observeDownload() {
        guard downloadSubscription == nil, let downloadSource else { return }
        downloadSubscription = downloadSource.updates
            .sink { [weak self] update in
                guard let self else { return }
                self.model.updateDownload(percent: update.percent)
                if update.isReady {
                    self.downloadBecameReady()
                }
            }
    }

    /// The step went away, or practice finished.
    func end() {
        downloadSubscription?.cancel()
        downloadSubscription = nil
        handoff.clear()
        session?.cancel()
        session = nil
        bridge?.stopped()
        bridge = nil
        player?.end()
        player = nil
        liveLine = ""
    }

    // MARK: - internals

    private func startClipIfPossible() {
        guard model.downloadReady, !isRunning, let player = makePlayer() else { return }

        // The person's episode stops first: the clip and their podcast must never play together.
        pauseTheirPlayback()
        self.player = player

        let bridge = SetupPracticePlayerBridge(player: player)
        bridge.started()
        self.bridge = bridge

        handoff.install { [weak self] intent in
            self?.takeOrRefuse(intent) ?? false
        }
        session = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            self?.tick()
        }
        refreshLiveLine()
    }

    private func takeOrRefuse(_ intent: PlaybackIntent) -> Bool {
        guard var bridge else { return false }
        let took = SetupPracticeCommandRouter.voiceIntent(intent, into: &bridge, model: &model)
        if took {
            self.bridge = bridge
        }
        return took
    }

    private func refreshLiveLine() {
        guard let player else {
            liveLine = ""
            return
        }
        liveLine = SetupPracticeLiveLine.make(playing: player.isCurrentlyPlaying, position: player.currentPosition)
    }
}

/// The person's own playback, stopped before the clip starts.
protocol PlaybackManagerPracticePauser {
    func pause()
}

struct LivePlaybackManagerPauser: PlaybackManagerPracticePauser {
    private init() {}

    static let live = LivePlaybackManagerPauser()

    func pause() {
        PlaybackManager.shared.pause()
    }
}

