import XCTest
import UniformTypeIdentifiers

@testable import PocketCastsDataModel
@testable import PocketCastsServer
@testable import podcasts

/// Uploaded files are not offered, so a media file handed to the app by another app
/// ("Open in Auris") must not open anything, and the app must not declare itself a
/// handler for audio or video documents. Importing podcast subscriptions from an
/// OPML / XML file is kept.
@MainActor
final class FileOpenRoutingTests: XCTestCase {
    private var navigator: RecordingNavigator!
    private var root: UIViewController!

    override func setUp() {
        super.setUp()
        navigator = RecordingNavigator()
        NavigationManager.shared.mainViewControllerDidLoad(controller: navigator)
        root = UIViewController()
    }

    override func tearDown() {
        navigator = nil
        root = nil
        super.tearDown()
    }

    /// Opening an audio file ("Open with Auris" from Files, Mail, …) no longer opens the
    /// uploads screen: uploaded files are not offered.
    func test_audioFileUrl_doesNotNavigate() {
        let delegate = AppDelegate()

        for pathExtension in ["mp3", "m4a", "wav"] {
            XCTAssertTrue(delegate.handleOpenUrl(url: fileURL(pathExtension), rootViewController: root))
        }

        XCTAssertTrue(navigator.calls.isEmpty, "an audio file must not open any screen, got \(navigator.calls)")
        XCTAssertNil(delegate.progressDialog, "an audio file is not a subscription import")
    }

    /// The video types used to land on the same uploads screen.
    func test_movieFileUrl_doesNotNavigate() {
        let delegate = AppDelegate()

        for pathExtension in ["mp4", "mov", "m4v"] {
            XCTAssertTrue(delegate.handleOpenUrl(url: fileURL(pathExtension), rootViewController: root))
        }

        XCTAssertTrue(navigator.calls.isEmpty, "a video file must not open any screen, got \(navigator.calls)")
        XCTAssertNil(delegate.progressDialog, "a video file is not a subscription import")
    }

    /// Subscription import still arrives from a file: an OPML / XML URL starts the import.
    func test_opmlFileUrl_reachesSubscriptionImport() {
        let delegate = AppDelegate()

        XCTAssertTrue(delegate.handleOpenUrl(url: fileURL("opml"), rootViewController: root))

        XCTAssertNotNil(delegate.progressDialog, "an OPML file starts the subscription import")
        XCTAssertTrue(navigator.calls.isEmpty, "importing subscriptions does not navigate")
    }

    func test_xmlFileUrl_reachesSubscriptionImport() {
        let delegate = AppDelegate()

        XCTAssertTrue(delegate.handleOpenUrl(url: fileURL("xml"), rootViewController: root))

        XCTAssertNotNil(delegate.progressDialog, "an XML file starts the subscription import")
        XCTAssertTrue(navigator.calls.isEmpty, "importing subscriptions does not navigate")
    }

    /// The document types the app advertises to iOS: no media, no Pocket Casts bundle —
    /// only the subscription list types.
    func test_documentTypes_declareOnlySubscriptionLists() throws {
        let documentTypes = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]])

        let contentTypes = documentTypes.flatMap { ($0["LSItemContentTypes"] as? [String]) ?? [] }
        let mediaTypes = contentTypes.filter { identifier in
            guard let type = UTType(identifier) else { return false }
            return type.conforms(to: .audio) || type.conforms(to: .movie)
        }
        XCTAssertTrue(mediaTypes.isEmpty, "no audio or video document type may be declared, found \(mediaTypes)")

        XCTAssertTrue(contentTypes.contains("public.XML"), "subscription import keeps the XML document type")
        XCTAssertTrue(contentTypes.contains("unofficial.opml") || contentTypes.contains("public.opml"), "subscription import keeps the OPML document type")
    }

    private func fileURL(_ pathExtension: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("file.\(pathExtension)")
    }
}

/// Records every navigation the app performs, so a test can assert none happened.
private final class RecordingNavigator: NavigationProtocol {
    private(set) var calls: [String] = []

    private func record(_ name: String = #function) {
        calls.append(name)
    }

    func navigateToPodcastList(_ animated: Bool) { record() }
    func navigateToPodcast(_ podcast: Podcast, source: PodcastScreenSource) { record() }
    func navigateToPodcastInfo(_ podcastInfo: PodcastInfo, source: PodcastScreenSource) { record() }
    func navigateTo(podcast searchResult: PodcastFolderSearchResult, source: PodcastScreenSource) { record() }
    func navigateToFolder(_ folder: Folder, popToRootViewController: Bool) { record() }
    func navigateToSuggestedFolders() { record() }
    func navigateToEpisode(_ episodeUuid: String, podcastUuid: String?, timestamp: TimeInterval?) { record() }
    func navigateToDiscover(_ animated: Bool) { record() }
    func navigateToDiscover(category: String, animated: Bool) { record() }
    func navigateToDiscover(listID: String, animated: Bool) { record() }
    func navigateToDiscoverNetworks(_ animated: Bool) { record() }
    func navigateToProfile(row: ProfileViewController.TableRow?, animated: Bool) { record() }
    func navigateToFilter(_ filter: EpisodeFilter?, animated: Bool) { record() }
    func navigateToAddFilter() { record() }
    func presentManualPlaylistsChooser(for episode: Episode, rootViewController: UIViewController?, source: String) { record() }
    func navigateToUpNext(_ animated: Bool) { record() }
    func showSubscriptionCancelledAcknowledge() { record() }
    func showSubscriptionRequired(_ upgradeRootViewController: UIViewController, source: PlusUpgradeViewSource, context: OnboardingFlow.Context?, flow: OnboardingFlow.Flow) { record() }
    func showPlusMarketingPage() { record() }
    func showSettings(row: SettingsViewController.TableRow?) { record() }
    func showSettingsAppearance(showThemeSelection: Bool) { record() }
    func showHeadphoneSettings() { record() }
    func showGeneralSettings(row: GeneralSettingsViewController.TableRow?) { record() }
    func showRedeemGuestPass(url: URL) { record() }
    func showSignUp() { record() }
    func showSupporterSignIn(podcastInfo: PodcastInfo) { record() }
    func showSupporterSignIn(bundleUuid: String) { record() }
    func showSupporterBundleDetails(bundleUuid: String?) { record() }
    func showTermsOfUse() { record() }
    func showPrivacyPolicy() { record() }
    func showWhatsNew(whatsNewInfo: WhatsNewInfo) { record() }
    func showApproveDevice(code: String?) { record() }
    func showInSafariViewController(urlString: String) { record() }
    func showEndOfYearStories() { record() }
    func dismissPresentedViewController(completion: (() -> Void)?) { record() }
    func showOnboardingFlow(flow: OnboardingFlow.Flow?, source: PlusUpgradeViewSource?) { record() }
    func showNotificationsPermissions() { record() }
}
