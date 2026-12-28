import AppIntents
import AutomatticRemoteLogging
import BackgroundTasks
import Combine
import Firebase
import Foundation
import PocketCastsDataModel
import PocketCastsServer
import PocketCastsUtils
import Sentry

class AppDelegate: UIResponder, UIApplicationDelegate {
    private static let initialRefreshDelay = 1.second
    private static let minTimeBetweenRefreshes = 5.minutes

    private let shortcutManager = ShortcutManager()
    private let badgeHelper = BadgeHelper()

    @objc var backgroundSessionCompletionHandler: (() -> Void)?

    var window: UIWindow?
    var progressDialog: ShiftyLoadingAlert?
    var modalController: UINavigationController?

    lazy var appLifecycleAnalytics = AppLifecycleAnalytics()

    private var backgroundSignOutListener: BackgroundSignOutListener?
    private(set) var appInstallState: AppLifecycleAnalytics.AppInstallState?

    lazy var whatsNew = WhatsNew()

    private var voiceControlService: VoiceControlService?

    // MARK: - App Lifecycle

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        ImageManager.readDisplayScale()
        ImageManager.setUpMemoryStorage()

        #if STAGING
        // The staging build's log uploader, on from launch (debug-log-upload.md). A release build
        // does not compile this, so it has no uploader at all.
        DebugLogUpload.start()
        #endif

        // The alternate app icons were removed: anyone who picked one falls back to the
        // default icon on their next foreground launch (the system shows its own
        // confirmation alert). Background launches can be refused, so the attempt is
        // retried on every launch until it succeeds; the completion logs the outcome.
        if UIApplication.shared.alternateIconName != nil {
            UIApplication.shared.setAlternateIconName(nil) { error in
                if let error {
                    FileLog.shared.addMessage("resetting removed alternate app icon failed: \(error)")
                } else {
                    FileLog.shared.addMessage("reset removed alternate app icon to default")
                }
            }
        }

        #if DEBUG
        QALaunchHooks.prepareForLaunch()
        #endif

        configureFirebase()
        #if DEBUG
        AsrIntentBenchmarkHarness.runIfRequested()
        // not here: the acceptance run is started after the normal defaults/migrations phase, because
        // that phase can clear the keychain (measured: `checkDefaults v5Run clearTokensFromKeyChain`
        // runs during launch). Starting the run first let initialization clear the session underneath
        // it. It is deferred to the end of launch instead.
        #endif

        // Optional prefetch hint on playback start (edge-particle Item 5).
        // Off by default: the worker-side handler ships separately (Item 6) and
        // prefetch is never required for a turn to work.
        if FeatureFlag.cloudContextPrefetch.enabled {
            CloudPrefetchHook.shared.start()
        }

        setupSecrets()
        // The background model download starts on the launch path, not from voice arming.
        startOnboardingModelDownload()
        addAnalyticsObservers()
        setupAnalytics()

        DataManager.logger = SentryLogger()
        ServerConfig.shared.errorLogger = SentryLogger()

        appInstallState = appLifecycleAnalytics.checkApplicationInstalledOrUpgraded()

        if let appInstallState {
            switch appInstallState {
            case .updated:
                Settings.shouldShowNewFilterTip = false
                Settings.shouldShowNewFilterTipInCreationView = false
            case .installed:
                //Never show the podcast feed reload tooltip for fresh install
                Settings.shouldShowPodcastFeeReloadTip = false
                Settings.shouldShowPodcastViewChangesTip = false
                Settings.shouldShowRecentlyPlayedSortingTip = false
                Settings.shouldShowUpNextSortDurationTip = false
                Settings.shouldShowPlaylistsOnboarding = false
                // Anchor the EAC cadence on fresh install so the modal waits a full interval before
                // its first show (existing users updating leave it nil and see it immediately).
                Settings.encourageAccountCreationReferenceDate = Date()
                WhatsNewManager.shared.startFeed()
            case .sameVersion:
                break
            }
        }

        let defaults = UserDefaults.standard

        // check to see that this app has a unique ID, if not create one
        let uniqueId = defaults.string(forKey: Constants.UserDefaults.appId)
        if uniqueId?.count ?? 0 < 1 {
            let uuid = UUID().uuidString
            defaults.set(uuid, forKey: Constants.UserDefaults.appId)
        }

        GoogleCastManager.shared.setup()

        setupRoutes()
        PocketCastsAppShortcutsProvider.updateAppShortcutParameters()

        if Settings.shouldResultEndOfYearSyncStatus {
            Settings.setHasSyncedEpisodesForPlayback(false, year: 2025)
            Settings.setHasSyncedEpisodesForPlaybackAsPlusUser(false, year: 2025)
            Settings.shouldResultEndOfYearSyncStatus = false
        }


        NotificationsHelper.shared.register(checkToken: false)

        DispatchQueue.global().async { [weak self] in
            guard let self else {
                return
            }

            ServerConfig.shared.syncDelegate = ServerSyncManager.shared
            ServerConfig.shared.playbackDelegate = PlaybackManager.shared
            checkDefaults()

            #if DEBUG
            // STARTED after the defaults/migrations phase (which can clear the keychain), so
            // initialization cannot clear the scratch session out from under the run.
            runScratchAcceptanceIfRequested()
            #endif

            logActiveDownloadTasks()
            logStaleDownloads()
            postLaunchSetup()
            checkIfRestoreCleanupRequired()

            ImageManager.shared.removeUnrequestedPodcastImages()
            ImageManager.shared.updatePodcastImagesIfRequired()
            WidgetHelper.shared.cleanupAppGroupImages()
            SiriShortcutsManager.shared.setup()

            DownloadManager.shared.startAllQueued()

            if FeatureFlag.enableLocalizationHeaders.enabled {
                LocalizationHelper.provider = InternationalizationProvider(userRegion: Settings.userRegion())
            }

            #if DEBUG
            QALaunchHooks.runIfRequested()
            #endif
        }

        badgeHelper.setup()
        WatchManager.shared.setup()
        shortcutManager.listenForShortcutChanges()

        setupBackgroundRefresh()

        IAPHelper.shared.setup(hasSubscription: SubscriptionHelper.hasActiveSubscription())

        setupSignOutListener()

        // Pocket Casts sessions are not compatible with Auris accounts: a
        // session stored by an earlier build is discarded once, and the app
        // starts signed out (local data stays).
        SyncManager.discardLegacySessionIfNeeded()

        if FeatureFlag.earlyReloadSubscriptionStatus.enabled,
           SyncManager.isUserLoggedIn(),
           appInstallState == .updated {
            ApiServerHandler.shared.retrieveSubscriptionStatus()
            FileLog.shared.addMessage("Reload subscription status early as the app updated")
        }

        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        #if STAGING
        // The timer will not get another tick, so the queued lines go out now. The send
        // must not be suspended mid-flight, so it runs under a background-task assertion.
        // Both the send finishing and expiration end the assertion — an unended one gets the
        // app terminated. Both paths run on the main thread (the completion hops back to
        // MainActor, UIKit calls the expiration handler there), so only one ends it.
        var assertion = UIBackgroundTaskIdentifier.invalid
        let endAssertion = { [weak application] in
            guard let application, assertion != .invalid else { return }
            application.endBackgroundTask(assertion)
            assertion = .invalid
        }
        assertion = application.beginBackgroundTask(expirationHandler: endAssertion)
        DebugLogUpload.flushForBackground(completion: endAssertion)
        #endif

        handleEnterBackground()
    }

    func handleEnterBackground() {
        scheduleNextBackgroundRefresh()
        FileLog.shared.forceFlush()

        UserDefaults.standard.set(Date(), forKey: Constants.UserDefaults.lastAppCloseDate)
        badgeHelper.updateBadge()

        appLifecycleAnalytics.didEnterBackground()
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        handleBecomeActive()
    }

    func handleBecomeActive() {
        setupSignOutListener()
        appLifecycleAnalytics.didBecomeActive()

        if FeatureFlag.whatsNewFeed.enabled {
            WhatsNewManager.shared.refreshIfNeeded()
        }

        // give the network a few seconds to come up before refreshing, also only refresh if the last refresh was more than 5 minutes ago
        let lastUpdateTime = ServerSettings.lastRefreshEndTime()
        if DateUtil.hasEnoughTimePassed(since: lastUpdateTime, time: AppDelegate.minTimeBetweenRefreshes) {
            Timer.scheduledTimer(withTimeInterval: AppDelegate.initialRefreshDelay, repeats: false, block: { _ in
                RefreshManager.shared.refreshPodcasts()
            })
        } else {
            DispatchQueue.global(qos: .userInitiated).async {
                PodcastManager.shared.checkForPendingAndAutoDownloads()
                UserEpisodeManager.checkForPendingUploads()
            }
        }
        PlaybackManager.shared.updateIdleTimer()
        PlaybackManager.shared.reconcileSleepTimerLiveActivity()

        setupVoiceControlIfNeeded()
        FileLog.shared.forceFlush()
    }

    /// Voice Sharing's sign-out wiring happens HERE, at the app's own composition point, using the
    /// notification center the rest of the app observes (SyncManager posts
    /// `.serverUserWillBeSignedOut` to `.default`). Exposed as an internal method taking the center as a
    /// parameter so a test can drive the transition through this production setup path rather than
    /// calling the coordinator's installer directly — a manual installer call proves nothing about
    /// whether the application actually subscribed.
    func setupVoiceSharingIdentityInvalidation(
        onNotificationCenter center: NotificationCenter = .default,
        coordinator: VoiceSharingCoordinator = .shared
    ) {
        _ = coordinator.installIdentityInvalidation(onNotificationCenter: center)
    }

    private func setupVoiceControlIfNeeded() {
        setupVoiceSharingIdentityInvalidation()
        if voiceControlService == nil {
            if let service = VoiceControlAssembly().buildVoiceControlService(ttsEngine: AVSpeechTtsEngine()) {
                voiceControlService = service
                VoiceControlService.shared = service
                NotificationCenter.default.post(name: .voiceControlServiceDidAppear, object: nil)
            } else {
                FileLog.shared.addMessage("[VoicePipeline] Assembly could not build service (unsupported locale or wake-word manifest/models not ready)")
            }
        }
        voiceControlService?.startIfAllowed()
        if voiceControlObserver == nil {
            voiceControlObserver = NotificationCenter.default.addObserver(
                forName: .onboardingVoiceLanguageChosen, object: nil, queue: .main
            ) { [weak self] _ in
                self?.setupVoiceControlIfNeeded()
            }
        }
    }

    private var voiceControlObserver: NSObjectProtocol?

    /// SCRATCH acceptance operator entry.
    ///
    /// Disabled by default: it runs only when the app is launched with the explicit scratch argument,
    /// and it is restricted to the controlled acceptance protocol. It calls the production-factory
    /// acceptance path and writes only the allowlisted export (request id, conversation id, response
    /// text, terminal, verdict) to a dedicated file in the app container, which the external runner
    /// reads. It never logs general traffic and never reads a credential.
    ///
    /// xcrun simctl launch <device> fm.auris --scratch-acceptance <nonce>
    static let scratchAcceptanceArgument = "--scratch-acceptance"
    static let scratchAcceptanceExportName = "scratch-acceptance-export.json"

    private func runScratchAcceptanceIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        guard let flagIndex = args.firstIndex(of: Self.scratchAcceptanceArgument),
              flagIndex + 1 < args.count else { return }
        let nonce = args[flagIndex + 1]
        let url = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Documents")
            .appendingPathComponent(Self.scratchAcceptanceExportName)
        // A STALE export must not survive A NEW run. The previous run's file is removed before the
        // turns start, so a run that is interrupted or crashes cannot leave an older result that the
        // runner would read as this run's outcome.
        //
        // THE removal is required, not best-effort: `try?` would log success even when the stale file
        // survived, which is the very defect this guards. A not-found error is expected and fine; any
        // OTHER failure means a stale file may still be present, so the run REFUSES to proceed and
        // writes no export at all.
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
            // Expected: there was no prior export. THE domain is checked too: matching the code alone
            // would treat any other domain's error with the same numeric code as a not-found, and the
            // run would proceed believing no stale file exists.
        } catch {
            FileLog.shared.addMessage("[ScratchAcceptance] refusing to run: prior export could not be removed (\(error.localizedDescription))")
            return
        }
        FileLog.shared.addMessage("[ScratchAcceptance] starting (nonce length \(nonce.count)); prior export cleared")
        Task { @MainActor in
            let export = await VoiceControlAssembly().runAcceptance(nonce: nonce)
            do {
                let data = try JSONEncoder().encode(export)
                try data.write(to: url)
                FileLog.shared.addMessage("[ScratchAcceptance] wrote export to \(url.path)")
            } catch {
                FileLog.shared.addMessage("[ScratchAcceptance] could not write export: \(error)")
            }
        }
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        if identifier == BackgroundModelFileTransport.sessionIdentifier {
            // Ours: re-present the session, complete when its events are delivered.
            OnboardingDownloadStatus.shared.handleBackgroundSession(identifier: identifier, completionHandler: completionHandler)
            return
        }
        backgroundSessionCompletionHandler = completionHandler
    }

    // This method will be invoked even if the application was launched or resumed because of the remote notification. The respective delegate methods will be invoked first. Note that this behavior is in contrast to application:didReceiveRemoteNotification:, which is not called in those cases, and which will not be invoked if this method is implemented.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        RefreshManager.shared.refreshPodcasts(completion: { refreshFetchResult in
            completionHandler(self.convertRefreshResult(result: refreshFetchResult))
        })
        badgeHelper.updateBadge()
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.reduce(into: "") { $0 += String(format: "%02X", $1) }

        PodcastManager.shared.didReceiveToken(token)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        ServerSettings.removePushToken()
    }

    func application(_ application: UIApplication, didChangeStatusBarFrame oldStatusBarFrame: CGRect) {
        NotificationCenter.postOnMainThread(notification: Constants.Notifications.statusBarHeightChanged)
    }

    func applicationWillTerminate(_ application: UIApplication) {
        GoogleCastManager.shared.teardown()
        RefreshManager.shared.cancelAllRefreshes()

        badgeHelper.teardown()
        shortcutManager.stopListeningForShortcutChanges()

        IAPHelper.shared.tearDown()
        UIApplication.shared.endReceivingRemoteControlEvents()
    }

    @objc func miniPlayer() -> MiniPlayerViewController? {
        NavigationManager.shared.miniPlayer
    }

    func openEpisode(_ episodeUuid: String, from podcast: Podcast, timestamp: TimeInterval? = nil) {
        DispatchQueue.main.async {
            self.hideProgressDialog()

            guard let episode = DataManager.shared.findEpisode(uuid: episodeUuid) else {
                // for some reason we can't find this episode, so open the podcast instead
                FileLog.shared.addMessage("Unable to find episode with uuid \(episodeUuid), opening podcast `\(podcast.title ?? "")` instead")
                NavigationManager.shared.navigateTo(NavigationManager.podcastPageKey, data: [NavigationManager.podcastKey: podcast])

                return
            }
            var data: [String: Any] = [NavigationManager.episodeUuidKey: episode.uuid]
            if let timestamp {
                data[NavigationManager.episodeTimestamp] = timestamp
            }

            NavigationManager.shared.navigateTo(NavigationManager.episodePageKey, data: data as NSDictionary)
        }
    }

    func hideProgressDialog() {
        if Thread.current.isMainThread {
            progressDialog?.hideAlert(false)
            progressDialog = nil
        } else {
            DispatchQueue.main.async {
                self.progressDialog?.hideAlert(false)
                self.progressDialog = nil
            }
        }
    }

    func openPlayerWhenReadyFromExternalEvent() {
        guard miniPlayer()?.playerOpenState != .open, miniPlayer()?.playerOpenState != .animating else { return }

        // when opening from an external event, we need to give the app time to set itself up and launch. As dodgy as this is, it means waiting a bit before launching the player
        SwiftUtils.performAfterDelayOnMainThread(1.0, closure: {
            guard let miniPlayer = self.miniPlayer(), miniPlayer.playerOpenState != .animating, miniPlayer.playerOpenState != .open else { return }

            miniPlayer.openFullScreenPlayer()
        })
    }


    private func setupBackgroundRefresh() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Constants.Values.refreshTaskId, using: nil) { task in
            FileLog.shared.addMessage("Background refresh called")
            self.handleAppRefresh(task: task)
        }
    }

    private func scheduleNextBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Constants.Values.refreshTaskId)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 30.minutes)

        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            FileLog.shared.addMessage("Could not schedule app refresh: \(error.localizedDescription)")
        }
    }

    private func handleAppRefresh(task: BGTask) {
        scheduleNextBackgroundRefresh()

        let startDate = Date()
        task.expirationHandler = {
            FileLog.shared.addMessage("Background refresh timed out after \(startDate.elapsedTimeDescription)")
        }

        RefreshManager.shared.refreshPodcasts(completion: { refreshFetchResult in
            FileLog.shared.addMessage("Background refresh finished in \(startDate.elapsedTimeDescription) with result \(refreshFetchResult)")
            task.setTaskCompleted(success: refreshFetchResult != .failed)
        })
        badgeHelper.updateBadge()
    }

    private func configureFirebase() {
        // TEMPORARY dev-GUARD: Only initialize Firebase when a real GoogleService-Info
        // bundle is present. Local/dev builds use an empty stub plist (all keys blank);
        // FirebaseApp.configure() throws on missing options and crashes launch. Skip
        // Firebase (and remote config) entirely when the plist is a stub. Remove once
        // real Firebase secrets ship to dev environments.
        guard Self.bundledGoogleAppIDIsValid else {
            FileLog.shared.addMessage("[Firebase] GoogleService-Info is a stub; Firebase disabled for this launch.")
            return
        }

        FirebaseApp.configure()

        FirebaseManager.refreshRemoteConfig() { [weak self] _ in
            self?.updateEndOfYearRemoteValue()
            self?.updateRemoteFeatureFlags()
        }
    }

    private static var bundledGoogleAppIDIsValid: Bool {
        guard let appID = Self.bundledPlist()["GOOGLE_APP_ID"] as? String else { return false }
        let trimmed = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != "000000000000"
    }

    private static func bundledPlist() -> [String: Any] {
        guard let path = Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist"),
              let plist = NSDictionary(contentsOfFile: path) as? [String: Any]
        else {
            return [:]
        }
        return plist
    }

    func updateRemoteFeatureFlags(forceReload: Bool = false) {
        guard BuildEnvironment.current != .debug || forceReload else { return }

        try? FeatureFlagOverrideStore().override(FeatureFlag.slumber, withValue: Settings.slumberPromoCode?.isEmpty == false)

        FeatureFlag.allCases.forEach { flag in
            if let remoteKey = flag.remoteKey {
                let remoteValue = RemoteConfig.remoteConfig().configValue(forKey: remoteKey)
                if remoteValue.source == .remote {
                    do {
                        FileLog.shared.console("Override \(flag): \(remoteValue.boolValue)")
                        try FeatureFlagOverrideStore().override(flag, withValue: remoteValue.boolValue)
                    } catch {
                        FileLog.shared.addMessage("Failed to set remote feature flag \(flag): \(error)")
                    }
                }
            }
        }
    }

    private func updateEndOfYearRemoteValue() {
        // Update if EOY requires an account to be seen
        EndOfYear.requireAccount = Settings.endOfYearRequireAccount
    }

    private func postLaunchSetup() {
        if !UserDefaults.standard.bool(forKey: "CreatedDefPlaylistsV2") {
            PlaylistManager.createDefaultPlaylists()
            UserDefaults.standard.set(true, forKey: "CreatedDefPlaylistsV2")
        }
        Task {
            await DownloadManager.shared.clearStuckDownloads()
        }
    }

    private func checkIfRestoreCleanupRequired() {
        let dataManager = DataManager.shared

        // find the oldest episode in our database listed as being downloaded
        let query = "episodeStatus = \(DownloadStatus.downloaded.rawValue) ORDER BY publishedDate ASC, addedDate ASC LIMIT 1"
        guard let oldestEpisode = dataManager.findEpisodeWhere(customWhere: query, arguments: nil), !oldestEpisode.downloaded(pathFinder: DownloadManager.shared) else { return }

        // if we get here then we have at least one episode that is listed as downloaded that's actually not, so we need to go through and check them all
        FileLog.shared.addMessage("Detected restore cleanup required")
        let allQuery = "episodeStatus = \(DownloadStatus.downloaded.rawValue)"
        let downloadedEpisodes = dataManager.findEpisodesWhere(customWhere: allQuery, arguments: nil)
        for episode in downloadedEpisodes {
            if !episode.downloaded(pathFinder: DownloadManager.shared) {
                // episode is listed as downloaded, but the file isn't there, fix this
                dataManager.saveEpisode(downloadStatus: .notDownloaded, episode: episode)
                dataManager.saveFrameCount(episode: episode, frameCount: 0)
            }
        }

        NotificationCenter.postOnMainThread(notification: Constants.Notifications.manyEpisodesChanged)
    }

    private func convertRefreshResult(result: RefreshFetchResult) -> UIBackgroundFetchResult {
        switch result {
        case .failed:
            return UIBackgroundFetchResult.failed
        case .newData:
            return UIBackgroundFetchResult.newData
        case .noData:
            return UIBackgroundFetchResult.noData
        }
    }

    // MARK: UISceneSession Lifecycle

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let role = connectingSceneSession.role

        if role == .carTemplateApplication {
            FileLog.shared.addMessage("AppDelegate: CarPlay isConnected")
            return UISceneConfiguration(name: "Auris Car", sessionRole: UISceneSession.Role.carTemplateApplication)
        }

        return UISceneConfiguration(name: "Default Configuration", sessionRole: role)
    }

    func application(_ application: UIApplication, didDiscardSceneSessions sceneSessions: Set<UISceneSession>) {
        // Called when the user discards a scene session.
        // If any sessions were discarded while the application was not running, this will be called shortly after application:didFinishLaunchingWithOptions.
        // Use this method to release any resources that were specific to the discarded scenes, as they will not return.
        let includesCarPlay = sceneSessions.contains(where: { $0.role == .carTemplateApplication })

        if includesCarPlay {
            FileLog.shared.addMessage("AppDelegate: CarPlay didDiscard")
        }
    }

    // MARK: Secrets

    private func setupSecrets() {
        ServerCredentials.sharing = ApiCredentials.sharingServerSecret
    }

    private func setupSignOutListener() {
        guard backgroundSignOutListener == nil else {
            return
        }

        backgroundSignOutListener = BackgroundSignOutListener(presentingViewController: SceneHelper.rootViewController())
    }
}

struct SentryLogger: ErrorLogger {
    func log(error: Error, context: [String: String]?) {
        if BuildEnvironment.current == .appStore {
            let crumb = Breadcrumb()
            crumb.level = SentryLevel.info
            crumb.category = "grdb"
            crumb.message = error.localizedDescription
            SentrySDK.addBreadcrumb(crumb)
            return
        }

    #if os(iOS)
    CrashLoggingAdapter.shared?.crashLogging?.logError(error, tags: context ?? [:], level: .warning)
    #endif
    }
}

// MARK: - Onboarding launch download

extension AppDelegate {
    /// Starts the model download at launch — before any microphone prompt, independent of
    /// voice ever being enabled.
    func startOnboardingModelDownload(status: OnboardingDownloadStatus = .shared) {
        status.installSessionDelegateBridge()
        status.startAtLaunch()
    }
}
