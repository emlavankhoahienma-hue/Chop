import SwiftUI
import UIKit

enum ChopTheme {
    enum Spacing {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 24
    }

    enum Radius {
        static let xs: CGFloat = 6
        static let sm: CGFloat = 10
        static let md: CGFloat = 14
        static let lg: CGFloat = 18
    }

    enum Metrics {
        static let primaryButtonHeight: CGFloat = 50
        static let secondaryButtonHeight: CGFloat = 46
        static let minTouchTarget: CGFloat = 44
        static let hairlineWidth: CGFloat = 0.5
    }

    enum Colors {
        // Warm paper neutral (Light) / Matte obsidian (Dark)
        static let background = Color(uiColor: dynamicColor(
            light: UIColor(red: 0.965, green: 0.965, blue: 0.957, alpha: 1),
            dark: UIColor(red: 0.039, green: 0.039, blue: 0.043, alpha: 1)
        ))

        static let previewCanvas = Color(uiColor: dynamicColor(
            light: UIColor(red: 0.933, green: 0.933, blue: 0.922, alpha: 1),
            dark: UIColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1)
        ))

        static let surface = Color(uiColor: dynamicColor(
            light: UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1),
            dark: UIColor(red: 0.082, green: 0.082, blue: 0.090, alpha: 1)
        ))

        static let secondarySurface = Color(uiColor: dynamicColor(
            light: UIColor(red: 0.925, green: 0.925, blue: 0.910, alpha: 1),
            dark: UIColor(red: 0.133, green: 0.133, blue: 0.145, alpha: 1)
        ))

        static let elevatedSurface = Color(uiColor: dynamicColor(
            light: UIColor(red: 0.878, green: 0.878, blue: 0.863, alpha: 1),
            dark: UIColor(red: 0.188, green: 0.188, blue: 0.204, alpha: 1)
        ))

        /// Signature vermilion shutter accent (#E8502A light / #F05A34 dark)
        static let accent = Color(uiColor: dynamicColor(
            light: UIColor(red: 0.910, green: 0.314, blue: 0.165, alpha: 1),
            dark: UIColor(red: 0.941, green: 0.353, blue: 0.204, alpha: 1)
        ))

        static let accentForeground = Color.white

        static let primaryInk = Color(uiColor: dynamicColor(
            light: UIColor(red: 0.067, green: 0.067, blue: 0.075, alpha: 1),
            dark: UIColor(red: 0.965, green: 0.965, blue: 0.957, alpha: 1)
        ))

        static let secondaryInk = Color(uiColor: dynamicColor(
            light: UIColor(red: 0.420, green: 0.420, blue: 0.435, alpha: 1),
            dark: UIColor(red: 0.580, green: 0.580, blue: 0.600, alpha: 1)
        ))

        static let hairline = Color.primary.opacity(0.09)

        private static func dynamicColor(light: UIColor, dark: UIColor) -> UIColor {
            UIColor { traits in
                traits.userInterfaceStyle == .dark ? dark : light
            }
        }
    }
}

enum AppAppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "Theo máy"
        case .light: return "Sáng"
        case .dark: return "Tối"
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Primary CTA button: signature #E8502A solid block (one per screen).
struct ChopPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(ChopTheme.Colors.accentForeground)
            .frame(maxWidth: .infinity)
            .frame(minHeight: ChopTheme.Metrics.primaryButtonHeight)
            .padding(.horizontal, ChopTheme.Spacing.lg)
            .background(
                ChopTheme.Colors.accent
                    .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1.0) : 0.35)
            )
            .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous))
    }
}

/// Compact pill primary CTA (for top-right Export or floating bottom Library button).
struct ChopAccentPillButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(ChopTheme.Colors.accentForeground)
            .padding(.horizontal, ChopTheme.Spacing.lg)
            .frame(minHeight: 36)
            .background(
                ChopTheme.Colors.accent
                    .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1.0) : 0.35)
            )
            .clipShape(Capsule())
    }
}

/// Calm neutral matte secondary button.
struct ChopSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(ChopTheme.Colors.primaryInk.opacity(isEnabled ? 1.0 : 0.38))
            .frame(maxWidth: .infinity)
            .frame(minHeight: ChopTheme.Metrics.secondaryButtonHeight)
            .padding(.horizontal, ChopTheme.Spacing.md)
            .background(
                ChopTheme.Colors.secondarySurface
                    .opacity(configuration.isPressed ? 0.72 : 1.0)
            )
            .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous))
    }
}
