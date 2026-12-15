import XCTest
@testable import podcasts

/// Matches the app name in every rendering locales use: plain space, the
/// non-breaking space (U+00A0) and narrow no-break space (U+202F) that
/// upstream's widow prevention inserts, and any letter case (e.g.
/// "IMPORT TO POCKET CASTS").
private func containsPocketCasts(_ value: String) -> Bool {
    value.range(of: "Pocket[\\s\u{00A0}\u{202F}]Casts", options: [.regularExpression, .caseInsensitive]) != nil
}

/// Guard for the in-app "Pocket Casts" → "Auris" rename (task #core:#153).
/// Every key in the rename list must no longer say "Pocket Casts" in ANY
/// locale's value. Keys on spec's hold list (Pocket Casts Plus/Patron/paywall/
/// referrals/winback/Champion, the two testimonials) are excluded here on
/// purpose: renaming them is a separate, Merlin-owned decision.
final class AppNameRenameTests: XCTestCase {
    /// The keys spec ruled to rename. A key whose value says "Pocket Casts"
    /// again fails the test — including regressions where a translation
    /// reverts or a new locale copy reintroduces the old name.
    static let renamedKeys: Set<String> = [
        "accessibility_profile_settings", "account_signed_out_alert_message",
        "account_title", "account_welcome", "app_clip_placholder_message",
        "app_share_text", "appearance_embedded_artwork_subtitle",
        
        "cancel_confirm_item_uploads",
        "cancel_confirm_item_web_player", 
        
        
        "create_account_app_store_error_message",
        "eac_informational_view_modal_description",
        "file_upload_no_files_description", "generated_transcripts_overlay_title",
        "how_to_upload_share_action_image_center_text",
        "how_to_upload_share_action_instruction",
        "import_instructions_apple_podcasts_steps", "import_instructions_breaker",
        "import_instructions_castbox", "import_instructions_castro",
        "import_instructions_overcast", "import_podcasts_description_new",
        "import_podcasts_title",
        "kids_profile_submit_feedback_title", "login_landing_subtitle",
        "login_landing_title", "logs_watch_os_not_available",
        "notifications_app_clip_body", "notifications_onboarding_import_body",
        "notifications_permissions_body", "notifications_pocket_cast_offers",
        "notitifications_permission_banner_message", "pcasts_import_message",
        "playback_2025_end_story_title", "playback_2026_sheet_description",
        "pocket_casts_logo", "pocket_casts_newsletter", "profile_help_support",
        "rate_pocket_casts", "settings_custom_msg",
        "settings_general_legacy_bluetooth_subtitle",
        "settings_general_smart_playback_subtitle",
        "settings_status_host_description",
        "settings_status_host_failure_message_device",
        "settings_watch_auto_download_off_subtitle",
        "settings_watch_episode_limit_subtitle",
        "sonos_connection_failed_account_link", "sonos_connection_sign_in_prompt",
        "support_watch_help_message",
        "troubleshooting_remove_orphaned_episodes_confirm_message",
        "tv_account_signed_out_alert_message", "tv_home_featured_section_title",
        "tv_sign_in_title", "tv_sponsored_podcast_section_title",
        "tv_welcome_title", "user_satisfaction_survey_title",
        "widgets_app_icon_description",
    ]

    private static let lprojNames = ["en", "de", "es", "es-MX", "fr", "fr-CA", "it", "ja", "ko", "nl", "pt-BR", "ru", "sv", "ca", "yue", "zh-Hans", "zh-Hant"]

    /// Loads every bundled strings table for the given localization. The app
    /// name also lives in the Info.plist permission dialogs (InfoPlist) and
    /// the Siri phrase table (Intents), so a Localizable-only sweep is not
    /// enough.
    private func stringsDictionaries(tables: [String]) throws -> [(name: String, table: String, dict: [String: String])] {
        let bundle = Bundle.main
        var result: [(String, String, [String: String])] = []
        for lproj in Self.lprojNames {
            for table in tables {
                guard let path = bundle.path(forResource: table, ofType: "strings", inDirectory: nil, forLocalization: lproj),
                      let dict = NSDictionary(contentsOfFile: path) as? [String: String] else {
                    if lproj == "en" && table == "Localizable" {
                        XCTFail("the English \(table).strings must be present in the app bundle")
                    }
                    continue
                }
                result.append((lproj, table, dict))
            }
        }
        XCTAssertGreaterThanOrEqual(result.count, 4, "the rename guard must check more than one locale and table")
        return result.map { ($0.0, $0.1, $0.2) }
    }

    private func stringsDictionaries() throws -> [(name: String, dict: [String: String])] {
        try stringsDictionaries(tables: ["Localizable"]).map { ($0.name, $0.dict) }
    }

    /// Every key whose user-visible value may still say "Pocket Casts": the
    /// held set (Plus/Patron/paywall/referrals/winback/Champion, the two
    /// testimonials) that Merlin owns, plus the held decisions from the
    /// rename ruling. ANY other key containing "Pocket Casts" in ANY locale
    /// fails the test — including keys a future upstream merge reintroduces.
    static let allowedPocketCastsKeys: Set<String> = [
        "account_welcome_plus", "cancel_subscription_survey_title",
        "cancel_subscription_winback_view_description_montly",
        "cancel_subscription_winback_view_description_yearly",
        "create_account_find_out_more_plus", "onboarding_quote_author",
        "patron_description", "paywall_dynamic_headline_banner_ad",
        "paywall_dynamic_headline_files", "paywall_dynamic_headline_folder",
        "paywall_dynamic_headline_icons", "paywall_dynamic_headline_themes",
        "paywall_dynamic_headline_up_next_shuffle",
        "paywall_dynamic_headline_watch", "playback_2024_plus_upsell_button_title",
        "playback_2025_plus_upsell_button_title",
        "playback_2025_plus_upsell_description",
        "plus_account_required_prompt", "plus_account_required_prompt_details",
        "plus_champion", "plus_champion_message", "champion_title",
        "plus_error_already_registered", "plus_feature_gratitude",
        "plus_marketing_learn_more_button", "plus_marketing_title",
        "plus_promo_paragraph", "plus_promotion_expired_nudge",
        "plus_purchase_promo_title", "plus_required_feature",
        "plus_subscription_google", "plus_subscription_web", "pocket_casts_plus",
        "patron_feature_profile_icons", "patron_purchase_promo_title",
        "referrals_share_no_guest_pass_message", "referrals_share_pass_long_message",
        "referrals_share_pass_message", "referrals_share_pass_subject",
        "referrals_tip_message", "server_error_promo_already_plus",
        "skip_chapters_patron_prompt", "skip_chapters_plus_prompt",
        "upgrade_experiment_paywall_button",
        "upgrade_experiment_reviews_review_text_2", "watch_source_plus_info",
        "watch_source_refresh_account_info", "whats_new_page_one_7_20",
        "beta_purchase_disabled", "bookmarks_early_access_locked_message",
        "bookmarks_locked_message", "cancel_subscription_help_title",
        "cancel_subscription_offer_success_view_description",
        "cancel_subscription_offer_yearly_success_view_description",
        "playback_2024_plus_upsell_description",
        "playback_2025_plus_thanks_title", "patron_callout",
        "plus_feature_card_text_desktop",
        "plus_marketing_updated_desktop_apps_description",
        "upgrade_experiment_reviews_review_text_5",
    ]

    /// Every user-visible string-table value that says "Pocket Casts" must sit
    /// on the explicit keep list. Catches FUTURE occurrences too: an upstream
    /// merge that reintroduces the old app name in a new or existing key goes
    /// red here, not just the keys this rename touched.
    func test_noUnexpectedPocketCastsValues_inAnyLocale() throws {
        var failures: [String] = []
        for (lproj, table, dict) in try stringsDictionaries(tables: ["Localizable", "InfoPlist", "Intents"]) {
            for (key, value) in dict where containsPocketCasts(value) {
                guard Self.allowedPocketCastsKeys.contains(key) else {
                    failures.append("\(lproj)/\(table)/\(key) = \(value)")
                    continue
                }
            }
        }
        XCTAssertTrue(failures.isEmpty,
                      "unexpected \"Pocket Casts\" user-visible values (\(failures.count)) — rename them or add them to the hold list explicitly:\n" + failures.joined(separator: "\n"))
    }

    func test_renamedKeys_noLongerSayPocketCasts_inAnyLocale() throws {
        var failures: [String] = []
        for (lproj, dict) in try stringsDictionaries() {
            for key in Self.renamedKeys {
                guard let value = dict[key] else { continue } // a locale may legitimately lack a key
                if value.contains("Pocket Casts") {
                    failures.append("\(lproj)/\(key) = \(value)")
                }
            }
        }
        XCTAssertTrue(failures.isEmpty,
                      "renamed keys still say \"Pocket Casts\" (\(failures.count)):\n" + failures.joined(separator: "\n"))
    }

    /// The renamed Swift literals are runtime strings; pin the testable ones.
    func test_renamedSwiftLiterals_sayAuris() {
        XCTAssertEqual(DatabaseExport().exportName, "Auris Export")
    }

    /// The watch-face complication picker shows the descriptor's displayName.
    /// The watch target is not linked into this test bundle, so the check
    /// reads the source literal straight from the checkout.
    func test_watchComplicationDisplayName_saysAuris() throws {
        let source = try XCTContext.runActivity(named: "read ComplicationController.swift") { _ in
            let url = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // .../Tests/Rename
                .deletingLastPathComponent() // .../Tests
                .deletingLastPathComponent() // PocketCastsTests
                .deletingLastPathComponent() // repo root
                .appendingPathComponent("Pocket Casts Watch App/Complication/ComplicationController.swift")
            return try String(contentsOf: url, encoding: .utf8)
        }
        XCTAssertFalse(containsPocketCasts(source),
                       "ComplicationController.swift still names the app \"Pocket Casts\" — the complication picker displayName must say Auris")
    }

    /// The hold decision only survives if the held keys still say
    /// "Pocket Casts" — a rename that silently swept a held key (it happened
    /// during this branch's first pass) must fail. Every allowed key that a
    /// locale defines must still contain the old name, normalised the same
    /// way the catch-all guard matches it.
    func test_heldKeys_stillSayPocketCasts() throws {
        var failures: [String] = []
        let dicts = try stringsDictionaries()
        // Some held keys never contained the name in the first place (or only
        // in some locales — e.g. "PC" in the English testimonial). The hold
        // preserves whatever that locale had, so enforce only where the
        // English value actually says the old name.
        let enforce = Set(Self.allowedPocketCastsKeys.filter { key in
            dicts.first { $0.name == "en" }.map { en in
                (en.dict[key].map { containsPocketCasts($0) || $0.range(of: "Pocket Cast", options: .caseInsensitive) != nil } ?? false)
            } ?? false
        })
        for (lproj, dict) in dicts {
            for key in Self.allowedPocketCastsKeys where enforce.contains(key) {
                guard let value = dict[key] else { continue }
                let saysLegacyName = containsPocketCasts(value)
                    || value.range(of: "Pocket Cast", options: .caseInsensitive) != nil
                if !saysLegacyName {
                    failures.append("\(lproj)/\(key) = \(value)")
                }
            }
        }
        XCTAssertTrue(failures.isEmpty,
                      "held keys were renamed — they must keep saying \"Pocket Casts\" (\(failures.count)):\n" + failures.joined(separator: "\n"))
    }

    /// Demonstrates the normalisation: the guard sees the old name through
    /// non-breaking and narrow spaces and any case, the way upstream
    /// translations actually write it.
    func test_normalisation_catchesNbspAndCaseVariants() {
        XCTAssertTrue(containsPocketCasts("Pocket Casts"))
        XCTAssertTrue(containsPocketCasts("Pocket\u{00A0}Casts"))
        XCTAssertTrue(containsPocketCasts("Pocket\u{202F}Casts"))
        XCTAssertTrue(containsPocketCasts("IMPORT TO POCKET CASTS"))
        XCTAssertFalse(containsPocketCasts("Auris"))
    }
}
