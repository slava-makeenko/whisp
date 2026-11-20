import Foundation

public enum ThemePalette: String, CaseIterable, Sendable, Identifiable {
    case clayPaper, graphiteClay, inkEmber, sage

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .clayPaper:    "Clay Paper"
        case .graphiteClay: "Graphite + Clay"
        case .inkEmber:     "Ink & Ember"
        case .sage:         "Sage"
        }
    }

    public static let `default`: ThemePalette = .graphiteClay
    public static let storageKey = "themePalette"

    public func tokens(dark: Bool) -> ThemeTokens {
        switch (self, dark) {
        case (.clayPaper, false):
            ThemeTokens(window: 0xF7F4EF, surface: 0xFFFFFF, text: 0x20212B, text2: 0x4A443F,
                        muted: 0x6B645B, accent: 0x9E6752, onAccent: 0xFFFFFF, highlight: 0xFED7A5)
        case (.clayPaper, true):
            ThemeTokens(window: 0x16161E, surface: 0x20212B, text: 0xF7F4EF, text2: 0xD6D0C6,
                        muted: 0xA9A296, accent: 0xC29984, onAccent: 0x20212B, highlight: 0xFED7A5)
        case (.graphiteClay, false):
            ThemeTokens(window: 0xF5F5F7, surface: 0xFFFFFF, text: 0x1D1D1F, text2: 0x3A3A3C,
                        muted: 0x6E6E73, accent: 0xA8603F, onAccent: 0xFFFFFF, highlight: 0xF6D9C4)
        case (.graphiteClay, true):
            ThemeTokens(window: 0x1C1C1E, surface: 0x2C2C2E, text: 0xF5F5F7, text2: 0xD1D1D6,
                        muted: 0x98989D, accent: 0xD98B66, onAccent: 0x1C1C1E, highlight: 0xF6D9C4)
        case (.inkEmber, false):
            ThemeTokens(window: 0xFBF8F3, surface: 0xFFFFFF, text: 0x1A1714, text2: 0x3F3934,
                        muted: 0x6A625A, accent: 0xC2410C, onAccent: 0xFFFFFF, highlight: 0xFFE3C2)
        case (.inkEmber, true):
            ThemeTokens(window: 0x141210, surface: 0x221F1B, text: 0xF6F1EA, text2: 0xDDD5CB,
                        muted: 0xA39B91, accent: 0xF08A4B, onAccent: 0x141210, highlight: 0xFFE3C2)
        case (.sage, false):
            ThemeTokens(window: 0xF4F6F3, surface: 0xFFFFFF, text: 0x1B211D, text2: 0x36403A,
                        muted: 0x5F6B63, accent: 0x3F6B55, onAccent: 0xFFFFFF, highlight: 0xDDEBD9)
        case (.sage, true):
            ThemeTokens(window: 0x121614, surface: 0x1E2420, text: 0xEEF2EE, text2: 0xD3DAD4,
                        muted: 0x9AA59D, accent: 0x86B79C, onAccent: 0x121614, highlight: 0xDDEBD9)
        }
    }

    public static func migrated(themePalette: String?, legacyAccent: String?) -> ThemePalette {
        if let themePalette, let palette = ThemePalette(rawValue: themePalette) {
            return palette
        }
        guard let legacyAccent else { return .default }
        return legacyAccent == "clay" ? .clayPaper : .graphiteClay
    }
}

public struct ThemeTokens: Sendable, Equatable {
    public let window: UInt32
    public let surface: UInt32
    public let text: UInt32
    public let text2: UInt32
    public let muted: UInt32
    public let accent: UInt32
    public let onAccent: UInt32
    public let highlight: UInt32
}

public enum Contrast {
    public static func ratio(_ a: UInt32, _ b: UInt32) -> Double {
        let a = luminance(a)
        let b = luminance(b)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    private static func luminance(_ color: UInt32) -> Double {
        func linear(_ channel: UInt32) -> Double {
            let value = Double(channel) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear((color >> 16) & 0xFF)
            + 0.7152 * linear((color >> 8) & 0xFF)
            + 0.0722 * linear(color & 0xFF)
    }
}
