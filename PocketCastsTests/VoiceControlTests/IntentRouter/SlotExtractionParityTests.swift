import XCTest
@testable import podcasts

/// Parity against the shared slot-extraction fixture
/// (core `training/function-call/tests/fixtures/slot_extraction.json`,
/// copied byte-identical from core `trainer-slot-rules` `e44cb479`; re-vendor from core main when PR 410 merges and pin that sha. Every case must behave identically:
/// `params: null` is a slot failure, any object must match key for key.
final class SlotExtractionParityTests: XCTestCase {
    private func loadFixture() throws -> [[String: Any]] {
        let url = try XCTUnwrap(
            Bundle(for: SlotExtractionParityTests.self)
                .url(forResource: "slot_extraction", withExtension: "json")
        )
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
    }

    func test_fixtureCasesMatch() throws {
        let cases = try loadFixture()
        XCTAssertEqual(cases.count, 101)
        for (index, entry) in cases.enumerated() {
            let tool = try XCTUnwrap(entry["tool"] as? String, "case \(index)")
            let action = try XCTUnwrap(entry["action"] as? String, "case \(index)")
            let utterance = try XCTUnwrap(entry["utterance"] as? String, "case \(index)")
            let call = SlotRepair.extract(tool: tool, action: action, transcript: utterance)
            if entry["params"] == nil || entry["params"] is NSNull {
                XCTAssertNil(call, "case \(index) expected a slot failure: \(utterance)")
                continue
            }
            let expected = try XCTUnwrap(entry["params"] as? [String: Any], "case \(index)")
            let got = try XCTUnwrap(call, "case \(index) expected \(expected), got nil: \(utterance)")
            XCTAssertEqual(got.name, tool, "case \(index): \(utterance)")
            XCTAssertEqual(got.arguments["action"] as? String, action, "case \(index): \(utterance)")
            for (key, value) in expected {
                if let string = value as? String {
                    XCTAssertEqual(got.arguments[key] as? String, string, "case \(index) key \(key): \(utterance)")
                } else {
                    let number = try XCTUnwrap(value as? NSNumber, "case \(index) key \(key)")
                    XCTAssertEqual(got.arguments[key] as? NSNumber, number, "case \(index) key \(key): \(utterance)")
                }
            }
            XCTAssertEqual(got.arguments.count - 1, expected.count, "case \(index) extra slots: \(utterance)")
        }
    }
}
