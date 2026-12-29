import Foundation
import WhispASR

/// One stored preference. JSON keeps the type, so a backup can't turn a number into text.
public enum PreferenceValue: Codable, Sendable, Equatable {
    case bool(Bool), int(Int), string(String)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .int(value) }
        else { self = .string(try container.decode(String.self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let value):   try container.encode(value)
        case .int(let value):    try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }
}

/// JSON-serializable snapshot of user settings for export/import.
/// API keys and the license key are **intentionally excluded** (no such fields exist here).
public struct SettingsBackup: Codable, Sendable, Equatable {
    public var profiles: [PowerProfile]
    public var hotkeyKeyCode: UInt16?
    public var hotkeyModifiers: Int
    public var enhancementEnabled: Bool
    public var defaultPrompt: String
    /// UserDefaults values by key. Optional: older backups don't have it.
    public var preferences: [String: PreferenceValue]?

    public init(profiles: [PowerProfile] = [], hotkeyKeyCode: UInt16? = nil, hotkeyModifiers: Int = 0,
                enhancementEnabled: Bool = false, defaultPrompt: String = "",
                preferences: [String: PreferenceValue]? = nil) {
        self.profiles = profiles
        self.hotkeyKeyCode = hotkeyKeyCode
        self.hotkeyModifiers = hotkeyModifiers
        self.enhancementEnabled = enhancementEnabled
        self.defaultPrompt = defaultPrompt
        self.preferences = preferences
    }

    public func exportJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static func from(_ data: Data) throws -> SettingsBackup {
        try JSONDecoder().decode(SettingsBackup.self, from: data)
    }
}
