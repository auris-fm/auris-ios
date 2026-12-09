import UIKit

@testable import PocketCastsDataModel

@objc(TestingAppDelegate)
final class TestingAppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // TEST HOST SETUP: install an EMPTY store before anything can construct an app
        // singleton. The simulator container carries whatever a manual app launch left behind
        // (subscribed podcasts, a persisted play queue); restoring it would make suites that
        // touch `PlaybackManager.shared` inherit a real episode, whose now-playing artwork
        // resolution reaches the real network mid-suite. An empty store also gives every suite
        // a deterministic starting library (pinned by `TestHostLaunchControls`).
        // NOTE: the assignment below first runs `DataManager.shared`'s LAZY INITIALIZER, which
        // opens the container's real database once; it is replaced immediately and never read
        // for library state. The container DB is touched, but nothing is restored from it.
        let store = DataManager.newTestDataManager()
        DataManager.shared = store
        // NOTE: the snapshot constructs `PlaybackManager.shared` here at HOST LAUNCH, where
        // suites previously created it lazily on first use - a deliberate change in test-host
        // init order; the full-suite run shows it benign.
        TestHostLaunchControls.launchSnapshot = TestHostLaunchControls.captureLaunchSnapshot(hostStore: store)

        // Uses a private API to ensure that `configurationForConnecting` is called thus
        // using TestingSceneDelegate when running unit tests.
        for sceneSession in application.openSessions {
            application.perform(Selector(("_removeSessionFromSessionSet:")), with: sceneSession)
        }

        return true
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let sceneConfiguration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        sceneConfiguration.delegateClass = TestingSceneDelegate.self
        sceneConfiguration.storyboard = nil

        return sceneConfiguration
    }
}
