import Foundation

// Pure pieces behind dark pages and the blue light filter: where the sun sets for this time zone,
// whether a schedule is on at a moment, and which per-site choice applies to a host.

public struct Coordinate: Equatable {
    public var latitude: Double
    public var longitude: Double
    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

public enum SunTimes {
    /// The coordinates the system time zone table gives for a zone (its main city), so sunset can be
    /// worked out without asking for location access. `table` is the text of zone.tab.
    public static func coordinate(forZone identifier: String, table: String) -> Coordinate? {
        for line in table.split(separator: "\n") where !line.hasPrefix("#") {
            let fields = line.split(separator: "\t")
            guard fields.count >= 3, fields[2] == identifier else { continue }
            return parseISO6709(String(fields[1]))
        }
        return nil
    }

    /// The system's zone table, or nil when it cannot be read.
    public static func systemZoneTable() -> String? {
        for path in ["/usr/share/zoneinfo/zone.tab", "/usr/share/zoneinfo/zone1970.tab"] {
            if let text = try? String(contentsOfFile: path, encoding: .utf8) { return text }
        }
        return nil
    }

    /// Best guess at where the user is: the time zone's city, else its offset as a longitude.
    public static func coordinate(for zone: TimeZone, table: String?) -> Coordinate {
        if let table, let found = coordinate(forZone: zone.identifier, table: table) { return found }
        return Coordinate(latitude: 40, longitude: Double(zone.secondsFromGMT()) / 3600 * 15)
    }

    /// "+404251-0740023" (±DDMM[SS]±DDDMM[SS]) to degrees.
    static func parseISO6709(_ text: String) -> Coordinate? {
        let chars = Array(text)
        guard let split = chars.indices.dropFirst().first(where: { chars[$0] == "+" || chars[$0] == "-" }) else { return nil }
        func degrees(_ part: ArraySlice<Character>, degreeDigits: Int) -> Double? {
            guard let sign = part.first, sign == "+" || sign == "-" else { return nil }
            let digits = String(part.dropFirst())
            guard digits.count >= degreeDigits + 2, digits.allSatisfy(\.isNumber) else { return nil }
            let d = Double(digits.prefix(degreeDigits))!
            let rest = digits.dropFirst(degreeDigits)
            let m = Double(rest.prefix(2))!
            let s = rest.count >= 4 ? Double(rest.dropFirst(2).prefix(2))! : 0
            let value = d + m / 60 + s / 3600
            return sign == "-" ? -value : value
        }
        guard let lat = degrees(chars[..<split], degreeDigits: 2),
              let lon = degrees(chars[split...], degreeDigits: 3) else { return nil }
        return Coordinate(latitude: lat, longitude: lon)
    }

    /// Sunrise and sunset on the calendar day of `date` in `zone` (NOAA's approximation, good to a
    /// minute or two). Nil for polar day or night.
    public static func riseAndSet(on date: Date, at place: Coordinate, zone: TimeZone) -> (rise: Date, set: Date)? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let day = calendar.startOfDay(for: date)
        let noonUTC = calendar.date(byAdding: .hour, value: 12, to: day)!
        // Julian day at local noon.
        let jd = noonUTC.timeIntervalSince1970 / 86400 + 2440587.5
        let n = (jd - 2451545.0 + 0.0008).rounded()
        let meanSolarNoon = n - place.longitude / 360
        let m = (357.5291 + 0.98560028 * meanSolarNoon).truncatingRemainder(dividingBy: 360)
        let mr = m * Double.pi / 180
        let c = 1.9148 * sin(mr) + 0.02 * sin(2 * mr) + 0.0003 * sin(3 * mr)
        let rad = Double.pi / 180
        let longitudeDeg: Double = (m + c + 180 + 102.9372).truncatingRemainder(dividingBy: 360)
        let lambda: Double = longitudeDeg * rad
        let correction: Double = 0.0053 * sin(mr) - 0.0069 * sin(2 * lambda)
        let transit: Double = 2451545.0 + meanSolarNoon + correction
        let declination: Double = asin(sin(lambda) * sin(23.4397 * rad))
        let phi: Double = place.latitude * rad
        let top: Double = sin(-0.833 * rad) - sin(phi) * sin(declination)
        let cosH: Double = top / (cos(phi) * cos(declination))
        guard cosH > -1, cosH < 1 else { return nil }
        let halfDay: Double = acos(cosH) / rad / 360
        func moment(_ julian: Double) -> Date { Date(timeIntervalSince1970: (julian - 2440587.5) * 86400) }
        return (moment(transit - halfDay), moment(transit + halfDay))
    }
}

/// When the blue light filter turns itself on.
public enum NightSchedule: Equatable {
    case off
    case sunsetToSunrise
    /// Minutes after midnight, local time. `from` after `to` runs across midnight.
    case hours(from: Int, to: Int)

    /// Whether the schedule is on at `date`.
    public func isOn(at date: Date, place: Coordinate, zone: TimeZone) -> Bool {
        switch self {
        case .off:
            return false
        case let .hours(from, to):
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let parts = calendar.dateComponents([.hour, .minute], from: date)
            let now = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            if from == to { return false }
            return from < to ? (now >= from && now < to) : (now >= from || now < to)
        case .sunsetToSunrise:
            guard let sun = SunTimes.riseAndSet(on: date, at: place, zone: zone) else {
                // Polar: dark all day in winter, light all summer.
                let month = Calendar(identifier: .gregorian).component(.month, from: date)
                let winter = (place.latitude >= 0) == (month <= 3 || month >= 10)
                return winter
            }
            return date < sun.rise || date >= sun.set
        }
    }

    /// The next moment after `date` at which `isOn` changes, looking up to two days ahead.
    public func nextChange(after date: Date, place: Coordinate, zone: TimeZone) -> Date? {
        if self == .off { return nil }
        let now = isOn(at: date, place: place, zone: zone)
        var candidates: [Date] = []
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let today = calendar.startOfDay(for: date)
        for offset in 0...2 {
            let day = calendar.date(byAdding: .day, value: offset, to: today)!
            switch self {
            case .off: break
            case let .hours(from, to):
                candidates.append(day.addingTimeInterval(TimeInterval(from * 60)))
                candidates.append(day.addingTimeInterval(TimeInterval(to * 60)))
            case .sunsetToSunrise:
                if let sun = SunTimes.riseAndSet(on: day, at: place, zone: zone) {
                    candidates += [sun.rise, sun.set]
                }
            }
        }
        return candidates.filter { $0 > date }.sorted().first { isOn(at: $0.addingTimeInterval(1), place: place, zone: zone) != now }
    }
}

public enum SiteChoice {
    /// The choice for `host` from per-site choices keyed by host, or the default. A choice made for
    /// "example.com" also covers "news.example.com"; "www." is ignored.
    public static func value(for host: String?, in choices: [String: Bool], default fallback: Bool) -> Bool {
        guard var host = host?.lowercased(), !host.isEmpty else { return fallback }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        while true {
            if let choice = choices[host] { return choice }
            guard let dot = host.firstIndex(of: ".") else { return fallback }
            host = String(host[host.index(after: dot)...])
            if !host.contains(".") { return fallback }
        }
    }

    /// The key a choice for `host` is saved under.
    public static func key(for host: String) -> String {
        var host = host.lowercased()
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }
}
