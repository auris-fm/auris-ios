import MessageUI
import SwiftUI
import PocketCastsServer
import PocketCastsUtils
import UIKit
import WebKit

class OnlineSupportController: PCViewController, WKNavigationDelegate, UIAdaptivePresentationControllerDelegate {
    enum Source: String {
        case settings
        case about
    }

    private let loadingIndicator = AngularActivityIndicator(size: CGSize(width: 40, height: 40), lineWidth: 2.0, duration: 1.0)

    private var supportWebView = WKWebView()
    private var databaseExport: DatabaseExport? = nil
    private var loadingAlert: ShiftyLoadingAlert?
    private let source: Source
    /// voice-control-core.md `NotYieldingMic`: the mic is released to keyboard dictation while
    /// this screen is on, and given back when it leaves (or the app backgrounds).
    private let micYield: MicYieldRequest
    private var visible = false
    private var micYieldObservers: [NSObjectProtocol] = []

    var didDismiss: (() -> Void)? = nil

    var request: URLRequest

    init(url: URL = ServerHelper.asUrl(ServerConstants.Urls.support), source: Source = .settings, micYield: MicYieldRequest = .shared) {
        request = URLRequest(url: url)
        self.source = source
        self.micYield = micYield
        super.init(nibName: nil, bundle: nil)
        observeMicYieldLifecycle()
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .white

        presentationController?.delegate = self
        navigationController?.presentationController?.delegate = self

        title = L10n.settingsHelp

        // A temporary workaround until the web supports safe area.
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        navigationItem.standardAppearance = appearance
        navigationItem.scrollEdgeAppearance = appearance
        navigationItem.compactAppearance = appearance

        setupLoadingIndicator()
        setupWebView()

        loadingIndicator.startAnimating()
        load()

        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: UIBarButtonItem.SystemItem.close, target: self, action: #selector(doneTapped))

        customRightBtn = UIBarButtonItem(image: UIImage(named: "more"), menu: makeOptionsMenu())

        AnalyticsHelper.userGuideOpened()

        Analytics.track(.settingsHelpShown)
    }

    private func setupLoadingIndicator() {
        loadingIndicator.color = AppTheme.loadingActivityColor
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(loadingIndicator)
        NSLayoutConstraint.activate([
            loadingIndicator.widthAnchor.constraint(equalToConstant: 40),
            loadingIndicator.heightAnchor.constraint(equalToConstant: 40),
            loadingIndicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            loadingIndicator.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 40)
        ])
    }

    private func setupWebView() {
        view.insertSubview(supportWebView, belowSubview: loadingIndicator)
        supportWebView.anchorToAllSidesOf(view: view)

        supportWebView.navigationDelegate = self

        supportWebView.backgroundColor = UIColor.white
        supportWebView.scrollView.backgroundColor = UIColor.white
    }

    deinit {
        supportWebView.navigationDelegate = nil
        micYieldObservers.forEach(NotificationCenter.default.removeObserver)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        visible = true
        micYield.open = true
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        visible = false
        micYield.open = false
    }

    /// Backgrounding ends the request (voice-control-core.md `NotYieldingMic`); coming back
    /// with the screen still open asks again.
    private func observeMicYieldLifecycle() {
        micYieldObservers = [
            NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.micYield.open = false
            },
            NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.micYield.open = (self?.visible ?? false)
            },
        ]
    }

    @objc private func doneTapped() {
        dismiss(animated: true, completion: didDismiss)
    }

    private func makeOptionsMenu() -> UIMenu {
        UIMenu(children: [
            UIAction(title: L10n.settingsConnectionStatus) { [weak self] _ in
                self?.showStatusPage()
            },
            FeatureFlag.troubleshooting.enabled ? UIAction(title: L10n.troubleshootingTitle) { [weak self] _ in
                self?.showTroubleshooting()
            } : nil,
            UIAction(title: L10n.exportDatabase) { [weak self] _ in
                guard let self, let sender = customRightBtn else { return }
                export(sender)
            },
        ].compactMap { $0 })
    }

    private func showStatusPage() {
        let hostingController = ThemedHostingController(rootView: StatusPageView())
        navigationController?.pushViewController(hostingController, animated: true)
    }

    private func showTroubleshooting() {
        let hostingController = ThemedHostingController(rootView: TroubleshootingView(source: source))
        navigationController?.pushViewController(hostingController, animated: true)
    }

    private func load() {
        supportWebView.load(request)
    }

    override func contentScrollView(for edge: NSDirectionalRectEdge) -> UIScrollView? {
        supportWebView.scrollView
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let urlStr = navigationAction.request.url?.absoluteString, !urlStr.contains("device=ios"), urlStr.contains("auris.fm/support") {
            let newUrlStr = "\(urlStr)\(urlStr.contains("?") ? "&" : "?")device=ios"
            if let newUrl = URL(string: newUrlStr) {
                let newRequest = URLRequest(url: newUrl)
                webView.load(newRequest)

                decisionHandler(.cancel)
                return
            }
        }

        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadingIndicator.stopAnimating()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadingIndicator.stopAnimating()
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        .portrait // since this controller is presented modally it needs to tell iOS it only goes portrait
    }

    // MARK: - UIAdaptivePresentationControllerDelegate

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        didDismiss?()
    }
}

// MARK: - Export

private extension OnlineSupportController {
    func export(_ sender: UIBarButtonItem) {
        Analytics.track(.exportDatabaseTapped, properties: ["source": source.rawValue])

        databaseExport = .init()

        loadingAlert = ShiftyLoadingAlert(title: L10n.exportingDatabase)
        loadingAlert?.showAlert(self, hasProgress: false, completion: { [weak self] in
            Task {
                let url = await self?.databaseExport?.export()
                self?.shareExport(url: url, sender: sender)
            }
        })
    }

    @MainActor
    func shareExport(url: URL?, sender: UIBarButtonItem) {
        loadingAlert?.hideAlert(false)
        loadingAlert = nil

        guard let url else {
            SJUIUtils.showAlert(title: L10n.settingsExportError, message: nil, from: self)
            return
        }

        // Share the file
        let shareSheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        shareSheet.completionWithItemsHandler = { [weak self] _, _, _, _ in
            // Attempt to cleanup the temporary file
            self?.databaseExport?.cleanup(url: url)
            self?.databaseExport = nil
        }

        shareSheet.popoverPresentationController?.barButtonItem = sender

        present(shareSheet, animated: true, completion: nil)
    }
}
