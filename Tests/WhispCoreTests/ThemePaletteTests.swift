import Testing
@testable import WhispCore

@Suite("Theme palettes")
struct ThemePaletteTests {
    @Test("fresh install uses the default palette")
    func freshInstall() {
        #expect(ThemePalette.default == .graphiteClay)
        #expect(ThemePalette.migrated(themePalette: nil, legacyAccent: nil) == .default)
    }

    @Test("legacy clay migrates to Clay Paper")
    func legacyClay() {
        #expect(ThemePalette.migrated(themePalette: nil, legacyAccent: "clay") == .clayPaper)
    }

    @Test("other legacy accents migrate to Graphite + Clay", arguments: ["violet", "", "unknown"])
    func otherLegacyAccents(legacyAccent: String) {
        #expect(ThemePalette.migrated(themePalette: nil, legacyAccent: legacyAccent) == .graphiteClay)
    }

    @Test("explicit palette wins over legacy accent", arguments: ThemePalette.allCases)
    func explicitPalette(palette: ThemePalette) {
        #expect(ThemePalette.migrated(themePalette: palette.rawValue, legacyAccent: "clay") == palette)
        #expect(ThemePalette.migrated(themePalette: palette.rawValue, legacyAccent: "violet") == palette)
        #expect(ThemePalette.migrated(themePalette: palette.rawValue, legacyAccent: nil) == palette)
    }

    @Test("unknown palette falls back to legacy migration")
    func unknownPalette() {
        #expect(ThemePalette.migrated(themePalette: "garbage", legacyAccent: "clay") == .clayPaper)
        #expect(ThemePalette.migrated(themePalette: "garbage", legacyAccent: "violet") == .graphiteClay)
        #expect(ThemePalette.migrated(themePalette: "garbage", legacyAccent: nil) == .default)
    }

    @Test("semantic colors meet contrast thresholds", arguments: ThemePalette.allCases, [false, true])
    func contrast(palette: ThemePalette, dark: Bool) {
        let tokens = palette.tokens(dark: dark)
        #expect(Contrast.ratio(tokens.text, tokens.window) >= 7.0)
        #expect(Contrast.ratio(tokens.text, tokens.surface) >= 7.0)
        #expect(Contrast.ratio(tokens.muted, tokens.window) >= 4.5)
        #expect(Contrast.ratio(tokens.onAccent, tokens.accent) >= 4.5)
        #expect(Contrast.ratio(tokens.accent, tokens.window) >= 3.0)
    }

    @Test("black and white have contrast 21")
    func blackAndWhite() {
        #expect(Contrast.ratio(0x000000, 0xFFFFFF) == 21.0)
        #expect(Contrast.ratio(0xFFFFFF, 0x000000) == 21.0)
    }

    @Test("identical colors have contrast 1")
    func sameColor() {
        #expect(Contrast.ratio(0x9E6752, 0x9E6752) == 1.0)
    }
}
