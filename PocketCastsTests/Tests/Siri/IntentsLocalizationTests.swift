import XCTest

/// ITMS-90626 regression guard: every custom intent in the intent definition
/// must have its localized title AND description present in every locale the
/// app ships. Apple rejects deliveries when a locale ships in the bundle
/// without these strings.
final class IntentsLocalizationTests: XCTestCase {
    func testEveryShippedLocaleLocalizesEveryCustomIntentTitleAndDescription() throws {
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
        try XCTUnwrap(!intentNames.isEmpty, "no custom intents found in the intent definition")
        try XCTUnwrap(!requiredKeys.isEmpty, "no localized title/description keys found in the intent definition")

        let shipped = try XCTUnwrap(main.localizations, "host app reports no localizations")
        try XCTUnwrap(!shipped.isEmpty)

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
        }

        XCTAssertTrue(failures.isEmpty, "ITMS-90626: incomplete Siri intent localizations:\n" + failures.joined(separator: "\n"))
    }
}
