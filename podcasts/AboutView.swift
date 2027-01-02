import PocketCastsServer
import PocketCastsUtils
import SwiftUI

struct AboutView: View {
    @EnvironmentObject var theme: Theme

    @StateObject private var model = AboutViewModel()

    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack(path: $model.navigationPath) {
            ZStack {
                ThemeColor.primaryUi04(for: theme.activeTheme).color
                    .ignoresSafeArea()
                Form {
                    form
                }
                .colorScheme(theme.activeTheme.isDark ? .dark : .light)
                .scrollContentBackground(.hidden)
            }
            .navigationDestination(for: AboutNavigationPathComponent.self) {
                switch $0 {
                case .legalAndMore:
                    LegalAndMoreView(navigationPath: $model.navigationPath)
                case .termsOfService:
                    WebView(url: LegalAndMoreView.Constants.termsOfUseURL)
                        .navigationTitle(L10n.aboutTermsOfService)
                        .ignoresSafeArea()
                case .privacyPolicy:
                    WebView(url: LegalAndMoreView.Constants.privacyPolicyURL)
                        .navigationTitle(L10n.aboutPrivacyPolicy)
                        .ignoresSafeArea()
                case .acknowledgements:
                    WebView(url: LegalAndMoreView.Constants.acknowledgementsURL)
                        .navigationTitle(L10n.aboutAcknowledgements)
                        .ignoresSafeArea()
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button.make(role: .close) {
                        dismiss()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var form: some View {
        VStack {
            // visual-identity.md "Logo": the one-colour canonical mark, template-tinted
            // with the theme's primary text colour (as Android 297 does).
            Image("auris-symbol")
                .renderingMode(.template)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 96, height: 72)
                .foregroundColor(ThemeColor.primaryText01(for: theme.activeTheme).color)
                .accessibilityHidden(true)
            Text(Settings.displayableVersion())
                .font(.subheadline)
                .textStyle(SecondaryText())
                .padding(.top, 5)
            if let buildDateText = model.buildDateText {
                Text(buildDateText)
                    .font(.subheadline)
                    .textStyle(SecondaryText())
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .listRowBackground(Color.clear)

        if model.shouldShowWhatsNew, let whatsNewInfo = model.whatsNewInfo {
            Section {
                AboutRow(mainText: model.whatsNewText) {
                    NavigationManager.shared.navigateTo(NavigationManager.showWhatsNewPageKey, data: [NavigationManager.whatsNewInfoKey: whatsNewInfo])
                }
            }
        }

        Section {
            AboutRow(mainText: L10n.aboutRateUs) {
                model.track(action: .rateUs)
                openUrl(ServerConstants.Urls.aurisAppStore)
            }
            AboutRow(mainText: L10n.aboutShareFriends) {
                model.track(action: .shareWithFriends)
                openShareApp()
            }
        }

        Section {
            AboutRow(mainText: L10n.aboutWebsite, secondaryText: "auris.fm") {
                model.track(action: .website)
                openUrl("https://auris.fm")
            }
        }

        Section {
            AboutRow(mainText: L10n.aboutLegalAndMore, showChevronIcon: true) {
                model.navigationPath = [.legalAndMore]
            }
        }

    }


    private func openShareApp() {
        guard let controller = SceneHelper.rootViewController() else { return }

        SharingHelper.shared.shareLinkToApp(fromController: controller)
    }

    private func openUrl(_ urlStr: String) {
        guard let url = URL(string: urlStr) else { return }

        let application = UIApplication.shared
        if application.canOpenURL(url) {
            application.open(url, options: [:], completionHandler: nil)
        }
    }
}

struct AboutRow: View {
    @EnvironmentObject var theme: Theme

    @State var mainText = ""
    @State var secondaryText: String? = nil
    @State var showChevronIcon: Bool = false
    @State var action: () -> Void

    var body: some View {
        Button(action: {
            action()
        }) {
            HStack {
                Text(mainText)
                    .textStyle(PrimaryText())
                Spacer()
                if let secondaryText {
                    Text(secondaryText)
                        .textStyle(SecondaryText())
                }
                if showChevronIcon {
                    Image("chevron")
                        .renderingMode(.template)
                        .foregroundColor(ThemeColor.primaryIcon02(for: theme.activeTheme).color)
                }
            }
        }
        .listRowBackground(ThemeColor.primaryUi02(for: theme.activeTheme).color)
    }
}

// MARK: Previews

struct AboutView_Previews: PreviewProvider {
    static var previews: some View {
        AboutView()
            .environmentObject(Theme(previewTheme: .dark))
    }
}
