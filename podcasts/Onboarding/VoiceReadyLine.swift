import Combine
import UIKit

/// One line of "what is happening with the models download", for the small
/// "Getting voice ready · N%" line the onboarding spec puts in the app after setup. Pure:
/// the state in, the line out — `nil` means there is nothing to wait for and the line is
/// hidden entirely.
enum VoiceReadyLineContent {
    static func text(state: ModelDownloadScheduler.State, percent: Int, chosenVoiceLanguage: String?) -> String? {
        switch state {
        case .downloading:
            return L10n.onboardingGettingVoiceReady(percent)
        case .needsFreeSpace(let needed):
            return L10n.onboardingNeedsFreeSpace(ByteCountFormatter.string(fromByteCount: Int64(needed), countStyle: .file))
        case .failed:
            // On an unsupported-language phone nothing has failed: no language has been
            // picked yet (the launch plan is nil by design). A chosen language's plan that
            // failed is a real failure and is shown.
            return chosenVoiceLanguage == nil ? nil : L10n.onboardingDownloadFailed
        case .idle, .ready:
            return nil
        }
    }
}

/// Hosts that line over the tab bar, above the mini player when one is up, and removes
/// itself when there is nothing to say. Owns the `OnboardingDownloadStatus` subscription,
/// so a download finishing after setup simply makes the line go away.
@MainActor
final class VoiceReadyLineController {
    private let label = UILabel()
    private var subscription: AnyCancellable?
    private weak var containerView: UIView?
    /// The mini player's view when it is on screen: the line sits above it, not on it.
    private weak var bottomAnchorView: UIView?

    init() {
        label.font = .preferredFont(forTextStyle: .caption1)
        label.adjustsFontForContentSizeCategory = true
        label.textAlignment = .center
        label.numberOfLines = 1
        label.textColor = ThemeColor.primaryText02()
    }

    /// The line is tinted with the secondary text colour, so a theme change repaints it.
    func themeDidChange() {
        label.textColor = ThemeColor.primaryText02()
    }

    /// Starts following the shared download status inside `containerView`, with the line
    /// pinned above `bottomAnchorView` (the mini player, or the tab bar without one).
    func start(in containerView: UIView, above bottomAnchorView: UIView) {
        self.containerView = containerView
        self.bottomAnchorView = bottomAnchorView
        subscription = OnboardingDownloadStatus.shared.$state
            .combineLatest(OnboardingDownloadStatus.shared.$percent)
            .receive(on: RunLoop.main)
            .sink { [weak self] state, percent in
                self?.update(state: state, percent: percent, chosenVoiceLanguage: OnboardingVoiceLanguageStore.shared.chosenVoiceLanguage)
            }
        update(
            state: OnboardingDownloadStatus.shared.state,
            percent: OnboardingDownloadStatus.shared.percent,
            chosenVoiceLanguage: OnboardingVoiceLanguageStore.shared.chosenVoiceLanguage
        )
    }

    func update(state: ModelDownloadScheduler.State, percent: Int, chosenVoiceLanguage: String?) {
        guard let containerView, let bottomAnchorView else { return }
        guard let text = VoiceReadyLineContent.text(state: state, percent: percent, chosenVoiceLanguage: chosenVoiceLanguage) else {
            label.removeFromSuperview()
            return
        }
        label.text = text
        if label.superview == nil {
            containerView.addSubview(label)
            label.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: containerView.centerXAnchor),
                label.bottomAnchor.constraint(equalTo: bottomAnchorView.topAnchor, constant: -4)
            ])
        }
    }
}
