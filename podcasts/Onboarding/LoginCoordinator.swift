import Foundation
import PocketCastsServer
import SwiftUI
import PocketCastsDataModel
import PocketCastsUtils

class LoginCoordinator: NSObject, OnboardingModel {
    weak var navigationController: UINavigationController? = nil
    let headerImages: [LoginHeaderImage]
    var continuePurchasing: ProductInfo? = nil
    var isOnboarding: Bool = false

    private var socialLogin: SocialLogin?
    private var socialAuthProvider: SocialAuthProvider?

    private var progressAlert: ShiftyLoadingAlert?

    /// Used to determine which screen after login to show to the user
    private var newAccountCreated = false

    override init() {
        let maxCount = bundledImages.count
        let bundledImages = bundledImages

        var randomPodcasts = DataManager.shared.allPodcasts(includeUnsubscribed: true)
            // Only return items we have a cached image for
            .filter {
                ImageManager.shared.hasCachedImage(for: $0.uuid, size: .grid)
            }
            // Return a random-ish order
            .shuffled()
            // Limit to the number of bundled images we have
            .prefix(maxCount)
            // Convert the podcasts into the model, we use enumerated because we need the index to map to the placeholder
            .enumerated().map { index, item in
                LoginHeaderImage(podcast: item, imageName: nil, placeholderImageName: bundledImages[index].imageName ?? "")
            }

        // If there aren't enough podcasts in the database, then fill in the missing ones with bundled images
        if randomPodcasts.count < maxCount {
            randomPodcasts.append(contentsOf: bundledImages[randomPodcasts.count..<maxCount])
        }

        self.headerImages = randomPodcasts
    }

    func didAppear() {
        OnboardingFlow.shared.track(.setupAccountShown)
    }

    func didDismiss(type: OnboardingDismissType) {
        guard type == .swipe else { return }
        OnboardingFlow.shared.track(.setupAccountDismissed)
    }

    /// The single email path: email → 6-digit code → session. There is no
    /// separate sign-up — a first sign-in creates the account (accounts.md).
    func loginTapped() {
        socialAuthProvider = nil
        OnboardingFlow.shared.track(.setupAccountButtonTapped, properties: ["button": "sign_in"])
        let vc = OnboardingHostingViewController(rootView: AurisEmailSignInView(model: AurisEmailSignInModel(coordinator: self)).setupDefaultEnvironment())
        vc.viewModel = self
        navigationController?.pushViewController(vc, animated: true)
    }

    /// Runs the email-code sign-in through AuthenticationHelper and finishes
    /// like the social paths do (progress alert, then the sync-listen handoff).
    func signInWithEmail(email: String, code: String, completion: @escaping (Error?) -> Void) {
        guard let navigationController else {
            completion(nil)
            return
        }

        Task {
            progressAlert = SyncLoadingAlert()
            await withUnsafeContinuation { continuation in
                progressAlert?.showAlert(navigationController, hasProgress: false) {
                    continuation.resume()
                }
            }

            do {
                _ = try await AuthenticationHelper.signInWithAurisEmail(email: email, code: code)
                Analytics.track(.userSignedIn, properties: ["source": "email"])
                completion(nil)
                listenToSync()
            } catch {
                progressAlert?.hideAlert(false) {
                    completion(error)
                }
                progressAlert = nil
            }
        }
    }

    func getStartedTapped() {
        OnboardingFlow.shared.updateAnalyticsSource(.onboardingRecommendations)
        let view = InterestsView(continueCallback: { categories in
            self.interestsContinueTapped(categories: categories)
        }) {
            self.interestsContinueTapped(categories: nil)
        }
        let hostingController = OnboardingHostingViewController(rootView: view.setupDefaultEnvironment())
        hostingController.viewModel = self

        hostingController.navigationItem.backBarButtonItem = UIBarButtonItem(title: "", style: .plain, target: nil, action: nil)
        navigationController?.pushViewController(hostingController, animated: true)
    }

    func interestsContinueTapped(categories: [DiscoverCategory]?) {
        let configuration: RecommendationsViewModel.Configuration
        if let categories {
            configuration = .preselected(categories)
        } else {
            configuration = .all
        }
        let view = OnboardingRecommendationsView(coordinator: self, viewModel: RecommendationsViewModel(configuration: configuration))
        let hostingController = OnboardingHostingViewController(rootView: view.setupDefaultEnvironment())
        hostingController.viewModel = self
        hostingController.navigationItem.backBarButtonItem = UIBarButtonItem(title: "", style: .plain, target: nil, action: nil)
        navigationController?.pushViewController(hostingController, animated: true)
    }

    func recommendationsContinueTapped() {
        socialAuthProvider = nil
        let view = LoginLandingView(coordinator: self, fullScreenMode: true)
        let hostingController = LoginLandingHostingController(rootView: view.setupDefaultEnvironment())
        hostingController.viewModel = self
        navigationController?.pushViewController(hostingController, animated: true)
    }

    @objc func dismissTapped() {
        OnboardingFlow.shared.track(.setupAccountDismissed)
        navigationController?.dismiss(animated: true)
    }

    private let bundledImages: [LoginHeaderImage] = [
        .init(podcast: nil, imageName: "login-cover-1"),
        .init(podcast: nil, imageName: "login-cover-2"),
        .init(podcast: nil, imageName: "login-cover-3"),
        .init(podcast: nil, imageName: "login-cover-4"),
        .init(podcast: nil, imageName: "login-cover-5"),
        .init(podcast: nil, imageName: "login-cover-6"),
        .init(podcast: nil, imageName: "login-cover-7")
    ]

    struct LoginHeaderImage {
        let podcast: Podcast?
        let imageName: String?
        var placeholderImageName: String = ""
    }
}

// MARK: - Social Buttons
extension LoginCoordinator {
    @MainActor
    func signIn(with provider: SocialAuthProvider) {
        guard let navigationController else {
            return
        }

        socialAuthProvider = provider

        Analytics.track(.ssoStarted, properties: ["source": provider])

        socialLogin = SocialLoginFactory.provider(for: provider, from: navigationController)

        Task {
            progressAlert = SyncLoadingAlert()
            do {
                // First get token
                try await self.socialLogin?.getToken()

                // If token is returned, perform login on our servers
                await withUnsafeContinuation { continuation in
                    progressAlert?.showAlert(navigationController, hasProgress: false) {
                        continuation.resume()
                    }
                }

                let response = try await self.socialLogin?.login()
                newAccountCreated = response?.isNewAccount ?? false

                if !newAccountCreated {
                    Analytics.track(.userSignedIn, properties: ["source": provider])
                }

                if FeatureFlag.endOfYear2024.enabled || FeatureFlag.endOfYear2025.enabled {
                    NotificationCenter.postOnMainThread(notification: .userSignedIn)
                }

                listenToSync()
            } catch {
                progressAlert?.hideAlert(false) {
                    self.showError(error)
                }
            }
        }
    }
}

extension LoginCoordinator: SyncSigninDelegate {
    private func listenToSync() {
        NotificationCenter.default.addObserver(self, selector: #selector(syncCompleted), name: ServerNotifications.syncCompleted, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(syncCompleted), name: ServerNotifications.syncFailed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(syncCompleted), name: ServerNotifications.podcastRefreshFailed, object: nil)
    }

    @objc private func syncCompleted() {
         DispatchQueue.main.async {
             self.progressAlert?.hideAlert(false)
             self.progressAlert = nil

             if self.newAccountCreated {
                 self.handleAccountCreated()
             } else {
                 self.signingProcessCompleted()
             }
         }
     }

    func signingProcessCompleted() {
        // Due to connection issues this might be called even if the user didn't actually
        // signed in. So we make sure the user is actually logged in.
        guard SyncManager.isUserLoggedIn() else {
            return
        }

        // Plus is not offered in Auris (accounts plan): a completed sign-in
        // simply proceeds — there is no upsell stop.
        handleDismiss()
    }

    func handleAccountCreated() {
        var properties: [String: Any] = ["source": socialAuthProvider ?? "email", "flow": OnboardingFlow.shared.currentFlow]
        if let originSource = OnboardingFlow.shared.originSource {
            properties["flow_source"] = originSource.rawValue
        }
        Analytics.track(.userAccountCreated, properties: properties)
        OnboardingFlow.shared.markAccountCreated()
        OnboardingFlow.shared.accountCreated?(true)
        if OnboardingFlow.shared.currentFlow.shouldDismiss {
            handleDismiss()
            return
        }

        handleDismiss()
    }

    private func handleDismiss() {
        let afterDismiss: () -> Void = {
            DispatchQueue.main.async {
                OnboardingFlow.shared.reset()
                // accounts.md "Terms acceptance": signing in to an existing
                // account on older terms shows the notice right after.
                if let root = UIApplication.shared.connectedScenes
                    .compactMap({ ($0 as? UIWindowScene)?.keyWindow?.rootViewController })
                    .first {
                    TermsNoticePresenter.presentIfNeeded(from: root.topMostPresentedOrSelf())
                }
            }
        }
        if OnboardingFlow.shared.currentFlow == .promoCode {
            navigationController?.popToRootViewController(animated: true)
            afterDismiss()
        } else {
            navigationController?.dismiss(animated: true, completion: afterDismiss)
        }
    }

    func showError(_ error: Error) {
        guard (error as? SocialLoginError) != .canceled else {
            return
        }

        Analytics.track(.userSignInFailed, properties: ["source": socialAuthProvider ?? "password", "error_code": (error as NSError).code])
        SJUIUtils.showAlert(title: L10n.accountSsoFailed, message: nil, from: navigationController)
    }

}

// MARK: - Helpers

extension LoginCoordinator {
    static func make(in navigationController: UINavigationController? = nil, continuePurchasing: ProductInfo? = nil, isOnboarding: Bool = false, traitCollection: UITraitCollection) -> UIViewController {
        let coordinator = LoginCoordinator()
        coordinator.continuePurchasing = continuePurchasing
        coordinator.isOnboarding = isOnboarding

        let controller: UIViewController

        if isOnboarding {
            let view = IntroCarouselView(coordinator: coordinator)
                .setupDefaultEnvironment()
            let hostingController = IntroCarouselHostingController(rootView: view)
            controller = hostingController
        } else {
            let view = LoginLandingView(coordinator: coordinator, fullScreenMode: true)
            let hostingController = LoginLandingHostingController(rootView: view.setupDefaultEnvironment())
            hostingController.viewModel = coordinator
            controller = hostingController
        }

        let navController = navigationController ?? UINavigationController(rootViewController: controller)
        navController.modalPresentationStyle = traitCollection.horizontalSizeClass == .regular && traitCollection.verticalSizeClass == .regular ? .formSheet : .fullScreen
        coordinator.navigationController = navController

        return (navigationController == nil) ? navController : controller
    }
}
