import UIKit

/// Presents the sign-in sheet for signed-out questions — and never stacks a
/// second one (reviewer, part 4 round 2): a user who asks twice, or asks while
/// already inside the sheet, must come back to exactly one sheet.
final class SignInSheetPresenter {
    /// The sheet THIS presenter last put up. A dismissed sheet loses its
    /// `presentingViewController`, which is exactly the "no longer up" signal;
    /// `weak` covers the sheet being torn down entirely.
    private weak var presentedSheet: UIViewController?
    private let rootProvider: () -> UIViewController?
    private let unmodifiedRootProvider: () -> UIViewController?
    private let makeSheet: (UITraitCollection) -> UIViewController

    /// - Parameters:
    ///   - rootProvider: the topmost controller to present over (SceneHelper.rootViewController()).
    ///   - unmodifiedRootProvider: the window root WITHOUT the topmost presented controller, so a
    ///     sheet opened elsewhere (podcast page, onboarding) can still be detected by walking its
    ///     navigation stack.
    ///   - makeSheet: builds the sign-in sheet (LoginCoordinator.make), injectable for tests.
    init(rootProvider: @escaping () -> UIViewController? = { @MainActor in SceneHelper.rootViewController() },
         unmodifiedRootProvider: @escaping () -> UIViewController? = { @MainActor in SceneHelper.rootViewController(includeTopMost: false) },
         makeSheet: @escaping (UITraitCollection) -> UIViewController = { LoginCoordinator.make(traitCollection: $0) }) {
        self.rootProvider = rootProvider
        self.unmodifiedRootProvider = unmodifiedRootProvider
        self.makeSheet = makeSheet
    }

    /// Main actor: reads SceneHelper and presents UIKit controllers; the sink's
    /// onSignInRequired hook fires on the main actor, so this is always reached there.
    @MainActor
    func presentSignInSheet() {
        guard let top = rootProvider() else { return }
        // Our own sheet is still up — on ANY of its screens (the user may have
        // pushed through to the email form), so the whole presented navigation
        // controller is the unit, not the landing screen alone.
        if let sheet = presentedSheet, sheet.presentingViewController != nil { return }
        // A sheet someone else opened that carries the login landing: never add
        // a second sign-in surface next to it.
        if let root = unmodifiedRootProvider(), loginLandingPresented(from: root) { return }
        let sheet = makeSheet(top.traitCollection)
        top.present(sheet, animated: true)
        presentedSheet = sheet
    }

    /// Walks every presented controller from `root` and looks inside each
    /// presented navigation controller's stack for the login landing screen.
    /// Type-name prefix match because `LoginCoordinator.make` wraps the landing
    /// view through `setupDefaultEnvironment()`'s opaque `some View`, so the
    /// exact generic argument of the hosting controller is not nameable.
    @MainActor
    private func loginLandingPresented(from root: UIViewController) -> Bool {
        var current: UIViewController? = root
        while let vc = current {
            if let nav = vc.presentedViewController as? UINavigationController,
               nav.viewControllers.contains(where: { String(describing: type(of: $0)).hasPrefix("LoginLandingHostingController") }) {
                return true
            }
            current = vc.presentedViewController
        }
        return false
    }
}
