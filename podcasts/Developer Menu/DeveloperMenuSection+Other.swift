import PocketCastsServer
import SwiftUI

extension DeveloperMenuSection {
    static var tipsAndPrompts: DeveloperMenuSection {
        let tips: [DeveloperMenuItem] = [
            .action("Informational Banners") {
                InformationalBannerType.allCases.forEach {
                    UserDefaults.standard.set(false, forKey: "kInformational\($0.rawValue.capitalized)Banner")
                }
            },
            .action("Suggested Folders CTA") {
                Settings.suggestedFoldersUpsellCount = 0
                Settings.suggestedFoldersLastUpsellDate = nil
            },
            .action("Up Next Sort Tip") {
                Settings.shouldShowUpNextSortDurationTip = true
            },
            .action("Cancel Subscription Survey") {
                Settings.subscriptionCancelledSurveyShown = false
            }
        ]

        return DeveloperMenuSection(title: "Tips & Prompts", footer: "The onboarding flow and the account creation modal show on the next launch.", items: [
            .menu("Reset Tip", sections: [
                DeveloperMenuSection(items: [
                    .action("All Tips") {
                        for item in tips {
                            if case .action(let perform) = item.kind {
                                perform()
                            }
                        }
                    }
                ]),
                DeveloperMenuSection(items: tips)
            ]),
            .menu("Reset End of Year Modal and Badge", items: EndOfYear.Year.allCases.compactMap(\.year).map { year in
                .action(String(year)) {
                    Settings.setHasShownModalForEndOfYear(false, year: year)
                    Settings.setShowBadgeForEndOfYear(true, year: year)
                }
            }),
            .toggle("Show Initial Onboarding Flow", isOn: {
                Settings.shouldShowInitialOnboardingFlow
            }, set: { isOn in
                Settings.shouldShowInitialOnboardingFlow = isOn
            }),
            .action("Replay Onboarding", subtitle: "Opens setup from step 1; keeps the account and data") {
                SetupFlowModel.replay(defaults: .standard)
                // Resetting the flags does not present anything by itself: the onboarding flow
                // has to be asked for, as the launch path does.
                NavigationManager.shared.navigateTo(NavigationManager.onboardingFlow,
                                                    data: ["flow": OnboardingFlow.Flow.initialOnboarding])
            },
            .action("Trigger Encourage Account Creation Modal") {
                Settings.encourageAccountCreationReferenceDate = Date().addingTimeInterval(-Settings.encourageAccountCreationInterval)
            }
        ])
    }

    static var notifications: DeveloperMenuSection {
        DeveloperMenuSection(title: "Notifications", items: [
            .toggle("Speed Up Notifications", isOn: {
                NotificationsGroup.speedUpNotifications
            }, set: { isOn in
                NotificationsGroup.speedUpNotifications = isOn
            }),
            .toggle("Log Schedule", isOn: {
                NotificationsCoordinator.shared.debugMode
            }, set: { isOn in
                NotificationsCoordinator.shared.debugMode = isOn
            })
        ])
    }

    static var playlists: DeveloperMenuSection {
        DeveloperMenuSection(title: "Playlists", items: [
            .toggle("Debug Playlists Limit", subtitle: "Limits playlists to 6 episodes", isOn: {
                Settings.debugPlaylistsLimit != Constants.Limits.maxFilterItems
            }, set: { isOn in
                Settings.debugPlaylistsLimit = isOn ? 6 : Constants.Limits.maxFilterItems
            })
        ])
    }
}

