import Foundation
@testable import PocketCastsUtils
import XCTest

/// Reads the app's log lines for one test, without any hook on the logger.
///
/// `init(marker:)` logs a unique marker line and remembers it; `text()` returns
/// the log from that marker on, taken from the logger's own merged view of the
/// backup and main files (`loadLogFileAsString`, which flushes first). So a
/// rotation mid-test does not lose the marker: it moves to the backup file and
/// the merged view still has it. If the marker cannot be found in that view the
/// test fails rather than inspecting unrelated text.
///
/// `@testable` only for the logger's completion API, which is public; kept for
/// symmetry with other test helpers that reach internals.
final class LogLineObserver {
    private let marker: String

    /// Logs a unique marker and starts observing from it.
    init(marker: String) {
        // The UUID makes the marker unmistakable across tests and across runs.
        self.marker = "LOG-OBSERVER-MARKER \(UUID().uuidString) \(marker)"
        FileLog.shared.addMessage(self.marker)
    }

    /// The log text from the marker on. Fails the test when the marker isn't
    /// found or the logger doesn't answer in time.
    func text(file: StaticString = #filePath, line: UInt = #line) -> String {
        let merged = Self.mergedLogText()
        guard let merged else {
            XCTFail("the logger did not flush within 5 seconds", file: file, line: line)
            return ""
        }
        guard let range = merged.range(of: marker, options: .backwards) else {
            XCTFail("log marker not found in the merged log", file: file, line: line)
            return ""
        }
        return String(merged[range.upperBound...])
    }

    /// Lines logged after the marker, split on newlines.
    func lines(file: StaticString = #filePath, line: UInt = #line) -> [String] {
        text(file: file, line: line)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
    }

    func contains(_ needle: String, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        text(file: file, line: line).contains(needle)
    }

    func tail(_ n: Int = 40, file: StaticString = #filePath, line: UInt = #line) -> String {
        lines(file: file, line: line).suffix(n).joined(separator: " | ")
    }

    /// The logger's merged backup-plus-main text, after its buffer is flushed.
    /// Blocking, through the completion API (the async variant needs an async
    /// context, which these assertions don't have). Nil when it doesn't answer
    /// within 5 seconds.
    private static func mergedLogText() -> String? {
        let box = LockedBox<String?>(nil)
        FileLog.shared.loadLogFileAsString { box.set($0) }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, box.value == nil {
            usleep(20_000)
        }
        return box.value
    }

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ initial: Value) { stored = initial }
        var value: Value { lock.lock(); defer { lock.unlock() }; return stored }
        func set(_ v: Value) { lock.lock(); stored = v; lock.unlock() }
    }
}
