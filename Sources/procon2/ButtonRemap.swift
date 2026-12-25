import Foundation

/// User button remapping, applied to the controller's buttons before they
/// are encoded for the virtual pad, so it works for either driver identity.
/// Buttons are named as printed on the Pro Controller 2.
///
/// Sources, lowest priority first:
///   1. ~/.config/procon2/remap.json   {"GL": "LStick", "GR": "RStick"}
///   2. --map GL=LStick,GR=RStick      (overrides the file per button)
/// A target of "none" disables the button. Unlisted buttons keep their role.
struct ButtonRemap {
    static let configPath = NSString(string: "~/.config/procon2/remap.json").expandingTildeInPath

    static let names: [(String, SW2Buttons)] = [
        ("a", .a), ("b", .b), ("x", .x), ("y", .y),
        ("l", .l), ("r", .r), ("zl", .zl), ("zr", .zr),
        ("minus", .minus), ("plus", .plus), ("home", .home), ("capture", .capture), ("c", .c),
        ("lstick", .lStick), ("rstick", .rStick),
        ("up", .dpadUp), ("down", .dpadDown), ("left", .dpadLeft), ("right", .dpadRight),
        ("gl", .gl), ("gr", .gr),
    ]
    private static let aliases: [String: String] = [
        "l3": "lstick", "r3": "rstick", "-": "minus", "+": "plus",
        "dpadup": "up", "dpaddown": "down", "dpadleft": "left", "dpadright": "right",
    ]

    /// source button raw value -> target buttons (empty = disabled)
    private var table: [UInt32: SW2Buttons] = [:]
    private var sources = SW2Buttons()

    var isEmpty: Bool { table.isEmpty }

    static func button(named raw: String) -> SW2Buttons? {
        var key = raw.trimmingCharacters(in: .whitespaces).lowercased()
        key = aliases[key] ?? key
        return names.first { $0.0 == key }?.1
    }

    static func name(of button: SW2Buttons) -> String {
        SW2Buttons.names.first { $0.0 == button }?.1 ?? "?"
    }

    /// Add one rule. Throws a readable error for unknown names.
    mutating func set(source: String, target: String) throws {
        guard let from = Self.button(named: source) else {
            throw ProcError("Unknown button '\(source)'. Valid names: \(Self.validNames)")
        }
        let trimmed = target.trimmingCharacters(in: .whitespaces).lowercased()
        var to = SW2Buttons()
        if trimmed != "none" {
            // "A&B" presses both targets at once.
            for part in trimmed.split(separator: "&") {
                guard let b = Self.button(named: String(part)) else {
                    throw ProcError("Unknown button '\(part)'. Valid names: \(Self.validNames), none")
                }
                to.insert(b)
            }
        }
        table[from.rawValue] = to
        sources.insert(from)
    }

    static var validNames: String { names.map { $0.0 }.joined(separator: " ") }

    /// Parse "GL=LStick,GR=RStick".
    mutating func add(spec: String) throws {
        for pair in spec.split(separator: ",") where !pair.isEmpty {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else {
                throw ProcError("Bad mapping '\(pair)'. Use SOURCE=TARGET, for example GL=LStick.")
            }
            try set(source: parts[0], target: parts[1])
        }
    }

    /// Load the config file (if any), then apply --map overrides.
    static func load(arguments: [String]) throws -> ButtonRemap {
        var remap = ButtonRemap()
        if !arguments.contains("--no-map-file"),
           let data = FileManager.default.contents(atPath: configPath) {
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
                throw ProcError("\(configPath) is not a JSON object of button names, e.g. {\"GL\": \"LStick\"}.")
            }
            for (source, target) in json.sorted(by: { $0.key < $1.key }) {
                try remap.set(source: source, target: target)
            }
        }
        var i = 0
        while i < arguments.count {
            if arguments[i] == "--map", i + 1 < arguments.count {
                try remap.add(spec: arguments[i + 1])
                i += 1
            }
            i += 1
        }
        return remap
    }

    /// The rule for one physical button: nil when it has none, an empty
    /// set when it is disabled.
    func target(for source: SW2Buttons) -> SW2Buttons? {
        table[source.rawValue]
    }

    /// Set (or with nil, remove) the rule for one physical button.
    mutating func setRule(_ source: SW2Buttons, target: SW2Buttons?) {
        if let target {
            table[source.rawValue] = target
            sources.insert(source)
        } else {
            table[source.rawValue] = nil
            sources.remove(source)
        }
    }

    mutating func removeAll() {
        table.removeAll()
        sources = []
    }

    private static func key(for button: SW2Buttons) -> String {
        names.first { $0.1 == button }?.0 ?? "?"
    }

    /// The rules as name pairs, e.g. ["gl": "lstick", "c": "none"].
    var dictionary: [String: String] {
        var json: [String: String] = [:]
        for (raw, target) in table {
            let parts = Self.names.filter { target.contains($0.1) }.map { $0.0 }
            json[Self.key(for: SW2Buttons(rawValue: raw))] = parts.isEmpty ? "none" : parts.joined(separator: "&")
        }
        return json
    }

    /// Build from name pairs; entries with unknown names are skipped.
    init(dictionary: [String: String]) {
        for (source, target) in dictionary.sorted(by: { $0.key < $1.key }) {
            try? set(source: source, target: target)
        }
    }

    init() {}

    /// Write the rules to the config file, in the format load() reads.
    func save() throws {
        let url = URL(fileURLWithPath: Self.configPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: dictionary, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }

    func apply(_ buttons: SW2Buttons) -> SW2Buttons {
        guard !table.isEmpty else { return buttons }
        // Buttons without a rule pass through. Rules read the physical
        // state, so swaps like A=B,B=A work.
        var out = buttons.subtracting(sources)
        for (raw, target) in table where buttons.contains(SW2Buttons(rawValue: raw)) {
            out.formUnion(target)
        }
        return out
    }

    var summary: String {
        table.sorted { $0.key < $1.key }.map { raw, target in
            let names = target.pressedNames
            return "\(Self.name(of: SW2Buttons(rawValue: raw)))=\(names.isEmpty ? "none" : names.joined(separator: "&"))"
        }.joined(separator: ", ")
    }
}
