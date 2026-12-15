import XCTest
@testable import podcasts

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
        "beta_purchase_disabled", "bookmarks_early_access_locked_message",
        "bookmarks_locked_message", "cancel_confirm_item_uploads",
        "cancel_confirm_item_web_player", "cancel_subscription_help_title",
        "cancel_subscription_offer_success_view_description",
        "cancel_subscription_offer_yearly_success_view_description",
        "create_account_app_store_error_message",
        "eac_informational_view_modal_description",
        "file_upload_no_files_description", "generated_transcripts_overlay_title",
        "how_to_upload_share_action_image_center_text",
        "how_to_upload_share_action_instruction",
        "import_instructions_apple_podcasts_steps", "import_instructions_breaker",
        "import_instructions_castbox", "import_instructions_castro",
        "import_instructions_overcast", "import_podcasts_description_new",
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

    private func stringsDictionaries() throws -> [(name: String, dict: [String: String])] {
        let bundle = Bundle.main
        let lprojNames = ["en", "de", "es", "es-MX", "fr", "fr-CA", "it", "ja", "ko", "nl", "pt-BR", "ru", "sv", "ca", "yue", "zh-Hans", "zh-Hant"]
        var result: [(String, [String: String])] = []
        for lproj in lprojNames {
            guard let path = bundle.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: lproj),
                  let dict = NSDictionary(contentsOfFile: path) as? [String: String] else {
                if lproj == "en" {
                    XCTFail("the English Localizable.strings must be present in the app bundle")
                }
                continue
            }
            result.append((lproj, dict))
        }
        XCTAssertGreaterThanOrEqual(result.count, 2, "the rename guard must check more than one locale")
        return result.map { ($0.0, $0.1) }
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

    func test_heldKeys_stillPresent() throws {
        // Sanity: the hold list must survive untouched — if one of these goes
        // missing entirely the rename went too far.
        let (_, en) = try XCTUnwrap(try stringsDictionaries().first { $0.name == "en" })
        for key in ["pocket_casts_plus", "plus_champion", "onboarding_quote_author", "upgrade_experiment_reviews_review_text_2", "plus_promo_paragraph"] {
            XCTAssertNotNil(en[key], "held key \(key) vanished from en.lproj/Localizable.strings")
        }
    }
}
