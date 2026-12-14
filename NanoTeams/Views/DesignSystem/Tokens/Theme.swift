import SwiftUI

// MARK: - Theme

/// One unified theme choice combining color-scheme intent and palette pick.
///
/// `system` / `light` / `dark` cover the classic appearance modes (dark = the
/// original Terminal palette). The other 14 cases are dark-only palette
/// variants. Light Mode (whether picked explicitly or via `.system` resolving
/// to light) always uses the shared paper surfaces; each theme contributes
/// its own contrast-corrected accent so the pick stays visible.
///
/// Storage: persisted via `@AppStorage(UserDefaultsKeys.activeTheme)`. The
/// `nonisolated` storage helpers below let the dynamic `NSColor` providers in
/// `Colors.swift` read the active theme without taking the main actor — they
/// run on AppKit's appearance-resolution thread.
nonisolated enum Theme: String, CaseIterable, Identifiable, Sendable {
    case system
    // MARK: Light themes
    case light
    case parchment
    case mist
    case sand
    case dawn
    case cream
    case daylight
    case blush
    case blueprint
    // MARK: Dark themes
    case terminal
    case oled
    case arctic
    case indigo
    case umber
    case lilac
    case marine
    case steel
    case plum
    case forest
    case amber
    case amethyst
    case neon
    case rose
    case cobalt

    var id: String { rawValue }

    /// Default theme for fresh installs — follow the system appearance.
    static let defaultTheme: Theme = .system

    private static let displayNameMap: [Theme: String] = [
        .system: "System",
        .light: "Light",
        .parchment: "Parchment",
        .mist: "Mist",
        .sand: "Sand",
        .dawn: "Dawn",
        .cream: "Cream",
        .daylight: "Daylight",
        .blush: "Blush",
        .blueprint: "Blueprint",
        .terminal: "Dark",
        .oled: "OLED",
        .arctic: "Arctic",
        .indigo: "Indigo",
        .umber: "Umber",
        .lilac: "Lilac",
        .marine: "Marine",
        .steel: "Steel",
        .plum: "Plum",
        .forest: "Forest",
        .amber: "Amber",
        .amethyst: "Amethyst",
        .neon: "Neon",
        .rose: "Rose",
        .cobalt: "Cobalt"
    ]

    var displayName: String { Self.displayNameMap[self] ?? rawValue }

    /// Returns the SwiftUI `.preferredColorScheme` argument: `nil` for `.system`
    /// (follow the OS), `.light` for every light theme, `.dark` for every dark
    /// theme (Terminal + the 13 themed dark variants).
    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light, .parchment, .mist, .sand, .dawn, .cream, .daylight, .blush, .blueprint:
            return .light
        default:
            return .dark
        }
    }

    // MARK: - Active theme storage

    /// Where the active theme is read from. `UserDefaults.standard` in production.
    ///
    /// A SLOT rather than a parameter, because `current` is a static read with no caller
    /// context — it is reached from AppKit's appearance-resolution thread through
    /// `Colors.nsThemed`, which has nowhere to thread an argument from. The neighbouring
    /// `migrateLegacyAppearanceIfNeeded(defaults:)` already takes its store as an argument;
    /// this is the same idea where an argument is not available.
    ///
    /// It exists because `UserDefaults.standard` is a CROSS-PROCESS channel and the test target
    /// runs parallel host processes that share one bundle-identifier defaults domain. A suite
    /// flipping the theme to assert colour resolution was therefore visible to every other
    /// worker, and `Colors.nsThemed` memoizes on a key containing `Theme.current` while minting
    /// a fresh dynamic `NSColor` per miss — instances that compare unequal at identical RGB. A
    /// flip landing between two lookups made two "identical" attributed strings differ, with no
    /// visible cause. See `DEBTS.md` D-4.
    ///
    /// Guarded by a lock rather than left as `nonisolated(unsafe)`: the appearance thread is a
    /// real concurrent reader.
    private static let storageLock = NSLock()
    nonisolated(unsafe) private static var _storage: any ConfigurationStorage = UserDefaults.standard

    private static var storage: any ConfigurationStorage {
        storageLock.withLock { _storage }
    }

    /// Reads the active theme. Safe to call from any thread.
    static var current: Theme {
        let raw = storage.string(forKey: UserDefaultsKeys.activeTheme) ?? defaultTheme.rawValue
        return Theme(rawValue: raw) ?? defaultTheme
    }

    #if DEBUG
    /// Points `current` at a per-process store so a test can flip the theme without the write
    /// reaching another worker. Pair with `_testResetStorage()` in `tearDown`.
    static func _testUseIsolatedStorage(_ store: any ConfigurationStorage) {
        storageLock.withLock { _storage = store }
    }

    static func _testResetStorage() {
        storageLock.withLock { _storage = UserDefaults.standard }
    }
    #endif

    /// One-shot migration of legacy `appAppearance` UserDefaults value
    /// ("system" / "light" / "dark") into the unified `activeTheme` key.
    /// Called from `NanoTeamsApp.init` so the user's prior pick survives the
    /// AppAppearance → Theme consolidation. Idempotent: no-op once
    /// `activeTheme` is set.
    ///
    /// Takes `any ConfigurationStorage` rather than `UserDefaults` for the reason the
    /// `_storage` slot above exists: the test target runs parallel host processes sharing
    /// one defaults domain, so a test that wrote through `UserDefaults.standard` here
    /// would be visible to every other worker (DEBTS.md D-4). The production call site
    /// passes nothing and still gets `UserDefaults.standard`.
    ///
    /// Shipped 2026-06-21; carried no date until 2026-09-05, which is why the scan that
    /// guards dated obligations could not see it (DEBTS.md D-32).
    /// TODO(2026-Q4): remove once all live installs have migrated.
    @discardableResult
    static func migrateLegacyAppearanceIfNeeded(
        defaults: any ConfigurationStorage = UserDefaults.standard
    ) -> Bool {
        guard defaults.string(forKey: UserDefaultsKeys.activeTheme) == nil else { return false }
        guard let legacy = defaults.string(forKey: UserDefaultsKeys.appAppearance) else { return false }
        let mapped: Theme?
        switch legacy {
        case "system": mapped = .system
        case "light": mapped = .light
        case "dark": mapped = .terminal
        default: mapped = nil
        }
        guard let mapped else { return false }
        defaults.set(mapped.rawValue, forKey: UserDefaultsKeys.activeTheme)
        return true
    }

    /// Returns the palette to use for the given effective color scheme.
    /// - Dark scheme: returns this theme's full dark palette (System falls
    ///   through to Terminal as the canonical dark default).
    /// - Light scheme:
    ///   1. If the theme is itself a light theme (Parchment / Mist / Sand /
    ///      Dawn / Cream / Daylight / Blush / Light), return its dedicated
    ///      palette with its own surfaces + status colours.
    ///   2. Otherwise (a dark theme rendered in light scheme), start from the
    ///      shared `lightPaper` palette and overlay this theme's accent so the
    ///      user's pick remains visible through interactive elements.
    func palette(isDark: Bool) -> ThemePalette {
        if isDark {
            return Self.darkPaletteMap[self] ?? Self.terminalDark
        }
        if let explicit = Self.lightPaletteMap[self] {
            return explicit
        }
        return Self.lightPaper.withAccent(Self.lightAccentMap[self] ?? Self.terminalLightAccent)
    }
}

// MARK: - LightAccent

/// Override bundle for the accent-family tokens used by `palette(isDark: false)`.
/// Paper surfaces + text are shared across every theme (white-on-white would
/// fail contrast — only Terminal has a dedicated paper spec in the CSS), but
/// the accent + its tints + the on-accent foreground swap per theme so the
/// user's pick remains visible in Light Mode.
nonisolated struct LightAccent: Sendable {
    /// Saturated accent colour for buttons, focus rings, selected chips.
    /// Contrast-corrected (~darkened ~30%) so it reads on `#E9EAEC` paper.
    let accent: UInt64
    /// Subtle wash for hover / selection backgrounds.
    let accentTint: UInt64
    /// Stronger wash for selected template cards / team selector icons.
    let accentTintStrong: UInt64
    /// Outline / focus ring color.
    let accentBorder: UInt64
    /// Text or icon laid OVER an accent-fill (light-on-accent in Light Mode).
    let textOnAccent: UInt64
}

// MARK: - ThemePalette

/// One concrete palette: every hex value Colors.swift needs to render the UI.
/// Modelled directly on the `--nt-*` custom properties in
/// `DesignSystem/tokens/colors.css`.
nonisolated struct ThemePalette: Sendable {
    // Status core
    let success: UInt64
    let warning: UInt64
    let error: UInt64
    let info: UInt64
    let neutral: UInt64

    // Tool-call status (theme-calibrated green / red / gray)
    let toolSuccess: UInt64
    let toolError: UInt64
    let toolPending: UInt64

    // Extended status palette
    let purple: UInt64
    let artifact: UInt64
    let teal: UInt64
    let yellow: UInt64
    let indigo: UInt64
    let pink: UInt64
    let cyan: UInt64
    let mint: UInt64
    let brown: UInt64
    let emerald: UInt64
    let gold: UInt64
    let dim: UInt64

    // Surfaces
    let surfaceBackground: UInt64
    let surfacePrimary: UInt64
    let surfaceCard: UInt64
    let surfaceElevated: UInt64
    let surfaceElevatedSubtle: UInt64
    let surfaceHover: UInt64
    let surfaceOverlay: UInt64
    let surfaceOverlayStrong: UInt64

    // Borders
    let borderSubtle: UInt64
    let borderStrong: UInt64

    // Accent / signal
    let accent: UInt64

    // Tints
    let successTint: UInt64
    let warningTint: UInt64
    let errorTint: UInt64
    let infoTint: UInt64
    let purpleTint: UInt64
    let artifactTint: UInt64
    let cyanTint: UInt64
    let yellowTint: UInt64
    let neutralTint: UInt64
    let dimTint: UInt64
    let emeraldTint: UInt64

    // Status borders
    let errorBorder: UInt64
    let neutralBorder: UInt64

    // Accent tints
    let accentTint: UInt64
    let accentTintStrong: UInt64
    let accentBorder: UInt64

    // Text
    let textPrimary: UInt64
    let textSecondary: UInt64
    let textTertiary: UInt64
    let textQuaternary: UInt64
    let textOnAccent: UInt64

    /// Returns a copy of this palette with the accent family replaced.
    /// Used by `Theme.palette(isDark: false)` to layer a theme-specific accent
    /// on top of the shared paper surfaces.
    func withAccent(_ override: LightAccent) -> ThemePalette {
        ThemePalette(
            success: success, warning: warning, error: error, info: info, neutral: neutral,
            toolSuccess: toolSuccess, toolError: toolError, toolPending: toolPending,
            purple: purple, artifact: artifact, teal: teal, yellow: yellow, indigo: indigo,
            pink: pink, cyan: cyan, mint: mint, brown: brown, emerald: emerald, gold: gold,
            dim: dim,
            surfaceBackground: surfaceBackground, surfacePrimary: surfacePrimary,
            surfaceCard: surfaceCard, surfaceElevated: surfaceElevated,
            surfaceElevatedSubtle: surfaceElevatedSubtle, surfaceHover: surfaceHover,
            surfaceOverlay: surfaceOverlay, surfaceOverlayStrong: surfaceOverlayStrong,
            borderSubtle: borderSubtle, borderStrong: borderStrong,
            accent: override.accent,
            successTint: successTint, warningTint: warningTint, errorTint: errorTint,
            infoTint: infoTint, purpleTint: purpleTint, artifactTint: artifactTint,
            cyanTint: cyanTint, yellowTint: yellowTint, neutralTint: neutralTint,
            dimTint: dimTint, emeraldTint: emeraldTint,
            errorBorder: errorBorder, neutralBorder: neutralBorder,
            accentTint: override.accentTint,
            accentTintStrong: override.accentTintStrong,
            accentBorder: override.accentBorder,
            textPrimary: textPrimary, textSecondary: textSecondary,
            textTertiary: textTertiary, textQuaternary: textQuaternary,
            textOnAccent: override.textOnAccent
        )
    }
}

// MARK: - Palette data
// Values transcribed from `DesignSystem/tokens/colors.css`. Each theme block in
// the CSS maps 1:1 to one entry below. The original `Colors.swift` literals
// (which seeded this file) live in `terminalDark` + `lightPaper`.

// `nonisolated` because the app target's default actor isolation is `@MainActor`;
// without this, every `static let` palette below becomes main-actor-isolated and
// the `nsThemed` provider closure (called from AppKit's appearance thread) can't
// read them.
nonisolated extension Theme {

    // MARK: Light paper (shared)

    /// Warm paper light — shared by every theme when the effective scheme is light.
    static let lightPaper = ThemePalette(
        success: 0x505357,
        warning: 0x7A5C00,
        error: 0x9F4838,
        info: 0x5B568A,
        neutral: 0x5F6266,
        toolSuccess: 0x236B3A,
        toolError: 0xB3322E,
        toolPending: 0x5F6266,
        purple: 0x5F6266,
        artifact: 0x505357,
        teal: 0x5F6266,
        yellow: 0x7A5C00,
        indigo: 0x505357,
        pink: 0x5F6266,
        cyan: 0x5F6266,
        mint: 0x505357,
        brown: 0x5F6266,
        emerald: 0x2A2C2E,
        gold: 0x7A5C00,
        dim: 0xA8ABAF,
        surfaceBackground: 0xDEDFE1,
        surfacePrimary: 0xE9EAEC,
        surfaceCard: 0xF4F5F6,
        surfaceElevated: 0xFFFFFF,
        surfaceElevatedSubtle: 0xECEDEF,
        surfaceHover: 0xE2E3E6,
        surfaceOverlay: 0xECEDEF,
        surfaceOverlayStrong: 0xF4F5F6,
        borderSubtle: 0xD5D7DA,
        borderStrong: 0xB5B7BA,
        accent: 0x5B568A,
        successTint: 0xE4E5E8,
        warningTint: 0xEFE7D4,
        errorTint: 0xF2DED8,
        infoTint: 0xE7E6F0,
        purpleTint: 0xE4E5E8,
        artifactTint: 0xECEDEF,
        cyanTint: 0xE4E5E8,
        yellowTint: 0xEFE7D4,
        neutralTint: 0xE8E9EB,
        dimTint: 0xEAEBED,
        emeraldTint: 0xDEDFE2,
        errorBorder: 0xE7C9C1,
        neutralBorder: 0xBBBEC2,
        accentTint: 0xE7E6F0,
        accentTintStrong: 0xDED9F0,
        accentBorder: 0xC7C4DE,
        textPrimary: 0x2A2C2E,
        textSecondary: 0x505357,
        textTertiary: 0x5F6266,
        textQuaternary: 0xA8ABAF,
        textOnAccent: 0xF4F5F6
    )

    // MARK: Parchment

    static let parchmentLight = ThemePalette(
        success: 0x586700,
        warning: 0x7D5B00,
        error: 0xBA2425,
        info: 0x196498,
        neutral: 0x0C6C64,
        toolSuccess: 0x3D6A1A,
        toolError: 0xBA2425,
        toolPending: 0x59625D,
        purple: 0x5359A9,
        artifact: 0x586700,
        teal: 0x0C6C64,
        yellow: 0x7D5B00,
        indigo: 0x0C6C64,
        pink: 0x5359A9,
        cyan: 0x0C6C64,
        mint: 0x586700,
        brown: 0x5359A9,
        emerald: 0x586700,
        gold: 0x7D5B00,
        dim: 0x9AA8A6,
        surfaceBackground: 0xE4DCC4,
        surfacePrimary: 0xEEE8D5,
        surfaceCard: 0xF7F1DE,
        surfaceElevated: 0xFDF6E3,
        surfaceElevatedSubtle: 0xEFE9D6,
        surfaceHover: 0xE8E1CB,
        surfaceOverlay: 0xEFE9D6,
        surfaceOverlayStrong: 0xF7F1DE,
        borderSubtle: 0xDDD5BD,
        borderStrong: 0xC7BE9F,
        accent: 0x196498,
        successTint: 0xE8ECC8,
        warningTint: 0xEEE6C2,
        errorTint: 0xF4DAD3,
        infoTint: 0xDCEAF3,
        purpleTint: 0xE0E1F0,
        artifactTint: 0xE8ECC8,
        cyanTint: 0xD4EAE5,
        yellowTint: 0xEEE6C2,
        neutralTint: 0xE4E2D4,
        dimTint: 0xE4E2D4,
        emeraldTint: 0xE2E8BC,
        errorBorder: 0xE6BFB4,
        neutralBorder: 0xC7BE9F,
        accentTint: 0xDCEAF3,
        accentTintStrong: 0xC8DDEB,
        accentBorder: 0xB6D2E6,
        textPrimary: 0x3A4C52,
        textSecondary: 0x485B62,
        textTertiary: 0x526464,
        textQuaternary: 0x9AA8A6,
        textOnAccent: 0xFDF6E3
    )

    // MARK: Mist

    static let mistLight = ThemePalette(
        success: 0x4A662B,
        warning: 0x80550C,
        error: 0xA33844,
        info: 0x3C6089,
        neutral: 0x18676E,
        toolSuccess: 0x3B682C,
        toolError: 0xA83340,
        toolPending: 0x565E6B,
        purple: 0x7D4E75,
        artifact: 0x4A662B,
        teal: 0x18676E,
        yellow: 0x80550C,
        indigo: 0x18676E,
        pink: 0x7D4E75,
        cyan: 0x18676E,
        mint: 0x4A662B,
        brown: 0x7D4E75,
        emerald: 0x4A662B,
        gold: 0x80550C,
        dim: 0x99A2B2,
        surfaceBackground: 0xD2D8E4,
        surfacePrimary: 0xE5E9F0,
        surfaceCard: 0xF1F3F8,
        surfaceElevated: 0xFAFBFD,
        surfaceElevatedSubtle: 0xE9EDF3,
        surfaceHover: 0xDCE2EC,
        surfaceOverlay: 0xE9EDF3,
        surfaceOverlayStrong: 0xF1F3F8,
        borderSubtle: 0xD2D8E4,
        borderStrong: 0xB7C0D0,
        accent: 0x3C6089,
        successTint: 0xE2EAD3,
        warningTint: 0xF0E4CC,
        errorTint: 0xF2DDE0,
        infoTint: 0xDCE4F0,
        purpleTint: 0xEEDFEB,
        artifactTint: 0xE2EAD3,
        cyanTint: 0xD6EAEC,
        yellowTint: 0xF0E4CC,
        neutralTint: 0xE4E7EE,
        dimTint: 0xE4E7EE,
        emeraldTint: 0xDCE8C9,
        errorBorder: 0xE5C1C7,
        neutralBorder: 0xB7C0D0,
        accentTint: 0xDCE4F0,
        accentTintStrong: 0xC8D4E5,
        accentBorder: 0xBAC8DE,
        textPrimary: 0x2E3440,
        textSecondary: 0x434C5E,
        textTertiary: 0x545E6F,
        textQuaternary: 0x99A2B2,
        textOnAccent: 0xFAFBFD
    )

    // MARK: Sand

    static let sandLight = ThemePalette(
        success: 0x6A6700,
        warning: 0x765C00,
        error: 0x9D0006,
        info: 0xA84208,
        neutral: 0x376F4D,
        toolSuccess: 0x2F6B35,
        toolError: 0x9D0006,
        toolPending: 0x69625C,
        purple: 0x8F3F71,
        artifact: 0x6A6700,
        teal: 0x376F4D,
        yellow: 0x765C00,
        indigo: 0x376F4D,
        pink: 0x8F3F71,
        cyan: 0x376F4D,
        mint: 0x6A6700,
        brown: 0x8F3F71,
        emerald: 0x6A6700,
        gold: 0x765C00,
        dim: 0xA89984,
        surfaceBackground: 0xECE2C0,
        surfacePrimary: 0xF4E8C8,
        surfaceCard: 0xFAF1D7,
        surfaceElevated: 0xFBF1D5,
        surfaceElevatedSubtle: 0xF3E9CC,
        surfaceHover: 0xEFE3C0,
        surfaceOverlay: 0xF3E9CC,
        surfaceOverlayStrong: 0xFAF1D7,
        borderSubtle: 0xE2D4AC,
        borderStrong: 0xCFBE8F,
        accent: 0xA84208,
        successTint: 0xEBE9BE,
        warningTint: 0xF3E9C0,
        errorTint: 0xF2D4CE,
        infoTint: 0xF1E0C0,
        purpleTint: 0xF0DAE6,
        artifactTint: 0xEBE9BE,
        cyanTint: 0xDCEAD2,
        yellowTint: 0xF3E9C0,
        neutralTint: 0xECE3CE,
        dimTint: 0xECE3CE,
        emeraldTint: 0xE6E6B2,
        errorBorder: 0xE5B5AC,
        neutralBorder: 0xCFBE8F,
        accentTint: 0xF1E0C0,
        accentTintStrong: 0xE5CDA0,
        accentBorder: 0xDEC79A,
        textPrimary: 0x3C3836,
        textSecondary: 0x5A524C,
        textTertiary: 0x6E6258,
        textQuaternary: 0xA89984,
        textOnAccent: 0xFBF1D5
    )

    // MARK: Dawn

    static let dawnLight = ThemePalette(
        success: 0x326D77,
        warning: 0x8C5D0B,
        error: 0x9B4C63,
        info: 0x6F58A7,
        neutral: 0x326D77,
        toolSuccess: 0x2D6D42,
        toolError: 0xB03044,
        toolPending: 0x676573,
        purple: 0x9E4670,
        artifact: 0x326D77,
        teal: 0x326D77,
        yellow: 0x8C5D0B,
        indigo: 0x286983,
        pink: 0x9E4670,
        cyan: 0x286983,
        mint: 0x326D77,
        brown: 0x9E4670,
        emerald: 0x326D77,
        gold: 0x8C5D0B,
        dim: 0xB3AEC6,
        surfaceBackground: 0xEFE4DF,
        surfacePrimary: 0xFAF4ED,
        surfaceCard: 0xFFFAF3,
        surfaceElevated: 0xFFFCF7,
        surfaceElevatedSubtle: 0xFBF0E8,
        surfaceHover: 0xF4E9E0,
        surfaceOverlay: 0xFBF0E8,
        surfaceOverlayStrong: 0xFFFAF3,
        borderSubtle: 0xE9DDD3,
        borderStrong: 0xD7C7BA,
        accent: 0x6F58A7,
        successTint: 0xD6EAEC,
        warningTint: 0xF2E6CC,
        errorTint: 0xF4DEE4,
        infoTint: 0xE9E2F2,
        purpleTint: 0xF4DCE6,
        artifactTint: 0xD6EAEC,
        cyanTint: 0xD4E6EC,
        yellowTint: 0xF2E6CC,
        neutralTint: 0xECE7F0,
        dimTint: 0xECE7F0,
        emeraldTint: 0xD0E8EA,
        errorBorder: 0xE6BFC9,
        neutralBorder: 0xD7C7BA,
        accentTint: 0xE9E2F2,
        accentTintStrong: 0xE1D8ED,
        accentBorder: 0xD3C8E6,
        textPrimary: 0x575279,
        textSecondary: 0x615D79,
        textTertiary: 0x66637E,
        textQuaternary: 0xB3AEC6,
        textOnAccent: 0xFFFCF7
    )

    // MARK: Cream

    static let creamLight = ThemePalette(
        success: 0x1E7216,
        warning: 0x8E5609,
        error: 0xC50032,
        info: 0x7F31E6,
        neutral: 0x0C58E0,
        toolSuccess: 0x1E7216,
        toolError: 0xC50032,
        toolPending: 0x5F626E,
        purple: 0xA6348B,
        artifact: 0x1E7216,
        teal: 0x0C6D72,
        yellow: 0x8E5609,
        indigo: 0x0C6D72,
        pink: 0xA6348B,
        cyan: 0x0C6D72,
        mint: 0x1E7216,
        brown: 0xA6348B,
        emerald: 0x1E7216,
        gold: 0x8E5609,
        dim: 0x9CA0B0,
        surfaceBackground: 0xDCE0E8,
        surfacePrimary: 0xEFF1F5,
        surfaceCard: 0xF7F8FB,
        surfaceElevated: 0xFFFFFF,
        surfaceElevatedSubtle: 0xEBEDF2,
        surfaceHover: 0xE4E7EE,
        surfaceOverlay: 0xEBEDF2,
        surfaceOverlayStrong: 0xF7F8FB,
        borderSubtle: 0xDDE0E8,
        borderStrong: 0xC4C8D4,
        accent: 0x7F31E6,
        successTint: 0xDAEED2,
        warningTint: 0xF6E7C8,
        errorTint: 0xF6D6DC,
        infoTint: 0xEBE0FB,
        purpleTint: 0xF6DCF0,
        artifactTint: 0xDAEED2,
        cyanTint: 0xD2EBEC,
        yellowTint: 0xF6E7C8,
        neutralTint: 0xE6E8EE,
        dimTint: 0xE6E8EE,
        emeraldTint: 0xD2EBC8,
        errorBorder: 0xE5B5BF,
        neutralBorder: 0xC4C8D4,
        accentTint: 0xEBE0FB,
        accentTintStrong: 0xDECBF7,
        accentBorder: 0xD8C6F5,
        textPrimary: 0x4C4F69,
        textSecondary: 0x565970,
        textTertiary: 0x5E6176,
        textQuaternary: 0x9CA0B0,
        textOnAccent: 0xFFFFFF
    )

    // MARK: Daylight

    static let daylightLight = ThemePalette(
        success: 0x187324,
        warning: 0x8C5D00,
        error: 0xBA312B,
        info: 0x1860D5,
        neutral: 0x066C9B,
        toolSuccess: 0x187324,
        toolError: 0xBA312B,
        toolPending: 0x626570,
        purple: 0xA626A4,
        artifact: 0x187324,
        teal: 0x066C9B,
        yellow: 0x8C5D00,
        indigo: 0x066C9B,
        pink: 0xA626A4,
        cyan: 0x066C9B,
        mint: 0x187324,
        brown: 0xA626A4,
        emerald: 0x187324,
        gold: 0x8C5D00,
        dim: 0xA0A1A7,
        surfaceBackground: 0xE4E6E9,
        surfacePrimary: 0xFAFAFA,
        surfaceCard: 0xFFFFFF,
        surfaceElevated: 0xFFFFFF,
        surfaceElevatedSubtle: 0xF2F3F5,
        surfaceHover: 0xECEDEF,
        surfaceOverlay: 0xF2F3F5,
        surfaceOverlayStrong: 0xFFFFFF,
        borderSubtle: 0xDCDEE2,
        borderStrong: 0xC2C5CB,
        accent: 0x1860D5,
        successTint: 0xDCEDD9,
        warningTint: 0xF2E6C8,
        errorTint: 0xF8DCD8,
        infoTint: 0xDCE6FC,
        purpleTint: 0xF0D8EF,
        artifactTint: 0xDCEDD9,
        cyanTint: 0xD2E8F2,
        yellowTint: 0xF2E6C8,
        neutralTint: 0xE8E9EB,
        dimTint: 0xE8E9EB,
        emeraldTint: 0xD4EAD0,
        errorBorder: 0xE7BFBA,
        neutralBorder: 0xC2C5CB,
        accentTint: 0xDCE6FC,
        accentTintStrong: 0xC8D5F7,
        accentBorder: 0xBFD2F8,
        textPrimary: 0x383A42,
        textSecondary: 0x50535B,
        textTertiary: 0x626570,
        textQuaternary: 0xA0A1A7,
        textOnAccent: 0xFFFFFF
    )

    // MARK: Blush

    static let blushLight = ThemePalette(
        success: 0x256D30,
        warning: 0x8A5605,
        error: 0xB8273B,
        info: 0xB32969,
        neutral: 0x1A6794,
        toolSuccess: 0x256D30,
        toolError: 0xB8273B,
        toolPending: 0x6A5D64,
        purple: 0x8942A1,
        artifact: 0x256D30,
        teal: 0x1A6794,
        yellow: 0x8A5605,
        indigo: 0x1A6794,
        pink: 0x8942A1,
        cyan: 0x1A6794,
        mint: 0x256D30,
        brown: 0x8942A1,
        emerald: 0x256D30,
        gold: 0x8A5605,
        dim: 0xC2A0B2,
        surfaceBackground: 0xF2D9E4,
        surfacePrimary: 0xFDEEF4,
        surfaceCard: 0xFFF6FA,
        surfaceElevated: 0xFFFFFF,
        surfaceElevatedSubtle: 0xFCEAF1,
        surfaceHover: 0xF8E2EC,
        surfaceOverlay: 0xFCEAF1,
        surfaceOverlayStrong: 0xFFF6FA,
        borderSubtle: 0xF0D6E1,
        borderStrong: 0xE0B8CB,
        accent: 0xB32969,
        successTint: 0xDBEDD9,
        warningTint: 0xF2E6C8,
        errorTint: 0xF8DCDF,
        infoTint: 0xFBDDEC,
        purpleTint: 0xEEDDF2,
        artifactTint: 0xDBEDD9,
        cyanTint: 0xD6EAF4,
        yellowTint: 0xF2E6C8,
        neutralTint: 0xF2E4EA,
        dimTint: 0xF2E4EA,
        emeraldTint: 0xD2EAD0,
        errorBorder: 0xEABEC1,
        neutralBorder: 0xE0B8CB,
        accentTint: 0xFBDDEC,
        accentTintStrong: 0xF6C2DC,
        accentBorder: 0xF2C2DC,
        textPrimary: 0x5A3247,
        textSecondary: 0x784A60,
        textTertiary: 0x7E5469,
        textQuaternary: 0xC2A0B2,
        textOnAccent: 0xFFFFFF
    )

    // MARK: Blueprint

    /// Blue ink on drafting paper — the light half of the pair with Cobalt.
    /// Same 16-colour text-mode lineage, inverted: the blue moves from the ground
    /// to the ink, and the paper keeps as much of it as sRGB allows (C* 24 at the
    /// ground, thinning to 6 only because a light blue cannot hold chroma — at
    /// L* 96 the gamut ceiling IS about 6). Since the fill cannot carry the
    /// identity, two other things do: `borderStrong` at ΔE 44 from the card,
    /// the line-work a drawing in this idiom is actually made of; and a rail
    /// deep enough to read as a separate plane — `surfaceBackground` at L* 78,
    /// ten points below the next-deepest light theme, ΔE 12.5 from the content
    /// against the 6.6 it shipped with.
    ///
    /// `textSecondary` is a measurement, not a taste: at its first value it gave
    /// 4.15:1 on this paper, the worst of the nine light palettes (the median is
    /// 6.3). It is now 6.90:1 on primary (5.16:1 on background).
    ///
    /// The accent is the ink itself rather than a warm signal. An ochre accent
    /// shipped here first and read as mud on a blue ground; the token that had
    /// forced it — `textSecondary` sitting 7.4 ΔE from a blue accent — was the
    /// one to move, and it is now a cool slate with no business being saturated.
    static let blueprintLight = ThemePalette(
        success: 0x155B2C,
        warning: 0x674A0A,
        error: 0x96241B,
        info: 0x0C4C90,
        neutral: 0x3F4E74,
        toolSuccess: 0x155B2C,
        toolError: 0x96241B,
        toolPending: 0x4A5363,
        purple: 0x5C3E93,
        artifact: 0x155B2C,
        teal: 0x0C585C,
        yellow: 0x674A0A,
        indigo: 0x2B3F9E,
        pink: 0x82315F,
        cyan: 0x0C585C,
        mint: 0x155B2C,
        brown: 0x6D4624,
        emerald: 0x1B5937,
        gold: 0x674A0A,
        dim: 0x8E9AC6,
        surfaceBackground: 0xA3C4ED,
        surfacePrimary: 0xCAE0FE,
        surfaceCard: 0xD9EBFF,
        surfaceElevated: 0xE9F5FF,
        surfaceElevatedSubtle: 0xD2E6FF,
        surfaceHover: 0xBDD7F8,
        surfaceOverlay: 0xD2E6FF,
        surfaceOverlayStrong: 0xD9EBFF,
        borderSubtle: 0x93B3DE,
        borderStrong: 0x5E85BE,
        accent: 0x2A4999,
        successTint: 0xC1D9E4,
        warningTint: 0xCED8DE,
        errorTint: 0xD3D2E1,
        infoTint: 0xBFD7F3,
        purpleTint: 0xC9D4F1,
        artifactTint: 0xC1D9E4,
        cyanTint: 0xBED9EB,
        yellowTint: 0xCED8DE,
        neutralTint: 0xC6D7EE,
        dimTint: 0xCEE0F7,
        emeraldTint: 0xBFD7E3,
        errorBorder: 0xC8A4AB,
        neutralBorder: 0xA1B2CD,
        accentTint: 0xC2D6F2,
        accentTintStrong: 0xB2C7E9,
        accentBorder: 0x93AAD6,
        textPrimary: 0x163578,
        textSecondary: 0x33476D,
        textTertiary: 0x404F6F,
        textQuaternary: 0x9BA9C3,
        textOnAccent: 0xF1F7FF
    )

    // MARK: Terminal (default dark)

    static let terminalDark = ThemePalette(
        success: 0xA8AAAE,
        warning: 0xD8AA58,
        error: 0xDF8372,
        info: 0xA8A9B1,
        neutral: 0x9A9CA0,
        toolSuccess: 0x78C892,
        toolError: 0xEA7C72,
        toolPending: 0x9A9CA3,
        purple: 0x9A9CA3,
        artifact: 0xA8AAAE,
        teal: 0x9A9CA0,
        yellow: 0xD8AA58,
        indigo: 0xBFC0C4,
        pink: 0x9A9CA0,
        cyan: 0x9A9CA0,
        mint: 0xA8AAAE,
        brown: 0x9A9CA3,
        emerald: 0xDEDEE3,
        gold: 0xD8AA58,
        dim: 0x4E4F57,
        surfaceBackground: 0x141319,
        surfacePrimary: 0x1A191F,
        surfaceCard: 0x201F27,
        surfaceElevated: 0x2E2D38,
        surfaceElevatedSubtle: 0x27262F,
        surfaceHover: 0x34323F,
        surfaceOverlay: 0x100F15,
        surfaceOverlayStrong: 0x0A090E,
        borderSubtle: 0x2A2934,
        borderStrong: 0x3C3A49,
        accent: 0xA29DCE,
        successTint: 0x26282D,
        warningTint: 0x2D2619,
        errorTint: 0x2D1B17,
        infoTint: 0x25262C,
        purpleTint: 0x232229,
        artifactTint: 0x26282D,
        cyanTint: 0x25262C,
        yellowTint: 0x2D2619,
        neutralTint: 0x25262C,
        dimTint: 0x1E1D24,
        emeraldTint: 0x2A2933,
        errorBorder: 0x4D2B22,
        neutralBorder: 0x3C3A49,
        accentTint: 0x211E31,
        accentTintStrong: 0x2A2640,
        accentBorder: 0x3E3A59,
        textPrimary: 0xDEDEE3,
        textSecondary: 0xA8A9B1,
        textTertiary: 0x9A9CA3,
        textQuaternary: 0x4E4F57,
        textOnAccent: 0x1A191F
    )

    // MARK: OLED

    static let oledDark = ThemePalette(
        success: 0xA6A8AB,
        warning: 0xD6A95C,
        error: 0xC96F5F,
        info: 0x9A9C9F,
        neutral: 0x8E9092,
        toolSuccess: 0x6CC989,
        toolError: 0xEA756B,
        toolPending: 0x8E9092,
        purple: 0x7C7E82,
        artifact: 0xA6A8AB,
        teal: 0x8E9092,
        yellow: 0xD6A95C,
        indigo: 0xBDBFC1,
        pink: 0x8E9092,
        cyan: 0x8E9092,
        mint: 0xA6A8AB,
        brown: 0x7C7E82,
        emerald: 0xECEDEE,
        gold: 0xD6A95C,
        dim: 0x46484C,
        surfaceBackground: 0x000000,
        surfacePrimary: 0x000000,
        surfaceCard: 0x000000,
        surfaceElevated: 0x000000,
        surfaceElevatedSubtle: 0x000000,
        surfaceHover: 0x0C0C0F,
        surfaceOverlay: 0x000000,
        surfaceOverlayStrong: 0x000000,
        borderSubtle: 0x1E1E23,
        borderStrong: 0x33333A,
        accent: 0xA6A2CF,
        successTint: 0x141416,
        warningTint: 0x1B170F,
        errorTint: 0x1E120E,
        infoTint: 0x131315,
        purpleTint: 0x121214,
        artifactTint: 0x141416,
        cyanTint: 0x131315,
        yellowTint: 0x1B170F,
        neutralTint: 0x131315,
        dimTint: 0x0C0C0E,
        emeraldTint: 0x161618,
        errorBorder: 0x322521,
        neutralBorder: 0x33333A,
        accentTint: 0x14121C,
        accentTintStrong: 0x1B1828,
        accentBorder: 0x322F47,
        textPrimary: 0xECEDEE,
        textSecondary: 0x9A9C9F,
        textTertiary: 0x7C7E82,
        textQuaternary: 0x3A3C40,
        textOnAccent: 0x000000
    )

    // MARK: Arctic

    static let arcticDark = ThemePalette(
        success: 0xB8D4A0,
        warning: 0xEBCB8B,
        error: 0xFFBABD,
        info: 0x9DD4E4,
        neutral: 0xADCFF2,
        toolSuccess: 0xA6DA95,
        toolError: 0xFFB9BC,
        toolPending: 0xC5CCD8,
        purple: 0xE8BFE0,
        artifact: 0xB8D4A0,
        teal: 0x9DD4E4,
        yellow: 0xEBCB8B,
        indigo: 0xE8BFE0,
        pink: 0xE8BFE0,
        cyan: 0x9DD4E4,
        mint: 0xB8D4A0,
        brown: 0xE8BFE0,
        emerald: 0xECEFF4,
        gold: 0xEBCB8B,
        dim: 0x4C566A,
        surfaceBackground: 0x2B303B,
        surfacePrimary: 0x2E3440,
        surfaceCard: 0x353C49,
        surfaceElevated: 0x434C5E,
        surfaceElevatedSubtle: 0x3B4252,
        surfaceHover: 0x4C566A,
        surfaceOverlay: 0x252A33,
        surfaceOverlayStrong: 0x1E2229,
        borderSubtle: 0x3B4252,
        borderStrong: 0x4C566A,
        accent: 0x9DD4E4,
        successTint: 0x2E3A2C,
        warningTint: 0x3A3528,
        errorTint: 0x3A2226,
        infoTint: 0x2A3A42,
        purpleTint: 0x342B34,
        artifactTint: 0x2E3A2C,
        cyanTint: 0x2C3744,
        yellowTint: 0x3A3528,
        neutralTint: 0x2A303B,
        dimTint: 0x242931,
        emeraldTint: 0x33402F,
        errorBorder: 0x553334,
        neutralBorder: 0x4C566A,
        accentTint: 0x2A3A42,
        accentTintStrong: 0x2F4754,
        accentBorder: 0x3E5560,
        textPrimary: 0xECEFF4,
        textSecondary: 0xD8DEE9,
        textTertiary: 0xC2CCDD,
        textQuaternary: 0x66707F,
        textOnAccent: 0x2E3440
    )

    // MARK: Indigo

    static let indigoDark = ThemePalette(
        success: 0x9ECE6A,
        warning: 0xFF9E64,
        error: 0xFE7C94,
        info: 0x80A6FA,
        neutral: 0x7DCFFF,
        toolSuccess: 0x9ECE6A,
        toolError: 0xFE7C94,
        toolPending: 0xA2A6B8,
        purple: 0xBB9AF7,
        artifact: 0x9ECE6A,
        teal: 0x7DCFFF,
        yellow: 0xFF9E64,
        indigo: 0x7DCFFF,
        pink: 0xBB9AF7,
        cyan: 0x7DCFFF,
        mint: 0x9ECE6A,
        brown: 0xBB9AF7,
        emerald: 0xC0CAF5,
        gold: 0xFF9E64,
        dim: 0x414868,
        surfaceBackground: 0x16161E,
        surfacePrimary: 0x1A1B26,
        surfaceCard: 0x1F2335,
        surfaceElevated: 0x292E42,
        surfaceElevatedSubtle: 0x24283B,
        surfaceHover: 0x343A52,
        surfaceOverlay: 0x131420,
        surfaceOverlayStrong: 0x0E0E17,
        borderSubtle: 0x232741,
        borderStrong: 0x3B4261,
        accent: 0x80A6FA,
        successTint: 0x243321,
        warningTint: 0x382617,
        errorTint: 0x3A1D27,
        infoTint: 0x1B2540,
        purpleTint: 0x2C2440,
        artifactTint: 0x283A24,
        cyanTint: 0x14303E,
        yellowTint: 0x382617,
        neutralTint: 0x1C2031,
        dimTint: 0x16182A,
        emeraldTint: 0x283A24,
        errorBorder: 0x5A2D3B,
        neutralBorder: 0x3B4261,
        accentTint: 0x1B2540,
        accentTintStrong: 0x21305A,
        accentBorder: 0x2E3E63,
        textPrimary: 0xC0CAF5,
        textSecondary: 0xA3AED7,
        textTertiary: 0x9BA3D0,
        textQuaternary: 0x3B4261,
        textOnAccent: 0x16161E
    )

    // MARK: Umber

    static let umberDark = ThemePalette(
        success: 0xCDCE3F,
        warning: 0xFCE050,
        error: 0xFFB8A8,
        info: 0xFFB980,
        neutral: 0xAAD0C1,
        toolSuccess: 0xA2D870,
        toolError: 0xFFB6A8,
        toolPending: 0xCEC8BF,
        purple: 0xFFB3C7,
        artifact: 0xCDCE3F,
        teal: 0xAAD0C1,
        yellow: 0xFCE050,
        indigo: 0xFFB3C7,
        pink: 0xFFB3C7,
        cyan: 0xAAD0C1,
        mint: 0xCDCE3F,
        brown: 0xFFB3C7,
        emerald: 0xEFE1BC,
        gold: 0xFCE050,
        dim: 0x665C54,
        surfaceBackground: 0x1D2021,
        surfacePrimary: 0x282828,
        surfaceCard: 0x32302F,
        surfaceElevated: 0x504945,
        surfaceElevatedSubtle: 0x3C3836,
        surfaceHover: 0x5A524C,
        surfaceOverlay: 0x1F1F1F,
        surfaceOverlayStrong: 0x161717,
        borderSubtle: 0x3C3836,
        borderStrong: 0x504945,
        accent: 0xFFB980,
        successTint: 0x30310F,
        warningTint: 0x393012,
        errorTint: 0x3C1A14,
        infoTint: 0x3A2811,
        purpleTint: 0x352630,
        artifactTint: 0x30310F,
        cyanTint: 0x243029,
        yellowTint: 0x393012,
        neutralTint: 0x2A2724,
        dimTint: 0x23211E,
        emeraldTint: 0x353611,
        errorBorder: 0x582822,
        neutralBorder: 0x504945,
        accentTint: 0x3A2811,
        accentTintStrong: 0x4A3618,
        accentBorder: 0x5E3D17,
        textPrimary: 0xEFE1BC,
        textSecondary: 0xE0CFAA,
        textTertiary: 0xD2C7B7,
        textQuaternary: 0x7C6F64,
        textOnAccent: 0x1D2021
    )

    // MARK: Lilac

    static let lilacDark = ThemePalette(
        success: 0xA6E3A1,
        warning: 0xF9CE8C,
        error: 0xFFB4C7,
        info: 0xDCBBFF,
        neutral: 0xB0CAFF,
        toolSuccess: 0xA6E3A1,
        toolError: 0xFFB4C7,
        toolPending: 0xC6C8D8,
        purple: 0xF5C2E7,
        artifact: 0xA6E3A1,
        teal: 0x89DCEB,
        yellow: 0xF9CE8C,
        indigo: 0xDCBBFF,
        pink: 0xF5C2E7,
        cyan: 0x89DCEB,
        mint: 0xA6E3A1,
        brown: 0xF5C2E7,
        emerald: 0xDCE3FA,
        gold: 0xF9CE8C,
        dim: 0x45475A,
        surfaceBackground: 0x181825,
        surfacePrimary: 0x1E1E2E,
        surfaceCard: 0x24243A,
        surfaceElevated: 0x45475A,
        surfaceElevatedSubtle: 0x313244,
        surfaceHover: 0x51526A,
        surfaceOverlay: 0x16162A,
        surfaceOverlayStrong: 0x101020,
        borderSubtle: 0x2C2C42,
        borderStrong: 0x45475A,
        accent: 0xDCBBFF,
        successTint: 0x243A26,
        warningTint: 0x3A2A1D,
        errorTint: 0x3A1F2A,
        infoTint: 0x2E2740,
        purpleTint: 0x3A2C38,
        artifactTint: 0x243A26,
        cyanTint: 0x1F2C40,
        yellowTint: 0x3A2A1D,
        neutralTint: 0x20212F,
        dimTint: 0x1A1B27,
        emeraldTint: 0x28402A,
        errorBorder: 0x582F3D,
        neutralBorder: 0x45475A,
        accentTint: 0x2E2740,
        accentTintStrong: 0x3A2F54,
        accentBorder: 0x4A3E66,
        textPrimary: 0xDCE3FA,
        textSecondary: 0xC9D1EC,
        textTertiary: 0xC1C8E0,
        textQuaternary: 0x6C7086,
        textOnAccent: 0x1E1E2E
    )

    // MARK: Marine

    static let marineDark = ThemePalette(
        success: 0xB8CB42,
        warning: 0xEBBA42,
        error: 0xFFAC9C,
        info: 0x98C7FF,
        neutral: 0x70D1C7,
        toolSuccess: 0x8ED46C,
        toolError: 0xFFAB9D,
        toolPending: 0xB7C3C6,
        purple: 0xBEBAFF,
        artifact: 0xB8CB42,
        teal: 0x70D1C7,
        yellow: 0xEBBA42,
        indigo: 0xBEBAFF,
        pink: 0xFFA8CB,
        cyan: 0x70D1C7,
        mint: 0xB8CB42,
        brown: 0xBEBAFF,
        emerald: 0xD8E3E3,
        gold: 0xEBBA42,
        dim: 0x586E75,
        surfaceBackground: 0x00252E,
        surfacePrimary: 0x002B36,
        surfaceCard: 0x073642,
        surfaceElevated: 0x0E4C5C,
        surfaceElevatedSubtle: 0x0A4250,
        surfaceHover: 0x145667,
        surfaceOverlay: 0x002028,
        surfaceOverlayStrong: 0x001820,
        borderSubtle: 0x0B404E,
        borderStrong: 0x1A5B6B,
        accent: 0x98C7FF,
        successTint: 0x1E2C00,
        warningTint: 0x2E2400,
        errorTint: 0x340F0E,
        infoTint: 0x042F40,
        purpleTint: 0x1C1F3A,
        artifactTint: 0x1E2C00,
        cyanTint: 0x053634,
        yellowTint: 0x2E2400,
        neutralTint: 0x042830,
        dimTint: 0x031F26,
        emeraldTint: 0x243300,
        errorBorder: 0x4D1B1A,
        neutralBorder: 0x1A5B6B,
        accentTint: 0x042F40,
        accentTintStrong: 0x093F55,
        accentBorder: 0x11506B,
        textPrimary: 0xD8E3E3,
        textSecondary: 0xC2CFD0,
        textTertiary: 0xB6C4C8,
        textQuaternary: 0x586E75,
        textOnAccent: 0x002B36
    )

    // MARK: Steel

    static let steelDark = ThemePalette(
        success: 0x98C379,
        warning: 0xDEA672,
        error: 0xFF9298,
        info: 0x6AB8F9,
        neutral: 0x58C0CD,
        toolSuccess: 0x98C379,
        toolError: 0xFF9298,
        toolPending: 0xADB2BE,
        purple: 0xE293FA,
        artifact: 0x98C379,
        teal: 0x58C0CD,
        yellow: 0xDEA672,
        indigo: 0xE293FA,
        pink: 0xE293FA,
        cyan: 0x58C0CD,
        mint: 0x98C379,
        brown: 0xE293FA,
        emerald: 0xC5CCD9,
        gold: 0xDEA672,
        dim: 0x4B5263,
        surfaceBackground: 0x21252B,
        surfacePrimary: 0x282C34,
        surfaceCard: 0x2C313A,
        surfaceElevated: 0x3A4048,
        surfaceElevatedSubtle: 0x31363F,
        surfaceHover: 0x3E4451,
        surfaceOverlay: 0x1E2228,
        surfaceOverlayStrong: 0x171A1F,
        borderSubtle: 0x353B45,
        borderStrong: 0x4B5263,
        accent: 0x6AB8F9,
        successTint: 0x243522,
        warningTint: 0x33271A,
        errorTint: 0x341C20,
        infoTint: 0x1A2C3C,
        purpleTint: 0x2E1F38,
        artifactTint: 0x243522,
        cyanTint: 0x143033,
        yellowTint: 0x33271A,
        neutralTint: 0x23272F,
        dimTint: 0x1C1F26,
        emeraldTint: 0x283A24,
        errorBorder: 0x5A2B30,
        neutralBorder: 0x4B5263,
        accentTint: 0x1A2C3C,
        accentTintStrong: 0x223A4F,
        accentBorder: 0x2C4660,
        textPrimary: 0xC5CCD9,
        textSecondary: 0xB3BBCA,
        textTertiary: 0xAAB2C2,
        textQuaternary: 0x5C6370,
        textOnAccent: 0x282C34
    )

    // MARK: Plum

    static let plumDark = ThemePalette(
        success: 0x9CCFD8,
        warning: 0xF6C177,
        error: 0xFF88A8,
        info: 0xC4A7E7,
        neutral: 0x9CCFD8,
        toolSuccess: 0x80D4A2,
        toolError: 0xFF88A8,
        toolPending: 0xAEAAB8,
        purple: 0xEBBCBA,
        artifact: 0x9CCFD8,
        teal: 0x9CCFD8,
        yellow: 0xF6C177,
        indigo: 0x77B3D0,
        pink: 0xEBBCBA,
        cyan: 0x9CCFD8,
        mint: 0x9CCFD8,
        brown: 0xEBBCBA,
        emerald: 0xE0DEF4,
        gold: 0xF6C177,
        dim: 0x524F67,
        surfaceBackground: 0x16141F,
        surfacePrimary: 0x191724,
        surfaceCard: 0x1F1D2E,
        surfaceElevated: 0x2A273F,
        surfaceElevatedSubtle: 0x26233A,
        surfaceHover: 0x403D52,
        surfaceOverlay: 0x14121C,
        surfaceOverlayStrong: 0x0E0D16,
        borderSubtle: 0x2A2837,
        borderStrong: 0x403D52,
        accent: 0xC4A7E7,
        successTint: 0x163A40,
        warningTint: 0x3A2C14,
        errorTint: 0x381A26,
        infoTint: 0x2A2440,
        purpleTint: 0x382C2E,
        artifactTint: 0x163A40,
        cyanTint: 0x14333A,
        yellowTint: 0x3A2C14,
        neutralTint: 0x211F2E,
        dimTint: 0x1A1925,
        emeraldTint: 0x1A4047,
        errorBorder: 0x55293A,
        neutralBorder: 0x403D52,
        accentTint: 0x2A2440,
        accentTintStrong: 0x352D52,
        accentBorder: 0x443B63,
        textPrimary: 0xE0DEF4,
        textSecondary: 0xB5B1CF,
        textTertiary: 0xACA8C4,
        textQuaternary: 0x524F67,
        textOnAccent: 0x191724
    )

    // MARK: Forest

    static let forestDark = ThemePalette(
        success: 0x9DDBAC,
        warning: 0xF1C875,
        error: 0xFFBCBB,
        info: 0xBCD694,
        neutral: 0x9DD8D0,
        toolSuccess: 0x9DDBAC,
        toolError: 0xFFBCBB,
        toolPending: 0xC7CECA,
        purple: 0xFABBD9,
        artifact: 0x9DDBAC,
        teal: 0x9DD8D0,
        yellow: 0xF1C875,
        indigo: 0x9DD8D0,
        pink: 0xFABBD9,
        cyan: 0x9DD8D0,
        mint: 0x9DDBAC,
        brown: 0xFABBD9,
        emerald: 0xF0E6D0,
        gold: 0xF1C875,
        dim: 0x4F585E,
        surfaceBackground: 0x272E33,
        surfacePrimary: 0x2D353B,
        surfaceCard: 0x343F44,
        surfaceElevated: 0x475258,
        surfaceElevatedSubtle: 0x3D484D,
        surfaceHover: 0x4F585E,
        surfaceOverlay: 0x232A2E,
        surfaceOverlayStrong: 0x1B2125,
        borderSubtle: 0x3D484D,
        borderStrong: 0x4F585E,
        accent: 0xBCD694,
        successTint: 0x213829,
        warningTint: 0x382F1C,
        errorTint: 0x381F20,
        infoTint: 0x2E3826,
        purpleTint: 0x342530,
        artifactTint: 0x213829,
        cyanTint: 0x223633,
        yellowTint: 0x382F1C,
        neutralTint: 0x2A3236,
        dimTint: 0x232A2D,
        emeraldTint: 0x25402E,
        errorBorder: 0x552E2F,
        neutralBorder: 0x4F585E,
        accentTint: 0x2E3826,
        accentTintStrong: 0x394A2C,
        accentBorder: 0x455039,
        textPrimary: 0xF0E6D0,
        textSecondary: 0xD2DBD4,
        textTertiary: 0xC6D0C9,
        textQuaternary: 0x7A8478,
        textOnAccent: 0x2D353B
    )

    // MARK: Amber

    static let amberDark = ThemePalette(
        success: 0xBAE67E,
        warning: 0xFF9840,
        error: 0xFF938B,
        info: 0xFFDC73,
        neutral: 0x5CCFE6,
        toolSuccess: 0xBAE67E,
        toolError: 0xFF938B,
        toolPending: 0xADB2BC,
        purple: 0xDABAFA,
        artifact: 0xBAE67E,
        teal: 0x5CCFE6,
        yellow: 0xFF9840,
        indigo: 0x5CCFE6,
        pink: 0xDABAFA,
        cyan: 0x5CCFE6,
        mint: 0xBAE67E,
        brown: 0xDABAFA,
        emerald: 0xCCCAC2,
        gold: 0xFF9840,
        dim: 0x3E4654,
        surfaceBackground: 0x1A1F29,
        surfacePrimary: 0x1F2430,
        surfaceCard: 0x232834,
        surfaceElevated: 0x343A47,
        surfaceElevatedSubtle: 0x2A303C,
        surfaceHover: 0x34455A,
        surfaceOverlay: 0x171C26,
        surfaceOverlayStrong: 0x11151D,
        borderSubtle: 0x2A2F3A,
        borderStrong: 0x3E4654,
        accent: 0xFFDC73,
        successTint: 0x2C3A1A,
        warningTint: 0x382615,
        errorTint: 0x3A1C1C,
        infoTint: 0x3A300F,
        purpleTint: 0x2E2540,
        artifactTint: 0x2C3A1A,
        cyanTint: 0x103138,
        yellowTint: 0x382615,
        neutralTint: 0x20252F,
        dimTint: 0x191D27,
        emeraldTint: 0x31401F,
        errorBorder: 0x582B2B,
        neutralBorder: 0x3E4654,
        accentTint: 0x3A300F,
        accentTintStrong: 0x4D3F17,
        accentBorder: 0x5E4D1B,
        textPrimary: 0xCCCAC2,
        textSecondary: 0xBABBB3,
        textTertiary: 0xA8B2C5,
        textQuaternary: 0x5C6773,
        textOnAccent: 0x1F2430
    )

    // MARK: Amethyst

    static let amethystDark = ThemePalette(
        success: 0x50FA7B,
        warning: 0xFFB86C,
        error: 0xFF9D91,
        info: 0xCEA5FF,
        neutral: 0x8BE9FD,
        toolSuccess: 0x50FA7B,
        toolError: 0xFF9D91,
        toolPending: 0xB5B7C4,
        purple: 0xFF95D2,
        artifact: 0x50FA7B,
        teal: 0x8BE9FD,
        yellow: 0xFFB86C,
        indigo: 0xCEA5FF,
        pink: 0xFF95D2,
        cyan: 0x8BE9FD,
        mint: 0x50FA7B,
        brown: 0xFF95D2,
        emerald: 0xF8F8F2,
        gold: 0xFFB86C,
        dim: 0x565973,
        surfaceBackground: 0x21222C,
        surfacePrimary: 0x282A36,
        surfaceCard: 0x2D2F3D,
        surfaceElevated: 0x3C3F51,
        surfaceElevatedSubtle: 0x343746,
        surfaceHover: 0x44475A,
        surfaceOverlay: 0x1E1F28,
        surfaceOverlayStrong: 0x16171F,
        borderSubtle: 0x383A4A,
        borderStrong: 0x4A4D63,
        accent: 0xCEA5FF,
        successTint: 0x16321F,
        warningTint: 0x332512,
        errorTint: 0x3A1A1C,
        infoTint: 0x2C2742,
        purpleTint: 0x381F30,
        artifactTint: 0x16321F,
        cyanTint: 0x173138,
        yellowTint: 0x332512,
        neutralTint: 0x232532,
        dimTint: 0x1B1D27,
        emeraldTint: 0x1A3B25,
        errorBorder: 0x562628,
        neutralBorder: 0x4A4D63,
        accentTint: 0x2C2742,
        accentTintStrong: 0x39305A,
        accentBorder: 0x4C3E6E,
        textPrimary: 0xF8F8F2,
        textSecondary: 0xC9CAD6,
        textTertiary: 0xB3B6CD,
        textQuaternary: 0x5C5F76,
        textOnAccent: 0x21222C
    )

    // MARK: Neon

    static let neonDark = ThemePalette(
        success: 0xA6E22E,
        warning: 0xFFA130,
        error: 0xFF99AD,
        info: 0x66D9EF,
        neutral: 0x66D9EF,
        toolSuccess: 0xA6E22E,
        toolError: 0xFF99AD,
        toolPending: 0xB9B7A9,
        purple: 0xCEA4FF,
        artifact: 0xA6E22E,
        teal: 0x66D9EF,
        yellow: 0xFFA130,
        indigo: 0x66D9EF,
        pink: 0xCEA4FF,
        cyan: 0x66D9EF,
        mint: 0xA6E22E,
        brown: 0xCEA4FF,
        emerald: 0xF8F8F2,
        gold: 0xFFA130,
        dim: 0x57584D,
        surfaceBackground: 0x1E1F1C,
        surfacePrimary: 0x272822,
        surfaceCard: 0x2D2E28,
        surfaceElevated: 0x3E3F36,
        surfaceElevatedSubtle: 0x34352E,
        surfaceHover: 0x49483E,
        surfaceOverlay: 0x1B1C18,
        surfaceOverlayStrong: 0x131410,
        borderSubtle: 0x3B3C34,
        borderStrong: 0x57584D,
        accent: 0x66D9EF,
        successTint: 0x2C3A0D,
        warningTint: 0x382209,
        errorTint: 0x3A0F22,
        infoTint: 0x103138,
        purpleTint: 0x271B3C,
        artifactTint: 0x2C3A0D,
        cyanTint: 0x123138,
        yellowTint: 0x382209,
        neutralTint: 0x2B2C25,
        dimTint: 0x21221C,
        emeraldTint: 0x313F12,
        errorBorder: 0x55193D,
        neutralBorder: 0x57584D,
        accentTint: 0x103138,
        accentTintStrong: 0x174450,
        accentBorder: 0x1E4954,
        textPrimary: 0xF8F8F2,
        textSecondary: 0xCFD0C2,
        textTertiary: 0xB9B7A5,
        textQuaternary: 0x75715E,
        textOnAccent: 0x272822
    )

    // MARK: Rose

    static let roseDark = ThemePalette(
        success: 0x8FD89A,
        warning: 0xF2B36C,
        error: 0xF37B8F,
        info: 0xFF7FB6,
        neutral: 0x6FB5E8,
        toolSuccess: 0x8FD89A,
        toolError: 0xF37B8F,
        toolPending: 0xB4A2AC,
        purple: 0xC792E8,
        artifact: 0x8FD89A,
        teal: 0x6FB5E8,
        yellow: 0xF2B36C,
        indigo: 0x6FB5E8,
        pink: 0xC792E8,
        cyan: 0x6FB5E8,
        mint: 0x8FD89A,
        brown: 0xC792E8,
        emerald: 0x8FD89A,
        gold: 0xF2B36C,
        dim: 0x6E5666,
        surfaceBackground: 0x1A1118,
        surfacePrimary: 0x20151F,
        surfaceCard: 0x271A28,
        surfaceElevated: 0x38273B,
        surfaceElevatedSubtle: 0x2F2031,
        surfaceHover: 0x43304A,
        surfaceOverlay: 0x1C1018,
        surfaceOverlayStrong: 0x140B12,
        borderSubtle: 0x33233A,
        borderStrong: 0x4C3654,
        accent: 0xFF7FB6,
        successTint: 0x1E3624,
        warningTint: 0x382816,
        errorTint: 0x3A1C24,
        infoTint: 0x3A1F30,
        purpleTint: 0x2E2440,
        artifactTint: 0x1E3624,
        cyanTint: 0x16303E,
        yellowTint: 0x382816,
        neutralTint: 0x241A22,
        dimTint: 0x1F1620,
        emeraldTint: 0x223A28,
        errorBorder: 0x582833,
        neutralBorder: 0x4C3654,
        accentTint: 0x3A1F30,
        accentTintStrong: 0x4A2940,
        accentBorder: 0x5E3450,
        textPrimary: 0xF8E6EF,
        textSecondary: 0xD7B9CB,
        textTertiary: 0xB698A8,
        textQuaternary: 0x6E5666,
        textOnAccent: 0x20151F
    )

    // MARK: Cobalt

    /// A lit blue screen: deep blue panels, cyan and bone-white text, one yellow
    /// accent. The hues descend from the 16-colour text mode of early PC display
    /// hardware, shifted off those exact values — an eight-step surface ladder
    /// needs more than 16 discrete colours anyway, and the shift keeps this a
    /// palette in that lineage rather than a transcription of one.
    /// Pairs with `blueprintLight`.
    ///
    /// The shift that matters is CHROMA, and it is the whole difference between
    /// this and the version shipped on 2026-09-09. That one transcribed the
    /// hardware blue faithfully — C* 97 on `surfacePrimary`, against 17 for the
    /// most saturated palette otherwise in this file and 4.5 for `terminalDark`
    /// — and a value drawn for a 640×350 CRT covers a 27-inch panel as a wall.
    /// Halving it (C* 46) keeps the hue unmistakable at a fill you can sit in
    /// front of, and moves the identity onto `borderStrong`: a cyan frame at
    /// ΔE 42 from the card, which is what draws the panel edges the look is
    /// actually made of. Chroma rises with the ladder (33 → 64) so lifted
    /// surfaces read as lit rather than merely lighter.
    static let cobaltDark = ThemePalette(
        success: 0x5ED85E,
        warning: 0xFFB044,
        error: 0xFFAA99,
        info: 0x6EE8F0,
        neutral: 0xB7BFDB,
        toolSuccess: 0x5ED85E,
        toolError: 0xFFA99B,
        toolPending: 0xB9BFCE,
        purple: 0xFFA0FF,
        artifact: 0xDAADFF,
        teal: 0x5CD6C8,
        yellow: 0xFFB044,
        indigo: 0xB0BBFF,
        pink: 0xFFA3D1,
        cyan: 0x6EE8F0,
        mint: 0x7CE8B4,
        brown: 0xEEB472,
        emerald: 0x5CD68A,
        gold: 0xFFB044,
        dim: 0x53619E,
        surfaceBackground: 0x121946,
        surfacePrimary: 0x182669,
        surfaceCard: 0x1E2E7A,
        surfaceElevated: 0x283B97,
        surfaceElevatedSubtle: 0x233488,
        surfaceHover: 0x2F43AA,
        surfaceOverlay: 0x151D51,
        surfaceOverlayStrong: 0x0A0C31,
        borderSubtle: 0x3846A6,
        borderStrong: 0x1A88C9,
        accent: 0xF2E85C,
        successTint: 0x223F67,
        warningTint: 0x3F365E,
        errorTint: 0x363067,
        infoTint: 0x24417C,
        purpleTint: 0x34327A,
        artifactTint: 0x2F347C,
        cyanTint: 0x24417C,
        yellowTint: 0x3F365E,
        neutralTint: 0x2C3A77,
        dimTint: 0x202E70,
        emeraldTint: 0x223F6E,
        errorBorder: 0x6A4265,
        neutralBorder: 0x4F5B8F,
        accentTint: 0x374167,
        accentTintStrong: 0x4C5566,
        accentBorder: 0x6B7064,
        textPrimary: 0xE4EAF7,
        textSecondary: 0x8FD8EC,
        textTertiary: 0xB0BCF8,
        textQuaternary: 0x53619E,
        textOnAccent: 0x111E57
    )

    // MARK: Light accent overrides

    // Accent + tints + on-accent foreground that each theme contributes when
    // the effective color scheme is light. Surfaces / text stay paper. Accent
    // hexes are darkened ~30–40% from each theme's dark-mode signal so they
    // hold contrast on `#E9EAEC` paper. Tints are subtle washes of the accent
    // that read as "tinted gray" on light backgrounds; borders are a step
    // darker for outline visibility.

    /// Terminal — the original paper deepened-lavender (unchanged from prior CSS spec).
    static let terminalLightAccent = LightAccent(
        accent: 0x5B568A,
        accentTint: 0xE7E6F0,
        accentTintStrong: 0xDED9F0,
        accentBorder: 0xC7C4DE,
        textOnAccent: 0xF4F5F6
    )

    static let oledLightAccent = LightAccent(
        accent: 0x5B568A,
        accentTint: 0xE7E6F0,
        accentTintStrong: 0xDED9F0,
        accentBorder: 0xC7C4DE,
        textOnAccent: 0xF4F5F6
    )

    static let arcticLightAccent = LightAccent(
        accent: 0x32697B,
        accentTint: 0xDDE9EE,
        accentTintStrong: 0xCBDDE5,
        accentBorder: 0xA7C5D1,
        textOnAccent: 0xF4F5F6
    )

    static let indigoLightAccent = LightAccent(
        accent: 0x285EC0,
        accentTint: 0xDDE2F2,
        accentTintStrong: 0xC7D2EC,
        accentBorder: 0xA0B0E0,
        textOnAccent: 0xF4F5F6
    )

    static let umberLightAccent = LightAccent(
        accent: 0xA83E00,
        accentTint: 0xF4DCC8,
        accentTintStrong: 0xEDC9A8,
        accentBorder: 0xDDA77F,
        textOnAccent: 0xF4F5F6
    )

    static let lilacLightAccent = LightAccent(
        accent: 0x764ABA,
        accentTint: 0xE6DCF2,
        accentTintStrong: 0xD8C7EB,
        accentBorder: 0xBFA4DE,
        textOnAccent: 0xF4F5F6
    )

    static let marineLightAccent = LightAccent(
        accent: 0x1565A0,
        accentTint: 0xD6E3EE,
        accentTintStrong: 0xBED1E2,
        accentBorder: 0x91B3CE,
        textOnAccent: 0xF4F5F6
    )

    static let steelLightAccent = LightAccent(
        accent: 0x0C65A7,
        accentTint: 0xDAE6F2,
        accentTintStrong: 0xC1D4EA,
        accentBorder: 0x97B5D8,
        textOnAccent: 0xF4F5F6
    )

    static let plumLightAccent = LightAccent(
        accent: 0x70549B,
        accentTint: 0xE3DBED,
        accentTintStrong: 0xD2C5E2,
        accentBorder: 0xB6A3D1,
        textOnAccent: 0xF4F5F6
    )

    static let forestLightAccent = LightAccent(
        accent: 0x4F6A30,
        accentTint: 0xE0E7D5,
        accentTintStrong: 0xCED9BE,
        accentBorder: 0xAEBE94,
        textOnAccent: 0xF4F5F6
    )

    static let amberLightAccent = LightAccent(
        accent: 0x9C4900,
        accentTint: 0xF1E5C0,
        accentTintStrong: 0xE8D49A,
        accentBorder: 0xD3B864,
        textOnAccent: 0xF4F5F6
    )

    static let amethystLightAccent = LightAccent(
        accent: 0x7444B8,
        accentTint: 0xE4DAF2,
        accentTintStrong: 0xD1C0E9,
        accentBorder: 0xAE92D5,
        textOnAccent: 0xF4F5F6
    )

    static let neonLightAccent = LightAccent(
        accent: 0x206B7D,
        accentTint: 0xD4E8ED,
        accentTintStrong: 0xBCDBE3,
        accentBorder: 0x8DBCC8,
        textOnAccent: 0xF4F5F6
    )

    static let roseLightAccent = LightAccent(
        accent: 0xB6285F,
        accentTint: 0xF4DCE6,
        accentTintStrong: 0xEDC2D8,
        accentBorder: 0xDC9DC0,
        textOnAccent: 0xF4F5F6
    )

    /// Cobalt in a light scheme: the screen yellow cannot carry on paper, so the
    /// accent lands on the same blue ink `blueprintLight` uses — the pair stays
    /// one family across both schemes.
    static let cobaltLightAccent = LightAccent(
        accent: 0x2A4999,
        accentTint: 0xDEE2EC,
        accentTintStrong: 0xCCD3E3,
        accentBorder: 0xA7B4D3,
        textOnAccent: 0xF4F5F6
    )

    // MARK: Lookup maps

    /// Theme → dark palette. Built once at module load (constant data).
    /// `.system` and every explicit light theme map to Terminal dark — for
    /// `.system` it's the dark-mode fallback when the OS resolves to dark;
    /// for light themes it's a defensive default never actually hit
    /// (`.preferredColorScheme(.light)` forces `isDark = false`). Blueprint is
    /// the one light theme that does not point at Terminal: unreachable either
    /// way, it names its own pair's dark half instead of the global default.
    static let darkPaletteMap: [Theme: ThemePalette] = [
        .system: terminalDark,
        .light: terminalDark,
        .parchment: terminalDark,
        .mist: terminalDark,
        .sand: terminalDark,
        .dawn: terminalDark,
        .cream: terminalDark,
        .daylight: terminalDark,
        .blush: terminalDark,
        .blueprint: cobaltDark,
        .terminal: terminalDark,
        .oled: oledDark,
        .arctic: arcticDark,
        .indigo: indigoDark,
        .umber: umberDark,
        .lilac: lilacDark,
        .marine: marineDark,
        .steel: steelDark,
        .plum: plumDark,
        .forest: forestDark,
        .amber: amberDark,
        .amethyst: amethystDark,
        .neon: neonDark,
        .rose: roseDark,
        .cobalt: cobaltDark
    ]

    /// Theme → full light palette. Only themes with their OWN explicit light
    /// surfaces appear here; consulted by `palette(isDark: false)` BEFORE the
    /// `lightPaper.withAccent(...)` fallback used by dark-only themes.
    static let lightPaletteMap: [Theme: ThemePalette] = [
        .light: lightPaper,
        .parchment: parchmentLight,
        .mist: mistLight,
        .sand: sandLight,
        .dawn: dawnLight,
        .cream: creamLight,
        .daylight: daylightLight,
        .blush: blushLight,
        .blueprint: blueprintLight
    ]

    /// Theme → light-mode accent override for dark-only themes rendered under a
    /// light scheme (e.g. Terminal forced into light, or stray transitions).
    /// Surfaces + text come from `lightPaper`. Light themes (with dedicated
    /// surfaces in `lightPaletteMap`) bypass this map entirely.
    static let lightAccentMap: [Theme: LightAccent] = [
        .system: terminalLightAccent,
        .terminal: terminalLightAccent,
        .oled: oledLightAccent,
        .arctic: arcticLightAccent,
        .indigo: indigoLightAccent,
        .umber: umberLightAccent,
        .lilac: lilacLightAccent,
        .marine: marineLightAccent,
        .steel: steelLightAccent,
        .plum: plumLightAccent,
        .forest: forestLightAccent,
        .amber: amberLightAccent,
        .amethyst: amethystLightAccent,
        .neon: neonLightAccent,
        .rose: roseLightAccent,
        .cobalt: cobaltLightAccent
    ]
}
