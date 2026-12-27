import SwiftUI

/// YouTube-inspired typography scale using native SF Pro with tight display tracking
/// and clean tabular digits for counts/durations (no third-party font bundle required).
enum GlowFont {
    static let wordmark: Font = .system(size: 21, weight: .heavy, design: .default)
    static let channelTitle: Font = .system(size: 25, weight: .bold, design: .default)
    static let sectionTitle: Font = .system(size: 19, weight: .bold, design: .default)
    static let playerTitle: Font = .system(size: 18, weight: .bold, design: .default)
    static let videoTitle: Font = .system(size: 15, weight: .semibold, design: .default)
    static let body: Font = .system(size: 14, weight: .regular, design: .default)
    static let button: Font = .system(size: 14, weight: .semibold, design: .default)
    static let tab: Font = .system(size: 14.5, weight: .semibold, design: .default)
    static let meta: Font = .system(size: 12.5, weight: .regular, design: .default)
    static let badge: Font = .system(size: 11, weight: .bold, design: .default)
}

extension GlowAccentChoice {
    var overrideColor: Color? {
        switch self {
        case .theme: return nil
        case .red: return Color(red: 0.94, green: 0.24, blue: 0.24)
        case .blue: return .blue
        case .indigo: return .indigo
        case .purple: return .purple
        case .teal: return .teal
        case .green: return .green
        case .orange: return .orange
        case .pink: return .pink
        case .monochrome: return .primary
        }
    }
}

struct GlowPalette {
    let accent: Color
    let background: Color?
    let colorScheme: ColorScheme?
    let isOLED: Bool

    static func forTheme(_ theme: GlowThemeID, accentChoice: GlowAccentChoice = .theme) -> GlowPalette {
        let base = basePalette(for: theme)
        guard let custom = accentChoice.overrideColor else { return base }
        return GlowPalette(
            accent: custom,
            background: base.background,
            colorScheme: base.colorScheme,
            isOLED: base.isOLED
        )
    }

    private static func basePalette(for theme: GlowThemeID) -> GlowPalette {
        switch theme {
        case .system:
            return GlowPalette(
                accent: Color(red: 0.94, green: 0.24, blue: 0.24),
                background: nil,
                colorScheme: nil,
                isOLED: false
            )
        case .light:
            return GlowPalette(
                accent: Color(red: 0.90, green: 0.20, blue: 0.20),
                background: nil,
                colorScheme: .light,
                isOLED: false
            )
        case .dark:
            return GlowPalette(
                accent: Color(red: 0.95, green: 0.27, blue: 0.27),
                background: nil,
                colorScheme: .dark,
                isOLED: false
            )
        case .oled:
            return GlowPalette(
                accent: Color(red: 0.96, green: 0.28, blue: 0.28),
                background: .black,
                colorScheme: .dark,
                isOLED: true
            )
        case .oceanBlue:
            return GlowPalette(
                accent: Color(red: 0.05, green: 0.65, blue: 0.91),
                background: nil,
                colorScheme: .dark,
                isOLED: false
            )
        case .forestGreen:
            return GlowPalette(
                accent: Color(red: 0.13, green: 0.77, blue: 0.37),
                background: nil,
                colorScheme: .dark,
                isOLED: false
            )
        case .sunsetOrange:
            return GlowPalette(
                accent: Color(red: 0.98, green: 0.45, blue: 0.09),
                background: nil,
                colorScheme: .dark,
                isOLED: false
            )
        case .purpleNebula:
            return GlowPalette(
                accent: Color(red: 0.66, green: 0.33, blue: 0.97),
                background: nil,
                colorScheme: .dark,
                isOLED: false
            )
        case .midnightBlack:
            return GlowPalette(
                accent: Color(red: 0.38, green: 0.65, blue: 0.98),
                background: Color(red: 0.02, green: 0.03, blue: 0.07),
                colorScheme: .dark,
                isOLED: true
            )
        case .roseGold:
            return GlowPalette(
                accent: Color(red: 0.96, green: 0.45, blue: 0.58),
                background: nil,
                colorScheme: .dark,
                isOLED: false
            )
        case .arcticIce:
            return GlowPalette(
                accent: Color(red: 0.02, green: 0.71, blue: 0.83),
                background: nil,
                colorScheme: .light,
                isOLED: false
            )
        case .crimsonRed:
            return GlowPalette(
                accent: Color(red: 0.94, green: 0.27, blue: 0.27),
                background: nil,
                colorScheme: .dark,
                isOLED: false
            )
        }
    }

    static func sponsorColor(for category: String) -> Color {
        switch category {
        case SponsorBlockCategory.sponsor.rawValue: return .green
        case SponsorBlockCategory.intro.rawValue: return .cyan
        case SponsorBlockCategory.outro.rawValue: return .indigo
        case SponsorBlockCategory.selfpromo.rawValue: return .yellow
        case SponsorBlockCategory.interaction.rawValue: return .pink
        case SponsorBlockCategory.poiHighlight.rawValue: return .orange
        case SponsorBlockCategory.musicOfftopic.rawValue: return .orange
        case SponsorBlockCategory.filler.rawValue: return .purple
        case SponsorBlockCategory.preview.rawValue: return .blue
        case SponsorBlockCategory.hook.rawValue: return .teal
        default: return .gray
        }
    }
}
