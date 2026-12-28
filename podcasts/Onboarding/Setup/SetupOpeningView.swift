import SwiftUI
import AVFoundation

/// The opening: the bundled clip edge to edge, once, no buttons, advancing to step 1 on its own.
/// With reduce motion on, the still lockup shows for the same beat instead.
struct SetupOpeningView: View {
    let finish: () -> Void

    private let model: SetupOpeningModel

    init(model: SetupOpeningModel, finish: @escaping () -> Void) {
        self.model = model
        self.finish = finish
    }

    var body: some View {
        Group {
            if model.shouldPlayVideo {
                SetupOpeningPlayer(onEnded: finish)
                    .ignoresSafeArea()
            } else {
                stillLockup
                    .onAppear {
                        // The still version holds for the same beat the video runs.
                        DispatchQueue.main.asyncAfter(deadline: .now() + SetupOpeningPlayer.duration) {
                            finish()
                        }
                    }
            }
        }
        .background(Color(uiColor: .systemBackground))
    }

    private var stillLockup: some View {
        VStack(spacing: 16) {
            Image("auris-symbol-small")
                .resizable()
                .renderingMode(.template)
                .foregroundColor(.primary)
                .frame(width: 72, height: 72)
            Text("Auris")
                .font(.system(size: 34, weight: .semibold))
            Text(L10n.onboardingSetupSlogan)
                .font(.system(size: 17))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 32)
    }
}

/// The bundled video, played once and silent (the clip carries no audio track of its own to
/// autoplay under the silent switch).
struct SetupOpeningPlayer: UIViewRepresentable {
    static let duration: TimeInterval = 5.5
    /// How long past the clip's own length a video that cannot start or stalls still holds the
    /// opening.
    static let stallGrace: TimeInterval = 1.5
    static let resourceName = "onboarding-opening"

    let onEnded: () -> Void

    func makeUIView(context: Context) -> SetupOpeningPlayerUIView {
        let view = SetupOpeningPlayerUIView()
        view.onEnded = onEnded
        return view
    }

    func updateUIView(_ uiView: SetupOpeningPlayerUIView, context: Context) {}
}

/// Plays the opening. The opening has no buttons, so the clip reaching its end is not the only
/// way off it: a clip that is missing, cannot start or stalls still advances after the clip's
/// own length plus a grace, and ends only once.
final class SetupOpeningPlayerUIView: UIView {
    private let playerLayer = AVPlayerLayer()
    private var player: AVPlayer?
    private var endObserver: NSObjectProtocol?
    private var fallback: DispatchWorkItem?
    private var hasEnded = false
    private let fallbackDelay: TimeInterval
    var onEnded: (() -> Void)?

    init(fallbackDelay: TimeInterval = SetupOpeningPlayer.duration + SetupOpeningPlayer.stallGrace) {
        self.fallbackDelay = fallbackDelay
        super.init(frame: .zero)
        playerLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        fallback?.cancel()
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else {
            // Off screen: the opening is over or the app is tearing down. Stop the clip, stop
            // waiting on it, and take the observer with it.
            stop()
            return
        }
        guard !hasEnded, player == nil else { return }
        guard let url = Bundle.main.url(forResource: SetupOpeningPlayer.resourceName, withExtension: "mp4") else {
            end()
            return
        }
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        playerLayer.player = player
        self.player = player

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            self?.end()
        }
        let work = DispatchWorkItem { [weak self] in self?.end() }
        fallback = work
        DispatchQueue.main.asyncAfter(deadline: .now() + fallbackDelay, execute: work)
        player.play()
    }

    /// Ends the opening once: the clip's end or the fallback, whichever comes first.
    private func end() {
        guard !hasEnded else { return }
        hasEnded = true
        fallback?.cancel()
        fallback = nil
        onEnded?()
    }

    /// Drops the player along with the observer and the fallback, so a view that comes back
    /// into a window before the opening ended starts clean instead of showing a paused frame
    /// with nothing watching it.
    private func stop() {
        fallback?.cancel()
        fallback = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player?.pause()
        player = nil
        playerLayer.player = nil
    }
}
