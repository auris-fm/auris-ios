import SwiftUI

fileprivate extension String {
    func wrapInSmartQuotes() -> String {
        let leftSmartQuote = "\u{201C}"  // Left double quotation mark
        let rightSmartQuote = "\u{201D}" // Right double quotation mark
        return "\(leftSmartQuote)\(self)\(rightSmartQuote)"
    }
}

class IntroCarouselHostingController<Content>: OnboardingHostingViewController<Content> where Content: View {
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.navigationBar.isHidden = true
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)

        if let coordinator = navigationController?.transitionCoordinator {
            navigationController?.navigationBar.isHidden = false

            // Hide navigation items initially
            setNavigationItemsAlpha(0.0)

            // Animate navigation items in sync with transition
            coordinator.animate(alongsideTransition: { _ in
                self.setNavigationItemsAlpha(1.0)
            }, completion: nil)
        } else {
            // Fallback for non-interactive transitions
            navigationController?.navigationBar.isHidden = false
        }
    }

    private func setNavigationItemsAlpha(_ alpha: CGFloat) {
        if let destinationVC = navigationController?.topViewController, destinationVC != self {
            destinationVC.navigationItem.leftBarButtonItem?.customView?.alpha = alpha
            destinationVC.navigationItem.rightBarButtonItem?.customView?.alpha = alpha
            destinationVC.navigationItem.titleView?.alpha = alpha
            if !LiquidGlass.isEnabled, let navigationBar = destinationVC.navigationController?.navigationBar {
                let navigationBarAppearance = UINavigationBarAppearance()
                navigationBarAppearance.configureWithOpaqueBackground()
                navigationBarAppearance.shadowColor = nil
                navigationBarAppearance.backgroundColor = AppTheme.colorForStyle(.primaryUi01)
                navigationBar.standardAppearance = navigationBarAppearance
                navigationBar.compactAppearance = navigationBarAppearance
                navigationBar.scrollEdgeAppearance = navigationBarAppearance
            }
        }
    }
}

struct IntroCarouselView: View {
    @EnvironmentObject var theme: Theme
    let coordinator: LoginCoordinator
    @StateObject private var voiceOffer = VoiceLanguageOfferModel()

    var body: some View {
        VStack(spacing: 36) {
            VoiceReadyLine()
            ConversationCardView()
            VoiceLanguageOfferView(model: voiceOffer)

            VStack(spacing: 16) {
                Button(L10n.eacInformationalViewModalGetStartedButton) {
                    OnboardingFlow.shared.track(.onboardingGetStarted)
                    coordinator.getStartedTapped()
                }
                .buttonStyle(RoundedButtonStyle(theme: theme))

                Button(L10n.accountLogin) {
                    coordinator.loginTapped()
                }
                .foregroundColor(theme.primaryText01)
                .applyButtonFont(maxContentSizeCategory: .accessibilityMedium)
            }
            .padding(.horizontal, 15)
            .padding(.bottom, 10)
        }
        .modifier(DefaultThemeSettings())
        .onAppear {
            OnboardingFlow.shared.track(.onboardingCarouselShown)
        }
    }
}
