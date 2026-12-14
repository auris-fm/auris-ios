import UIKit
import XCTest
@testable import podcasts

/// Regression lock for the sign-in sheet stacking fix (reviewer, part 4 round 2):
/// present, push a second screen INSIDE the sheet, fire again — exactly one sheet.
/// The red evidence is the reviewer's round-1 analysis: the previous inline walk
/// started at the already-topmost controller and never saw past it, so a user on
/// the email screen got a second sheet.
///
/// Presentation is REAL UIKit: each test puts its root in its own key window, so
/// `present`/`dismiss` bookkeeping (presentingViewController nil-out) behaves
/// exactly as in the app.
@MainActor
final class SignInSheetPresenterTests: XCTestCase {
    private final class SheetBook {
        var sheets: [UINavigationController] = []
        var last: UINavigationController? { sheets.last }
    }

    /// Stands in for the login landing hosting controller by NAME only: the
    /// presenter matches on the class-name prefix, so the stub's own name is the trick.
    private final class LoginLandingHostingControllerStub: UIViewController {}

    private final class Harness {
        let window: UIWindow
        let book = SheetBook()
        var builtPlain = 0

        init() {
            window = UIWindow(frame: UIScreen.main.bounds)
            let root = UIViewController()
            window.rootViewController = root
            window.makeKeyAndVisible()
        }

        func makePresenter() -> (SignInSheetPresenter, UIViewController) {
            let root = window.rootViewController!
            let presenter = SignInSheetPresenter(
                rootProvider: { [weak root] in root },
                unmodifiedRootProvider: { [weak root] in root },
                makeSheet: { [weak self] _ in
                    let nav = UINavigationController(rootViewController: UIViewController())
                    self?.book.sheets.append(nav)
                    return nav
                }
            )
            return (presenter, root)
        }

        func makeCountingPresenter() -> SignInSheetPresenter {
            let root = window.rootViewController!
            return SignInSheetPresenter(
                rootProvider: { [weak root] in root },
                unmodifiedRootProvider: { [weak root] in root },
                makeSheet: { [weak self] _ in
                    self?.builtPlain += 1
                    return UIViewController()
                }
            )
        }

        func tearDown() {
            window.isHidden = true
        }
    }

    private var harness: Harness?

    override func tearDown() {
        harness?.tearDown()
        harness = nil
        super.tearDown()
    }

    func test_secondCallWhileSheetIsUpDoesNotStack() {
        harness = Harness()
        let (presenter, root) = harness!.makePresenter()
        presenter.presentSignInSheet()
        XCTAssertTrue(root.presentedViewController != nil, "the first fire presents the sheet")
        let sheet = harness!.book.last!
        XCTAssertTrue(sheet.presentingViewController != nil, "the sheet is presented")

        // The user has pushed to the email screen inside the sheet — the landing
        // is no longer on top.
        sheet.pushViewController(UIViewController(), animated: false)

        presenter.presentSignInSheet()
        XCTAssertEqual(harness!.book.sheets.count, 1, "a second fire while the sheet is up must not present a second sheet")
        XCTAssertTrue(root.presentedViewController === sheet, "the ORIGINAL sheet stays up")
    }

    /// UIKit finishes even an unanimated dismissal on a later main-queue turn, so the
    /// test waits for the completion before re-firing — the same timing a real user's
    /// next question always has.
    func test_callAfterTheSheetWasDismissedPresentsAgain() async {
        harness = Harness()
        let (presenter, root) = harness!.makePresenter()
        presenter.presentSignInSheet()
        let sheet = harness!.book.last!
        // The user closes the sheet: UIKit nils presentingViewController on dismissal.
        await withCheckedContinuation { cont in
            sheet.dismiss(animated: false) { cont.resume() }
        }
        presenter.presentSignInSheet()
        XCTAssertEqual(harness!.book.sheets.count, 2, "after a dismissal a new question presents a fresh sheet")
        XCTAssertTrue(root.presentedViewController === harness!.book.sheets.last, "the fresh sheet is the one up")
    }

    func test_sheetOpenedElsewhereWithTheLandingInsideBlocksAPresent() {
        harness = Harness()
        let root = harness!.window.rootViewController!
        // Someone else (podcast page) already presented a nav whose stack contains
        // the login landing hosting controller.
        let foreign = UINavigationController(rootViewController: UIViewController())
        foreign.viewControllers.append(LoginLandingHostingControllerStub())
        root.present(foreign, animated: false)
        let presenter = harness!.makeCountingPresenter()
        presenter.presentSignInSheet()
        XCTAssertEqual(harness!.builtPlain, 0, "a foreign sign-in sheet must not cause a second one")
    }
}
