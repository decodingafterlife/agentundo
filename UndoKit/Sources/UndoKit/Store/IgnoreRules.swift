import Foundation

/// Which paths of a watched folder are never copied, in a subset of `.gitignore` syntax:
///
/// - One rule per line. Blank lines and lines starting with `#` are skipped; trailing spaces are
///   dropped. A backslash makes the next character literal (`\#`, `\!`, `\*`).
/// - A rule without `/` matches a name at any depth (`node_modules`, `*.tmp`). A rule with a `/`
///   other than a trailing one is anchored at the folder root (`build/out`, `docs/*.pdf`); a leading
///   `/` only anchors.
/// - `*` matches any run of characters within a name, `?` one character, `[abc]`, `[a-z]` and `[!a-z]`
///   one character from a set. A `**` component matches any number of components (`**/cache`,
///   `logs/**`, `a/**/b`); `logs/**` matches what is inside `logs`, not `logs` itself.
/// - A trailing `/` matches directories only.
/// - `!` (re-including a path) is not supported: a rule starting with `!` is rejected.
///
/// Names are compared as the folder's volume compares them: patterns and names are both turned into
/// path keys (`PathKey`), so `*.TMP` matches `a.tmp` exactly when the volume is case-insensitive, and
/// composed and decomposed accents always match. Everything below an ignored directory is ignored.
public struct IgnoreRules: Sendable, Equatable {
    public enum Problem: Error, Equatable, CustomStringConvertible {
        case negationUnsupported(line: Int, String)
        case emptyPattern(line: Int, String)
        case invalidPattern(line: Int, String, reason: String)

        public var description: String {
            switch self {
            case .negationUnsupported(let line, let text):
                "ignore rule \(line) (\(text)): rules starting with ! are not supported; write \\! for a name starting with !"
            case .emptyPattern(let line, let text): "ignore rule \(line) (\(text)) matches nothing"
            case .invalidPattern(let line, let text, let reason): "ignore rule \(line) (\(text)): \(reason)"
            }
        }
    }

    /// The rules every folder starts with: dependencies, caches and build output that tools recreate,
    /// and Finder's `.DS_Store`. `.git` is watched. Project output folders with common names
    /// (`dist`, `build`, `target`) are watched too: they can hold hand-written files.
    public static let defaultRules = [
        "node_modules/", ".build/", "DerivedData/", ".venv/", "venv/", "__pycache__/",
        ".next/", ".turbo/", ".gradle/", ".pytest_cache/", ".mypy_cache/", ".tox/",
        ".DS_Store", "*.tmp",
    ]

    public static let defaultText = defaultRules.joined(separator: "\n") + "\n"

    /// The text the rules were parsed from.
    public let text: String
    public let caseSensitive: Bool
    let rules: [Rule]

    public init(_ text: String, caseSensitive: Bool) throws {
        self.text = text
        self.caseSensitive = caseSensitive
        var rules: [Rule] = []
        for (index, rawLine) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if let rule = try Rule(line: String(rawLine), number: index + 1, caseSensitive: caseSensitive) {
                rules.append(rule)
            }
        }
        self.rules = rules
    }

    public static func == (a: IgnoreRules, b: IgnoreRules) -> Bool {
        a.text == b.text && a.caseSensitive == b.caseSensitive
    }

    /// Whether `relativePath` is ignored: it, or one of the directories above it, matches a rule.
    public func isIgnored(_ relativePath: String, isDirectory: Bool) throws -> Bool {
        let keys = try PathKey.components(of: relativePath).map { PathKey.componentKey($0, caseSensitive: caseSensitive) }
        for end in keys.indices.dropLast() where matches(keys: keys[...end], isDirectory: true) {
            return true
        }
        return matches(keys: keys[...], isDirectory: isDirectory)
    }

    /// Whether the item with these path-key components matches a rule itself. A walk that never enters
    /// ignored directories needs only this. Items a restore is working on (`restoreTemporaryPrefix`)
    /// always match, whatever the folder's rules say.
    func matches(keys: ArraySlice<String>, isDirectory: Bool) -> Bool {
        if let last = keys.last, last.hasPrefix(Self.restoreTemporaryPrefix) { return true }
        return rules.contains { $0.matches(keys, isDirectory: isDirectory) }
    }

    /// Names a restore gives the items it is building or has swapped out, in the folder being
    /// restored: never watched, captured or restored. All ASCII lowercase, so path keys keep it as is.
    public static let restoreTemporaryPrefix = ".agentundo-restore-"
}

struct Rule: Sendable {
    enum Segment: Sendable {
        /// `**`: any number of components.
        case anyDepth
        case glob([Token])
    }

    enum Token: Sendable, Equatable {
        case literal(Character)
        case anyOne
        case anyRun
        case set(negated: Bool, items: [SetItem])
    }

    enum SetItem: Sendable, Equatable {
        case single(Character)
        case range(Character, Character)
    }

    var segments: [Segment]
    var anchored: Bool
    var directoryOnly: Bool
    /// The rule as written, without trailing spaces: two rules with the same source are the same rule.
    var source: String

    /// Parses one line; nil for blank lines and comments.
    init?(line rawLine: String, number: Int, caseSensitive: Bool) throws {
        var line = rawLine
        if line.hasSuffix("\r") { line.removeLast() }
        // Trailing spaces are dropped unless escaped.
        while let last = line.last, last == " " || last == "\t" {
            let beforeLast = line.dropLast()
            if beforeLast.last == "\\" && Self.escapes(beforeLast) { break }
            line.removeLast()
        }
        if line.isEmpty || line.hasPrefix("#") { return nil }
        if line.hasPrefix("!") { throw IgnoreRules.Problem.negationUnsupported(line: number, rawLine) }
        source = line

        directoryOnly = line.hasSuffix("/") && Self.escapes(line.dropLast()) == false
        if directoryOnly { line.removeLast() }
        let leadingSlash = line.hasPrefix("/")
        if leadingSlash { line.removeFirst() }
        guard !line.isEmpty else { throw IgnoreRules.Problem.emptyPattern(line: number, rawLine) }

        let parts = line.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: \.isEmpty) else {
            throw IgnoreRules.Problem.invalidPattern(line: number, rawLine, reason: "empty path component (//)")
        }
        anchored = leadingSlash || parts.count > 1
        segments = try parts.map { part in
            if part == "**" { return .anyDepth }
            let key = PathKey.componentKey(part, caseSensitive: caseSensitive)
            return .glob(try Self.tokens(key, line: number, text: rawLine))
        }
        if !anchored, case .anyDepth = segments[0] {
            // A lone `**` would ignore everything; a rule like that is a mistake, not a wish.
            throw IgnoreRules.Problem.invalidPattern(line: number, rawLine, reason: "** alone matches every path")
        }
    }

    /// Whether the text ends in an odd number of backslashes, i.e. the next character is escaped.
    private static func escapes(_ text: Substring) -> Bool {
        text.reversed().prefix { $0 == "\\" }.count % 2 == 1
    }

    private static func tokens(_ pattern: String, line: Int, text: String) throws -> [Token] {
        let characters = Array(pattern)
        var tokens: [Token] = []
        var index = 0
        func fail(_ reason: String) -> IgnoreRules.Problem {
            .invalidPattern(line: line, text, reason: reason)
        }
        while index < characters.count {
            let character = characters[index]
            switch character {
            case "\\":
                guard index + 1 < characters.count else { throw fail("ends with a backslash") }
                tokens.append(.literal(characters[index + 1]))
                index += 2
            case "*":
                if tokens.last != .anyRun { tokens.append(.anyRun) }
                index += 1
            case "?":
                tokens.append(.anyOne)
                index += 1
            case "[":
                var cursor = index + 1
                var negated = false
                if cursor < characters.count, characters[cursor] == "!" || characters[cursor] == "^" {
                    negated = true
                    cursor += 1
                }
                var items: [SetItem] = []
                var first = true
                while cursor < characters.count, characters[cursor] != "]" || first {
                    first = false
                    var low = characters[cursor]
                    if low == "\\" {
                        guard cursor + 1 < characters.count else { throw fail("ends with a backslash") }
                        cursor += 1
                        low = characters[cursor]
                    }
                    if cursor + 2 < characters.count, characters[cursor + 1] == "-", characters[cursor + 2] != "]" {
                        var high = characters[cursor + 2]
                        cursor += 2
                        if high == "\\" {
                            guard cursor + 1 < characters.count else { throw fail("ends with a backslash") }
                            cursor += 1
                            high = characters[cursor]
                        }
                        guard low <= high else { throw fail("range \(low)-\(high) is backwards") }
                        items.append(.range(low, high))
                    } else {
                        items.append(.single(low))
                    }
                    cursor += 1
                }
                guard cursor < characters.count else { throw fail("[ without a closing ]") }
                tokens.append(.set(negated: negated, items: items))
                index = cursor + 1
            default:
                tokens.append(.literal(character))
                index += 1
            }
        }
        return tokens
    }

    func matches(_ keys: ArraySlice<String>, isDirectory: Bool) -> Bool {
        if directoryOnly && !isDirectory { return false }
        guard let name = keys.last else { return false }
        if !anchored {
            guard case .glob(let tokens) = segments[0] else { return false }
            return Self.glob(tokens[...], Array(name)[...])
        }
        return Self.match(segments[...], Array(keys)[...])
    }

    private static func match(_ segments: ArraySlice<Segment>, _ names: ArraySlice<String>) -> Bool {
        guard let segment = segments.first else { return names.isEmpty }
        switch segment {
        case .anyDepth:
            // A trailing `**` matches what is inside, so it needs at least one component.
            let minimum = segments.count == 1 ? 1 : 0
            guard names.count >= minimum else { return false }
            for skip in minimum...names.count where match(segments.dropFirst(), names.dropFirst(skip)) {
                return true
            }
            return false
        case .glob(let tokens):
            guard let name = names.first, glob(tokens[...], Array(name)[...]) else { return false }
            return match(segments.dropFirst(), names.dropFirst())
        }
    }

    /// Matches one name against one component's tokens. `*` backtracks; names are short.
    private static func glob(_ tokens: ArraySlice<Token>, _ name: ArraySlice<Character>) -> Bool {
        guard let token = tokens.first else { return name.isEmpty }
        switch token {
        case .anyRun:
            var rest = name
            while true {
                if glob(tokens.dropFirst(), rest) { return true }
                guard !rest.isEmpty else { return false }
                rest = rest.dropFirst()
            }
        case .anyOne:
            return !name.isEmpty && glob(tokens.dropFirst(), name.dropFirst())
        case .literal(let character):
            return name.first == character && glob(tokens.dropFirst(), name.dropFirst())
        case .set(let negated, let items):
            guard let character = name.first else { return false }
            let inSet = items.contains { item in
                switch item {
                case .single(let single): character == single
                case .range(let low, let high): low <= character && character <= high
                }
            }
            return inSet != negated && glob(tokens.dropFirst(), name.dropFirst())
        }
    }
}
