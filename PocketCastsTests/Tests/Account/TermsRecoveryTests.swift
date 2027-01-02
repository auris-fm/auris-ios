import XCTest
@testable import podcasts

/// accounts.md "After Not now": the hold stays visible and reachable —
/// Settings row, account row, held-action re-offer, `terms_outdated` rendering, the
/// one-shot background notification and its reset when the notice is opened or agreed.
final class TermsRecoveryTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "TermsRecoveryTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { [defaults, suiteName] in
            defaults?.removePersistentDomain(forName: suiteName)
        }
    }

    // MARK: Held state

    func test_heldOnlyWhenSignedInAndTermsNotCurrent() {
        XCTAssertFalse(TermsRecovery.isHeld(isSignedIn: true, termsCurrent: true))
        XCTAssertTrue(TermsRecovery.isHeld(isSignedIn: true, termsCurrent: false))
        XCTAssertFalse(TermsRecovery.isHeld(isSignedIn: false, termsCurrent: false), "signed out is never held")
        XCTAssertFalse(TermsRecovery.isHeld(isSignedIn: false, termsCurrent: true))
    }

    func test_settingsAndAccountRowsShowOnlyWhileHeld() {
        XCTAssertTrue(TermsRecovery.showsSettingsRow(isSignedIn: true, termsCurrent: false))
        XCTAssertTrue(TermsRecovery.showsAccountRow(isSignedIn: true, termsCurrent: false))
        XCTAssertFalse(TermsRecovery.showsSettingsRow(isSignedIn: true, termsCurrent: true))
        XCTAssertFalse(TermsRecovery.showsAccountRow(isSignedIn: true, termsCurrent: true))
        XCTAssertFalse(TermsRecovery.showsSettingsRow(isSignedIn: false, termsCurrent: false))
        XCTAssertFalse(TermsRecovery.showsAccountRow(isSignedIn: false, termsCurrent: false))
    }

    // MARK: terms_outdated rendering

    func test_spokenTemplateKeyIsTermsOutdatedForegroundAndBackground() {
        XCTAssertEqual(TermsRecovery.spokenTemplateKey(appInForeground: true), "cloud_error_terms_outdated")
        XCTAssertEqual(TermsRecovery.spokenTemplateKey(appInForeground: false), "cloud_error_terms_outdated_background")
        XCTAssertEqual(TermsRecovery.code, "terms_outdated")
    }

    /// The two new lines exist in the 11 VoiceTemplates locales (the missing six fall
    /// back to the earcon by design), and they are not the generic line.
    func test_termsOutdatedLinesExistInEveryVoiceTemplatesLocale() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let templatesDir = repoRoot.appendingPathComponent("podcasts")
        let files = try FileManager.default.contentsOfDirectory(at: templatesDir, includingPropertiesForKeys: nil)
        let voiceTemplates = files.filter { $0.pathExtension == "lproj" }
            .map { $0.appendingPathComponent("VoiceTemplates.strings") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertEqual(voiceTemplates.count, 11, "the 11 VoiceTemplates locales")
        for file in voiceTemplates {
            let contents = try String(contentsOf: file, encoding: .utf8)
            XCTAssertTrue(contents.contains("\"cloud_error_terms_outdated\""), "\(file.path) has the foreground line")
            XCTAssertTrue(contents.contains("\"cloud_error_terms_outdated_background\""), "\(file.path) has the background line")
        }
    }

    /// The Settings row copy is in all 17 Localizable locales.
    func test_settingsRowCopyIsInEveryLocalizableLocale() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let podcasts = repoRoot.appendingPathComponent("podcasts")
        let files = try FileManager.default.contentsOfDirectory(at: podcasts, includingPropertiesForKeys: nil)
        let localizables = files.filter { $0.pathExtension == "lproj" }
            .map { $0.appendingPathComponent("Localizable.strings") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertEqual(localizables.count, 17, "the 17 Localizable locales")
        for file in localizables {
            let contents = try String(contentsOf: file, encoding: .utf8)
            XCTAssertTrue(contents.contains("terms_recovery_settings_row"), "\(file.path) has the Settings row copy")
            XCTAssertTrue(contents.contains("terms_recovery_notification_title"), "\(file.path) has the notification title")
            XCTAssertTrue(contents.contains("terms_recovery_notification_body"), "\(file.path) has the notification body")
        }
    }

    // MARK: The refusal answer (assembly branch)

    @MainActor
    func test_respondToRefusal_foregroundPresents_backgroundPosts() {
        var presented = 0
        var posted = 0
        TermsRecovery.respondToRefusal(appIsActive: true, present: { presented += 1 }, postNotification: { posted += 1 })
        XCTAssertEqual(presented, 1)
        XCTAssertEqual(posted, 0, "foreground opens the notice, never posts")
        presented = 0
        TermsRecovery.respondToRefusal(appIsActive: false, present: { presented += 1 }, postNotification: { posted += 1 })
        XCTAssertEqual(presented, 0, "background posts, never presents")
        XCTAssertEqual(posted, 1)
    }

    // MARK: Notification content (the tap must reach the notice)

    func test_notificationContentCarriesTheDeepLinkCategoryAndDestination() {
        let content = TermsRecoveryNotifier.notificationContent()
        XCTAssertEqual(content.categoryIdentifier, NotificationsHelper.NotificationsCategory.deepLink.rawValue,
                       "without the deepLink category the tap goes to the episode handler and the link never fires")
        XCTAssertEqual(content.userInfo["destination_url"] as? String, TermsRecoveryNotifier.deepLink)
        XCTAssertEqual(content.title, L10n.termsRecoveryNotificationTitle)
        XCTAssertEqual(content.body, L10n.termsRecoveryNotificationBody)
    }

    // MARK: One-shot background notification

    func test_notificationDueOnlyWhenHeldAuthorizedAndNotYetNotified() {
        XCTAssertTrue(TermsRecoveryNotifier.shouldPost(isHeld: true, authorized: true, alreadyNotified: false))
        XCTAssertFalse(TermsRecoveryNotifier.shouldPost(isHeld: true, authorized: true, alreadyNotified: true),
                       "at most one notification until the notice is opened or the user agrees")
        XCTAssertFalse(TermsRecoveryNotifier.shouldPost(isHeld: true, authorized: false, alreadyNotified: false),
                       "with notifications off it posts none")
        XCTAssertFalse(TermsRecoveryNotifier.shouldPost(isHeld: false, authorized: true, alreadyNotified: false))
    }

    /// The app-level observer (SceneDelegate) spends the allowance when the session ends —
    /// agreeing or ANY sign-out (forced included) — with no view controller involved.
    func test_observeSessionChanges_clearsOnAgreeAndOnAnySignOut() throws {
        let center = NotificationCenter()
        TermsRecoveryNotifier.stopObservingSessionChanges(center: center)
        TermsRecoveryNotifier.observeSessionChanges(defaults: defaults, center: center)
        addTeardownBlock {
            TermsRecoveryNotifier.stopObservingSessionChanges(center: center)
        }

        TermsRecoveryNotifier.markNotified(defaults: defaults)
        center.post(name: .accountTermsAccepted, object: defaults)
        XCTAssertFalse(TermsRecoveryNotifier.wasNotified(defaults: defaults),
                       "agreeing clears the one-shot allowance")

        TermsRecoveryNotifier.markNotified(defaults: defaults)
        center.post(name: .userLoginDidChange, object: nil)
        XCTAssertFalse(TermsRecoveryNotifier.wasNotified(defaults: defaults),
                       "any sign-out (forced included) clears the one-shot allowance")

        // Another domain's fact is not this session's: the post names the domain written.
        TermsRecoveryNotifier.markNotified(defaults: defaults)
        center.post(name: .accountTermsAccepted, object: UserDefaults(suiteName: "other-\(UUID().uuidString)")!)
        XCTAssertTrue(TermsRecoveryNotifier.wasNotified(defaults: defaults),
                      "a fact written to another defaults domain is not this session")
    }

    func test_notifiedFlagResetAllowsANewNotification() {
        XCTAssertFalse(TermsRecoveryNotifier.wasNotified(defaults: defaults))
        TermsRecoveryNotifier.markNotified(defaults: defaults)
        XCTAssertTrue(TermsRecoveryNotifier.wasNotified(defaults: defaults))
        XCTAssertFalse(TermsRecoveryNotifier.shouldPost(isHeld: true, authorized: true,
                                                        alreadyNotified: TermsRecoveryNotifier.wasNotified(defaults: defaults)))
        // The notice is opened without agreeing: the flag clears and the next refusal may
        // post one again (accounts.md "After Not now" reset case).
        TermsRecoveryNotifier.clearNotified(defaults: defaults)
        XCTAssertTrue(TermsRecoveryNotifier.shouldPost(isHeld: true, authorized: true,
                                                       alreadyNotified: TermsRecoveryNotifier.wasNotified(defaults: defaults)))
    }
}
