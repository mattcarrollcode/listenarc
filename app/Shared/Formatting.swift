import Foundation

func formatTime(_ seconds: Double) -> String {
    guard seconds >= 0, let total = Int(exactly: seconds.rounded(.towardZero)) else { return "0:00" }
    let hours = total / 3_600
    let minutes = (total % 3_600) / 60
    let remainingSeconds = total % 60
    return hours > 0
        ? "\(hours):" + String(format: "%02d:%02d", minutes, remainingSeconds)
        : String(format: "%d:%02d", minutes, remainingSeconds)
}

func formatDurationShort(_ seconds: Double) -> String {
    guard seconds > 0, let minutes = Int(exactly: (seconds / 60).rounded(.towardZero)) else { return "" }
    if minutes >= 60 { return "\(minutes / 60)h \(minutes % 60)m" }
    return "\(minutes) min"
}

/// A day heading: "Today", "Yesterday", a weekday this week, then a date.
enum DayTitle {
    static func text(for day: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) { return "Yesterday" }
        if let days = calendar.dateComponents([.day], from: day, to: calendar.startOfDay(for: now)).day,
           days < 7 {
            return day.formatted(.dateTime.weekday(.wide))
        }
        return day.formatted(.dateTime.month(.wide).day())
    }
}
