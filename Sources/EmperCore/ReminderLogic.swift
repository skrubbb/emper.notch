import Foundation

/// Pure data representation of an incomplete Apple Reminder, kept in EmperCore so sorting,
/// bucketing, and relative time labels are fully unit-tested without EventKit.
public struct ReminderRecord: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let notes: String
    public let dueDate: Date?
    public let hasTime: Bool
    public let listID: String
    public let listName: String
    public let colorHex: UInt32
    public let isRepeating: Bool

    public init(id: String, title: String, notes: String = "", dueDate: Date? = nil,
                hasTime: Bool = false, listID: String = "", listName: String = "Reminders",
                colorHex: UInt32 = 0x0A84FF, isRepeating: Bool = false) {
        self.id = id
        self.title = title
        self.notes = notes
        self.dueDate = dueDate
        self.hasTime = hasTime
        self.listID = listID
        self.listName = listName
        self.colorHex = colorHex
        self.isRepeating = isRepeating
    }
}

public enum ReminderBucket: Int, Comparable, Sendable {
    case overdue = 0
    case today = 1
    case tomorrow = 2
    case upcoming = 3
    case anytime = 4

    public static func < (lhs: ReminderBucket, rhs: ReminderBucket) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct ReminderSummary: Equatable, Sendable {
    public let text: String
    public let urgent: Bool

    public init(text: String, urgent: Bool) {
        self.text = text
        self.urgent = urgent
    }
}

public enum ReminderPresentation {
    public static func bucket(for dueDate: Date?, hasTime: Bool, now: Date = Date(),
                              calendar: Calendar = .current) -> ReminderBucket {
        guard let due = dueDate else { return .anytime }
        let startToday = calendar.startOfDay(for: now)
        if hasTime {
            if due < now { return .overdue }
        } else {
            if calendar.startOfDay(for: due) < startToday { return .overdue }
        }
        if calendar.isDate(due, inSameDayAs: now) { return .today }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: startToday),
           calendar.isDate(due, inSameDayAs: tomorrow) {
            return .tomorrow
        }
        return .upcoming
    }

    public static func bucket(for record: ReminderRecord, now: Date = Date(),
                              calendar: Calendar = .current) -> ReminderBucket {
        bucket(for: record.dueDate, hasTime: record.hasTime, now: now, calendar: calendar)
    }

    /// Chronological order: Overdue -> Today -> Tomorrow -> Upcoming -> Anytime.
    public static func sort(_ items: [ReminderRecord], now: Date = Date(),
                            calendar: Calendar = .current) -> [ReminderRecord] {
        items.sorted { a, b in
            let ba = bucket(for: a, now: now, calendar: calendar)
            let bb = bucket(for: b, now: now, calendar: calendar)
            if ba != bb { return ba < bb }
            switch (a.dueDate, b.dueDate) {
            case let (da?, db?) where da != db:
                return da < db
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                let cmp = a.title.localizedCaseInsensitiveCompare(b.title)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return a.id < b.id
            }
        }
    }

    /// Crisp due-date label designed for monospaced-digit badges inside Emper's tight slots.
    public static func dueLabel(for record: ReminderRecord, now: Date = Date(),
                                compact: Bool = false, calendar: Calendar = .current,
                                locale: Locale = .current) -> String {
        guard let due = record.dueDate else { return "" }
        let b = bucket(for: record, now: now, calendar: calendar)
        let timeStr = record.hasTime ? formatTime(due, calendar: calendar, locale: locale) : ""

        switch b {
        case .overdue:
            if calendar.isDate(due, inSameDayAs: now), record.hasTime {
                return timeStr
            }
            let startToday = calendar.startOfDay(for: now)
            if let yesterday = calendar.date(byAdding: .day, value: -1, to: startToday),
               calendar.isDate(due, inSameDayAs: yesterday) {
                return compact ? "Yest" : "Yesterday"
            }
            return formatDayMonth(due, calendar: calendar, locale: locale)
        case .today:
            return record.hasTime ? timeStr : "Today"
        case .tomorrow:
            if compact { return "Tmrw" }
            return record.hasTime ? "Tmrw \(timeStr)" : "Tomorrow"
        case .upcoming:
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                               to: calendar.startOfDay(for: due)).day ?? 99
            if days > 1 && days <= 6 {
                let day = formatWeekday(due, calendar: calendar, locale: locale)
                return (!compact && record.hasTime) ? "\(day) \(timeStr)" : day
            }
            return formatDayMonth(due, calendar: calendar, locale: locale)
        case .anytime:
            return ""
        }
    }

    public static func summaryBadge(for items: [ReminderRecord], now: Date = Date(),
                                    calendar: Calendar = .current) -> ReminderSummary? {
        guard !items.isEmpty else { return nil }
        var overdue = 0
        var today = 0
        for item in items {
            switch bucket(for: item, now: now, calendar: calendar) {
            case .overdue: overdue += 1
            case .today: today += 1
            default: break
            }
        }
        if overdue > 0 { return ReminderSummary(text: "\(overdue) overdue", urgent: true) }
        if today > 0 { return ReminderSummary(text: "\(today) today", urgent: false) }
        return ReminderSummary(text: "\(items.count) upcoming", urgent: false)
    }

    private static func formatTime(_ d: Date, calendar: Calendar, locale: Locale) -> String {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate("jmm")
        return f.string(from: d)
    }

    private static func formatWeekday(_ d: Date, calendar: Calendar, locale: Locale) -> String {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate("EEE")
        return f.string(from: d)
    }

    private static func formatDayMonth(_ d: Date, calendar: Calendar, locale: Locale) -> String {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate("d MMM")
        return f.string(from: d)
    }
}
