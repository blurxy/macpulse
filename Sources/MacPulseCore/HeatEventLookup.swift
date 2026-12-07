import Foundation

public enum HeatEventLookup {
    public static func nearest(in events: [HeatEvent], to time: Date?) -> HeatEvent? {
        func distance(to event: HeatEvent) -> TimeInterval {
            guard let time else { return 0 }
            return max(event.start.timeIntervalSince(time), time.timeIntervalSince(event.end), 0)
        }
        return events.min {
            let left = distance(to: $0)
            let right = distance(to: $1)
            return left == right ? $0.start > $1.start : left < right
        }
    }

    public static func parse(_ value: String, now: Date = .now,
                             timeZone: TimeZone = .autoupdatingCurrent) -> Date? {
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: value) { return date }
        iso.formatOptions.insert(.withFractionalSeconds)
        if let date = iso.date(from: value) { return date }

        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.calendar = Calendar(identifier: .gregorian)
        local.timeZone = timeZone
        local.isLenient = false
        local.dateFormat = "yyyy-MM-dd"
        let input = value.count <= 8 ? local.string(from: now) + " " + value : value.replacingOccurrences(of: "T", with: " ")
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            local.dateFormat = format
            if let date = local.date(from: input), local.string(from: date) == input { return date }
        }
        return nil
    }
}
