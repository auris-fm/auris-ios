import XCTest
@testable import podcasts

/// Matches the app name in every rendering locales use: plain space, the
/// non-breaking space (U+00A0) and narrow no-break space (U+202F) that
/// upstream's widow prevention inserts, and any letter case (e.g.
/// "IMPORT TO POCKET CASTS").
private func containsPocketCasts(_ value: String) -> Bool {
    value.range(of: "Pocket[\\s\u{00A0}\u{202F}]Casts", options: [.regularExpression, .caseInsensitive]) != nil
}

/// Guard for the in-app "Pocket Casts" → "Auris" rename.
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
        "import_instructions_breaker",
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

    /// Tables that can carry the app name. The xcstrings sleep-timer copy
    /// compiles to a per-locale AppIntents.strings in the bundle.
    private static let sweptTables = ["Localizable", "InfoPlist", "Intents", "AppIntents"]

    /// Every (localization, table) pair the bundle actually ships must be
    /// swept: iterate the bundle's localizations, enumerate what each .lproj
    /// offers, and fail loudly on any table that exists but is not loaded —
    /// so a bundling change cannot silently narrow the sweep.
    private func stringsDictionaries(tables: [String]) throws -> [(name: String, table: String, dict: [String: String])] {
        let bundle = Bundle.main
        var result: [(String, String, [String: String])] = []
        var offered: Set<String> = []
        for localization in bundle.localizations {
            guard let lprojPath = bundle.path(forResource: localization, ofType: "lproj"),
                  let lprojFiles = try? FileManager.default.contentsOfDirectory(atPath: lprojPath) else { continue }
            for table in tables {
                let fileName = "\(table).strings"
                guard lprojFiles.contains(fileName) else { continue }
                offered.insert("\(localization)/\(table)")
                guard let path = bundle.path(forResource: table, ofType: "strings", inDirectory: nil, forLocalization: localization),
                      let dict = NSDictionary(contentsOfFile: path) as? [String: String] else {
                    XCTFail("the \(localization) \(fileName) is shipped in the bundle but could not be loaded")
                    continue
                }
                result.append((localization, table, dict))
            }
        }
        var swept: Set<String> = []
        for (name, table, _) in result { swept.insert("\(name)/\(table)") }
        XCTAssertEqual(offered, swept,
                       "the sweep must cover every table the bundle offers; missed: \(offered.subtracting(swept).sorted())")
        XCTAssertGreaterThanOrEqual(result.count, 4, "the rename guard must check more than one locale and table")
        return result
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

    /// Static label text lives in XIBs/storyboards and bundle display names
    /// in the targets' Info.plists — outside every strings table, so the
    /// table sweep cannot see them. This walks the checkout's interface
    /// files and plists and fails on the old name. The hold is on the
    /// PRODUCT name, not the file: "Pocket Casts Plus" mentions are held by
    /// the ruling; any other "Pocket Casts" occurrence fails.
    static let heldProductName = "Pocket[\\s\u{00A0}\u{202F}]Casts Plus"

    func test_noUnexpectedPocketCastsText_inXibsStoryboardsAndPlists() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // .../Tests/Rename
            .deletingLastPathComponent() // .../Tests
            .deletingLastPathComponent() // PocketCastsTests
            .deletingLastPathComponent() // repo root
        var failures: [String] = []
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let file = enumerator?.nextObject() as? URL {
            let ext = file.pathExtension
            guard ext == "xib" || ext == "storyboard" || file.lastPathComponent == "Info.plist" else { continue }
            let relative = file.path.replacingOccurrences(of: root.path + "/", with: "")
            guard !relative.hasPrefix(".") else { continue }
            let text = try String(contentsOf: file, encoding: .utf8)
            let withoutHeldProduct = text.replacingOccurrences(
                of: Self.heldProductName,
                with: "Plus",
                options: .regularExpression)
            if containsPocketCasts(withoutHeldProduct) {
                failures.append(relative)
            }
        }
        XCTAssertTrue(failures.isEmpty,
                      "interface files and plists still say \"Pocket Casts\" (only \"Pocket Casts Plus\" is held):\n" + failures.joined(separator: "\n"))
    }

    /// The microphone prompt must never claim recordings are "never recorded
    /// or shared": that claim is false once Share voice recordings is on.
    /// Checks the plist and every localized InfoPlist copy.
    func test_noMicPromptClaimsRecordingsAreNeverShared() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // .../Tests/Rename
            .deletingLastPathComponent() // .../Tests
            .deletingLastPathComponent() // PocketCastsTests
            .deletingLastPathComponent() // repo root
        var failures: [String] = []
        let forbidden = ["never recorded or shared", "processed entirely on-device"]
        // The prompt quotes the Share-voice-recordings switch; quote and switch
        // must be the app's own label so the two can't drift apart. Each locale
        // is checked against its own label value, falling back to English where
        // the switch is not localized yet — translating the switch later forces
        // the prompt copy to change with it.
        let fallbackLabel = try XCTUnwrap(
            Self.localizableString(root: root, locale: "en", key: "voice_sharing_account_enroll"),
            "the Share voice recordings label is missing from en.lproj")
        for file in [root.appendingPathComponent("podcasts/podcasts-Info.plist")]
            + FileManager.default.enumerator(at: root.appendingPathComponent("podcasts"), includingPropertiesForKeys: nil)!
                .allObjects
                .compactMap({ $0 as? URL })
                .filter({ $0.lastPathComponent == "InfoPlist.strings" }) {
            let text = try String(contentsOf: file, encoding: .utf8)
            for phrase in forbidden where text.lowercased().contains(phrase) {
                failures.append("\(file.lastPathComponent): \(phrase)")
            }
            if Self.hasMicEntry(text) {
                let locale = file.deletingLastPathComponent().lastPathComponent.replacingOccurrences(of: ".lproj", with: "")
                let expected = Self.localizableString(root: root, locale: locale == "podcasts" ? "en" : locale, key: "voice_sharing_account_enroll") ?? fallbackLabel
                guard let value = Self.micValue(in: text) else {
                    failures.append("\(locale): no mic value found")
                    continue
                }
                // The switch name must be the label itself: it either sits inside
                // the locale's quotation marks or, unquoted (English), follows
                // the verb that turns the switch on.
                let openings = ["\"", "\u{201C}", "\u{201E}", "\u{00AB}", "\u{300C}", "\u{300E}"]
                let spaces = ["", "\u{00A0}", "\u{202F}", " "]
                let quotedOK = openings.contains { opening in
                    spaces.contains { space in
                        value.range(of: opening + space + expected) != nil
                    }
                }
                let bareOK = value.contains("turn on " + expected)
                if !quotedOK && !bareOK {
                    failures.append("\(locale): mic prompt does not quote the switch label \(expected)")
                }
            }
        }
        XCTAssertTrue(failures.isEmpty,
                      "the mic prompt still claims audio is never recorded or shared or does not quote the switch label:\n" + failures.joined(separator: "\n"))
    }

    private static func hasMicEntry(_ text: String) -> Bool {
        text.contains("NSMicrophoneUsageDescription")
    }

    /// The microphone-prompt value from an InfoPlist.strings text, in either
    /// the old-style `NSMicrophoneUsageDescription = "value";` format or the
    /// plist `<key>…</key><string>value</string>` format.
    private static func micValue(in text: String) -> String? {
        let lines = text.split(separator: "\n").map(String.init)
        for (index, line) in lines.enumerated() where line.hasPrefix("NSMicrophoneUsageDescription = ") {
            return String(line.dropFirst("NSMicrophoneUsageDescription = ".count).dropLast(2))
        }
        for (index, line) in lines.enumerated() where line.trimmingCharacters(in: .whitespaces) == "<key>NSMicrophoneUsageDescription</key>" {
            guard index + 1 < lines.count else { return nil }
            var value = lines[index + 1].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("<string>") { value.removeFirst("<string>".count) }
            if value.hasSuffix("</string>") { value.removeLast("</string>".count) }
            return value
        }
        return nil
    }

    /// Reads one key from a locale's Localizable.strings (old-style `key = "value";`).
    /// Locale may also be "podcasts" (the plist path); that reads English.
    private static func localizableString(root: URL, locale: String, key: String) -> String? {
        let url = root.appendingPathComponent("podcasts/\(locale == "podcasts" ? "en" : locale).lproj/Localizable.strings")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            guard line.hasPrefix("\"\(key)\" = ") else { continue }
            let value = line.dropFirst(key.count + 6).dropLast(2)
            return String(value)
        }
        return nil
    }

    /// Every user-visible string-table value that says "Pocket Casts" must sit
    /// on the explicit keep list. Note import_instructions_apple_podcasts_steps:
    /// it quotes the name of the Shortcuts artifact users install, which is
    /// still literally "Apple Podcasts to Pocket Casts" (hosted via
    /// pocketcasts.com) — the quoted artifact name stays literal until the
    /// shortcut is re-published under the new name. Catches FUTURE occurrences too: an upstream
    /// merge that reintroduces the old app name in a new or existing key goes
    /// red here, not just the keys this rename touched.
    /// The Apple Podcasts steps quote the Shortcuts artifact users install,
    /// which is still literally "Apple Podcasts to Pocket Casts" (hosted via
    /// pocketcasts.com) — that quoted name stays until the shortcut is
    /// re-published. Strip it (the quoted name is "Apple Podcasts" + one
    /// linking word + "Pocket Casts" in every locale) before matching, so
    /// only the APP-referential mentions in the same value go red.
    static let quotedShortcutName = "Apple[\\s\u{00A0}\u{202F}]Podcasts[\\s\u{00A0}\u{202F}]\\S+[\\s\u{00A0}\u{202F}]Pocket[\\s\u{00A0}\u{202F}]Casts"

    func test_noUnexpectedPocketCastsValues_inAnyLocale() throws {
        var failures: [String] = []
        for (lproj, table, dict) in try stringsDictionaries(tables: ["Localizable", "InfoPlist", "Intents"]) {
            for (key, value) in dict {
                let matched = key == "import_instructions_apple_podcasts_steps"
                    ? value.replacingOccurrences(of: Self.quotedShortcutName, with: "", options: .regularExpression)
                    : value
                guard containsPocketCasts(matched) else { continue }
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
                if containsPocketCasts(value) {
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
