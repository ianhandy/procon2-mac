import Foundation

/// Saved profiles and known controllers, stored in
/// ~/.config/procon2/settings.json. A profile is a named button mapping plus
/// the motion setting. Each controller keeps a display name and the profile
/// it last used. The active profile's mapping is also mirrored to remap.json
/// so `procon2 bridge` on the command line uses the same mapping.
struct Profile: Codable, Equatable {
    var remap: [String: String] = [:]
    var motion = true
}

struct ControllerRecord: Codable, Equatable {
    var name: String
    var profile: String
}

struct SettingsFile: Codable, Equatable {
    static let defaultProfileName = "Default"

    var profiles: [String: Profile] = [defaultProfileName: Profile()]
    /// Keyed by the controller's Bluetooth identifier on this Mac.
    var controllers: [String: ControllerRecord] = [:]
    /// Profile used when no known controller is connected.
    var lastProfile = defaultProfileName

    static let path = NSString(string: "~/.config/procon2/settings.json").expandingTildeInPath

    var sortedProfileNames: [String] {
        profiles.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Load the file, or start from the existing remap.json on first use.
    static func load() -> SettingsFile {
        if let data = FileManager.default.contents(atPath: path),
           var file = try? JSONDecoder().decode(SettingsFile.self, from: data) {
            if file.profiles.isEmpty { file.profiles[defaultProfileName] = Profile() }
            if file.profiles[file.lastProfile] == nil { file.lastProfile = file.sortedProfileNames[0] }
            return file
        }
        var file = SettingsFile()
        if let existing = try? ButtonRemap.load(arguments: []) {
            file.profiles[defaultProfileName]?.remap = existing.dictionary
        }
        return file
    }

    func save() throws {
        let url = URL(fileURLWithPath: Self.path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    /// A name not yet used by any profile, based on the given one.
    func uniqueProfileName(_ base: String) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = trimmed.isEmpty ? "Profile" : trimmed
        if profiles[root] == nil { return root }
        var n = 2
        while profiles["\(root) \(n)"] != nil { n += 1 }
        return "\(root) \(n)"
    }

    /// Default display name for a controller seen for the first time.
    func newControllerName() -> String {
        let used = Set(controllers.values.map { $0.name })
        if !used.contains("Pro Controller 2") { return "Pro Controller 2" }
        var n = 2
        while used.contains("Pro Controller 2 (\(n))") { n += 1 }
        return "Pro Controller 2 (\(n))"
    }
}
