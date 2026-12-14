import Foundation

/// Formats the current local date, time, weekday, and timezone for Autovisor user turns.
///
/// Injected strictly into user/continuation turns — never into segment 0 (the system prompt)
/// so the prompt prefix stays byte-stable for KV-cache reuse.
nonisolated enum AutovisorClockContext {

    /// Prefix used to recognize a clock line attached to an Autovisor user turn.
    static let linePrefix = "Current local time:"

    /// runtime-prompt
    static func format(now: Date = Date(), timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEEE, yyyy-MM-dd HH:mm"
        let stamp = formatter.string(from: now)

        let offsetSeconds = timeZone.secondsFromGMT(for: now)
        let sign = offsetSeconds >= 0 ? "+" : "-"
        let absSeconds = abs(offsetSeconds)
        let hours = absSeconds / 3600
        let minutes = (absSeconds % 3600) / 60
        let offset = String(format: "UTC%@%02d:%02d", sign, hours, minutes)
        return "\(linePrefix) \(stamp) (\(timeZone.identifier), \(offset))"
    }

    /// Prepends the local-time line to a user turn when it does not already carry one.
    /// runtime-prompt
    static func prepending(to content: String, now: Date = Date(), timeZone: TimeZone = .current) -> String {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = "[\(format(now: now, timeZone: timeZone))]"
        guard !trimmed.isEmpty else { return line }
        if trimmed.hasPrefix("[\(linePrefix)") { return content }
        return "\(line)\n\(content)"
    }
}
