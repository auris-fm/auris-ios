import Foundation
@testable import PocketCastsUtils

/// Reads the app's log lines for one test, without any hook on the logger.
///
/// `start(marker:)` logs a unique marker line and remembers it; `lines()`
/// returns the text the log file holds from that marker on. The marker makes
/// the read independent of anything earlier tests left in the buffer and of
/// the file having rotated since the test began — the marker is written into
/// whichever file is current, and is found by searching the current file.
///
/// `@testable` for `LogFilePaths`: the log file's path is internal to the
/// utils module.
final class LogLineObserver {
    private let marker: String

    /// Logs a unique marker and starts observing from it.
    init(marker: String, file: StaticString = #filePath, line: UInt = #line) {
        // Make the marker unmistakable and unique across tests and runs.
        self.marker = "LOG-OBSERVER-MARKER \(UUID().uuidString) \(marker)"
        FileLog.shared.addMessage(self.marker)
    }

    /// The log text from the marker on, after forcing the buffer to disk.
    func text() -> String {
        Self.flush()
        guard let data = FileManager.default.contents(atPath: LogFilePaths.mainLogFilePath) else { return "" }
        let text = String(decoding: data, as: UTF8.self)
        guard let range = text.range(of: marker, options: .backwards) else { return text }
        return String(text[range.upperBound...])
    }

    /// Lines logged after the marker, split on newlines.
    func lines() -> [String] {
        text().split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    func contains(_ needle: String) -> Bool {
        text().contains(needle)
    }

    func tail(_ n: Int = 40) -> String {
        lines().suffix(n).joined(separator: " | ")
    }

    /// Blocking flush through the completion API (the async variant needs an
    /// async context, which these assertions don't have).
    private static func flush() {
        let done = LockedBox<Bool>(false)
        FileLog.shared.loadLogFileAsString { _ in done.set(true) }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !done.value {
            usleep(20_000)
        }
    }

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ initial: Value) { stored = initial }
        var value: Value { lock.lock(); defer { lock.unlock() }; return stored }
        func set(_ v: Value) { lock.lock(); stored = v; lock.unlock() }
    }
}
