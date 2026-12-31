import Foundation

/// Replaces the three things a log line must never carry off the device
/// (feedback-and-error-triage.md, "What the apps send"): a bearer credential, a JWT-shaped
/// string, and an email address. Every build has it: the feedback report's log attachment is
/// redacted in a release build too.
enum DebugLogRedactor {

    private static let patterns: [(NSRegularExpression, String)] = {
        let rules: [(String, String)] = [
            // "Bearer " and the token that follows it, up to whitespace or the end of the line.
            (#"Bearer\s+[A-Za-z0-9\-._~+/]+=*"#, "Bearer <redacted>"),
            // Three base64url parts joined by dots: a JWT, access or refresh shaped.
            (#"eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#, "<redacted-jwt>"),
            (#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, "<redacted-email>")
        ]
        return rules.compactMap { rule, replacement in
            guard let regex = try? NSRegularExpression(pattern: rule) else { return nil }
            return (regex, replacement)
        }
    }()

    static func redact(_ text: String) -> String {
        var result = text
        for (regex, replacement) in patterns {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: replacement)
        }
        return result
    }
}
