import SwiftUI
import AVFoundation

/// The opening: `auris.mp4` edge to edge, once, no buttons, advancing to step 1 on its own.
/// With reduce motion on, the still lockup shows for the same beat instead.
struct SetupOpeningView: View {
    let finish: () -> Void

    @State private var playVideo = false
    @State private var stillShown = false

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
    static let resourceName = "onboarding-opening"

    let onEnded: () -> Void

    func makeUIView(context: Context) -> SetupOpeningPlayerUIView {
        let view = SetupOpeningPlayerUIView()
        view.onEnded = onEnded
        return view
    }

    func updateUIView(_ uiView: SetupOpeningPlayerUIView, context: Context) {}
}

final class SetupOpeningPlayerUIView: UIView {
    private let playerLayer = AVPlayerLayer()
    private var player: AVPlayer?
    var onEnded: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        playerLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, player == nil else { return }
        guard let url = Bundle.main.url(forResource: SetupOpeningPlayer.resourceName, withExtension: "mp4") else {
            onEnded?()
            return
        }
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        playerLayer.player = player
        self.player = player

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(ended),
            name: .AVPlayerItemDidPlayToEndTime,
            object: item
        )
        player.play()
    }

    @objc private func ended() {
        onEnded?()
    }
}