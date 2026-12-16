import XCTest

/// Every `.strings` table in the repo is an XML plist whose entries must live INSIDE the
/// `<dict>`. A key appended after `</plist>` parses away silently: the table loads without
/// error and the key falls back to English — exactly the regression that shipped in
/// zh-Hant's Localizable (four onboarding keys after the closing tag, found by review).
final class StringsTableStructureTests: XCTestCase {
    func test_noStringsTableHasContentAfterPlistClose() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // .../Tests/Rename
            .deletingLastPathComponent() // .../Tests
            .deletingLastPathComponent() // PocketCastsTests
            .deletingLastPathComponent() // repo root
        var failures: [String] = []
        var checked = 0
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let file = enumerator?.nextObject() as? URL {
            guard file.pathExtension == "strings" else { continue }
            let relative = file.path.replacingOccurrences(of: root.path + "/", with: "")
            guard !relative.hasPrefix(".") else { continue }
            // Build scratch (cloned packages, derived data) must never be swept.
            guard !relative.contains("/.build/"), !relative.hasPrefix("SourcePackages/"),
                  !relative.hasPrefix("dd-"), !relative.hasPrefix("spm-") else { continue }
            guard let text = try? String(contentsOf: file, encoding: .utf8) else {
                failures.append("\(relative): unreadable as UTF-8")
                continue
            }
            checked += 1
            // Old-style (OpenStep) tables have no plist wrapper; only XML-plist tables
            // can hide keys after the closing tag.
            guard text.contains("<plist") else { continue }
            guard let closeRange = text.range(of: "</plist>") else {
                failures.append("\(relative): XML plist but no </plist> closing tag")
                continue
            }
            let trailing = text[closeRange.upperBound...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trailing.isEmpty {
                failures.append("\(relative): content after </plist> — \(trailing.prefix(60))")
            }
        }
        XCTAssertGreaterThan(checked, 40, "the sweep must cover every locale's tables, found only \(checked)")
        XCTAssertTrue(failures.isEmpty,
                      "keys after </plist> silently fall back to English:\n" + failures.joined(separator: "\n"))
    }
}
