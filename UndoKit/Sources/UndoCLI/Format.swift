import Foundation
import UndoIPC

/// Text formatting for readable output.
enum Format {
    /// "Thu 11 Dec 2026 14:00:00 IST (+05:30)".
    static func absolute(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEE d MMM yyyy HH:mm:ss zzz"
        return formatter.string(from: date) + " (" + offset(timeZone.secondsFromGMT(for: date)) + ")"
    }

    /// "Thu 11 Dec 14:00:00", for lists.
    static func short(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEE d MMM HH:mm:ss"
        return formatter.string(from: date)
    }

    static func offset(_ seconds: Int) -> String {
        let sign = seconds < 0 ? "-" : "+"
        let magnitude = abs(seconds)
        return String(format: "%@%02d:%02d", sign, magnitude / 3_600, (magnitude % 3_600) / 60)
    }

    /// "2 h 13 min ago", "40 s ago", "3 days ago".
    static func ago(_ date: Date, now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date).rounded())
        if seconds < 0 { return "in the future" }
        if seconds < 60 { return "\(seconds) s ago" }
        if seconds < 3_600 { return "\(seconds / 60) min ago" }
        if seconds < 86_400 {
            let minutes = (seconds % 3_600) / 60
            return "\(seconds / 3_600) h" + (minutes > 0 ? " \(minutes) min" : "") + " ago"
        }
        let days = seconds / 86_400
        return "\(days) day\(days == 1 ? "" : "s") ago"
    }

    static func bytes(_ count: Int64) -> String {
        let units = ["bytes", "KB", "MB", "GB", "TB"]
        var value = Double(count)
        var unit = 0
        while value >= 1_000, unit < units.count - 1 {
            value /= 1_000
            unit += 1
        }
        return unit == 0 ? "\(count) bytes" : String(format: "%.1f %@", value, units[unit])
    }

    static func count(_ number: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        formatter.usesGroupingSeparator = true
        return formatter.string(from: NSNumber(value: number)) ?? String(number)
    }

    static func plural(_ number: Int, _ word: String, _ plural: String? = nil) -> String {
        "\(count(number)) \(number == 1 ? word : plural ?? word + "s")"
    }

    /// The path with the home folder shown as `~`.
    static func path(_ path: String, home: String) -> String {
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// The path as a shell word: plain if it is safe, otherwise single-quoted.
    /// Whether `a` comes before `b` in Finder's order: folder by folder, numbers by value and case
    /// ignored ("file2" before "file10"), so a folder's contents follow it. For display only: the
    /// names themselves are never changed.
    static func finderOrder(_ a: String, _ b: String) -> Bool {
        let left = a.split(separator: "/", omittingEmptySubsequences: false)
        let right = b.split(separator: "/", omittingEmptySubsequences: false)
        for (x, y) in zip(left, right) where x != y {
            switch String(x).localizedStandardCompare(String(y)) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return x.utf8.lexicographicallyPrecedes(y.utf8)
            }
        }
        return left.count < right.count
    }

    /// What an approximate checkpoint's note says, and the paths it shows at an older version
    /// (relative to the folder, at most `limit`), each with its reason codes in brackets.
    static func approximateNote(_ snapshot: SnapshotInfo, limit: Int = 10) -> [String] {
        let codes = { (reasons: [ApproximateReason]) in
            reasons.isEmpty ? "" : " [" + reasons.map(\.rawValue).joined(separator: ",") + "]"
        }
        guard let paths = snapshot.approximatePaths, !paths.isEmpty else {
            return ["(approximate\(codes(snapshot.approximateReason.map { [$0] } ?? [])): "
                    + "changes from its last moments may be in the next snapshot)"]
        }
        var lines = ["(approximate: \(plural(paths.count, "path")) changed after it before they could be copied, or were "
                     + "not recorded in time; shown at their last version before it:"]
        lines += paths.prefix(limit).map { "  " + shellWord($0, home: "/") + codes(snapshot.approximateReasons?[$0] ?? []) }
        if paths.count > limit { lines.append("  and \(count(paths.count - limit)) more") }
        lines[lines.count - 1] += ")"
        return lines
    }

    static func shellWord(_ path: String, home: String) -> String {
        let safe = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+,@%=:")
        if path.hasPrefix(home + "/"), path.dropFirst(home.count + 1).allSatisfy(safe.contains) {
            return "~/" + path.dropFirst(home.count + 1)
        }
        if !path.isEmpty, path.allSatisfy(safe.contains) { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
