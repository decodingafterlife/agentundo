import Foundation

/// Masks likely secrets in a command before it becomes a checkpoint label ("before: <command>"),
/// which the timeline, `agentundo sessions` and the app show. Only the label is changed, never
/// the command. It masks more than it must rather than less:
/// - the value of a variable or flag whose name contains KEY, TOKEN, SECRET, PASSWORD or AUTH
///   (not AUTHOR): `export NAME=…`, `NAME=… cmd`, `--name=…`, `--name …` become `NAME=****`,
///   `--name=****`, `--name ****`;
/// - header values: `Authorization: …`, any header whose name contains those words, and the
///   credentials after `Bearer` or `Basic`;
/// - a password in a URL (`https://user:****@host`);
/// - tokens with a known prefix (`sk-`, `ghp_`, `github_pat_`, `xoxb-`, `AKIA`, …), keeping the
///   prefix, and any run of 32 or more letters, digits, `_` and `-` that mixes letters and digits.
///
/// Not caught: a secret with `/` or `+` in it (base64) and no telling name, flag or header; one
/// shorter than 32 characters with no known prefix.
public enum LabelRedaction {
    public static let mask = "****"

    /// The words that make a name sensitive (case-insensitive). AUTH does not count in AUTHOR.
    private static let sensitive = "(?:key|token|secret|password|passwd|auth(?!or))"

    public static func redact(_ text: String) -> String {
        var result = text
        // Flags first: `--api-key=v` would otherwise be read as the assignment `key=v`.
        result = replace(#"(?<![A-Za-z0-9_-])(--?[A-Za-z0-9][A-Za-z0-9_-]*)(=|[ \t]+)("[^"]*"?|'[^']*'?|[^\s;&|<>'"]+)"#,
                         in: result) { groups in
            guard groups[1].range(of: sensitive, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
            // `--name value`: the next word is the value unless it is another option.
            if groups[2] != "=" && groups[3].hasPrefix("-") { return nil }
            return groups[1] + groups[2] + mask
        }
        result = replace(#"(?<![A-Za-z0-9_$-])([A-Za-z_][A-Za-z0-9_]*)=("[^"]*"?|'[^']*'?|[^\s;&|<>'"]+)"#, in: result) { groups in
            guard groups[1].range(of: sensitive, options: [.regularExpression, .caseInsensitive]) != nil,
                  groups[2] != mask else { return nil }
            return groups[1] + "=" + mask
        }
        // Headers (curl -H "Authorization: …", "X-Api-Key: …"): the value up to the closing quote.
        result = replace(#"(?i)(?<![A-Za-z0-9-])((?:proxy-)?authorization|[A-Za-z0-9-]*"# + sensitive
                         + #"[A-Za-z0-9-]*)(\s*:\s*)([^"'\n]+)"#, in: result) { groups in
            groups[3].hasPrefix(mask) ? nil : groups[1] + groups[2] + mask
        }
        result = replace(#"(?i)\b(bearer|basic)(\s+)([A-Za-z0-9._~+/=-]+)"#, in: result) { groups in
            groups[3] == mask ? nil : groups[1] + groups[2] + mask
        }
        result = replace(#"(://[^/\s:@'"]+:)([^@\s/'"]+)@"#, in: result) { groups in
            groups[2] == mask ? nil : groups[1] + mask + "@"
        }
        result = replace(#"(?<![A-Za-z0-9])(sk-(?:live-|test-|proj-|ant-)?|[spr]k_(?:live|test)_|gh[pousr]_|github_pat_|glpat-|xox[abprs]-|AKIA|ASIA|AIza|npm_|hf_)[A-Za-z0-9_-]{12,}"#,
                         in: result) { groups in groups[1] + mask }
        result = replace(#"(?<![A-Za-z0-9_-])[A-Za-z0-9_-]{32,}(?![A-Za-z0-9_-])"#, in: result) { groups in
            let run = groups[0]
            guard run.contains(where: \.isLetter), run.contains(where: \.isNumber) else { return nil }
            return mask
        }
        return result
    }

    /// Replaces each match of `pattern` with what `transform` makes of its groups (0: the whole
    /// match); nil keeps the match.
    private static func replace(_ pattern: String, in text: String, _ transform: ([String]) -> String?) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            preconditionFailure("invalid redaction pattern")
        }
        let source = text as NSString
        var result = ""
        var last = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let groups = (0..<match.numberOfRanges).map { index -> String in
                let range = match.range(at: index)
                return range.location == NSNotFound ? "" : source.substring(with: range)
            }
            guard let replacement = transform(groups) else { continue }
            result += source.substring(with: NSRange(location: last, length: match.range.location - last)) + replacement
            last = match.range.location + match.range.length
        }
        return result + source.substring(from: last)
    }
}
