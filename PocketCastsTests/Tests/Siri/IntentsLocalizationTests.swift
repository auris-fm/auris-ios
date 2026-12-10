import XCTest

/// ITMS-90626 regression guard: every custom intent in the intent definition
/// must have its localized title AND description present in every locale the
/// app ships. Apple rejects deliveries when a locale ships in the bundle
/// without these strings.
final class IntentsLocalizationTests: XCTestCase {
    func testEveryShippedLocaleLocalizesEveryIntentStringWithMatchingPlaceholders() throws {
        let main = Bundle.main
        let defURL = try XCTUnwrap(main.url(forResource: "Intents", withExtension: "intentdefinition"))
        let data = try Data(contentsOf: defURL)
        let plist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let intents = try XCTUnwrap(plist["INIntents"] as? [[String: Any]])

        var requiredKeys: Set<String> = []
        var intentNames: [String] = []
        var unkeyed: [String] = []
        for intent in intents {
            guard let name = intent["INIntentName"] as? String else { continue }
            intentNames.append(name)
            if let titleID = intent["INIntentTitleID"] as? String, !titleID.isEmpty {
                requiredKeys.insert(titleID)
            } else {
                unkeyed.append("\(name): title")
            }
            if let descID = intent["INIntentDescriptionID"] as? String, !descID.isEmpty {
                requiredKeys.insert(descID)
            } else {
                unkeyed.append("\(name): description")
            }
        }
        XCTAssertTrue(unkeyed.isEmpty, "intents without localization keys cannot be checked per locale:\n" + unkeyed.joined(separator: "\n"))
        XCTAssertFalse(intentNames.isEmpty, "no custom intents found in the intent definition")
        XCTAssertFalse(requiredKeys.isEmpty, "no localized title/description keys found in the intent definition")

        // The development region is the source of truth for the full key set
        // and for which placeholders each value may use.
        let enPath = main.path(forResource: "en", ofType: "lproj").map {
            ($0 as NSString).appendingPathComponent("Intents.strings")
        }
        let english = try XCTUnwrap(enPath.flatMap { NSDictionary(contentsOfFile: $0) as? [String: String] },
                                    "en.lproj/Intents.strings missing or unparseable")
        func placeholders(of value: String) -> [String] {
            guard let regex = try? NSRegularExpression(pattern: "\\$\\{([^}]+)\\}") else { return [] }
            let ns = value as NSString
            return regex.matches(in: value, range: NSRange(location: 0, length: ns.length))
                .filter { $0.range(at: 1).location != NSNotFound }
                .map { ns.substring(with: $0.range(at: 1)) }
        }

        let shipped = try XCTUnwrap(main.localizations, "host app reports no localizations")
        XCTAssertFalse(shipped.isEmpty, "host app reports no localizations")

        var failures: [String] = []
        for locale in shipped {
            // The development region falls back to the values inside the
            // intent definition itself; Apple's ITMS-90626 checks the
            // explicit localizations, and Base has no Intents.strings by
            // design on this project.
            if locale == "Base" { continue }
            let lprojPath = main.path(forResource: locale, ofType: "lproj")
            guard let lprojPath else {
                failures.append("\(locale): no .lproj directory")
                continue
            }
            let stringsPath = (lprojPath as NSString).appendingPathComponent("Intents.strings")
            guard FileManager.default.fileExists(atPath: stringsPath) else {
                failures.append("\(locale): Intents.strings missing entirely")
                continue
            }
            guard let dict = NSDictionary(contentsOfFile: stringsPath) as? [String: String] else {
                failures.append("\(locale): Intents.strings not parseable as a strings dictionary")
                continue
            }
            for key in requiredKeys.sorted() where dict[key] == nil || dict[key]?.isEmpty == true {
                failures.append("\(locale): missing value for key \(key)")
            }
            // Full key parity with the development region: a locale that
            // ships must localize every key, not just the intent titles and
            // descriptions.
            for key in english.keys.sorted() where dict[key] == nil {
                failures.append("\(locale): missing key \(key) (present in en)")
            }
            // Placeholders must match en exactly: Siri cannot fill a
            // placeholder that is not a parameter of the response.
            for (key, enValue) in english.sorted(by: { $0.key < $1.key }) {
                guard let value = dict[key] else { continue }
                if placeholders(of: value).sorted() != placeholders(of: enValue).sorted() {
                    failures.append("\(locale): key \(key) placeholders \(placeholders(of: value).sorted()) do not match en \(placeholders(of: enValue).sorted())")
                }
            }
        }

        XCTAssertTrue(failures.isEmpty, "ITMS-90626: incomplete Siri intent localizations:\n" + failures.joined(separator: "\n"))
    }
}
