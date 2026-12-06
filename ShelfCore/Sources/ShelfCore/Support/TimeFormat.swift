import Foundation

/// Durations as listeners read them.
public enum TimeFormat {
    /// "3:12:04" or "12:04".
    public static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0:00" }
        let total = Int(max(seconds, 0).rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// "−12:04" for a remaining time.
    public static func remaining(_ seconds: Double) -> String { "−" + clock(seconds) }

    /// "5h 12m", "42m", "under a minute".
    public static func short(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 60 else { return seconds > 0 ? "under a minute" : "0m" }
        let total = Int(seconds / 60)
        let h = total / 60, m = total % 60
        if h == 0 { return "\(m)m" }
        return m == 0 ? "\(h)h" : "\(h)h \(m)m"
    }

    public static func left(_ seconds: Double) -> String { "\(short(seconds)) left" }

    /// Spoken form for VoiceOver: "3 hours, 12 minutes".
    public static func spoken(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        return formatter.string(from: max(seconds, 0)) ?? ""
    }

    public static func speed(_ rate: Float) -> String {
        let value = Double(rate)
        let text = value.truncatingRemainder(dividingBy: 1) == 0 ? String(format: "%.0f", value)
            : (value * 10).truncatingRemainder(dividingBy: 1) == 0 ? String(format: "%.1f", value) : String(format: "%.2f", value)
        return "\(text)×"
    }

    /// "3 minutes ago", or "just now" for under a second ago or a moment
    /// ahead (a stamp taken as playback stops can be), which the formatter
    /// would give as "in 0 seconds".
    public static func relative(_ date: Date, now: Date = Date()) -> String {
        guard now.timeIntervalSince(date) >= 1 else { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: now)
    }
}
