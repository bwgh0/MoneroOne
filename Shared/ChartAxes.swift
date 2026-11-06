import Foundation

// MARK: - Chart time axis

/// How a range labels time. Ticks land on calendar landmarks (midnight,
/// the 1st, January 1st, a quarter of the day), not at "N hours before
/// now", so the axis reads the same way every time it is opened. Also
/// owns the scrub label, which names the day whenever the range makes a
/// bare time ambiguous. Shared by the app's charts and the price widgets,
/// so both label time the same way.
enum ChartTimeAxis: String, Equatable {
    case day = "1D"
    case week = "7D"
    case month = "1M"
    case year = "1Y"
    case all = "All"

    /// Tick dates inside `span`, on this range's landmarks.
    func ticks(in span: ClosedRange<Date>, calendar: Calendar = .current) -> [Date] {
        if self == .day {
            return dayTicks(in: span, calendar: calendar)
        }
        let step = step(across: span)
        var ticks: [Date] = []
        var tick = firstTick(atOrAfter: span.lowerBound, calendar: calendar)
        while tick <= span.upperBound, ticks.count < 64 {
            ticks.append(tick)
            guard let next = calendar.date(byAdding: step.component, value: step.count, to: tick) else { break }
            tick = next
        }
        return ticks
    }

    /// The range whose ticks suit a span this long. The portfolio's "All"
    /// starts when the wallet first held XMR, weeks or years ago.
    static func fitting(span: TimeInterval) -> ChartTimeAxis {
        let day: TimeInterval = 24 * 60 * 60
        switch span {
        case ..<(2 * day): return .day
        case ..<(10 * day): return .week
        case ..<(60 * day): return .month
        // Month names repeat past a year, so longer spans label years.
        case ..<(400 * day): return .year
        default: return .all
        }
    }

    /// Axis label for a tick.
    func tickLabel(for date: Date) -> String {
        switch self {
        case .day: return date.formatted(.dateTime.hour(.defaultDigits(amPM: .abbreviated)))  // "5 AM"; 24h locales "05"
        case .week: return date.formatted(.dateTime.weekday(.abbreviated))      // "Wed"
        case .month: return date.formatted(.dateTime.month(.abbreviated).day()) // "Sep 15"
        case .year: return date.formatted(.dateTime.month(.abbreviated))        // "Nov"
        case .all: return date.formatted(.dateTime.year())                      // "2022"
        }
    }

    /// The range as VoiceOver says it on a range button: "1 week".
    var spokenName: String {
        switch self {
        case .day: return String(localized: "24 hours", comment: "VoiceOver: chart range button")
        case .week: return String(localized: "1 week", comment: "VoiceOver: chart range button")
        case .month: return String(localized: "1 month", comment: "VoiceOver: chart range button")
        case .year: return String(localized: "1 year", comment: "VoiceOver: chart range button")
        case .all: return String(localized: "All time", comment: "VoiceOver: chart range button")
        }
    }

    /// The time a chart on this range covers, as VoiceOver says it: "past week".
    var spokenSpan: String {
        switch self {
        case .day: return String(localized: "past 24 hours", comment: "VoiceOver: time a chart covers")
        case .week: return String(localized: "past week", comment: "VoiceOver: time a chart covers")
        case .month: return String(localized: "past month", comment: "VoiceOver: time a chart covers")
        case .year: return String(localized: "past year", comment: "VoiceOver: time a chart covers")
        case .all: return String(localized: "all time", comment: "VoiceOver: time a chart covers")
        }
    }

    /// Label for the sample under the finger.
    func scrubLabel(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        switch self {
        case .day:
            if calendar.isDate(date, inSameDayAs: now) {
                return date.formatted(date: .omitted, time: .shortened)
            }
            // "Yesterday at 3:05 PM", localized by the system.
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.doesRelativeDateFormatting = true
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            return formatter.string(from: date)
        case .week:
            return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
        case .month:
            return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        case .year, .all:
            return date.formatted(.dateTime.month(.abbreviated).day().year())
        }
    }

    /// 24h tick hours. Five-hour steps on purpose: a 12-hour clock repeats
    /// its numerals for any step that divides 12 (4 PM, 8 PM, 12 AM, 4 AM,
    /// 8 AM, 12 PM reads as "4 8 12 4 8 12"). Five gives 12 AM, 5 AM, 10 AM,
    /// 3 PM, 8 PM: every numeral in a day distinct. Restarts at midnight.
    static let dayTickHours = [0, 5, 10, 15, 20]

    private func dayTicks(in span: ClosedRange<Date>, calendar: Calendar) -> [Date] {
        var ticks: [Date] = []
        var day = calendar.startOfDay(for: span.lowerBound)
        while day <= span.upperBound, ticks.count < 64 {
            for hour in Self.dayTickHours {
                guard let tick = calendar.date(byAdding: .hour, value: hour, to: day) else { continue }
                if span.contains(tick) { ticks.append(tick) }
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return ticks
    }

    private func step(across span: ClosedRange<Date>) -> (component: Calendar.Component, count: Int) {
        switch self {
        case .day: return (.hour, 5)  // unused: `dayTicks` restarts at midnight
        case .week: return (.day, 1)
        case .month: return (.day, 7)
        case .year: return (.month, 2)
        case .all:
            // Every other year across the price history since 2014; every
            // year for a shorter span, so it still gets a few labels.
            let years = span.upperBound.timeIntervalSince(span.lowerBound) / (365 * 24 * 60 * 60)
            return (.year, years < 6 ? 1 : 2)
        }
    }

    /// The first landmark at or after `date`.
    private func firstTick(atOrAfter date: Date, calendar: Calendar) -> Date {
        switch self {
        case .day:
            return date  // handled by `dayTicks`
        case .week:
            let start = calendar.startOfDay(for: date)
            return start == date ? start : calendar.date(byAdding: .day, value: 1, to: start) ?? date
        case .month:
            // Week starts, so the labels are the same weekday all the way across.
            let interval = calendar.dateInterval(of: .weekOfYear, for: date) ?? DateInterval(start: date, duration: 0)
            return interval.start == date ? date : interval.end
        case .year:
            let interval = calendar.dateInterval(of: .month, for: date) ?? DateInterval(start: date, duration: 0)
            return interval.start == date ? date : interval.end
        case .all:
            let interval = calendar.dateInterval(of: .year, for: date) ?? DateInterval(start: date, duration: 0)
            return interval.start == date ? date : interval.end
        }
    }
}


// MARK: - Chart Y domain

/// Y axis bounds for a chart, shared by the app and the price widgets.
enum ChartYDomain {
    /// The data's own min and max with a little headroom, so the chart never
    /// clips a real sample. Derived on every read; a cached domain went stale
    /// when the live tip or the currency changed.
    static func fitting(_ values: [Double]) -> ClosedRange<Double> {
        let finite = values.filter(\.isFinite)
        guard let low = finite.min(), let high = finite.max() else { return 0...100 }
        if high > low {
            let padding = (high - low) * 0.05
            return (low - padding)...(high + padding)
        }
        // Flat line: give it a band to sit in.
        let padding = max(abs(low) * 0.05, 1)
        return (low - padding)...(high + padding)
    }
}
