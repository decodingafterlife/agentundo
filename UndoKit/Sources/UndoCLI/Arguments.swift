/// Hand-written argument parsing: positionals, flags (`--yes`) and options with a value
/// (`--at <value>` or `--at=<value>`); `--` ends the options.
struct ParsedArguments: Equatable {
    var positionals: [String] = []
    var flags: Set<String> = []
    var values: [String: String] = [:]

    func flag(_ name: String) -> Bool { flags.contains(name) }
    func value(_ name: String) -> String? { values[name] }
}

struct ArgumentSpec {
    var flags: Set<String> = []
    var options: Set<String> = []
    /// Short aliases, such as `-h` for `--help`.
    var aliases: [String: String] = ["-h": "--help"]

    func parse(_ arguments: [String]) throws(CLIError) -> ParsedArguments {
        var result = ParsedArguments()
        var index = 0
        var optionsEnded = false
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if optionsEnded || !argument.hasPrefix("-") || argument == "-" {
                result.positionals.append(argument)
                continue
            }
            if argument == "--" {
                optionsEnded = true
                continue
            }
            var name = aliases[argument] ?? argument
            var inlineValue: String?
            if let equals = name.firstIndex(of: "="), name.hasPrefix("--") {
                inlineValue = String(name[name.index(after: equals)...])
                name = String(name[..<equals])
            }
            if flags.contains(name) {
                guard inlineValue == nil else { throw .usage("\(name) takes no value") }
                result.flags.insert(name)
            } else if options.contains(name) {
                if let inlineValue {
                    result.values[name] = inlineValue
                } else {
                    guard index < arguments.count else { throw .usage("\(name) needs a value") }
                    result.values[name] = arguments[index]
                    index += 1
                }
            } else {
                throw .usage("unknown option \(argument)")
            }
        }
        return result
    }
}
