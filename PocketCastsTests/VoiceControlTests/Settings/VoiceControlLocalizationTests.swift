import XCTest

/// Every user-visible string in the Voice Control UI is localized: the screen title,
/// the settings labels, the status lines, and the sharing text come from `L10n`
/// (and thus from `Localizable.strings`), never from an English literal baked into
/// the source. A literal that stays behind renders in English on a phone set to any
/// other language, the same way the Settings row did.
final class VoiceControlLocalizationTests: XCTestCase {
    /// SwiftUI text APIs: a literal passed straight to one of these is user-visible text
    /// that skipped localization.
    private static let textSinkPatterns = [
        #"\bText\(\s*""#,
        #"\bButton\(\s*""#,
        #"\bLabel\(\s*""#,
        #"\bSection\(\s*""#,
        #"\bToggle\(\s*""#,
        #"\.navigationTitle\(\s*""#,
        #"\.confirmationDialog\(\s*""#,
        #"\balert\(\s*""#,
        #"\bstatusRow\(label:\s*""#,
    ]

    /// Files whose user-facing text is assembled in Swift code instead of a SwiftUI
    /// call (the status lines, the sharing summary/scope/bounds sentences, the
    /// discovery row labels). A literal that reads like English prose in one of these
    /// files is text the user sees untranslated.
    private static let textBuildingFiles = [
        "podcasts/VoiceControl/Settings/VoiceControlSettingsView.swift",
        "podcasts/VoiceControl/VoiceSharing/VoiceSharingSettingsView.swift",
        "podcasts/VoiceControl/VoiceSharing/VoiceSharingSettingsModel.swift",
        "podcasts/VoiceControl/Cloud/DiscoveryResults.swift",
    ]

    /// An English-looking literal: a capitalised word (uppercase followed by lowercase).
    private static let proseLiteralPattern = #""[^"]*[A-Z][a-z]+[^"]*""#

    /// Lines that are diagnostics, not UI text: logs and assertions.
    private static let diagnosticMarkers = ["addMessage", "print(", "assert", "fatalError", "precondition"]

    func test_voiceControlUISourcesHaveNoHardCodedEnglishText() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        // PocketCastsTests/VoiceControlTests/Settings/<file> → repo root
        let repoRoot = try XCTUnwrap(testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path, "could not locate the repo root from \(#filePath)")

        var offenders: [String] = []
        let sinkRegexes = Self.textSinkPatterns.compactMap { try? NSRegularExpression(pattern: $0) }
        let proseRegex = try NSRegularExpression(pattern: Self.proseLiteralPattern)

        let fm = FileManager.default
        let voiceControlRoot = repoRoot + "/podcasts/VoiceControl"
        let enumerator = fm.enumerator(atPath: voiceControlRoot)
        while let relative = enumerator?.nextObject() as? String {
            guard relative.hasSuffix(".swift"), !relative.contains("Vendor/") else { continue }
            let path = voiceControlRoot + "/" + relative
            guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            let fullRelative = "podcasts/VoiceControl/" + relative
            for (index, line) in contents.components(separatedBy: .newlines).enumerated() {
                let code = Self.codePortion(of: line)
                guard !code.isEmpty else { continue }
                if Self.diagnosticMarkers.contains(where: code.contains) { continue }
                let range = NSRange(code.startIndex..., in: code)
                if sinkRegexes.contains(where: { $0.firstMatch(in: code, range: range) != nil }) {
                    offenders.append("\(fullRelative):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
                } else if Self.textBuildingFiles.contains(fullRelative),
                          proseRegex.firstMatch(in: code, range: range) != nil {
                    offenders.append("\(fullRelative):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }

        XCTAssertEqual(offenders, [],
                       "Voice Control UI still has hard-coded English text; move it to Localizable.strings and L10n: \(offenders)")
    }

    /// The line without its `//` comment tail, so a comment mentioning a literal is not
    /// mistaken for the literal itself.
    private static func codePortion(of line: String) -> String {
        guard let comment = line.range(of: "//") else { return line }
        return String(line[..<comment.lowerBound])
    }

    /// The Voice Control strings ship translated: every locale the app ships has a
    /// value for each of the keys this screen reads, and the placeholders (`%1$d`,
    /// `%2$d`) match the English source so a formatter cannot drop a count.
    func test_shippedLocalesLocalizeVoiceControlStringsWithMatchingPlaceholders() throws {
        let main = Bundle.main
        let englishPath = try XCTUnwrap(main.path(forResource: "en", ofType: "lproj").map {
            ($0 as NSString).appendingPathComponent("Localizable.strings")
        })
        let english = try XCTUnwrap(NSDictionary(contentsOfFile: englishPath) as? [String: String],
                                    "en.lproj/Localizable.strings missing or unparseable")

        func placeholders(of value: String) -> [String] {
            guard let regex = try? NSRegularExpression(pattern: "%[0-9]*\\$?[a-z@d]") else { return [] }
            let ns = value as NSString
            return regex.matches(in: value, range: NSRange(location: 0, length: ns.length))
                .map { ns.substring(with: $0.range) }.sorted()
        }

        var failures: [String] = []
        let shipped = (main.localizations ?? [])
            .filter { $0 != "Base" }
            .sorted()
        XCTAssertFalse(shipped.isEmpty, "host app reports no localizations")
        for locale in shipped {
            guard let lprojPath = main.path(forResource: locale, ofType: "lproj") else {
                failures.append("\(locale): no .lproj directory")
                continue
            }
            let stringsPath = (lprojPath as NSString).appendingPathComponent("Localizable.strings")
            guard let dict = NSDictionary(contentsOfFile: stringsPath) as? [String: String] else {
                failures.append("\(locale): Localizable.strings not parseable as a strings dictionary")
                continue
            }
            for key in Self.voiceControlKeys.sorted() {
                guard let enValue = english[key] else {
                    failures.append("\(locale): key \(key) missing from en")
                    continue
                }
                guard let value = dict[key], !value.isEmpty else {
                    failures.append("\(locale): missing value for key \(key)")
                    continue
                }
                if placeholders(of: value) != placeholders(of: enValue) {
                    failures.append("\(locale): key \(key) placeholders \(placeholders(of: value)) do not match en \(placeholders(of: enValue))")
                }
            }
        }
        XCTAssertTrue(failures.isEmpty,
                      "Voice Control strings are not localized in every shipped locale:\n" + failures.joined(separator: "\n"))
    }

    /// The keys the Voice Control UI reads from `Localizable.strings`.
    private static let voiceControlKeys = [
        "voice_control_enable",
        "voice_control_enable_footer",
        "voice_control_wake_word_model",
        "voice_control_speech_recognition_model",
        "voice_control_status",
        "voice_control_status_blocked_model_download",
        "voice_control_status_disabled_in_settings",
        "voice_control_status_blocked_setup",
        "voice_control_status_blocked_phone_call",
        "voice_control_status_blocked_other_app",
        "voice_control_status_blocked_low_power",
        "voice_control_status_blocked_airplay",
        "voice_control_status_blocked",
        "voice_control_status_inactive",
        "voice_control_status_no_microphone",
        "voice_control_status_built_in_microphone",
        "voice_control_status_active_grace",
        "voice_control_status_active_wake_word",
        "voice_control_discovery_scope_library",
        "voice_control_discovery_scope_global",
        "voice_control_discovery_scope_current_episode",
        "voice_control_discovery_source_web",
        "voice_sharing_limits_section_title",
        "voice_sharing_delete_scope_description",
        "voice_sharing_bounds_singular",
        "voice_sharing_bounds_plural",
        "voice_sharing_delete_summary_reconciled_singular",
        "voice_sharing_delete_summary_reconciled_plural",
        "voice_sharing_delete_summary_remaining_singular",
        "voice_sharing_delete_summary_remaining_plural",
        "voice_sharing_delete_summary_incomplete",
        "voice_sharing_delete_summary_refused",
        "voice_sharing_account_title",
        "off",
        "cancel",
        "delete",
    ]
}
