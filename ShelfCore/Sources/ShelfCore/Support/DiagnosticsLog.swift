import Foundation

/// A small ring buffer of recent sync and download errors, plus metric
/// summaries, for the diagnostics export. Never holds tokens, addresses or
/// user names: callers pass messages, and `redact` strips URLs anyway.
public final class DiagnosticsLog: @unchecked Sendable {
    public static let shared = DiagnosticsLog()

    private let lock = NSLock()
    private var entries: [(Date, String)] = []
    private var metricSummaries: [String] = []
    private let capacity = 100

    public func record(_ message: String) {
        let clean = Self.redact(message)
        lock.withLock {
            entries.append((Date(), clean))
            if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        }
    }

    public var recentEntries: [(Date, String)] { lock.withLock { entries } }
    public var metrics: [String] { lock.withLock { metricSummaries } }

    /// Adds summary lines from a platform metrics source (MetricKit on
    /// iPhone) to the export.
    public func recordMetrics(_ lines: [String]) {
        lock.withLock { metricSummaries.append(contentsOf: lines) }
    }

    private static let redactionRegexes: [NSRegularExpression] = [
        #"[a-zA-Z][a-zA-Z0-9+.-]*://[^\s"']+"#,
        #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#,
        #"(?i)bearer\s+[A-Za-z0-9._~+/=-]+"#,
        #"eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    /// Replaces anything that looks like a URL, an email address or a
    /// bearer token.
    public static func redact(_ text: String) -> String {
        var result = text
        for regex in redactionRegexes {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "<redacted>")
        }
        return result
    }
}
