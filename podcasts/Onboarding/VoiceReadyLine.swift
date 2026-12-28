import Combine
import UIKit

/// One line of "what is happening with the models download", for the small
/// "Getting voice ready · N%" line the onboarding spec puts in the app after setup. Pure:
/// the state in, the line out — `nil` means there is nothing to wait for and the line is
/// hidden entirely.
enum VoiceReadyLineContent {
    static func text(state: ModelDownloadScheduler.State, percent: Int, voiceLanguage: String?) -> String? {
        switch state {
        case .downloading:
            return L10n.onboardingGettingVoiceReady(percent)
        case .needsFreeSpace(let needed):
            return L10n.onboardingNeedsFreeSpace(ByteCountFormatter.string(fromByteCount: Int64(needed), countStyle: .file))
        case .failed:
            // An unsupported-language phone has no plan (nil by design), so nothing has
            // failed. Any supported language's failed plan is real and shown — whether the
            // language came from the offer's choice or from the phone itself, which is the
            // common case: the launch plan runs without the offer ever having been used.
            return voiceLanguage == nil ? nil : L10n.onboardingDownloadFailed
        case .idle, .ready:
            return nil
        }
    }
}

/// Hosts that line over the app's bottom chrome and removes itself when there is nothing to
/// say. Owns the `OnboardingDownloadStatus` subscription, so a download finishing after
/// setup simply makes the line go away.
///
/// The line is pinned to the container's own bottom edge, lifted by the height the bottom
/// chrome takes up — never to the tab bar's or the mini player's view. Neither view is in the
/// container on every layout (the mini player is a tab accessory on iOS 26; the tab bar floats
/// at the top on iPad regular width), and a constraint against a view outside the hierarchy
/// throws.
@MainActor
final class VoiceReadyLineController {
    /// The gap between the line and the chrome below it.
    static let gap: CGFloat = 4

    private let label = UILabel()
    private let status: OnboardingDownloadStatus
    /// The phone's effective voice language, or nil when voice does not support it. A failure
    /// is only real when this is non-nil — the launch plan runs from the phone's own language
    /// without the offer ever having been used.
    private let voiceLanguage: () -> String?
    private var subscription: AnyCancellable?
    private var chromeChanges: AnyCancellable?
    private var languageChanges: AnyCancellable?
    private weak var containerView: UIView?
    /// How far the bottom chrome reaches up from the container's bottom edge, asked again
    /// whenever the mini player or the tab bar may have moved.
    private var bottomInset: (() -> CGFloat)?
    private var bottomPin: NSLayoutConstraint?

    init(status: OnboardingDownloadStatus = .shared,
         chosenVoiceLanguage: @escaping () -> String? = { OnboardingVoiceLanguageStore.shared.chosenVoiceLanguage }) {
        self.status = status
        self.voiceLanguage = {
            let language = VoiceLanguages.current(chosenVoiceLanguage: chosenVoiceLanguage())
            return VoiceLanguages.isSupported(language) ? language : nil
        }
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
    /// lifted by `bottomInset` — the height of the tab bar and the mini player, whichever
    /// reaches higher — and re-placed when either one comes or goes.
    func start(in containerView: UIView, bottomInset: @escaping () -> CGFloat) {
        self.containerView = containerView
        self.bottomInset = bottomInset
        subscription = status.$state
            .combineLatest(status.$percent)
            .receive(on: RunLoop.main)
            .sink { [weak self] state, percent in
                guard let self else { return }
                update(state: state, percent: percent, voiceLanguage: voiceLanguage())
            }
        chromeChanges = NotificationCenter.default.publisher(for: Constants.Notifications.miniPlayerDidAppear)
            .merge(with: NotificationCenter.default.publisher(for: Constants.Notifications.miniPlayerDidDisappear))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.place() }
        languageChanges = NotificationCenter.default.publisher(for: .onboardingVoiceLanguageChosen)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
        refresh()
    }

    /// Re-reads the facts the line depends on: the download state, the chosen voice language
    /// (it decides whether a failure is shown at all, and a choice can arrive while the state
    /// stays `.failed`), and the height of the bottom chrome.
    func refresh() {
        update(state: status.state, percent: status.percent, voiceLanguage: voiceLanguage())
        place()
    }

    func update(state: ModelDownloadScheduler.State, percent: Int, voiceLanguage: String?) {
        guard containerView != nil else { return }
        guard let text = VoiceReadyLineContent.text(state: state, percent: percent, voiceLanguage: voiceLanguage) else {
            label.removeFromSuperview()
            return
        }
        label.text = text
        if label.superview == nil {
            addToContainer()
        }
    }

    private func addToContainer() {
        guard let containerView else { return }
        containerView.addSubview(label)
        label.translatesAutoresizingMaskIntoConstraints = false
        let pin = label.bottomAnchor.constraint(equalTo: containerView.bottomAnchor)
        bottomPin = pin
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: containerView.centerXAnchor),
            pin
        ])
        place()
    }

    /// Moves the line to sit just above the bottom chrome: its height plus the gap. Called
    /// where the mini player or the tab bar moves, and from the container's layout pass — it
    /// only changes a constraint constant, never the view hierarchy, so it is safe in layout.
    func place() {
        let constant = -((bottomInset?() ?? 0) + Self.gap)
        guard let bottomPin, bottomPin.constant != constant else { return }
        bottomPin.constant = constant
    }
}
