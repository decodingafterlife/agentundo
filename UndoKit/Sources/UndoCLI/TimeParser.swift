import Foundation
import UndoIPC

/// Reads the times and restore targets the CLI accepts. Local times are in `timeZone`; a local time
/// that happened twice (clocks went back) or never (clocks went forward) is refused with the
/// choices, never guessed.
struct TimeParser {
    var now: Date
    var timeZone: TimeZone

    static let accepted = """
        Times: "2 minutes ago", "90s ago", "1 hour ago", "today 14:00", "yesterday 14:00", "14:00", \
        "2026-12-11 14:00", "2026-12-11T14:00:05+05:30" (ISO 8601; without an offset it is local time). \
        Ids: snapshot:<id>, checkpoint:<id>, before-restore:<id> (from `agentundo timeline`, \
        `agentundo checkpoint` and a restore's undo command).
        """

    /// A time or a snapshot id, for `restore --at`.
    func target(_ text: String) throws(CLIError) -> RestoreTarget {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        for (prefix, make) in [("snapshot:", RestoreTarget.snapshot), ("checkpoint:", RestoreTarget.checkpoint),
                               ("before-restore:", RestoreTarget.beforeRestore)] as [(String, (Int64) -> RestoreTarget)]
        where trimmed.lowercased().hasPrefix(prefix) {
            let number = trimmed.dropFirst(prefix.count)
            guard let id = Int64(number), id > 0 else { throw .usage("\"\(trimmed)\": the id after \(prefix) must be a positive number") }
            return make(id)
        }
        return .time(try time(trimmed))
    }

    /// A time in the past (or now).
    func time(_ text: String) throws(CLIError) -> Date {
        let input = text.trimmingCharacters(in: .whitespaces).lowercased()
        if input.isEmpty { throw .usage("no time given. \(Self.accepted)") }
        if Int64(input) != nil {
            throw .usage("\"\(text)\" is a bare number: for a snapshot write snapshot:\(input). \(Self.accepted)")
        }
        let date: Date
        if let relative = relative(input) {
            date = relative
        } else if let clock = try dayAndClock(input, original: text) {
            date = clock
        } else if let absolute = try absolute(input, original: text) {
            date = absolute
        } else {
            throw .usage("cannot read the time \"\(text)\". \(Self.accepted)")
        }
        if date > now.addingTimeInterval(1) {
            if !input.hasPrefix("today"), !input.hasPrefix("yesterday"), input.first?.isNumber == true, input.count <= 8 {
                throw .usage("\(text) today is still to come; did you mean \"yesterday \(text)\"?")
            }
            throw .usage("\(text) is in the future (\(Format.absolute(date, timeZone: timeZone)))")
        }
        return date
    }

    // MARK: Relative times

    private func relative(_ input: String) -> Date? {
        let pattern = /^(\d+|an?|one)\s*(s|secs?|seconds?|m|mins?|minutes?|h|hrs?|hours?|d|days?|w|weeks?)\s+ago$/
        guard let match = input.wholeMatch(of: pattern) else { return nil }
        let count: Double = switch String(match.1) {
        case "a", "an", "one": 1
        default: Double(String(match.1)) ?? 0
        }
        let unit: Double = switch String(match.2).first {
        case "s": 1
        case "m": 60
        case "h": 3_600
        case "d": 86_400
        default: 604_800
        }
        return now.addingTimeInterval(-count * unit)
    }

    // MARK: "today 14:00", "yesterday 14:00", "14:00"

    private func dayAndClock(_ input: String, original: String) throws(CLIError) -> Date? {
        let pattern = /^(?:(today|yesterday)\s+)?(\d{1,2}):(\d{2})(?::(\d{2}))?$/
        guard let match = input.wholeMatch(of: pattern) else {
            if input == "today" || input == "yesterday" {
                throw .usage("\"\(original)\" needs a time of day, such as \"\(input) 14:00\"")
            }
            return nil
        }
        guard let hour = Int(match.2), let minute = Int(match.3), hour < 24, minute < 60 else {
            throw .usage("\"\(original)\" is not a time of day")
        }
        let second = match.4.flatMap { Int($0) } ?? 0
        guard second < 60 else { throw .usage("\"\(original)\" is not a time of day") }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var day = calendar.dateComponents([.year, .month, .day], from: now)
        if match.1 == "yesterday" {
            guard let yesterday = calendar.date(byAdding: .day, value: -1, to: now) else {
                throw .usage("cannot work out yesterday's date")
            }
            day = calendar.dateComponents([.year, .month, .day], from: yesterday)
        }
        return try local(year: day.year ?? 0, month: day.month ?? 0, day: day.day ?? 0, hour: hour, minute: minute,
                         second: second, fraction: 0, original: original)
    }

    // MARK: "2026-12-11 14:00", ISO 8601

    private func absolute(_ input: String, original: String) throws(CLIError) -> Date? {
        let pattern = /^(\d{4})-(\d{2})-(\d{2})[t ](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,9}))?)?(z|[+-]\d{2}:?\d{2})?$/
        guard let match = input.wholeMatch(of: pattern) else { return nil }
        guard let year = Int(match.1), let month = Int(match.2), let day = Int(match.3), let hour = Int(match.4),
              let minute = Int(match.5) else { return nil }
        let second = match.6.flatMap { Int($0) } ?? 0
        let fraction = match.7.map { Double("0." + $0) ?? 0 } ?? 0
        guard hour < 24, minute < 60, second < 60 else { throw .usage("\"\(original)\" is not a valid time") }
        guard let zone = match.8 else {
            return try local(year: year, month: month, day: day, hour: hour, minute: minute, second: second,
                             fraction: fraction, original: original)
        }
        let naive = try naiveSeconds(year: year, month: month, day: day, hour: hour, minute: minute, second: second,
                                     original: original)
        var offset = 0
        if zone != "z" {
            let digits = zone.dropFirst().replacingOccurrences(of: ":", with: "")
            guard digits.count == 4, let hours = Int(digits.prefix(2)), let minutes = Int(digits.suffix(2)),
                  hours <= 14, minutes < 60 else { throw .usage("\"\(original)\" has an unreadable offset") }
            offset = (hours * 3_600 + minutes * 60) * (zone.first == "-" ? -1 : 1)
        }
        return Date(timeIntervalSince1970: naive - Double(offset) + fraction)
    }

    // MARK: Local wall-clock times

    /// The instant a local wall-clock time names, refusing one that happened twice or never.
    private func local(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int, fraction: Double,
                       original: String) throws(CLIError) -> Date {
        let naive = try naiveSeconds(year: year, month: month, day: day, hour: hour, minute: minute, second: second,
                                     original: original)
        // The offsets in use around that day; a candidate instant is valid if its own offset is the
        // one assumed.
        var offsets = Set<Int>()
        for shift in stride(from: -2.0, through: 2.0, by: 0.5) {
            offsets.insert(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: naive + shift * 86_400)))
        }
        let candidates = offsets.map { Date(timeIntervalSince1970: naive - Double($0) + fraction) }
            .filter { Double(timeZone.secondsFromGMT(for: $0)) == naive + fraction - $0.timeIntervalSince1970 }
            .sorted()
        let wall = String(format: "%04d-%02d-%02d %02d:%02d", year, month, day, hour, minute)
        let zoneName = timeZone.identifier
        switch candidates.count {
        case 1:
            return candidates[0]
        case 0:
            throw .usage("\(wall) did not exist in \(zoneName): the clocks went forward then. Give a time before or after the change, or an ISO time with its offset.")
        default:
            let choices = candidates.map { candidate -> String in
                let iso = String(format: "%04d-%02d-%02dT%02d:%02d", year, month, day, hour, minute)
                return iso + Format.offset(timeZone.secondsFromGMT(for: candidate))
            }
            throw .usage("\(wall) happened twice in \(zoneName) (the clocks went back). Say which with its offset: \(choices[0]) (the first) or \(choices[1]) (the second).")
        }
    }

    /// Seconds since 1970 if the wall-clock time were UTC; refuses impossible dates (February 30).
    private func naiveSeconds(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int,
                              original: String) throws(CLIError) -> Double {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard let date = utc.date(from: components),
              utc.dateComponents([.year, .month, .day], from: date) == DateComponents(year: year, month: month, day: day)
        else { throw .usage("\"\(original)\" is not a real date") }
        return date.timeIntervalSince1970
    }
}
