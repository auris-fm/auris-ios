import PocketCastsServer
import PocketCastsUtils
import SwiftUI
import UIKit
import WatchConnectivity

class SettingsViewController: PCViewController, UITableViewDataSource, UITableViewDelegate {
    enum TableRow: String {
        case termsRecovery
        case general, notifications, appearance, storageAndDataUse
        case autoArchive, autoDownload, autoAddToUpNext, siriShortcuts
        case watch, importSteps, opml
        case about, pocketCastsPlus, privacy
        case upNextHistory, foldersHistory
        case headphoneControls
        case voiceControl
        case developer, beta

        /// Whether the section should be displayed or not. The locale is injected so
        /// tests can pin row visibility without depending on the device language.
        func isVisible(locale: Locale = .current) -> Bool {
            switch self {
            case .termsRecovery:
                // accounts.md "After Not now": while the session is held on
                // updated terms, Settings shows a persistent row at the top that opens the
                // notice. Hidden as soon as the terms are current or the user is signed out.
                return TermsRecovery.showsSettingsRow(
                    isSignedIn: SyncManager.isUserLoggedIn(),
                    termsCurrent: ServerSettings.accountTermsCurrent(defaults: .standard))

            case .watch:
                return WCSession.isSupported()

            case .voiceControl:
                // Always listed (voice-control-core.md: the destination is always shown). Where
                // the voice language has no supported speech recognition on this OS version the
                // row is disabled with a line naming why and does not open — never hidden.
                return true

            case .pocketCastsPlus:
                return !SubscriptionHelper.hasActiveSubscription()

            default:
                return true
            }
        }

        /// The Voice Control row's enabled/disabled state, read from the voice language in use
        /// (the onboarding choice if one is made, else the system language) — the same
        /// resolution the ASR runs in. Other rows are always enabled.
        func rowState(locale: Locale = .current,
                      chosenVoiceLanguage: String? = OnboardingVoiceLanguageStore.shared.chosenVoiceLanguage,
                      canTranslate: Bool = VoiceLanguages.platformCanTranslate) -> VoiceControlRowState {
            guard self == .voiceControl else { return .enabled }
            return VoiceControlRowState.resolve(
                chosenVoiceLanguage: chosenVoiceLanguage,
                appLanguage: locale.language.languageCode?.identifier,
                canTranslate: canTranslate
            )
        }

        var display: (text: String, image: UIImage?) {
            switch self {
            case .termsRecovery:
                return (L10n.termsRecoverySettingsRow, UIImage(systemName: "doc.text"))
            case .general:
                return (L10n.settingsGeneral, UIImage(named: "profile-settings"))
            case .notifications:
                return (L10n.settingsNotifications, UIImage(named: "settings_notifications"))
            case .appearance:
                return (L10n.settingsAppearance, UIImage(named: "settings_appearance"))
            case .storageAndDataUse:
                return (L10n.settingsStorage, UIImage(named: "settings_storage"))
            case .voiceControl:
                return (L10n.voiceSharingAccountTitle, UIImage(systemName: "waveform"))
            case .autoArchive:
                return (L10n.settingsAutoArchive, UIImage(named: "settings_archive"))
            case .autoAddToUpNext:
                return (L10n.settingsAutoAdd, UIImage(named: "playlast"))
            case .autoDownload:
                return (L10n.settingsAutoDownload, UIImage(named: "settings_autodownload"))
            case .importSteps:
                return (L10n.welcomeImportButton, UIImage(named: "settings_import_podcasts"))
            case .opml:
                return (L10n.exportPodcastsOption, UIImage(named: "settings_export_podcasts"))
            case .about:
                return (L10n.settingsAbout, UIImage(named: "settings_about"))
            case .siriShortcuts:
                return (L10n.settingsSiriShortcuts, UIImage(named: "settings_shortcuts"))
            case .watch:
                return (L10n.appleWatch, UIImage(named: "settings_watch"))
            case .pocketCastsPlus:
                return (L10n.pocketCastsPlus, UIImage(named: "plusGold24"))
            case .privacy:
                return (L10n.settingsPrivacy, UIImage(named: "privacy"))
            case .developer:
                return ("Developer", UIImage(systemName: "ladybug.fill"))
            case .beta:
                return ("Beta Features", UIImage(systemName: "testtube.2"))
            case .headphoneControls:
                return (L10n.settingsHeadphoneControls, .init(named: "settings_headphone_controls"))
            case .upNextHistory:
                return (L10n.upNextHistory, .init(named: "upnext"))
            case .foldersHistory:
                return (L10n.foldersHistory, .init(named: "folder-empty"))
            }
        }
    }

    private var tableData: [[TableRow]] = []

    /// All the possible settings sections
    private let allSections: [[TableRow]] = {
        #if DEBUG
        let developerSection: [TableRow] = [.developer, .beta]
        #else
        let developerSection: [TableRow] = []
        #endif

        return [
            developerSection,
            [.termsRecovery],
            [.pocketCastsPlus],
            [.general, .voiceControl, .notifications, .appearance],
            [.autoArchive, .autoDownload, .autoAddToUpNext],
            [.storageAndDataUse, .siriShortcuts, .headphoneControls, .watch],
            [.importSteps, .opml],
            [.upNextHistory, .foldersHistory],
            [.privacy, .about]
        ]
    }()

    private let settingsCellId = "SettingsCell"

    @IBOutlet var settingsTable: UITableView! {
        didSet {
            settingsTable.register(UINib(nibName: "TopLevelSettingsCell", bundle: nil), forCellReuseIdentifier: settingsCellId)
            settingsTable.rowHeight = UITableView.automaticDimension
            settingsTable.estimatedRowHeight = UITableView.automaticDimension
            settingsTable.sectionHeaderHeight = UITableView.automaticDimension
            settingsTable.estimatedSectionHeaderHeight = Constants.Values.tableSectionHeaderHeight
            settingsTable.sectionFooterHeight = UITableView.automaticDimension
            settingsTable.estimatedSectionFooterHeight = Constants.Values.tableSectionHeaderHeight
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.settings
        insetAdjuster.setupInsetAdjustmentsForMiniPlayer(scrollView: settingsTable)
        // accounts.md "After Not now": the terms row appears when the session
        // is held and goes away the moment the user agrees — without leaving the screen.
        // Selector-form observers: the block form leaves its token unowned, so every
        // Settings instance would keep two observers registered for good.
        NotificationCenter.default.addObserver(self, selector: #selector(termsNotCurrentChanged),
                                               name: .accountTermsNotCurrent, object: UserDefaults.standard)
        NotificationCenter.default.addObserver(self, selector: #selector(termsAccepted),
                                               name: .accountTermsAccepted, object: UserDefaults.standard)
    }

    @objc private func termsNotCurrentChanged() {
        reloadTable()
    }

    @objc private func termsAccepted() {
        reloadTable()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        reloadTable()
    }

    // MARK: - UITableView Methods

    func numberOfSections(in tableView: UITableView) -> Int {
        tableData.count
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        tableData[section].count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: settingsCellId, for: indexPath) as! TopLevelSettingsCell
        cell.showsPlusIndicator = false

        let tableRow = tableData[indexPath.section][indexPath.row]
        cell.settingsLabel.text = tableRow.display.text
        cell.settingsLabel.accessibilityIdentifier = tableRow.rawValue
        cell.settingsImage.image = tableRow.display.image

        // The Voice Control row when the voice language has no supported speech recognition on
        // this OS version (voice-control-core.md): shown disabled with one line naming why,
        // and does not open.
        let voiceRow = tableRow.rowState()
        if case .disabled = voiceRow {
            cell.configureVoiceControlDisabled(reason: voiceRow.line(uiLocale: .current))
        } else {
            cell.configureEnabled()
        }

        switch tableRow {
        case .appearance, .watch:
            cell.showsPlusIndicator = !SubscriptionHelper.hasActiveSubscription()
        default:
            break
        }

        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)

        let tableRow = tableData[indexPath.section][indexPath.row]
        guard tableRow.rowState().isEnabled else { return }
        selectRow(tableRow)
    }

    func selectRow(_ tableRow: TableRow) {
        switch tableRow {
        case .termsRecovery:
            // accounts.md "After Not now": the row opens the updated-terms notice.
            TermsNoticePresenter.presentFromKeyWindow()
        case .general:
            navigationController?.pushViewController(GeneralSettingsViewController(), animated: true)
        case .notifications:
            navigationController?.pushViewController(NotificationsViewController(), animated: true)
        case .appearance:
            navigationController?.pushViewController(AppearanceViewController(), animated: true)
        case .storageAndDataUse:
            navigationController?.pushViewController(StorageAndDataUseViewController(), animated: true)
        case .voiceControl:
            // ONE destination for Voice Control: the FULL screen (enable, models, status, sharing),
            // not the sharing-only account controller. Ordinary Voice
            // Control settings must open while signed out — only sharing participation inside the
            // screen requires an account, and that section is optional in the view.
            guard let service = VoiceControlService.shared else {
                FileLog.shared.addMessage("[VoiceControl] Settings entry visible but service unavailable")
                return
            }
            let host = UIHostingController(rootView: VoiceControlSettingsView(service: service))
            host.title = L10n.voiceSharingAccountTitle
            navigationController?.pushViewController(host, animated: true)
        case .autoAddToUpNext:
            navigationController?.pushViewController(AutoAddToUpNextViewController(), animated: true)
        case .autoArchive:
            navigationController?.pushViewController(AutoArchiveViewController(), animated: true)
        case .autoDownload:
            navigationController?.pushViewController(DownloadSettingsViewController(), animated: true)
        case .importSteps:
            let controller = ImportViewModel.make(source: "settings", showSubtitle: false)
            navigationController?.present(controller, animated: true)
        case .opml:
            navigationController?.pushViewController(ImportExportViewController(), animated: true)
        case .about:
            Analytics.track(.settingsAboutShown)

            let aboutView = AboutView()
                .environmentObject(Theme.shared)
            let hostingController = PCHostingController(rootView: aboutView)

            navigationController?.present(hostingController, animated: true, completion: nil)
        case .siriShortcuts:
            navigationController?.pushViewController(SiriSettingsViewController(), animated: true)
        case .watch:
            navigationController?.pushViewController(WatchSettingsViewController(), animated: true)
        case .pocketCastsPlus:
                navigationController?.present(OnboardingFlow.shared.begin(flow: .plusUpsell, source: .settings, traitCollection: traitCollection), animated: true)
        case .privacy:
            navigationController?.pushViewController(PrivacySettingsViewController(), animated: true)
        case .developer:
            let hostingController = UIHostingController(rootView: DeveloperMenu().setupDefaultEnvironment())
            hostingController.title = "Developer"
            navigationController?.pushViewController(hostingController, animated: true)
        case .beta:
            let hostingController = UIHostingController(rootView: BetaMenu().setupDefaultEnvironment())
            hostingController.title = "Beta Features"
            navigationController?.pushViewController(hostingController, animated: true)
        case .headphoneControls:
            navigationController?.pushViewController(HeadphoneSettingsViewController(), animated: true)
        case .upNextHistory:
            let upNextHistory = UpNextHistoryViewController()
            navigationController?.pushViewController(upNextHistory, animated: true)
        case .foldersHistory:
            let foldersHistoryViewController = FolderHistoryViewController()
            navigationController?.pushViewController(foldersHistoryViewController, animated: true)
        }
    }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        1
    }

    private func reloadTable() {
        tableData = allSections.compactMap {
            $0.filter { $0.isVisible() }.nilIfEmpty()
        }

        settingsTable.reloadData()
    }
}
