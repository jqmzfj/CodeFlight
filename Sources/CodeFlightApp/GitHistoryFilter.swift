import Foundation

/// Date presets mirror the Git log filters in JetBrains IDEs. Bounds are
/// rendered as local calendar days so Git evaluates them against the same
/// date the log shows, regardless of the machine's time zone.
struct GitHistoryDateFilter: Equatable {
    enum Preset: String, CaseIterable, Identifiable {
        case all, today, lastWeek, lastMonth, lastQuarter, custom
        var id: String { rawValue }
    }

    var preset: Preset = .all
    var customStart: Date = Date()
    var customEnd: Date = Date()

    static func day(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1)
    }

    /// `until` is exclusive in Git, so a custom range adds one day to include
    /// the whole end date. Presets only need a lower bound.
    func bounds(now: Date = Date(), calendar: Calendar = .current) -> (since: String?, until: String?) {
        let today = calendar.startOfDay(for: now)
        func daysAgo(_ days: Int) -> Date { calendar.date(byAdding: .day, value: -days, to: today) ?? today }
        switch preset {
        case .all:
            return (nil, nil)
        case .today:
            return (Self.day(today, calendar: calendar), nil)
        case .lastWeek:
            return (Self.day(daysAgo(6), calendar: calendar), nil)
        case .lastMonth:
            return (Self.day(daysAgo(29), calendar: calendar), nil)
        case .lastQuarter:
            return (Self.day(daysAgo(89), calendar: calendar), nil)
        case .custom:
            let start = calendar.startOfDay(for: min(customStart, customEnd))
            let end = calendar.startOfDay(for: max(customStart, customEnd))
            let exclusiveEnd = calendar.date(byAdding: .day, value: 1, to: end) ?? end
            return (Self.day(start, calendar: calendar), Self.day(exclusiveEnd, calendar: calendar))
        }
    }

    /// A custom range should keep the day the user picked, not the time of day
    /// the sheet happened to open.
    mutating func normalizeCustomDates(calendar: Calendar = .current) {
        customStart = calendar.startOfDay(for: customStart)
        customEnd = calendar.startOfDay(for: customEnd)
    }
}

/// JetBrains IDEA-style Git timestamp formatter:
/// - Today:     "今天 13:15" / "Today 13:15"
/// - Yesterday: "昨天 18:42" / "Yesterday 18:42"
/// - Other:     "2026/12/09 15:30"
enum GitDateFormatter {
    private static func parse(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: trimmed) { return date }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: trimmed) { return date }
        let fallback = DateFormatter()
        fallback.locale = Locale(identifier: "en_US_POSIX")
        fallback.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return fallback.date(from: trimmed)
    }

    static func compact(_ raw: String, language: AppLanguage, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let date = parse(raw) else { return String(raw.prefix(16)).replacingOccurrences(of: "T", with: " ") }
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let hhmm = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        if calendar.isDate(date, inSameDayAs: now) {
            return Copy.t("今天 ", "Today ", language: language) + hhmm
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return Copy.t("昨天 ", "Yesterday ", language: language) + hhmm
        }
        return String(format: "%04d/%02d/%02d %@", parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1, hhmm)
    }

    static func full(_ raw: String, calendar: Calendar = .current) -> String {
        guard let date = parse(raw) else { return raw }
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02d %02d:%02d:%02d",
                      parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1,
                      parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }
}
