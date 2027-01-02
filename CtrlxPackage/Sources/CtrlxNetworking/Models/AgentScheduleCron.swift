import Foundation

/// Pure-Swift calendar & wall-clock helpers shared across `.daily`, `.weekly`, and `.cron`.
/// Guarantees deterministic DST semantics:
/// - Missing DST times (spring forward) return `nil` and are skipped.
/// - Repeated DST times (fall back) resolve strictly to their FIRST UTC occurrence.
/// - Invalid calendar dates (e.g. Feb 30/31, Apr 31) never roll into the next month.
public enum AgentScheduleCalendarMath {
    public static func gregorianCalendar(in timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    public static func isLeapYear(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
    }

    public static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: 31
        case 4, 6, 9, 11: 30
        case 2: isLeapYear(year) ? 29 : 28
        default: 0
        }
    }

    public static func maxDaysInLeapYear(month: Int) -> Int {
        daysInMonth(year: 2028, month: month)
    }

    /// Computes the Gregorian day-of-week (`0 = Sunday, 1 = Monday, ..., 6 = Saturday`)
    /// directly from civil `(year, month, day)` using Sakamoto's algorithm (pure integer math).
    public static func cronWeekday(year: Int, month: Int, day: Int) -> Int {
        let offsets = [0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4]
        let adjustedYear = month < 3 ? year - 1 : year
        return (adjustedYear + adjustedYear / 4 - adjustedYear / 100 + adjustedYear / 400 + offsets[month - 1] + day) % 7
    }

    /// Resolves a civil wall-clock `(year, month, day, hour, minute, second: 0)` in `timeZone`
    /// to its earliest (FIRST) exact UTC `Date`, or `nil` if the date is invalid or skipped by DST.
    public static func firstWallClockDate(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        in timeZone: TimeZone
    ) -> Date? {
        guard
            (1...12).contains(month),
            (1...daysInMonth(year: year, month: month)).contains(day),
            (0...23).contains(hour),
            (0...59).contains(minute) else {
            return nil
        }
        let calendar = gregorianCalendar(in: timeZone)
        let target = DateComponents(
            calendar: calendar,
            timeZone: timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: 0
        )
        guard let candidate = calendar.date(from: target) else { return nil }

        func matches(_ date: Date) -> Bool {
            let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            return comps.year == year
                && comps.month == month
                && comps.day == day
                && comps.hour == hour
                && comps.minute == minute
                && comps.second == 0
        }

        // Missing DST wall-clock time shifts forward on round-trip -> skip.
        guard matches(candidate) else { return nil }

        // Repeated DST wall-clock time (fall back): ensure we return the FIRST occurrence.
        // Check standard 60m, 30m, 120m, and observed DST delta shifts backward.
        var earliest = candidate
        let dstOffset = timeZone.daylightSavingTimeOffset(for: candidate.addingTimeInterval(-3_600))
        let deltas: [TimeInterval] = [7_200, 3_600, 1_800, dstOffset].filter { $0 > 0 }
        for delta in deltas {
            let earlier = candidate.addingTimeInterval(-delta)
            if earlier < earliest, matches(earlier) {
                earliest = earlier
            }
        }
        return earliest
    }
}

/// Pure-Swift strict numeric 5-field Cron parser and evaluator (zero external dependencies).
///
/// Format: `<minute> <hour> <day-of-month> <month> <day-of-week>`
/// - Supported syntax: `*`, comma lists (`1,15`), inclusive ranges (`9-17`), and steps (`*/15`, `9-17/2`, `5/15`).
/// - Numeric values only (no month/weekday names, no `@daily` macros, no 4-field or 6-field expressions).
/// - Weekday accepts `0` and `7` for Sunday (`1 = Monday ... 6 = Saturday`).
/// - Standard Cron DOM/DOW semantics: when BOTH day-of-month and day-of-week are restricted (not literal `*`),
///   a date matches if EITHER matches (OR semantics).
/// - Impossible calendar combinations (e.g. `0 9 31 2 *`) are rejected at parse/validation time.
public struct AgentScheduleCronExpression: Equatable, Hashable, Sendable {
    public let rawValue: String
    public let minutes: [Int]
    public let hours: [Int]
    public let daysOfMonth: Set<Int>
    public let months: [Int]
    public let daysOfWeek: Set<Int>
    public let domIsWildcard: Bool
    public let dowIsWildcard: Bool

    private static let maxSearchYears = 8

    public init(_ expression: String) throws {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        let fields = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard fields.count == 5 else {
            throw AgentScheduleError("Cron expression must have exactly 5 numeric fields: minute hour day-of-month month day-of-week.")
        }

        let minuteSet = try Self.parseField(fields[0], range: 0...59, name: "minute", wrapSevenToZero: false)
        let hourSet = try Self.parseField(fields[1], range: 0...23, name: "hour", wrapSevenToZero: false)
        let domSet = try Self.parseField(fields[2], range: 1...31, name: "day-of-month", wrapSevenToZero: false)
        let monthSet = try Self.parseField(fields[3], range: 1...12, name: "month", wrapSevenToZero: false)
        let dowSet = try Self.parseField(fields[4], range: 0...7, name: "day-of-week", wrapSevenToZero: true)

        let domIsWildcard = fields[2] == "*"
        let dowIsWildcard = fields[4] == "*"

        // When DOW is unrestricted (*), at least one (month, day-of-month) pair must exist
        // on the Gregorian calendar (allowing Feb 29 for leap years, rejecting Feb 30/31, Apr 31, etc.).
        if dowIsWildcard {
            let hasReachableDate = monthSet.contains { month in
                let maxDay = AgentScheduleCalendarMath.maxDaysInLeapYear(month: month)
                return domSet.contains { $0 <= maxDay }
            }
            guard hasReachableDate else {
                throw AgentScheduleError("Cron expression '\(trimmed)' specifies an impossible calendar date and can never fire.")
            }
        }

        self.rawValue = fields.joined(separator: " ")
        self.minutes = minuteSet.sorted()
        self.hours = hourSet.sorted()
        self.daysOfMonth = domSet
        self.months = monthSet.sorted()
        self.daysOfWeek = dowSet
        self.domIsWildcard = domIsWildcard
        self.dowIsWildcard = dowIsWildcard
    }

    public func matchesDay(year: Int, month: Int, day: Int) -> Bool {
        let domMatch = daysOfMonth.contains(day)
        let dow = AgentScheduleCalendarMath.cronWeekday(year: year, month: month, day: day)
        let dowMatch = daysOfWeek.contains(dow)
        if domIsWildcard && dowIsWildcard {
            return true
        }
        if domIsWildcard {
            return dowMatch
        }
        if dowIsWildcard {
            return domMatch
        }
        // Standard Cron OR semantics when both DOM and DOW are restricted.
        return domMatch || dowMatch
    }

    /// Returns the earliest fire time strictly greater than `date` in `timeZone`.
    public func nextDate(after date: Date, in timeZone: TimeZone) -> Date? {
        let calendar = AgentScheduleCalendarMath.gregorianCalendar(in: timeZone)
        let startComps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        guard
            let startYear = startComps.year,
            let startMonth = startComps.month,
            let startDay = startComps.day,
            let startHour = startComps.hour,
            let startMinute = startComps.minute else {
            return nil
        }

        let maxYear = startYear + Self.maxSearchYears
        for year in startYear...maxYear {
            let minMonth = (year == startYear) ? startMonth : 1
            for month in months where month >= minMonth {
                let maxDay = AgentScheduleCalendarMath.daysInMonth(year: year, month: month)
                let minDay = (year == startYear && month == startMonth) ? startDay : 1
                guard minDay <= maxDay else { continue }
                for day in minDay...maxDay {
                    guard matchesDay(year: year, month: month, day: day) else { continue }
                    let isStartDay = (year == startYear && month == startMonth && day == startDay)
                    let minHour = isStartDay ? startHour : 0
                    for hour in hours where hour >= minHour {
                        let isStartHour = isStartDay && hour == startHour
                        let minMinute = isStartHour ? startMinute : 0
                        for minute in minutes where minute >= minMinute {
                            guard let candidate = AgentScheduleCalendarMath.firstWallClockDate(
                                year: year,
                                month: month,
                                day: day,
                                hour: hour,
                                minute: minute,
                                in: timeZone
                            ) else { continue }
                            if candidate > date {
                                return candidate
                            }
                        }
                    }
                }
            }
        }
        return nil
    }

    private static func parseField(
        _ field: String,
        range: ClosedRange<Int>,
        name: String,
        wrapSevenToZero: Bool
    ) throws -> Set<Int> {
        guard !field.isEmpty else {
            throw AgentScheduleError("Cron \(name) field is empty.")
        }
        let segments = field.split(separator: ",", omittingEmptySubsequences: false)
        var values: Set<Int> = []

        for rawSegment in segments {
            let segment = String(rawSegment)
            guard !segment.isEmpty else {
                throw AgentScheduleError("Cron \(name) field contains an empty list item.")
            }

            let stepParts = segment.split(separator: "/", omittingEmptySubsequences: false)
            guard stepParts.count <= 2 else {
                throw AgentScheduleError("Cron \(name) field has invalid step syntax '\(segment)'.")
            }

            let base = String(stepParts[0])
            let step: Int
            if stepParts.count == 2 {
                let rawStep = String(stepParts[1])
                guard let parsedStep = parseUnsignedASCIIInt(rawStep), parsedStep >= 1 else {
                    throw AgentScheduleError("Cron \(name) field step '\(rawStep)' must be a positive integer.")
                }
                step = parsedStep
            } else {
                step = 1
            }

            let bounds: ClosedRange<Int>
            if base == "*" {
                bounds = range
            } else if base.contains("-") {
                let rangeParts = base.split(separator: "-", omittingEmptySubsequences: false)
                guard
                    rangeParts.count == 2,
                    let lower = parseUnsignedASCIIInt(String(rangeParts[0])),
                    let upper = parseUnsignedASCIIInt(String(rangeParts[1])),
                    range.contains(lower),
                    range.contains(upper),
                    lower <= upper else {
                    throw AgentScheduleError("Cron \(name) field range '\(base)' is out of bounds (\(range.lowerBound)-\(range.upperBound)) or reversed.")
                }
                bounds = lower...upper
            } else {
                guard let single = parseUnsignedASCIIInt(base), range.contains(single) else {
                    throw AgentScheduleError("Cron \(name) field value '\(base)' must be a number in \(range.lowerBound)-\(range.upperBound).")
                }
                if stepParts.count == 2 {
                    bounds = single...range.upperBound
                } else {
                    bounds = single...single
                }
            }

            for value in stride(from: bounds.lowerBound, through: bounds.upperBound, by: step) {
                if wrapSevenToZero && value == 7 {
                    values.insert(0)
                } else {
                    values.insert(value)
                }
            }
        }

        guard !values.isEmpty else {
            throw AgentScheduleError("Cron \(name) field matched no values.")
        }
        return values
    }

    private static func parseUnsignedASCIIInt(_ text: String) -> Int? {
        guard !text.isEmpty, text.count <= 4 else { return nil }
        var result = 0
        for byte in text.utf8 {
            guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { return nil }
            result = result * 10 + Int(byte - UInt8(ascii: "0"))
        }
        return result
    }
}
