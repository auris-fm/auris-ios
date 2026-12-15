import PocketCastsUtils
import SwiftUI

/// The step-2 screen: one conversation card — a spoken request, Auris's reply and a player
/// row — under three tabs "Ask", "Jump" and "Find". The card cycles on its own and loops;
/// tapping a tab shows that item and stops the cycling. Replaces the inherited quotes
/// carousel. The lines follow the chosen voice language, not the app language.
struct ConversationCardView: View {
    @EnvironmentObject var theme: Theme
    @StateObject private var model = ConversationCardModel()

    @State private var strings: OnboardingConversationStrings?

    init(strings: OnboardingConversationStrings? = nil) {
        _strings = State(initialValue: strings)
    }

    var body: some View {
        Group {
            if strings == nil {
                Color.clear.onAppear { strings = OnboardingConversationLines.current }
            } else {
                card
            }
        }
    }

    @ViewBuilder
    private var card: some View {
        if let strings {
            cardContent(strings)
        }
    }

    private func cardContent(_ strings: OnboardingConversationStrings) -> some View {
        VStack(spacing: 20) {
            Text(strings.tabsLabel)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(theme.primaryText02)
                .textCase(.uppercase)

            HStack(spacing: 8) {
                ForEach(OnboardingConversationTab.allCases, id: \.self) { tab in
                    Button {
                        model.select(tab)
                    } label: {
                        Text(strings.item(for: tab)?.tabTitle ?? tab.rawValue)
                            .font(.system(size: 15, weight: model.currentTab == tab ? .semibold : .regular))
                            .foregroundColor(model.currentTab == tab ? theme.primaryInteractive01 : theme.primaryText02)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 18)
                                    .fill(model.currentTab == tab ? theme.primaryInteractive01.opacity(0.12) : Color.clear)
                            )
                    }
                    .accessibilityLabel(strings.item(for: tab)?.tabTitle ?? tab.rawValue)
                }
            }

            if let item = strings.item(for: model.currentTab) {
                VStack(spacing: 14) {
                    // The spoken request.
                    HStack(alignment: .top, spacing: 10) {
                        Text(strings.youLabel)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(theme.primaryText02)
                        Text(item.request)
                            .font(.system(size: 17, weight: .medium))
                            .foregroundColor(theme.primaryText01)
                        Spacer(minLength: 0)
                    }

                    // Auris's reply.
                    HStack(alignment: .top, spacing: 10) {
                        Text(strings.aurisLabel)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(theme.primaryInteractive01)
                        Text(item.reply)
                            .font(.system(size: 17))
                            .foregroundColor(theme.primaryText01)
                        Spacer(minLength: 0)
                    }

                    // The player row.
                    HStack(spacing: 10) {
                        // The Auris mark (docs/misc/brand small cut) — nothing in
                        // onboarding may show Pocket Casts branding.
                        Image("auris-symbol-small")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(height: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            if let episode = item.episode {
                                Text(episode)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundColor(theme.primaryText01)
                            }
                            Text(String(format: strings.playerAt, "0:00"))
                                .font(.system(size: 12))
                                .foregroundColor(theme.primaryText02)
                        }
                        Spacer(minLength: 0)
                        Image("page-play")
                            .font(.system(size: 18))
                            .foregroundColor(theme.primaryInteractive01)
                    }
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(theme.primaryUi02)
                    )
                }
                .padding(16)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(theme.primaryUi01)
                        .shadow(color: Color.black.opacity(0.06), radius: 8, y: 2)
                )
                .id(model.currentTab) // fresh identity per tab: swaps without animation baggage
                .transition(.opacity)
                .animation(.easeInOut(duration: 0.25), value: model.currentTab)
            }
        }
        .padding(.horizontal, 4)
        .onAppear { model.start() }
        .onDisappear { model.pause() }
        .accessibilityElement(children: .contain)
    }
}

/// Keeps the strings resolution (chosen voice language → line language) in one place the
/// view and tests share.
enum OnboardingConversationLines {
    static var current: OnboardingConversationStrings {
        let language = Locale.current.language
        let code = language.languageCode?.identifier ?? "en"
        // Keep the script: a zh-Hant phone must resolve the Traditional lines, a
        // zh-Hans phone the Simplified ones (spec ruling).
        let appLanguage = (language.script?.identifier).map { "\(code)-\($0)" } ?? code
        let lineLanguage = OnboardingConversationLanguageResolver.lineLanguage(
            appLanguage: appLanguage,
            chosenVoiceLanguage: OnboardingVoiceLanguageStore.shared.chosenVoiceLanguage
        )
        FileLog.shared.addMessage("[Onboarding] conversation card lines in \(lineLanguage) (app \(appLanguage))")
        return OnboardingConversationStrings(languageCode: lineLanguage)
    }
}

