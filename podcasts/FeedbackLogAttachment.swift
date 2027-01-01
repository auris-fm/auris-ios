import Foundation

/// The log file a feedback report carries (feedback-and-error-triage.md, "What the apps send").
///
/// Built from `FileLog`'s main log file: every `addMessage` line already reaches it, and every
/// build writes it. The attachment is redacted first, then each line is cut to 2 KiB, then the
/// newest 256 KiB is kept — so a report never exceeds Sentry's attachment limit.
enum FeedbackLogAttachment {
    /// The most a single line may carry in the attachment, in UTF-8 bytes.
    static let maxLineBytes = 2 * 1024
    /// The attachment is the newest part of the log, up to this many UTF-8 bytes.
    static let maxAttachmentBytes = 256 * 1024

    /// The attachment's name: `<platform>-<version>-<build>-<UTC time to the minute>.log`.
    /// Only those four parts — no user ID, install ID, device name or other identifier.
    static func fileName(version: String = Settings.appVersion(),
                         build: String = Settings.buildNumber(),
                         now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmm'Z'"
        return "ios-\(version)-\(build)-\(formatter.string(from: now)).log"
    }

    /// The attachment's text: redacted, every line cut to 2 KiB, the newest 256 KiB kept.
    static func contents(from log: String) -> String {
        let redacted = DebugLogRedactor.redact(log)
        let cut = redacted.split(separator: "\n", omittingEmptySubsequences: false)
            .map { cutLine(String($0)) }
            .joined(separator: "\n")
        return newest(cut, atMost: maxAttachmentBytes)
    }

    /// Cuts one line to `maxLineBytes` UTF-8 bytes, never mid-character.
    static func cutLine(_ line: String) -> String {
        guard line.utf8.count > maxLineBytes else { return line }
        var cut = ""
        var bytes = 0
        for character in line {
            let width = String(character).utf8.count
            if bytes + width > maxLineBytes { break }
            cut.append(character)
            bytes += width
        }
        return cut
    }

    /// The newest `limit` UTF-8 bytes of `text`, starting at a line boundary so the first line
    /// is never a fragment.
    static func newest(_ text: String, atMost limit: Int) -> String {
        let data = Data(text.utf8)
        guard data.count > limit else { return text }
        let tail = data.suffix(limit)
        // Skip the partial first line: start after the first newline inside the tail. The tail
        // is far larger than any one line (a line is at most 2 KiB), so one exists.
        guard let newline = tail.firstIndex(of: UInt8(ascii: "\n")) else { return "" }
        let start = tail.index(after: newline)
        return String(decoding: tail[start...], as: UTF8.self)
    }
}
