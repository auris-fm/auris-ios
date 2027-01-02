import PocketCastsServer
import PocketCastsUtils
import UIKit

class AccountViewController: UIViewController {
    // Auris: no Plus/purchases (upgrade/upgrade view/cancel subscription),
    // no supporter contributions, no change email/password — sessions have no
    // password and email is not changeable (accounts plan).
    enum TableRow { case updatedTerms, newsletter, logout, deleteAccount, privacyPolicy, termsOfUse }
    var tableData: [[TableRow]] = [[.newsletter], [.privacyPolicy, .termsOfUse], [.logout], [.deleteAccount]]

    static let newsletterCellId = "NewsletterCellId"
    static let actionCellId = "AccountActionCellId"

    let model = PlusAccountPromptViewModel()

    @IBOutlet var tableView: ThemeableTable! {
        didSet {
            tableView.applyInsetForMiniPlayer()
            tableView.register(UINib(nibName: "NewsletterCell", bundle: nil), forCellReuseIdentifier: AccountViewController.newsletterCellId)
            tableView.register(UINib(nibName: "AccountActionCell", bundle: nil), forCellReuseIdentifier: AccountViewController.actionCellId)
        }
    }

    var upgradePromptViewSize: CGSize? = nil {
        didSet {
            tableView.reloadData()
        }
    }

    lazy var headerViewModel: AccountHeaderViewModel = {
        let viewModel = AccountHeaderViewModel()

        viewModel.viewContentSizeChanged = { [weak self] in
            self?.updatedHeaderContentView.frame = .init(x: 0, y: 0, width: self?.headerViewModel.contentSize?.width ?? 0, height: self?.headerViewModel.contentSize?.height ?? 0)
            self?.tableView.reloadData()
        }

        return viewModel
    }()

    lazy var updatedHeaderContentView: UIView = {
        let headerView = AccountHeaderView(viewModel: headerViewModel)

        let view = headerView.themedUIView
        view.backgroundColor = .clear
        self.tableView.themeStyle =  ThemeStyle.primaryUi03

        return view
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L10n.accountTitle

        NotificationCenter.default.addObserver(self, selector: #selector(iapProductsUpdated), name: ServerNotifications.iapProductsUpdated, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(iapProductsFailed), name: ServerNotifications.iapProductsFailed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(subscriptionStatusChanged), name: ServerNotifications.subscriptionStatusChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(themeDidChange), name: Constants.Notifications.themeChanged, object: nil)
        // accounts.md "After Not now": the account row must also drop live — agreeing from
        // the row dismisses an alert, which does not trigger viewWillAppear.
        NotificationCenter.default.addObserver(self, selector: #selector(termsNotCurrentChanged),
                                               name: .accountTermsNotCurrent, object: UserDefaults.standard)
        NotificationCenter.default.addObserver(self, selector: #selector(termsAccepted),
                                               name: .accountTermsAccepted, object: UserDefaults.standard)

        tableView.tableHeaderView = updatedHeaderContentView
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateDisplayedData()
        title = L10n.accountTitle
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        title = ""
        if FeatureFlag.newAccountUpgradePromptFlow.enabled {
            OnboardingFlow.shared.reset()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        AppTheme.defaultStatusBarStyle()
    }

    @objc private func termsNotCurrentChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateDisplayedData()
        }
    }

    @objc private func termsAccepted() {
        // accounts.md "After Not now": agreeing spends the one-shot notification allowance,
        // and the account row must drop live — the alert dismiss does not hit viewWillAppear.
        TermsRecoveryNotifier.clearNotified()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateDisplayedData()
        }
    }

    @objc private func subscriptionStatusChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            self.updateDisplayedData()
        }
    }

    private func updateDisplayedData() {
        headerViewModel.update()

        let accountOptions: [TableRow] = [.newsletter]
        // accounts.md "After Not now" (accounts.md "After Not now"): the account screen opens the updated-terms
        // notice too while the session is held on terms.
        var sections: [[TableRow]] = []
        if TermsRecovery.showsAccountRow(isSignedIn: SyncManager.isUserLoggedIn(),
                                         termsCurrent: ServerSettings.accountTermsCurrent(defaults: .standard)) {
            sections.append([.updatedTerms])
        }
        sections.append(contentsOf: [accountOptions, [.privacyPolicy, .termsOfUse], [.logout], [.deleteAccount]])
        updateTableRows(newRows: sections)
    }

    @objc func iapProductsUpdated() {
        updateDisplayedData()
    }

    @objc func iapProductsFailed() {
        updateDisplayedData()
    }

    private func updateTableRows(newRows: [[TableRow]]) {
        guard tableData != newRows else { return }

        tableData = newRows
        tableView.reloadData()
    }

    // MARK: - Actions

    @objc func newsletterOptInChanged(_ sender: UISwitch) {
        Analytics.track(.newsletterOptInChanged, properties: ["enabled": sender.isOn, "source": "profile"])

        ServerSettings.setMarketingOptIn(sender.isOn)
        ServerSettings.syncSettings()
    }

    @IBAction func learnMoreTapped(_ sender: Any) {
        NavigationManager.shared.navigateTo(NavigationManager.showPlusMarketingPageKey, data: nil)
    }

    @objc func themeDidChange() {
        updateDisplayedData() // in case the expiry text color neds updating
    }

    // MARK: Change email delegate

    func emailChanged() {
        DispatchQueue.main.async {
            self.headerViewModel.update()
        }
    }
}

extension AccountViewController {
    /// Row selection rechecks permission before constructing account dependencies; never builds voice/queue.
    @MainActor
    static func makeVoiceSharingController(
        signedIn: () -> Bool = { SyncManager.isUserLoggedIn() },
        accountModel: (() -> VoiceSharingAccountModel)? = nil,
        localModel: () -> VoiceSharingSettingsModel? = { VoiceControlService.shared?.voiceSharingLifetime?.settingsModel }
    ) -> VoiceSharingAccountController? {
        // Sign-in and the configured
        // Auris origin are the only presentation gates left.
        guard signedIn() else { return nil }
        let local = localModel()
        // SPEC ruling: Voice Sharing uses the Auris provider on every build where sharing
        // is enabled, independent of the assistant's routing flag and the cutover gate. Missing
        // configuration means sharing is unavailable, never a static-identity fallback.
        guard let tokenProvider = CloudTokenProviderRouter.voiceSharingProvider() else {
            FileLog.shared.addMessage("[VoiceSharing] surface hidden: no Auris origin configured")
            return nil
        }
        let account = accountModel?() ?? VoiceSharingAccountModel(
            client: VoiceSharingAccountClient(tokenProvider: tokenProvider),
            // Activation slice (): the production disclosure token. Before this line
            // the init default was nil and the surface rendered `disclosureUnavailable` —
            // enrollment could never start. The token is the exact server-supported string.
            disclosureVersion: VoiceSharingDisclosure.productionVersion,
            purgeLocal: local.map { model in { await model.deletePendingRecordingsOnThisDevice() } })
        return VoiceSharingAccountController(accountModel: account, localModel: local)
    }
}
